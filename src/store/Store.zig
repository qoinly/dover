const std = @import("std");
const log_safe = @import("../platform/log_safe.zig");
const model = @import("../model/root.zig");
const Sys = @import("../platform/sys.zig").Sys;
const layout = @import("layout.zig");
const codec = @import("codec.zig");
const ids = @import("ids.zig");
const ast = @import("toml/ast.zig");
const reader = @import("toml/reader.zig");
const Writer = @import("toml/writer.zig").Writer;
const Index = @import("Index.zig");
const VarStore = @import("VarStore.zig");
const test_dir = @import("test_dir.zig");

// The workspace store. Reads the on-disk TOML tree into an arena-backed snapshot
// the UI consumes as *const model.Workspace, plus an id index for later mutation.
// Files are the source of truth; the snapshot is a cache that reload() rebuilds.

sys: Sys,
arena: std.heap.ArenaAllocator,
root: []const u8, // absolute path to the workspace directory (stable across reloads)
workspace: *const model.Workspace,
index: Index,
id_scratch: [ids.MAX]u8 = undefined, // the id a create or duplicate returns, valid until the next mutation
// Entity files the last load skipped because they could not be read or parsed: one corrupt file
// drops out of the tree, never the whole workspace. Reasons go to the log.
skipped: usize = 0,
// The last mutation's disk commit succeeded but the snapshot refresh failed:
// the tree shown is the pre-mutation one until a later reload heals it.
stale: bool = false,
// Bumped once per committed mutation (every write funnels through refresh). A monotonic
// change signal for observers that react to edits without diffing the tree.
rev: u64 = 0,
// Snapshots a reload replaced, kept until release_retired: the UI builds part of a frame
// (its overlay) before the tick that reloads, and draws it after, so those nodes still
// point into the old tree until the frame is on screen. A frame may reload more than once
// (a mutation, then a sync), hence a list.
retired: std.ArrayListUnmanaged(std.heap.ArenaAllocator) = .empty,
// A batch of mutations in one go (a sync pull, an import): nothing renders between them, so
// only the tree live when the batch began is kept for the frame; the ones made inside it go
// as soon as they are replaced. Without it a pull of N objects would hold N trees.
batch_depth: u32 = 0,
batch_fresh: bool = false, // the live tree was made inside the current batch

const Store = @This();
const READ_LIMIT = std.Io.Limit.limited(8 << 20); // 8 MB per entity file

pub fn open(sys: Sys, root_dir: []const u8) !Store {
    const root = try sys.gpa.dupe(u8, root_dir);
    errdefer sys.gpa.free(root);
    // If the walk fails (a malformed file, out of memory) the arena must not leak,
    // since the caller never receives the Store to deinit.
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    errdefer arena.deinit();
    var index: Index = .{};
    var skipped: usize = 0;
    const ws = try read_workspace(arena.allocator(), sys, &index, root, &skipped);
    return .{ .sys = sys, .arena = arena, .root = root, .workspace = ws, .index = index, .skipped = skipped };
}

// Stands in when the workspace at `root_dir` can't be opened: one with its id and name and nothing in
// it, so what draws the app need not ask whether there is a store. `reopen` makes it a real one.
pub fn unopened(sys: Sys, root_dir: []const u8, id: []const u8, name: []const u8) Store {
    const none: model.Workspace = .{ .id = "", .name = "" };
    var arena: std.heap.ArenaAllocator = .init(sys.gpa);
    const ws: *const model.Workspace = blk: {
        const a = arena.allocator();
        const w = a.create(model.Workspace) catch break :blk &none;
        w.* = .{ .id = a.dupe(u8, id) catch "", .name = a.dupe(u8, name) catch "" };
        break :blk w;
    };
    const root: []const u8 = sys.gpa.dupe(u8, root_dir) catch "";
    return .{ .sys = sys, .arena = arena, .root = root, .workspace = ws, .index = .{} };
}

// Rebuilds the snapshot from disk in a fresh arena, swapped in only on success, so a failed
// reload leaves the prior snapshot intact.
pub fn reload(self: *Store) !void {
    try self.retired.ensureUnusedCapacity(self.sys.gpa, 1); // room to retire the old tree
    var arena = std.heap.ArenaAllocator.init(self.sys.gpa);
    errdefer arena.deinit();
    var index: Index = .{};
    var skipped: usize = 0;
    const ws = try read_workspace(arena.allocator(), self.sys, &index, self.root, &skipped);
    self.retire(self.arena);
    self.arena = arena;
    self.index = index;
    self.workspace = ws;
    self.skipped = skipped;
    self.stale = false;
}

// The refresh after a mutation. The write already happened, so a failure here must not fail the
// mutation: the previous snapshot stays, marked stale, until a later reload succeeds.
fn refresh(self: *Store) void {
    self.rev +%= 1;
    self.reload() catch {
        self.reload() catch |err| {
            std.log.err("store: snapshot refresh: {s}", .{@errorName(err)});
            self.stale = true;
        };
    };
}

// Switches to another workspace directory. Like reload, the new tree is built first, so a
// failure leaves the current workspace intact.
pub fn reopen(self: *Store, new_root: []const u8) !void {
    try self.retired.ensureUnusedCapacity(self.sys.gpa, 1); // room to retire the old tree
    const root = try self.sys.gpa.dupe(u8, new_root);
    errdefer self.sys.gpa.free(root);
    var arena = std.heap.ArenaAllocator.init(self.sys.gpa);
    errdefer arena.deinit();
    var index: Index = .{};
    var skipped: usize = 0;
    const ws = try read_workspace(arena.allocator(), self.sys, &index, root, &skipped);
    self.sys.gpa.free(self.root);
    self.root = root;
    self.retire(self.arena);
    self.arena = arena;
    self.index = index;
    self.workspace = ws;
    self.skipped = skipped;
    self.stale = false;
}

pub fn deinit(self: *Store) void {
    self.release_retired();
    self.retired.deinit(self.sys.gpa);
    self.arena.deinit();
    self.sys.gpa.free(self.root);
}

// Keep a replaced snapshot alive until release_retired, unless a batch made it (nothing can
// point into that one). The caller reserved the room before it built the new tree, so the
// swap cannot fail half way. Either way the tree swapped in next counts as the batch's.
fn retire(self: *Store, old: std.heap.ArenaAllocator) void {
    std.debug.assert(self.retired.items.len < self.retired.capacity);
    var gone = old;
    if (self.batch_depth > 0 and self.batch_fresh)
        gone.deinit()
    else
        self.retired.appendAssumeCapacity(gone);
    if (self.batch_depth > 0) self.batch_fresh = true;
    std.debug.assert(self.batch_depth > 0 or !self.batch_fresh);
}

// Bracket many mutations made in one go, with no frame drawn between them (see batch_depth).
// Batches nest; the outermost decides.
pub fn begin_batch(self: *Store) void {
    std.debug.assert(self.batch_depth < 64);
    if (self.batch_depth == 0) self.batch_fresh = false;
    self.batch_depth += 1;
    std.debug.assert(self.batch_depth > 0);
}

pub fn end_batch(self: *Store) void {
    std.debug.assert(self.batch_depth > 0); // paired with begin_batch
    self.batch_depth -= 1;
    if (self.batch_depth == 0) self.batch_fresh = false;
    std.debug.assert(self.batch_depth > 0 or !self.batch_fresh);
}

// Free the snapshots reloads replaced. The app calls it at the start of a frame, when the
// last frame is on screen and nothing built from an old tree is left.
pub fn release_retired(self: *Store) void {
    std.debug.assert(self.retired.items.len <= self.retired.capacity);
    for (self.retired.items) |*a| a.deinit();
    self.retired.clearRetainingCapacity();
    std.debug.assert(self.retired.items.len == 0);
}

// Every mutation writes files atomically (temp then rename) and then reloads the snapshot, so the
// tree and the index always match the disk. Create and duplicate return the new id, valid until
// the next mutation.

pub fn create_collection(self: *Store, name: []const u8) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const id = ids.new(self.sys.io, .collection, &self.id_scratch);
    const cols_dir = try join(a, self.root, layout.collections_dir);
    const slug = try self.unique_slug(a, cols_dir, name, id, .dir, null);
    const dir = try join(a, cols_dir, slug);
    try std.Io.Dir.cwd().createDirPath(self.sys.io, dir);
    const seq = self.next_seq(self.workspace.id, .collection);
    try self.write(a, dir, layout.collection_file, try emit_collection(a, .{ .id = id, .name = name }, seq));
    self.refresh();
    return id;
}

pub fn create_folder(self: *Store, parent_id: []const u8, name: []const u8) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const pdir = self.parent_content_dir(parent_id) orelse return error.ParentNotFound;
    const id = ids.new(self.sys.io, .folder, &self.id_scratch);
    const folders_dir = try join(a, pdir, layout.folders_dir);
    const slug = try self.unique_slug(a, folders_dir, name, id, .dir, null);
    const dir = try join(a, folders_dir, slug);
    try std.Io.Dir.cwd().createDirPath(self.sys.io, dir);
    const seq = self.next_seq(parent_id, .folder);
    try self.write(a, dir, layout.folder_file, try emit_folder(a, .{ .id = id, .name = name }, seq));
    self.refresh();
    return id;
}

pub fn create_request(self: *Store, parent_id: []const u8, name: []const u8, method: model.Method, protocol: model.Protocol) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const pdir = self.parent_content_dir(parent_id) orelse return error.ParentNotFound;
    const id = ids.new(self.sys.io, .request, &self.id_scratch);
    const req_dir = try join(a, pdir, layout.requests_dir);
    try std.Io.Dir.cwd().createDirPath(self.sys.io, req_dir);
    const slug = try self.unique_slug(a, req_dir, name, id, .file, null);
    const seq = self.next_seq(parent_id, .request);
    const req: model.Request = .{ .id = id, .name = name, .method = method, .protocol = protocol, .url = "" };
    try self.write(a, req_dir, try toml_name(a, slug), try emit_request(a, req, seq));
    self.refresh();
    return id;
}

// Rewrite an existing request's file with edited content (from the editors). The
// file and its slug and seq are preserved (a name change is a rename, not this).
pub fn update_request(self: *Store, req: model.Request) !void {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(req.id) orelse return error.NotFound;
    if (e.kind != .request) return error.NotFound;
    try self.write_path(a, e.path, try emit_request(a, req, e.seq));
    self.refresh();
}

// Save a response as a named example under a request, persisted inline in the request
// file. Returns the new example id (stable until the next mutation). Example names are
// unique per request, matching the sidebar's one-name-one-example model.
pub fn add_example(self: *Store, request_id: []const u8, ex: model.SavedResponse) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(request_id) orelse return error.NotFound;
    if (e.kind != .request) return error.NotFound;
    const doc = (try parse_doc(a, self.sys, e.path)) orelse return error.NotFound;
    var req = try codec.decode_request(a, doc);
    for (req.examples) |x| if (std.mem.eql(u8, x.name, ex.name)) return error.NameTaken;
    var list: std.ArrayList(model.SavedResponse) = .empty;
    try list.appendSlice(a, req.examples);
    var new_ex = ex;
    const new_id = ids.new(self.sys.io, .example, &self.id_scratch);
    new_ex.id = new_id;
    try list.append(a, new_ex);
    req.examples = try list.toOwnedSlice(a);
    try self.write_path(a, e.path, try emit_request(a, req, e.seq));
    self.refresh();
    return new_id;
}

pub fn delete_example(self: *Store, request_id: []const u8, example_id: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(request_id) orelse return error.NotFound;
    if (e.kind != .request) return error.NotFound;
    const doc = (try parse_doc(a, self.sys, e.path)) orelse return error.NotFound;
    var req = try codec.decode_request(a, doc);
    var list: std.ArrayList(model.SavedResponse) = .empty;
    for (req.examples) |x| {
        if (!std.mem.eql(u8, x.id, example_id)) try list.append(a, x);
    }
    req.examples = try list.toOwnedSlice(a);
    try self.write_path(a, e.path, try emit_request(a, req, e.seq));
    self.refresh();
}

