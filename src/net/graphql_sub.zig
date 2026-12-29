const std = @import("std");
const conn = @import("http/conn.zig");
const http = @import("http/http.zig");
const cookies = @import("http/cookies.zig");
const build = @import("http/builder.zig");
const sse = @import("sse.zig");
const frame = @import("ws/frame.zig");
const ws = @import("ws/ws.zig");
const rr = @import("../model/ResponseRecord.zig");
const model = @import("../model/root.zig");
const Sys = @import("../platform/sys.zig").Sys;

// A live GraphQL subscription. Query/mutation are one-shot HTTP POSTs; a `subscription` operation
// streams, so it opens a transport (this worker) and pushes each `next` payload into the SseStream the
// tab renders. Reuses the WS frame codec + conn dial + SseStream. `built.body` is the {query,
// variables, operationName} envelope (the subscribe payload); `built.headers` carry auth.
//
// Transport support: the two WebSocket protocols (graphql-transport-ws and subscriptions-transport-ws),
// graphql-sse (distinct-connections mode), and Apollo multipart/mixed.

const SubTransport = model.GraphQL.SubTransport;

pub fn run(sys: Sys, built: build.BuiltRequest, opts: http.Options, cancel: *conn.Cancel, jar: *cookies.Jar, stream: *sse.SseStream, transport: SubTransport, connection_init: []const u8) void {
    run_impl(sys, built, opts, cancel, jar, stream, transport, connection_init) catch |err| {
        const a = stream.arena.allocator();
        if (stream.err.len == 0) stream.err = std.fmt.allocPrint(a, "{s}", .{@errorName(err)}) catch @errorName(err);
        if (stream.get_phase() != .done) stream.set_phase(.failed);
        return;
    };
    if (stream.get_phase() == .streaming or stream.get_phase() == .connecting) stream.set_phase(.done);
}

fn run_impl(sys: Sys, built: build.BuiltRequest, opts: http.Options, cancel: *conn.Cancel, jar: *cookies.Jar, stream: *sse.SseStream, transport: SubTransport, connection_init: []const u8) !void {
    switch (transport) {
        .graphql_transport_ws => try run_ws(sys, built, opts, cancel, jar, stream, connection_init, ws_modern),
        .graphql_ws_legacy => try run_ws(sys, built, opts, cancel, jar, stream, connection_init, ws_legacy),
        // graphql-sse distinct-connections mode: POST the operation envelope with an SSE Accept and the
        // server streams `next`/`complete` events. `built` is already the POST envelope (Content-Type:
        // application/json, no Accept), and stream_sse adds `Accept: text/event-stream`, so the
        // whole SSE reader (chunked/plain, WHATWG parser, live push) is reused as-is.
        .graphql_sse => http.stream_sse(sys, built, opts, cancel, jar, stream),
        .multipart => try run_multipart(sys, built, opts, cancel, jar, stream),
    }
}

// The two WS subscription protocols differ only in the subprotocol string and a few message-type
// names (subscribe/next vs start/data); the handshake + connection_init/ack + reader loop are shared.
const WsProto = struct {
    subprotocol: []const u8,
    subscribe_type: []const u8, // the client's "run this operation" message
    next_type: []const u8, // the server's per-emission data message
};
const ws_modern: WsProto = .{ .subprotocol = "graphql-transport-ws", .subscribe_type = "subscribe", .next_type = "next" };
const ws_legacy: WsProto = .{ .subprotocol = "graphql-ws", .subscribe_type = "start", .next_type = "data" };

