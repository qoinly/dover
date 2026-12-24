const std = @import("std");
const builtin = @import("builtin");
const Sys = @import("sys.zig").Sys;
const paths = @import("paths.zig");

// The one-time move from the pre-2.0 folders to the app-id folders (see paths.zig).
//
// A release build moves the files. A dev build copies them and leaves the originals, so a dev
// build run first never takes a real install's data away from the release that comes later.
//
// The old folder is shared with Dover Legacy (dover.db, master.key, attachments, exports,
// logs, workspaces/<uuid>/plugins), so only the entries Dover 2 writes are moved, and nothing
// else in it is touched. It runs once: when the new folder already exists there is nothing to
// do. Entries go into a staging folder next to the new one, which is renamed into place at the
// end, so a start that stops part way leaves every entry whole in one folder or the other and
// the next start finishes the job. If that rename keeps failing, this run uses the staging
// folder and the next start tries again. No move replaces anything: a name already taken stays
// where it is, and is logged.

const log = std.log.scoped(.dir_move);
// A log line names a folder by its last two parts: the full path holds the user's name.
const tail = @import("log_safe.zig").path_tail;

pub const Kinds = std.EnumSet(paths.Dir);

const Mode = enum {
    whole,
    // Legacy keeps workspaces/<uuid>/plugins in the same folder name, so the workspaces move
    // one by one and Legacy's stay.
    children,
};

const Spec = struct {
    name: []const u8,
    kinds: Kinds,
    mode: Mode = .whole,
};

const config: Kinds = .initOne(.config);
const data: Kinds = .initOne(.data);
const state: Kinds = .initOne(.state);

// Temporary files (*.tmp, .export.tmp) are not carried. The names an add-on keeps in the data
// folder come from the add-on (see Extra).
const specs = [_]Spec{
    .{ .name = "settings.toml", .kinds = config },
    .{ .name = "workspaces.toml", .kinds = config },
    .{ .name = "client_certs.toml", .kinds = config },
    .{ .name = "themes", .kinds = config },

    .{ .name = "workspaces", .kinds = data, .mode = .children },
    .{ .name = "vars", .kinds = data },
    .{ .name = "fonts", .kinds = data },
    .{ .name = "trash", .kinds = data },
    .{ .name = "file_consent", .kinds = data },
    .{ .name = "key.bin", .kinds = data },

    .{ .name = "history.toml", .kinds = state },
    .{ .name = "pins.toml", .kinds = state },
    .{ .name = "session.toml", .kinds = state },
    .{ .name = "variant_locks.toml", .kinds = state },
    .{ .name = "drafts", .kinds = state },
};

pub const Transfer = enum { move, copy };

// What an add-on keeps in the data folder, each entry carried whole; a name ending in '*' matches
// every name it begins. `device` names the entries an add-on binds to this device: a copy leaves
// them behind, so a dev build copying a real install's files sets itself up as a device of its
// own instead of acting as the same one. A move takes them like the rest.
pub const Extra = struct {
    names: []const []const u8 = &.{},
    device: []const []const u8 = &.{},
};

const STAGING_SUFFIX = ".moving";
// Written once the add-on's names were looked for: a copy left in the old folder must not come
// back after the user deletes it from the new one.
const SWEPT_MARKER = ".addon-names-swept";
const RENAME_TRIES = 5;
const PART_SUFFIX = ".part";
const WORKSPACE_FILE = "workspace.toml";

pub const Report = struct {
    moved: u32 = 0,
    copied: u32 = 0, // copied: a dev build, or across file systems; the original stays behind
    kept: u32 = 0, // left in the old folder: the name is taken in the new one
    failed: u32 = 0,
    done: bool = false, // the new folder is in place
    stuck: bool = false, // the staging folder couldn't be renamed into place; it holds the files
};

// Tests make the final rename fail, as a virus scanner holding the folder would.
pub var fail_final_rename_for_test = false;

// Called once at desktop start, before anything resolves a folder. A failure is logged and the
// app goes on: the old files stay where they are.
pub fn run(sys: Sys, extra: Extra) void {
    paths.clear_redirects();
    const transfer: Transfer = if (std.mem.endsWith(u8, paths.APP_ID, ".dev")) .copy else .move;
    const Pair = struct { old: []const u8, new: []const u8, kinds: Kinds };
    var pairs: [3]Pair = undefined;
    var n: usize = 0;
    defer for (pairs[0..n]) |p| {
        sys.gpa.free(p.old);
        sys.gpa.free(p.new);
    };
    // macOS and Windows keep config, data and state in one folder; Linux has three.
    for ([_]paths.Dir{ .config, .data, .state }) |which| {
        const old = (paths.previous(sys, which) catch |e| {
            log.err("old {s} folder: {s}", .{ @tagName(which), @errorName(e) });
            return;
        }) orelse return;
        const new = paths.existing(sys, which) catch |e| {
            sys.gpa.free(old);
            log.err("{s} folder: {s}", .{ @tagName(which), @errorName(e) });
            return;
        };
        const same = for (pairs[0..n]) |*p| {
            if (std.mem.eql(u8, p.old, old) and std.mem.eql(u8, p.new, new)) break p;
        } else null;
        if (same) |p| {
            p.kinds.insert(which);
            sys.gpa.free(old);
            sys.gpa.free(new);
        } else {
            pairs[n] = .{ .old = old, .new = new, .kinds = .initOne(which) };
            n += 1;
        }
    }
    std.debug.assert(n >= 1 and n <= pairs.len);
    for (pairs[0..n]) |p| {
        const r = move(sys, p.old, p.new, p.kinds, extra, transfer);
        if (r.stuck) {
            var buf: [1024]u8 = undefined;
            const staging = std.fmt.bufPrint(&buf, "{s}" ++ STAGING_SUFFIX, .{p.new}) catch continue;
            var it = p.kinds.iterator();
            while (it.next()) |which| {
                if (!paths.redirect(which, staging)) log.err("{s} is too long a path to use", .{tail(staging)});
            }
            continue;
        }
        if (p.kinds.contains(.data)) _ = sweep(sys, p.old, p.new, extra, transfer);
    }
}

