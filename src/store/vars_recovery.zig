const std = @import("std");
const builtin = @import("builtin");
const Sys = @import("../platform/sys.zig").Sys;
const keychain = @import("../platform/keychain.zig");
const VarStore = @import("VarStore.zig");
const test_dir = @import("test_dir.zig");

// Why a workspace's variables didn't open, and so what the user can do about it.
//   unavailable: the keychain can't give a key now (try again later; nothing to start over).
//   lost_key: the key that sealed them is gone from this device (Android: its Keystore key, as
//     after a backup restored on a new phone). Starting over makes a new key.
//   unreadable: this device's key doesn't open the file (a new key after a restore, a moved
//     data folder) or the file is damaged. Starting over keeps the key.
pub const Problem = enum { none, unavailable, lost_key, unreadable };

// Why the add-on can't restore yet, and the label of the action that clears the way.
pub const Blocker = struct { reason: []const u8, label: []const u8 };

// `held_elsewhere`: the add-on holds the key these variables are sealed under, so a failed
// open with this device's key is expected and the add-on opens them itself.
pub fn classify(err: anyerror, held_elsewhere: bool) Problem {
    const p: Problem = switch (err) {
        error.KeyLost => if (held_elsewhere) .none else .lost_key,
        error.AuthFailed => if (held_elsewhere) .none else .unreadable,
        error.BadFormat => .unreadable,
        else => .unavailable,
    };
    std.debug.assert(p != .none or held_elsewhere);
    std.debug.assert(p != .lost_key or err == error.KeyLost);
    return p;
}

// `stuck`: the keychain has failed STUCK_AFTER starts in a row on a device that can replace its
// key, so an unavailable store may be started over too (still only when the user asks).
pub fn can_start_over(p: Problem, stuck: bool) bool {
    return p == .lost_key or p == .unreadable or (p == .unavailable and stuck);
}

pub const STUCK_AFTER = 3;

// Only the keychain itself failing counts toward a start over: a full disk or a read error on the
// variables' file says nothing about the key, and the old key may still open that file.
pub fn counts_as_stuck(err: anyerror) bool {
    return err == error.KeychainUnavailable;
}
const BOOTS_FILE = "unavailable-starts";

// Counts this start as one more in a row where the variables were unavailable, and returns how
// many there have been. `vars_dir` is <data>/vars. Unreadable counts read as none.
pub fn count_unavailable_start(sys: Sys, vars_dir: []const u8) u32 {
    std.debug.assert(vars_dir.len > 0);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/" ++ BOOTS_FILE, .{vars_dir}) catch return 0;
    const cwd = std.Io.Dir.cwd();
    var buf: [16]u8 = undefined;
    const before: u32 = if (cwd.readFile(sys.io, path, &buf)) |got|
        std.fmt.parseInt(u32, std.mem.trim(u8, got, " \n"), 10) catch 0
    else |_|
        0;
    const n = before +| 1;
    var out: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&out, "{d}\n", .{n}) catch return n;
    cwd.createDirPath(sys.io, vars_dir) catch {};
    cwd.writeFile(sys.io, .{ .sub_path = path, .data = text }) catch {};
    std.debug.assert(n >= 1);
    return n;
}

// The variables opened: the next failure starts a new count.
pub fn clear_unavailable_starts(sys: Sys, vars_dir: []const u8) void {
    std.debug.assert(vars_dir.len > 0);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/" ++ BOOTS_FILE, .{vars_dir}) catch return;
    std.Io.Dir.cwd().deleteFile(sys.io, path) catch {};
}

// A toast for variables that didn't open; empty when there is nothing to say (the add-on
// opens them with a key it holds).
pub fn warning(p: Problem) []const u8 {
    return switch (p) {
        .none => "",
        .unavailable => "Variables are unavailable (keychain or variable store failed).",
        .lost_key, .unreadable => "Variables can't be opened on this device. " ++ where,
    };
}

const where = if (builtin.abi.isAndroid() or builtin.os.tag == .ios)
    "See Envs for what you can do."
else
    "See Variables for what you can do.";

const ASIDE = ".unreadable-";

// Moves the variable file at `path` aside as `<path>.unreadable-<ms>`, so a new one can start
// in its place. Never deletes: if the key comes back, the kept file opens again under its old
// name. No file is fine (nothing to keep).
pub fn set_aside(sys: Sys, path: []const u8, now_ms: i64) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(now_ms >= 0);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const aside = try std.fmt.bufPrint(&buf, "{s}" ++ ASIDE ++ "{d}", .{ path, now_ms });
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(sys.io, aside, .{})) |_| return error.PathAlreadyExists else |_| {}
    cwd.rename(path, cwd, aside, sys.io) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return e,
    };
}

