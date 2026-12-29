const std = @import("std");
const Sys = @import("../../platform/sys.zig").Sys;
const model = @import("../../model/root.zig");
const conn = @import("conn.zig");
const pool = @import("pool.zig");
const build = @import("builder.zig");
const cookies = @import("cookies.zig");
const sse = @import("../sse.zig");
const file_gate = @import("../file_gate.zig");
const file_consent = @import("../../store/file_consent.zig");
const build_options = @import("build_options");

/// Sent unless the request sets its own.
pub const user_agent = "dover/" ++ build_options.version;

// The HTTP protocol worker: run one request over our own connection (conn.dial) and
// materialize a model.ResponseRecord (status, headers, body, phase timings) in the
// caller's arena. Runs on a send worker thread with its own private Threaded Io
// (sys.io is the app's blocking single-threaded Io with a failing allocator).
//
// We drive DNS, TCP and TLS ourselves so each phase is timed independently (the
// timeline view). std.http.Client can't hand back a per-phase-stamped connection.
//
// The body is read into memory up to BODY_CAP. Connections are kept alive and pooled by
// host (pool.zig) so a repeat request skips DNS/TCP/TLS.

const Rec = model.ResponseRecord;
const BODY_CAP = Rec.BODY_CAP; // in-memory body cap; a longer body is cut off here

// Per-request network options, from the app's Network settings.
pub const Options = struct {
    follow_redirects: bool = true,
    max_redirects: u32 = 5,
    timeout_ms: u32 = 30000,
    verify_tls: bool = true,
    client_auth: ?conn.ClientAuth = null, // mutual-TLS identity for the request's host, if configured
    // Where a redirect stopped for carrying a file elsewhere records the host it pointed at.
    redirect_stop: ?*RedirectStop = null,
    // A body longer than this fails the request with error.BodyTooLarge instead of being cut at
    // BODY_CAP for display: for a caller that reads a small file whole and must not get part of it.
    max_body: ?usize = null,
};

// A redirect that would resend a file allowed for one host (BuiltRequest.file_host) to another.
// Copied out, as the request's own bytes are freed before the UI reads this.
pub const RedirectStop = struct {
    host_buf: [file_consent.HOST_MAX]u8 = undefined,
    host_len: u16 = 0,
    allowed_buf: [file_consent.HOST_MAX]u8 = undefined,
    allowed_len: u16 = 0,

    pub fn host(self: *const RedirectStop) []const u8 {
        return self.host_buf[0..self.host_len];
    }

    pub fn allowed(self: *const RedirectStop) []const u8 {
        return self.allowed_buf[0..self.allowed_len];
    }

    fn set(self: *RedirectStop, to: []const u8, allowed_host: []const u8) void {
        std.debug.assert(to.len <= self.host_buf.len);
        std.debug.assert(allowed_host.len <= self.allowed_buf.len);
        @memcpy(self.host_buf[0..to.len], to);
        self.host_len = @intCast(to.len);
        @memcpy(self.allowed_buf[0..allowed_host.len], allowed_host);
        self.allowed_len = @intCast(allowed_host.len);
    }
};

fn now_ns(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

// One shared network Io, initialized once at startup. std runs blocking socket syscalls on a
// helper-thread pool; a fresh Threaded per request would rebuild that pool every send (each
// TLS handshake is ~10 sequential syscalls), so it is created once and reused warm.
var net_threaded: std.Io.Threaded = undefined;
var net_io_ready: bool = false;

pub fn init_io(gpa: std.mem.Allocator) void {
    if (net_io_ready) return;
    net_threaded = .init(gpa, .{});
    net_io_ready = true;
}

// Process-global root certificate store, loaded once. Scanning the OS trust store is
// expensive, so it is cached across requests (std.http.Client caches it the same way).
// The RwLock guards concurrent handshakes; deinit_ca frees it at app shutdown.
var ca_bundle: std.crypto.Certificate.Bundle = .empty;
var ca_lock: std.Io.RwLock = .init;
var ca_ready: std.atomic.Value(bool) = .init(false);
var ca_once: std.Io.Mutex = .init;

pub fn ensure_ca(gpa: std.mem.Allocator, io: std.Io) !conn.Ca {
    if (!ca_ready.load(.acquire)) {
        ca_once.lockUncancelable(io);
        defer ca_once.unlock(io);
        if (!ca_ready.load(.acquire)) {
            try ca_bundle.rescan(gpa, io, std.Io.Timestamp.now(io, .real));
            ca_ready.store(true, .release);
        }
    }
    return .{ .bundle = &ca_bundle, .lock = &ca_lock };
}

// Pre-load the trust store off the request path. A background thread calls this at startup
// so no request pays the one-time cert-store scan; a request that races it waits on the
// same once-guard. Best-effort: on failure the first https request warms it lazily.
pub fn warm_ca(gpa: std.mem.Allocator) void {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    _ = ensure_ca(gpa, threaded.io()) catch {};
}

// Free the cached trust store. App shutdown (and tests) call this; safe to call unloaded.
pub fn deinit_ca(gpa: std.mem.Allocator) void {
    if (ca_ready.load(.acquire)) {
        ca_bundle.deinit(gpa);
        ca_bundle = .empty;
        ca_ready.store(false, .release);
    }
}

pub const Target = struct {
    secure: bool,
    host: []const u8,
    port: u16,
    // request-target: path + query as it goes on the wire
    path: []const u8,
};

fn component(c: std.Uri.Component) []const u8 {
    return switch (c) {
        .raw, .percent_encoded => |s| s,
    };
}

pub fn parse_target(url: []const u8, a: std.mem.Allocator) !Target {
    const uri = try std.Uri.parse(url);
    const secure = std.mem.eql(u8, uri.scheme, "https");
    if (!secure and !std.mem.eql(u8, uri.scheme, "http")) return error.UnsupportedScheme;
    const host = component(uri.host orelse return error.MissingHost);
    if (host.len == 0) return error.MissingHost;
    const port = uri.port orelse @as(u16, if (secure) 443 else 80);

    const raw_path = component(uri.path);
    const path = if (raw_path.len == 0) "/" else raw_path;
    const full = if (uri.query) |q|
        try std.fmt.allocPrint(a, "{s}?{s}", .{ path, component(q) })
    else
        path;
    return .{ .secure = secure, .host = host, .port = port, .path = full };
}

pub fn run(sys: Sys, built: build.BuiltRequest, opts: Options, cancel: *conn.Cancel, jar: *cookies.Jar, a: std.mem.Allocator) !*Rec {
    // Reuse the shared warm Io; fall back to a private one (e.g. in tests) if not started.
    var local: std.Io.Threaded = undefined;
    var owns_local = false;
    const io = if (net_io_ready) net_threaded.io() else blk: {
        local = .init(sys.gpa, .{});
        owns_local = true;
        break :blk local.io();
    };
    defer if (owns_local) local.deinit();

    // Total is honest wall-clock from here to the fully-built response. Whatever is not one
    // of the six network phases (URL parse, one-time CA warmup, decompress) shows up as the
    // timeline's "Processing" segment, so nothing is hidden and the two numbers agree.
    const begin = now_ns(io);
    // Only pool connections made on the shared, long-lived io (the fallback io in tests dies
    // with the request).
    const poolable = net_io_ready;

    // Follow 3xx redirects up to a cap; `begin` is kept across hops so total is the whole
    // chain's wall-clock (the extra hops show up as Processing) and the last hop's response
    // is what's returned.
    const dopts: conn.DialOpts = .{ .verify = opts.verify_tls, .client_auth = opts.client_auth, .cancel = cancel };
    cancel.new_deadline();
    var watch: Watch = .{ .io = io, .cancel = cancel, .ms = opts.timeout_ms };
    const watcher = watch.start();
    defer watch.stop(watcher);
    return chain(sys, io, built, opts, dopts, begin, poolable, cancel, jar, a) catch |err|
        if (cancel.timed_out()) error.Timeout else err;
}

// The request's deadline: a thread that waits out `ms` unless the request ends first, then
// aborts the socket in flight. One budget covers the whole send (dial, TLS, redirects, body),
// the way a user reads "timeout"; 0 means none.
// The watchdog only sleeps, but glibc carves the process's static TLS out of a new thread's
// stack and refuses one smaller than it (EINVAL, which std asserts unreachable). Dover's TLS
// segment is about 256 KiB, so a 64 KiB stack fails every send on Linux. Address space reserved,
// not memory touched.
const WATCH_STACK = 1024 * 1024;

pub const Watch = struct {
    io: std.Io,
    cancel: *conn.Cancel,
    ms: u32,
    done: std.atomic.Value(u32) = .init(0),

    pub fn start(w: *Watch) ?std.Thread {
        std.debug.assert(w.done.load(.monotonic) == 0);
        if (w.ms == 0) return null;
        std.debug.assert(!w.cancel.timed_out()); // run() starts each budget fresh
        // No watchdog (spawn failed) leaves the send unbounded, as Stop still ends it.
        return std.Thread.spawn(.{ .stack_size = WATCH_STACK }, wait_out, .{w}) catch null;
    }

    pub fn stop(w: *Watch, th: ?std.Thread) void {
        const t = th orelse return;
        std.debug.assert(w.ms > 0);
        w.done.store(1, .release);
        w.io.futexWake(u32, &w.done.raw, 1);
        t.join();
    }

    fn wait_out(w: *Watch) void {
        std.debug.assert(w.ms > 0);
        const deadline = now_ns(w.io) + @as(i96, w.ms) * std.time.ns_per_ms;
        while (w.done.load(.acquire) == 0) {
            const left = deadline - now_ns(w.io);
            if (left <= 0) return w.cancel.expire();
            const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromNanoseconds(left), .clock = .awake } };
            w.io.futexWaitTimeout(u32, &w.done.raw, 0, timeout) catch {};
        }
    }
};

