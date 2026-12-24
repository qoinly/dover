const std = @import("std");
const builtin = @import("builtin");
const model = @import("../../model/root.zig");
const codec = @import("../../store/codec.zig");
const layout = @import("../../store/layout.zig");
const VarStore = @import("../../store/VarStore.zig");
const registry = @import("../../store/workspace_registry.zig");
const Writer = @import("../../store/toml/writer.zig").Writer;
const paths = @import("../../platform/paths.zig");
const Sys = @import("../../platform/sys.zig").Sys;
const sqlcipher = @import("sqlcipher.zig");
const sqlite = @import("sqlite.zig");
const old_schema = @import("old_schema.zig");
const keyring = @import("keyring.zig");

// Dover Legacy's workspaces, read from its encrypted database and written into Dover's own
// folders with their ids kept. Dover Legacy's files are only read: nothing here writes, moves or
// deletes anything in its folder.

const log = std.log.scoped(.legacy);

pub const Bundle = old_schema.Bundle;

// The largest Dover Legacy database read whole into memory.
const DB_MAX = 512 << 20;

// Dover Legacy's data folder, as it resolved it: DOVER_HOME, else the platform's data folder
// named "dover". Null on a phone, where Dover Legacy never ran.
pub fn legacy_home(sys: Sys, a: std.mem.Allocator) ?[]const u8 {
    if (env(sys, a, "DOVER_HOME")) |h| return h;
    switch (builtin.os.tag) {
        .macos => {
            const home = env(sys, a, "HOME") orelse return null;
            return std.fs.path.join(a, &.{ home, "Library", "Application Support", "dover" }) catch null;
        },
        .windows => {
            const base = env(sys, a, "APPDATA") orelse return null;
            return std.fs.path.join(a, &.{ base, "dover" }) catch null;
        },
        .linux => {
            if (builtin.abi.isAndroid()) return null;
            if (env(sys, a, "XDG_DATA_HOME")) |x| return std.fs.path.join(a, &.{ x, "dover" }) catch null;
            const home = env(sys, a, "HOME") orelse return null;
            return std.fs.path.join(a, &.{ home, ".local", "share", "dover" }) catch null;
        },
        else => return null,
    }
}

pub fn db_path(sys: Sys, a: std.mem.Allocator) ?[]const u8 {
    const home = legacy_home(sys, a) orelse return null;
    return std.fs.path.join(a, &.{ home, "dover.db" }) catch null;
}

// True when a Dover Legacy database is on this computer.
pub fn present(sys: Sys, a: std.mem.Allocator) bool {
    const p = db_path(sys, a) orelse return false;
    std.Io.Dir.cwd().access(sys.io, p, .{}) catch return false;
    return true;
}

pub const ReadError = error{ NoDatabase, NoKey, WrongKey, Unreadable, OutOfMemory };

// Dover Legacy's master key: from the OS keychain where it put it, else the master.key file it
// wrote where no keychain was available. The keychain may ask the person first.
fn master_key(sys: Sys, a: std.mem.Allocator) ?[32]u8 {
    if (keyring.read_old_master(a)) |m| return m;
    const home = legacy_home(sys, a) orelse return null;
    const path = std.fs.path.join(a, &.{ home, "master.key" }) catch return null;
    var buf: [33]u8 = undefined;
    const got = std.Io.Dir.cwd().readFile(sys.io, path, &buf) catch return null;
    defer std.crypto.secureZero(u8, &buf);
    if (got.len != 32) return null;
    return got[0..32].*;
}

// Every Dover Legacy workspace, decrypted and parsed. Text in the bundles borrows the decrypted
// image, which lives in `a`: keep the arena until the bundles are written.
pub fn read(sys: Sys, a: std.mem.Allocator, master_override: ?[32]u8) ReadError![]const Bundle {
    const from = db_path(sys, a) orelse return error.NoDatabase;
    var master = master_override orelse master_key(sys, a) orelse return error.NoKey;
    defer std.crypto.secureZero(u8, &master);
    var db_key = sqlcipher.derive_db_key(master);
    defer std.crypto.secureZero(u8, &db_key);
    // The ciphertext goes as soon as it is decrypted, so the two never sit in memory together
    // for longer than the decryption.
    const cipher = std.Io.Dir.cwd().readFileAlloc(sys.io, from, std.heap.page_allocator, .limited(DB_MAX)) catch |e| switch (e) {
        error.FileNotFound => return error.NoDatabase,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unreadable,
    };
    defer std.heap.page_allocator.free(cipher);
    const image = sqlcipher.decrypt(a, cipher, db_key) catch |e| return switch (e) {
        error.WrongKeyOrCorrupt => error.WrongKey,
        error.OutOfMemory => error.OutOfMemory,
        error.NotSqlcipher => error.Unreadable,
    };
    const db = sqlite.Db.open(image) catch return error.Unreadable;
    return old_schema.read(a, db, master) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
}

