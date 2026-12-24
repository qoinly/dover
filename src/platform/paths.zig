const std = @import("std");
const builtin = @import("builtin");
const Sys = @import("sys.zig").Sys;

// Platform-standard app directories. Each resolver returns an owned absolute
// path and creates the directory if missing. A DOVER_HOME override puts every
// dir under one root so tests stay hermetic. Env values are fetched as owned
// copies (getAlloc) because Windows has no stable posix-style environ block to
// borrow from.

pub const Dir = enum { config, data, state, cache };

// The desktop folders are named after the app id (app.usedover.dover, or .dev for a dev build).
// Before 2.0 they were "Dover" (macOS, Windows) and "dover" (Linux): Dover Legacy's folder on
// every OS, since macOS and Windows ignore case. dir_move.zig carries Dover 2's own files across.
pub const APP_ID: []const u8 = @import("build_options").app_id;
pub const PREVIOUS_MAC_WIN = "Dover";
pub const PREVIOUS_XDG = "dover";
// A phone keeps the folder it had: its sandbox already belongs to this app alone.
const IOS_LEAF = "Dover";

comptime {
    std.debug.assert(APP_ID.len > 0);
    std.debug.assert(std.mem.indexOfAny(u8, APP_ID, "/\\") == null);
}

// Set by dir_move.zig when a pre-2.0 move couldn't put the new folder in place: this run keeps
// its files in the staging folder, so a fresh folder with defaults never competes with them.
const REDIRECT_MAX = 1024;
const Redirect = struct { buf: [REDIRECT_MAX]u8 = undefined, len: usize = 0 };
var redirects: std.EnumArray(Dir, Redirect) = .initFill(.{});

// False when the path is too long to hold; the caller keeps the files where they are then.
pub fn redirect(which: Dir, path: []const u8) bool {
    std.debug.assert(which != .cache);
    if (path.len == 0 or path.len > REDIRECT_MAX) return false;
    const r = redirects.getPtr(which);
    @memcpy(r.buf[0..path.len], path);
    r.len = path.len;
    return true;
}

pub fn clear_redirects() void {
    redirects = .initFill(.{});
}

// The directory path (owned by the caller), created if it does not exist.
pub fn dir(sys: Sys, which: Dir) ![]const u8 {
    const p = try compute(sys, which);
    std.Io.Dir.cwd().createDirPath(sys.io, p) catch |e| {
        sys.gpa.free(p);
        return e;
    };
    return p;
}

// A path to a named file inside `which`, with the directory ensured. Owned.
pub fn file(sys: Sys, which: Dir, name: []const u8) ![]const u8 {
    const d = try dir(sys, which);
    defer sys.gpa.free(d);
    return std.fs.path.join(sys.gpa, &.{ d, name });
}

// The directory path (owned by the caller), not created: for a reader that wants nothing
// written where nothing is yet (a CI run).
pub fn existing(sys: Sys, which: Dir) ![]const u8 {
    return compute(sys, which);
}

// The pre-2.0 folder for `which` (owned, not created), or null where nothing moved: under a
// DOVER_HOME override and on phones.
pub fn previous(sys: Sys, which: Dir) !?[]const u8 {
    if (try env_opt(sys.gpa, sys.env, "DOVER_HOME")) |home| {
        sys.gpa.free(home);
        return null;
    }
    return switch (builtin.os.tag) {
        .macos => try mac_dir(sys, which, PREVIOUS_MAC_WIN),
        .windows => try win_dir(sys, which, PREVIOUS_MAC_WIN),
        .linux => if (builtin.abi == .android) null else try xdg_dir(sys, which, PREVIOUS_XDG),
        else => null,
    };
}

fn compute(sys: Sys, which: Dir) ![]const u8 {
    if (try env_opt(sys.gpa, sys.env, "DOVER_HOME")) |home| {
        defer sys.gpa.free(home);
        return std.fs.path.join(sys.gpa, &.{ home, @tagName(which) });
    }
    const r = redirects.getPtr(which);
    if (r.len > 0) return sys.gpa.dupe(u8, r.buf[0..r.len]);
    return switch (builtin.os.tag) {
        .macos => mac_dir(sys, which, APP_ID),
        // An iOS app's HOME is its sandbox container, laid out like a macOS home.
        .ios => mac_dir(sys, which, IOS_LEAF),
        .windows => win_dir(sys, which, APP_ID),
        else => if (builtin.abi == .android) android_dir(sys, which) else xdg_dir(sys, which, APP_ID),
    };
}

// Android apps have no HOME/XDG; everything lives under the app-private internal
// storage dir (Context.getFilesDir, created by the framework before onCreate). The
// four dirs become subfolders of it so the on-disk layout matches the desktop code.
fn android_dir(sys: Sys, which: Dir) ![]const u8 {
    const zigui = @import("zigui");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = zigui.napi.device.files_dir(&buf);
    if (base.len == 0) return error.NoAppData;
    return std.fs.path.join(sys.gpa, &.{ base, @tagName(which) });
}

