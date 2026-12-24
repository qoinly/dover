// dover.uuid: RFC 4122 v4 (random) and v7 (a 48-bit Unix-ms prefix, so ids sort by creation).
// Randomness from the OS CSPRNG; v7's timestamp is the host's clock (Host.time_ms).

const std = @import("std");
const talas = @import("talas");
const c = @import("common.zig");

pub fn register(eng: *talas.Engine) !void {
    const obj = try eng.make_object();
    try eng.set_property(obj, "v4", talas.Value.from_native(v4));
    try eng.set_property(obj, "v7", talas.Value.from_native(v7));
    try eng.set_property(obj, "uuid", talas.Value.from_native(v4)); // an alias of v4
    try eng.define_global("__uuid", obj);
}

pub fn v4(ctx: *anyopaque, _: talas.Value, _: []const talas.Value) talas.Value {
    var b: [16]u8 = undefined;
    c.fill_random(&b);
    return finish(c.host(ctx), &b, 0x40);
}

fn v7(ctx: *anyopaque, _: talas.Value, _: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    var b: [16]u8 = undefined;
    c.fill_random(&b);
    const ms: u48 = @truncate(@as(u64, @intCast(@max(h.time_ms, 0))));
    std.mem.writeInt(u48, b[0..6], ms, .big); // 48-bit big-endian timestamp prefix
    return finish(h, &b, 0x70);
}

// Stamp the version/variant bits and format 8-4-4-4-12.
fn finish(h: *talas.Host, b: *[16]u8, comptime version: u8) talas.Value {
    b[6] = (b[6] & 0x0f) | version;
    b[8] = (b[8] & 0x3f) | 0x80; // RFC 4122 variant
    const hex = std.fmt.bytesToHex(b.*, .lower);
    var out: [36]u8 = undefined;
    @memcpy(out[0..8], hex[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], hex[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], hex[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], hex[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], hex[20..32]);
    return h.make_string(&out) orelse talas.Value.undef;
}
