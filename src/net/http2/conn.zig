const std = @import("std");
const frame = @import("frame.zig");
const hpack = @import("hpack.zig");
const transport = @import("../http/conn.zig");

// A single HTTP/2 request/response over one connection (enough for a gRPC unary call): send the
// preface + SETTINGS, open stream 1 with the request HEADERS (+ DATA), then read frames until the
// stream ends, reassembling status / headers / body / trailers. Streams are not multiplexed over
// a pooled connection. Drives frames over a transport.Session so the same code serves h2c
// (plaintext) and h2 over TLS (ALPN "h2").

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Response = struct {
    status: u16 = 0,
    headers: []const Header = &.{},
    trailers: []const Header = &.{}, // gRPC carries grpc-status/grpc-message here
    body: []const u8 = "",
};

const our_window: u32 = 8 << 20; // 8 MB receive window, so small responses never stall on flow control
const initial_window: u32 = 65535; // the protocol default our peer assumes until our SETTINGS arrive

// A brief spinlock (like conn.Cancel / SseStream.mu). Guards writes to the shared session when a bidi
// call has a reader thread acking frames while the send side writes DATA; uncontended in the
// single-threaded unary/server-stream path. std has no std.Thread.Mutex.
const SpinMutex = struct {
    mu: std.atomic.Mutex = .unlocked,
    fn lock(self: *SpinMutex) void {
        while (!self.mu.tryLock()) std.atomic.spinLoopHint();
    }
    fn unlock(self: *SpinMutex) void {
        self.mu.unlock();
    }
};

// A streaming reader for the response DATA: when set, each DATA payload is handed to `on_data` as it
// arrives (server/bidi-streaming gRPC) instead of being buffered into Response.body. Cancellation is
// external: shut the session down and the blocking read errors out.
pub const Sink = struct {
    ctx: *anyopaque,
    on_data: *const fn (ctx: *anyopaque, chunk: []const u8) void,
};

pub fn roundtrip(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    s: *transport.Session,
    req: []const hpack.Field,
    body: []const u8,
) !Response {
    return roundtrip_sink(gpa, arena, s, req, body, null);
}

// As roundtrip, but a non-null `sink` receives each response DATA chunk live (nothing is buffered into
// Response.body). Returns once the stream ends (END_STREAM + trailers) with the final status/trailers.
pub fn roundtrip_sink(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    s: *transport.Session,
    req: []const hpack.Field,
    body: []const u8,
    sink: ?Sink,
) !Response {
    const w = s.writer();
    var write_mu: SpinMutex = .{};

    // Client preface, our SETTINGS, and a connection-level window bump, then the request HEADERS (+
    // its single DATA). Single-threaded here, so the mutex is uncontended.
    try w.writeAll(frame.preface);
    try write_settings(w);
    try write_wu(w, 0, our_window - initial_window);
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(gpa);
    try hpack.encode(gpa, &block, req);
    var hflags: u8 = frame.flag.end_headers;
    if (body.len == 0) hflags |= frame.flag.end_stream;
    try write_frame(w, .{ .length = @intCast(block.items.len), .type = .headers, .flags = hflags, .stream_id = 1 }, block.items);
    if (body.len > 0)
        try write_frame(w, .{ .length = @intCast(body.len), .type = .data, .flags = frame.flag.end_stream, .stream_id = 1 }, body);
    try s.flush();

    return drain(gpa, arena, s, &write_mu, sink);
}

// A bidirectional or client-streaming call. Opens stream 1 with the request HEADERS (no END_STREAM)
// and spawns a reader thread that drains every incoming frame (acks, reply DATA to the sink,
// trailers) into `resp`/`err`. The caller then writes request messages with bidi_send and finishes
// with bidi_close (half-close + join). Both the reader and the sender write to the session, so every
// write goes through `write_mu`. The reader allocs into the caller-owned `read_arena` (arenas aren't
// thread-safe, so it must be distinct from any arena the sender touches); the response lives there
// and stays valid until the caller frees that arena.
pub const BidiConn = struct {
    gpa: std.mem.Allocator,
    s: *transport.Session,
    write_mu: SpinMutex = .{},
    read_arena: std.mem.Allocator,
    sink: Sink,
    thread: std.Thread = undefined,
    resp: Response = .{},
    err: ?anyerror = null,

    fn read_run(self: *BidiConn) void {
        self.resp = drain(self.gpa, self.read_arena, self.s, &self.write_mu, self.sink) catch |e| {
            self.err = e;
            return;
        };
    }
};