// After `move`, until it has run once: an add-on's files a build without that add-on left in the
// old folder when it made the new one. Only the add-on's exact names are looked at, a stat or
// two each, and each is carried under the same rules as in `move`. A name ending in '*' needs a
// folder scan, so it is left to the first move.
pub fn sweep(sys: Sys, old: []const u8, new: []const u8, extra: Extra, transfer: Transfer) Report {
    var r: Report = .{};
    if (extra.names.len == 0 or !exists(sys, old) or !exists(sys, new)) return r;
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const marker = join(a, new, SWEPT_MARKER) orelse return r;
    if (exists(sys, marker)) {
        r.done = true;
        return r;
    }
    for (extra.names) |name| {
        if (name[name.len - 1] == '*') continue;
        if (left_behind(name, extra, transfer)) continue;
        const from = join(a, old, name) orelse continue;
        const st = std.Io.Dir.cwd().statFile(sys.io, from, .{ .follow_symlinks = false }) catch continue;
        const to = join(a, new, name) orelse continue;
        if (exists(sys, to)) continue;
        const before = r.moved + r.copied;
        carry_one(sys, a, from, to, st.kind, transfer, &r);
        if (r.moved + r.copied > before) log.info("carried the add-on's {s} over from {s}", .{ name, tail(old) });
    }
    // A failure is tried again at the next start.
    if (r.failed == 0) {
        std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = marker, .data = "1\n" }) catch |e|
            log.warn("can't write {s}: {s}", .{ tail(marker), @errorName(e) });
    }
    r.done = true;
    return r;
}

// Move (or copy) Dover 2's entries for `kinds` from `old` into `new`, if `new` is not there yet.
pub fn move(sys: Sys, old: []const u8, new: []const u8, kinds: Kinds, extra: Extra, transfer: Transfer) Report {
    std.debug.assert(!std.mem.eql(u8, old, new));
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Report = .{};
    const staging = std.mem.concat(a, u8, &.{ new, STAGING_SUFFIX }) catch return r;

    if (exists(sys, new)) {
        // A run that couldn't rename the staging folder into place: fold what it holds in.
        if (exists(sys, staging)) drain(sys, a, staging, new, extra, &r);
        r.done = true;
        return r;
    }
    if (!exists(sys, staging)) {
        if (!holds_ours(sys, a, old, kinds, extra, transfer)) return r;
        log.info("{s} Dover's files from {s} to {s}", .{ if (transfer == .move) "moving" else "copying", tail(old), tail(new) });
        if (std.fs.path.dirname(staging)) |parent| std.Io.Dir.cwd().createDirPath(sys.io, parent) catch {};
        std.Io.Dir.cwd().createDir(sys.io, staging, .default_dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => {
                log.err("can't make {s}: {s}; the files stay in {s}", .{ tail(staging), @errorName(e), tail(old) });
                return r;
            },
        };
    } else {
        log.info("resuming the move from {s} to {s}", .{ tail(old), tail(new) });
    }

    carry(sys, a, old, staging, kinds, extra, transfer, &r);
    drop_parts(sys, a, staging);

    if (put_in_place(sys, staging, new)) {
        r.done = true;
    } else |e| {
        if (exists(sys, new)) {
            drain(sys, a, staging, new, extra, &r);
            r.done = true;
        } else {
            log.warn("can't rename {s} to {s}: {s}; this run uses {s} and the next start tries again", .{ tail(staging), tail(new), @errorName(e), tail(staging) });
            r.stuck = true;
        }
    }
    log.info("{s}: {d} moved, {d} copied, {d} left in place, {d} failed", .{ tail(new), r.moved, r.copied, r.kept, r.failed });
    return r;
}

// A virus scanner or a search indexer can hold a new folder open for a moment, so the rename is
// tried a few times before this run gives up on it.
fn put_in_place(sys: Sys, staging: []const u8, new: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var wait_ms: i64 = 50;
    var tries: u32 = 1;
    while (true) : (tries += 1) {
        const result = if (builtin.is_test and fail_final_rename_for_test)
            error.AccessDenied
        else
            std.Io.Dir.renamePreserve(cwd, staging, cwd, new, sys.io);
        result catch |e| {
            if (e == error.PathAlreadyExists or tries == RENAME_TRIES or exists(sys, new)) return e;
            if (!(builtin.is_test and fail_final_rename_for_test)) {
                sys.io.sleep(.fromMilliseconds(wait_ms), .awake) catch {};
            }
            wait_ms *= 2;
            continue;
        };
        return;
    }
}

fn carry(sys: Sys, a: std.mem.Allocator, old: []const u8, staging: []const u8, kinds: Kinds, extra: Extra, transfer: Transfer, r: *Report) void {
    const entries = list(sys, a, old) catch |e| {
        if (e != error.FileNotFound) log.err("can't list {s}: {s}", .{ tail(old), @errorName(e) });
        return;
    };
    for (entries) |e| {
        const spec = match(e.name, kinds, extra.names) orelse continue;
        if (left_behind(e.name, extra, transfer)) continue;
        const from = join(a, old, e.name) orelse continue;
        const to = join(a, staging, e.name) orelse continue;
        switch (spec.mode) {
            .whole => carry_one(sys, a, from, to, e.kind, transfer, r),
            .children => if (e.kind == .directory) move_children(sys, a, from, to, transfer, r),
        }
    }
}