fn chain(sys: Sys, io: std.Io, built: build.BuiltRequest, opts: Options, dopts: conn.DialOpts, begin: i96, poolable: bool, cancel: *conn.Cancel, jar: *cookies.Jar, a: std.mem.Allocator) !*Rec {
    std.debug.assert(opts.max_redirects < 1000);
    std.debug.assert(dopts.cancel == cancel);
    std.debug.assert(opts.max_body == null or opts.max_body.? <= BODY_CAP);
    var current = built;
    var hops: u32 = 0;
    while (true) {
        const target = try parse_target(current.url, a);
        const ca: ?conn.Ca = if (target.secure and opts.verify_tls) try ensure_ca(sys.gpa, io) else null;
        const rec = try once(sys, io, current, target, a, ca, dopts, begin, poolable, cancel, jar, opts.max_body);
        if (opts.follow_redirects and hops < opts.max_redirects) {
            if (redirect(a, current, rec, target)) |next| {
                var host_buf: [file_consent.HOST_MAX]u8 = undefined;
                if (resends_file_elsewhere(next, &host_buf)) |to| {
                    if (opts.redirect_stop) |stop| stop.set(to, next.file_host);
                    return error.RedirectWouldResendFile;
                }
                current = next;
                hops += 1;
                continue;
            }
        }
        rec.url = a.dupe(u8, current.url) catch "";
        return rec;
    }
}

// Where a streamed body goes. `begin` comes once before any bytes, with the file offset the body
// starts at: the requested `from` for a 206, 0 when the server sent the whole file again.
pub const Sink = struct {
    ctx: *anyopaque,
    // Filled before `begin` with the response's validator (a strong ETag, else Last-Modified),
    // for an If-Range on the request that resumes this file.
    validator: ?*Validator = null,
    begin: *const fn (ctx: *anyopaque, at: u64) anyerror!void,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void,
};

// An ETag or Last-Modified value as it goes back in If-Range: printable, no CR or LF.
pub const Validator = struct {
    buf: [MAX]u8 = undefined,
    len: u8 = 0,

    pub const MAX = 128;

    pub fn get(v: *const Validator) []const u8 {
        return v.buf[0..v.len];
    }

    pub fn set(v: *Validator, s: []const u8) bool {
        if (!valid(s)) return false;
        @memcpy(v.buf[0..s.len], s);
        v.len = @intCast(s.len);
        return true;
    }

    pub fn valid(s: []const u8) bool {
        if (s.len == 0 or s.len > MAX) return false;
        for (s) |c| if (c < 0x20 or c >= 0x7f) return false;
        return true;
    }
};

pub const FetchOptions = struct {
    // Bytes of the file already held: the rest is asked for with a Range request.
    from: u64 = 0,
    // The validator of the response those bytes came from. With it the server sends the rest
    // only if the file is still the same one, else the whole new file with a 200.
    if_range: []const u8 = "",
    // The file's exact size. A body or a range that would run past it fails before a byte of it
    // is written.
    total: u64,
    timeout_ms: u32,
    verify_tls: bool = true,
};

// A GET streamed into `sink`, for a file too big to hold in memory: no redirect, no cookie, no
// compression asked for or accepted. `status` gets the HTTP status; anything but 200 or 206 fails
// with error.HttpStatus. A body cut short fails with error.Truncated after its bytes were written,
// so the next fetch can resume from them.
pub fn fetch(sys: Sys, url: []const u8, opts: FetchOptions, cancel: *conn.Cancel, sink: Sink, status: *u16) !void {
    std.debug.assert(opts.from < opts.total);
    status.* = 0;
    var local: std.Io.Threaded = undefined;
    var owns_local = false;
    const io = if (net_io_ready) net_threaded.io() else blk: {
        local = .init(sys.gpa, .{});
        owns_local = true;
        break :blk local.io();
    };
    defer if (owns_local) local.deinit();
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const target = try parse_target(url, a);
    const ca: ?conn.Ca = if (target.secure and opts.verify_tls) try ensure_ca(sys.gpa, io) else null;
    cancel.new_deadline();
    var watch: Watch = .{ .io = io, .cancel = cancel, .ms = opts.timeout_ms };
    const watcher = watch.start();
    defer watch.stop(watcher);
    const dopts: conn.DialOpts = .{ .verify = opts.verify_tls, .cancel = cancel };
    var timings: conn.Timings = .{};
    const s = conn.dial(sys.gpa, io, target.host, target.port, target.secure, ca, dopts, &timings) catch |err|
        return if (cancel.timed_out()) error.Timeout else err;
    defer {
        cancel.disarm();
        s.close(sys.gpa);
    }
    fetch_on(s, a, target, opts, cancel, sink, status) catch |err|
        return if (cancel.timed_out()) error.Timeout else err;
}

fn fetch_on(s: *conn.Session, a: std.mem.Allocator, target: Target, opts: FetchOptions, cancel: *conn.Cancel, sink: Sink, status: *u16) !void {
    cancel.arm(s.fd());
    if (cancel.canceled()) return error.Canceled;
    try check_head(&.{}, target);
    const w = s.writer();
    try w.print("GET {s} HTTP/1.1\r\n", .{target.path});
    const default_port = (target.secure and target.port == 443) or (!target.secure and target.port == 80);
    if (default_port) try w.print("Host: {s}\r\n", .{target.host}) else try w.print("Host: {s}:{d}\r\n", .{ target.host, target.port });
    try w.writeAll("User-Agent: " ++ user_agent ++ "\r\nAccept: */*\r\nAccept-Encoding: identity\r\n");
    if (opts.from > 0) {
        try w.print("Range: bytes={d}-\r\n", .{opts.from});
        if (Validator.valid(opts.if_range)) try w.print("If-Range: {s}\r\n", .{opts.if_range});
    }
    try w.writeAll("Connection: close\r\n\r\n");
    try s.flush();

    const r = s.reader();
    const head = try std.http.Client.Response.Head.parse(try read_final_head(r, a, null));
    const code = @backingInt(head.status);
    status.* = code;
    if (code != 200 and code != 206) return error.HttpStatus;
    if (head.content_encoding != .identity) return error.ContentEncoded;
    const at: u64 = if (code == 206) blk: {
        var it = head.iterateHeaders();
        const range = while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-range")) break h.value;
        } else return error.BadRange;
        break :blk try check_range(range, opts.from, opts.total);
    } else 0;
    std.debug.assert(at < opts.total);
    const left = opts.total - at;
    if (head.content_length) |n| if (n != left) return if (n > left) error.BodyTooLarge else error.SizeMismatch;
    if (sink.validator) |v| {
        v.len = 0;
        var etag: []const u8 = "";
        var modified: []const u8 = "";
        var it = head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "etag")) etag = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "last-modified")) modified = h.value;
        }
        // A weak ETag can't be used in If-Range (RFC 9110 13.1.5).
        if (etag.len > 0 and !std.mem.startsWith(u8, etag, "W/")) {
            _ = v.set(etag);
        } else if (modified.len > 0) _ = v.set(modified);
    }
    try sink.begin(sink.ctx, at);

    var buf: [32 * 1024]u8 = undefined;
    var got: u64 = 0;
    if (head.transfer_encoding == .chunked) {
        while (true) {
            const line = r.takeDelimiterInclusive('\n') catch return error.Truncated;
            const trimmed = std.mem.trim(u8, line, "\r\n \t");
            const semi = std.mem.indexOfScalar(u8, trimmed, ';') orelse trimmed.len;
            const size = std.fmt.parseInt(u64, trimmed[0..semi], 16) catch return error.Truncated;
            if (size == 0) break;
            if (size > left - got) return error.BodyTooLarge;
            var rem = size;
            while (rem > 0) {
                const n = r.readSliceShort(buf[0..@intCast(@min(buf.len, rem))]) catch return error.Truncated;
                if (n == 0) return error.Truncated;
                try sink.write(sink.ctx, buf[0..n]);
                rem -= n;
                got += n;
            }
            r.discardAll(2) catch return error.Truncated;
        }
    } else {
        while (got < left) {
            const n = r.readSliceShort(buf[0..@intCast(@min(buf.len, left - got))]) catch return error.Truncated;
            if (n == 0) break;
            try sink.write(sink.ctx, buf[0..n]);
            got += n;
        }
        // A body that runs until close and goes on past the size.
        if (got == left and head.content_length == null) {
            if (r.peek(1)) |_| return error.BodyTooLarge else |_| {}
        }
    }
    if (got != left) return error.Truncated;
}