fn run_ws(sys: Sys, built: build.BuiltRequest, opts: http.Options, cancel: *conn.Cancel, jar: *cookies.Jar, stream: *sse.SseStream, connection_init: []const u8, proto: WsProto) !void {
    var threaded: std.Io.Threaded = .init(sys.gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const a = stream.arena.allocator();

    const http_url = try to_http_url(a, built.url);
    const target = try http.parse_target(http_url, a);
    const ca: ?conn.Ca = if (target.secure and opts.verify_tls) try http.ensure_ca(sys.gpa, io) else null;
    const dopts: conn.DialOpts = .{ .verify = opts.verify_tls, .client_auth = opts.client_auth };
    var timings: conn.Timings = .{};
    const s = try conn.dial(sys.gpa, io, target.host, target.port, target.secure, ca, dopts, &timings);
    defer s.close(sys.gpa);
    cancel.arm(s.fd());

    try handshake(io, s, target, built, jar, stream, proto.subprotocol);
    if (stream.get_phase() == .failed) return;

    var seed: [32]u8 = undefined;
    io.random(&seed);
    var rng = std.Random.DefaultCsprng.init(seed);
    stream.set_phase(.connecting); // stays connecting until connection_ack

    // connection_init (auth lives in its payload for many servers); ack triggers the subscribe.
    const init_payload = if (connection_init.len > 0) connection_init else "{}";
    const init_msg = try std.fmt.allocPrint(a, "{{\"type\":\"connection_init\",\"payload\":{s}}}", .{init_payload});
    try send_text(s, &rng, stream.gpa, init_msg);

    const r = s.reader();
    var fa = std.heap.ArenaAllocator.init(sys.gpa);
    defer fa.deinit();
    var msg: std.ArrayList(u8) = .empty; // reassembly across continuation frames
    defer msg.deinit(sys.gpa);

    while (true) {
        if (cancel.canceled()) break;
        _ = fa.reset(.retain_capacity);
        const f = frame.read(r, fa.allocator()) catch break;
        const at: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
        switch (f.opcode) {
            .text, .binary, .continuation => {
                msg.appendSlice(sys.gpa, f.payload) catch {};
                if (f.fin) {
                    // Parsed in the frame's arena: the stream keeps its own copy of what it shows.
                    const done = handle_message(fa.allocator(), s, &rng, stream, msg.items, built.body, at, proto) catch false;
                    msg.clearRetainingCapacity();
                    if (done) break;
                }
            },
            .ping => send_frame(s, &rng, stream.gpa, .pong, f.payload) catch break,
            .close => break,
            .pong => {},
            else => {},
        }
    }
}

// Handle one server message for a WS subscription protocol. Returns true when the stream is complete.
fn handle_message(a: std.mem.Allocator, s: *conn.Session, rng: *std.Random.DefaultCsprng, stream: *sse.SseStream, text: []const u8, payload: []const u8, at: i64, proto: WsProto) !bool {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return false;
    if (v != .object) return false;
    const ty = str(v.object, "type");

    if (std.mem.eql(u8, ty, "connection_ack")) {
        stream.set_phase(.streaming);
        const sub = try std.fmt.allocPrint(a, "{{\"id\":\"1\",\"type\":\"{s}\",\"payload\":{s}}}", .{ proto.subscribe_type, payload });
        try send_text(s, rng, stream.gpa, sub);
        return false;
    }
    if (std.mem.eql(u8, ty, proto.next_type)) {
        stream.push_copy("next", pretty(a, v.object.get("payload")), at);
        return false;
    }
    if (std.mem.eql(u8, ty, "error")) {
        stream.push_copy("error", pretty(a, v.object.get("payload")), at);
        return false;
    }
    if (std.mem.eql(u8, ty, "complete")) return true;
    if (std.mem.eql(u8, ty, "ping")) { // graphql-transport-ws keepalive
        try send_text(s, rng, stream.gpa, "{\"type\":\"pong\"}");
        return false;
    }
    return false; // pong / "ka" (legacy keepalive) / connection_ack payload / unknown: ignore
}

fn pretty(a: std.mem.Allocator, v: ?std.json.Value) []const u8 {
    const val = v orelse return "";
    return std.json.Stringify.valueAlloc(a, val, .{ .whitespace = .indent_2 }) catch "";
}

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    if (o.get(key)) |x| if (x == .string) return x.string;
    return "";
}

fn handshake(io: std.Io, s: *conn.Session, target: http.Target, built: build.BuiltRequest, jar: *cookies.Jar, stream: *sse.SseStream, subprotocol: []const u8) !void {
    const a = stream.arena.allocator();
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
    try hw.print("Sec-WebSocket-Protocol: {s}\r\n", .{subprotocol});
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
    var expect: [28]u8 = undefined;
    ws.accept_for(&key_b64, &expect);
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        headers.append(a, .{ .key = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) }) catch break;
        if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept") and std.mem.eql(u8, h.value, &expect)) accept_ok = true;
    }
    stream.headers = try headers.toOwnedSlice(a);

    if (head.status != .switching_protocols or !accept_ok) {
        stream.err = "The server didn't complete the WebSocket handshake for the subscription (expected 101 with a matching Sec-WebSocket-Accept). Check the endpoint accepts the graphql-transport-ws subprotocol.";
        stream.set_phase(.failed);
    }
}

