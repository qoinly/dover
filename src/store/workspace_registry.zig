const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const paths = @import("../platform/paths.zig");
const reader = @import("toml/reader.zig");
const bad_file = @import("bad_file.zig");
const Writer = @import("toml/writer.zig").Writer;
const ids = @import("ids.zig");
const layout = @import("layout.zig");
const codec = @import("codec.zig");
const model = @import("../model/root.zig");
const test_dir = @import("test_dir.zig");

// Which workspaces exist, where their folders are and which is active, in config/workspaces.toml.
// One git repo can hold many workspaces, so an id maps to an absolute folder path. The Registry is
// large and lives in static memory (main.zig's Session), never on a stack.

const FILE = "workspaces.toml";
const HINT = "re-add any from other folders";
// The workspace lists build one row per workspace in a single column, and zigui lays out at
// most 128 children in one; 110 leaves room for the rows around them.
pub const MAX = 110;
comptime {
    std.debug.assert(MAX < 128);
}
pub const ID_MAX = ids.SAFE_MAX;
const READ_LIMIT = std.Io.Limit.limited(1 << 20);

fn Str(comptime N: usize) type {
    return struct {
        b: [N]u8 = undefined,
        n: usize = 0,
        const Self = @This();
        pub fn set(self: *Self, s: []const u8) void {
            const k = @min(s.len, N);
            @memcpy(self.b[0..k], s[0..k]);
            self.n = k;
        }
        pub fn slice(self: *const Self) []const u8 {
            return self.b[0..self.n];
        }
        pub fn eql(self: *const Self, s: []const u8) bool {
            return std.mem.eql(u8, self.b[0..self.n], s);
        }
    };
}

pub const Entry = struct {
    id: Str(ID_MAX) = .{},
    name: Str(96) = .{},
    path: Str(512) = .{},
};

pub const Registry = struct {
    entries: [MAX]Entry = undefined,
    len: usize = 0,
    active_id: Str(ID_MAX) = .{},
    repo: Str(512) = .{}, // the default repo dir new workspaces are created in

    pub fn find(self: *const Registry, id: []const u8) ?usize {
        const n = @atomicLoad(usize, &self.len, .acquire); // pairs with add
        for (self.entries[0..n], 0..) |*e, i| {
            if (e.id.eql(id)) return i;
        }
        return null;
    }

    pub fn active_entry(self: *const Registry) ?*const Entry {
        if (self.find(self.active_id.slice())) |i| return &self.entries[i];
        if (self.len > 0) return &self.entries[0];
        return null;
    }

    // Add a workspace, or update its name/path if the id is already registered.
    pub fn add(self: *Registry, id: []const u8, name: []const u8, path: []const u8) void {
        const known = self.find(id);
        const i = known orelse self.len;
        if (i >= MAX) return;
        const e = &self.entries[i];
        if (known == null) e.* = .{};
        e.id.set(id);
        e.name.set(name);
        e.path.set(path);
        // Counted once it is whole: a cloud sync's worker looks names up in this list meanwhile.
        if (known == null) @atomicStore(usize, &self.len, i + 1, .release);
    }

    // Drop a workspace from the list, keeping the others in order. The active id is left
    // alone; the caller switches away first.
    pub fn remove(self: *Registry, id: []const u8) void {
        const i = self.find(id) orelse return;
        var j = i;
        while (j + 1 < self.len) : (j += 1) self.entries[j] = self.entries[j + 1];
        self.len -= 1;
    }

    pub fn set_active(self: *Registry, id: []const u8) void {
        self.active_id.set(id);
    }
};

comptime {
    std.debug.assert(@sizeOf(Registry) <= 80 * 1024);
}

// Filled in place: a Registry returned by value would be a stack temporary this size.
pub fn load(sys: Sys, reg: *Registry) void {
    reg.* = .{};
    load_impl(sys, reg) catch {};
    std.debug.assert(reg.len <= MAX);
}

fn load_impl(sys: Sys, reg: *Registry) !void {
    const path = try paths.file(sys, .config, FILE);
    defer sys.gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, READ_LIMIT);
    defer sys.gpa.free(bytes);
    parse_into(sys.gpa, reg, bytes) catch |e| {
        // The defaults rediscover what sits in the default folder; a workspace elsewhere is lost
        // from the list until it is added again.
        if (e != error.OutOfMemory) bad_file.keep_hinted(sys, path, "Workspace list", HINT, e);
        return e;
    };
}

