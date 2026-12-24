const std = @import("std");
const hpack = @import("../http2/hpack.zig");
const http2 = @import("../http2/conn.zig");
const transport = @import("../http/conn.zig");
const build_options = @import("build_options");

/// Sent unless the call's metadata sets its own.
const user_agent = "dover-grpc/" ++ build_options.version;

// gRPC over HTTP/2 (https://github.com/grpc/grpc/blob/master/doc/PROTOCOL-HTTP2.md). A unary call
// is a POST to /package.Service/Method carrying one length-prefixed message, answered with one
// length-prefixed message plus a grpc-status in the HTTP/2 trailers. This layer does the framing +
// header/trailer handling on top of the http2 connection; protobuf encoding of the message bodies
// is the caller's (schema-driven, built with protobuf/wire).

pub const Status = struct { code: u32 = 0, message: []const u8 = "" };

pub const Response = struct {
    status: Status = .{},
    message: []const u8 = "", // the reply message body, length-prefix stripped
    headers: []const http2.Header = &.{},
    trailers: []const http2.Header = &.{},
};

pub const code = struct {
    pub const ok: u32 = 0;
    pub const unknown: u32 = 2;
    pub const unimplemented: u32 = 12;
};

// Perform a unary call. `message` is the already-protobuf-encoded request; `metadata` is extra
// request headers (lower-case names). Returns the reply, its grpc status, and headers/trailers.
pub fn unary(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    s: *transport.Session,
    authority: []const u8,
    scheme: []const u8,
    path: []const u8,
    message: []const u8,
    metadata: []const hpack.Field,
) !Response {
    var fields: std.ArrayList(hpack.Field) = .empty;
    defer fields.deinit(gpa);
    try fields.appendSlice(gpa, &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = scheme },
        .{ .name = ":authority", .value = authority },
        .{ .name = ":path", .value = path },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "te", .value = "trailers" },
        .{ .name = "grpc-encoding", .value = "identity" },
    });
    for (metadata) |m| try fields.append(gpa, m);
    if (!has_field(metadata, "user-agent")) try fields.append(gpa, .{ .name = "user-agent", .value = user_agent });

    // Length-prefixed framing: 1-byte compressed flag (0 = identity) + 4-byte big-endian length.
    const framed = try arena.alloc(u8, 5 + message.len);
    framed[0] = 0;
    std.mem.writeInt(u32, framed[1..5], @intCast(message.len), .big);
    @memcpy(framed[5..], message);

    const h2 = try http2.roundtrip(gpa, arena, s, fields.items, framed);

    var resp: Response = .{ .headers = h2.headers, .trailers = h2.trailers };
    // grpc-status lives in the trailers; a "trailers-only" error puts it in the initial headers.
    resp.status = read_status(h2.trailers) orelse read_status(h2.headers) orelse .{ .code = code.unknown, .message = "missing grpc-status" };
    if (h2.body.len >= 5) {
        const len = std.mem.readInt(u32, h2.body[1..5], .big);
        if (h2.body.len >= 5 + len) resp.message = h2.body[5 .. 5 + @as(usize, len)];
    }
    return resp;
}

// Server-streaming: send one request message, then hand each reply message to `on_msg` as it arrives
// (protobuf payload, length-prefix stripped). Returns the final grpc status once the stream ends.
// `on_msg` MUST consume/copy the bytes before returning (they point into a reused buffer). Cancel by
// shutting down the session: the blocking read errors out and this returns.
pub fn server_stream(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    s: *transport.Session,
    authority: []const u8,
    scheme: []const u8,
    path: []const u8,
    message: []const u8,
    metadata: []const hpack.Field,
    ctx: *anyopaque,
    on_msg: *const fn (ctx: *anyopaque, payload: []const u8) void,
) !Status {
    var fields: std.ArrayList(hpack.Field) = .empty;
    defer fields.deinit(gpa);
    try fields.appendSlice(gpa, &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = scheme },
        .{ .name = ":authority", .value = authority },
        .{ .name = ":path", .value = path },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "te", .value = "trailers" },
        .{ .name = "grpc-encoding", .value = "identity" },
    });
    for (metadata) |m| try fields.append(gpa, m);
    if (!has_field(metadata, "user-agent")) try fields.append(gpa, .{ .name = "user-agent", .value = user_agent });

    const framed = try arena.alloc(u8, 5 + message.len);
    framed[0] = 0;
    std.mem.writeInt(u32, framed[1..5], @intCast(message.len), .big);
    @memcpy(framed[5..], message);

    var re: Reassembler = .{ .gpa = gpa, .ctx = ctx, .on_msg = on_msg };
    defer re.buf.deinit(gpa);
    const h2 = try http2.roundtrip_sink(gpa, arena, s, fields.items, framed, .{ .ctx = &re, .on_data = Reassembler.feed });
    return read_status(h2.trailers) orelse read_status(h2.headers) orelse .{ .code = code.unknown, .message = "missing grpc-status" };
}