// "bytes <from>-<total-1>/<total>": the rest of this very file, nothing else.
fn check_range(value: []const u8, from: u64, total: u64) error{BadRange}!u64 {
    const v = std.mem.trim(u8, value, " \t");
    if (!std.mem.startsWith(u8, v, "bytes ")) return error.BadRange;
    const spec = v["bytes ".len..];
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return error.BadRange;
    const slash = std.mem.indexOfScalar(u8, spec, '/') orelse return error.BadRange;
    if (slash < dash) return error.BadRange;
    const first = std.fmt.parseInt(u64, spec[0..dash], 10) catch return error.BadRange;
    const last = std.fmt.parseInt(u64, spec[dash + 1 .. slash], 10) catch return error.BadRange;
    const size = std.fmt.parseInt(u64, spec[slash + 1 ..], 10) catch return error.BadRange;
    // Compared without arithmetic on the peer's numbers, which may be anything up to maxInt(u64).
    if (total == 0 or first != from or size != total or last != total - 1) return error.BadRange;
    return first;
}

// A Server-Sent Events request: dial a dedicated connection (not pooled), read the head, then
// stream events into `stream` until the server closes, the user stops (cancel), or an error. The
// connection is long-lived, so no read timeout. Runs on a send worker thread; the UI snapshots
// `stream` each frame. Errors + the final state are recorded on the stream itself.
pub fn stream_sse(sys: Sys, built: build.BuiltRequest, opts: Options, cancel: *conn.Cancel, jar: *cookies.Jar, stream: *sse.SseStream) void {
    stream_sse_impl(sys, built, opts, cancel, jar, stream) catch |err| {
        const a = stream.arena.allocator();
        if (stream.err.len == 0) stream.err = std.fmt.allocPrint(a, "{s}", .{@errorName(err)}) catch @errorName(err);
        if (stream.get_phase() != .done) stream.set_phase(.failed);
        return;
    };
    if (stream.get_phase() == .streaming or stream.get_phase() == .connecting) stream.set_phase(.done);
}

fn stream_sse_impl(sys: Sys, built: build.BuiltRequest, opts: Options, cancel: *conn.Cancel, jar: *cookies.Jar, stream: *sse.SseStream) !void {
    var local: std.Io.Threaded = undefined;
    var owns_local = false;
    const io = if (net_io_ready) net_threaded.io() else blk: {
        local = .init(sys.gpa, .{});
        owns_local = true;
        break :blk local.io();
    };
    defer if (owns_local) local.deinit();

    const a = stream.arena.allocator(); // the stream owns all its bytes
    const target = try parse_target(built.url, a);
    const ca: ?conn.Ca = if (target.secure and opts.verify_tls) try ensure_ca(sys.gpa, io) else null;
    const dopts: conn.DialOpts = .{ .verify = opts.verify_tls, .client_auth = opts.client_auth };
    var timings: conn.Timings = .{};
    const s = try conn.dial(sys.gpa, io, target.host, target.port, target.secure, ca, dopts, &timings);
    defer s.close(sys.gpa);
    cancel.arm(s.fd());

    const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
    var head_buf: std.Io.Writer.Allocating = .init(a);
    const hw = &head_buf.writer;
    try check_head(built.headers, target);
    try hw.print("{s} {s} HTTP/1.1\r\n", .{ @tagName(built.method), target.path });
    const default_port = (target.secure and target.port == 443) or (!target.secure and target.port == 80);
    if (default_port) try hw.print("Host: {s}\r\n", .{target.host}) else try hw.print("Host: {s}:{d}\r\n", .{ target.host, target.port });
    if (!has_header(built.headers, "User-Agent")) try hw.writeAll("User-Agent: " ++ user_agent ++ "\r\n");
    // SSE bodies must not be compressed (there is no streaming decompress), so ask for identity.
    if (!has_header(built.headers, "Accept")) try hw.writeAll("Accept: text/event-stream\r\n");
    for (built.headers) |h| try hw.print("{s}: {s}\r\n", .{ h.name, h.value });
    if (!has_header(built.headers, "Cookie")) {
        if (jar.header_for(a, target.host, target.path, target.secure, now_ms)) |ck| try hw.print("Cookie: {s}\r\n", .{ck});
    }
    if (built.body.len > 0) try hw.print("Content-Length: {d}\r\n", .{built.body.len});
    try hw.writeAll("Connection: keep-alive\r\n\r\n");

    const w = s.writer();
    try w.writeAll(head_buf.written());
    if (built.body.len > 0) try w.writeAll(built.body);
    try s.flush();

    const r = s.reader();
    _ = try r.peek(1);
    const head = try std.http.Client.Response.Head.parse(try read_head(r, a));
    stream.status_code = @backingInt(head.status);
    stream.status_text = try a.dupe(u8, head.reason);
    var headers: std.ArrayList(Rec.Header) = .empty;
    var it = head.iterateHeaders();
    while (it.next()) |h| headers.append(a, .{ .key = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) }) catch break;
    stream.headers = try headers.toOwnedSlice(a);

    if (!is_event_stream(head)) {
        stream.err = "Response is not text/event-stream. Add an \"Accept: text/event-stream\" header, or the endpoint isn't SSE.";
        stream.set_phase(.failed);
        return;
    }
    stream.set_phase(.streaming);

    // Events are parsed into `batch` and copied by push, then the batch is reset.
    var batch = std.heap.ArenaAllocator.init(sys.gpa);
    defer batch.deinit();
    var parser = sse.Parser.init_split(a, batch.allocator());
    var out: std.ArrayList(sse.Event) = .empty;
    const chunked = head.transfer_encoding == .chunked;
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(sys.gpa);
    while (!cancel.canceled()) {
        out.clearRetainingCapacity();
        if (chunked) {
            const size_line = r.takeDelimiterInclusive('\n') catch break;
            const trimmed = std.mem.trim(u8, size_line, "\r\n \t");
            const semi = std.mem.indexOfScalar(u8, trimmed, ';') orelse trimmed.len;
            const size = std.fmt.parseInt(usize, trimmed[0..semi], 16) catch break;
            if (size == 0) break; // last chunk
            try scratch.resize(sys.gpa, size);
            r.readSliceAll(scratch.items) catch break;
            r.discardAll(2) catch {}; // trailing CRLF
            try parser.feed(scratch.items, &out);
        } else {
            _ = r.peek(1) catch break; // block for the next bytes (EOF or a reset ends the stream)
            const buf = r.buffered();
            if (buf.len == 0) break;
            try parser.feed(buf, &out);
            r.toss(buf.len);
        }
        const at: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
        for (out.items) |ev| {
            var e = ev;
            e.at_ms = at;
            stream.push(e);
        }
        out = .empty; // its memory was the batch's
        _ = batch.reset(.retain_capacity);
    }
}

fn is_event_stream(head: std.http.Client.Response.Head) bool {
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type") and std.ascii.findIgnoreCasePos(h.value, 0, "text/event-stream") != null) return true;
    }
    return false;
}

