const std = @import("std");
const zigui = @import("zigui");

// Response meta formatters.

pub fn duration(arena: std.mem.Allocator, ms: u32) []const u8 {
    if (ms < 1000) return std.fmt.allocPrint(arena, "{d} ms", .{ms}) catch "";
    return std.fmt.allocPrint(arena, "{d:.2} s", .{@as(f64, @floatFromInt(ms)) / 1000}) catch "";
}

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

// "YYYY-MM-DD HH:MM:SS" in local time (share-image "Sent" stamp).
pub fn iso_datetime(arena: std.mem.Allocator, ms: i64) []const u8 {
    const l = zigui.napi.time.local(@divFloor(ms, 1000));
    std.debug.assert(l.month >= 1 and l.month <= 12);
    std.debug.assert(l.hour < 24);
    return std.fmt.allocPrint(arena, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(@max(l.year, 0))), l.month, l.mday, l.hour, l.min, l.sec,
    }) catch "";
}

// Epoch ms as "16 May 2026 · 10:08" for the saved-example banner, in local time.
pub fn saved_at(arena: std.mem.Allocator, ms: i64) []const u8 {
    const l = zigui.napi.time.local(@divFloor(ms, 1000));
    std.debug.assert(l.month >= 1 and l.month <= 12);
    std.debug.assert(l.hour < 24);
    return std.fmt.allocPrint(arena, "{d} {s} {d} · {d:0>2}:{d:0>2}", .{
        l.mday, months[l.month - 1], @as(u32, @intCast(@max(l.year, 0))), l.hour, l.min,
    }) catch "";
}

pub fn size(arena: std.mem.Allocator, bytes: u64) []const u8 {
    const b: f64 = @floatFromInt(bytes);
    if (bytes < 1024) return std.fmt.allocPrint(arena, "{d} B", .{bytes}) catch "";
    if (bytes < 1024 * 1024) return std.fmt.allocPrint(arena, "{d:.1} KB", .{b / 1024}) catch "";
    return std.fmt.allocPrint(arena, "{d:.2} MB", .{b / (1024 * 1024)}) catch "";
}

// The parts of a moment the history list groups and labels by, in local time. `day` counts
// local days since the epoch, so two moments fall on the same calendar day exactly when their
// `day` matches. `mon` is 0-11, an index into month_names.
pub const Local = struct { day: i64, wday: u8, mday: u8, mon: u8, hour: u8, min: u8 };

pub fn local(ms: i64) Local {
    const l = zigui.napi.time.local(@divFloor(ms, 1000));
    std.debug.assert(l.month >= 1 and l.month <= 12);
    std.debug.assert(l.wday < 7);
    return .{ .day = l.day, .wday = l.wday, .mday = l.mday, .mon = l.month - 1, .hour = l.hour, .min = l.min };
}

pub const month_names = months;