// Bidirectional / client-streaming: open the stream, then push request messages with bidi_send and
// finish with bidi_close. Each reply message is handed to `on_msg` (on the reader thread) as it
// arrives, identically to server_stream. `read_arena` is the reader's own arena (must not be touched
// by the sender); it holds the response until the caller frees it after bidi_close.
pub const BidiCall = struct {
    bc: *http2.BidiConn,
    re: *Reassembler,
    gpa: std.mem.Allocator,
};

pub fn bidi_open(
    gpa: std.mem.Allocator,
    read_arena: std.mem.Allocator,
    s: *transport.Session,
    authority: []const u8,
    scheme: []const u8,
    path: []const u8,
    metadata: []const hpack.Field,
    ctx: *anyopaque,
    on_msg: *const fn (ctx: *anyopaque, payload: []const u8) void,
) !BidiCall {
    var fields: std.ArrayList(hpack.Field) = .empty;
    defer fields.deinit(gpa);
    try fields.appendSlice(gpa, &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = scheme },
        .{ .name = ":authority", .value = authority },
        .{ .name = ":path", .value = path },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "te", .value = "trailers" },
        .{ .name = "grpc-encoding", .value = "identity" },
    });
    for (metadata) |m| try fields.append(gpa, m);
    if (!has_field(metadata, "user-agent")) try fields.append(gpa, .{ .name = "user-agent", .value = user_agent });

    const re = try gpa.create(Reassembler);
    errdefer gpa.destroy(re);
    re.* = .{ .gpa = gpa, .ctx = ctx, .on_msg = on_msg };
    const bc = try http2.bidi_open(gpa, read_arena, s, fields.items, .{ .ctx = re, .on_data = Reassembler.feed });
    return .{ .bc = bc, .re = re, .gpa = gpa };
}

// Frame one protobuf-encoded message and write it to the stream.
pub fn bidi_send(call: *BidiCall, message: []const u8) !void {
    const framed = try call.gpa.alloc(u8, 5 + message.len);
    defer call.gpa.free(framed);
    framed[0] = 0;
    std.mem.writeInt(u32, framed[1..5], @intCast(message.len), .big);
    @memcpy(framed[5..], message);
    try http2.bidi_send(call.bc, framed);
}

// Half-close (unless cancelled), join the reader, and return the final grpc status.
// The reassembler goes either way: http2's close frees its side even when the read failed.
pub fn bidi_close(call: *BidiCall, cancelled: bool) !Status {
    std.debug.assert(call.re.buf.items.len <= call.re.buf.capacity);
    std.debug.assert(call.re.gpa.ptr == call.gpa.ptr); // one allocator owns both halves
    const closed = http2.bidi_close(call.bc, cancelled);
    call.re.buf.deinit(call.gpa);
    call.gpa.destroy(call.re);
    const h2 = try closed;
    return read_status(h2.trailers) orelse read_status(h2.headers) orelse .{ .code = code.unknown, .message = "missing grpc-status" };
}

// Reassembles length-prefixed gRPC messages from arbitrary DATA chunks and emits each complete one.
fn has_field(fields: []const hpack.Field, name: []const u8) bool {
    for (fields) |f| if (std.ascii.eqlIgnoreCase(f.name, name)) return true;
    return false;
}

const Reassembler = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    ctx: *anyopaque,
    on_msg: *const fn (ctx: *anyopaque, payload: []const u8) void,

    fn feed(ctx_opaque: *anyopaque, chunk: []const u8) void {
        const self: *Reassembler = @ptrCast(@alignCast(ctx_opaque));
        self.buf.appendSlice(self.gpa, chunk) catch return;
        var off: usize = 0;
        while (self.buf.items.len - off >= 5) {
            const len = std.mem.readInt(u32, self.buf.items[off + 1 ..][0..4], .big);
            if (self.buf.items.len - off < 5 + len) break;
            self.on_msg(self.ctx, self.buf.items[off + 5 .. off + 5 + len]);
            off += 5 + len;
        }
        if (off > 0) {
            const rem = self.buf.items.len - off;
            std.mem.copyForwards(u8, self.buf.items[0..rem], self.buf.items[off..]);
            self.buf.shrinkRetainingCapacity(rem);
        }
    }
};

fn read_status(headers: []const http2.Header) ?Status {
    var found = false;
    var st: Status = .{};
    for (headers) |h| {
        if (std.mem.eql(u8, h.name, "grpc-status")) {
            st.code = std.fmt.parseInt(u32, h.value, 10) catch 0;
            found = true;
        } else if (std.mem.eql(u8, h.name, "grpc-message")) {
            st.message = h.value;
        }
    }
    return if (found) st else null;
}

// The live tests skip unless a local gRPC echo server is up on :8480.

const wire = @import("../protobuf/wire.zig");
const testing = std.testing;