fn xdg_dir(sys: Sys, which: Dir, leaf: []const u8) ![]const u8 {
    const gpa = sys.gpa;
    const Info = struct { env: []const u8, fallback: []const []const u8 };
    const info: Info = switch (which) {
        .config => .{ .env = "XDG_CONFIG_HOME", .fallback = &.{".config"} },
        .data => .{ .env = "XDG_DATA_HOME", .fallback = &.{ ".local", "share" } },
        .state => .{ .env = "XDG_STATE_HOME", .fallback = &.{ ".local", "state" } },
        .cache => .{ .env = "XDG_CACHE_HOME", .fallback = &.{".cache"} },
    };
    if (try env_opt(gpa, sys.env, info.env)) |base| {
        defer gpa.free(base);
        return std.fs.path.join(gpa, &.{ base, leaf });
    }
    const home = (try env_opt(gpa, sys.env, "HOME")) orelse return error.NoHomeDir;
    defer gpa.free(home);
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    try parts.append(gpa, home);
    for (info.fallback) |seg| try parts.append(gpa, seg);
    try parts.append(gpa, leaf);
    return std.fs.path.join(gpa, parts.items);
}

fn mac_dir(sys: Sys, which: Dir, leaf: []const u8) ![]const u8 {
    const gpa = sys.gpa;
    const home = (try env_opt(gpa, sys.env, "HOME")) orelse return error.NoHomeDir;
    defer gpa.free(home);
    return switch (which) {
        .cache => std.fs.path.join(gpa, &.{ home, "Library", "Caches", leaf }),
        else => std.fs.path.join(gpa, &.{ home, "Library", "Application Support", leaf }),
    };
}

fn win_dir(sys: Sys, which: Dir, leaf: []const u8) ![]const u8 {
    const key = if (which == .cache) "LOCALAPPDATA" else "APPDATA";
    const base = (try env_opt(sys.gpa, sys.env, key)) orelse return error.NoAppData;
    defer sys.gpa.free(base);
    return std.fs.path.join(sys.gpa, &.{ base, leaf });
}

// An owned copy of the environment value, or null if unset. Caller frees.
// getPosix would be borrow-free on Linux, but it does not exist on Windows,
// where values live in the PEB as WTF-16 and must be converted anyway.
// An empty value counts as unset (the XDG base directory spec says so for XDG_*): used as a
// base, "" would make the data folder relative to the working directory.
fn env_opt(gpa: std.mem.Allocator, env: std.process.Environ, key: []const u8) error{OutOfMemory}!?[]const u8 {
    const v = env.getAlloc(gpa, key) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EnvironmentVariableMissing => return null,
        // Keys in this file are static ASCII, always valid WTF-8.
        error.InvalidWtf8 => return null,
    };
    if (v.len > 0) return v;
    gpa.free(v);
    return null;
}

test "desktop folders are named after the app id, and the pre-2.0 ones are not" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const vars = [_:null]?[*:0]const u8{ "HOME=/home/u", "XDG_STATE_HOME=/xdg/state" };
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = .{ .block = .{ .slice = &vars } },
    };
    const gpa = std.testing.allocator;
    const data = try existing(sys, .data);
    defer gpa.free(data);
    const old_data = (try previous(sys, .data)).?;
    defer gpa.free(old_data);
    const state = try existing(sys, .state);
    defer gpa.free(state);
    const cache = try existing(sys, .cache);
    defer gpa.free(cache);
    if (builtin.os.tag == .macos) {
        try std.testing.expectEqualStrings("/home/u/Library/Application Support/" ++ APP_ID, data);
        try std.testing.expectEqualStrings("/home/u/Library/Application Support/Dover", old_data);
        try std.testing.expectEqualStrings(data, state);
        try std.testing.expectEqualStrings("/home/u/Library/Caches/" ++ APP_ID, cache);
    } else {
        try std.testing.expectEqualStrings("/home/u/.local/share/" ++ APP_ID, data);
        try std.testing.expectEqualStrings("/home/u/.local/share/dover", old_data);
        try std.testing.expectEqualStrings("/xdg/state/" ++ APP_ID, state);
        try std.testing.expectEqualStrings("/home/u/.cache/" ++ APP_ID, cache);
    }
}

test "an empty XDG variable counts as unset" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const vars = [_:null]?[*:0]const u8{ "HOME=/home/u", "XDG_DATA_HOME=", "XDG_STATE_HOME=" };
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = .{ .block = .{ .slice = &vars } },
    };
    const data = try existing(sys, .data);
    defer std.testing.allocator.free(data);
    const state = try existing(sys, .state);
    defer std.testing.allocator.free(state);
    try std.testing.expectEqualStrings("/home/u/.local/share/" ++ APP_ID, data);
    try std.testing.expectEqualStrings("/home/u/.local/state/" ++ APP_ID, state);
}

test "a DOVER_HOME override has no pre-2.0 folder to move from" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const vars = [_:null]?[*:0]const u8{ "HOME=/home/u", "DOVER_HOME=/tmp/dh" };
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = .{ .block = .{ .slice = &vars } },
    };
    try std.testing.expectEqual(@as(?[]const u8, null), try previous(sys, .data));
    const data = try existing(sys, .data);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("/tmp/dh/data", data);
}