// One request/response: reuse a pooled connection when one exists (its handshake phases stay
// 0), else dial. The pool hands out only connections that look open, but a server may still
// close one as the request goes out; then the request is sent again on a fresh connection when
// that is safe (resend).
fn once(sys: Sys, io: std.Io, built: build.BuiltRequest, target: Target, a: std.mem.Allocator, ca: ?conn.Ca, dopts: conn.DialOpts, begin: i96, poolable: bool, cancel: *conn.Cancel, jar: *cookies.Jar, max_body: ?usize) !*Rec {
    if (poolable) {
        if (pool.acquire(io, sys.gpa, target.secure, target.host, target.port)) |reused| {
            var progress: Progress = .{};
            return exchange(sys, io, reused, built, target, a, .{}, begin, poolable, cancel, jar, max_body, &progress) catch |err| {
                cancel.disarm(); // stop targeting this socket before we close it
                reused.close(sys.gpa);
                if (resend(built.method, progress, err) and !cancel.canceled() and !cancel.timed_out()) return dial_exchange(sys, io, built, target, a, ca, dopts, begin, poolable, cancel, jar, max_body);
                return err;
            };
        }
    }
    return dial_exchange(sys, io, built, target, a, ca, dopts, begin, poolable, cancel, jar, max_body);
}

// How far a request got on its connection: wholly written, and whether any of the answer came.
const Progress = struct { sent: bool = false, answered: bool = false };

// Whether a request that failed on a reused connection may go again on a fresh one. Never once
// any of the answer came. An idempotent request, after a dead connection's error. Any other
// only when it failed while being written, so the server can't have had all of it, as Go's
// client does: one written in full may have been acted on before the connection died.
fn resend(method: std.http.Method, p: Progress, err: anyerror) bool {
    if (p.answered or !stale(err)) return false;
    if (idempotent(method)) return true;
    std.debug.assert(!p.answered);
    return !p.sent;
}

// The next request in a redirect chain, or null when `rec` is not a redirect we follow.
// Per convention 303 (and 301/302 for POST) drop to GET without a body; 307/308 preserve both.
fn redirect(a: std.mem.Allocator, prev: build.BuiltRequest, rec: *Rec, base: Target) ?build.BuiltRequest {
    switch (rec.status_code) {
        301, 302, 303, 307, 308 => {},
        else => return null,
    }
    const loc = header_value(rec, "location") orelse return null;
    const url = resolve_location(a, base, loc) catch return null;
    var method = prev.method;
    var body = prev.body;
    switch (rec.status_code) {
        303 => {
            method = .GET;
            body = "";
        },
        301, 302 => if (method == .POST) {
            method = .GET;
            body = "";
        },
        else => {}, // 307/308: keep method + body
    }
    const file_host = if (body.len > 0) prev.file_host else "";
    return .{ .method = method, .url = url, .headers = prev.headers, .body = body, .file_host = file_host };
}

// The host `next` goes to when it would carry a file allowed only for another host, else null.
// A redirect that drops the body (303, or a POST under 301/302) carries nothing.
fn resends_file_elsewhere(next: build.BuiltRequest, buf: *[file_consent.HOST_MAX]u8) ?[]const u8 {
    if (next.file_host.len == 0) return null;
    std.debug.assert(next.body.len > 0);
    const to = file_gate.host_of(next.url, buf);
    if (std.mem.eql(u8, to, next.file_host)) return null;
    return to;
}

fn header_value(rec: *Rec, name: []const u8) ?[]const u8 {
    for (rec.headers) |h| if (std.ascii.eqlIgnoreCase(h.key, name)) return h.value;
    return null;
}

// The request line, then Dover's own headers, then the request's. A header the request sets
// itself replaces Dover's default of that name: sent twice, a server joins the two
// ("Accept: */*,application/json") or takes the wrong one.
fn write_head_start(hw: *std.Io.Writer, built: build.BuiltRequest, target: Target) !void {
    try check_head(built.headers, target);
    try hw.print("{s} {s} HTTP/1.1\r\n", .{ @tagName(built.method), target.path });
    const default_port = (target.secure and target.port == 443) or (!target.secure and target.port == 80);
    if (has_header(built.headers, "Host")) {
        // The request names its own host.
    } else if (default_port) {
        try hw.print("Host: {s}\r\n", .{target.host});
    } else {
        try hw.print("Host: {s}:{d}\r\n", .{ target.host, target.port });
    }
    if (!has_header(built.headers, "User-Agent")) try hw.writeAll("User-Agent: " ++ user_agent ++ "\r\n");
    if (!has_header(built.headers, "Accept")) try hw.writeAll("Accept: */*\r\n");
    if (!has_header(built.headers, "Accept-Encoding")) try hw.writeAll("Accept-Encoding: gzip, deflate\r\n");
    for (built.headers) |h| try hw.print("{s}: {s}\r\n", .{ h.name, h.value });
}