fn send_text(s: *conn.Session, rng: *std.Random.DefaultCsprng, gpa: std.mem.Allocator, payload: []const u8) !void {
    try send_frame(s, rng, gpa, .text, payload);
}

fn send_frame(s: *conn.Session, rng: *std.Random.DefaultCsprng, gpa: std.mem.Allocator, opcode: frame.Opcode, payload: []const u8) !void {
    var mask: [4]u8 = undefined;
    rng.fill(&mask);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try frame.encode(&out, gpa, opcode, payload, mask);
    const w = s.writer();
    try w.writeAll(out.items);
    try s.flush();
}

// Maps ws:// and wss:// to http:// and https:// (dialed the same way); http(s) passes through
// (GraphQL endpoints are usually http(s), upgraded in place).
fn to_http_url(a: std.mem.Allocator, url: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, url, "wss://")) return std.fmt.allocPrint(a, "https://{s}", .{url[6..]});
    if (std.mem.startsWith(u8, url, "ws://")) return std.fmt.allocPrint(a, "http://{s}", .{url[5..]});
    return url;
}

fn has_header(headers: []const build.Header, name: []const u8) bool {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    return false;
}

// Apollo multipart/mixed transport: POST the operation with an
// `Accept: multipart/mixed;subscriptionSpec=1.0` and the server streams a multipart body: each part
// is a JSON message `{"payload": <ExecutionResult>}` (an empty `{}` is a heartbeat). Reuses
// conn.dial + the chunked read loop; the parts are split by MultipartParser.
fn run_multipart(sys: Sys, built: build.BuiltRequest, opts: http.Options, cancel: *conn.Cancel, jar: *cookies.Jar, stream: *sse.SseStream) !void {
    var threaded: std.Io.Threaded = .init(sys.gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const a = stream.arena.allocator();

    const target = try http.parse_target(built.url, a);
    const ca: ?conn.Ca = if (target.secure and opts.verify_tls) try http.ensure_ca(sys.gpa, io) else null;
    const dopts: conn.DialOpts = .{ .verify = opts.verify_tls, .client_auth = opts.client_auth };
    var timings: conn.Timings = .{};
    const s = try conn.dial(sys.gpa, io, target.host, target.port, target.secure, ca, dopts, &timings);
    defer s.close(sys.gpa);
    cancel.arm(s.fd());

    const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
    var head_buf: std.Io.Writer.Allocating = .init(a);
    const hw = &head_buf.writer;
    try http.check_head(built.headers, target);
    try hw.print("POST {s} HTTP/1.1\r\n", .{target.path});
    const default_port = (target.secure and target.port == 443) or (!target.secure and target.port == 80);
    if (default_port) try hw.print("Host: {s}\r\n", .{target.host}) else try hw.print("Host: {s}:{d}\r\n", .{ target.host, target.port });
    if (!has_header(built.headers, "User-Agent")) try hw.writeAll("User-Agent: " ++ http.user_agent ++ "\r\n");
    if (!has_header(built.headers, "Accept")) try hw.writeAll("Accept: multipart/mixed;boundary=\"-\";subscriptionSpec=1.0,application/json\r\n");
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
    const head = try std.http.Client.Response.Head.parse(try http.read_head(r, a));
    stream.status_code = @backingInt(head.status);
    stream.status_text = try a.dupe(u8, head.reason);
    var headers: std.ArrayList(rr.Header) = .empty;
    var it = head.iterateHeaders();
    while (it.next()) |h| headers.append(a, .{ .key = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) }) catch break;
    stream.headers = try headers.toOwnedSlice(a);

    const boundary = multipart_boundary(head, a) orelse {
        stream.err = "Response is not multipart/mixed. This endpoint may not support Apollo multipart subscriptions (try a WebSocket or SSE transport).";
        stream.set_phase(.failed);
        return;
    };
    stream.set_phase(.streaming);

    var parser = try MultipartParser.init(sys.gpa, boundary);
    defer parser.deinit();
    var scratch = std.heap.ArenaAllocator.init(sys.gpa);
    defer scratch.deinit();
    const chunked = head.transfer_encoding == .chunked;
    var chunkbuf: std.ArrayList(u8) = .empty;
    defer chunkbuf.deinit(sys.gpa);

    while (!cancel.canceled() and !parser.done) {
        if (chunked) {
            const size_line = r.takeDelimiterInclusive('\n') catch break;
            const trimmed = std.mem.trim(u8, size_line, "\r\n \t");
            const semi = std.mem.indexOfScalar(u8, trimmed, ';') orelse trimmed.len;
            const size = std.fmt.parseInt(usize, trimmed[0..semi], 16) catch break;
            if (size == 0) break; // last chunk
            try chunkbuf.resize(sys.gpa, size);
            r.readSliceAll(chunkbuf.items) catch break;
            r.discardAll(2) catch {}; // trailing CRLF
            try parser.feed(chunkbuf.items);
        } else {
            _ = r.peek(1) catch break;
            const buf = r.buffered();
            if (buf.len == 0) break;
            try parser.feed(buf);
            r.toss(buf.len);
        }
        const at: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
        while (parser.next_part()) |body| {
            handle_multipart_part(scratch.allocator(), stream, body, at);
            _ = scratch.reset(.retain_capacity);
        }
    }
}