pub const Counts = struct { collections: usize = 0, folders: usize = 0, requests: usize = 0, environments: usize = 0 };

pub fn counts(b: *const Bundle) Counts {
    var c: Counts = .{ .collections = b.collections.len, .environments = b.environments.len };
    for (b.collections) |col| {
        count_reqs(col.requests, &c);
        count_folders(col.folders, &c);
    }
    return c;
}

fn count_folders(folders: []const model.Folder, c: *Counts) void {
    for (folders) |f| {
        c.folders += 1;
        count_reqs(f.requests, c);
        count_folders(f.folders, c);
    }
}

fn count_reqs(reqs: []const model.Request, c: *Counts) void {
    c.requests += reqs.len;
}

pub const WriteError = error{ Failed, OutOfMemory };

// Write one workspace into Dover's workspaces folder, where the registry's next look finds it.
// The tree is written into a staging folder renamed into place at the end, so a run that
// stops part way leaves no half workspace under a real name. Its variables and environments are
// sealed again under Dover's own key; a retry updates what an earlier try put there. A folder of
// the same name gets a numbered one instead of being written over.
pub fn write(sys: Sys, a: std.mem.Allocator, b: *const Bundle) WriteError!void {
    const data_dir = paths.dir(sys, .data) catch return error.Failed;
    defer sys.gpa.free(data_dir);
    const repo = std.fs.path.join(a, &.{ data_dir, "workspaces" }) catch return error.OutOfMemory;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(sys.io, repo) catch return error.Failed;
    const slug = layout.slug(a, b.name, b.id) catch return error.OutOfMemory;
    const stage = free_dir(sys, a, repo, slug, registry.STAGING_SUFFIX) catch return error.Failed;
    cwd.createDirPath(sys.io, stage) catch return error.Failed;
    // A failed copy leaves nothing behind: the staging folder is Dover's own, made just above.
    errdefer cwd.deleteTree(sys.io, stage) catch {};

    write_collections(sys, a, stage, b.collections) catch return error.Failed;
    var vs = VarStore.open(sys, data_dir, b.id, .{ .system = {} }) catch return error.Failed;
    defer vs.deinit();
    _ = vs.import_merge(.{
        .environments = b.environments,
        .variables = b.variables,
        .variants = b.variants,
    }, .update) catch return error.Failed;
    // The manifest last: a folder without one is never registered.
    write_file(sys, a, stage, layout.workspace_file, emit(a, codec.encode_workspace, .{model.Workspace{ .id = b.id, .name = b.name }})) catch return error.Failed;

    const ws_dir = free_dir(sys, a, repo, slug, "") catch return error.Failed;
    cwd.rename(stage, cwd, ws_dir, sys.io) catch return error.Failed;
}

// `base` + `suffix` under `repo`, or base-2, base-3 and on (before the suffix) when a folder of
// that name is already there.
fn free_dir(sys: Sys, a: std.mem.Allocator, repo: []const u8, base: []const u8, suffix: []const u8) ![]const u8 {
    var n: usize = 1;
    while (n < 1000) : (n += 1) {
        const name = if (n == 1)
            try std.fmt.allocPrint(a, "{s}{s}", .{ base, suffix })
        else
            try std.fmt.allocPrint(a, "{s}-{d}{s}", .{ base, n, suffix });
        const p = try std.fs.path.join(a, &.{ repo, name });
        std.Io.Dir.cwd().access(sys.io, p, .{}) catch return p;
    }
    return error.Failed;
}