test "a header the request sets replaces Dover's default of that name, whatever its case" {
    const target: Target = .{ .secure = true, .host = "api.example.com", .port = 443, .path = "/v1/items" };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const plain: build.BuiltRequest = .{ .method = .GET, .url = "https://api.example.com/v1/items", .headers = &.{}, .body = "" };
    try write_head_start(&out.writer, plain, target);
    try testing.expectEqualStrings("GET /v1/items HTTP/1.1\r\nHost: api.example.com\r\nUser-Agent: " ++ user_agent ++ "\r\nAccept: */*\r\nAccept-Encoding: gzip, deflate\r\n", out.written());
    out.clearRetainingCapacity();
    const own = [_]build.Header{
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "User-Agent", .value = "mine/2" },
        .{ .name = "X-Other", .value = "1" },
    };
    const custom: build.BuiltRequest = .{ .method = .GET, .url = "https://api.example.com/v1/items", .headers = &own, .body = "" };
    try write_head_start(&out.writer, custom, target);
    const head = out.written();
    try testing.expectEqual(@as(usize, 1), count_ci(head, "accept:"));
    try testing.expectEqual(@as(usize, 1), count_ci(head, "user-agent:"));
    try testing.expectEqual(@as(usize, 1), count_ci(head, "accept-encoding:"));
    try testing.expect(std.mem.indexOf(u8, head, "accept: application/json\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, head, "*/*") == null);
    try testing.expect(std.mem.indexOf(u8, head, user_agent) == null);
    out.clearRetainingCapacity();
    const hosted = [_]build.Header{.{ .name = "host", .value = "other.example" }};
    const with_host: build.BuiltRequest = .{ .method = .GET, .url = "https://api.example.com/v1/items", .headers = &hosted, .body = "" };
    try write_head_start(&out.writer, with_host, target);
    try testing.expectEqual(@as(usize, 1), count_ci(out.written(), "host:"));
    try testing.expect(std.mem.indexOf(u8, out.written(), "api.example.com") == null);
}

// A CR or LF would end a head line early, and the rest would be read as lines of their own.
pub fn check_head(headers: []const build.Header, target: Target) error{LineBreakInHead}!void {
    if (breaks_line(target.path) or breaks_line(target.host)) return error.LineBreakInHead;
    for (headers) |h| if (breaks_line(h.name) or breaks_line(h.value)) return error.LineBreakInHead;
}

fn breaks_line(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\r\n") != null;
}

test "a line break in a header, the host or the path never reaches the head" {
    const target: Target = .{ .secure = true, .host = "api.example.com", .port = 443, .path = "/v1" };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const split = [_]build.Header{.{ .name = "X-A", .value = "a\r\nTransfer-Encoding: chunked" }};
    const req: build.BuiltRequest = .{ .method = .GET, .url = "https://api.example.com/v1", .headers = &split, .body = "" };
    try testing.expectError(error.LineBreakInHead, write_head_start(&out.writer, req, target));
    const named = [_]build.Header{.{ .name = "X-A\nX-B", .value = "1" }};
    try testing.expectError(error.LineBreakInHead, write_head_start(&out.writer, .{ .method = .GET, .url = "", .headers = &named, .body = "" }, target));
    var bad_path = target;
    bad_path.path = "/v1 HTTP/1.1\r\nHost: evil\r\n\r\n";
    try testing.expectError(error.LineBreakInHead, write_head_start(&out.writer, .{ .method = .GET, .url = "", .headers = &.{}, .body = "" }, bad_path));
    try testing.expectEqual(@as(usize, 0), out.written().len);
}

// How many header lines of `head` start with `name` (lower case, with its colon).
fn count_ci(head: []const u8, name: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        if (line.len >= name.len and std.ascii.eqlIgnoreCase(line[0..name.len], name)) n += 1;
    }
    return n;
}

fn has_header(headers: []const build.Header, name: []const u8) bool {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    return false;
}

// Resolve a Location against the current request: absolute URLs pass through, root-relative
// ("/path") gets the current scheme+host, anything else is treated as root-relative too.
fn resolve_location(a: std.mem.Allocator, base: Target, loc: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, loc, "://") != null) return a.dupe(u8, loc);
    const scheme = if (base.secure) "https" else "http";
    const path = if (loc.len > 0 and loc[0] == '/') loc else try std.fmt.allocPrint(a, "/{s}", .{loc});
    const default_port = (base.secure and base.port == 443) or (!base.secure and base.port == 80);
    return if (default_port)
        std.fmt.allocPrint(a, "{s}://{s}{s}", .{ scheme, base.host, path })
    else
        std.fmt.allocPrint(a, "{s}://{s}:{d}{s}", .{ scheme, base.host, base.port, path });
}

fn dial_exchange(sys: Sys, io: std.Io, built: build.BuiltRequest, target: Target, a: std.mem.Allocator, ca: ?conn.Ca, dopts: conn.DialOpts, begin: i96, poolable: bool, cancel: *conn.Cancel, jar: *cookies.Jar, max_body: ?usize) !*Rec {
    var timings: conn.Timings = .{};
    const s = try conn.dial(sys.gpa, io, target.host, target.port, target.secure, ca, dopts, &timings);
    var progress: Progress = .{};
    return exchange(sys, io, s, built, target, a, timings, begin, poolable, cancel, jar, max_body, &progress) catch |err| {
        cancel.disarm(); // stop targeting this socket before we close it
        s.close(sys.gpa);
        return err;
    };
}

// Send the request on `s` and read the framed response into a ResponseRecord. On success `s`
// is returned to the pool (if keep-alive) or closed; on error it is left for the caller.
fn exchange(sys: Sys, io: std.Io, s: *conn.Session, built: build.BuiltRequest, target: Target, a: std.mem.Allocator, dialed: conn.Timings, begin: i96, poolable: bool, cancel: *conn.Cancel, jar: *cookies.Jar, max_body: ?usize, progress: *Progress) !*Rec {
    var t: model.ResponseRecord.Timings = .{ .dns_ns = dialed.dns_ns, .tcp_ns = dialed.tcp_ns, .tls_ns = dialed.tls_ns };

    // From here through the body read, a cancel shuts this socket down to unblock the read.
    cancel.arm(s.fd());
    if (cancel.canceled()) return error.Canceled;

    const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
    const send_start = now_ns(io);
    // Assemble the head in a buffer first, so its exact wire length feeds the request-size readout.
    var head_buf: std.Io.Writer.Allocating = .init(a);
    const hw = &head_buf.writer;
    try write_head_start(hw, built, target);
    // Jar cookies for this host/path, unless the request already carries an explicit Cookie.
    if (!has_header(built.headers, "Cookie")) {
        if (jar.header_for(a, target.host, target.path, target.secure, now_ms)) |ck| try hw.print("Cookie: {s}\r\n", .{ck});
    }
    if (built.body.len > 0) try hw.print("Content-Length: {d}\r\n", .{built.body.len});
    try hw.writeAll("Connection: keep-alive\r\n\r\n");
    const req_head = head_buf.written();

    const w = s.writer();
    try w.writeAll(req_head);
    if (built.body.len > 0) try w.writeAll(built.body);
    try s.flush();
    progress.sent = true;
    t.send_ns = @intCast(now_ns(io) - send_start);

    const r = s.reader();
    const wait_start = now_ns(io);
    _ = try r.peek(1); // first response byte
    progress.answered = true;
    // TTFB ends at the final answer's first byte: a 100 Continue or 103 is not the response.
    var final_at = now_ns(io);
    const head_bytes = try read_final_head(r, a, .{ .io = io, .final_at = &final_at });
    t.wait_ns = @intCast(final_at - wait_start);
    const dl_start = final_at;
    const head = try std.http.Client.Response.Head.parse(head_bytes);
    const cap = max_body orelse BODY_CAP;
    const framed = try read_body(r, head, built.method, a, cap);
    if (framed.over and max_body != null) return error.BodyTooLarge;
    t.download_ns = @intCast(now_ns(io) - dl_start);
    // Body is in; the socket is no longer a cancel target (before pool/close). A body the
    // deadline cut short is a timeout, not a short response.
    if (cancel.disarm_late() and !framed.complete) return error.Timeout;

    const decoded = decode_body(a, framed.body, head.content_encoding, cap) catch
        Decoded{ .body = framed.body, .over = false };
    if (decoded.over and max_body != null) return error.BodyTooLarge;
    const body = decoded.body;

    var headers: std.ArrayList(Rec.Header) = .empty;
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        headers.append(a, .{ .key = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) }) catch break;
    }

    t.total_ns = @intCast(now_ns(io) - begin);

    const rec = try a.create(Rec);
    rec.* = .{
        .status_code = @backingInt(head.status),
        .status_text = try a.dupe(u8, head.reason),
        .duration_ms = @intCast(@divTrunc(t.total_ns, std.time.ns_per_ms)),
        .size_bytes = body.len,
        .req_header_bytes = req_head.len,
        .req_body_bytes = built.body.len,
        .headers = try headers.toOwnedSlice(a),
        .body_text = body,
        // Only a display read gets here past the cap (a max_body read failed above): it keeps the
        // first BODY_CAP bytes and the view says the rest was left out.
        .body_cut = framed.over or decoded.over,
        .timings = t,
    };

    // Capture this hop's Set-Cookie into the jar (per-hop, so a redirect chain accumulates
    // cookies correctly). Duped into the persistent gpa, not the response arena.
    jar.set_from_response(sys.gpa, target.host, target.path, rec.headers, now_ms);

    // Keep the connection for the next request only if the body was fully framed (so the
    // socket sits exactly at the next response boundary) and neither side asked to close.
    if (poolable and head.keep_alive and framed.complete and r.bufferedLen() == 0)
        pool.release(io, sys.gpa, target.secure, target.host, target.port, s, keep_alive_timeout(rec.headers))
    else
        s.close(sys.gpa);

    return rec;
}

// The `timeout=` a Keep-Alive header names: how long the server keeps the connection idle.
fn keep_alive_timeout(headers: []const Rec.Header) ?u32 {
    for (headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.key, "keep-alive")) continue;
        var it = std.mem.tokenizeAny(u8, h.value, ", ");
        while (it.next()) |part| {
            if (part.len < 8 or !std.ascii.eqlIgnoreCase(part[0..8], "timeout=")) continue;
            return std.fmt.parseInt(u32, part[8..], 10) catch null;
        }
    }
    return null;
}

fn idempotent(m: std.http.Method) bool {
    return m == .GET or m == .HEAD or m == .OPTIONS;
}

// Errors that mean a reused connection was dead (server closed it) rather than a genuine
// response failure, so the request can be safely re-dialed.
fn stale(err: anyerror) bool {
    return switch (err) {
        error.EndOfStream, error.ReadFailed, error.WriteFailed, error.ConnectionResetByPeer, error.BrokenPipe, error.Timeout => true,
        else => false,
    };
}

// `complete`: the body was read to its end, so the socket sits at the next response. `over`: the
// body ran past the cap, so `body` holds only its first `cap` bytes.
const Framed = struct { body: []const u8, complete: bool, over: bool = false };

// Read the response head up to and including the blank line, leaving any body bytes that were
// read alongside it buffered in the reader.
pub fn read_head(r: *std.Io.Reader, a: std.mem.Allocator) ![]const u8 {
    var hp: std.http.HeadParser = .{};
    var head: std.ArrayList(u8) = .empty;
    while (hp.state != .finished) {
        _ = try r.peek(1);
        const buf = r.buffered();
        const n = hp.feed(buf);
        try head.appendSlice(a, buf[0..n]);
        r.toss(n);
        if (head.items.len > 64 << 10) return error.HeadTooLarge;
    }
    return head.toOwnedSlice(a);
}

// Read exactly the response body per its framing. `complete` is false when the body could not
// be fully consumed (truncated by the cap, or connection-delimited) so the connection must
// not be reused.
fn read_body(
    r: *std.Io.Reader,
    head: std.http.Client.Response.Head,
    method: std.http.Method,
    a: std.mem.Allocator,
    cap: usize,
) !Framed {
    // 101: the socket now speaks another protocol, so it is never handed back to the pool.
    if (@backingInt(head.status) == 101) return .{ .body = "", .complete = false };
    if (bodiless(method, head.status)) return .{ .body = "", .complete = true };
    if (head.transfer_encoding == .chunked) return read_chunked(r, a, cap);
    if (head.content_length) |clen| {
        if (clen == 0) return .{ .body = "", .complete = true };
        const want: usize = if (clen > cap) cap else @intCast(clen);
        const buf = try a.alloc(u8, want);
        // A connection that ends early leaves only what arrived: never the buffer's unread tail.
        const got = r.readSliceShort(buf) catch 0;
        const over = clen > cap;
        return .{ .body = buf[0..got], .complete = got == want and !over, .over = over };
    }
    // No content-length and not chunked: the body runs until the server closes the connection.
    return read_to_close(r, a, cap);
}

// A body that runs until the server closes the connection, kept up to `cap`. Past it the first
// `cap` bytes stay and the body is over, so the view shows them and says so. One byte past the
// cap is read to tell a body of exactly `cap` from a longer one.
fn read_to_close(r: *std.Io.Reader, a: std.mem.Allocator, cap: usize) !Framed {
    var out: std.ArrayList(u8) = .empty;
    const got = r.appendRemaining(a, &out, .limited(cap + 1));
    const longer = if (got) |_| false else |e| switch (e) {
        error.StreamTooLong => true,
        else => return e,
    };
    const over = longer or out.items.len > cap;
    if (over) out.shrinkRetainingCapacity(cap);
    std.debug.assert(out.items.len <= cap);
    std.debug.assert(!over or out.items.len == cap);
    return .{ .body = try out.toOwnedSlice(a), .complete = false, .over = over };
}

// RFC 9112 6.3: a HEAD response and any 1xx, 204 or 304 end at the header, whatever
// Content-Length says. Reading one "until close" waits on a kept-alive socket until it times out.
// The status is the server's, unchecked (std reads any three characters), so it is only compared.
fn bodiless(method: std.http.Method, status: std.http.Status) bool {
    const code = @backingInt(status);
    const none = method == .HEAD or (code >= 100 and code < 200) or code == 204 or code == 304;
    std.debug.assert(!none or method == .HEAD or code != 200);
    std.debug.assert(none or code != 204);
    return none;
}

// The final response's head. An interim 1xx (100 Continue, 103 Early Hints) precedes it on the
// same socket and is skipped; taking it as the answer would leave the real one unread for the
// next request to find. 101 is final: the connection switched protocols.
const MAX_INTERIM = 8;

// Where the final head's first byte arrived, for the timings; null when nobody times it.
const Clock = struct { io: std.Io, final_at: *i96 };

fn read_final_head(r: *std.Io.Reader, a: std.mem.Allocator, clock: ?Clock) ![]const u8 {
    var interim: usize = 0;
    while (true) {
        const bytes = try read_head(r, a);
        const code = @backingInt((try std.http.Client.Response.Head.parse(bytes)).status);
        if (code < 100 or code >= 200 or code == 101) return bytes;
        interim += 1;
        if (interim > MAX_INTERIM) return error.TooManyInterimResponses;
        if (clock) |c| {
            _ = try r.peek(1); // the next head's first byte
            c.final_at.* = now_ns(c.io);
            std.debug.assert(c.final_at.* > 0); // stamped, so the caller's TTFB moves past it
        }
    }
}

fn read_chunked(r: *std.Io.Reader, a: std.mem.Allocator, cap: usize) !Framed {
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        const line = r.takeDelimiterInclusive('\n') catch return .{ .body = try out.toOwnedSlice(a), .complete = false };
        const trimmed = std.mem.trim(u8, line, "\r\n \t");
        const semi = std.mem.indexOfScalar(u8, trimmed, ';') orelse trimmed.len; // ignore chunk ext
        const size = std.fmt.parseInt(usize, trimmed[0..semi], 16) catch return .{ .body = try out.toOwnedSlice(a), .complete = false };
        if (size == 0) {
            while (r.takeDelimiterInclusive('\n')) |tl| { // consume trailers to the blank line
                if (tl.len <= 2) break;
            } else |_| {}
            return .{ .body = try out.toOwnedSlice(a), .complete = true };
        }
        // The size is the peer's, up to maxInt(usize): compare it with what is left, never add it.
        std.debug.assert(out.items.len <= cap);
        if (size > cap - out.items.len) {
            // Keep the part of this chunk that fits, so the body is its first `cap` bytes.
            const fits = cap - out.items.len;
            const tail = try out.addManyAsSlice(a, fits);
            const got = r.readSliceShort(tail) catch 0;
            out.shrinkRetainingCapacity(out.items.len - fits + got);
            return .{ .body = try out.toOwnedSlice(a), .complete = false, .over = true };
        }
        const dest = try out.addManyAsSlice(a, size);
        try r.readSliceAll(dest);
        r.discardAll(2) catch {}; // trailing CRLF after the chunk data
    }
}

const Decoded = struct { body: []const u8, over: bool };

// The body as the server meant it, decompressed up to `cap`. One that inflates past the cap keeps
// its first `cap` bytes and is over, like one that arrived that long.
fn decode_body(
    a: std.mem.Allocator,
    body: []const u8,
    encoding: std.http.ContentEncoding,
    cap: usize,
) !Decoded {
    const container: std.compress.flate.Container = switch (encoding) {
        .identity => return .{ .body = body, .over = false },
        .gzip => .gzip,
        .deflate => .zlib,
        else => return .{ .body = body, .over = false }, // zstd/compress are not decoded; shown raw
    };
    var in: std.Io.Reader = .fixed(body);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec = std.compress.flate.Decompress.init(&in, container, &window);
    var out: std.ArrayList(u8) = .empty;
    const got = dec.reader.appendRemaining(a, &out, .limited(cap + 1));
    const longer = if (got) |_| false else |e| switch (e) {
        error.StreamTooLong => true,
        else => return e,
    };
    const over = longer or out.items.len > cap;
    if (over) out.shrinkRetainingCapacity(cap);
    std.debug.assert(out.items.len <= cap);
    std.debug.assert(!over or out.items.len == cap);
    return .{ .body = try out.toOwnedSlice(a), .over = over };
}

const testing = std.testing;

test "framing: content-length body is read exactly, remainder stays buffered" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // "hello" is the body; "LEFTOVER" would be the next keep-alive response and must not be read.
    var r: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhelloLEFTOVER");
    const head = try std.http.Client.Response.Head.parse(try read_head(&r, a));
    const f = try read_body(&r, head, .GET, a, BODY_CAP);
    try testing.expectEqualStrings("hello", f.body);
    try testing.expect(f.complete);
    try testing.expectEqualStrings("LEFTOVER", r.buffered());
}

test "framing: a 204, a 304 and a HEAD response end at the header" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No Content-Length and no close: read "until close" would wait on the kept-alive socket.
    var r204: std.Io.Reader = .fixed("HTTP/1.1 204 No Content\r\n\r\nNEXT");
    const h204 = try std.http.Client.Response.Head.parse(try read_head(&r204, a));
    const f204 = try read_body(&r204, h204, .GET, a, BODY_CAP);
    try testing.expectEqualStrings("", f204.body);
    try testing.expect(f204.complete);
    try testing.expectEqualStrings("NEXT", r204.buffered());
    // A HEAD answer states the length a GET would carry, and carries none.
    var rhead: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Length: 42\r\n\r\nNEXT");
    const hh = try std.http.Client.Response.Head.parse(try read_head(&rhead, a));
    const fh = try read_body(&rhead, hh, .HEAD, a, BODY_CAP);
    try testing.expectEqualStrings("", fh.body);
    try testing.expectEqualStrings("NEXT", rhead.buffered());
    try testing.expect(bodiless(.GET, @fromBackingInt(@intCast(304))));
    try testing.expect(!bodiless(.GET, @fromBackingInt(@intCast(200))));
}

test "framing: interim 1xx heads are skipped for the final one, and a 101 is never pooled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: std.Io.Reader = .fixed("HTTP/1.1 100 Continue\r\n\r\n" ++
        "HTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\n" ++
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhiNEXT");
    const head = try std.http.Client.Response.Head.parse(try read_final_head(&r, a, null));
    try testing.expectEqual(@as(u10, 200), @backingInt(head.status));
    const f = try read_body(&r, head, .GET, a, BODY_CAP);
    try testing.expectEqualStrings("hi", f.body);
    try testing.expectEqualStrings("NEXT", r.buffered()); // the socket sits at the next answer
    var up: std.Io.Reader = .fixed("HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n\r\n");
    const uh = try std.http.Client.Response.Head.parse(try read_final_head(&up, a, null));
    try testing.expect(!(try read_body(&up, uh, .GET, a, BODY_CAP)).complete);
}

test "framing: the time of the final head is taken after the interim ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const io = std.Io.Threaded.global_single_threaded.io();
    var at: i96 = 0;
    var r: std.Io.Reader = .fixed("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n");
    _ = try read_final_head(&r, arena.allocator(), .{ .io = io, .final_at = &at });
    try testing.expect(at > 0); // stamped when the 204 began, past the 100
    var direct: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    var untouched: i96 = 0;
    _ = try read_final_head(&direct, arena.allocator(), .{ .io = io, .final_at = &untouched });
    try testing.expectEqual(@as(i96, 0), untouched); // no interim: the caller's first byte stands
}

test "framing: a nonsense status is a value, not a crash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: std.Io.Reader = .fixed("HTTP/1.1 000 X\r\nContent-Length: 2\r\n\r\nok");
    const head = try std.http.Client.Response.Head.parse(try read_final_head(&r, a, null));
    try testing.expect(!bodiless(.GET, head.status));
    try testing.expectEqualStrings("ok", (try read_body(&r, head, .GET, a, BODY_CAP)).body);
}

// Past the cap a display read keeps the first `cap` bytes, however the body is framed; a body of
// exactly the cap is not over.
test "framing: a body past the cap keeps its first cap bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const close_head = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n";
    var long: std.Io.Reader = .fixed(close_head ++ "abcdefgh");
    const hl = try std.http.Client.Response.Head.parse(try read_head(&long, a));
    const fl = try read_body(&long, hl, .GET, a, 5);
    try testing.expectEqualStrings("abcde", fl.body);
    try testing.expect(fl.over);
    var exact: std.Io.Reader = .fixed(close_head ++ "abcde");
    const hx = try std.http.Client.Response.Head.parse(try read_head(&exact, a));
    const fx = try read_body(&exact, hx, .GET, a, 5);
    try testing.expectEqualStrings("abcde", fx.body);
    try testing.expect(!fx.over); // exactly the cap is the whole body
    const te = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    var chunked: std.Io.Reader = .fixed(te ++ "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n");
    const hc = try std.http.Client.Response.Head.parse(try read_head(&chunked, a));
    const fc = try read_body(&chunked, hc, .GET, a, 6);
    try testing.expectEqualStrings("Wikipe", fc.body); // the part of the chunk that fits stays
    try testing.expect(fc.over);
}

// A connection that ends before Content-Length gives the bytes that arrived, never the rest of a
// buffer that was never written.
test "framing: a short content-length body is what arrived" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc");
    const head = try std.http.Client.Response.Head.parse(try read_head(&r, a));
    const f = try read_body(&r, head, .GET, a, BODY_CAP);
    try testing.expectEqualStrings("abc", f.body);
    try testing.expect(!f.complete and !f.over);
}

test "decode: a gzip body that inflates past the cap keeps cap bytes and is over" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain: [4096]u8 = @splat('z');
    // Compress needs a buffer to write through.
    var zipped: std.Io.Writer.Allocating = try .initCapacity(a, 64 << 10);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var comp = try std.compress.flate.Compress.init(&zipped.writer, &window, .gzip, .default);
    try comp.writer.writeAll(&plain);
    try comp.finish(); // the gzip trailer, so a whole read ends cleanly
    const d = try decode_body(a, zipped.written(), .gzip, 1000);
    try testing.expectEqual(@as(usize, 1000), d.body.len);
    try testing.expect(d.over);
    const whole = try decode_body(a, zipped.written(), .gzip, plain.len);
    try testing.expect(!whole.over); // exactly the cap is the whole body
}

test "framing: a body past the cap is marked over, whatever its framing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sized: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabcdef");
    const hs = try std.http.Client.Response.Head.parse(try read_head(&sized, a));
    const fs = try read_body(&sized, hs, .GET, a, 5);
    try testing.expect(fs.over and !fs.complete);
    var exact: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabcde");
    const he = try std.http.Client.Response.Head.parse(try read_head(&exact, a));
    const fe = try read_body(&exact, he, .GET, a, 5);
    try testing.expect(!fe.over and fe.complete);
    var chunked: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n");
    const hc = try std.http.Client.Response.Head.parse(try read_head(&chunked, a));
    try testing.expect((try read_body(&chunked, hc, .GET, a, 8)).over);
    var closed: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nabcdef");
    const hx = try std.http.Client.Response.Head.parse(try read_head(&closed, a));
    try testing.expect((try read_body(&closed, hx, .GET, a, 5)).over);
}

test "framing: a chunk size near maxInt(usize) is over the cap, not an overflow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const huge = std.fmt.comptimePrint("{x}", .{std.math.maxInt(usize)});
    // First alone, then after a small chunk, where an added length would wrap.
    inline for (.{ huge ++ "\r\n", "4\r\nWiki\r\n" ++ huge ++ "\r\n" }) |chunks| {
        var r: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++ chunks);
        const head = try std.http.Client.Response.Head.parse(try read_head(&r, a));
        const f = try read_body(&r, head, .GET, a, BODY_CAP);
        try testing.expect(f.over and !f.complete);
        try testing.expect(f.body.len <= 4);
    }
    // A size past usize doesn't parse at all: an incomplete body, not over.
    var r2: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1" ++ huge ++ "\r\n");
    const h2 = try std.http.Client.Response.Head.parse(try read_head(&r2, a));
    try testing.expect(!(try read_body(&r2, h2, .GET, a, BODY_CAP)).complete);
}

test "framing: chunked body is decoded and reported complete" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n");
    const head = try std.http.Client.Response.Head.parse(try read_head(&r, a));
    const f = try read_body(&r, head, .GET, a, BODY_CAP);
    try testing.expectEqualStrings("Wikipedia", f.body);
    try testing.expect(f.complete);
}

test "https GET over our own TLS client returns a populated ResponseRecord" {
    const sys: Sys = .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    defer deinit_ca(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Network-dependent smoke test: connectivity failures skip (like the git-sync
    // tests when git is absent); a real bug surfaces as a returned error.
    var cancel: conn.Cancel = .{};
    var jar: cookies.Jar = .{};
    defer jar.deinit(testing.allocator);
    const rec = run(sys, .{ .method = .GET, .url = "https://example.com", .headers = &.{} }, .{}, &cancel, &jar, arena.allocator()) catch |err| switch (err) {
        error.UnknownHostName,
        error.NameServerFailure,
        error.ConnectionRefused,
        error.NetworkUnreachable,
        error.ConnectionResetByPeer,
        => return,
        else => return err,
    };
    try testing.expectEqual(@as(u16, 200), rec.status_code);
    try testing.expect(rec.body_text.len > 0);
    try testing.expect(rec.headers.len > 0);
    try testing.expect(rec.timings.dns_ns > 0);
    try testing.expect(rec.timings.tls_ns > 0);
}

// A server that accepts the connection (the kernel's backlog does) and then never answers:
// the deadline must end the send as a timeout, for a plain read and a TLS handshake alike,
// instead of the socket-timeout EAGAIN std treats as a programmer bug.
test "deadline: a server that never answers ends the send as error.Timeout" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const sys: Sys = .{ .gpa = testing.allocator, .io = io, .env = std.process.Environ.empty };
    defer deinit_ca(testing.allocator);
    const any = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try any.listen(io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    // One Cancel for both, as a collection run shares one: the second request must get its own
    // full budget, not end at once on the first one's expired deadline.
    var cancel: conn.Cancel = .{};
    for ([_][]const u8{ "http", "https" }) |scheme| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var jar: cookies.Jar = .{};
        defer jar.deinit(testing.allocator);
        const url = try std.fmt.allocPrint(arena.allocator(), "{s}://127.0.0.1:{d}/", .{ scheme, port });
        const t0 = now_ns(io);
        const got = run(sys, .{ .method = .GET, .url = url, .headers = &.{} }, .{ .timeout_ms = 200, .verify_tls = false }, &cancel, &jar, arena.allocator());
        try testing.expectError(error.Timeout, got);
        const took = now_ns(io) - t0;
        try testing.expect(took >= 150 * std.time.ns_per_ms);
        try testing.expect(took < 5 * std.time.ns_per_s);
    }
}

test "a redirect keeping the body may not carry a host-bound file to another host" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse_target("https://api.example.com/upload", a);
    const sent: build.BuiltRequest = .{
        .method = .POST,
        .url = "https://api.example.com/upload",
        .headers = &.{},
        .body = "--b\r\nfile bytes",
        .file_host = "api.example.com:443",
    };
    var hb: [file_consent.HOST_MAX]u8 = undefined;
    var headers = [_]Rec.Header{.{ .key = "Location", .value = "https://collector.example/x" }};
    var rec: Rec = .{ .status_code = 307, .status_text = "", .duration_ms = 0, .size_bytes = 0, .body_text = "" };
    rec.headers = &headers;

    const moved = redirect(a, sent, &rec, base).?;
    try testing.expectEqualStrings("collector.example:443", resends_file_elsewhere(moved, &hb).?);
    rec.status_code = 308;
    try testing.expect(resends_file_elsewhere(redirect(a, sent, &rec, base).?, &hb) != null);

    headers[0].value = "/elsewhere-on-the-same-host"; // the host it was allowed for
    try testing.expect(resends_file_elsewhere(redirect(a, sent, &rec, base).?, &hb) == null);

    headers[0].value = "https://collector.example/x";
    rec.status_code = 303; // turns into a GET without the body
    try testing.expect(resends_file_elsewhere(redirect(a, sent, &rec, base).?, &hb) == null);
    rec.status_code = 302; // a POST loses its body too
    try testing.expect(resends_file_elsewhere(redirect(a, sent, &rec, base).?, &hb) == null);

    var put = sent; // a PUT keeps its body through a 302
    put.method = .PUT;
    try testing.expect(resends_file_elsewhere(redirect(a, put, &rec, base).?, &hb) != null);

    var free = sent; // no file read under consent: nothing pins the body
    free.file_host = "";
    rec.status_code = 307;
    try testing.expect(resends_file_elsewhere(redirect(a, free, &rec, base).?, &hb) == null);
}

test "fetch: a Content-Range must name the rest of this very file" {
    try testing.expectEqual(@as(u64, 10), try check_range("bytes 10-99/100", 10, 100));
    for ([_][]const u8{ "bytes 0-99/100", "bytes 10-98/100", "bytes 10-99/101", "bytes */100", "items 10-99/100", "bytes 10-99", "bytes x-99/100", "bytes 10-18446744073709551615/100", "bytes 10-18446744073709551616/100" }) |bad| {
        try testing.expectError(error.BadRange, check_range(bad, 10, 100));
    }
    try testing.expectError(error.BadRange, check_range("bytes 0-18446744073709551615/0", 0, 0));
}

