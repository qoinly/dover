const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const paths = @import("../platform/paths.zig");
const reader = @import("toml/reader.zig");
const ast = @import("toml/ast.zig");
const Writer = @import("toml/writer.zig").Writer;
const draft_store = @import("draft_store.zig");
const workspace_registry = @import("workspace_registry.zig");

// <state>/session.toml holds one bucket of open tabs and the active index per workspace, so a
// relaunch or a workspace switch reopens where you left off. Draft tabs are stored by draft uid,
// saved tabs by request id. Best-effort: a missing or corrupt file means no session to restore.

const FILE = "session.toml";
const MAX = 16; // tabs per workspace bucket
// Workspace buckets in the file (a hand-edit guard), with room past the registry for the buckets
// removed workspaces keep until their trash is purged: the active one is written last, so a cap
// at the registry's size would cut it first.
const MAX_WS = 2 * workspace_registry.MAX;
const READ_LIMIT = std.Io.Limit.limited(1 << 20);

pub const Kind = enum { request, variables };

pub const Tab = struct {
    kind: Kind,
    id: []const u8 = "", // request id / draft uid; or a variables tab's scope id
    draft: bool = false,
    method: []const u8 = "GET", // only meaningful for a draft (restores its strip chip)
    scope: []const u8 = "workspace", // variables tabs: the scope_type tag
    variant: []const u8 = "", // variables tabs: the active variant id ("" = defaults)
};

pub const Bucket = struct {
    workspace: []const u8 = "",
    active_tab: usize = 0,
    tabs: []const Tab = &.{},
};

// Replaces `workspace`'s bucket and keeps every other one on disk. An empty tab list drops it.
pub fn save(sys: Sys, workspace: []const u8, active_tab: usize, tabs: []const Tab) void {
    save_impl(sys, workspace, active_tab, tabs) catch {};
}

fn save_impl(sys: Sys, workspace: []const u8, active_tab: usize, tabs: []const Tab) !void {
    const path = try paths.file(sys, .state, FILE);
    defer sys.gpa.free(path);
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const existing = load(sys, arena.allocator());

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sys.gpa);
    var w = Writer{ .buf = &buf, .gpa = sys.gpa };
    for (existing) |b| {
        if (std.mem.eql(u8, b.workspace, workspace)) continue; // replaced (or dropped) below
        try write_bucket(&w, b);
    }
    if (tabs.len > 0) try write_bucket(&w, .{ .workspace = workspace, .active_tab = active_tab, .tabs = tabs });

    try draft_store.write_atomic(sys, path, buf.items);
}

fn write_bucket(w: *Writer, b: Bucket) !void {
    try w.array("ws");
    try w.string("id", b.workspace);
    try w.int("active_tab", @intCast(b.active_tab));
    for (b.tabs) |t| {
        try w.array("tab");
        try w.string("ws", b.workspace);
        try w.string("kind", @tagName(t.kind));
        if (t.kind == .request) {
            try w.string("id", t.id);
            try w.boolean("draft", t.draft);
            if (t.draft) try w.string("method", t.method);
        } else {
            if (t.id.len > 0) try w.string("id", t.id);
            try w.string("scope", t.scope);
            if (t.variant.len > 0) try w.string("variant", t.variant);
        }
    }
}

// Every workspace's bucket, loaded into `arena`. Empty slice if missing/corrupt.
pub fn load(sys: Sys, arena: std.mem.Allocator) []const Bucket {
    return load_impl(sys, arena) catch &.{};
}

fn load_impl(sys: Sys, arena: std.mem.Allocator) ![]const Bucket {
    const path = try paths.file(sys, .state, FILE);
    defer sys.gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, READ_LIMIT) catch return &.{};
    defer sys.gpa.free(bytes);
    const doc = try reader.parse(arena, bytes);
    return decode(arena, doc);
}

// The bucket for one workspace, or null. Slices live in `arena`.
pub fn bucket(sys: Sys, arena: std.mem.Allocator, workspace: []const u8) ?Bucket {
    for (load(sys, arena)) |b| if (std.mem.eql(u8, b.workspace, workspace)) return b;
    return null;
}

