// Turns a collection or folder id into the ordered requests the runner executes: depth-first, a
// level's own requests before its subfolders. Items borrow the store snapshot for `request`, so
// the store must stay open, with no reload, for the whole run.

const std = @import("std");
const model = @import("../model/root.zig");
const Store = @import("../store/Store.zig");
const RunItem = @import("run_one.zig").RunItem;

pub const Error = error{TargetNotFound} || std.mem.Allocator.Error;

// Walk the collection or folder whose id is `target_id`. Errors if no such node exists.
pub fn walk(a: std.mem.Allocator, store: *Store, target_id: []const u8) Error![]RunItem {
    var out: std.ArrayList(RunItem) = .empty;
    for (store.workspace.collections) |*coll| {
        if (std.mem.eql(u8, coll.id, target_id)) {
            try walk_children(a, store, coll.folders, coll.requests, coll.name, &out);
            return out.toOwnedSlice(a);
        }
        if (try walk_if_folder(a, store, coll.folders, coll.name, target_id, &out)) return out.toOwnedSlice(a);
    }
    return error.TargetNotFound;
}

// If `target_id` names a folder anywhere under `folders`, walk it with the accumulated path and
// return true; otherwise false.
fn walk_if_folder(a: std.mem.Allocator, store: *Store, folders: []const model.Folder, path: []const u8, target_id: []const u8, out: *std.ArrayList(RunItem)) Error!bool {
    for (folders) |*f| {
        const child_path = try join(a, path, f.name);
        if (std.mem.eql(u8, f.id, target_id)) {
            try walk_children(a, store, f.folders, f.requests, child_path, out);
            return true;
        }
        if (try walk_if_folder(a, store, f.folders, child_path, target_id, out)) return true;
    }
    return false;
}

// The display name of the collection or folder `target_id`: a collection's own name, a
// folder's path from its collection ("Shop / Orders / Refunds"), as the run's rows read.
// Null when there is no such node.
pub fn target_name(a: std.mem.Allocator, collections: []const model.Collection, target_id: []const u8) std.mem.Allocator.Error!?[]const u8 {
    for (collections) |*coll| {
        if (std.mem.eql(u8, coll.id, target_id)) return try a.dupe(u8, coll.name);
        if (try folder_path(a, coll.folders, coll.name, target_id)) |p| return p;
    }
    return null;
}

fn folder_path(a: std.mem.Allocator, folders: []const model.Folder, path: []const u8, target_id: []const u8) std.mem.Allocator.Error!?[]const u8 {
    for (folders) |*f| {
        const here = try join(a, path, f.name);
        if (std.mem.eql(u8, f.id, target_id)) return here;
        if (try folder_path(a, f.folders, here, target_id)) |p| return p;
    }
    return null;
}

fn walk_children(a: std.mem.Allocator, store: *Store, folders: []const model.Folder, requests: []const model.Request, path: []const u8, out: *std.ArrayList(RunItem)) Error!void {
    for (requests) |*r| try out.append(a, try make_item(a, store, r, path));
    for (folders) |*f| try walk_children(a, store, f.folders, f.requests, try join(a, path, f.name), out);
}

fn make_item(a: std.mem.Allocator, store: *Store, req: *const model.Request, path: []const u8) Error!RunItem {
    var request = req.*; // borrows the store snapshot; valid while the store stays open
    request.auth = store.auth_for(req.id, req.auth);
    return .{
        .id = try a.dupe(u8, req.id),
        .name = try join(a, path, req.name),
        .path = path,
        .request = request,
        .collection_dir = try a.dupe(u8, store.collection_dir(req.id) orelse store.root),
        .place = store.place_of(a, req.id) catch &.{},
    };
}

fn join(a: std.mem.Allocator, path: []const u8, name: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s} / {s}", .{ path, name });
}