fn move_children(sys: Sys, a: std.mem.Allocator, from: []const u8, to: []const u8, transfer: Transfer, r: *Report) void {
    std.Io.Dir.cwd().createDir(sys.io, to, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => {
            log.err("can't make {s}: {s}", .{ tail(to), @errorName(e) });
            r.failed += 1;
            return;
        },
    };
    const children = list(sys, a, from) catch |e| {
        log.err("can't list {s}: {s}", .{ tail(from), @errorName(e) });
        r.failed += 1;
        return;
    };
    for (children) |c| {
        const src = join(a, from, c.name) orelse continue;
        if (stays(sys, a, src, c)) continue;
        const dst = join(a, to, c.name) orelse continue;
        carry_one(sys, a, src, dst, c.kind, transfer, r);
    }
}

// A child of workspaces/ that isn't Dover 2's: one of Legacy's per-workspace folders, or a file
// the desktop shell drops in any folder it shows. Legacy names its folders by UUID and keeps only
// plugins/ in them; a Dover 2 workspace always has its manifest, and its folder name is a slug.
fn stays(sys: Sys, a: std.mem.Allocator, path: []const u8, e: Listed) bool {
    for ([_][]const u8{ ".DS_Store", "Thumbs.db", "desktop.ini" }) |junk| {
        if (std.mem.eql(u8, e.name, junk)) return true;
    }
    if (e.kind != .directory or !is_uuid(e.name)) return false;
    const manifest = join(a, path, WORKSPACE_FILE) orelse return true;
    return !exists(sys, manifest);
}

fn is_uuid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        else => if (!std.ascii.isHex(c)) return false,
    };
    return true;
}

fn carry_one(sys: Sys, a: std.mem.Allocator, from: []const u8, to: []const u8, kind: std.Io.File.Kind, transfer: Transfer, r: *Report) void {
    switch (transfer) {
        .move => move_one(sys, a, from, to, kind, r),
        .copy => {
            if (exists(sys, to)) return keep(from, to, r);
            copy_entry(sys, a, from, to, kind) catch |e| switch (e) {
                error.FileNotFound => return,
                error.PathAlreadyExists => return keep(from, to, r),
                else => {
                    log.err("can't copy {s} to {s}: {s}", .{ tail(from), tail(to), @errorName(e) });
                    r.failed += 1;
                    return;
                },
            };
            r.copied += 1;
        },
    }
}

fn move_one(sys: Sys, a: std.mem.Allocator, from: []const u8, to: []const u8, kind: std.Io.File.Kind, r: *Report) void {
    const cwd = std.Io.Dir.cwd();
    if (exists(sys, to)) return keep(from, to, r);
    std.Io.Dir.renamePreserve(cwd, from, cwd, to, sys.io) catch |e| switch (e) {
        error.PathAlreadyExists => return keep(from, to, r),
        // Another start got there first.
        error.FileNotFound => return,
        // A folder on another volume (a symlinked data folder), or a file system without a
        // no-replace rename: copy, and leave the original where it was.
        error.CrossDevice, error.OperationUnsupported => {
            copy_entry(sys, a, from, to, kind) catch |ce| {
                log.err("can't copy {s} to {s}: {s}", .{ tail(from), tail(to), @errorName(ce) });
                r.failed += 1;
                return;
            };
            log.info("copied {s} (the original stays)", .{tail(from)});
            r.copied += 1;
            return;
        },
        else => {
            // Windows reports a folder renamed onto an existing one as access denied.
            if (exists(sys, to)) return keep(from, to, r);
            log.err("can't move {s}: {s}; it stays where it is", .{ tail(from), @errorName(e) });
            r.failed += 1;
            return;
        },
    };
    r.moved += 1;
}

fn keep(from: []const u8, to: []const u8, r: *Report) void {
    log.warn("left {s} in place: {s} already exists", .{ tail(from), tail(to) });
    r.kept += 1;
}

// Copy a file or a folder tree to `to`, never over anything. A folder is built under a .part
// name and renamed in whole, so a copy cut short is never taken for a finished one.
pub fn copy_entry(sys: Sys, a: std.mem.Allocator, from: []const u8, to: []const u8, kind: std.Io.File.Kind) !void {
    const cwd = std.Io.Dir.cwd();
    switch (kind) {
        .file => return std.Io.Dir.copyFile(cwd, from, cwd, to, sys.io, .{ .replace = false }),
        .directory => {},
        else => return error.Unsupported,
    }
    const part = try std.mem.concat(a, u8, &.{ to, PART_SUFFIX });
    cwd.deleteTree(sys.io, part) catch {}; // a copy an earlier start didn't finish
    try cwd.createDir(sys.io, part, .default_dir);
    errdefer cwd.deleteTree(sys.io, part) catch {};

    var src = try cwd.openDir(sys.io, from, .{ .iterate = true });
    defer src.close(sys.io);
    var dst = try cwd.openDir(sys.io, part, .{});
    defer dst.close(sys.io);
    var walker = try src.walk(a);
    defer walker.deinit();
    while (try walker.next(sys.io)) |e| switch (e.kind) {
        .directory => try dst.createDir(sys.io, e.path, .default_dir),
        .file => try std.Io.Dir.copyFile(src, e.path, dst, e.path, sys.io, .{ .replace = false }),
        .sym_link => {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const n = try src.readLink(sys.io, e.path, &buf);
            try dst.symLink(sys.io, buf[0..n], e.path, .{});
        },
        else => log.warn("skipped {s}/{s}: not a file or folder", .{ tail(from), std.fs.path.basename(e.path) }),
    };
    try std.Io.Dir.renamePreserve(cwd, part, cwd, to, sys.io);
}

