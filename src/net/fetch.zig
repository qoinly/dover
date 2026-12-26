const std = @import("std");
const http = @import("http/http.zig");
const build = @import("http/builder.zig");
const conn = @import("http/conn.zig");
const cookies = @import("http/cookies.zig");
const sse = @import("sse.zig");
const Sys = @import("../platform/sys.zig").Sys;

pub const Header = build.Header;
// retry_after_s: the answer's Retry-After when it is a number of seconds (a date reads as none).
pub const Response = struct { status: u16, body: []const u8, retry_after_s: ?u32 = null };

// Why a request got no answer, in words a person can act on.
// offline: no network at all. dns: the name didn't resolve. blocked: it resolved, but no address
// let a connection through. tls: the secure handshake failed. timeout: connected, no answer in
// time. too_large: an answer longer than the caller takes.
pub const FailKind = enum { offline, dns, blocked, tls, timeout, too_large, other };

// err_name is static (@errorName or a literal); nothing of the request or the answer is kept.
pub const Failure = struct { kind: FailKind, err_name: []const u8, ms: u32 };

pub const Result = union(enum) { ok: Response, failed: Failure };

const TIMEOUT_MS: u32 = 30_000;

// A one-shot HTTP(S) request: status + response body duped into `a`, or why there was none. The
// cookie jar and client-cert store are not involved. Blocking, so run it off the UI thread.
pub fn request_result(
    sys: Sys,
    a: std.mem.Allocator,
    method: std.http.Method,
    url: []const u8,
    headers: []const Header,
    body: []const u8,
    max_len: usize,
) Result {
    const built: build.BuiltRequest = .{
        .method = method,
        .url = url,
        .headers = headers,
        .body = body,
    };
    const opts: http.Options = .{ .timeout_ms = TIMEOUT_MS };
    var cancel: conn.Cancel = .{};
    var jar: cookies.Jar = .{ .enabled = false };
    const t0 = std.Io.Timestamp.now(sys.io, .awake).nanoseconds;
    const got = http.run(sys, built, opts, &cancel, &jar, a);
    const ms = elapsed_ms(t0, std.Io.Timestamp.now(sys.io, .awake).nanoseconds);
    const rec = got catch |err| {
        const name = @errorName(err);
        const kind = kind_of(name, cancel.was_connected());
        return .{ .failed = .{ .kind = kind, .err_name = name, .ms = ms } };
    };
    if (rec.body_text.len > max_len) {
        return .{ .failed = .{ .kind = .too_large, .err_name = "BodyTooLarge", .ms = ms } };
    }
    const retry = retry_after_s(rec.headers);
    return .{ .ok = .{ .status = rec.status_code, .body = rec.body_text, .retry_after_s = retry } };
}

// request_result without the reason: null when there was no answer.
pub fn request(
    sys: Sys,
    a: std.mem.Allocator,
    method: std.http.Method,
    url: []const u8,
    headers: []const Header,
    body: []const u8,
    max_len: usize,
) ?Response {
    return switch (request_result(sys, a, method, url, headers, body, max_len)) {
        .ok => |r| r,
        .failed => null,
    };
}

fn elapsed_ms(from_ns: i96, to_ns: i96) u32 {
    const d = @max(0, to_ns - from_ns);
    std.debug.assert(d >= 0);
    return @intCast(@min(@divTrunc(d, std.time.ns_per_ms), std.math.maxInt(u32)));
}

fn retry_after_s(headers: anytype) ?u32 {
    for (headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.key, "retry-after")) continue;
        return std.fmt.parseInt(u32, std.mem.trim(u8, h.value, " \t"), 10) catch null;
    }
    return null;
}

