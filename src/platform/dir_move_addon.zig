const std = @import("std");
const addon = @import("addon");
const dir_move = @import("dir_move.zig");

// The names an add-on keeps in the data folder, and those it binds to this device, for the
// pre-2.0 folder move (dir_move.zig). Optional: an add-on without them, and the stub, keep nothing
// there.
pub const names: []const []const u8 = if (@hasDecl(addon, "migrate_names")) addon.migrate_names else &.{};
pub const device: []const []const u8 = if (@hasDecl(addon, "migrate_device_names")) addon.migrate_device_names else &.{};
pub const extra: dir_move.Extra = .{ .names = names, .device = device };

comptime {
    for (names) |n| std.debug.assert(n.len > 0 and std.mem.indexOfAny(u8, n, "/\\") == null);
    // A device-bound entry is one of the add-on's entries.
    for (device) |d| {
        const listed = for (names) |n| {
            if (std.mem.eql(u8, n, d)) break true;
        } else false;
        std.debug.assert(listed);
    }
}

test "an add-on's files in the data folder move with Dover's, and Legacy's stay" {
    if (names.len == 0) return error.SkipZigTest;
    const Sys = @import("sys.zig").Sys;
    const test_dir = @import("../store/test_dir.zig");
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = .empty };
    const cwd = std.Io.Dir.cwd();
    var rb: [96]u8 = undefined;
    const root = test_dir.path(sys.io, "dir-move-addon", &rb);
    defer cwd.deleteTree(sys.io, root) catch {};
    var ob: [128]u8 = undefined;
    const old = try std.fmt.bufPrint(&ob, "{s}/Dover", .{root});
    var nb: [128]u8 = undefined;
    const new = try std.fmt.bufPrint(&nb, "{s}/app.usedover.dover", .{root});
    try cwd.createDirPath(sys.io, old);

    var pb: [256]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/dover.db", .{old}), .data = "legacy" });
    var fb: [64]u8 = undefined;
    for (names) |n| try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ old, file_for(n, &fb) }), .data = n });

    const r = dir_move.move(sys, old, new, .initOne(.data), extra, .move);
    try std.testing.expect(r.done);
    try std.testing.expectEqual(@as(u32, names.len), r.moved);
    for (names) |n| {
        const f = file_for(n, &fb);
        try cwd.access(sys.io, try std.fmt.bufPrint(&pb, "{s}/{s}", .{ new, f }), .{});
        try std.testing.expectError(error.FileNotFound, cwd.access(sys.io, try std.fmt.bufPrint(&pb, "{s}/{s}", .{ old, f }), .{}));
    }
    try cwd.access(sys.io, try std.fmt.bufPrint(&pb, "{s}/dover.db", .{old}), .{});

    // A build without the add-on made the new folder first: the add-on's start brings its files.
    var cb: [128]u8 = undefined;
    const old2 = try std.fmt.bufPrint(&cb, "{s}/Dover2", .{root});
    var c2: [128]u8 = undefined;
    const new2 = try std.fmt.bufPrint(&c2, "{s}/second", .{root});
    try cwd.createDirPath(sys.io, old2);
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/settings.toml", .{old2}), .data = "s" });
    var exact: u32 = 0;
    for (names) |n| {
        try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ old2, file_for(n, &fb) }), .data = n });
        if (n[n.len - 1] != '*') exact += 1;
    }
    try std.testing.expect(dir_move.move(sys, old2, new2, .initMany(&.{ .config, .data }), .{}, .move).done);
    try std.testing.expectEqual(exact, dir_move.sweep(sys, old2, new2, extra, .move).moved);
    for (names) |n| {
        if (n[n.len - 1] == '*') continue;
        try cwd.access(sys.io, try std.fmt.bufPrint(&pb, "{s}/{s}", .{ new2, n }), .{});
    }

    // A build without the add-on leaves them where they are.
    const plain = dir_move.move(sys, old, try std.fmt.bufPrint(&nb, "{s}/plain", .{root}), .initOne(.data), .{}, .move);
    try std.testing.expect(!plain.done);
}

test "a dev build's copy leaves what the add-on binds to this device, and takes the rest" {
    if (names.len == 0) return error.SkipZigTest;
    const Sys = @import("sys.zig").Sys;
    const test_dir = @import("../store/test_dir.zig");
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = .empty };
    const cwd = std.Io.Dir.cwd();
    var rb: [96]u8 = undefined;
    const root = test_dir.path(sys.io, "dir-move-addon-copy", &rb);
    defer cwd.deleteTree(sys.io, root) catch {};
    var ob: [128]u8 = undefined;
    const old = try std.fmt.bufPrint(&ob, "{s}/Dover", .{root});
    var nb: [128]u8 = undefined;
    const new = try std.fmt.bufPrint(&nb, "{s}/app.usedover.dover.dev", .{root});
    try cwd.createDirPath(sys.io, old);
    var pb: [256]u8 = undefined;
    var fb: [64]u8 = undefined;
    for (names) |n| try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ old, file_for(n, &fb) }), .data = n });

    const r = dir_move.move(sys, old, new, .initOne(.data), extra, .copy);
    try std.testing.expect(r.done);
    try std.testing.expectEqual(@as(u32, names.len - device.len), r.copied);
    for (names) |n| {
        const f = file_for(n, &fb);
        const bound = for (device) |d| {
            if (std.mem.eql(u8, d, n)) break true;
        } else false;
        // Every original stays for the release.
        try cwd.access(sys.io, try std.fmt.bufPrint(&pb, "{s}/{s}", .{ old, f }), .{});
        const there = if (cwd.access(sys.io, try std.fmt.bufPrint(&pb, "{s}/{s}", .{ new, f }), .{})) true else |_| false;
        try std.testing.expectEqual(!bound, there);
    }
}

// A file name the pattern matches: a trailing '*' stands for any suffix.
fn file_for(pattern: []const u8, buf: []u8) []const u8 {
    if (pattern[pattern.len - 1] != '*') return pattern;
    return std.fmt.bufPrint(buf, "{s}1", .{pattern[0 .. pattern.len - 1]}) catch unreachable;
}
