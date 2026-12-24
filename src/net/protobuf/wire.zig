const std = @import("std");

// Protocol Buffers wire format (proto3, https://protobuf.dev/programming-guides/encoding/). This is
// the schema-agnostic layer: it reads and writes raw fields as (field number, wire type, value).
// Interpreting a field as a specific type (int32 vs sint32 vs a nested message) is the schema
// layer's job, so this stays a small, exact codec that the reflection/.proto machinery builds on.

pub const WireType = enum(u3) {
    varint = 0, // int32/64, uint32/64, sint32/64, bool, enum
    i64 = 1, // fixed64, sfixed64, double
    len = 2, // string, bytes, embedded messages, packed repeated
    sgroup = 3, // deprecated group start
    egroup = 4, // deprecated group end
    i32 = 5, // fixed32, sfixed32, float
    _,
};

pub const Tag = struct { field: u32, wire: WireType };

pub fn zigzag_encode(n: i64) u64 {
    const u: u64 = @bitCast(n);
    return (u << 1) ^ @as(u64, @bitCast(n >> 63));
}
pub fn zigzag_decode(u: u64) i64 {
    return @bitCast((u >> 1) ^ (~(u & 1) +% 1)); // (u >> 1) ^ -(u & 1)
}

pub fn append_varint(out: *std.ArrayList(u8), a: std.mem.Allocator, value: u64) !void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try out.append(a, @as(u8, @intCast(v & 0x7f)) | 0x80);
    try out.append(a, @intCast(v));
}

pub const Reader = struct {
    buf: []const u8,
    i: usize = 0,

    pub fn eof(self: *Reader) bool {
        return self.i >= self.buf.len;
    }
    pub fn varint(self: *Reader) !u64 {
        var value: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            if (self.i >= self.buf.len) return error.ProtoTruncated;
            const b = self.buf[self.i];
            self.i += 1;
            value |= @as(u64, b & 0x7f) << shift;
            if (b & 0x80 == 0) return value;
            shift += 7;
            if (shift > 63) return error.ProtoVarintOverflow;
        }
    }
    pub fn tag(self: *Reader) !Tag {
        const t = try self.varint();
        return .{ .field = @intCast(t >> 3), .wire = @fromBackingInt(@intCast(@as(u3, @truncate(t)))) };
    }
    pub fn bytes(self: *Reader) ![]const u8 {
        const len = try self.varint();
        if (self.i + len > self.buf.len) return error.ProtoTruncated;
        defer self.i += @intCast(len);
        return self.buf[self.i .. self.i + @as(usize, @intCast(len))];
    }
    pub fn fixed32(self: *Reader) !u32 {
        if (self.i + 4 > self.buf.len) return error.ProtoTruncated;
        defer self.i += 4;
        return std.mem.readInt(u32, self.buf[self.i..][0..4], .little);
    }
    pub fn fixed64(self: *Reader) !u64 {
        if (self.i + 8 > self.buf.len) return error.ProtoTruncated;
        defer self.i += 8;
        return std.mem.readInt(u64, self.buf[self.i..][0..8], .little);
    }
    // Consume and discard the value of a field of the given wire type (for unknown fields).
    pub fn skip(self: *Reader, wire: WireType) !void {
        switch (wire) {
            .varint => _ = try self.varint(),
            .i64 => _ = try self.fixed64(),
            .len => _ = try self.bytes(),
            .i32 => _ = try self.fixed32(),
            else => return error.ProtoUnsupportedWire, // groups not supported
        }
    }
};

pub const Writer = struct {
    out: *std.ArrayList(u8),
    a: std.mem.Allocator,

    pub fn tag(self: Writer, field: u32, wire: WireType) !void {
        try append_varint(self.out, self.a, (@as(u64, field) << 3) | @backingInt(wire));
    }
    pub fn varint_field(self: Writer, field: u32, value: u64) !void {
        try self.tag(field, .varint);
        try append_varint(self.out, self.a, value);
    }
    pub fn sint_field(self: Writer, field: u32, value: i64) !void {
        try self.varint_field(field, zigzag_encode(value));
    }
    pub fn bytes_field(self: Writer, field: u32, b: []const u8) !void {
        try self.tag(field, .len);
        try append_varint(self.out, self.a, b.len);
        try self.out.appendSlice(self.a, b);
    }
    pub fn fixed64_field(self: Writer, field: u32, value: u64) !void {
        try self.tag(field, .i64);
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, value, .little);
        try self.out.appendSlice(self.a, &buf);
    }
    pub fn fixed32_field(self: Writer, field: u32, value: u32) !void {
        try self.tag(field, .i32);
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, value, .little);
        try self.out.appendSlice(self.a, &buf);
    }
};

const testing = std.testing;

test "varint: canonical 150 -> 0x96 0x01" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try append_varint(&out, testing.allocator, 150);
    try testing.expectEqualSlices(u8, &.{ 0x96, 0x01 }, out.items);
    var r: Reader = .{ .buf = out.items };
    try testing.expectEqual(@as(u64, 150), try r.varint());
}

test "zigzag round-trips the canonical mapping" {
    try testing.expectEqual(@as(u64, 0), zigzag_encode(0));
    try testing.expectEqual(@as(u64, 1), zigzag_encode(-1));
    try testing.expectEqual(@as(u64, 2), zigzag_encode(1));
    try testing.expectEqual(@as(u64, 3), zigzag_encode(-2));
    try testing.expectEqual(@as(u64, 4294967294), zigzag_encode(2147483647));
    for ([_]i64{ 0, 1, -1, 2, -2, 123456789, -123456789, std.math.minInt(i64), std.math.maxInt(i64) }) |n| {
        try testing.expectEqual(n, zigzag_decode(zigzag_encode(n)));
    }
}

test "message: int32 a=1 =150 encodes to 08 96 01, string b=2 to 12 07 testing" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const w: Writer = .{ .out = &out, .a = testing.allocator };
    try w.varint_field(1, 150);
    try w.bytes_field(2, "testing");
    try testing.expectEqualSlices(u8, &.{ 0x08, 0x96, 0x01, 0x12, 0x07, 't', 'e', 's', 't', 'i', 'n', 'g' }, out.items);

    var r: Reader = .{ .buf = out.items };
    const t1 = try r.tag();
    try testing.expectEqual(@as(u32, 1), t1.field);
    try testing.expectEqual(WireType.varint, t1.wire);
    try testing.expectEqual(@as(u64, 150), try r.varint());
    const t2 = try r.tag();
    try testing.expectEqual(@as(u32, 2), t2.field);
    try testing.expectEqual(WireType.len, t2.wire);
    try testing.expectEqualStrings("testing", try r.bytes());
    try testing.expect(r.eof());
}

test "reader.skip walks past unknown fields of every wire type" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const w: Writer = .{ .out = &out, .a = testing.allocator };
    try w.varint_field(1, 999); // unknown varint
    try w.fixed64_field(2, 0x1122334455667788); // unknown i64
    try w.bytes_field(3, "skip me"); // unknown len
    try w.fixed32_field(4, 0xdeadbeef); // unknown i32
    try w.varint_field(5, 42); // the one we read

    var r: Reader = .{ .buf = out.items };
    while (!r.eof()) {
        const t = try r.tag();
        if (t.field == 5) {
            try testing.expectEqual(@as(u64, 42), try r.varint());
        } else try r.skip(t.wire);
    }
}
