const std = @import("std");
const log_safe = @import("../platform/log_safe.zig");
const Sys = @import("../platform/sys.zig").Sys;
const durable = @import("../platform/durable.zig");
const log = std.log.scoped(.fragments);

// A GraphQL fragments library shared by a collection's requests, kept as a plain `fragments.graphql`
// file in the collection directory (the workspace root when a request isn't in a collection). It's
// GraphQL text, git-friendly and editable outside Dover. Best-effort: a failed read/write is
// swallowed, never crashes a frame.

const FILE = "fragments.graphql";
// The longest library Dover reads or lets the editor grow to.
pub const MAX_BYTES: usize = 1 << 20;
// One past MAX_BYTES: a read refuses a file that reaches its limit, and the editor may save a
// library of exactly MAX_BYTES, which must open again and still be inlined at send.
const READ_LIMIT = std.Io.Limit.limited(MAX_BYTES + 1);

pub fn path(a: std.mem.Allocator, dir: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ dir, FILE });
}

// The library text stored under `dir` (empty when there is none). Allocated in `a`.
pub fn load(sys: Sys, a: std.mem.Allocator, dir: []const u8) []const u8 {
    const p = path(sys.gpa, dir) catch return "";
    defer sys.gpa.free(p);
    return std.Io.Dir.cwd().readFileAlloc(sys.io, p, a, READ_LIMIT) catch "";
}

// Temp files a save left beside the libraries of a workspace (its root and each collection) when
// the app stopped mid-write. Run once at startup; a collection folder it can't list is skipped.
pub fn sweep_temps(sys: Sys, root: []const u8) void {
    std.debug.assert(root.len > 0);
    const top = path(sys.gpa, root) catch return;
    defer sys.gpa.free(top);
    durable.sweep(sys, top);
    const cols = std.fs.path.join(sys.gpa, &.{ root, "collections" }) catch return;
    defer sys.gpa.free(cols);
    var dir = std.Io.Dir.cwd().openDir(sys.io, cols, .{ .iterate = true }) catch return;
    defer dir.close(sys.io);
    var it = dir.iterate();
    while (it.next(sys.io) catch return) |e| {
        if (e.kind != .directory) continue;
        const lib = std.fs.path.join(sys.gpa, &.{ cols, e.name, FILE }) catch continue;
        defer sys.gpa.free(lib);
        durable.sweep(sys, lib);
    }
    std.debug.assert(top.len > root.len);
}

pub const EditLoadError = error{ TooLarge, ReadFailed };

// The library for the editor, which writes its text back on close: unlike load, a file it can't
// read whole is an error, never "", so a failed or oversized read is not saved over the file.
// No file yet is the empty library.
pub fn load_for_edit(sys: Sys, a: std.mem.Allocator, dir: []const u8) EditLoadError![]const u8 {
    const p = path(sys.gpa, dir) catch return error.ReadFailed;
    defer sys.gpa.free(p);
    const read = std.Io.Dir.cwd().readFileAlloc(sys.io, p, a, READ_LIMIT);
    const text = read catch |e| return switch (e) {
        error.FileNotFound => "",
        error.StreamTooLong => error.TooLarge,
        else => error.ReadFailed,
    };
    std.debug.assert(text.len <= MAX_BYTES);
    std.debug.assert(p.len > FILE.len);
    return text;
}

// Written whole or not at all: a crash mid-save leaves the old library, never half of it. The
// rename replaces a symlinked fragments.graphql with a regular file holding the new text.
// False when it couldn't be written, so the caller tells the user rather than lose the edit.
pub fn save(sys: Sys, dir: []const u8, text: []const u8) bool {
    const p = path(sys.gpa, dir) catch return false;
    defer sys.gpa.free(p);
    durable.write(sys, p, text) catch |e| {
        log.warn("can't save {s}: {s}", .{ log_safe.path_tail(p), @errorName(e) });
        return false;
    };
    return true;
}

// The editor writes its buffer back on close, so it must never get "" for a file that exists:
// an oversized one is TooLarge, a missing one is the empty library, and one that fits is whole.
test "load_for_edit tells a missing library from one it can't hold" {
    const test_dir = @import("test_dir.zig");
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = .empty,
    };
    const cwd = std.Io.Dir.cwd();
    var rb: [96]u8 = undefined;
    const root = test_dir.path(sys.io, "fragments-edit", &rb);
    defer cwd.deleteTree(sys.io, root) catch {};
    try cwd.createDirPath(sys.io, root);
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("", try load_for_edit(sys, a, root)); // no file yet

    try std.testing.expect(save(sys, root, "fragment A on T { id }"));
    const text = try load_for_edit(sys, a, root);
    defer a.free(text);
    try std.testing.expectEqualStrings("fragment A on T { id }", text);

    const big = try a.alloc(u8, MAX_BYTES + 1);
    defer a.free(big);
    @memset(big, ' ');
    try std.testing.expect(save(sys, root, big[0..MAX_BYTES])); // as full as the editor allows
    const full = try load_for_edit(sys, a, root);
    defer a.free(full);
    try std.testing.expectEqual(MAX_BYTES, full.len);
    try std.testing.expect(save(sys, root, big));
    try std.testing.expectError(error.TooLarge, load_for_edit(sys, a, root));
    try std.testing.expectEqualStrings("", load(sys, a, root)); // the lenient read still says ""
}