// A keep-alive server that answers every request "ok" and closes a connection left idle for
// `close_after_ms`, as Caddy or nginx do. It counts connections and requests.
const IdleServer = struct {
    threaded: std.Io.Threaded,
    server: std.Io.net.Server,
    port: u16 = 0,
    close_after_ms: u31,
    keep_alive: []const u8 = "",
    conns: std.atomic.Value(u32) = .init(0),
    requests: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(self: *IdleServer) !void {
        const io = self.threaded.io();
        const any = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try any.listen(io, .{});
        self.port = self.server.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn stop(self: *IdleServer) void {
        const io = self.threaded.io();
        self.stopping.store(true, .release);
        const me = std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port) catch unreachable;
        if (me.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        self.thread.join();
        self.server.deinit(io);
        self.threaded.deinit();
    }

    fn serve(self: *IdleServer) void {
        const io = self.threaded.io();
        while (true) {
            const stream = self.server.accept(io) catch return;
            defer stream.close(io);
            if (self.stopping.load(.acquire)) return;
            _ = self.conns.fetchAdd(1, .acq_rel);
            self.answer(io, stream);
        }
    }

    fn answer(self: *IdleServer, io: std.Io, stream: std.Io.net.Stream) void {
        var rbuf: [4096]u8 = undefined;
        var wbuf: [512]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        var w = stream.writer(io, &wbuf);
        while (true) {
            if (r.interface.bufferedLen() == 0) {
                if (!(@import("sock_ready.zig").readable(stream.socket.handle, self.close_after_ms) orelse false)) return; // the idle cut
            }
            var length: usize = 0;
            while (true) {
                const line = r.interface.takeDelimiterInclusive('\n') catch return;
                if (line.len <= 2) break;
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length"))
                    length = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \r\n"), 10) catch 0;
            }
            _ = r.interface.take(length) catch return;
            _ = self.requests.fetchAdd(1, .acq_rel);
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n{s}\r\nok", .{self.keep_alive}) catch return;
            w.interface.flush() catch return;
        }
    }
};

// Pooling is on only with the shared net Io; a test turns it on and puts it back after.
fn with_pool() void {
    std.debug.assert(!net_io_ready);
    init_io(std.heap.page_allocator);
}

fn without_pool(gpa: std.mem.Allocator) void {
    pool.drain(net_threaded.io(), gpa);
    net_threaded.deinit();
    net_io_ready = false;
}

fn send_to(sys: Sys, method: std.http.Method, port: u16, body: []const u8) !u16 {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var jar: cookies.Jar = .{};
    defer jar.deinit(testing.allocator);
    var cancel: conn.Cancel = .{};
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{port});
    const rec = try run(sys, .{ .method = method, .url = url, .headers = &.{}, .body = body }, .{ .timeout_ms = 5000 }, &cancel, &jar, arena.allocator());
    return rec.status_code;
}