// Rename one example. Names stay unique per request (checked against the others).
pub fn rename_example(self: *Store, request_id: []const u8, example_id: []const u8, name: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(request_id) orelse return error.NotFound;
    if (e.kind != .request) return error.NotFound;
    const doc = (try parse_doc(a, self.sys, e.path)) orelse return error.NotFound;
    var req = try codec.decode_request(a, doc);
    for (req.examples) |x| {
        if (!std.mem.eql(u8, x.id, example_id) and std.mem.eql(u8, x.name, name)) return error.NameTaken;
    }
    const list = try a.dupe(model.SavedResponse, req.examples);
    var found = false;
    for (list) |*x| if (std.mem.eql(u8, x.id, example_id)) {
        x.name = name;
        found = true;
    };
    if (!found) return error.NotFound;
    req.examples = list;
    try self.write_path(a, e.path, try emit_request(a, req, e.seq));
    self.refresh();
}

// Copy one example right after it in its request, named "<name> copy" (then "<name> copy 2", ...)
// so names stay unique per request. The copy is never the default. Returns the copy's id.
pub fn duplicate_example(self: *Store, request_id: []const u8, example_id: []const u8) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(request_id) orelse return error.NotFound;
    if (e.kind != .request) return error.NotFound;
    const doc = (try parse_doc(a, self.sys, e.path)) orelse return error.NotFound;
    var req = try codec.decode_request(a, doc);
    const at = for (req.examples, 0..) |x, i| {
        if (std.mem.eql(u8, x.id, example_id)) break i;
    } else return error.NotFound;
    var copy = req.examples[at];
    copy.name = try copy_name(a, req.examples, copy.name);
    copy.is_default = false;
    const new_id = ids.new(self.sys.io, .example, &self.id_scratch);
    copy.id = new_id;
    // After the original and the copies already right behind it, so the newest copy is last.
    var end = at + 1;
    while (end < req.examples.len and is_copy_of(req.examples[at].name, req.examples[end].name)) end += 1;
    var list: std.ArrayList(model.SavedResponse) = .empty;
    try list.appendSlice(a, req.examples[0..end]);
    try list.append(a, copy);
    try list.appendSlice(a, req.examples[end..]);
    req.examples = try list.toOwnedSlice(a);
    try self.write_path(a, e.path, try emit_request(a, req, e.seq));
    self.refresh();
    return new_id;
}

// Whether `name` is "<of> copy" or "<of> copy N", as copy_name makes them.
fn is_copy_of(of: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, of)) return false;
    const rest = name[of.len..];
    if (!std.mem.startsWith(u8, rest, " copy")) return false;
    const n = rest[" copy".len..];
    if (n.len == 0) return true;
    if (n[0] != ' ' or n.len == 1) return false;
    for (n[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

// "<name> copy", or the first "<name> copy N" no example of the request has.
fn copy_name(a: std.mem.Allocator, examples: []const model.SavedResponse, name: []const u8) ![]const u8 {
    var n: usize = 1;
    while (n <= examples.len + 1) : (n += 1) {
        const want = if (n == 1) try std.fmt.allocPrint(a, "{s} copy", .{name}) else try std.fmt.allocPrint(a, "{s} copy {d}", .{ name, n });
        const taken = for (examples) |x| {
            if (std.mem.eql(u8, x.name, want)) break true;
        } else false;
        if (!taken) return want;
    }
    unreachable; // examples.len + 1 candidates, at most examples.len taken
}

// Mark one example as the request's default (clears the flag on the others).
pub fn set_default_example(self: *Store, request_id: []const u8, example_id: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(request_id) orelse return error.NotFound;
    if (e.kind != .request) return error.NotFound;
    const doc = (try parse_doc(a, self.sys, e.path)) orelse return error.NotFound;
    var req = try codec.decode_request(a, doc);
    const list = try a.dupe(model.SavedResponse, req.examples);
    for (list) |*x| x.is_default = std.mem.eql(u8, x.id, example_id);
    req.examples = list;
    try self.write_path(a, e.path, try emit_request(a, req, e.seq));
    self.refresh();
}

pub fn duplicate_request(self: *Store, id: []const u8) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(id) orelse return error.NotFound;
    if (e.kind != .request) return error.NotFound;
    const doc = (try parse_doc(a, self.sys, e.path)) orelse return error.NotFound;
    var req = try codec.decode_request(a, doc);
    req.id = ids.new(self.sys.io, .request, &self.id_scratch);
    req.name = try std.fmt.allocPrint(a, "{s} copy", .{req.name});
    const req_dir = std.fs.path.dirname(e.path) orelse return error.NotFound;
    const slug = try self.unique_slug(a, req_dir, req.name, req.id, .file, null);
    const seq = self.next_seq(e.parent_id, .request);
    try self.write(a, req_dir, try toml_name(a, slug), try emit_request(a, req, seq));
    self.refresh();
    return req.id;
}

// Deep-copy a folder as a sibling (its subtree with fresh ids, named "X copy").
pub fn duplicate_folder(self: *Store, id: []const u8) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(id) orelse return error.NotFound;
    if (e.kind != .folder) return error.NotFound;
    const src = self.find_folder(id) orelse return error.NotFound;
    // <parent_content>/folders/<slug>/folder.toml: the folders/ dir is two up.
    const folder_dir = std.fs.path.dirname(e.path) orelse return error.NotFound;
    const folders_dir = std.fs.path.dirname(folder_dir) orelse return error.NotFound;
    const new_id = try new_id_arena(self, a, .folder);
    const name = try std.fmt.allocPrint(a, "{s} copy", .{src.name});
    const slug = try self.unique_slug(a, folders_dir, name, new_id, .dir, null);
    const dir = try join(a, folders_dir, slug);
    try std.Io.Dir.cwd().createDirPath(self.sys.io, dir);
    const seq = self.next_seq(e.parent_id, .folder);
    try self.write(a, dir, layout.folder_file, try emit_folder(a, .{ .id = new_id, .name = name, .auth = src.auth }, seq));
    try self.write_subtree(a, dir, src.folders, src.requests, null);
    self.refresh();
    return self.stash_id(new_id);
}

// Deep-copy a collection (its subtree with fresh ids, named "X copy").
pub fn duplicate_collection(self: *Store, id: []const u8) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const src = find_collection(self.workspace, id) orelse return error.NotFound;
    const cols_dir = try join(a, self.root, layout.collections_dir);
    const new_id = try new_id_arena(self, a, .collection);
    const name = try std.fmt.allocPrint(a, "{s} copy", .{src.name});
    const slug = try self.unique_slug(a, cols_dir, name, new_id, .dir, null);
    const dir = try join(a, cols_dir, slug);
    try std.Io.Dir.cwd().createDirPath(self.sys.io, dir);
    const seq = self.next_seq(self.workspace.id, .collection);
    try self.write(a, dir, layout.collection_file, try emit_collection(a, .{ .id = new_id, .name = name, .auth = src.auth }, seq));
    try self.write_subtree(a, dir, src.folders, src.requests, null);
    self.refresh();
    return self.stash_id(new_id);
}

// Writes a parsed import as a new collection with fresh ids, like duplicate_collection.
// `folders` and `requests` are borrowed and only read.
pub fn import_collection(self: *Store, name: []const u8, folders: []const model.Folder, requests: []const model.Request) ![]const u8 {
    return self.import_collection_mapped(name, "", .{}, folders, requests, null);
}

// Where an import's own ids landed: the id the source gave a collection or folder, mapped to
// the fresh one the store gave it. Keys and values live in `a`.
pub const IdMap = struct {
    a: std.mem.Allocator,
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn put(self: *IdMap, old: []const u8, new: []const u8) !void {
        if (old.len == 0) return;
        try self.map.put(self.a, try self.a.dupe(u8, old), try self.a.dupe(u8, new));
    }
};

// import_collection, also recording in `ids` where `root_ref` (the source's id for the
// collection) and each folder that carries a source id landed. `root_auth` is the collection's.
pub fn import_collection_mapped(self: *Store, name: []const u8, root_ref: []const u8, root_auth: model.Auth, folders: []const model.Folder, requests: []const model.Request, ids_out: ?*IdMap) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const cols_dir = try join(a, self.root, layout.collections_dir);
    const new_id = try new_id_arena(self, a, .collection);
    const slug = try self.unique_slug(a, cols_dir, name, new_id, .dir, null);
    const dir = try join(a, cols_dir, slug);
    try std.Io.Dir.cwd().createDirPath(self.sys.io, dir);
    const seq = self.next_seq(self.workspace.id, .collection);
    try self.write(a, dir, layout.collection_file, try emit_collection(a, .{ .id = new_id, .name = name, .auth = root_auth }, seq));
    if (ids_out) |m| try m.put(root_ref, new_id);
    try self.write_subtree(a, dir, folders, requests, ids_out);
    self.refresh();
    return self.stash_id(new_id);
}

// Write `folders` + `requests` into a destination container dir, giving everything
// fresh ids. Children keep their own name; only the duplicated root gets " copy".
// Siblings are written in tree order with seq (i+1)*10 (the Index has no entries
// for the just-created parent yet, so next_seq can't sequence them).
fn write_subtree(self: *Store, a: std.mem.Allocator, dest: []const u8, folders: []const model.Folder, requests: []const model.Request, ids_out: ?*IdMap) !void {
    if (requests.len > 0) {
        const req_dir = try join(a, dest, layout.requests_dir);
        try std.Io.Dir.cwd().createDirPath(self.sys.io, req_dir);
        for (requests, 0..) |r, i| {
            var copy = r;
            copy.id = try new_id_arena(self, a, .request);
            const slug = try self.unique_slug(a, req_dir, copy.name, copy.id, .file, null);
            try self.write(a, req_dir, try toml_name(a, slug), try emit_request(a, copy, @intCast((i + 1) * 10)));
        }
    }
    for (folders, 0..) |*fld, i| {
        const folders_dir = try join(a, dest, layout.folders_dir);
        try std.Io.Dir.cwd().createDirPath(self.sys.io, folders_dir);
        const fid = try new_id_arena(self, a, .folder);
        if (ids_out) |m| try m.put(fld.id, fid);
        const slug = try self.unique_slug(a, folders_dir, fld.name, fid, .dir, null);
        const dir = try join(a, folders_dir, slug);
        try std.Io.Dir.cwd().createDirPath(self.sys.io, dir);
        try self.write(a, dir, layout.folder_file, try emit_folder(a, .{ .id = fid, .name = fld.name, .auth = fld.auth }, @intCast((i + 1) * 10)));
        try self.write_subtree(a, dir, fld.folders, fld.requests, ids_out);
    }
}

// A fresh id in `a` (not id_scratch, which a recursive duplicate would clobber).
fn new_id_arena(self: *Store, a: std.mem.Allocator, kind: ids.Kind) ![]const u8 {
    const buf = try a.alloc(u8, ids.MAX);
    return ids.new(self.sys.io, kind, buf);
}

// Copy an id into id_scratch so the returned slice survives the arena + reload.
fn stash_id(self: *Store, id: []const u8) []const u8 {
    const n = @min(id.len, self.id_scratch.len);
    @memcpy(self.id_scratch[0..n], id[0..n]);
    return self.id_scratch[0..n];
}

fn find_folder(self: *Store, id: []const u8) ?*const model.Folder {
    for (self.workspace.collections) |*c| if (find_folder_in(c.folders, id)) |f| return f;
    return null;
}