fn emit(a: std.mem.Allocator, comptime encode: anytype, args: anytype) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var wr: Writer = .{ .buf = &buf, .gpa = a };
    try @call(.auto, encode, .{&wr} ++ args);
    return buf.items;
}

fn write_collections(sys: Sys, a: std.mem.Allocator, ws_dir: []const u8, cols: []const model.Collection) !void {
    if (cols.len == 0) return;
    const dir = try std.fs.path.join(a, &.{ ws_dir, layout.collections_dir });
    try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (cols, 0..) |c, i| {
        const cdir = try std.fs.path.join(a, &.{ dir, try unique(a, &used, c.name, c.id) });
        try std.Io.Dir.cwd().createDirPath(sys.io, cdir);
        try write_file(sys, a, cdir, layout.collection_file, emit(a, codec.encode_collection, .{ c, seq(i) }));
        try write_requests(sys, a, cdir, c.requests);
        try write_folders(sys, a, cdir, c.folders);
    }
}

fn write_folders(sys: Sys, a: std.mem.Allocator, parent: []const u8, folders: []const model.Folder) !void {
    if (folders.len == 0) return;
    const dir = try std.fs.path.join(a, &.{ parent, layout.folders_dir });
    try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (folders, 0..) |f, i| {
        const fdir = try std.fs.path.join(a, &.{ dir, try unique(a, &used, f.name, f.id) });
        try std.Io.Dir.cwd().createDirPath(sys.io, fdir);
        try write_file(sys, a, fdir, layout.folder_file, emit(a, codec.encode_folder, .{ f, seq(i) }));
        try write_requests(sys, a, fdir, f.requests);
        try write_folders(sys, a, fdir, f.folders);
    }
}

fn write_requests(sys: Sys, a: std.mem.Allocator, parent: []const u8, reqs: []const model.Request) !void {
    if (reqs.len == 0) return;
    const dir = try std.fs.path.join(a, &.{ parent, layout.requests_dir });
    try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (reqs, 0..) |r, i| {
        const name = try std.fmt.allocPrint(a, "{s}{s}", .{ try unique(a, &used, r.name, r.id), layout.toml_ext });
        try write_file(sys, a, dir, name, emit(a, codec.encode_request, .{ r, seq(i) }));
    }
}

fn write_file(sys: Sys, a: std.mem.Allocator, dir: []const u8, name: []const u8, data: anyerror![]const u8) !void {
    const path = try std.fs.path.join(a, &.{ dir, name });
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = try data });
}

// A slug unique within one folder: -2, -3 and on after a name already used.
fn unique(a: std.mem.Allocator, used: *std.StringHashMapUnmanaged(void), name: []const u8, id: []const u8) ![]const u8 {
    const base = try layout.slug(a, name, id);
    if (!used.contains(base)) {
        try used.put(a, base, {});
        return base;
    }
    var n: usize = 2;
    while (true) : (n += 1) {
        const cand = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, n });
        if (!used.contains(cand)) {
            try used.put(a, cand, {});
            return cand;
        }
    }
}

fn seq(i: usize) u32 {
    return @intCast((i + 1) * 10);
}

fn env(sys: Sys, a: std.mem.Allocator, key: []const u8) ?[]const u8 {
    const v = sys.env.getAlloc(a, key) catch return null;
    if (v.len == 0) return null;
    return v;
}