// Parse one multipart part's JSON body and push its payload. `{}` (heartbeat) and a null payload
// (completion) push nothing; the loop ends when the server closes the stream.
fn handle_multipart_part(a: std.mem.Allocator, stream: *sse.SseStream, body: []const u8, at: i64) void {
    const trimmed = std.mem.trim(u8, body, " \r\n\t");
    if (trimmed.len == 0) return;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{}) catch return;
    if (v != .object) return;
    const payload = v.object.get("payload") orelse return; // heartbeat / no payload
    if (payload == .null) return;
    stream.push_copy("next", pretty(a, payload), at);
}

// The `boundary=` value from a `Content-Type: multipart/mixed` response head (quotes stripped), or
// null when the response isn't multipart/mixed.
fn multipart_boundary(head: std.http.Client.Response.Head, a: std.mem.Allocator) ?[]const u8 {
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "content-type")) continue;
        if (std.ascii.findIgnoreCasePos(h.value, 0, "multipart/mixed") == null) return null;
        const bi = std.ascii.findIgnoreCasePos(h.value, 0, "boundary=") orelse return null;
        var val = h.value[bi + "boundary=".len ..];
        if (std.mem.indexOfScalar(u8, val, ';')) |sc| val = val[0..sc];
        val = std.mem.trim(u8, val, " \t\"");
        if (val.len == 0) return null;
        return a.dupe(u8, val) catch null;
    }
    return null;
}