fn find_folder_in(folders: []const model.Folder, id: []const u8) ?*const model.Folder {
    for (folders) |*f| {
        if (std.mem.eql(u8, f.id, id)) return f;
        if (find_folder_in(f.folders, id)) |x| return x;
    }
    return null;
}

pub fn rename(self: *Store, id: []const u8, new_name: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(id) orelse return error.NotFound;
    switch (e.kind) {
        .request => try self.rename_request(a, id, e, new_name),
        .collection, .folder => try self.rename_container(a, id, e, new_name),
        .workspace => {
            // Only the manifest's name changes; the folder keeps its slug, so paths stay stable.
            var buf: std.ArrayList(u8) = .empty;
            var w = Writer{ .buf = &buf, .gpa = a };
            try codec.encode_workspace(&w, .{ .id = self.workspace.id, .name = new_name });
            try self.write_path(a, try join(a, self.root, layout.workspace_file), buf.items);
        },
    }
    self.refresh();
}

pub fn delete(self: *Store, id: []const u8) !void {
    const e = self.index.lookup(id) orelse return error.NotFound;
    switch (e.kind) {
        .request => try std.Io.Dir.cwd().deleteFile(self.sys.io, e.path),
        .collection, .folder => {
            const dir = std.fs.path.dirname(e.path) orelse return error.NotFound;
            try std.Io.Dir.cwd().deleteTree(self.sys.io, dir);
        },
        .workspace => return error.NotFound,
    }
    self.refresh();
}

// Writes a synced object under its own id, creating it or overwriting it in place, and moving it
// if its name or parent changed. `bytes` is its TOML, written verbatim with id and seq inside.
// Unlike create_*, it never mints an id. The workspace object only rewrites the root file.
pub fn upsert_by_id(self: *Store, id: []const u8, parent_id: []const u8, kind: Index.Kind, bytes: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (kind == .workspace) return self.upsert_workspace(a, bytes);
    std.debug.assert(id.len > 0);
    std.debug.assert(kind != .workspace); // handled above: the rest are containers or requests

    const old = self.index.lookup(id);
    // A pulled object under an existing id of another kind (a folder over a request) would move
    // that one's dir or file into the wrong place, and its children with it.
    if (old) |o| if (o.kind != kind) return error.KindMismatch;
    // A folder moved under itself (two devices moving folders into each other): refused before
    // anything on disk moves.
    const into_self = old != null and kind == .folder and self.is_within(parent_id, id);
    if (into_self) return error.MoveIntoSelf;
    const doc = reader.parse(a, bytes) catch null;
    const name = if (doc) |d| d.root.get_string("name") orelse id else id;
    const p: Pulled = .{ .a = a, .name = name, .id = id, .old = old };
    // A move that lands before a failed write leaves the index naming the old paths.
    errdefer self.refresh();
    switch (kind) {
        .collection => {
            const dir = try self.place_dir(p, try join(a, self.root, layout.collections_dir));
            try self.write_path(a, try join(a, dir, layout.collection_file), bytes);
        },
        .folder => {
            const pdir = self.parent_content_dir(parent_id) orelse return error.ParentNotFound;
            const dir = try self.place_dir(p, try join(a, pdir, layout.folders_dir));
            try self.write_path(a, try join(a, dir, layout.folder_file), bytes);
        },
        .request => {
            const pdir = self.parent_content_dir(parent_id) orelse return error.ParentNotFound;
            const req_dir = try join(a, pdir, layout.requests_dir);
            try std.Io.Dir.cwd().createDirPath(self.sys.io, req_dir);
            try self.write_path(a, try self.place_file(p, req_dir), bytes);
        },
        .workspace => unreachable,
    }
    self.refresh();
}

// The manifest's id names this workspace's variables file and trash dir: a synced one must be
// this workspace's own, never another workspace's or a path-climbing id.
fn upsert_workspace(self: *Store, a: std.mem.Allocator, bytes: []const u8) !void {
    const doc = reader.parse(a, bytes) catch return error.BadId;
    const body_id = doc.root.get_string("id") orelse return error.BadId;
    if (!ids.safe(body_id) or !std.mem.eql(u8, body_id, self.workspace.id)) return error.BadId;
    std.debug.assert(ids.safe(self.workspace.id)); // equal to a safe id
    try self.write_path(a, try join(a, self.root, layout.workspace_file), bytes);
    self.refresh();
    std.debug.assert(std.mem.eql(u8, self.workspace.id, body_id)); // the reload kept it
}

// Whether `parent_id` is `id` itself or sits anywhere under it in the index.
fn is_within(self: *Store, parent_id: []const u8, id: []const u8) bool {
    std.debug.assert(id.len > 0);
    var pid = parent_id;
    var hops: usize = 0;
    while (pid.len > 0) : (hops += 1) {
        if (std.mem.eql(u8, pid, id)) return true;
        if (hops > self.index.map.count()) return true; // a cycle already on disk: refuse too
        pid = (self.index.lookup(pid) orelse return false).parent_id;
    }
    std.debug.assert(hops <= self.index.map.count());
    return false;
}

// A pulled object being placed: its arena, name, id and the index entry it had, if any.
const Pulled = struct { a: std.mem.Allocator, name: []const u8, id: []const u8, old: ?Index.Entry };

// Where a pulled collection or folder goes. A new one gets a fresh slug dir. An existing one
// keeps its dir while its name and parent are unchanged (a dir named under older slug rules
// stays put), and otherwise is moved as a local rename or move would, children and all. The
// old dir is never pruned, which would delete them.
fn place_dir(self: *Store, p: Pulled, parent: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(self.sys.io, parent);
    const o = p.old orelse {
        const slug = try self.unique_slug(p.a, parent, p.name, p.id, .dir, null);
        const dir = try join(p.a, parent, slug);
        try cwd.createDirPath(self.sys.io, dir);
        return dir;
    };
    const old_dir = std.fs.path.dirname(o.path) orelse return error.NotFound;
    const same_parent = std.mem.eql(u8, std.fs.path.dirname(old_dir) orelse "", parent);
    if (same_parent and self.same_name(p.a, o.path, p.name)) return old_dir;
    const slug = try self.unique_slug(p.a, parent, p.name, p.id, .dir, old_dir);
    const dir = try join(p.a, parent, slug);
    if (!std.mem.eql(u8, dir, old_dir)) try self.rename_path(p.a, old_dir, dir);
    std.debug.assert(!std.mem.eql(u8, dir, parent));
    std.debug.assert(std.mem.startsWith(u8, dir, parent));
    return dir;
}

// The file a pulled request goes to: its own while its name and parent are unchanged, else
// its file moved to the new slug (the bytes are written over it after).
fn place_file(self: *Store, p: Pulled, req_dir: []const u8) ![]const u8 {
    std.debug.assert(req_dir.len > 0);
    const o = p.old orelse {
        const slug = try self.unique_slug(p.a, req_dir, p.name, p.id, .file, null);
        return join(p.a, req_dir, try toml_name(p.a, slug));
    };
    const same_parent = std.mem.eql(u8, std.fs.path.dirname(o.path) orelse "", req_dir);
    if (same_parent and self.same_name(p.a, o.path, p.name)) return o.path;
    const slug = try self.unique_slug(p.a, req_dir, p.name, p.id, .file, o.path);
    const path = try join(p.a, req_dir, try toml_name(p.a, slug));
    if (!std.mem.eql(u8, path, o.path)) try self.rename_path(p.a, o.path, path);
    std.debug.assert(std.mem.startsWith(u8, path, req_dir));
    return path;
}

// Whether the entity's file on disk already carries `name`, so a pull that only changed its
// body leaves its path alone.
fn same_name(self: *Store, a: std.mem.Allocator, path: []const u8, name: []const u8) bool {
    const doc = (parse_doc(a, self.sys, path) catch return false) orelse return false;
    const was = doc.root.get_string("name") orelse return false;
    std.debug.assert(path.len > 0);
    std.debug.assert(std.mem.endsWith(u8, path, layout.toml_ext)); // an entity's own file
    return std.mem.eql(u8, was, name);
}

// Moves a request or folder under a new parent, keeping its seq. Collections stay at the root.
pub fn move(self: *Store, id: []const u8, new_parent_id: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(id) orelse return error.NotFound;
    const pdir = self.parent_content_dir(new_parent_id) orelse return error.ParentNotFound;
    switch (e.kind) {
        .request => {
            const req_dir = try join(a, pdir, layout.requests_dir);
            try std.Io.Dir.cwd().createDirPath(self.sys.io, req_dir);
            const stem = std.fs.path.stem(std.fs.path.basename(e.path));
            const slug = try self.unique_slug(a, req_dir, stem, id, .file, e.path);
            try self.rename_path(a, e.path, try join(a, req_dir, try toml_name(a, slug)));
        },
        .folder => {
            const folders_dir = try join(a, pdir, layout.folders_dir);
            try std.Io.Dir.cwd().createDirPath(self.sys.io, folders_dir);
            const old_dir = std.fs.path.dirname(e.path) orelse return error.NotFound;
            const slug = try self.unique_slug(a, folders_dir, std.fs.path.basename(old_dir), id, .dir, old_dir);
            try self.rename_path(a, old_dir, try join(a, folders_dir, slug));
        },
        .collection, .workspace => return error.NotFound,
    }
    self.refresh();
}

// Places an entity just before `before_id` among its siblings, or last when null. Only its own
// seq is rewritten while its new neighbors leave a gap, a one-file diff that syncs cleanly; once
// the gap is used up the siblings are renumbered (i+1)*10.
pub fn reorder(self: *Store, id: []const u8, before_id: ?[]const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(id) orelse return error.NotFound;
    // The workspace snapshot holds the siblings in display order (seq, then name, then id).
    const current = try self.sibling_ids(a, e.parent_id, e.kind);
    var order: std.ArrayList([]const u8) = .empty;
    for (current) |sid| if (!std.mem.eql(u8, sid, id)) try order.append(a, sid);
    var at: usize = order.items.len;
    if (before_id) |b| {
        for (order.items, 0..) |sid, i| if (std.mem.eql(u8, sid, b)) {
            at = i;
            break;
        };
    }
    try order.insert(a, at, id);
    if (same_ids(order.items, current)) return; // already there

    const prev: u32 = if (at == 0) 0 else self.index.lookup(order.items[at - 1]).?.seq;
    const next: ?u32 = if (at + 1 < order.items.len) self.index.lookup(order.items[at + 1]).?.seq else null;
    if (next == null) {
        try self.set_seq(a, id, prev + 10);
    } else if (next.? > prev + 1) {
        try self.set_seq(a, id, prev + (next.? - prev) / 2);
    } else {
        for (order.items, 0..) |sid, i| {
            const want: u32 = @intCast((i + 1) * 10);
            if (self.index.lookup(sid).?.seq != want) try self.set_seq(a, sid, want);
        }
    }
    self.refresh();
}

fn same_ids(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

fn sibling_ids(self: *Store, a: std.mem.Allocator, parent_id: []const u8, kind: Index.Kind) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (kind == .collection) {
        for (self.workspace.collections) |c| try out.append(a, c.id);
        return out.items;
    }
    const folders: []const model.Folder, const requests: []const model.Request = find_children(self.workspace, parent_id) orelse return error.ParentNotFound;
    switch (kind) {
        .request => for (requests) |r| try out.append(a, r.id),
        .folder => for (folders) |f| try out.append(a, f.id),
        else => return error.NotFound,
    }
    return out.items;
}

fn find_children(ws: *const model.Workspace, parent_id: []const u8) ?struct { []const model.Folder, []const model.Request } {
    for (ws.collections) |c| {
        if (std.mem.eql(u8, c.id, parent_id)) return .{ c.folders, c.requests };
        if (find_children_in(c.folders, parent_id)) |hit| return hit;
    }
    return null;
}