pub fn bidi_open(
    gpa: std.mem.Allocator,
    read_arena: std.mem.Allocator,
    s: *transport.Session,
    req: []const hpack.Field,
    sink: Sink,
) !*BidiConn {
    const bc = try gpa.create(BidiConn);
    errdefer gpa.destroy(bc);
    bc.* = .{ .gpa = gpa, .s = s, .read_arena = read_arena, .sink = sink };

    const w = s.writer();
    try w.writeAll(frame.preface);
    try write_settings(w);
    try write_wu(w, 0, our_window - initial_window);
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(gpa);
    try hpack.encode(gpa, &block, req);
    try write_frame(w, .{ .length = @intCast(block.items.len), .type = .headers, .flags = frame.flag.end_headers, .stream_id = 1 }, block.items);
    try s.flush();

    bc.thread = try std.Thread.spawn(.{}, BidiConn.read_run, .{bc});
    return bc;
}

// Write one already-5-byte-framed gRPC message as a DATA frame (not END_STREAM). Serialized against
// the reader's ack writes by write_mu, so it is safe to call from a different thread.
pub fn bidi_send(bc: *BidiConn, framed: []const u8) !void {
    const w = bc.s.writer();
    bc.write_mu.lock();
    defer bc.write_mu.unlock();
    try write_frame(w, .{ .length = @intCast(framed.len), .type = .data, .flags = 0, .stream_id = 1 }, framed);
    try bc.s.flush();
}

// Half-close the request stream (empty END_STREAM DATA) unless cancelled, then join the reader and
// return its response (or error). The response points into read_arena, which the caller still owns.
// Frees the connection handle either way.
pub fn bidi_close(bc: *BidiConn, cancelled: bool) !Response {
    if (!cancelled) {
        const w = bc.s.writer();
        bc.write_mu.lock();
        write_frame(w, .{ .length = 0, .type = .data, .flags = frame.flag.end_stream, .stream_id = 1 }, "") catch {};
        bc.s.flush() catch {};
        bc.write_mu.unlock();
    }
    bc.thread.join();
    const resp = bc.resp;
    const err = bc.err;
    bc.gpa.destroy(bc);
    if (err) |e| return e;
    return resp;
}

// The response read loop, shared by roundtrip_sink (single-threaded) and roundtrip_bidi (on a read
// thread). Reads frames until END_STREAM, acking SETTINGS/PING and replenishing flow-control windows
// (every such write goes through `write_mu`, which the bidi send loop also holds).
fn drain(gpa: std.mem.Allocator, arena: std.mem.Allocator, s: *transport.Session, write_mu: *SpinMutex, sink: ?Sink) !Response {
    const w = s.writer();
    const r = s.reader();
    var dec = hpack.Context.init(gpa);
    defer dec.deinit();
    var resp: Response = .{};
    var body_buf: std.ArrayList(u8) = .empty;
    var headers: std.ArrayList(Header) = .empty;
    var trailers: std.ArrayList(Header) = .empty;
    var have_headers = false; // a second HEADERS block on the stream is trailers
    var pending: std.ArrayList(u8) = .empty; // header block spanning HEADERS + CONTINUATION
    defer pending.deinit(gpa);
    var awaiting_continuation = false;

    while (true) {
        var hb: [frame.header_len]u8 = undefined;
        try r.readSliceAll(&hb);
        const fh = frame.Header.decode(&hb);
        if (fh.length > (16 << 20)) return error.Http2FrameTooBig;
        const payload = try arena.alloc(u8, fh.length);
        try r.readSliceAll(payload);

        if (awaiting_continuation and fh.type != .continuation) return error.Http2ExpectedContinuation;

        switch (fh.type) {
            .settings => if (!fh.has(frame.flag.ack)) {
                write_mu.lock();
                defer write_mu.unlock();
                try write_frame(w, .{ .length = 0, .type = .settings, .flags = frame.flag.ack, .stream_id = 0 }, "");
                try s.flush();
            },
            .headers => {
                try pending.appendSlice(gpa, header_block(fh, payload));
                if (fh.has(frame.flag.end_headers)) {
                    try absorb(&dec, arena, pending.items, &resp, &headers, &trailers, have_headers);
                    have_headers = true;
                    pending.clearRetainingCapacity();
                } else awaiting_continuation = true;
                if (fh.has(frame.flag.end_stream)) break;
            },
            .continuation => {
                try pending.appendSlice(gpa, payload);
                if (fh.has(frame.flag.end_headers)) {
                    try absorb(&dec, arena, pending.items, &resp, &headers, &trailers, have_headers);
                    have_headers = true;
                    pending.clearRetainingCapacity();
                    awaiting_continuation = false;
                }
            },
            .data => {
                const d = data_payload(fh, payload);
                if (sink) |sk| sk.on_data(sk.ctx, d) else try body_buf.appendSlice(arena, d);
                if (d.len > 0) { // replenish the windows we just consumed
                    write_mu.lock();
                    defer write_mu.unlock();
                    try write_wu(w, 0, @intCast(d.len));
                    try write_wu(w, fh.stream_id, @intCast(d.len));
                    try s.flush();
                }
                if (fh.has(frame.flag.end_stream)) break;
            },
            .ping => if (!fh.has(frame.flag.ack)) {
                write_mu.lock();
                defer write_mu.unlock();
                try write_frame(w, .{ .length = @intCast(payload.len), .type = .ping, .flags = frame.flag.ack, .stream_id = 0 }, payload);
                try s.flush();
            },
            .goaway => {
                if (payload.len >= 8 and std.mem.readInt(u32, payload[4..8], .big) != 0) return error.Http2GoAway;
            },
            .rst_stream => return error.Http2StreamReset,
            .window_update, .priority, .push_promise => {},
            else => {},
        }
    }

    resp.headers = try headers.toOwnedSlice(arena);
    resp.trailers = try trailers.toOwnedSlice(arena);
    resp.body = try body_buf.toOwnedSlice(arena);
    return resp;
}

