const std = @import("std");
const conn = @import("../http/conn.zig");
const http = @import("../http/http.zig");
const cookies = @import("../http/cookies.zig");
const build = @import("../http/builder.zig");
const sse = @import("../sse.zig");
const frame = @import("frame.zig");
const rr = @import("../../model/ResponseRecord.zig"); // Header type
const Sys = @import("../../platform/sys.zig").Sys;

// A live WebSocket connection (RFC 6455), reusing the same transport as HTTP + the SseStream live
// buffer: the HTTP/1.1 Upgrade handshake runs over conn.Session, then the same socket carries frames.
// It is full-duplex, so a reader thread drains incoming frames (reassembling messages, answering
// ping/close) into the stream while this thread sends the tab's outbox as text frames. Both write, so
// every write goes through write_mu. Disconnect / tab-close shuts the socket to end both.

const magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"; // RFC 6455 §4.2.2 GUID

// Sec-WebSocket-Accept for a client key: base64(SHA1(key ++ magic)).
pub fn accept_for(key_b64: []const u8, out: *[28]u8) void {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key_b64);
    sha.update(magic);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    _ = std.base64.standard.Encoder.encode(out, &digest);
}

const SpinMutex = struct {
    mu: std.atomic.Mutex = .unlocked,
    fn lock(self: *SpinMutex) void {
        while (!self.mu.tryLock()) std.atomic.spinLoopHint();
    }
    fn unlock(self: *SpinMutex) void {
        self.mu.unlock();
    }
};

const Conn = struct {
    s: *conn.Session,
    stream: *sse.SseStream,
    io: std.Io,
    write_mu: SpinMutex = .{},
    rng: std.Random.DefaultCsprng,
    reader_done: std.atomic.Value(bool) = .init(false),
    deflate: bool = false, // permessage-deflate negotiated: incoming compressed frames are inflated

    fn send(self: *Conn, opcode: frame.Opcode, payload: []const u8) !void {
        var mask: [4]u8 = undefined;
        self.rng.fill(&mask);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.stream.gpa);
        try frame.encode(&out, self.stream.gpa, opcode, payload, mask);
        self.write_mu.lock();
        defer self.write_mu.unlock();
        const w = self.s.writer();
        try w.writeAll(out.items);
        try self.s.flush();
    }
};

// Run the connection to completion on the worker thread (mirrors http.stream_sse's error handling).
pub fn run(sys: Sys, built: build.BuiltRequest, opts: http.Options, cancel: *conn.Cancel, jar: *cookies.Jar, stream: *sse.SseStream) void {
    run_impl(sys, built, opts, cancel, jar, stream) catch |err| {
        const a = stream.arena.allocator();
        if (stream.err.len == 0) stream.err = std.fmt.allocPrint(a, "{s}", .{@errorName(err)}) catch @errorName(err);
        if (stream.get_phase() != .done) stream.set_phase(.failed);
        return;
    };
    if (stream.get_phase() == .streaming or stream.get_phase() == .connecting) stream.set_phase(.done);
}