fn find_children_in(folders: []const model.Folder, parent_id: []const u8) ?struct { []const model.Folder, []const model.Request } {
    for (folders) |f| {
        if (std.mem.eql(u8, f.id, parent_id)) return .{ f.folders, f.requests };
        if (find_children_in(f.folders, parent_id)) |hit| return hit;
    }
    return null;
}

// Rewrite one entity's file with a new seq, everything else as-is.
fn set_seq(self: *Store, a: std.mem.Allocator, id: []const u8, seq: u32) !void {
    const e = self.index.lookup(id) orelse return error.NotFound;
    const doc = (try parse_doc(a, self.sys, e.path)) orelse return error.NotFound;
    const bytes = switch (e.kind) {
        .request => try emit_request(a, try codec.decode_request(a, doc), seq),
        .folder => try emit_folder(a, codec.decode_folder(doc), seq),
        .collection => try emit_collection(a, codec.decode_collection(doc), seq),
        .workspace => return error.NotFound,
    };
    try self.write_path(a, e.path, bytes);
}

fn rename_request(self: *Store, a: std.mem.Allocator, id: []const u8, e: Index.Entry, new_name: []const u8) !void {
    const doc = (try parse_doc(a, self.sys, e.path)) orelse return error.NotFound;
    var req = try codec.decode_request(a, doc);
    req.name = new_name;
    const req_dir = std.fs.path.dirname(e.path) orelse return error.NotFound;
    const slug = try self.unique_slug(a, req_dir, new_name, id, .file, e.path);
    const new_path = try join(a, req_dir, try toml_name(a, slug));
    try self.write_path(a, new_path, try emit_request(a, req, e.seq));
    if (!std.mem.eql(u8, new_path, e.path)) try std.Io.Dir.cwd().deleteFile(self.sys.io, e.path);
}

fn rename_container(self: *Store, a: std.mem.Allocator, id: []const u8, e: Index.Entry, new_name: []const u8) !void {
    const old_dir = std.fs.path.dirname(e.path) orelse return error.NotFound; // the <slug> dir
    const parent_dir = std.fs.path.dirname(old_dir) orelse return error.NotFound; // collections/ or folders/
    const slug = try self.unique_slug(a, parent_dir, new_name, id, .dir, old_dir);
    const new_dir = try join(a, parent_dir, slug);
    if (!std.mem.eql(u8, new_dir, old_dir)) try self.rename_path(a, old_dir, new_dir);
    const kind_file = if (e.kind == .collection) layout.collection_file else layout.folder_file;
    const toml_path = try join(a, new_dir, kind_file);
    const doc = (try parse_doc(a, self.sys, toml_path)) orelse return error.NotFound;
    const bytes = if (e.kind == .collection) blk: {
        var c = codec.decode_collection(doc);
        if (c.id.len == 0) c.id = id;
        c.name = new_name;
        break :blk try emit_collection(a, c, e.seq);
    } else blk: {
        var f = codec.decode_folder(doc);
        if (f.id.len == 0) f.id = id;
        f.name = new_name;
        break :blk try emit_folder(a, f, e.seq);
    };
    try self.write_path(a, toml_path, bytes);
}

// Set the auth of a collection or folder: what its requests set to inherit send.
pub fn set_container_auth(self: *Store, id: []const u8, auth: model.Auth) !void {
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const e = self.index.lookup(id) orelse return error.NotFound;
    const doc = (try parse_doc(a, self.sys, e.path)) orelse return error.NotFound;
    const bytes = switch (e.kind) {
        .collection => blk: {
            var c = codec.decode_collection(doc);
            c.auth = auth;
            break :blk try emit_collection(a, c, e.seq);
        },
        .folder => blk: {
            var f = codec.decode_folder(doc);
            f.auth = auth;
            break :blk try emit_folder(a, f, e.seq);
        },
        else => return error.NotFound,
    };
    try self.write_path(a, e.path, bytes);
    self.refresh();
}

// The auth of a collection or folder as last loaded; null for anything else.
pub fn container_auth(self: *Store, id: []const u8) ?model.Auth {
    if (find_collection(self.workspace, id)) |c| return c.auth;
    if (self.find_folder(id)) |f| return f.auth;
    return null;
}

// Where an inheriting request's auth comes from: the nearest collection or folder above it that
// sets one, or null when none does (it then sends nothing).
pub const AuthSource = struct { id: []const u8, level: model.Scope, name: []const u8, auth: model.Auth };

pub fn inherited_auth(self: *Store, request_id: []const u8) ?AuthSource {
    const entry = self.index.lookup(request_id) orelse return null;
    if (entry.kind != .request) return null;
    var pid = entry.parent_id;
    var hops: u32 = 0;
    while (pid.len > 0 and hops < 256) : (hops += 1) {
        const pe = self.index.lookup(pid) orelse return null;
        switch (pe.kind) {
            .collection => {
                const c = find_collection(self.workspace, pid) orelse return null;
                if (c.auth.kind == .inherit) return null;
                return .{ .id = c.id, .level = .collection, .name = c.name, .auth = c.auth };
            },
            .folder => {
                const f = self.find_folder(pid) orelse return null;
                if (f.auth.kind != .inherit) return .{ .id = f.id, .level = .folder, .name = f.name, .auth = f.auth };
            },
            else => return null,
        }
        pid = pe.parent_id;
    }
    return null;
}

pub fn auth_for(self: *Store, request_id: []const u8, own: model.Auth) model.Auth {
    if (own.kind != .inherit) return own;
    if (self.inherited_auth(request_id)) |src| return src.auth;
    return .{ .kind = .none };
}

// The next ordering key among a parent's children of a given kind.
fn next_seq(self: *Store, parent_id: []const u8, kind: Index.Kind) u32 {
    var max: u32 = 0;
    var it = self.index.map.iterator();
    while (it.next()) |entry| {
        const v = entry.value_ptr.*;
        if (v.kind == kind and std.mem.eql(u8, v.parent_id, parent_id) and v.seq > max) max = v.seq;
    }
    return max + 10;
}

// The directory that holds a parent's children (its requests/ and folders/): the
// workspace root, or the directory of a collection/folder. Requests are leaves.
fn parent_content_dir(self: *Store, parent_id: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, parent_id, self.workspace.id)) return self.root;
    const e = self.index.lookup(parent_id) orelse return null;
    return switch (e.kind) {
        .collection, .folder => std.fs.path.dirname(e.path),
        else => null,
    };
}

// The directory of the collection holding `request_id`, where its GraphQL fragments live. Null
// for a request outside any collection, such as a draft. Valid until the next reload.
pub fn collection_dir(self: *Store, request_id: []const u8) ?[]const u8 {
    var pid = (self.index.lookup(request_id) orelse return null).parent_id;
    while (pid.len > 0) {
        const e = self.index.lookup(pid) orelse return null;
        if (e.kind == .collection) return std.fs.path.dirname(e.path);
        pid = e.parent_id;
    }
    return null;
}

// The id of the collection an entity lives in (walks up the parent chain). The returned slice is
// the index key, valid while the store snapshot is open.
pub fn collection_id_of(self: *Store, entity_id: []const u8) ?[]const u8 {
    var pid = (self.index.lookup(entity_id) orelse return null).parent_id;
    while (pid.len > 0) {
        const e = self.index.lookup(pid) orelse return null;
        if (e.kind == .collection) return pid;
        pid = e.parent_id;
    }
    return null;
}

const SlugKind = enum { dir, file };

// A slug unique within `parent_dir`, with -2, -3, ... on collision. `exclude` is the entity's
// own current path, so a rename or move that keeps its slug doesn't churn to `<slug>-2`; null
// for a new entity.
fn unique_slug(self: *Store, a: std.mem.Allocator, parent_dir: []const u8, name: []const u8, id: []const u8, kind: SlugKind, exclude: ?[]const u8) ![]const u8 {
    const base = try layout.slug(a, name, id);
    var candidate = base;
    var n: u32 = 2;
    while (self.slug_taken(a, parent_dir, candidate, kind, exclude)) : (n += 1) {
        candidate = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, n });
    }
    return candidate;
}

fn slug_taken(self: *Store, a: std.mem.Allocator, parent_dir: []const u8, slug: []const u8, kind: SlugKind, exclude: ?[]const u8) bool {
    const path = switch (kind) {
        .dir => join(a, parent_dir, slug) catch return true,
        .file => (join(a, parent_dir, toml_name(a, slug) catch return true) catch return true),
    };
    if (exclude) |ex| if (std.mem.eql(u8, ex, path)) return false;
    _ = std.Io.Dir.cwd().statFile(self.sys.io, path, .{}) catch return false;
    return true;
}

fn write(self: *Store, a: std.mem.Allocator, dir: []const u8, name: []const u8, data: []const u8) !void {
    try self.write_path(a, try join(a, dir, name), data);
}

// Through a temp file in the same directory and a rename.
fn write_path(self: *Store, a: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const tmp = try std.fmt.allocPrint(a, "{s}.tmp", .{path});
    try std.Io.Dir.cwd().writeFile(self.sys.io, .{ .sub_path = tmp, .data = data });
    try self.rename_path(a, tmp, path);
}

fn rename_path(self: *Store, a: std.mem.Allocator, old_path: []const u8, new_path: []const u8) !void {
    _ = a;
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(old_path, cwd, new_path, self.sys.io);
}

fn emit_collection(a: std.mem.Allocator, col: model.Collection, seq: u32) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };
    try codec.encode_collection(&w, col, seq);
    return buf.items;
}

fn emit_folder(a: std.mem.Allocator, folder: model.Folder, seq: u32) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };
    try codec.encode_folder(&w, folder, seq);
    return buf.items;
}

fn emit_request(a: std.mem.Allocator, req: model.Request, seq: u32) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };
    try codec.encode_request(&w, req, seq);
    return buf.items;
}

fn join(a: std.mem.Allocator, x: []const u8, y: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ x, y });
}

fn toml_name(a: std.mem.Allocator, slug: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}{s}", .{ slug, layout.toml_ext });
}

// The collection/folder chain scoping a request, outermost first, so inner scopes override
// outer ones. Empty for anything that is not a request here, drafts included.
pub fn place_of(self: *Store, a: std.mem.Allocator, request_id: []const u8) ![]const VarStore.ScopeRef {
    const entry = self.index.lookup(request_id) orelse return &.{};
    if (entry.kind != .request) return &.{};
    var chain: std.ArrayList(VarStore.ScopeRef) = .empty;
    var pid = entry.parent_id;
    while (pid.len > 0) {
        const pe = self.index.lookup(pid) orelse break;
        switch (pe.kind) {
            .collection => {
                try chain.append(a, .{ .scope_type = .collection, .scope_id = pid });
                break;
            },
            .folder => try chain.append(a, .{ .scope_type = .folder, .scope_id = pid }),
            else => break,
        }
        pid = pe.parent_id;
    }
    std.mem.reverse(VarStore.ScopeRef, chain.items);
    return chain.toOwnedSlice(a);
}

fn read_workspace(a: std.mem.Allocator, sys: Sys, index: *Index, ws_dir: []const u8, skipped: *usize) !*const model.Workspace {
    const ws_toml = try std.fs.path.join(a, &.{ ws_dir, layout.workspace_file });
    var ws: model.Workspace = if (try parse_doc_counted(a, sys, ws_toml, skipped)) |doc|
        try codec.decode_workspace(doc)
    else
        .{ .id = "", .name = "" };
    ws.collections = try read_collections(a, sys, index, ws_dir, ws.id, skipped);

    const ptr = try a.create(model.Workspace);
    ptr.* = ws;
    try index.put(a, ws.id, .{ .path = ws_toml, .parent_id = "", .kind = .workspace });
    return ptr;
}