// A copy that a stopped start left half done; its source is still in the old folder.
fn drop_parts(sys: Sys, a: std.mem.Allocator, staging: []const u8) void {
    const entries = list(sys, a, staging) catch return;
    for (entries) |e| {
        if (!std.mem.endsWith(u8, e.name, PART_SUFFIX)) continue;
        const p = join(a, staging, e.name) orelse continue;
        std.Io.Dir.cwd().deleteTree(sys.io, p) catch {};
    }
}

// Fold a staging folder into a new folder that appeared before the rename: what fits moves,
// a name already taken stays in staging (logged), and staging goes once it is empty.
fn drain(sys: Sys, a: std.mem.Allocator, staging: []const u8, new: []const u8, extra: Extra, r: *Report) void {
    const entries = list(sys, a, staging) catch return;
    for (entries) |e| {
        const from = join(a, staging, e.name) orelse continue;
        const to = join(a, new, e.name) orelse continue;
        const spec = match(e.name, .full, extra.names);
        if (spec != null and spec.?.mode == .children and e.kind == .directory and exists(sys, to)) {
            move_children(sys, a, from, to, .move, r);
            std.Io.Dir.cwd().deleteDir(sys.io, from) catch {};
        } else {
            move_one(sys, a, from, to, e.kind, r);
        }
    }
    std.Io.Dir.cwd().deleteDir(sys.io, staging) catch |e| switch (e) {
        error.DirNotEmpty => log.warn("{s} still holds files that were already in {s}", .{ tail(staging), tail(new) }),
        else => {},
    };
}

fn holds_ours(sys: Sys, a: std.mem.Allocator, old: []const u8, kinds: Kinds, extra: Extra, transfer: Transfer) bool {
    const entries = list(sys, a, old) catch return false;
    for (entries) |e| {
        const spec = match(e.name, kinds, extra.names) orelse continue;
        if (left_behind(e.name, extra, transfer)) continue;
        if (spec.mode == .whole) return true;
        if (e.kind != .directory) continue;
        const dir = join(a, old, e.name) orelse continue;
        const children = list(sys, a, dir) catch continue;
        for (children) |c| {
            const p = join(a, dir, c.name) orelse continue;
            if (!stays(sys, a, p, c)) return true;
        }
    }
    return false;
}

fn left_behind(name: []const u8, extra: Extra, transfer: Transfer) bool {
    if (transfer == .move) return false;
    for (extra.device) |pattern| {
        if (name_matches(pattern, name)) return true;
    }
    return false;
}

fn match(name: []const u8, kinds: Kinds, extra: []const []const u8) ?Spec {
    for (specs) |s| {
        if (kinds.intersectWith(s.kinds).count() == 0) continue;
        if (std.mem.eql(u8, name, s.name)) return s;
    }
    if (!kinds.contains(.data)) return null;
    for (extra) |pattern| {
        if (name_matches(pattern, name)) return .{ .name = pattern, .kinds = data };
    }
    return null;
}

fn name_matches(pattern: []const u8, name: []const u8) bool {
    std.debug.assert(pattern.len > 0);
    if (pattern[pattern.len - 1] != '*') return std.mem.eql(u8, name, pattern);
    const stem = pattern[0 .. pattern.len - 1];
    return name.len > stem.len and std.mem.startsWith(u8, name, stem) and !std.mem.endsWith(u8, name, ".tmp");
}

const Listed = struct { name: []const u8, kind: std.Io.File.Kind };

// The names first, then the moves: a folder renamed from while it is being read can skip
// entries on some file systems.
fn list(sys: Sys, a: std.mem.Allocator, path: []const u8) ![]const Listed {
    var dir = try std.Io.Dir.cwd().openDir(sys.io, path, .{ .iterate = true });
    defer dir.close(sys.io);
    var out: std.ArrayList(Listed) = .empty;
    var it = dir.iterate();
    while (try it.next(sys.io)) |e| {
        try out.append(a, .{ .name = try a.dupe(u8, e.name), .kind = e.kind });
    }
    return out.items;
}

fn join(a: std.mem.Allocator, dir: []const u8, name: []const u8) ?[]const u8 {
    return std.fs.path.join(a, &.{ dir, name }) catch null;
}