fn run_impl(sys: Sys, built: build.BuiltRequest, opts: http.Options, cancel: *conn.Cancel, jar: *cookies.Jar, stream: *sse.SseStream) !void {
    var threaded: std.Io.Threaded = .init(sys.gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const a = stream.arena.allocator();

    // ws:// and wss:// map onto http/https for dialing (same transport; wss adds TLS).
    const http_url = try to_http_url(a, built.url);
    const target = try http.parse_target(http_url, a);
    const ca: ?conn.Ca = if (target.secure and opts.verify_tls) try http.ensure_ca(sys.gpa, io) else null;
    const dopts: conn.DialOpts = .{ .verify = opts.verify_tls, .client_auth = opts.client_auth };
    var timings: conn.Timings = .{};
    const s = try conn.dial(sys.gpa, io, target.host, target.port, target.secure, ca, dopts, &timings);
    defer s.close(sys.gpa);
    cancel.arm(s.fd());

    // Handshake: a random 16-byte key, base64'd; the server must echo Sec-WebSocket-Accept.
    var key_raw: [16]u8 = undefined;
    io.random(&key_raw);
    var key_b64: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key_b64, &key_raw);

    const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
    var head_buf: std.Io.Writer.Allocating = .init(a);
    const hw = &head_buf.writer;
    try http.check_head(built.headers, target);
    try hw.print("GET {s} HTTP/1.1\r\n", .{target.path});
    const default_port = (target.secure and target.port == 443) or (!target.secure and target.port == 80);
    if (default_port) try hw.print("Host: {s}\r\n", .{target.host}) else try hw.print("Host: {s}:{d}\r\n", .{ target.host, target.port });
    if (!has_header(built.headers, "User-Agent")) try hw.writeAll("User-Agent: " ++ http.user_agent ++ "\r\n");
    try hw.writeAll("Upgrade: websocket\r\n");
    try hw.writeAll("Connection: Upgrade\r\n");
    try hw.print("Sec-WebSocket-Key: {s}\r\n", .{key_b64});
    try hw.writeAll("Sec-WebSocket-Version: 13\r\n");
    // Offer permessage-deflate so a server that compresses can; we still send uncompressed (valid per
    // RFC 7692), so only the inflate path is needed. no_context_takeover keeps each message independent.
    try hw.writeAll("Sec-WebSocket-Extensions: permessage-deflate; client_no_context_takeover; server_no_context_takeover\r\n");
    for (built.headers) |h| try hw.print("{s}: {s}\r\n", .{ h.name, h.value });
    if (!has_header(built.headers, "Cookie")) {
        if (jar.header_for(a, target.host, target.path, target.secure, now_ms)) |ck| try hw.print("Cookie: {s}\r\n", .{ck});
    }
    try hw.writeAll("\r\n");

    const w = s.writer();
    try w.writeAll(head_buf.written());
    try s.flush();

    const r = s.reader();
    _ = try r.peek(1);
    const head = try std.http.Client.Response.Head.parse(try http.read_head(r, a));
    stream.status_code = @backingInt(head.status);
    stream.status_text = try a.dupe(u8, head.reason);
    var headers: std.ArrayList(rr.Header) = .empty;
    var accept_ok = false;
    var deflate = false;
    var expect: [28]u8 = undefined;
    accept_for(&key_b64, &expect);
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        headers.append(a, .{ .key = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) }) catch break;
        if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept") and std.mem.eql(u8, h.value, &expect)) accept_ok = true;
        if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-extensions") and std.mem.indexOf(u8, h.value, "permessage-deflate") != null) deflate = true;
    }
    stream.headers = try headers.toOwnedSlice(a);

    if (head.status != .switching_protocols or !accept_ok) {
        stream.err = "The server did not complete the WebSocket handshake (expected 101 with a matching Sec-WebSocket-Accept).";
        stream.set_phase(.failed);
        return;
    }
    stream.set_phase(.streaming);

    var seed: [32]u8 = undefined;
    io.random(&seed);
    var c: Conn = .{ .s = s, .stream = stream, .io = io, .rng = std.Random.DefaultCsprng.init(seed), .deflate = deflate };

    // Auto-send the composed message (if any) as the first frame, then interactive sends follow.
    if (built.body.len > 0) stream.push_out(built.body);

    const th = std.Thread.spawn(.{}, read_loop, .{&c}) catch null;
    defer if (th) |t| t.join();

    // Send loop: drain the outbox as text frames until Disconnect or the reader ends (server close);
    // a ping every ~20s idle keeps the connection alive through proxies.
    const ping_ns = 20 * std.time.ns_per_s;
    var last_activity = std.Io.Timestamp.now(io, .awake).nanoseconds;
    while (true) {
        if (cancel.canceled()) {
            _ = c.send(.close, &.{}) catch {};
            break;
        }
        if (c.reader_done.load(.acquire)) break;
        if (stream.take_out()) |text| {
            c.send(.text, text) catch break;
            last_activity = std.Io.Timestamp.now(io, .awake).nanoseconds;
            continue;
        }
        const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (now - last_activity > ping_ns) {
            c.send(.ping, &.{}) catch break;
            last_activity = now;
        }
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(15), .awake) catch {};
    }
}

// Drain incoming frames on its own thread: reassemble fragmented messages, answer ping with pong,
// honor close. Runs until the socket is shut (Disconnect / server close): the blocking read errors.
fn read_loop(c: *Conn) void {
    const gpa = c.stream.gpa;
    const r = c.s.reader();
    var fa = std.heap.ArenaAllocator.init(gpa); // per-frame scratch (reset each frame)
    defer fa.deinit();
    var msg: std.ArrayList(u8) = .empty; // reassembly buffer across continuation frames
    defer msg.deinit(gpa);
    var msg_binary = false;
    var msg_compressed = false; // the first frame of this message had RSV1 (permessage-deflate)

    while (true) {
        _ = fa.reset(.retain_capacity);
        const f = frame.read(r, fa.allocator()) catch break;
        const at: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(c.io, .real).nanoseconds, std.time.ns_per_ms));
        switch (f.opcode) {
            .text, .binary, .continuation => {
                if (f.opcode == .text) {
                    msg_binary = false;
                    msg_compressed = f.rsv1 and c.deflate;
                } else if (f.opcode == .binary) {
                    msg_binary = true;
                    msg_compressed = f.rsv1 and c.deflate;
                }
                msg.appendSlice(gpa, f.payload) catch {};
                if (f.fin) {
                    const raw = if (msg_compressed) inflate(fa.allocator(), msg.items) catch msg.items else msg.items;
                    if (msg_binary) {
                        const hex = to_hex(fa.allocator(), raw) catch raw;
                        c.stream.push_copy("binary", hex, at);
                    } else {
                        c.stream.push_copy("message", raw, at);
                    }
                    msg.clearRetainingCapacity();
                }
            },
            .ping => c.send(.pong, f.payload) catch {},
            .close => {
                c.send(.close, &.{}) catch {};
                c.stream.push_copy("close", close_text(fa.allocator(), f.payload) catch "closed", at);
                break;
            },
            .pong => {},
            else => {},
        }
    }
    c.reader_done.store(true, .release);
}