fn read_collections(a: std.mem.Allocator, sys: Sys, index: *Index, ws_dir: []const u8, parent_id: []const u8, skipped: *usize) ![]const model.Collection {
    const dir = try std.fs.path.join(a, &.{ ws_dir, layout.collections_dir });
    const names = try list_names(a, sys, dir);
    var items: std.ArrayList(Sortable(model.Collection)) = .empty;
    for (names) |name| {
        const col_dir = try std.fs.path.join(a, &.{ dir, name });
        const col_toml = try std.fs.path.join(a, &.{ col_dir, layout.collection_file });
        const doc = try parse_doc_counted(a, sys, col_toml, skipped) orelse continue;
        var col = codec.decode_collection(doc);
        col.folders = try read_folders(a, sys, index, col_dir, col.id, skipped);
        col.requests = try read_requests(a, sys, index, col_dir, col.id, skipped);
        try items.append(a, .{ .seq = codec.read_seq(doc), .name = col.name, .id = col.id, .item = col });
        try index.put(a, col.id, .{ .path = col_toml, .parent_id = parent_id, .kind = .collection, .seq = codec.read_seq(doc) });
    }
    return sorted(model.Collection, a, items.items);
}

fn read_folders(a: std.mem.Allocator, sys: Sys, index: *Index, container_dir: []const u8, parent_id: []const u8, skipped: *usize) ![]const model.Folder {
    const dir = try std.fs.path.join(a, &.{ container_dir, layout.folders_dir });
    const names = try list_names(a, sys, dir);
    var items: std.ArrayList(Sortable(model.Folder)) = .empty;
    for (names) |name| {
        const folder_dir = try std.fs.path.join(a, &.{ dir, name });
        const folder_toml = try std.fs.path.join(a, &.{ folder_dir, layout.folder_file });
        const doc = try parse_doc_counted(a, sys, folder_toml, skipped) orelse continue;
        var folder = codec.decode_folder(doc);
        folder.folders = try read_folders(a, sys, index, folder_dir, folder.id, skipped);
        folder.requests = try read_requests(a, sys, index, folder_dir, folder.id, skipped);
        try items.append(a, .{ .seq = codec.read_seq(doc), .name = folder.name, .id = folder.id, .item = folder });
        try index.put(a, folder.id, .{ .path = folder_toml, .parent_id = parent_id, .kind = .folder, .seq = codec.read_seq(doc) });
    }
    return sorted(model.Folder, a, items.items);
}

fn read_requests(a: std.mem.Allocator, sys: Sys, index: *Index, container_dir: []const u8, parent_id: []const u8, skipped: *usize) ![]const model.Request {
    const dir = try std.fs.path.join(a, &.{ container_dir, layout.requests_dir });
    const names = try list_names(a, sys, dir);
    var items: std.ArrayList(Sortable(model.Request)) = .empty;
    for (names) |name| {
        if (!std.mem.endsWith(u8, name, layout.toml_ext)) continue;
        const req_toml = try std.fs.path.join(a, &.{ dir, name });
        const doc = try parse_doc_counted(a, sys, req_toml, skipped) orelse continue;
        const req = try codec.decode_request(a, doc);
        try items.append(a, .{ .seq = codec.read_seq(doc), .name = req.name, .id = req.id, .item = req });
        try index.put(a, req.id, .{ .path = req_toml, .parent_id = parent_id, .kind = .request, .seq = codec.read_seq(doc) });
    }
    return sorted(model.Request, a, items.items);
}

// One entity file, or null when it is missing or malformed. Out of memory propagates rather
// than pass for a bad file.
fn parse_doc(a: std.mem.Allocator, sys: Sys, path: []const u8) !?ast.Doc {
    const bytes = read_file(a, sys, path) catch |e| return skip_unless_oom(e);
    return reader.parse(a, bytes) catch |e| return skip_unless_oom(e);
}

fn skip_unless_oom(e: anyerror) !?ast.Doc {
    return if (e == error.OutOfMemory) error.OutOfMemory else null;
}

// parse_doc for the walk. A missing file is a silent null, as the listers over-list; a file that
// exists but can't be read or parsed is logged and counted, or its loss would go unnoticed.
fn parse_doc_counted(a: std.mem.Allocator, sys: Sys, path: []const u8, skipped: *usize) !?ast.Doc {
    const bytes = read_file(a, sys, path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return null,
        else => {
            std.log.warn("store: skipping {s}: {s}", .{ log_safe.path_tail(path), @errorName(e) });
            skipped.* += 1;
            return null;
        },
    };
    return reader.parse(a, bytes) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        std.log.warn("store: skipping {s}: {s}", .{ log_safe.path_tail(path), @errorName(e) });
        skipped.* += 1;
        return null;
    };
}

fn read_file(a: std.mem.Allocator, sys: Sys, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(sys.io, path, a, READ_LIMIT);
}

// Every entry name in a directory; a missing one gives none. Not filtered by dirent kind: some
// filesystems report every entry as unknown, which would read the workspace as empty. Callers
// skip whatever lacks a parsable entity file. An error mid-listing keeps what was gathered.
fn list_names(a: std.mem.Allocator, sys: Sys, dir_path: []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(sys.io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(sys.io);
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (true) {
        const entry = it.next(sys.io) catch |e| {
            std.log.warn("store: listing {s} stopped early: {s}", .{ log_safe.path_tail(dir_path), @errorName(e) });
            break;
        } orelse break;
        try names.append(a, try a.dupe(u8, entry.name));
    }
    return names.toOwnedSlice(a);
}

fn Sortable(comptime T: type) type {
    return struct { seq: u32, name: []const u8, id: []const u8, item: T };
}

// Deterministic display order: seq, then name, then id as a tie-break.
fn less(comptime T: type) fn (void, Sortable(T), Sortable(T)) bool {
    return struct {
        fn f(_: void, x: Sortable(T), y: Sortable(T)) bool {
            if (x.seq != y.seq) return x.seq < y.seq;
            const by_name = std.mem.order(u8, x.name, y.name);
            if (by_name != .eq) return by_name == .lt;
            return std.mem.order(u8, x.id, y.id) == .lt;
        }
    }.f;
}

fn sorted(comptime T: type, a: std.mem.Allocator, list: []Sortable(T)) ![]const T {
    std.mem.sort(Sortable(T), list, {}, less(T));
    const out = try a.alloc(T, list.len);
    for (list, 0..) |e, i| out[i] = e.item;
    return out;
}

test "store reads the seed tree from disk" {
    const seed = @import("../seed.zig");
    const seed_fixture = @import("seed_fixture.zig");
    const gpa = std.testing.allocator;
    const sys: Sys = .{
        .gpa = gpa,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-store-test", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};

    try seed_fixture.write(sys, dir, seed.workspace);

    var store = try Store.open(sys, dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};

    // The tree read from files equals the seed (same data, same order).
    try std.testing.expectEqualDeep(seed.workspace, store.workspace.*);

    // The index resolves ids to their files.
    try std.testing.expect(store.index.lookup("req-list-posts") != null);
    try std.testing.expect(store.index.lookup("folder-users") != null);
    try std.testing.expectEqual(Index.Kind.request, store.index.lookup("req-create-post").?.kind);

    // reload produces the same tree.
    try store.reload();
    try std.testing.expectEqualDeep(seed.workspace, store.workspace.*);
}

test "a reload keeps the replaced tree readable until release_retired" {
    const seed = @import("../seed.zig");
    const seed_fixture = @import("seed_fixture.zig");
    const gpa = std.testing.allocator;
    const sys: Sys = .{
        .gpa = gpa,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-store-retire", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    try seed_fixture.write(sys, dir, seed.workspace);
    var store = try Store.open(sys, dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};

    // What a node built before the reload holds: the old tree, through two reloads.
    const old = store.workspace;
    try store.reload();
    try store.reload();
    try std.testing.expectEqual(@as(usize, 2), store.retired.items.len);
    try std.testing.expect(old != store.workspace);
    try std.testing.expectEqualDeep(seed.workspace, old.*);

    // The next frame frees them; the current tree stays.
    store.release_retired();
    try std.testing.expectEqual(@as(usize, 0), store.retired.items.len);
    try std.testing.expectEqualDeep(seed.workspace, store.workspace.*);
    // A reload left unreleased is freed by deinit (the testing allocator checks it).
    try store.reload();
}

test "a batch keeps only the tree live when it began" {
    const seed = @import("../seed.zig");
    const seed_fixture = @import("seed_fixture.zig");
    const gpa = std.testing.allocator;
    const sys: Sys = .{
        .gpa = gpa,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-store-batch", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    try seed_fixture.write(sys, dir, seed.workspace);
    var store = try Store.open(sys, dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};

    // A pull of many objects: only the tree a frame could have drawn is kept.
    const before = store.workspace;
    store.begin_batch();
    var i: usize = 0;
    while (i < 5) : (i += 1) try store.reload();
    store.end_batch();
    try std.testing.expectEqual(@as(usize, 1), store.retired.items.len);
    try std.testing.expectEqualDeep(seed.workspace, before.*);

    // Outside a batch every replaced tree is kept again until the frame starts.
    try store.reload();
    try std.testing.expectEqual(@as(usize, 2), store.retired.items.len);
    store.release_retired();
    try std.testing.expectEqual(@as(usize, 0), store.retired.items.len);

    // Nested: the inner end leaves the outer batch going, so still one tree is kept.
    store.begin_batch();
    store.begin_batch();
    try store.reload();
    store.end_batch();
    try store.reload();
    store.end_batch();
    try std.testing.expectEqual(@as(usize, 1), store.retired.items.len);
    try std.testing.expectEqual(@as(u32, 0), store.batch_depth);

    // A mutation that fails inside a batch reloads nothing; the batch still closes clean and
    // the one after it starts over (its first replaced tree is kept).
    store.release_retired();
    store.begin_batch();
    try std.testing.expectError(error.NotFound, store.delete("no-such-id"));
    try std.testing.expectEqual(@as(usize, 0), store.retired.items.len);
    try store.reload();
    store.end_batch();
    try std.testing.expect(!store.batch_fresh);
    store.begin_batch();
    try store.reload();
    store.end_batch();
    try std.testing.expectEqual(@as(usize, 2), store.retired.items.len);
}

test "a corrupt request file is skipped, not fatal" {
    const seed = @import("../seed.zig");
    const seed_fixture = @import("seed_fixture.zig");
    const gpa = std.testing.allocator;
    const sys: Sys = .{
        .gpa = gpa,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-store-corrupt-test", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    try seed_fixture.write(sys, dir, seed.workspace);

    // Overwrite one request with a malformed file (unterminated ''' block).
    var badbuf: [160]u8 = undefined;
    const bad = try std.fmt.bufPrint(&badbuf, "{s}/collections/jsonplaceholder-api/folders/posts/requests/get-post.toml", .{dir});
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = bad, .data = "id = \"x\"\nraw_text = '''\nunclosed" });

    var store = try Store.open(sys, dir);
    defer store.deinit();

    // The workspace still opens; the corrupt request is absent, the rest remain.
    const posts = store.workspace.collections[0].folders[0];
    try std.testing.expectEqualStrings("Posts", posts.name);
    try std.testing.expectEqual(@as(usize, 3), posts.requests.len);
    try std.testing.expect(store.index.lookup("req-get-post") == null);
    try std.testing.expect(store.index.lookup("req-list-posts") != null);
}

fn test_store(dir: []const u8) !Store {
    const seed = @import("../seed.zig");
    const seed_fixture = @import("seed_fixture.zig");
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    try seed_fixture.write(sys, dir, seed.workspace);
    return Store.open(sys, dir);
}

fn find_collection(ws: *const model.Workspace, id: []const u8) ?model.Collection {
    for (ws.collections) |c| if (std.mem.eql(u8, c.id, id)) return c;
    return null;
}

fn find_request(ws: *const model.Workspace, id: []const u8) ?model.Request {
    for (ws.collections) |c| {
        if (find_request_in(c.requests, c.folders, id)) |r| return r;
    }
    return null;
}

pub const ExampleHit = struct { request_id: []const u8, example: model.SavedResponse };

// A saved example by its globally unique id, with its request. Valid until the next reload.
pub fn find_example(self: *const Store, example_id: []const u8) ?ExampleHit {
    for (self.workspace.collections) |c| {
        if (find_example_in(c.requests, c.folders, example_id)) |hit| return hit;
    }
    return null;
}

fn find_example_in(requests: []const model.Request, folders: []const model.Folder, id: []const u8) ?ExampleHit {
    for (requests) |r| {
        for (r.examples) |ex| if (std.mem.eql(u8, ex.id, id)) return .{ .request_id = r.id, .example = ex };
    }
    for (folders) |f| if (find_example_in(f.requests, f.folders, id)) |hit| return hit;
    return null;
}

fn find_request_in(requests: []const model.Request, folders: []const model.Folder, id: []const u8) ?model.Request {
    for (requests) |r| if (std.mem.eql(u8, r.id, id)) return r;
    for (folders) |f| if (find_request_in(f.requests, f.folders, id)) |r| return r;
    return null;
}

fn dupe_id(ta: std.mem.Allocator, id: []const u8) []const u8 {
    return ta.dupe(u8, id) catch unreachable;
}

test "create_collection / folder / request add nodes on disk" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-create", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const before = store.workspace.collections.len;
    // A returned id is valid only until the next mutation, so it is duped.
    const col_id = dupe_id(ta.allocator(), try store.create_collection("My New API"));
    try std.testing.expectEqual(before + 1, store.workspace.collections.len);
    try std.testing.expectEqualStrings("My New API", find_collection(store.workspace, col_id).?.name);

    // a folder under the seed collection
    const seed_col = store.workspace.collections[0].id; // "col-jsonplaceholder" (sorts first by seq)
    const folders_before = store.workspace.collections[0].folders.len;
    _ = try store.create_folder(seed_col, "New Folder");
    try std.testing.expectEqual(folders_before + 1, store.workspace.collections[0].folders.len);

    // a request under the new collection
    const req_id = try store.create_request(col_id, "Ping", .POST, .http);
    const r = find_request(store.workspace, req_id).?;
    try std.testing.expectEqualStrings("Ping", r.name);
    try std.testing.expectEqual(model.Method.POST, r.method);
    try std.testing.expect(store.index.lookup(req_id) != null);
}

test "rename a request updates name and file" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-rename-req", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const rid = dupe_id(ta.allocator(), store.workspace.collections[0].folders[0].requests[0].id);
    const old_path = dupe_id(ta.allocator(), store.index.lookup(rid).?.path);
    try store.rename(rid, "Renamed Request");
    try std.testing.expectEqualStrings("Renamed Request", find_request(store.workspace, rid).?.name);
    // the file was renamed to the new slug, the old one is gone
    const new_path = store.index.lookup(rid).?.path;
    try std.testing.expect(!std.mem.eql(u8, old_path, new_path));
    try std.testing.expect(std.mem.endsWith(u8, new_path, "renamed-request.toml"));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(store.sys.io, old_path, .{}));
}