const testing = std.testing;
const Sys = @import("../platform/sys.zig").Sys;
const seed_fixture = @import("../store/seed_fixture.zig");
const test_dir = @import("../store/test_dir.zig");

test "walk: depth-first, requests before subfolders, full-path names" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [256]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-enum-test", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};

    const req = struct {
        fn r(id: []const u8, name: []const u8) model.Request {
            return .{ .id = id, .name = name, .method = .GET, .url = "https://example.com" };
        }
    }.r;
    const ws: model.Workspace = .{ .id = "ws", .name = "WS", .collections = &.{.{
        .id = "c1",
        .name = "Top",
        .requests = &.{ req("a", "A"), req("b", "B") },
        .folders = &.{.{ .id = "f1", .name = "Auth", .requests = &.{req("c", "C")} }},
    }} };
    try seed_fixture.write(sys, dir, ws);

    var store = try Store.open(sys, dir);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const items = try walk(a, &store, "c1");
    try testing.expectEqual(@as(usize, 3), items.len);
    try testing.expectEqualStrings("Top / A", items[0].name);
    try testing.expectEqualStrings("Top / B", items[1].name);
    try testing.expectEqualStrings("Top / Auth / C", items[2].name);
    try testing.expectEqualStrings("a", items[0].id);

    // Walking only the folder yields only its request, still with the full path.
    const folder_items = try walk(a, &store, "f1");
    try testing.expectEqual(@as(usize, 1), folder_items.len);
    try testing.expectEqualStrings("Top / Auth / C", folder_items[0].name);

    try testing.expectError(error.TargetNotFound, walk(a, &store, "nope"));
}

test "target_name: a collection by its name, a folder by its path from the collection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const colls = [_]model.Collection{
        .{ .id = "c0", .name = "Other" },
        .{ .id = "c1", .name = "Shop", .folders = &.{
            .{ .id = "f1", .name = "Orders", .folders = &.{.{ .id = "f2", .name = "Refunds" }} },
            .{ .id = "f3", .name = "Users" },
        } },
    };
    try testing.expectEqualStrings("Shop", (try target_name(a, &colls, "c1")).?);
    try testing.expectEqualStrings("Shop / Orders", (try target_name(a, &colls, "f1")).?);
    try testing.expectEqualStrings("Shop / Orders / Refunds", (try target_name(a, &colls, "f2")).?);
    try testing.expectEqualStrings("Shop / Users", (try target_name(a, &colls, "f3")).?);
    try testing.expect((try target_name(a, &colls, "gone")) == null);
}

test "walk: a run sends the auth a request inherits, and a request's own as it is" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [256]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-enum-auth", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};

    const ws: model.Workspace = .{ .id = "ws", .name = "WS", .collections = &.{.{
        .id = "c1",
        .name = "Top",
        .auth = .{ .kind = .bearer, .bearer_token = "{{token}}" },
        .requests = &.{
            .{ .id = "a", .name = "A", .method = .GET, .url = "/a", .auth = .{ .kind = .inherit } },
            .{ .id = "b", .name = "B", .method = .GET, .url = "/b", .auth = .{ .kind = .none } },
        },
        .folders = &.{.{ .id = "f1", .name = "F", .auth = .{ .kind = .basic, .basic_username = "ann" }, .requests = &.{
            .{ .id = "c", .name = "C", .method = .GET, .url = "/c", .auth = .{ .kind = .inherit } },
        } }},
    }} };
    try seed_fixture.write(sys, dir, ws);
    var store = try Store.open(sys, dir);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const items = try walk(arena.allocator(), &store, "c1");
    try testing.expectEqual(model.Auth.Kind.bearer, items[0].request.auth.kind);
    try testing.expectEqualStrings("{{token}}", items[0].request.auth.bearer_token);
    try testing.expectEqual(model.Auth.Kind.none, items[1].request.auth.kind);
    try testing.expectEqual(model.Auth.Kind.basic, items[2].request.auth.kind);
}