// permessage-deflate: inflate a compressed message. The sender strips the empty deflate block that
// ends every message (00 00 ff ff); append it back, then raw-inflate.
fn inflate(a: std.mem.Allocator, compressed: []const u8) ![]u8 {
    var buf = try a.alloc(u8, compressed.len + 4);
    @memcpy(buf[0..compressed.len], compressed);
    @memcpy(buf[compressed.len..], &[_]u8{ 0x00, 0x00, 0xff, 0xff });
    var in: std.Io.Reader = .fixed(buf);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec = std.compress.flate.Decompress.init(&in, .raw, &window);
    return dec.reader.allocRemaining(a, .limited(frame.max_payload));
}

// A binary payload as a space-separated hex dump (readable in the message list).
fn to_hex(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (bytes.len == 0) return a.dupe(u8, "");
    var out = try a.alloc(u8, bytes.len * 3 - 1);
    for (bytes, 0..) |b, i| {
        const hex = "0123456789abcdef";
        out[i * 3] = hex[b >> 4];
        out[i * 3 + 1] = hex[b & 0xf];
        if (i + 1 < bytes.len) out[i * 3 + 2] = ' ';
    }
    return out;
}

// A close frame's payload is a 2-byte code + optional UTF-8 reason (RFC 6455 §5.5.1).
fn close_text(a: std.mem.Allocator, payload: []const u8) ![]u8 {
    if (payload.len < 2) return a.dupe(u8, "Connection closed");
    const code = std.mem.readInt(u16, payload[0..2], .big);
    const reason = payload[2..];
    if (reason.len > 0) return std.fmt.allocPrint(a, "Closed {d}: {s}", .{ code, reason });
    return std.fmt.allocPrint(a, "Closed {d}", .{code});
}

// Maps ws:// to http:// and wss:// to https:// (the transport dials the same way).
fn to_http_url(a: std.mem.Allocator, url: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, url, "wss://")) return std.fmt.allocPrint(a, "https://{s}", .{url[6..]});
    if (std.mem.startsWith(u8, url, "ws://")) return std.fmt.allocPrint(a, "http://{s}", .{url[5..]});
    return url; // already http(s):// or bare host: parse_target handles / rejects it
}

fn has_header(headers: []const build.Header, name: []const u8) bool {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    return false;
}

const testing = std.testing;

test "accept_for computes the RFC 6455 example" {
    // RFC 6455 §1.3: key "dGhlIHNhbXBsZSBub25jZQ==" gives accept "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=".
    var out: [28]u8 = undefined;
    accept_for("dGhlIHNhbXBsZSBub25jZQ==", &out);
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &out);
}

test "to_http_url maps ws/wss schemes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("http://echo.example/socket", try to_http_url(a, "ws://echo.example/socket"));
    try testing.expectEqualStrings("https://echo.example:8443/s", try to_http_url(a, "wss://echo.example:8443/s"));
}

test "to_hex + close_text formatting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("00 ff 10 7f", try to_hex(a, &.{ 0x00, 0xff, 0x10, 0x7f }));
    try testing.expectEqualStrings("", try to_hex(a, ""));
    // close code 1000 (0x03 0xe8) + reason
    try testing.expectEqualStrings("Closed 1000: bye", try close_text(a, &.{ 0x03, 0xe8, 'b', 'y', 'e' }));
    try testing.expectEqualStrings("Closed 1001", try close_text(a, &.{ 0x03, 0xe9 }));
    try testing.expectEqualStrings("Connection closed", try close_text(a, ""));
}

// Live end-to-end against a local WebSocket echo server (skips if it isn't up on :8090). Connects,
// auto-sends the composed message, and expects it echoed back.
test "ws echo round-trip" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const stream = try sse.SseStream.create(testing.allocator);
    defer stream.destroy();
    stream.interactive = true;
    const built: build.BuiltRequest = .{ .method = .GET, .url = "ws://127.0.0.1:8090/", .headers = &.{}, .body = "hello" };
    const sys: Sys = .{ .gpa = testing.allocator, .io = undefined, .env = undefined };
    const opts: http.Options = .{};

    const th = try std.Thread.spawn(.{}, run, .{ sys, built, opts, &stream.cancel, cookies.jar(), stream });

    // Wait for the first echo, idle ~2s, then send a second message: the connection must survive an
    // idle period (a read loop or keepalive bug would drop it).
    var count: usize = 0;
    var sent_second = false;
    var idle_start: ?usize = null;
    var waited: usize = 0;
    while (waited < 120) : (waited += 1) {
        const n = stream.counts().kept;
        count = n;
        if (n >= 1 and !sent_second) {
            if (idle_start == null) idle_start = waited;
            if (waited - idle_start.? >= 40) { // ~2s idle before the second send
                stream.push_out("again");
                sent_second = true;
            }
        }
        if (n >= 2) break;
        if (stream.get_phase() == .failed or stream.get_phase() == .done) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    stream.stop();
    th.join();
    if (count == 0) return error.SkipZigTest; // server not up
    try testing.expect(count >= 2); // survived idle + echoed the second message
}