test "gRPC unary echo round-trip" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var timings: transport.Timings = .{};
    const s = transport.dial(testing.allocator, io, "127.0.0.1", 8480, false, null, .{}, &timings) catch return error.SkipZigTest;
    defer s.close(testing.allocator);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // request message: { string text = 1 } = "hello"
    var msg: std.ArrayList(u8) = .empty;
    const w: wire.Writer = .{ .out = &msg, .a = a };
    try w.bytes_field(1, "hello");

    const resp = try unary(testing.allocator, a, s, "127.0.0.1:8480", "http", "/dover.Echo/Unary", msg.items, &.{});
    try testing.expectEqual(code.ok, resp.status.code);

    // reply message: { string text = 1 } = "echo: hello"
    var r: wire.Reader = .{ .buf = resp.message };
    const t = try r.tag();
    try testing.expectEqual(@as(u32, 1), t.field);
    try testing.expectEqualStrings("echo: hello", try r.bytes());
}

test "gRPC unary: request metadata reaches the server" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var timings: transport.Timings = .{};
    const s = transport.dial(testing.allocator, io, "127.0.0.1", 8480, false, null, .{}, &timings) catch return error.SkipZigTest;
    defer s.close(testing.allocator);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var msg: std.ArrayList(u8) = .empty;
    const w: wire.Writer = .{ .out = &msg, .a = a };
    try w.bytes_field(1, "hi");

    // The echo server appends "| x-test=<v>" and "| auth=<v>" to the reply when those headers arrive.
    const md = [_]hpack.Field{
        .{ .name = "x-test", .value = "dover-meta" },
        .{ .name = "authorization", .value = "Bearer tok123" },
    };
    const resp = try unary(testing.allocator, a, s, "127.0.0.1:8480", "http", "/dover.Echo/Unary", msg.items, &md);
    try testing.expectEqual(code.ok, resp.status.code);

    var r: wire.Reader = .{ .buf = resp.message };
    _ = try r.tag();
    const text = try r.bytes();
    try testing.expect(std.mem.indexOf(u8, text, "x-test=dover-meta") != null);
    try testing.expect(std.mem.indexOf(u8, text, "auth=Bearer tok123") != null);
}

// Collects reply messages (decoded { string text = 1 }) from the reader thread.
const Collect = struct {
    a: std.mem.Allocator,
    replies: std.ArrayList([]const u8) = .empty,
    fn on_msg(ctx: *anyopaque, payload: []const u8) void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        var rr: wire.Reader = .{ .buf = payload };
        _ = rr.tag() catch return;
        const txt = rr.bytes() catch return;
        self.replies.append(self.a, self.a.dupe(u8, txt) catch return) catch {};
    }
};

fn encode_text(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var msg: std.ArrayList(u8) = .empty;
    const w: wire.Writer = .{ .out = &msg, .a = a };
    try w.bytes_field(1, text);
    return msg.items;
}

test "gRPC client-streaming: send 3, half-close, one reply" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var timings: transport.Timings = .{};
    const s = transport.dial(testing.allocator, io, "127.0.0.1", 8480, false, null, .{}, &timings) catch return error.SkipZigTest;
    defer s.close(testing.allocator);

    var send_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer send_arena.deinit();
    var read_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer read_arena.deinit();
    const sa = send_arena.allocator();

    var coll: Collect = .{ .a = read_arena.allocator() };
    var call = try bidi_open(testing.allocator, read_arena.allocator(), s, "127.0.0.1:8480", "http", "/dover.Echo/ClientStream", &.{}, &coll, Collect.on_msg);
    try bidi_send(&call, try encode_text(sa, "a"));
    try bidi_send(&call, try encode_text(sa, "b"));
    try bidi_send(&call, try encode_text(sa, "c"));
    const st = try bidi_close(&call, false);
    try testing.expectEqual(code.ok, st.code);
    try testing.expectEqual(@as(usize, 1), coll.replies.items.len);
    try testing.expect(std.mem.indexOf(u8, coll.replies.items[0], "got 3") != null);
}

test "gRPC bidi-streaming: ping-pong echoes" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var timings: transport.Timings = .{};
    const s = transport.dial(testing.allocator, io, "127.0.0.1", 8480, false, null, .{}, &timings) catch return error.SkipZigTest;
    defer s.close(testing.allocator);

    var send_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer send_arena.deinit();
    var read_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer read_arena.deinit();
    const sa = send_arena.allocator();

    var coll: Collect = .{ .a = read_arena.allocator() };
    var call = try bidi_open(testing.allocator, read_arena.allocator(), s, "127.0.0.1:8480", "http", "/dover.Echo/BidiStream", &.{}, &coll, Collect.on_msg);
    try bidi_send(&call, try encode_text(sa, "one"));
    try bidi_send(&call, try encode_text(sa, "two"));
    const st = try bidi_close(&call, false);
    try testing.expectEqual(code.ok, st.code);
    try testing.expect(coll.replies.items.len >= 1); // server echoes each; at least the drained ones
}
