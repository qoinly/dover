const std = @import("std");

// WebSocket framing (RFC 6455 §5). A frame is FIN + opcode + a masked/length-prefixed payload. The
// client MUST mask every frame it sends (a 4-byte key XOR'd over the payload); the server MUST NOT
// mask, though it is unmasked defensively if it does. This layer is the schema-agnostic codec;
// message reassembly (continuation frames), ping/pong, and the close handshake live in ws.zig.

pub const max_payload: u64 = 16 << 20; // reject frames larger than this (a runaway/hostile peer)

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xa,
    _,

    pub fn is_control(self: Opcode) bool {
        return @backingInt(self) & 0x8 != 0;
    }
};

pub const Frame = struct {
    fin: bool,
    rsv1: bool, // permessage-deflate: set on the first frame of a compressed message
    opcode: Opcode,
    payload: []const u8, // owned by the caller's allocator (read) / borrowed (encode input)
};

// Encode a client frame: FIN set (no fragmentation on send), MASK set, `payload` masked with `mask`.
pub fn encode(out: *std.ArrayList(u8), a: std.mem.Allocator, opcode: Opcode, payload: []const u8, mask: [4]u8) !void {
    try out.append(a, 0x80 | @as(u8, @backingInt(opcode))); // FIN + opcode
    const len = payload.len;
    if (len < 126) {
        try out.append(a, 0x80 | @as(u8, @intCast(len))); // MASK + 7-bit len
    } else if (len <= 0xffff) {
        try out.append(a, 0x80 | 126);
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, @intCast(len), .big);
        try out.appendSlice(a, &b);
    } else {
        try out.append(a, 0x80 | 127);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, len, .big);
        try out.appendSlice(a, &b);
    }
    try out.appendSlice(a, &mask);
    const base = out.items.len;
    try out.appendSlice(a, payload);
    for (out.items[base..], 0..) |*byte, i| byte.* ^= mask[i % 4];
}

// Read one frame off the wire. Payload is allocated in `a` (unmasked). Blocks on the reader; a shut
// socket (cancellation) surfaces as a read error.
pub fn read(r: *std.Io.Reader, a: std.mem.Allocator) !Frame {
    var h: [2]u8 = undefined;
    try r.readSliceAll(&h);
    const fin = h[0] & 0x80 != 0;
    const rsv1 = h[0] & 0x40 != 0;
    const opcode: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(h[0]))));
    const masked = h[1] & 0x80 != 0;
    var len: u64 = h[1] & 0x7f;
    if (len == 126) {
        var b: [2]u8 = undefined;
        try r.readSliceAll(&b);
        len = std.mem.readInt(u16, &b, .big);
    } else if (len == 127) {
        var b: [8]u8 = undefined;
        try r.readSliceAll(&b);
        len = std.mem.readInt(u64, &b, .big);
    }
    if (len > max_payload) return error.WsFrameTooBig;
    var mask: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) try r.readSliceAll(&mask);
    const payload = try a.alloc(u8, @intCast(len));
    try r.readSliceAll(payload);
    if (masked) for (payload, 0..) |*byte, i| {
        byte.* ^= mask[i % 4];
    };
    return .{ .fin = fin, .rsv1 = rsv1, .opcode = opcode, .payload = payload };
}

const testing = std.testing;

test "encode masks the payload and sets FIN" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const mask: [4]u8 = .{ 0x37, 0xfa, 0x21, 0x3d };
    try encode(&out, testing.allocator, .text, "Hello", mask);
    // RFC 6455 §5.7 example: masked "Hello" = 0x7f 0x9f 0x4d 0x51 0x58.
    try testing.expectEqual(@as(u8, 0x81), out.items[0]); // FIN + text
    try testing.expectEqual(@as(u8, 0x80 | 5), out.items[1]); // MASK + len 5
    try testing.expectEqualSlices(u8, &mask, out.items[2..6]);
    try testing.expectEqualSlices(u8, &.{ 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, out.items[6..11]);
}

test "read round-trips an encoded frame (unmasked payload back out)" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try encode(&buf, testing.allocator, .binary, "round trip payload", .{ 1, 2, 3, 4 });

    var r: std.Io.Reader = .fixed(buf.items);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const f = try read(&r, arena.allocator());
    try testing.expect(f.fin);
    try testing.expectEqual(Opcode.binary, f.opcode);
    try testing.expectEqualStrings("round trip payload", f.payload);
}

test "read decodes a two-byte and eight-byte extended length" {
    inline for (.{ 200, 70000 }) |n| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        const payload = try testing.allocator.alloc(u8, n);
        defer testing.allocator.free(payload);
        for (payload, 0..) |*b, i| b.* = @intCast(i & 0xff);
        try encode(&buf, testing.allocator, .binary, payload, .{ 9, 8, 7, 6 });

        var r: std.Io.Reader = .fixed(buf.items);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const f = try read(&r, arena.allocator());
        try testing.expectEqual(@as(usize, n), f.payload.len);
        try testing.expectEqualSlices(u8, payload, f.payload);
    }
}

test "control opcodes report as control" {
    try testing.expect(Opcode.close.is_control());
    try testing.expect(Opcode.ping.is_control());
    try testing.expect(!Opcode.text.is_control());
}