fn parse_into(gpa: std.mem.Allocator, reg: *Registry, bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const doc = try reader.parse(arena.allocator(), bytes);
    for (doc.sections) |sec| {
        if (!std.mem.eql(u8, sec.path, "workspace")) continue;
        const id = sec.table.get_string("id") orelse continue;
        if (!ids.safe(id)) continue; // a hand edit, or an id taken from a synced manifest
        const p = sec.table.get_string("path") orelse continue;
        reg.add(id, sec.table.get_string("name") orelse id, p);
    }
    if (doc.root.get_string("active")) |active| reg.set_active(active);
    std.debug.assert(reg.len <= MAX);
    for (reg.entries[0..reg.len]) |e| std.debug.assert(ids.safe(e.id.slice()));
}

pub fn save(sys: Sys, reg: *const Registry) void {
    _ = saved(sys, reg);
}

// Whether the list is on disk now.
pub fn saved(sys: Sys, reg: *const Registry) bool {
    save_impl(sys, reg) catch return false;
    return true;
}

fn save_impl(sys: Sys, reg: *const Registry) !void {
    const path = try paths.file(sys, .config, FILE);
    defer sys.gpa.free(path);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sys.gpa);
    var w = Writer{ .buf = &buf, .gpa = sys.gpa };
    if (reg.active_entry()) |e| try w.string("active", e.id.slice());
    for (reg.entries[0..reg.len]) |*e| {
        try w.array("workspace");
        try w.string("id", e.id.slice());
        try w.string("name", e.name.slice());
        try w.string("path", e.path.slice());
    }
    // Temp file and rename, so a crash mid-write can't leave a half-written registry.
    const tmp = try std.fmt.allocPrint(sys.gpa, "{s}.tmp", .{path});
    defer sys.gpa.free(tmp);
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(sys.io, .{ .sub_path = tmp, .data = buf.items });
    try cwd.rename(tmp, cwd, path, sys.io);
}

// Where a workspace is written before it is renamed into place (the Dover Legacy migration).
pub const STAGING_SUFFIX = ".importing";

// Registers every top-level folder of `repo_dir` that holds a workspace.toml. A known id is
// updated in place.
pub fn discover(sys: Sys, repo_dir: []const u8, reg: *Registry) void {
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = std.Io.Dir.cwd().openDir(sys.io, repo_dir, .{ .iterate = true }) catch return;
    defer dir.close(sys.io);
    var it = dir.iterate();
    while (it.next(sys.io) catch null) |entry| {
        if (std.mem.endsWith(u8, entry.name, STAGING_SUFFIX)) continue; // a Dover Legacy copy still being written
        const ws_toml = std.fs.path.join(a, &.{ repo_dir, entry.name, layout.workspace_file }) catch continue;
        const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, ws_toml, a, READ_LIMIT) catch continue;
        const doc = reader.parse(a, bytes) catch continue;
        const id = doc.root.get_string("id") orelse continue;
        if (!ids.safe(id)) continue; // a manifest's id names files: an odd one is not registered
        const p = std.fs.path.join(a, &.{ repo_dir, entry.name }) catch continue;
        reg.add(id, doc.root.get_string("name") orelse id, p);
    }
}

// The name of the workspace every install starts with.
pub const first_name = "Personal Workspace";

// Create a new empty workspace folder under `repo_dir` and register it (active).
// Returns the new workspace id (a slice into `id_out`, which must be >= ids.MAX).
pub fn create(sys: Sys, reg: *Registry, repo_dir: []const u8, name: []const u8, id_out: []u8) ![]const u8 {
    // Check capacity before writing anything, so a full registry does not leave an
    // orphan folder on disk or set active to an id it never registered.
    if (reg.len >= MAX) return error.RegistryFull;
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const id = ids.new(sys.io, .workspace, id_out);
    const slug = try unique_dir_slug(sys, a, repo_dir, name, id);
    const dir = try std.fs.path.join(a, &.{ repo_dir, slug });
    // An empty workspace is only its manifest (no collections yet).
    const seed_fixture = @import("seed_fixture.zig");
    try seed_fixture.write(sys, dir, .{ .id = id, .name = name });

    reg.add(id, name, dir);
    reg.set_active(id);
    save(sys, reg);
    return id;
}