test "an entity named after a Windows device gets an escaped file and reads back by id" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-reserved", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const col_id = dupe_id(ta.allocator(), try store.create_collection("CON"));
    const col_path = dupe_id(ta.allocator(), store.index.lookup(col_id).?.path);
    try std.testing.expectEqualStrings("~con~", std.fs.path.basename(std.fs.path.dirname(col_path).?));
    const req_id = dupe_id(ta.allocator(), try store.create_request(col_id, "nul", .GET, .http));
    try std.testing.expectEqualStrings("~nul~.toml", std.fs.path.basename(store.index.lookup(req_id).?.path));
    const plain_id = dupe_id(ta.allocator(), try store.create_request(col_id, "Console", .GET, .http));
    try std.testing.expectEqualStrings("console.toml", std.fs.path.basename(store.index.lookup(plain_id).?.path));

    try store.reload(); // read back from disk: the same ids under the escaped names
    try std.testing.expectEqualStrings("CON", find_collection(store.workspace, col_id).?.name);
    try std.testing.expectEqualStrings("nul", find_request(store.workspace, req_id).?.name);
}

test "a same-slug rename does not relocate the file" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-rename-noop", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const rid = dupe_id(ta.allocator(), store.workspace.collections[0].folders[0].requests[0].id);
    const path_before = dupe_id(ta.allocator(), store.index.lookup(rid).?.path);

    // Renaming to the same name must keep the file exactly where it is.
    try store.rename(rid, "List Posts");
    try std.testing.expectEqualStrings(path_before, store.index.lookup(rid).?.path);

    // A different display name that slugs identically also keeps the file, but the
    // name field updates.
    try store.rename(rid, "list posts");
    try std.testing.expectEqualStrings(path_before, store.index.lookup(rid).?.path);
    try std.testing.expectEqualStrings("list posts", find_request(store.workspace, rid).?.name);
}

test "rename a collection renames its directory" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-rename-col", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const cid = dupe_id(ta.allocator(), store.workspace.collections[0].id);
    try store.rename(cid, "Renamed Collection");
    try std.testing.expectEqualStrings("Renamed Collection", find_collection(store.workspace, cid).?.name);
    try std.testing.expect(std.mem.indexOf(u8, store.index.lookup(cid).?.path, "renamed-collection") != null);
    // children survived the directory move
    try std.testing.expect(find_collection(store.workspace, cid).?.folders.len == 2);
}

test "rename the workspace rewrites its manifest name" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-rename-ws", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const wid = dupe_id(ta.allocator(), store.workspace.id);
    const collections = store.workspace.collections.len;
    try store.rename(wid, "Team API");
    try std.testing.expectEqualStrings("Team API", store.workspace.name);
    try std.testing.expectEqualStrings(wid, store.workspace.id);
    try std.testing.expectEqual(collections, store.workspace.collections.len);
}

test "delete a request and a folder" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-delete", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const rid = dupe_id(ta.allocator(), store.workspace.collections[0].folders[0].requests[0].id);
    try store.delete(rid);
    try std.testing.expect(find_request(store.workspace, rid) == null);
    try std.testing.expect(store.index.lookup(rid) == null);

    const fid = dupe_id(ta.allocator(), store.workspace.collections[0].folders[0].id);
    try store.delete(fid);
    try std.testing.expect(store.index.lookup(fid) == null);
    try std.testing.expectEqual(@as(usize, 1), store.workspace.collections[0].folders.len); // one of the two left
}

test "duplicate a request" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-dup", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const rid = dupe_id(ta.allocator(), store.workspace.collections[0].folders[0].requests[0].id);
    const orig = find_request(store.workspace, rid).?;
    const orig_params = orig.params.len;
    const new_id = try store.duplicate_request(rid);
    const copy = find_request(store.workspace, new_id).?;
    try std.testing.expectEqualStrings("List Posts copy", copy.name);
    try std.testing.expectEqual(orig_params, copy.params.len); // full content copied
    try std.testing.expect(!std.mem.eql(u8, new_id, rid));
}

test "duplicate an example: next to it, a unique copy name, never the default" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-dup-ex", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const ta_a = ta.allocator();

    const rid = dupe_id(ta_a, store.workspace.collections[0].folders[0].requests[0].id);
    const before = find_request(store.workspace, rid).?.examples.len; // the fixture's own
    const ok = dupe_id(ta_a, try store.add_example(rid, .{ .id = "", .name = "OK", .status = 200, .status_text = "OK", .is_default = true, .body = "{\"a\":1}" }));
    _ = try store.add_example(rid, .{ .id = "", .name = "Missing", .status = 404, .status_text = "Not Found" });
    const c1 = dupe_id(ta_a, try store.duplicate_example(rid, ok));
    const c2 = dupe_id(ta_a, try store.duplicate_example(rid, ok));
    const all = find_request(store.workspace, rid).?.examples;
    // Each new copy goes after the original's last copy, so the newest is last.
    const names = [_][]const u8{ "OK", "OK copy", "OK copy 2", "Missing" };
    try std.testing.expectEqual(before + names.len, all.len);
    const ex = all[before..];
    for (names, ex) |want, x| try std.testing.expectEqualStrings(want, x.name);
    try std.testing.expectEqualStrings(c1, ex[1].id);
    try std.testing.expectEqualStrings(c2, ex[2].id);
    try std.testing.expect(ex[0].is_default and !ex[1].is_default and !ex[2].is_default);
    try std.testing.expectEqualStrings("{\"a\":1}", ex[1].body);
    try std.testing.expectEqual(@as(u16, 200), ex[1].status);
    // A copy of a copy sits right after that copy; "OK copyright" is not a copy of "OK".
    try std.testing.expect(is_copy_of("OK", "OK copy 12"));
    try std.testing.expect(!is_copy_of("OK", "OK copyright"));
    try std.testing.expect(!is_copy_of("OK", "OK copy "));
    try std.testing.expectError(error.NotFound, store.duplicate_example(rid, "ex_missing"));
}

test "update_request persists edits and preserves untouched fields" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-update", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const rid = dupe_id(ta.allocator(), store.workspace.collections[0].folders[0].requests[0].id);
    const orig = find_request(store.workspace, rid).?; // struct copy; slices into the arena
    const params_before = orig.params.len;
    const headers_before = orig.headers.len;

    var edited = orig;
    edited.url = "https://changed.example/x";
    edited.method = .POST;
    edited.script.pre_request = "console.log('hi')";
    try store.update_request(edited);

    const after = find_request(store.workspace, rid).?;
    try std.testing.expectEqualStrings("https://changed.example/x", after.url);
    try std.testing.expectEqual(model.Method.POST, after.method);
    try std.testing.expectEqualStrings("console.log('hi')", after.script.pre_request);
    // untouched fields survive the rewrite
    try std.testing.expectEqual(params_before, after.params.len);
    try std.testing.expectEqual(headers_before, after.headers.len);
    // the file kept its slug (no rename on a content edit)
    try std.testing.expect(std.mem.endsWith(u8, store.index.lookup(rid).?.path, "list-posts.toml"));
}

test "move a request to another folder" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-move", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();

    const rid = dupe_id(ta.allocator(), store.workspace.collections[0].folders[0].requests[0].id);
    const users = dupe_id(ta.allocator(), store.workspace.collections[0].folders[1].id); // "Users"
    const users_before = store.workspace.collections[0].folders[1].requests.len;
    try store.move(rid, users);
    try std.testing.expectEqual(users_before + 1, store.workspace.collections[0].folders[1].requests.len);
    try std.testing.expectEqualStrings(users, store.index.lookup(rid).?.parent_id);
}

test "reorder moves a request before a sibling, to the end, and renumbers when the gap runs out" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-reorder", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();

    const col = dupe_id(a, store.workspace.collections[0].id);
    const r1_id = dupe_id(a, try store.create_request(col, "R1", .GET, .http));
    const r2_id = dupe_id(a, try store.create_request(col, "R2", .GET, .http));
    const r3_id = dupe_id(a, try store.create_request(col, "R3", .GET, .http));

    const Names = struct {
        fn tail(st: *Store, buf: *[3][]const u8) void {
            const reqs = st.workspace.collections[0].requests;
            for (0..3) |i| buf[i] = reqs[reqs.len - 3 + i].name;
        }
    };
    var got: [3][]const u8 = undefined;

    try store.reorder(r3_id, r1_id); // R3 before R1
    Names.tail(&store, &got);
    try std.testing.expectEqualStrings("R3", got[0]);
    try std.testing.expectEqualStrings("R1", got[1]);
    try std.testing.expectEqualStrings("R2", got[2]);

    try store.reorder(r3_id, null); // R3 to the end
    Names.tail(&store, &got);
    try std.testing.expectEqualStrings("R1", got[0]);
    try std.testing.expectEqualStrings("R2", got[1]);
    try std.testing.expectEqualStrings("R3", got[2]);

    // Swap R2/R3 back and forth: each move halves the gap after R1 until it is used up and
    // the renumber path runs; the order must come out right either way.
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        try store.reorder(r3_id, r2_id);
        try store.reorder(r2_id, r3_id);
    }
    Names.tail(&store, &got);
    try std.testing.expectEqualStrings("R1", got[0]);
    try std.testing.expectEqualStrings("R2", got[1]);
    try std.testing.expectEqualStrings("R3", got[2]);
    // Seqs stay strictly increasing (no ties that would fall back to name order).
    const s1 = store.index.lookup(r1_id).?.seq;
    const s2 = store.index.lookup(r2_id).?.seq;
    const s3 = store.index.lookup(r3_id).?.seq;
    try std.testing.expect(s1 < s2 and s2 < s3);
}

