const std = @import("std");
const zigui = @import("zigui");

// Environment identity colors, stored as a key ("green"), never a raw hex. Each key is a
// fixed mid-tone (the Tailwind 500 shade) that reads on light and dark backgrounds: an
// environment's color is its identity, not a themed accent, so no theme changes it.

pub const default_key: []const u8 = "slate";

pub const Swatch = struct { key: []const u8, hex: u32 };

pub const swatches = [_]Swatch{
    .{ .key = "slate", .hex = 0x64748b },
    .{ .key = "red", .hex = 0xef4444 },
    .{ .key = "orange", .hex = 0xf97316 },
    .{ .key = "amber", .hex = 0xf59e0b },
    .{ .key = "green", .hex = 0x22c55e },
    .{ .key = "teal", .hex = 0x14b8a6 },
    .{ .key = "sky", .hex = 0x0ea5e9 },
    .{ .key = "blue", .hex = 0x3b82f6 },
    .{ .key = "violet", .hex = 0x8b5cf6 },
    .{ .key = "fuchsia", .hex = 0xd946ef },
    .{ .key = "pink", .hex = 0xec4899 },
};

// The color for a stored key. Unknown / empty falls back to the default.
pub fn resolve(key: []const u8) zigui.Rgba {
    for (swatches) |s| if (std.mem.eql(u8, s.key, key)) return zigui.Rgba.from_hex(s.hex);
    return zigui.Rgba.from_hex(0x64748b); // slate
}

// The key as stored, or the default's for one this build does not know.
pub fn known(key: []const u8) []const u8 {
    for (swatches) |s| if (std.mem.eql(u8, s.key, key)) return s.key;
    return default_key;
}

// The color's name as a person reads it: "Green" for "green", the default's for an unknown key.
pub fn title(buf: *[16]u8, key: []const u8) []const u8 {
    const k = known(key);
    std.debug.assert(k.len > 0);
    std.debug.assert(k.len <= buf.len);
    @memcpy(buf[0..k.len], k);
    buf[0] = std.ascii.toUpper(buf[0]);
    return buf[0..k.len];
}

// The nth default color key, cycled (so freshly created environments differ).
pub fn nth_key(i: usize) []const u8 {
    return swatches[i % swatches.len].key;
}