fn exists(sys: Sys, path: []const u8) bool {
    std.Io.Dir.cwd().access(sys.io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

const testing = std.testing;
const test_dir = @import("../store/test_dir.zig");

const T = struct {
    sys: Sys,
    root: []const u8,
    buf: [96]u8 = undefined,
    pbuf: [256]u8 = undefined,

    // In place: `root` points into `buf`.
    fn init(t: *T, comptime tag: []const u8) void {
        t.sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = .empty };
        t.root = test_dir.path(t.sys.io, tag, &t.buf);
    }
    fn deinit(t: *T) void {
        std.Io.Dir.cwd().deleteTree(t.sys.io, t.root) catch {};
    }
    fn p(t: *T, rel: []const u8) []const u8 {
        return std.fmt.bufPrint(&t.pbuf, "{s}/{s}", .{ t.root, rel }) catch unreachable;
    }
    fn put(t: *T, rel: []const u8, body: []const u8) !void {
        const path = t.p(rel);
        if (std.fs.path.dirname(path)) |d| try std.Io.Dir.cwd().createDirPath(t.sys.io, d);
        try std.Io.Dir.cwd().writeFile(t.sys.io, .{ .sub_path = t.p(rel), .data = body });
    }
    fn has(t: *T, rel: []const u8) bool {
        return exists(t.sys, t.p(rel));
    }
    fn read(t: *T, rel: []const u8, out: []u8) ![]const u8 {
        return std.Io.Dir.cwd().readFile(t.sys.io, t.p(rel), out);
    }
    fn expect_body(t: *T, rel: []const u8, want: []const u8) !void {
        var out: [64]u8 = undefined;
        try testing.expectEqualStrings(want, try t.read(rel, &out));
    }
    fn run_move(t: *T, kinds: Kinds) Report {
        var ob: [128]u8 = undefined;
        var nb: [128]u8 = undefined;
        const old = std.fmt.bufPrint(&ob, "{s}/Dover", .{t.root}) catch unreachable;
        const new = std.fmt.bufPrint(&nb, "{s}/app.usedover.dover", .{t.root}) catch unreachable;
        return move(t.sys, old, new, kinds, extra_stub, .move);
    }
};

const all: Kinds = .initMany(&.{ .config, .data, .state });
// Stands in for an add-on's lists.
const stub_names = [_][]const u8{ "addon-state", "addon-aside-*", "addon-dir", "addon-device", "addon-bound-*" };
const stub_device = [_][]const u8{ "addon-device", "addon-bound-*" };
const extra_stub: Extra = .{ .names = &stub_names, .device = &stub_device };
const LEGACY_WS = "Dover/workspaces/3f2a8c1e-5b7d-4e9a-a1c2-0123456789ab";

// A pre-2.0 folder shared by Legacy and Dover 2, as a macOS or Windows install has it.
fn shared_folder(t: *T) !void {
    try t.put("Dover/dover.db", "legacy db");
    try t.put("Dover/master.key", "legacy key");
    try t.put("Dover/logs/dover.log", "legacy log");
    try t.put("Dover/attachments/a.bin", "legacy attachment");
    try t.put(LEGACY_WS ++ "/plugins/p.js", "legacy plugin");
    try t.put("Dover/settings.toml", "settings");
    try t.put("Dover/workspaces.toml", "registry");
    try t.put("Dover/session.toml", "session");
    try t.put("Dover/workspaces/personal/workspace.toml", "id = \"ws_1\"");
    try t.put("Dover/workspaces/team-repo/.git/HEAD", "ref");
    try t.put("Dover/vars/ws_1.enc", "sealed");
    try t.put("Dover/key.bin", "k");
    try t.put("Dover/addon-state", "add-on");
    try t.put("Dover/addon-aside-1", "aside");
    try t.put("Dover/addon-dir/ws_1.base", "base");
    try t.put("Dover/addon-device", "device keys");
    try t.put("Dover/addon-bound-1", "set aside");
    try t.put("Dover/settings.toml.tmp", "half written");
}

test "move carries Dover 2's files and leaves Legacy's where they are" {
    var t: T = undefined;
    t.init("dir-move-shared");
    defer t.deinit();
    try shared_folder(&t);

    const r = t.run_move(all);
    try testing.expect(r.done);
    try testing.expectEqual(@as(u32, 0), r.failed);
    try testing.expectEqual(@as(u32, 0), r.kept);
    try testing.expect(!t.has("app.usedover.dover" ++ STAGING_SUFFIX));

    for ([_][]const u8{ "settings.toml", "workspaces.toml", "session.toml", "workspaces/personal/workspace.toml", "workspaces/team-repo/.git/HEAD", "vars/ws_1.enc", "key.bin", "addon-state", "addon-aside-1", "addon-dir/ws_1.base", "addon-device", "addon-bound-1" }) |rel| {
        var nb: [128]u8 = undefined;
        var ob: [128]u8 = undefined;
        try testing.expect(t.has(try std.fmt.bufPrint(&nb, "app.usedover.dover/{s}", .{rel})));
        try testing.expect(!t.has(try std.fmt.bufPrint(&ob, "Dover/{s}", .{rel})));
    }
    try t.expect_body("app.usedover.dover/settings.toml", "settings");
    try t.expect_body("app.usedover.dover/vars/ws_1.enc", "sealed");

    // Legacy's files, its workspace plugins and the stray temp file are untouched.
    try t.expect_body("Dover/dover.db", "legacy db");
    try t.expect_body("Dover/master.key", "legacy key");
    try t.expect_body("Dover/logs/dover.log", "legacy log");
    try t.expect_body("Dover/attachments/a.bin", "legacy attachment");
    try t.expect_body(LEGACY_WS ++ "/plugins/p.js", "legacy plugin");
    try testing.expect(t.has("Dover/settings.toml.tmp"));
    try testing.expect(!t.has("app.usedover.dover/dover.db"));
    try testing.expect(!t.has("app.usedover.dover/logs"));
    try testing.expect(!t.has("app.usedover.dover/workspaces/3f2a8c1e-5b7d-4e9a-a1c2-0123456789ab"));

    // A second start finds the new folder and does nothing.
    try t.put("Dover/pins.toml", "written by an old build since");
    const again = t.run_move(all);
    try testing.expect(again.done);
    try testing.expectEqual(@as(u32, 0), again.moved);
    try testing.expect(t.has("Dover/pins.toml"));
    try testing.expect(!t.has("app.usedover.dover/pins.toml"));
}

test "move takes only the kinds asked for, as on Linux where each kind has its own folder" {
    var t: T = undefined;
    t.init("dir-move-kinds");
    defer t.deinit();
    try t.put("Dover/settings.toml", "settings");
    try t.put("Dover/history.toml", "history");

    const r = t.run_move(.initOne(.state));
    try testing.expectEqual(@as(u32, 1), r.moved);
    try testing.expect(t.has("app.usedover.dover/history.toml"));
    try testing.expect(t.has("Dover/settings.toml"));
}

test "move makes nothing when the old folder holds only Legacy's files, or is missing" {
    var t: T = undefined;
    t.init("dir-move-legacy-only");
    defer t.deinit();
    try t.put("Dover/dover.db", "legacy db");
    try t.put(LEGACY_WS ++ "/plugins/p.js", "legacy plugin");
    try t.put("Dover/workspaces/.DS_Store", "finder");

    const r = t.run_move(all);
    try testing.expect(!r.done);
    try testing.expect(!t.has("app.usedover.dover"));
    try testing.expect(!t.has("app.usedover.dover" ++ STAGING_SUFFIX));
    try t.expect_body(LEGACY_WS ++ "/plugins/p.js", "legacy plugin");

    var u: T = undefined;
    u.init("dir-move-none");
    defer u.deinit();
    const none = u.run_move(all);
    try testing.expect(!none.done);
    try testing.expect(!u.has("app.usedover.dover"));
}

test "move leaves everything alone once the new folder exists" {
    var t: T = undefined;
    t.init("dir-move-new-exists");
    defer t.deinit();
    try t.put("Dover/settings.toml", "old");
    try t.put("app.usedover.dover/settings.toml", "new");

    const r = t.run_move(all);
    try testing.expect(r.done);
    try testing.expectEqual(@as(u32, 0), r.moved);
    try t.expect_body("Dover/settings.toml", "old");
    try t.expect_body("app.usedover.dover/settings.toml", "new");
}

test "move resumes a start that stopped part way, without overwriting or losing anything" {
    var t: T = undefined;
    t.init("dir-move-resume");
    defer t.deinit();
    try shared_folder(&t);
    // The stopped start had moved settings.toml and one workspace, and was half way through
    // copying vars/ across volumes.
    const staging = "app.usedover.dover" ++ STAGING_SUFFIX;
    try t.put(staging ++ "/workspaces.toml", "moved before the stop");
    try t.put(staging ++ "/workspaces/personal/workspace.toml", "moved before the stop");
    try t.put(staging ++ "/vars.part/half.enc", "half");
    // An old build ran in between and wrote a fresh registry and workspace into the old folder.
    try t.put("Dover/workspaces.toml", "written since");

    const r = t.run_move(all);
    try testing.expect(r.done);
    try testing.expectEqual(@as(u32, 0), r.failed);
    try testing.expect(!t.has(staging));
    try testing.expect(!t.has("app.usedover.dover/vars.part"));
    try t.expect_body("app.usedover.dover/workspaces.toml", "moved before the stop");
    try t.expect_body("app.usedover.dover/workspaces/personal/workspace.toml", "moved before the stop");
    try t.expect_body("app.usedover.dover/vars/ws_1.enc", "sealed");
    try t.expect_body("app.usedover.dover/settings.toml", "settings");
    try t.expect_body("app.usedover.dover/workspaces/team-repo/.git/HEAD", "ref");
    // Nothing was written over: the copies the new folder already had won, the others stayed.
    try t.expect_body("Dover/workspaces.toml", "written since");
    try t.expect_body("Dover/workspaces/personal/workspace.toml", "id = \"ws_1\"");
    try testing.expectEqual(@as(u32, 2), r.kept);
    try t.expect_body("Dover/dover.db", "legacy db");
    try t.expect_body(LEGACY_WS ++ "/plugins/p.js", "legacy plugin");
}

test "a staging folder left beside a new folder is folded in" {
    var t: T = undefined;
    t.init("dir-move-drain");
    defer t.deinit();
    const staging = "app.usedover.dover" ++ STAGING_SUFFIX;
    try t.put(staging ++ "/settings.toml", "staged");
    try t.put(staging ++ "/pins.toml", "staged");
    try t.put(staging ++ "/workspaces/team/workspace.toml", "staged");
    // The start whose rename failed went on to make a fresh folder.
    try t.put("app.usedover.dover/settings.toml", "fresh");
    try t.put("app.usedover.dover/workspaces/personal/workspace.toml", "fresh");

    const r = t.run_move(all);
    try testing.expect(r.done);
    try t.expect_body("app.usedover.dover/pins.toml", "staged");
    try t.expect_body("app.usedover.dover/workspaces/team/workspace.toml", "staged");
    try t.expect_body("app.usedover.dover/workspaces/personal/workspace.toml", "fresh");
    try t.expect_body("app.usedover.dover/settings.toml", "fresh");
    try t.expect_body(staging ++ "/settings.toml", "staged");
    try testing.expectEqual(@as(u32, 1), r.kept);
}

test "copy_entry copies a tree and a file without touching the source or a taken name" {
    var t: T = undefined;
    t.init("dir-move-copy");
    defer t.deinit();
    try t.put("src/vars/a.enc", "a");
    try t.put("src/vars/sub/b.enc", "b");
    try t.put("src/key.bin", "k");
    try t.put("dst/taken", "mine");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;

    try copy_entry(t.sys, a, try std.fmt.bufPrint(&b1, "{s}/src/vars", .{t.root}), try std.fmt.bufPrint(&b2, "{s}/dst/vars", .{t.root}), .directory);
    try t.expect_body("dst/vars/a.enc", "a");
    try t.expect_body("dst/vars/sub/b.enc", "b");
    try t.expect_body("src/vars/a.enc", "a");
    try testing.expect(!t.has("dst/vars.part"));

    try copy_entry(t.sys, a, try std.fmt.bufPrint(&b1, "{s}/src/key.bin", .{t.root}), try std.fmt.bufPrint(&b2, "{s}/dst/key.bin", .{t.root}), .file);
    try t.expect_body("dst/key.bin", "k");

    try testing.expectError(error.PathAlreadyExists, copy_entry(t.sys, a, try std.fmt.bufPrint(&b1, "{s}/src/key.bin", .{t.root}), try std.fmt.bufPrint(&b2, "{s}/dst/taken", .{t.root}), .file));
    try t.expect_body("dst/taken", "mine");
}

test "a Community-first start leaves the add-on's files, and a later add-on start brings them" {
    var t: T = undefined;
    t.init("dir-move-sweep");
    defer t.deinit();
    try shared_folder(&t);
    var ob: [128]u8 = undefined;
    var nb: [128]u8 = undefined;
    const old = try std.fmt.bufPrint(&ob, "{s}/Dover", .{t.root});
    const new = try std.fmt.bufPrint(&nb, "{s}/app.usedover.dover", .{t.root});

    // A Community build knows no add-on names.
    try testing.expect(move(t.sys, old, new, all, .{}, .move).done);
    try testing.expectEqual(@as(u32, 0), sweep(t.sys, old, new, .{}, .move).moved);
    try testing.expect(t.has("app.usedover.dover/settings.toml"));
    try testing.expect(t.has("Dover/addon-state"));
    try testing.expect(t.has("Dover/addon-dir/ws_1.base"));

    // A build with an add-on that came later: an add-on name already in the new folder is never replaced.
    try t.put("app.usedover.dover/addon-state", "made by the new build");
    try testing.expect(move(t.sys, old, new, all, extra_stub, .move).done);
    const r = sweep(t.sys, old, new, extra_stub, .move);
    try testing.expectEqual(@as(u32, 2), r.moved);
    try t.expect_body("app.usedover.dover/addon-dir/ws_1.base", "base");
    try t.expect_body("app.usedover.dover/addon-device", "device keys");
    try testing.expect(!t.has("Dover/addon-dir"));
    try t.expect_body("app.usedover.dover/addon-state", "made by the new build");
    try t.expect_body("Dover/addon-state", "add-on");
    // A '*' name is not scanned for after the first move.
    try testing.expect(t.has("Dover/addon-aside-1"));
    try t.expect_body("Dover/dover.db", "legacy db");

    // The next start has nothing left to do.
    try testing.expectEqual(@as(u32, 0), sweep(t.sys, old, new, extra_stub, .move).moved);
}

test "sweep does nothing without add-on names or an old folder" {
    var t: T = undefined;
    t.init("dir-move-sweep-none");
    defer t.deinit();
    try t.put("app.usedover.dover/settings.toml", "new");
    var ob: [128]u8 = undefined;
    var nb: [128]u8 = undefined;
    const old = try std.fmt.bufPrint(&ob, "{s}/Dover", .{t.root});
    const new = try std.fmt.bufPrint(&nb, "{s}/app.usedover.dover", .{t.root});
    try testing.expect(!sweep(t.sys, old, new, extra_stub, .move).done);
    try t.put("Dover/addon-state", "add-on");
    try testing.expect(!sweep(t.sys, old, new, .{}, .move).done);
    try testing.expect(t.has("Dover/addon-state"));
}

test "a final rename that keeps failing leaves the files whole in staging for the next start" {
    var t: T = undefined;
    t.init("dir-move-stuck");
    defer t.deinit();
    try shared_folder(&t);
    const staging = "app.usedover.dover" ++ STAGING_SUFFIX;

    fail_final_rename_for_test = true;
    defer fail_final_rename_for_test = false;
    const r = t.run_move(all);
    try testing.expect(r.stuck and !r.done);
    try testing.expect(!t.has("app.usedover.dover"));
    try t.expect_body(staging ++ "/settings.toml", "settings");
    try t.expect_body(staging ++ "/vars/ws_1.enc", "sealed");
    try testing.expect(!t.has("Dover/settings.toml"));

    fail_final_rename_for_test = false;
    const next = t.run_move(all);
    try testing.expect(next.done and !next.stuck);
    try testing.expect(!t.has(staging));
    try t.expect_body("app.usedover.dover/settings.toml", "settings");
    try t.expect_body("app.usedover.dover/vars/ws_1.enc", "sealed");
}

test "run points this start's folders at staging while the rename keeps failing" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var t: T = undefined;
    t.init("dir-move-run");
    defer t.deinit();
    defer paths.clear_redirects();
    const gpa = testing.allocator;
    try std.Io.Dir.cwd().createDirPath(t.sys.io, t.root);
    const abs = try std.Io.Dir.cwd().realPathFileAlloc(t.sys.io, t.root, gpa);
    defer gpa.free(abs);
    const base = if (builtin.os.tag == .macos) "Library/Application Support" else ".local/share";
    const leaf = if (builtin.os.tag == .macos) paths.PREVIOUS_MAC_WIN else paths.PREVIOUS_XDG;
    var pb: [512]u8 = undefined;
    const old_file = try std.fmt.bufPrint(&pb, "{s}/{s}/{s}/vars/a.enc", .{ abs, base, leaf });
    try std.Io.Dir.cwd().createDirPath(t.sys.io, std.fs.path.dirname(old_file).?);
    try std.Io.Dir.cwd().writeFile(t.sys.io, .{ .sub_path = old_file, .data = "sealed" });

    const home = try std.fmt.allocPrintSentinel(gpa, "HOME={s}", .{abs}, 0);
    defer gpa.free(home);
    const vars = [_:null]?[*:0]const u8{home.ptr};
    const sys: Sys = .{ .gpa = gpa, .io = t.sys.io, .env = .{ .block = .{ .slice = &vars } } };

    fail_final_rename_for_test = true;
    defer fail_final_rename_for_test = false;
    run(sys, .{});
    const during = try paths.existing(sys, .data);
    defer gpa.free(during);
    try testing.expect(std.mem.endsWith(u8, during, paths.APP_ID ++ STAGING_SUFFIX));
    var db: [512]u8 = undefined;
    try std.Io.Dir.cwd().access(t.sys.io, try std.fmt.bufPrint(&db, "{s}/vars/a.enc", .{during}), .{});

    fail_final_rename_for_test = false;
    run(sys, .{});
    const after = try paths.existing(sys, .data);
    defer gpa.free(after);
    try testing.expectEqualStrings(try std.fmt.bufPrint(&db, "{s}/{s}/{s}", .{ abs, base, paths.APP_ID }), after);
    var ab: [512]u8 = undefined;
    try std.Io.Dir.cwd().access(t.sys.io, try std.fmt.bufPrint(&ab, "{s}/vars/a.enc", .{after}), .{});
    try testing.expect(!exists(t.sys, during));
}