test "upsert_by_id creates by a given id, overwrites in place, then delete removes" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-upsert", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();

    const folder = dupe_id(a, store.workspace.collections[0].folders[0].id);
    const before = store.workspace.collections[0].folders[0].requests.len;

    // create a request under a caller-supplied id (as a pull would)
    const b1 = try emit_request(a, .{ .id = "req_pulled_1", .name = "Pulled", .method = .GET, .protocol = .http, .url = "https://ex.com" }, 5);
    try store.upsert_by_id("req_pulled_1", folder, .request, b1);
    const e = store.index.lookup("req_pulled_1") orelse return error.NotIndexed;
    try std.testing.expectEqual(Index.Kind.request, e.kind);
    try std.testing.expectEqualStrings(folder, e.parent_id);
    try std.testing.expectEqual(before + 1, store.workspace.collections[0].folders[0].requests.len);

    // overwrite the same id in place with new content
    const b2 = try emit_request(a, .{ .id = "req_pulled_1", .name = "Pulled", .method = .POST, .protocol = .http, .url = "https://ex.com/v2" }, 5);
    try store.upsert_by_id("req_pulled_1", folder, .request, b2);
    try std.testing.expectEqual(before + 1, store.workspace.collections[0].folders[0].requests.len); // still one, not duplicated
    var found_url: []const u8 = "";
    for (store.workspace.collections[0].folders[0].requests) |r| {
        if (std.mem.eql(u8, r.id, "req_pulled_1")) found_url = r.url;
    }
    try std.testing.expectEqualStrings("https://ex.com/v2", found_url);

    // delete by id
    try store.delete("req_pulled_1");
    try std.testing.expect(store.index.lookup("req_pulled_1") == null);
    try std.testing.expectEqual(before, store.workspace.collections[0].folders[0].requests.len);
}

test "upsert_by_id a collection creates it, then a rename relocates without a stale dir" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-mut-upsert-col", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();
    const cols = store.workspace.collections.len;

    // create a collection under a caller-supplied id
    const b1 = try emit_collection(a, .{ .id = "col_pulled", .name = "Pulled Collection" }, 20);
    try store.upsert_by_id("col_pulled", store.workspace.id, .collection, b1);
    const e1 = store.index.lookup("col_pulled") orelse return error.NotIndexed;
    try std.testing.expectEqual(Index.Kind.collection, e1.kind);
    try std.testing.expectEqual(cols + 1, store.workspace.collections.len);
    // collection.toml is on disk: no prune deleted the new file
    _ = std.Io.Dir.cwd().statFile(store.sys.io, e1.path, .{}) catch return error.CollectionFileMissing;

    // A new name gives a new slug: the old dir is gone and there is still one collection.
    const old_dir = std.fs.path.dirname(e1.path).?;
    const old_dup = try a.dupe(u8, old_dir);
    const b2 = try emit_collection(a, .{ .id = "col_pulled", .name = "Renamed Collection" }, 20);
    try store.upsert_by_id("col_pulled", store.workspace.id, .collection, b2);
    try std.testing.expectEqual(cols + 1, store.workspace.collections.len); // not duplicated
    const e2 = store.index.lookup("col_pulled") orelse return error.NotIndexed;
    try std.testing.expect(!std.mem.eql(u8, std.fs.path.dirname(e2.path).?, old_dup)); // moved
    try std.testing.expect(std.Io.Dir.cwd().statFile(store.sys.io, old_dup, .{}) == error.FileNotFound); // stale gone
}

// The children a collection holds, counted through its folders.
fn child_count(c: model.Collection) usize {
    var n = c.requests.len + c.folders.len;
    for (c.folders) |f| n += f.requests.len + f.folders.len;
    return n;
}