// Whether a workspace other than `except` lists the draft: all of them keep their drafts in one folder.
pub fn lists_draft(buckets: []const Bucket, draft: []const u8, except: []const u8) bool {
    for (buckets) |b| {
        if (std.mem.eql(u8, b.workspace, except)) continue;
        for (b.tabs) |t| if (t.draft and std.mem.eql(u8, t.id, draft)) return true;
    }
    return false;
}

// Group the flat `[[ws]]` (id + active_tab) and `[[tab]]` (ws-tagged) sections back
// into per-workspace buckets. Tolerant of any section order and a missing `[[ws]]`.
fn decode(arena: std.mem.Allocator, doc: ast.Doc) ![]const Bucket {
    var build: std.ArrayList(BucketBuild) = .empty;
    for (doc.sections) |sec| {
        if (std.mem.eql(u8, sec.path, "ws")) {
            const id = sec.table.get_string("id") orelse continue;
            const b = (try find_or_add(arena, &build, id)) orelse continue;
            b.active_tab = std.math.lossyCast(usize, sec.table.get_int("active_tab") orelse 0);
        } else if (std.mem.eql(u8, sec.path, "tab")) {
            const ws = sec.table.get_string("ws") orelse continue;
            const kind_str = sec.table.get_string("kind") orelse continue;
            const kind = std.meta.stringToEnum(Kind, kind_str) orelse continue;
            const b = (try find_or_add(arena, &build, ws)) orelse continue;
            if (b.tabs.items.len >= MAX) continue;
            try b.tabs.append(arena, .{
                .kind = kind,
                .id = sec.table.get_string("id") orelse "",
                .draft = sec.table.get_bool("draft") orelse false,
                .method = sec.table.get_string("method") orelse "GET",
                .scope = sec.table.get_string("scope") orelse "workspace",
                .variant = sec.table.get_string("variant") orelse "",
            });
        }
    }
    const out = try arena.alloc(Bucket, build.items.len);
    for (build.items, 0..) |*b, i| out[i] = .{
        .workspace = b.workspace,
        .active_tab = b.active_tab,
        .tabs = try b.tabs.toOwnedSlice(arena),
    };
    return out;
}

const BucketBuild = struct {
    workspace: []const u8,
    active_tab: usize = 0,
    tabs: std.ArrayList(Tab) = .empty,
};

// The bucket for `ws`, creating it if new. Null once the workspace cap is hit. The
// returned pointer is used immediately by the caller and never held across another
// call (a later append can realloc the list).
fn find_or_add(arena: std.mem.Allocator, list: *std.ArrayList(BucketBuild), ws: []const u8) !?*BucketBuild {
    for (list.items) |*b| if (std.mem.eql(u8, b.workspace, ws)) return b;
    if (list.items.len >= MAX_WS) return null;
    try list.append(arena, .{ .workspace = ws });
    return &list.items[list.items.len - 1];
}

test "session buckets group by workspace and round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };
    try write_bucket(&w, .{ .workspace = "ws-1", .active_tab = 2, .tabs = &.{
        .{ .kind = .request, .id = "req-a", .draft = false },
        .{ .kind = .variables },
        .{ .kind = .request, .id = "draft-3", .draft = true, .method = "POST" },
    } });
    try write_bucket(&w, .{ .workspace = "ws-2", .active_tab = 0, .tabs = &.{
        .{ .kind = .request, .id = "req-x", .draft = false },
    } });

    const doc = try reader.parse(a, buf.items);
    const buckets = try decode(a, doc);
    try std.testing.expectEqual(@as(usize, 2), buckets.len);

    const b1 = buckets[0];
    try std.testing.expectEqualStrings("ws-1", b1.workspace);
    try std.testing.expectEqual(@as(usize, 2), b1.active_tab);
    try std.testing.expectEqual(@as(usize, 3), b1.tabs.len);
    try std.testing.expectEqualStrings("req-a", b1.tabs[0].id);
    try std.testing.expectEqual(Kind.variables, b1.tabs[1].kind);
    try std.testing.expect(b1.tabs[2].draft);
    try std.testing.expectEqualStrings("POST", b1.tabs[2].method);

    const b2 = buckets[1];
    try std.testing.expectEqualStrings("ws-2", b2.workspace);
    try std.testing.expectEqual(@as(usize, 1), b2.tabs.len);
    try std.testing.expectEqualStrings("req-x", b2.tabs[0].id);
}
