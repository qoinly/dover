const std = @import("std");
const builtin = @import("builtin");
const Sys = @import("sys.zig").Sys;

// Writing a file so a crash or power cut leaves either the old contents or the new, never a
// partial file: for state the app reads back whole (the update record, a fragments library).

// To a temp file of its own (two Dovers writing at once don't share one), synced, then renamed
// over the target and the folder synced, so a crash leaves the old record or the new one.
pub fn write(sys: Sys, path: []const u8, bytes: []const u8) !void {
    std.debug.assert(path.len > 0);
    var rnd: [8]u8 = undefined;
    sys.io.random(&rnd);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tag = std.mem.readInt(u64, &rnd, .little);
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.{d}-{x:0>16}.tmp", .{ path, pid(), tag });
    std.debug.assert(tmp.len > path.len);
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.createFile(sys.io, tmp, .{ .exclusive = true });
    {
        errdefer cwd.deleteFile(sys.io, tmp) catch {};
        defer file.close(sys.io);
        try file.writeStreamingAll(sys.io, bytes);
        try file.sync(sys.io);
    }
    cwd.rename(tmp, cwd, path, sys.io) catch |err| {
        cwd.deleteFile(sys.io, tmp) catch {};
        return err;
    };
    sync_dir(sys, std.fs.path.dirname(path) orelse ".");
}

// A temp file write() left beside `path` when the app stopped mid-write,
// `<name>.<pid>-<16 hex digits>.tmp`, nothing else. Older than STALE_S, so a write another
// Dover is making right now is spared.
const STALE_S = 60;
const TAG_HEX = 16; // a u64 in hex, zero-padded

pub fn sweep(sys: Sys, path: []const u8) void {
    std.debug.assert(path.len > 0);
    const dir_path = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    std.debug.assert(base.len > 0);
    var dir = std.Io.Dir.cwd().openDir(sys.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(sys.io);
    const now = std.Io.Timestamp.now(sys.io, .real).nanoseconds;
    var it = dir.iterate();
    while (it.next(sys.io) catch return) |e| {
        if (e.kind != .file or !is_temp_of(e.name, base)) continue;
        const st = dir.statFile(sys.io, e.name, .{}) catch continue;
        if (now - st.mtime.nanoseconds < STALE_S * std.time.ns_per_s) continue;
        dir.deleteFile(sys.io, e.name) catch {};
    }
}

// `name` is `<base>.<digits>-<16 hex digits>.tmp`, the shape write() gives its temp files; a
// hand-named `<base>.2024-12.tmp` is not.
fn is_temp_of(name: []const u8, base: []const u8) bool {
    if (!std.mem.startsWith(u8, name, base) or !std.mem.endsWith(u8, name, ".tmp")) return false;
    if (name.len < base.len + ".0-0.tmp".len or name[base.len] != '.') return false;
    const mid = name[base.len + 1 .. name.len - ".tmp".len];
    const dash = std.mem.indexOfScalar(u8, mid, '-') orelse return false;
    const pid_part = mid[0..dash];
    const tag = mid[dash + 1 ..];
    if (pid_part.len == 0 or tag.len != TAG_HEX) return false;
    for (pid_part) |c| if (!std.ascii.isDigit(c)) return false;
    for (tag) |c| if (!std.ascii.isHex(c)) return false;
    std.debug.assert(name.len > base.len);
    return true;
}

// The rename itself reaches the disk only once the folder is synced. Windows has no folder sync.
fn sync_dir(sys: Sys, dir_path: []const u8) void {
    if (comptime builtin.os.tag == .windows) return;
    // Opened for reading: a plain open is O_PATH on Linux, and fsync on that fails with EBADF,
    // which a debug build treats as a bug and panics on.
    const dir = std.Io.Dir.cwd().openDir(sys.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(sys.io);
    const as_file: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    as_file.sync(sys.io) catch {};
}

pub fn pid() u64 {
    return switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

test "a write replaces the file whole and leaves no temp file beside it" {
    const test_dir = @import("../store/test_dir.zig");
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = .empty,
    };
    const cwd = std.Io.Dir.cwd();
    var rb: [96]u8 = undefined;
    const root = test_dir.path(sys.io, "durable-write", &rb);
    defer cwd.deleteTree(sys.io, root) catch {};
    try cwd.createDirPath(sys.io, root);
    var pb: [128]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "{s}/lib.graphql", .{root});
    try write(sys, p, "the first, longer version of the file");
    try write(sys, p, "second");
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("second", try cwd.readFile(sys.io, p, &buf));
    var dir = try cwd.openDir(sys.io, root, .{ .iterate = true });
    defer dir.close(sys.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(sys.io)) |e| : (n += 1) {
        try std.testing.expectEqualStrings("lib.graphql", e.name); // no temp file left over
    }
    try std.testing.expectEqual(@as(usize, 1), n);
}

test "only our own temp files beside the target are temp files" {
    try std.testing.expect(is_temp_of("update.state.4182-00000000009f3ac0.tmp", "update.state"));
    try std.testing.expect(!is_temp_of("update.state.4182-9f3ac01b.tmp", "update.state"));
    try std.testing.expect(!is_temp_of("fragments.graphql.2024-12.tmp", "fragments.graphql"));
    try std.testing.expect(!is_temp_of("update.state", "update.state"));
    try std.testing.expect(!is_temp_of("update.state.tmp", "update.state"));
    try std.testing.expect(!is_temp_of("update.state.notes-1.tmp", "update.state"));
    try std.testing.expect(!is_temp_of("update.statex.1-a.tmp", "update.state"));
    try std.testing.expect(!is_temp_of("other.graphql.1-a.tmp", "fragments.graphql"));
}

test "a sweep takes stale temp files of the target and leaves fresh ones and others" {
    const test_dir = @import("../store/test_dir.zig");
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = .empty,
    };
    const cwd = std.Io.Dir.cwd();
    var rb: [96]u8 = undefined;
    const root = test_dir.path(sys.io, "durable-sweep", &rb);
    defer cwd.deleteTree(sys.io, root) catch {};
    try cwd.createDirPath(sys.io, root);
    var dir = try cwd.openDir(sys.io, root, .{ .iterate = true });
    defer dir.close(sys.io);
    const stale = "lib.graphql.77-00000000000000ab.tmp";
    const fresh = "lib.graphql.78-00000000000000cd.tmp";
    const names = [_][]const u8{ "lib.graphql", stale, fresh, "notes.tmp" };
    for (names) |n| {
        try dir.writeFile(sys.io, .{ .sub_path = n, .data = "x" });
    }
    // Age one of ours past the minute; the other stays fresh, as a write in progress would.
    const old = std.Io.Timestamp.now(sys.io, .real).nanoseconds - 120 * std.time.ns_per_s;
    const f = try dir.openFile(sys.io, stale, .{ .mode = .read_write });
    const at: std.Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = old } };
    try f.setTimestamps(sys.io, .{ .access_timestamp = at, .modify_timestamp = at });
    f.close(sys.io);
    var pb: [128]u8 = undefined;
    sweep(sys, try std.fmt.bufPrint(&pb, "{s}/lib.graphql", .{root}));
    try std.testing.expectError(error.FileNotFound, dir.statFile(sys.io, stale, .{}));
    _ = try dir.statFile(sys.io, names[2], .{}); // fresh: maybe being written
    _ = try dir.statFile(sys.io, "lib.graphql", .{});
    _ = try dir.statFile(sys.io, "notes.tmp", .{}); // not ours
}