// Like create, but for an id chosen elsewhere (e.g. cloned from another device). Registers it without
// setting active, so the caller drives the switch. Caller ensures the id isn't already registered.
pub fn create_with_id(sys: Sys, reg: *Registry, repo_dir: []const u8, id: []const u8, name: []const u8) !void {
    if (reg.len >= MAX) return error.RegistryFull;
    // The id may come from a remote copy: it lands in workspace.toml and names this workspace's
    // variables file, so only the minted shape is taken.
    if (!ids.safe(id)) return error.BadId;
    const before = reg.len;
    defer std.debug.assert(reg.len <= before + 1);
    std.debug.assert(repo_dir.len > 0);
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const slug = try unique_dir_slug(sys, a, repo_dir, name, id);
    const dir = try std.fs.path.join(a, &.{ repo_dir, slug });
    const seed_fixture = @import("seed_fixture.zig");
    try seed_fixture.write(sys, dir, .{ .id = id, .name = name });

    reg.add(id, name, dir);
    save(sys, reg);
}

fn unique_dir_slug(sys: Sys, a: std.mem.Allocator, parent: []const u8, name: []const u8, id: []const u8) ![]const u8 {
    const base = try layout.slug(a, name, id);
    var candidate = base;
    var n: u32 = 2;
    while (dir_exists(sys, a, parent, candidate)) : (n += 1) {
        candidate = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, n });
    }
    return candidate;
}

fn dir_exists(sys: Sys, a: std.mem.Allocator, parent: []const u8, slug: []const u8) bool {
    const path = std.fs.path.join(a, &.{ parent, slug }) catch return true;
    _ = std.Io.Dir.cwd().statFile(sys.io, path, .{}) catch return false;
    return true;
}

test "registry round trips and discovers workspaces" {
    const seed = @import("../seed.zig");
    const seed_fixture = @import("seed_fixture.zig");
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const repo = test_dir.path(sys.io, "dover-reg-test", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};

    // two workspaces in one repo
    var pathbuf: [96]u8 = undefined;
    try seed_fixture.write(sys, try std.fmt.bufPrint(&pathbuf, "{s}/personal", .{repo}), seed.workspace);
    try seed_fixture.write(sys, try std.fmt.bufPrint(&pathbuf, "{s}/work", .{repo}), .{ .id = "ws-work", .name = "Work" });

    var reg = Registry{};
    discover(sys, repo, &reg);
    try std.testing.expectEqual(@as(usize, 2), reg.len);
    try std.testing.expect(reg.find("ws-1") != null);
    try std.testing.expect(reg.find("ws-work") != null);

    reg.set_active("ws-work");
    try std.testing.expectEqualStrings("Work", reg.active_entry().?.name.slice());

    // A workspace still being copied in is left alone until it is renamed into place.
    try seed_fixture.write(sys, try std.fmt.bufPrint(&pathbuf, "{s}/half" ++ STAGING_SUFFIX, .{repo}), .{ .id = "ws-half", .name = "Half" });
    discover(sys, repo, &reg);
    try std.testing.expect(reg.find("ws-half") == null);
}

test "create at capacity errors instead of orphaning a folder" {
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const repo = test_dir.path(sys.io, "dover-reg-full", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};

    var reg = Registry{};
    var b: [16]u8 = undefined;
    var i: usize = 0;
    while (i < MAX) : (i += 1) {
        reg.add(std.fmt.bufPrint(&b, "w{d}", .{i}) catch unreachable, "x", "/tmp/x");
    }
    try std.testing.expectEqual(@as(usize, MAX), reg.len);

    var idbuf: [ids.MAX]u8 = undefined;
    try std.testing.expectError(error.RegistryFull, create(sys, &reg, repo, "Overflow", &idbuf));
    // no folder was written for the rejected workspace
    var pathbuf: [96]u8 = undefined;
    const overflow = try std.fmt.bufPrint(&pathbuf, "{s}/overflow", .{repo});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(sys.io, overflow, .{}));
}