// Decode a complete header block and route it to the response (first block) or trailers.
fn absorb(dec: *hpack.Context, arena: std.mem.Allocator, block: []const u8, resp: *Response, headers: *std.ArrayList(Header), trailers: *std.ArrayList(Header), is_trailers: bool) !void {
    var out: std.ArrayList(hpack.Field) = .empty;
    try hpack.decode(dec, arena, block, &out);
    for (out.items) |f| {
        if (!is_trailers and std.mem.eql(u8, f.name, ":status")) {
            resp.status = std.fmt.parseInt(u16, f.value, 10) catch 0;
        } else {
            const dst = if (is_trailers) trailers else headers;
            try dst.append(arena, .{ .name = f.name, .value = f.value });
        }
    }
}

// The header-block fragment inside a HEADERS frame, past any pad-length byte + PRIORITY block, and
// before the trailing padding.
fn header_block(fh: frame.Header, payload: []const u8) []const u8 {
    var lo: usize = 0;
    var hi: usize = payload.len;
    if (fh.has(frame.flag.padded) and payload.len > 0) {
        const pad = payload[0];
        lo = 1;
        if (hi >= 1 + pad) hi -= pad;
    }
    if (fh.has(frame.flag.priority) and hi >= lo + 5) lo += 5;
    return payload[lo..hi];
}

fn data_payload(fh: frame.Header, payload: []const u8) []const u8 {
    if (fh.has(frame.flag.padded) and payload.len > 0) {
        const pad = payload[0];
        const hi = if (payload.len >= 1 + pad) payload.len - pad else payload.len;
        return payload[1..hi];
    }
    return payload;
}

fn write_frame(w: *std.Io.Writer, fh: frame.Header, payload: []const u8) !void {
    try w.writeAll(&fh.encode());
    if (payload.len > 0) try w.writeAll(payload);
}

fn write_settings(w: *std.Io.Writer) !void {
    var p: [12]u8 = undefined;
    std.mem.writeInt(u16, p[0..2], @backingInt(frame.Setting.enable_push), .big);
    std.mem.writeInt(u32, p[2..6], 0, .big);
    std.mem.writeInt(u16, p[6..8], @backingInt(frame.Setting.initial_window_size), .big);
    std.mem.writeInt(u32, p[8..12], our_window, .big);
    try write_frame(w, .{ .length = p.len, .type = .settings, .flags = 0, .stream_id = 0 }, &p);
}

fn write_wu(w: *std.Io.Writer, stream_id: u31, increment: u32) !void {
    if (increment == 0) return;
    var p: [4]u8 = undefined;
    std.mem.writeInt(u32, &p, increment & 0x7fff_ffff, .big);
    try write_frame(w, .{ .length = 4, .type = .window_update, .flags = 0, .stream_id = stream_id }, &p);
}

const testing = std.testing;

// Runs only when a local h2c echo server happens to be up on :8480; otherwise it skips (the dial
// fails), like the other network tests.
test "h2c unary round-trip against a local echo server" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var timings: transport.Timings = .{};
    const s = transport.dial(testing.allocator, io, "127.0.0.1", 8480, false, null, .{}, &timings) catch return error.SkipZigTest;
    defer s.close(testing.allocator);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = [_]hpack.Field{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":authority", .value = "127.0.0.1:8480" },
        .{ .name = ":path", .value = "/echo" },
        .{ .name = "user-agent", .value = "dover-h2" },
        .{ .name = "content-type", .value = "application/json" },
    };
    const resp = try roundtrip(testing.allocator, a, s, &req, "hello-h2");
    try testing.expectEqual(@as(u16, 200), resp.status);
    try testing.expect(std.mem.indexOf(u8, resp.body, "\"proto\":\"HTTP/2.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp.body, "hello-h2") != null);
}