// The kind of a failed request from its error's name. `connected`: a connection was made before
// it failed, which tells a server that is slow from an address the network drops.
pub fn kind_of(name: []const u8, connected: bool) FailKind {
    std.debug.assert(name.len > 0);
    const eql = std.mem.eql;
    const has = struct {
        fn f(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.f;
    // Name lookups first: DetectingNetworkConfigurationFailed is a lookup, not a lost network.
    const lookup = [_][]const u8{
        "NameServer", "UnknownHost",                   "TemporaryName", "NameResolution",
        "NoAddress",  "DetectingNetworkConfiguration", "HostLacks",     "ResolvConf",
        "InvalidDns",
    };
    for (lookup) |part| if (has(name, part)) return .dns;
    if (eql(u8, name, "NetworkUnreachable") or eql(u8, name, "NetworkDown")) return .offline;
    if (eql(u8, name, "NetworkSubsystemFailed")) return .offline;
    // The network went away mid-connect (airplane mode), or the system won't let the app use it.
    if (eql(u8, name, "ConnectionAborted") or eql(u8, name, "PermissionDenied")) return .offline;
    // An errno nobody names, before any connection: the network, not the server.
    if (eql(u8, name, "Unexpected")) return if (connected) .other else .offline;
    if (has(name, "Tls") or has(name, "Certificate") or has(name, "Handshake")) return .tls;
    if (eql(u8, name, "BodyTooLarge")) return .too_large;
    if (eql(u8, name, "Timeout")) return if (connected) .timeout else .blocked;
    const unreached = [_][]const u8{
        "ConnectionTimedOut", "HostUnreachable", "ConnectionRefused", "ConnectionResetByPeer",
        "ConnectionReset",
    };
    for (unreached) |n| if (eql(u8, name, n)) return .blocked;
    return .other;
}

test "a failed request's error name says what kind of failure it was" {
    const t = std.testing;
    const cases = [_]struct { []const u8, bool, FailKind }{
        .{ "UnknownHostName", false, .dns },
        .{ "NameServerFailure", false, .dns },
        .{ "TemporaryNameServerFailure", false, .dns },
        .{ "NoAddressReturned", false, .dns },
        .{ "DetectingNetworkConfigurationFailed", false, .dns },
        .{ "HostLacksNetworkAddresses", false, .dns },
        .{ "NetworkUnreachable", false, .offline },
        .{ "NetworkDown", false, .offline },
        .{ "ConnectionTimedOut", false, .blocked },
        .{ "HostUnreachable", false, .blocked },
        .{ "ConnectionRefused", false, .blocked },
        .{ "ConnectionResetByPeer", true, .blocked },
        .{ "Timeout", false, .blocked },
        .{ "Timeout", true, .timeout },
        .{ "TlsInitializationFailed", true, .tls },
        .{ "TlsAlertHandshakeFailure", true, .tls },
        .{ "CertificateExpired", true, .tls },
        .{ "CertificateHostMismatch", true, .tls },
        .{ "BodyTooLarge", true, .too_large },
        .{ "EndOfStream", true, .other },
        .{ "ConnectionAborted", false, .offline },
        .{ "PermissionDenied", false, .offline },
        .{ "Unexpected", false, .offline },
        .{ "Unexpected", true, .other },
        .{ "AccessDenied", false, .other },
        .{ "OutOfMemory", false, .other },
    };
    for (cases) |c| try t.expectEqual(c[2], kind_of(c[0], c[1]));
}

test "Retry-After counts only as a number of seconds" {
    const H = struct { key: []const u8, value: []const u8 };
    const t = std.testing;
    const spaced = [_]H{.{ .key = "Retry-After", .value = " 30" }};
    try t.expectEqual(@as(?u32, 30), retry_after_s(&spaced));
    try t.expectEqual(@as(?u32, 5), retry_after_s(&[_]H{.{ .key = "retry-after", .value = "5" }}));
    const date = [_]H{.{ .key = "Retry-After", .value = "Wed, 21 Oct 2026 07:28:00 GMT" }};
    try t.expectEqual(@as(?u32, null), retry_after_s(&date));
    try t.expectEqual(@as(?u32, null), retry_after_s(&[_]H{.{ .key = "Age", .value = "3" }}));
}

test "a request to a port nothing listens on fails as unreached, with its error name" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = io, .env = std.process.Environ.empty };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Bound and closed again, so the port is free and nothing answers on it.
    const any = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try any.listen(io, .{});
    const port = server.socket.address.getPort();
    server.deinit(io);
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{port});
    const got = request_result(sys, arena.allocator(), .GET, url, &.{}, "", 1024);
    try std.testing.expect(got == .failed);
    try std.testing.expectEqual(FailKind.blocked, got.failed.kind);
    try std.testing.expectEqualStrings("ConnectionRefused", got.failed.err_name);
}

