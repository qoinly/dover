const std = @import("std");

// HTTP/2 framing (RFC 7540 §4-6). Every frame is a 9-byte header + payload. This module owns the
// header codec plus the type / flag / settings / error constants; conn.zig drives the connection
// preface, SETTINGS handshake, streams, and flow control on top of it.

pub const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"; // client connection preface (RFC 7540 §3.5)
pub const header_len = 9;
pub const default_frame_size: u32 = 16384; // the spec minimum / initial SETTINGS_MAX_FRAME_SIZE

pub const FrameType = enum(u8) {
    data = 0x0,
    headers = 0x1,
    priority = 0x2,
    rst_stream = 0x3,
    settings = 0x4,
    push_promise = 0x5,
    ping = 0x6,
    goaway = 0x7,
    window_update = 0x8,
    continuation = 0x9,
    _,
};

// Frame flags overlap across frame types (same bit, different meaning), so they are grouped here.
pub const flag = struct {
    pub const end_stream: u8 = 0x1; // DATA, HEADERS
    pub const ack: u8 = 0x1; // SETTINGS, PING
    pub const end_headers: u8 = 0x4; // HEADERS, CONTINUATION, PUSH_PROMISE
    pub const padded: u8 = 0x8; // DATA, HEADERS, PUSH_PROMISE
    pub const priority: u8 = 0x20; // HEADERS
};

pub const Setting = enum(u16) {
    header_table_size = 0x1,
    enable_push = 0x2,
    max_concurrent_streams = 0x3,
    initial_window_size = 0x4,
    max_frame_size = 0x5,
    max_header_list_size = 0x6,
    _,
};

pub const ErrorCode = enum(u32) {
    no_error = 0x0,
    protocol_error = 0x1,
    internal_error = 0x2,
    flow_control_error = 0x3,
    settings_timeout = 0x4,
    stream_closed = 0x5,
    frame_size_error = 0x6,
    refused_stream = 0x7,
    cancel = 0x8,
    compression_error = 0x9,
    connect_error = 0xa,
    enhance_your_calm = 0xb,
    inadequate_security = 0xc,
    http_1_1_required = 0xd,
    _,
};

pub const Header = struct {
    length: u24, // payload length, excluding the 9-byte header
    type: FrameType,
    flags: u8 = 0,
    stream_id: u31, // 0 = connection-level

    pub fn encode(self: Header) [header_len]u8 {
        var b: [header_len]u8 = undefined;
        b[0] = @intCast((self.length >> 16) & 0xff);
        b[1] = @intCast((self.length >> 8) & 0xff);
        b[2] = @intCast(self.length & 0xff);
        b[3] = @backingInt(self.type);
        b[4] = self.flags;
        std.mem.writeInt(u32, b[5..9], @as(u32, self.stream_id), .big); // reserved bit stays 0
        return b;
    }

    pub fn decode(b: *const [header_len]u8) Header {
        return .{
            .length = (@as(u24, b[0]) << 16) | (@as(u24, b[1]) << 8) | @as(u24, b[2]),
            .type = @fromBackingInt(@intCast(b[3])),
            .flags = b[4],
            .stream_id = @intCast(std.mem.readInt(u32, b[5..9], .big) & 0x7fff_ffff),
        };
    }

    pub fn has(self: Header, f: u8) bool {
        return self.flags & f != 0;
    }
};

const testing = std.testing;

test "frame header round-trips and clears the reserved bit" {
    const h: Header = .{ .length = 0x123456, .type = .headers, .flags = flag.end_headers | flag.end_stream, .stream_id = 1 };
    const bytes = h.encode();
    // 24-bit length, type, flags, 31-bit stream id
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0x01, 0x05, 0x00, 0x00, 0x00, 0x01 }, &bytes);
    const back = Header.decode(&bytes);
    try testing.expectEqual(@as(u24, 0x123456), back.length);
    try testing.expectEqual(FrameType.headers, back.type);
    try testing.expect(back.has(flag.end_headers) and back.has(flag.end_stream));
    try testing.expectEqual(@as(u31, 1), back.stream_id);
}

test "decode masks the reserved high bit of the stream id" {
    // reserved bit set on the wire must be ignored (RFC 7540 §4.1)
    const bytes = [header_len]u8{ 0, 0, 0, @backingInt(FrameType.data), 0, 0x80, 0x00, 0x00, 0x05 };
    try testing.expectEqual(@as(u31, 5), Header.decode(&bytes).stream_id);
}