test "create_with_id registers a caller-supplied id, persisted, not active" {
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const repo = test_dir.path(sys.io, "dover-reg-cwid", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};

    var reg = Registry{};
    try create_with_id(sys, &reg, repo, "ws_remote", "Shared");
    try std.testing.expect(reg.find("ws_remote") != null);
    try std.testing.expectEqualStrings("Shared", reg.entries[reg.find("ws_remote").?].name.slice());
    try std.testing.expect(!reg.active_id.eql("ws_remote")); // the caller's switch activates it

    // the folder on disk carries the caller's id, so a fresh discover finds it
    var reg2 = Registry{};
    discover(sys, repo, &reg2);
    try std.testing.expect(reg2.find("ws_remote") != null);
}

test "create_with_id refuses an id that would name a path outside the repo" {
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const repo = test_dir.path(sys.io, "dover-reg-cwid-bad", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};
    var reg = Registry{};
    const climb = "../../../Documents";
    try std.testing.expectError(error.BadId, create_with_id(sys, &reg, repo, climb, "!!!"));
    try std.testing.expectEqual(@as(usize, 0), reg.len);
    // Nothing was written: not even the repo dir.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(sys.io, repo, .{}));
}

test "a registry file entry whose id is no id of ours is skipped on load" {
    var reg = Registry{};
    try parse_into(std.testing.allocator, &reg,
        \\[[workspace]]
        \\id = "../../../Documents"
        \\path = "/tmp/x"
        \\
        \\[[workspace]]
        \\id = "ws-ok"
        \\path = "/tmp/y"
        \\
    );
    try std.testing.expectEqual(@as(usize, 1), reg.len);
    try std.testing.expect(reg.find("ws-ok") != null);
}

test "discover skips a manifest whose id is no id of ours" {
    const seed_fixture = @import("seed_fixture.zig");
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const repo = test_dir.path(sys.io, "dover-reg-badid", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, repo) catch {};
    var pathbuf: [96]u8 = undefined;
    const synced = try std.fmt.bufPrint(&pathbuf, "{s}/synced", .{repo});
    try seed_fixture.write(sys, synced, .{ .id = "../../../Documents", .name = "Evil" });
    const work = try std.fmt.bufPrint(&pathbuf, "{s}/work", .{repo});
    try seed_fixture.write(sys, work, .{ .id = "ws-work", .name = "Work" });
    var reg = Registry{};
    discover(sys, repo, &reg);
    try std.testing.expectEqual(@as(usize, 1), reg.len); // only the good one
    try std.testing.expect(reg.find("ws-work") != null);
}

test "remove drops one entry and keeps the order" {
    var reg = Registry{};
    reg.add("ws-a", "A", "/a");
    reg.add("ws-b", "B", "/b");
    reg.add("ws-c", "C", "/c");
    reg.remove("ws-b");
    try std.testing.expectEqual(@as(usize, 2), reg.len);
    try std.testing.expectEqualStrings("ws-a", reg.entries[0].id.slice());
    try std.testing.expectEqualStrings("ws-c", reg.entries[1].id.slice());
    try std.testing.expect(reg.find("ws-b") == null);
    reg.remove("ws-missing");
    try std.testing.expectEqual(@as(usize, 2), reg.len);
}

test "a workspace list that doesn't parse is kept aside, not overwritten" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var env_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    // DOVER_HOME, not XDG_CONFIG_HOME: macOS ignores XDG and would write under HOME.
    const home = try std.fmt.bufPrintSentinel(&env_buf, "DOVER_HOME={s}", .{dir}, 0);
    const vars = [_:null]?[*:0]const u8{ "HOME=/nonexistent", home.ptr };
    const env: std.process.Environ = .{ .block = .{ .slice = &vars } };
    const sys: Sys = .{ .gpa = testing.allocator, .io = io, .env = env };
    const path = try paths.file(sys, .config, FILE);
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    const text = "[[workspace]]\nid = \"ws_a\"\nname = \"Work\\q\"\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });

    var reg: Registry = undefined;
    load(sys, &reg);
    try testing.expectEqual(@as(usize, 0), reg.len);
    var out: [256]u8 = undefined;
    const notice = bad_file.take(&out).?;
    const want = "Workspace list couldn't be read, kept as .bad-";
    try testing.expect(std.mem.startsWith(u8, notice, want));
    try testing.expect(std.mem.endsWith(u8, notice, HINT));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
}