test "a Dover Legacy database is read whole and written as Dover workspaces" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const home = @import("../../store/test_dir.zig").path(io, "dover-legacy", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, home);
    defer cwd.deleteTree(io, home) catch {};
    const db_file = try std.fs.path.join(std.testing.allocator, &.{ home, "dover.db" });
    defer std.testing.allocator.free(db_file);
    try cwd.writeFile(io, .{ .sub_path = db_file, .data = @embedFile("legacy_fixture_db") });

    var line: [256]u8 = undefined;
    const home_kv = try std.fmt.bufPrintSentinel(&line, "DOVER_HOME={s}", .{home}, 0);
    var block = [_:null]?[*:0]const u8{ home_kv.ptr, "DOVER_DEV_KEYFILE=1" };
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = io, .env = .{ .block = .{ .slice = &block } } };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(present(sys, a));
    try std.testing.expectError(error.WrongKey, read(sys, a, @splat(0x22)));

    const master: [32]u8 = @embedFile("legacy_fixture_master")[0..32].*;
    const bundles = try read(sys, a, master);
    try std.testing.expectEqual(@as(usize, 2), bundles.len);
    const pay = &bundles[0];
    try std.testing.expectEqualStrings("Payments API", pay.name);
    const c = counts(pay);
    try std.testing.expectEqual(@as(usize, 1), c.collections);
    try std.testing.expectEqual(@as(usize, 1), c.folders);
    try std.testing.expectEqual(@as(usize, 2), c.requests);
    try std.testing.expectEqual(@as(usize, 1), c.environments);
    const list = pay.collections[0].requests[0];
    try std.testing.expectEqualStrings("{{baseUrl}}/payments", list.url);
    try std.testing.expectEqual(model.Auth.Kind.bearer, list.auth.kind);
    try std.testing.expectEqual(@as(usize, 1), list.examples.len);
    try std.testing.expectEqual(@as(usize, 3), pay.variables.len);

    try write(sys, a, pay);
    try write(sys, a, pay); // a second copy gets a folder of its own, never written over
    const data_dir = try paths.dir(sys, .data);
    defer sys.gpa.free(data_dir);
    const ws_file = try std.fs.path.join(a, &.{ data_dir, "workspaces", "payments-api", layout.workspace_file });
    try cwd.access(io, ws_file, .{});
    const ws_file2 = try std.fs.path.join(a, &.{ data_dir, "workspaces", "payments-api-2", layout.workspace_file });
    try cwd.access(io, ws_file2, .{});
    // The variables arrived, sealed under Dover's key: the environment's plain and secret values
    // and the workspace's own.
    var vs = try VarStore.open(sys, data_dir, pay.id, .{ .system = {} });
    defer vs.deinit();
    try std.testing.expectEqual(@as(usize, 1), vs.environments.items.len);
    try std.testing.expectEqualStrings("Staging", vs.environments.items[0].name);
    var seen: usize = 0;
    for (vs.variables.items) |v| {
        if (std.mem.eql(u8, v.key, "baseUrl")) {
            try std.testing.expectEqualStrings("https://staging.example.com", v.value);
            try std.testing.expectEqual(model.Scope.environment, v.scope_type);
            seen += 1;
        } else if (std.mem.eql(u8, v.key, "apiKey")) {
            try std.testing.expectEqualStrings("s3cret-token", v.value);
            try std.testing.expect(v.secret);
            seen += 1;
        } else if (std.mem.eql(u8, v.key, "token")) {
            try std.testing.expectEqualStrings("abc", v.value);
            try std.testing.expectEqual(model.Scope.workspace, v.scope_type);
            seen += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), seen);
    // No value is written to disk in the clear.
    const vars_dir = try std.fs.path.join(a, &.{ data_dir, "vars" });
    var dir = try cwd.openDir(io, vars_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const bytes = try dir.readFileAlloc(io, e.name, a, .limited(1 << 20));
        try std.testing.expect(std.mem.indexOf(u8, bytes, "s3cret-token") == null);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "staging.example.com") == null);
    }

    // Dover Legacy's own file is untouched.
    const after = try cwd.readFileAlloc(io, db_file, a, .limited(1 << 20));
    try std.testing.expectEqualSlices(u8, @embedFile("legacy_fixture_db"), after);
}

test "a damaged Dover Legacy database is refused or read, never read out of bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const master: [32]u8 = @embedFile("legacy_fixture_master")[0..32].*;
    const clean = try sqlcipher.decrypt(a, @embedFile("legacy_fixture_db"), sqlcipher.derive_db_key(master));
    const work = try a.alloc(u8, clean.len);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    for (0..3000) |_| {
        @memcpy(work, clean);
        // A few bytes changed, mostly in the first pages where the schema and the B-trees are.
        const flips = rand.intRangeAtMost(usize, 1, 8);
        for (0..flips) |_| {
            const at = if (rand.boolean()) rand.uintLessThan(usize, @min(work.len, 4 * 4096)) else rand.uintLessThan(usize, work.len);
            work[at] = rand.int(u8);
        }
        var round = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer round.deinit();
        const db = sqlite.Db.open(work) catch continue;
        _ = old_schema.read(round.allocator(), db, master) catch continue;
    }
}