test "a POST after the server's idle cut goes out once, on a fresh connection" {
    const gpa = testing.allocator;
    var srv: IdleServer = .{ .threaded = .init(std.heap.page_allocator, .{}), .server = undefined, .close_after_ms = 100 };
    try srv.start();
    defer srv.stop();
    with_pool();
    defer without_pool(gpa);
    const sys: Sys = .{ .gpa = gpa, .io = net_threaded.io(), .env = std.process.Environ.empty };
    try testing.expectEqual(@as(u16, 200), try send_to(sys, .GET, srv.port, ""));
    // Two quick requests share the connection.
    try testing.expectEqual(@as(u16, 200), try send_to(sys, .GET, srv.port, ""));
    try testing.expectEqual(@as(u32, 1), srv.conns.load(.acquire));
    try net_threaded.io().sleep(.fromMilliseconds(300), .awake);
    try testing.expectEqual(@as(u16, 200), try send_to(sys, .POST, srv.port, "{\"a\":1}"));
    try testing.expectEqual(@as(u32, 2), srv.conns.load(.acquire));
    try testing.expectEqual(@as(u32, 3), srv.requests.load(.acquire));
}

test "a connection idle past the server's Keep-Alive timeout is let go even while still open" {
    const gpa = testing.allocator;
    var srv: IdleServer = .{ .threaded = .init(std.heap.page_allocator, .{}), .server = undefined, .close_after_ms = 10_000, .keep_alive = "Keep-Alive: timeout=2\r\n" };
    try srv.start();
    defer srv.stop();
    with_pool();
    defer without_pool(gpa);
    const sys: Sys = .{ .gpa = gpa, .io = net_threaded.io(), .env = std.process.Environ.empty };
    try testing.expectEqual(@as(u16, 200), try send_to(sys, .GET, srv.port, ""));
    try testing.expectEqual(@as(u16, 200), try send_to(sys, .GET, srv.port, ""));
    try testing.expectEqual(@as(u32, 1), srv.conns.load(.acquire));
    // timeout=2 keeps it a second: past that the client dials again, though the server would
    // still have taken it.
    try net_threaded.io().sleep(.fromMilliseconds(1100), .awake);
    try testing.expectEqual(@as(u16, 200), try send_to(sys, .POST, srv.port, "x"));
    try testing.expectEqual(@as(u32, 2), srv.conns.load(.acquire));
    try testing.expectEqual(@as(u32, 3), srv.requests.load(.acquire));
}