test "a dev build copies, leaving the originals for the release and Legacy's files untouched" {
    var t: T = undefined;
    t.init("dir-move-copy-mode");
    defer t.deinit();
    try shared_folder(&t);
    var ob: [128]u8 = undefined;
    var nb: [128]u8 = undefined;
    const old = try std.fmt.bufPrint(&ob, "{s}/Dover", .{t.root});
    const new = try std.fmt.bufPrint(&nb, "{s}/app.usedover.dover", .{t.root});

    const r = move(t.sys, old, new, all, extra_stub, .copy);
    try testing.expect(r.done);
    try testing.expectEqual(@as(u32, 0), r.moved);
    try testing.expectEqual(@as(u32, 0), r.failed);
    try t.expect_body("app.usedover.dover/settings.toml", "settings");
    try t.expect_body("app.usedover.dover/workspaces/personal/workspace.toml", "id = \"ws_1\"");
    try t.expect_body("app.usedover.dover/addon-dir/ws_1.base", "base");
    try t.expect_body("Dover/settings.toml", "settings");
    try t.expect_body("Dover/workspaces/personal/workspace.toml", "id = \"ws_1\"");
    try t.expect_body("Dover/addon-dir/ws_1.base", "base");
    try t.expect_body("Dover/dover.db", "legacy db");
    try testing.expect(!t.has("app.usedover.dover/dover.db"));
    try testing.expect(!t.has("app.usedover.dover/workspaces/3f2a8c1e-5b7d-4e9a-a1c2-0123456789ab"));
    // What the add-on binds to this device stays behind: the dev build sets itself up anew.
    try testing.expect(!t.has("app.usedover.dover/addon-device"));
    try testing.expect(!t.has("app.usedover.dover/addon-bound-1"));
    try t.expect_body("Dover/addon-device", "device keys");

    // Only once: the dev folder exists now.
    try testing.expectEqual(@as(u32, 0), move(t.sys, old, new, all, extra_stub, .copy).copied);
    // The release that comes later still finds the originals and moves them.
    var rb: [128]u8 = undefined;
    const release = try std.fmt.bufPrint(&rb, "{s}/release", .{t.root});
    const moved = move(t.sys, old, release, all, extra_stub, .move);
    try testing.expect(moved.done and moved.moved > 0);
    try t.expect_body("release/settings.toml", "settings");
    try t.expect_body("release/addon-device", "device keys");
    try t.expect_body("release/addon-bound-1", "set aside");
}

