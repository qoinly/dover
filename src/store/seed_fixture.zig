const std = @import("std");
const model = @import("../model/root.zig");
const Sys = @import("../platform/sys.zig").Sys;
const layout = @import("layout.zig");
const codec = @import("codec.zig");
const Writer = @import("toml/writer.zig").Writer;

// Writes the built-in seed workspace to disk on first run, so the app always opens on real files.
// seq follows slice order (10, 20, ...). Seed names are unique per directory, so slugs need no dedup.

// Write the seed tree only if the workspace does not already exist.
pub fn ensure(sys: Sys, ws_dir: []const u8, ws: model.Workspace) !void {
    const marker = try std.fs.path.join(sys.gpa, &.{ ws_dir, layout.workspace_file });
    defer sys.gpa.free(marker);
    if (file_exists(sys, marker)) return;
    try write(sys, ws_dir, ws);
}

pub fn write(sys: Sys, ws_dir: []const u8, ws: model.Workspace) !void {
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    try make_dir(sys, ws_dir);
    var wb: std.ArrayList(u8) = .empty;
    var ww = Writer{ .buf = &wb, .gpa = a };
    try codec.encode_workspace(&ww, ws);
    try write_file(sys, a, ws_dir, layout.workspace_file, wb.items);

    const cols_dir = try std.fs.path.join(a, &.{ ws_dir, layout.collections_dir });
    for (ws.collections, 0..) |col, i| {
        const col_dir = try std.fs.path.join(a, &.{ cols_dir, try layout.slug(a, col.name, col.id) });
        try make_dir(sys, col_dir);
        var cb: std.ArrayList(u8) = .empty;
        var cw = Writer{ .buf = &cb, .gpa = a };
        try codec.encode_collection(&cw, col, seq(i));
        try write_file(sys, a, col_dir, layout.collection_file, cb.items);
        try write_container(sys, a, col_dir, col.folders, col.requests);
    }
}

fn write_container(sys: Sys, a: std.mem.Allocator, dir: []const u8, folders: []const model.Folder, requests: []const model.Request) !void {
    if (requests.len > 0) {
        const req_dir = try std.fs.path.join(a, &.{ dir, layout.requests_dir });
        try make_dir(sys, req_dir);
        for (requests, 0..) |req, i| {
            const name = try std.fmt.allocPrint(a, "{s}{s}", .{ try layout.slug(a, req.name, req.id), layout.toml_ext });
            var rb: std.ArrayList(u8) = .empty;
            var rw = Writer{ .buf = &rb, .gpa = a };
            try codec.encode_request(&rw, req, seq(i));
            try write_file(sys, a, req_dir, name, rb.items);
        }
    }
    for (folders, 0..) |folder, i| {
        const folders_dir = try std.fs.path.join(a, &.{ dir, layout.folders_dir });
        const folder_dir = try std.fs.path.join(a, &.{ folders_dir, try layout.slug(a, folder.name, folder.id) });
        try make_dir(sys, folder_dir);
        var fb: std.ArrayList(u8) = .empty;
        var fw = Writer{ .buf = &fb, .gpa = a };
        try codec.encode_folder(&fw, folder, seq(i));
        try write_file(sys, a, folder_dir, layout.folder_file, fb.items);
        try write_container(sys, a, folder_dir, folder.folders, folder.requests);
    }
}

fn seq(i: usize) u32 {
    return @intCast((i + 1) * 10);
}

fn make_dir(sys: Sys, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(sys.io, path);
}

fn write_file(sys: Sys, a: std.mem.Allocator, dir: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(a, &.{ dir, name });
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = data });
}

fn file_exists(sys: Sys, path: []const u8) bool {
    var f = std.Io.Dir.cwd().openFile(sys.io, path, .{}) catch return false;
    f.close(sys.io);
    return true;
}
