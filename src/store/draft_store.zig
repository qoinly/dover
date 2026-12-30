const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const paths = @import("../platform/paths.zig");
const model = @import("../model/root.zig");
const codec = @import("codec.zig");
const reader = @import("toml/reader.zig");
const writer = @import("toml/writer.zig");
const fs_name = @import("fs_name.zig");
const bad_file = @import("bad_file.zig");

// An unsaved tab's content lives at <state>/drafts/<uid>.toml (uid escaped by fs_name), so it
// survives tab switches and restarts and only the active tab fills the editor. Best-effort: a
// failed read or write is swallowed rather than crash the app or block a frame.

const SUBDIR = "drafts";
// As much as a stored request may be (Store's limit): a working copy is that request, edited.
// Smaller, and a copy the app wrote would not be read back.
const READ_LIMIT = std.Io.Limit.limited(8 << 20);

// "<state>/drafts/<uid>.toml", with the drafts dir created. Owned by the caller.
fn path(sys: Sys, uid: []const u8) ![]const u8 {
    const base = try paths.dir(sys, .state);
    defer sys.gpa.free(base);
    const dir = try std.fs.path.join(sys.gpa, &.{ base, SUBDIR });
    defer sys.gpa.free(dir);
    std.Io.Dir.cwd().createDirPath(sys.io, dir) catch {};
    const name = try fs_name.file_name_alloc(sys.gpa, uid, ".toml");
    defer sys.gpa.free(name);
    return std.fs.path.join(sys.gpa, &.{ dir, name });
}

// A saved request's working copy records, in its own file, the stored version its edits started
// from (BASE_KEY, request_hash) and the branch they were made on (BRANCH_KEY). After a branch
// switch the copy is checked against the version showing, so it is never applied over a request
// that changed underneath it without the person saying so. The request decoder ignores both keys.
const BASE_KEY = "draft_base";
const BRANCH_KEY = "draft_branch";

pub const Base = struct {
    hash: u64,
    branch_buf: [200]u8 = undefined,
    branch_len: usize = 0,

    pub fn branch(self: *const Base) []const u8 {
        return self.branch_buf[0..self.branch_len];
    }
};

pub fn save(sys: Sys, uid: []const u8, req: model.Request) void {
    save_impl(sys, uid, req, null, "") catch {};
}

// A saved request's working copy, with the version it was made against.
pub fn save_based(sys: Sys, uid: []const u8, req: model.Request, base: u64, branch: []const u8) void {
    save_impl(sys, uid, req, base, branch) catch {};
}

fn save_impl(sys: Sys, uid: []const u8, req: model.Request, base: ?u64, branch: []const u8) !void {
    const p = try path(sys, uid);
    defer sys.gpa.free(p);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sys.gpa);
    var w = writer.Writer{ .buf = &buf, .gpa = sys.gpa };
    if (base) |h| {
        var hex: [16]u8 = undefined;
        try w.string(BASE_KEY, std.fmt.bufPrint(&hex, "{x:0>16}", .{h}) catch unreachable);
        try w.string(BRANCH_KEY, branch[0..@min(branch.len, 200)]);
    }
    try codec.encode_request(&w, req, 0); // seq is meaningless for a standalone draft
    try write_atomic(sys, p, buf.items);
}

// Write through a temporary file and a rename, so a crash mid-write never leaves half a file.
pub fn write_atomic(sys: Sys, p: []const u8, data: []const u8) !void {
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{p});
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(sys.io, .{ .sub_path = tmp, .data = data });
    cwd.rename(tmp, cwd, p, sys.io) catch |e| {
        cwd.deleteFile(sys.io, tmp) catch {};
        return e;
    };
}

// Load a draft into `arena`; null if missing or corrupt. The returned request's
// slices live in `arena`, so seed from it before the arena is freed.
pub fn load(sys: Sys, arena: std.mem.Allocator, uid: []const u8) ?model.Request {
    return load_impl(sys, arena, uid) catch null;
}

fn load_impl(sys: Sys, arena: std.mem.Allocator, uid: []const u8) !?model.Request {
    const doc = (try load_doc(sys, arena, uid)) orelse return null;
    const p = try path(sys, uid);
    defer sys.gpa.free(p);
    return codec.decode_request(arena, doc) catch |e| return keep(sys, p, e);
}

fn load_doc(sys: Sys, arena: std.mem.Allocator, uid: []const u8) !?@import("toml/ast.zig").Doc {
    const p = try path(sys, uid);
    defer sys.gpa.free(p);
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, p, sys.gpa, READ_LIMIT) catch return null;
    defer sys.gpa.free(bytes);
    const owned = try arena.dupe(u8, bytes);
    return reader.parse(arena, owned) catch |e| return keep(sys, p, e);
}

// The version a working copy was made against; null for a draft, a copy from a build that didn't
// record it, or none at all.
pub fn load_base(sys: Sys, uid: []const u8) ?Base {
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const doc = (load_doc(sys, arena.allocator(), uid) catch return null) orelse return null;
    const hex = doc.root.get_string(BASE_KEY) orelse return null;
    var b: Base = .{ .hash = std.fmt.parseInt(u64, hex, 16) catch return null };
    const br = doc.root.get_string(BRANCH_KEY) orelse "";
    b.branch_len = @min(br.len, b.branch_buf.len);
    @memcpy(b.branch_buf[0..b.branch_len], br[0..b.branch_len]);
    return b;
}

fn keep(sys: Sys, p: []const u8, e: anyerror) anyerror {
    if (e == error.OutOfMemory) return e; // not the file's fault: keep it where it is
    bad_file.keep(sys, p, "A draft", e);
    return e;
}

pub fn delete(sys: Sys, uid: []const u8) void {
    const p = path(sys, uid) catch return;
    defer sys.gpa.free(p);
    std.Io.Dir.cwd().deleteFile(sys.io, p) catch {};
}

// The hash a working copy's base is recorded by: the request's content as the store writes it.
// The name is left out, so renaming or moving a request never makes its working copy look stale.
pub fn request_hash(sys: Sys, req: model.Request) u64 {
    var content = req;
    content.name = "";
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sys.gpa);
    var w = writer.Writer{ .buf = &buf, .gpa = sys.gpa };
    codec.encode_request(&w, content, 0) catch return 0;
    return std.hash.Wyhash.hash(0, buf.items);
}

// Whether a working copy exists for `uid`. A saved tab has one iff it holds unsaved
// edits, so this drives the inactive tab's dirty dot. Read-only: unlike save/load it
// does not create the drafts dir. Called on tab open (a user action), not per frame.
pub fn exists(sys: Sys, uid: []const u8) bool {
    const base = paths.dir(sys, .state) catch return false;
    defer sys.gpa.free(base);
    var buf: [96]u8 = undefined;
    const name = fs_name.file_name(&buf, uid, ".toml") catch return false;
    const p = std.fs.path.join(sys.gpa, &.{ base, SUBDIR, name }) catch return false;
    defer sys.gpa.free(p);
    _ = std.Io.Dir.cwd().statFile(sys.io, p, .{}) catch return false;
    return true;
}