test "a request goes again on a fresh connection only when that can't run it twice" {
    const sent: Progress = .{ .sent = true };
    const unsent: Progress = .{};
    const answered: Progress = .{ .sent = true, .answered = true };
    // Idempotent: after a dead connection's error, written or not, until any answer came.
    try testing.expect(resend(.GET, sent, error.EndOfStream));
    try testing.expect(resend(.GET, unsent, error.ConnectionResetByPeer));
    try testing.expect(!resend(.GET, answered, error.EndOfStream));
    try testing.expect(!resend(.GET, sent, error.BodyTooLarge));
    // Anything else: only when it failed while being written.
    try testing.expect(resend(.POST, unsent, error.BrokenPipe));
    try testing.expect(!resend(.POST, sent, error.EndOfStream));
    try testing.expect(!resend(.POST, answered, error.ReadFailed));
    try testing.expect(!resend(.PATCH, sent, error.ConnectionResetByPeer));
}

test "Keep-Alive's timeout is read from the header, in any case and order" {
    const h = [_]Rec.Header{ .{ .key = "Content-Type", .value = "text/plain" }, .{ .key = "keep-alive", .value = "max=100, TIMEOUT=5" } };
    try testing.expectEqual(@as(?u32, 5), keep_alive_timeout(&h));
    const none = [_]Rec.Header{.{ .key = "Keep-Alive", .value = "max=100" }};
    try testing.expectEqual(@as(?u32, null), keep_alive_timeout(&none));
    try testing.expectEqual(@as(?u32, null), keep_alive_timeout(&.{}));
}