// A one-shot GET returning the 2xx body only (or null); a thin wrapper over request().
pub fn get(sys: Sys, a: std.mem.Allocator, url: []const u8, max_len: usize) ?[]const u8 {
    const r = request(sys, a, .GET, url, &.{}, "", max_len) orelse return null;
    if (r.status < 200 or r.status >= 300) return null;
    return r.body;
}

// A live Server-Sent Events subscription: a background worker feeds `stream` as events arrive off a
// long-lived connection; the caller polls it (snapshot/phase) and calls `close()` when done. No
// cookie jar or client-cert store is involved. The subscription owns copies of the url/headers.
pub const Sub = struct {
    stream: *sse.SseStream,
    worker: std.Thread,
    gpa: std.mem.Allocator,

    pub fn phase(self: *Sub) sse.SseStream.Phase {
        return self.stream.get_phase();
    }
    // Monotonic count of events received so far (a cheap "did anything new arrive" signal).
    pub fn events_received(self: *Sub) usize {
        return self.stream.total_received();
    }
    // Copy the most recent event's data into `out`, returning its length (0 if none).
    pub fn last_data(self: *Sub, out: []u8) usize {
        return self.stream.last_data(out);
    }
    pub fn status(self: *Sub) u16 {
        return self.stream.status_code;
    }
    pub fn retry_after_s(self: *Sub) ?u32 {
        return self.stream.retry_after_s();
    }
    // Copy the events received so far into `a`.
    pub fn snapshot(self: *Sub, a: std.mem.Allocator) sse.SseStream.Snapshot {
        return self.stream.snapshot(a);
    }
    // Stop the worker, wait for it to exit, and free everything (including this handle).
    pub fn close(self: *Sub) void {
        self.stream.stop();
        self.worker.join();
        self.stream.destroy();
        self.gpa.destroy(self);
    }
};

fn sub_worker(sys: Sys, stream: *sse.SseStream, url: []const u8, headers: []const Header) void {
    var jar: cookies.Jar = .{ .enabled = false };
    const built: build.BuiltRequest = .{ .method = .GET, .url = url, .headers = headers, .body = "" };
    http.stream_sse(sys, built, .{}, &stream.cancel, &jar, stream);
}

// Open a long-lived SSE stream to `url` (with optional request headers). Returns a handle the
// caller polls for events and phase, then close()s; null on setup failure. Spawns one worker
// thread that lives until close(). Blocking work happens on that thread, not the caller's.
pub fn subscribe(sys: Sys, url: []const u8, headers: []const Header) ?*Sub {
    const gpa = sys.gpa;
    const stream = sse.SseStream.create(gpa) catch return null;
    const a = stream.arena.allocator(); // url/headers copies must outlive the caller, not the worker
    const url_copy = a.dupe(u8, url) catch return kill(stream);
    const hcopy = a.alloc(Header, headers.len) catch return kill(stream);
    for (headers, 0..) |h, i| {
        hcopy[i] = .{
            .name = a.dupe(u8, h.name) catch return kill(stream),
            .value = a.dupe(u8, h.value) catch return kill(stream),
        };
    }
    const sub = gpa.create(Sub) catch return kill(stream);
    sub.* = .{ .stream = stream, .worker = undefined, .gpa = gpa };
    sub.worker = std.Thread.spawn(.{}, sub_worker, .{ sys, stream, url_copy, hcopy }) catch {
        gpa.destroy(sub);
        return kill(stream);
    };
    return sub;
}

fn kill(stream: *sse.SseStream) ?*Sub {
    stream.destroy();
    return null;
}