test "a pulled rename moves a collection with its children instead of deleting them" {
    var dirbuf: [64]u8 = undefined;
    const tio = std.Io.Threaded.global_single_threaded.io();
    const dir = test_dir.path(tio, "dover-pull-rename", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();

    const col = store.workspace.collections[0];
    const id = dupe_id(a, col.id);
    const kids = child_count(col);
    try std.testing.expect(kids > 0);
    const seq = store.index.lookup(id).?.seq;
    const old_dir = try a.dupe(u8, std.fs.path.dirname(store.index.lookup(id).?.path).?);

    const b = try emit_collection(a, .{ .id = id, .name = "Renamed On Another Device" }, seq);
    try store.upsert_by_id(id, store.workspace.id, .collection, b);
    const moved = find_collection(store.workspace, id) orelse return error.Lost;
    try std.testing.expectEqualStrings("Renamed On Another Device", moved.name);
    try std.testing.expectEqual(kids, child_count(moved)); // every child came along
    const new_dir = std.fs.path.dirname(store.index.lookup(id).?.path).?;
    try std.testing.expect(!std.mem.eql(u8, new_dir, old_dir));
}

test "a pulled update keeps a dir named under older slug rules, with its children" {
    var dirbuf: [64]u8 = undefined;
    const tio = std.Io.Threaded.global_single_threaded.io();
    const dir = test_dir.path(tio, "dover-pull-legacy", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();
    const io = store.sys.io;

    // A collection whose name has no ASCII letters, in a dir an older build named for it.
    const legacy = try std.fs.path.join(a, &.{ dir, layout.collections_dir, "legacy-dir" });
    const legacy_reqs = try std.fs.path.join(a, &.{ legacy, layout.requests_dir });
    try std.Io.Dir.cwd().createDirPath(io, legacy_reqs);
    const name = "\u{65e5}\u{672c}\u{8a9e}"; // Japanese
    const col_b = try emit_collection(a, .{ .id = "col_jp", .name = name }, 90);
    try store.write_path(a, try std.fs.path.join(a, &.{ legacy, layout.collection_file }), col_b);
    const child: model.Request = .{
        .id = "req_jp",
        .name = "Child",
        .method = .GET,
        .protocol = .http,
        .url = "https://ex.com",
    };
    const req = try emit_request(a, child, 10);
    try store.write_path(a, try std.fs.path.join(a, &.{ legacy_reqs, "child.toml" }), req);
    try store.reload();
    try std.testing.expect(store.index.lookup("req_jp") != null);

    // The other device changed only its order: same name, same parent.
    const reordered = try emit_collection(a, .{ .id = "col_jp", .name = name }, 95);
    try store.upsert_by_id("col_jp", store.workspace.id, .collection, reordered);
    const e = store.index.lookup("col_jp") orelse return error.Lost;
    try std.testing.expectEqualStrings(legacy, std.fs.path.dirname(e.path).?); // not re-slugged
    try std.testing.expect(store.index.lookup("req_jp") != null); // the child is still there
}

test "a pulled folder moved under its own descendant is refused before anything moves" {
    var dirbuf: [64]u8 = undefined;
    const tio = std.Io.Threaded.global_single_threaded.io();
    const dir = test_dir.path(tio, "dover-pull-cycle", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();
    const col = dupe_id(a, store.workspace.collections[0].id);
    const outer = dupe_id(a, store.workspace.collections[0].folders[0].id);
    // A child folder under `outer`, then a pull that moves `outer` under that child.
    const inner_b = try emit_folder(a, .{ .id = "folder_inner", .name = "Inner" }, 10);
    try store.upsert_by_id("folder_inner", outer, .folder, inner_b);
    const outer_path = try a.dupe(u8, store.index.lookup(outer).?.path);
    const outer_b = try emit_folder(a, .{ .id = outer, .name = "Outer" }, 10);
    const under_child = store.upsert_by_id(outer, "folder_inner", .folder, outer_b);
    try std.testing.expectError(error.MoveIntoSelf, under_child);
    const under_itself = store.upsert_by_id(outer, outer, .folder, outer_b);
    try std.testing.expectError(error.MoveIntoSelf, under_itself);
    try std.testing.expectEqualStrings(outer_path, store.index.lookup(outer).?.path); // untouched
    try std.testing.expectEqualStrings(col, store.index.lookup(outer).?.parent_id);
}

test "a pulled object of another kind under an existing id is refused" {
    var dirbuf: [64]u8 = undefined;
    const tio = std.Io.Threaded.global_single_threaded.io();
    const dir = test_dir.path(tio, "dover-pull-kind", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();
    const col = store.workspace.collections[0];
    const req = dupe_id(a, col.folders[0].requests[0].id);
    const col_id = dupe_id(a, col.id);
    const kids = child_count(col);
    const as_folder = try emit_folder(a, .{ .id = req, .name = "Not A Folder" }, 10);
    const refused = store.upsert_by_id(req, col_id, .folder, as_folder);
    try std.testing.expectError(error.KindMismatch, refused);
    try std.testing.expectEqual(kids, child_count(find_collection(store.workspace, col_id).?));
}

test "a pulled request rename moves its file, leaving no duplicate" {
    var dirbuf: [64]u8 = undefined;
    const tio = std.Io.Threaded.global_single_threaded.io();
    const dir = test_dir.path(tio, "dover-pull-req", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();
    const folder = dupe_id(a, store.workspace.collections[0].folders[0].id);
    const before = store.workspace.collections[0].folders[0].requests.len;
    const r = store.workspace.collections[0].folders[0].requests[0];
    const rid = dupe_id(a, r.id);
    const old_path = try a.dupe(u8, store.index.lookup(rid).?.path);
    const seq = store.index.lookup(rid).?.seq;
    const req = model.Request{
        .id = rid,
        .name = "Renamed Elsewhere",
        .method = .GET,
        .protocol = .http,
        .url = r.url,
    };
    try store.upsert_by_id(rid, folder, .request, try emit_request(a, req, seq));
    try std.testing.expectEqual(before, store.workspace.collections[0].folders[0].requests.len);
    try std.testing.expect(!std.mem.eql(u8, old_path, store.index.lookup(rid).?.path));
    const gone = std.Io.Dir.cwd().statFile(store.sys.io, old_path, .{});
    try std.testing.expectError(error.FileNotFound, gone);
}

test "a pulled move whose write then fails leaves the index on the moved path" {
    var dirbuf: [64]u8 = undefined;
    const tio = std.Io.Threaded.global_single_threaded.io();
    const dir = test_dir.path(tio, "dover-pull-wfail", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();
    const id = dupe_id(a, store.workspace.collections[0].id);
    const e = store.index.lookup(id).?;
    const seq = e.seq;
    // A directory where the write's temp file goes: it moves with the collection, and then the
    // write after the move fails.
    const old_dir = std.fs.path.dirname(e.path).?;
    const blocker = try std.fs.path.join(a, &.{ old_dir, layout.collection_file ++ ".tmp" });
    try std.Io.Dir.cwd().createDirPath(store.sys.io, blocker);
    const old_path = try a.dupe(u8, e.path);
    const renamed = try emit_collection(a, .{ .id = id, .name = "Moved Then Failed" }, seq);
    const result = store.upsert_by_id(id, store.workspace.id, .collection, renamed);
    try std.testing.expect(std.meta.isError(result));
    const now = store.index.lookup(id) orelse return error.Lost;
    try std.testing.expect(!std.mem.eql(u8, now.path, old_path)); // not the gone path
    _ = try std.Io.Dir.cwd().statFile(store.sys.io, now.path, .{}); // the index names a real file
}

test "a pulled workspace manifest must be this workspace's own id" {
    var dirbuf: [64]u8 = undefined;
    const tio = std.Io.Threaded.global_single_threaded.io();
    const dir = test_dir.path(tio, "dover-pull-wsid", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    const own = try std.testing.allocator.dupe(u8, store.workspace.id);
    defer std.testing.allocator.free(own);
    const bads = [_][]const u8{
        "id = \"../../../Documents\"\nname = \"X\"\n",
        "id = \"ws_other\"\nname = \"X\"\n",
        "name = \"X\"\n",
    };
    for (bads) |bad| {
        try std.testing.expectError(error.BadId, store.upsert_by_id(own, "", .workspace, bad));
        try std.testing.expectEqualStrings(own, store.workspace.id); // the manifest is untouched
    }
    var buf: [96]u8 = undefined;
    const good = try std.fmt.bufPrint(&buf, "id = \"{s}\"\nname = \"Renamed\"\n", .{own});
    try store.upsert_by_id(own, "", .workspace, good);
    try std.testing.expectEqualStrings("Renamed", store.workspace.name);
}

fn open_reload_probe(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    const sys: Sys = .{ .gpa = gpa, .io = io, .env = std.process.Environ.empty };
    var store = try Store.open(sys, dir);
    defer store.deinit();
    try store.reload();
    try store.reopen(dir); // the same tree from a new root string: reopen's cleanup too
}

test "open and reload are leak-free at every allocation-failure point" {
    const seed = @import("../seed.zig");
    const seed_fixture = @import("seed_fixture.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-store-oom-test", &dirbuf);
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = io, .env = std.process.Environ.empty };
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try seed_fixture.write(sys, dir, seed.workspace);

    // Runs the probe once per allocation, failing that allocation, and checks each
    // run returns OutOfMemory with nothing leaked. Exercises the open, reload and reopen
    // errdefer cleanup across the whole walk.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, open_reload_probe, .{ io, dir });
}

test "place_of walks the folder chain outermost first" {
    const seed = @import("../seed.zig");
    const seed_fixture = @import("seed_fixture.zig");
    const gpa = std.testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const root = test_dir.path(sys.io, "dover-store-place-test", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, root) catch {};
    defer cwd.deleteTree(sys.io, root) catch {};
    try seed_fixture.write(sys, root, seed.workspace);

    var store = try Store.open(sys, root);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const col = seed.workspace.collections[0];
    const folder = col.folders[0];
    const nested = try store.place_of(a, folder.requests[0].id);
    try std.testing.expectEqual(@as(usize, 2), nested.len);
    try std.testing.expectEqual(model.Scope.collection, nested[0].scope_type);
    try std.testing.expectEqualStrings(col.id, nested[0].scope_id);
    try std.testing.expectEqual(model.Scope.folder, nested[1].scope_type);
    try std.testing.expectEqualStrings(folder.id, nested[1].scope_id);

    const top = try store.place_of(a, col.requests[0].id);
    try std.testing.expectEqual(@as(usize, 1), top.len);
    try std.testing.expectEqual(model.Scope.collection, top[0].scope_type);

    // A draft's id is not in the index: no place, not an error.
    const none = try store.place_of(a, "req_draft_x");
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "boot: an empty repo bootstraps a fresh workspace that opens" {
    const registry = @import("workspace_registry.zig");
    const seed_fixture = @import("seed_fixture.zig");
    const gpa = std.testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    const cwd = std.Io.Dir.cwd();
    var repobuf: [64]u8 = undefined;
    const repo = test_dir.path(sys.io, "dover-boot-repo", &repobuf);
    cwd.deleteTree(sys.io, repo) catch {};
    defer cwd.deleteTree(sys.io, repo) catch {};
    cwd.createDirPath(sys.io, repo) catch {};

    // Fresh install: the workspaces repo is empty.
    var reg: registry.Registry = .{};
    registry.discover(sys, repo, &reg);
    try std.testing.expectEqual(@as(usize, 0), reg.len);

    // First run writes a "personal" workspace, as setup_registry does.
    const ws_dir = try std.fs.path.join(gpa, &.{ repo, "personal" });
    defer gpa.free(ws_dir);
    try seed_fixture.write(sys, ws_dir, .{ .id = "ws-personal", .name = "Personal Workspace" });

    // Discovered, and it opens.
    registry.discover(sys, repo, &reg);
    try std.testing.expectEqual(@as(usize, 1), reg.len);
    var store = try Store.open(sys, ws_dir);
    defer store.deinit();
    try std.testing.expectEqualStrings("Personal Workspace", store.workspace.name);
}

test "a store that never opened finds nothing and refuses a write" {
    var store: Store = .unopened(.{ .gpa = std.testing.allocator, .io = std.testing.io, .env = std.process.Environ.empty }, "/nowhere/w", "w", "W");
    defer store.deinit();
    try std.testing.expectEqualStrings("w", store.workspace.id);
    try std.testing.expectEqual(@as(usize, 0), (try store.place_of(std.testing.allocator, "r")).len);
    try std.testing.expect(store.container_auth("c") == null and store.inherited_auth("r") == null);
    try std.testing.expectError(error.NotFound, store.set_container_auth("c", .{}));
    try store.reopen("/nowhere/x");
    try std.testing.expectEqualStrings("/nowhere/x", store.root);
}

test "switch fails closed: reopen to an unsupported-schema workspace keeps the current one" {
    const seed_fixture = @import("seed_fixture.zig");
    const gpa = std.testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    const cwd = std.Io.Dir.cwd();
    var abuf: [64]u8 = undefined;
    var bbuf: [64]u8 = undefined;
    const dir_a = test_dir.path(sys.io, "dover-switch-a", &abuf);
    const dir_b = test_dir.path(sys.io, "dover-switch-b", &bbuf);
    cwd.deleteTree(sys.io, dir_a) catch {};
    cwd.deleteTree(sys.io, dir_b) catch {};
    defer cwd.deleteTree(sys.io, dir_a) catch {};
    defer cwd.deleteTree(sys.io, dir_b) catch {};

    // The current workspace, A.
    try seed_fixture.write(sys, dir_a, .{ .id = "a", .name = "Alpha" });
    var store = try Store.open(sys, dir_a);
    defer store.deinit();
    try std.testing.expectEqualStrings("Alpha", store.workspace.name);

    // A workspace B written by a newer Dover this build must not half-read.
    cwd.createDirPath(sys.io, dir_b) catch {};
    const b_toml = try std.fs.path.join(gpa, &.{ dir_b, "workspace.toml" });
    defer gpa.free(b_toml);
    try cwd.writeFile(sys.io, .{ .sub_path = b_toml, .data = "schema_version = 999\nid = \"b\"\nname = \"Beta\"\n" });

    // The switch errors and the store stays on A, still writable.
    try std.testing.expectError(error.UnsupportedSchema, store.reopen(dir_b));
    try std.testing.expectEqualStrings("Alpha", store.workspace.name);
    _ = try store.create_collection("Still Works");
    try std.testing.expectEqual(@as(usize, 1), store.workspace.collections.len);
}

test "import_collection_mapped records where the source's collection and folder ids landed" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-import-map", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();

    const folders = [_]model.Folder{
        .{ .id = "fld_src", .name = "Outer", .folders = &.{.{ .id = "fld_inner", .name = "Inner" }} },
        .{ .id = "", .name = "No ref" },
    };
    var landed: IdMap = .{ .a = a };
    const col = dupe_id(a, try store.import_collection_mapped("Mapped", "col_src", .{}, &folders, &.{}, &landed));
    try std.testing.expectEqual(@as(u32, 3), landed.map.count());
    try std.testing.expectEqualStrings(col, landed.map.get("col_src").?);
    const outer = landed.map.get("fld_src").?;
    const inner = landed.map.get("fld_inner").?;
    try std.testing.expect(store.find_folder(outer) != null);
    try std.testing.expect(store.find_folder(inner) != null);
    try std.testing.expect(!std.mem.eql(u8, outer, "fld_src"));

    // A second import of the same source lands on new ids again.
    var again: IdMap = .{ .a = a };
    _ = try store.import_collection_mapped("Mapped", "col_src", .{}, &folders, &.{}, &again);
    try std.testing.expect(!std.mem.eql(u8, again.map.get("fld_src").?, outer));
}

test "inherit takes the nearest folder or collection auth; rename and duplicate keep it" {
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(std.Io.Threaded.global_single_threaded.io(), "dover-auth-inherit", &dirbuf);
    var store = try test_store(dir);
    defer store.deinit();
    defer std.Io.Dir.cwd().deleteTree(store.sys.io, dir) catch {};
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const a = ta.allocator();

    const col = store.workspace.collections[0];
    const cid = dupe_id(a, col.id);
    const fid = dupe_id(a, col.folders[0].id);
    const in_folder = dupe_id(a, col.folders[0].requests[0].id);
    const at_top = dupe_id(a, col.requests[0].id);

    // Nothing set anywhere: inherit sends nothing.
    try std.testing.expectEqual(model.Auth.Kind.none, store.auth_for(in_folder, .{}).kind);
    try std.testing.expect(store.inherited_auth(in_folder) == null);

    try store.set_container_auth(cid, .{ .kind = .bearer, .bearer_token = "{{token}}" });
    try std.testing.expectEqualStrings("{{token}}", store.auth_for(in_folder, .{}).bearer_token);
    try std.testing.expectEqualStrings("{{token}}", store.auth_for(at_top, .{}).bearer_token);
    try std.testing.expectEqual(model.Scope.collection, store.inherited_auth(in_folder).?.level);

    // The folder's own wins for what is in it; the collection's still holds at the top.
    try store.set_container_auth(fid, .{ .kind = .basic, .basic_username = "ann" });
    try std.testing.expectEqual(model.Auth.Kind.basic, store.auth_for(in_folder, .{}).kind);
    try std.testing.expectEqual(model.Auth.Kind.bearer, store.auth_for(at_top, .{}).kind);
    // A request's own choice, none included, is never replaced.
    try std.testing.expectEqual(model.Auth.Kind.none, store.auth_for(in_folder, .{ .kind = .none }).kind);

    // A folder set to none stops the collection's from reaching in.
    try store.set_container_auth(fid, .{ .kind = .none });
    try std.testing.expectEqual(model.Auth.Kind.none, store.auth_for(in_folder, .{}).kind);
    try std.testing.expectEqual(model.Scope.folder, store.inherited_auth(in_folder).?.level);

    try store.set_container_auth(fid, .{ .kind = .basic, .basic_username = "ann" });
    try store.rename(fid, "Renamed Folder");
    try std.testing.expectEqualStrings("ann", store.container_auth(fid).?.basic_username);
    try store.rename(cid, "Renamed Collection");
    try std.testing.expectEqualStrings("{{token}}", store.container_auth(cid).?.bearer_token);

    const copy = dupe_id(a, try store.duplicate_folder(fid));
    try std.testing.expectEqualStrings("ann", store.container_auth(copy).?.basic_username);
    const col_copy = dupe_id(a, try store.duplicate_collection(cid));
    try std.testing.expectEqualStrings("{{token}}", store.container_auth(col_copy).?.bearer_token);

    // It is all on disk: a fresh open reads the same.
    try store.reload();
    try std.testing.expectEqual(model.Auth.Kind.basic, store.container_auth(fid).?.kind);
    try std.testing.expectEqual(model.Auth.Kind.bearer, store.container_auth(cid).?.kind);
}