test "the add-on names are looked for once, so a copy the user deleted doesn't come back" {
    var t: T = undefined;
    t.init("dir-move-marker");
    defer t.deinit();
    try shared_folder(&t);
    var ob: [128]u8 = undefined;
    var nb: [128]u8 = undefined;
    const old = try std.fmt.bufPrint(&ob, "{s}/Dover", .{t.root});
    const new = try std.fmt.bufPrint(&nb, "{s}/app.usedover.dover", .{t.root});

    try testing.expect(move(t.sys, old, new, all, .{}, .copy).done);
    try testing.expect(!t.has("app.usedover.dover/" ++ SWEPT_MARKER));
    const first = sweep(t.sys, old, new, extra_stub, .copy);
    try testing.expectEqual(@as(u32, 2), first.copied);
    try testing.expect(!t.has("app.usedover.dover/addon-device"));
    try testing.expect(t.has("app.usedover.dover/" ++ SWEPT_MARKER));

    try std.Io.Dir.cwd().deleteTree(t.sys.io, t.p("app.usedover.dover/addon-dir"));
    const again = sweep(t.sys, old, new, extra_stub, .copy);
    try testing.expectEqual(@as(u32, 0), again.copied);
    try testing.expect(!t.has("app.usedover.dover/addon-dir"));
    try testing.expect(t.has("Dover/addon-dir/ws_1.base"));
}