// How many variable files were set aside next to `path` (the active workspace's file).
pub fn count_set_aside(sys: Sys, path: []const u8) usize {
    std.debug.assert(path.len > 0);
    const dir_path = std.fs.path.dirname(path) orelse return 0;
    const base = std.fs.path.basename(path);
    std.debug.assert(base.len > 0);
    var dir = std.Io.Dir.cwd().openDir(sys.io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(sys.io);
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(sys.io) catch null) |entry| {
        const name = entry.name;
        if (name.len <= base.len + ASIDE.len) continue;
        if (!std.mem.startsWith(u8, name, base)) continue;
        if (!std.mem.startsWith(u8, name[base.len..], ASIDE)) continue;
        n += 1;
    }
    return n;
}

const testing = std.testing;

test "a failed open is classed by what the user can do about it" {
    try testing.expectEqual(Problem.lost_key, classify(error.KeyLost, false));
    try testing.expectEqual(Problem.none, classify(error.KeyLost, true)); // the add-on's key
    try testing.expectEqual(Problem.unreadable, classify(error.AuthFailed, false));
    try testing.expectEqual(Problem.none, classify(error.AuthFailed, true));
    try testing.expectEqual(Problem.unreadable, classify(error.BadFormat, true));
    try testing.expectEqual(Problem.unavailable, classify(error.KeychainUnavailable, false));
    try testing.expect(can_start_over(.lost_key, false) and can_start_over(.unreadable, false));
    try testing.expect(!can_start_over(.unavailable, false) and !can_start_over(.none, true));
    try testing.expect(can_start_over(.unavailable, true));
    try testing.expect(counts_as_stuck(error.KeychainUnavailable));
    try testing.expect(!counts_as_stuck(error.NoSpaceLeft) and !counts_as_stuck(error.InputOutput));
}

test "unavailable starts are counted in a row, and an open clears the count" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const sys: Sys = .{ .gpa = testing.allocator, .io = io, .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-vars-starts", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(io, dir) catch {};
    try testing.expectEqual(@as(u32, 1), count_unavailable_start(sys, dir));
    try testing.expectEqual(@as(u32, 2), count_unavailable_start(sys, dir));
    try testing.expectEqual(@as(u32, STUCK_AFTER), count_unavailable_start(sys, dir));
    clear_unavailable_starts(sys, dir);
    try testing.expectEqual(@as(u32, 1), count_unavailable_start(sys, dir));
}

test "starting over keeps the unreadable file aside and opens empty under this device's key" {
    const gpa = testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const sys: Sys = .{ .gpa = gpa, .io = io, .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-recovery", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};

    // Sealed under one key (the old phone's), opened with another (this one's).
    var old_key = keychain.Fake{};
    var vs = try VarStore.open(sys, data, "ws_r", .{ .fake = &old_key });
    _ = try vs.add_var(.workspace, "", "", "token", "kept", true);
    const path = try gpa.dupe(u8, vs.path);
    defer gpa.free(path);
    const sealed = try cwd.readFileAlloc(sys.io, path, gpa, .unlimited);
    defer gpa.free(sealed);
    vs.deinit();

    var new_key = keychain.Fake{};
    const err = VarStore.open(sys, data, "ws_r", .{ .fake = &new_key });
    try testing.expectError(error.AuthFailed, err);
    try testing.expectEqual(Problem.unreadable, classify(error.AuthFailed, false));
    try testing.expectEqual(@as(usize, 0), count_set_aside(sys, path));

    try set_aside(sys, path, 1_700_000_000_000);
    try set_aside(sys, path, 1_700_000_000_001); // nothing left there: a no-op
    try testing.expectEqual(@as(usize, 1), count_set_aside(sys, path));
    var aside_buf: [256]u8 = undefined;
    const aside = try std.fmt.bufPrint(&aside_buf, "{s}.unreadable-1700000000000", .{path});
    const kept = try cwd.readFileAlloc(sys.io, aside, gpa, .unlimited);
    defer gpa.free(kept);
    try testing.expectEqualSlices(u8, sealed, kept); // set aside whole, never rewritten

    var fresh = try VarStore.open(sys, data, "ws_r", .{ .fake = &new_key });
    defer fresh.deinit();
    try testing.expectEqual(@as(usize, 0), fresh.variables.items.len);
    _ = try fresh.add_var(.workspace, "", "", "token", "new", true);
    var again = try VarStore.open(sys, data, "ws_r", .{ .fake = &new_key });
    defer again.deinit();
    try testing.expectEqual(@as(usize, 1), again.variables.items.len);

    // The old key still opens the kept file once it is put back.
    try cwd.rename(aside, cwd, path, sys.io);
    var back = try VarStore.open(sys, data, "ws_r", .{ .fake = &old_key });
    defer back.deinit();
    try testing.expectEqualStrings("kept", back.variables.items[0].value);
}