// A streaming multipart-body splitter, tolerant of arbitrary chunk boundaries. `feed` appends bytes;
// `next_part` yields each complete part's body (the bytes after that part's headers) as they arrive.
const MultipartParser = struct {
    a: std.mem.Allocator,
    delim: []const u8, // "--" ++ boundary (the dash-boundary)
    sep: []const u8, // CRLF ++ delim (the inter-part delimiter)
    buf: std.ArrayList(u8) = .empty,
    started: bool = false, // consumed the opening dash-boundary
    done: bool = false, // saw the close-delimiter
    pending: usize = 0, // bytes to drop (the last returned part) before finding the next

    fn init(a: std.mem.Allocator, boundary: []const u8) !MultipartParser {
        return .{
            .a = a,
            .delim = try std.fmt.allocPrint(a, "--{s}", .{boundary}),
            .sep = try std.fmt.allocPrint(a, "\r\n--{s}", .{boundary}),
        };
    }

    fn feed(self: *MultipartParser, bytes: []const u8) !void {
        try self.buf.appendSlice(self.a, bytes);
    }

    // The next complete part body, or null when none is fully buffered yet. The returned slice is
    // valid only until the next feed/next_part call.
    fn next_part(self: *MultipartParser) ?[]const u8 {
        if (self.done) return null;
        if (self.pending > 0) {
            self.drop(self.pending);
            self.pending = 0;
        }
        if (!self.started) {
            const i = std.mem.indexOf(u8, self.buf.items, self.delim) orelse return null;
            self.drop(i + self.delim.len);
            self.started = true;
        }
        if (self.buf.items.len < 2) return null;
        if (self.buf.items[0] == '-' and self.buf.items[1] == '-') { // close-delimiter
            self.done = true;
            return null;
        }
        const j = std.mem.indexOf(u8, self.buf.items, self.sep) orelse return null; // need the whole part
        var part = self.buf.items[0..j];
        if (std.mem.startsWith(u8, part, "\r\n")) part = part[2..]; // the CRLF after the delimiter
        self.pending = j + self.sep.len;
        return body_of(part);
    }

    // A part is `headers CRLF CRLF body`; with no header block the whole thing is the body.
    fn body_of(part: []const u8) []const u8 {
        if (std.mem.indexOf(u8, part, "\r\n\r\n")) |k| return part[k + 4 ..];
        return part;
    }

    fn drop(self: *MultipartParser, n: usize) void {
        const m = @min(n, self.buf.items.len);
        std.mem.copyForwards(u8, self.buf.items[0 .. self.buf.items.len - m], self.buf.items[m..]);
        self.buf.shrinkRetainingCapacity(self.buf.items.len - m);
    }

    fn deinit(self: *MultipartParser) void {
        self.a.free(self.delim);
        self.a.free(self.sep);
        self.buf.deinit(self.a);
    }
};

const testing = std.testing;

test "to_http_url maps ws/wss and passes http(s) through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("http://x/graphql", try to_http_url(a, "ws://x/graphql"));
    try testing.expectEqualStrings("https://x/graphql", try to_http_url(a, "wss://x/graphql"));
    try testing.expectEqualStrings("http://x/graphql", try to_http_url(a, "http://x/graphql"));
    try testing.expectEqualStrings("https://x:8443/gql", try to_http_url(a, "https://x:8443/gql"));
}

// A multipart/mixed body with boundary "-" (delimiter "---"): a heartbeat part then two payloads.
const MP_DOC =
    "---\r\n" ++
    "Content-Type: application/json\r\n\r\n{}\r\n" ++
    "---\r\n" ++
    "Content-Type: application/json\r\n\r\n{\"payload\":{\"data\":{\"c\":1}}}\r\n" ++
    "---\r\n" ++
    "Content-Type: application/json\r\n\r\n{\"payload\":{\"data\":{\"c\":2}}}\r\n" ++
    "-----\r\n";

fn collect_parts(a: std.mem.Allocator, p: *MultipartParser) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    while (p.next_part()) |body| try out.append(a, try a.dupe(u8, body));
    return out.toOwnedSlice(a);
}

test "MultipartParser splits parts fed whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = try MultipartParser.init(a, "-");
    defer p.deinit();
    try p.feed(MP_DOC);
    const parts = try collect_parts(a, &p);
    try testing.expectEqual(@as(usize, 3), parts.len);
    try testing.expectEqualStrings("{}", parts[0]);
    try testing.expectEqualStrings("{\"payload\":{\"data\":{\"c\":1}}}", parts[1]);
    try testing.expectEqualStrings("{\"payload\":{\"data\":{\"c\":2}}}", parts[2]);
    try testing.expect(p.done);
}

test "MultipartParser tolerates byte-at-a-time feeding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = try MultipartParser.init(a, "-");
    defer p.deinit();
    var count: usize = 0;
    for (MP_DOC) |b| {
        try p.feed(&.{b});
        while (p.next_part()) |_| count += 1;
    }
    try testing.expectEqual(@as(usize, 3), count);
    try testing.expect(p.done);
}

test "multipart_boundary reads the response Content-Type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "HTTP/1.1 200 OK\r\nContent-Type: multipart/mixed; boundary=\"-\"; subscriptionSpec=1.0\r\n\r\n";
    const head = try std.http.Client.Response.Head.parse(raw);
    try testing.expectEqualStrings("-", multipart_boundary(head, a).?);

    const raw2 = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n";
    const head2 = try std.http.Client.Response.Head.parse(raw2);
    try testing.expect(multipart_boundary(head2, a) == null);
}