test "is_uuid tells Legacy's workspace folders from Dover 2's slugs" {
    try testing.expect(is_uuid("3f2a8c1e-5b7d-4e9a-a1c2-0123456789ab"));
    try testing.expect(!is_uuid("personal"));
    try testing.expect(!is_uuid("3f2a8c1e-5b7d-4e9a-a1c2-0123456789ag"));
    try testing.expect(!is_uuid("3f2a8c1e5b7d-4e9a-a1c2-0123456789abcd"));
}

test "match finds listed names by kind, an add-on's names in the data folder, and skips temp files" {
    const x = &stub_names;
    try testing.expect(match("settings.toml", config, x) != null);
    try testing.expect(match("settings.toml", data, x) == null);
    try testing.expect(match("addon-state", data, x) != null);
    try testing.expect(match("addon-state", config, x) == null);
    try testing.expect(match("addon-state", data, &.{}) == null);
    try testing.expect(left_behind("addon-device", extra_stub, .copy));
    try testing.expect(left_behind("addon-bound-2", extra_stub, .copy));
    try testing.expect(!left_behind("addon-device", extra_stub, .move));
    try testing.expect(!left_behind("addon-state", extra_stub, .copy));
    try testing.expect(match("addon-aside-3", data, x) != null);
    try testing.expect(match("addon-aside-", data, x) == null);
    try testing.expect(match("addon-aside-3.tmp", data, x) == null);
    try testing.expect(match("dover.db", all, x) == null);
    try testing.expect(match("master.key", all, x) == null);
    try testing.expectEqual(Mode.children, match("workspaces", data, x).?.mode);
}
