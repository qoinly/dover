const std = @import("std");

// Maps an entity id to where it lives on disk and who its parent is. Built during
// the read walk (when every path is already known), so a later rename, delete, or
// move is an O(1) lookup instead of a tree search. Arena-backed: the Store resets
// the arena and rebuilds a fresh Index on every reload.

pub const Kind = enum { workspace, collection, folder, request };

pub const Entry = struct {
    path: []const u8, // absolute path to the entity's .toml file
    parent_id: []const u8, // id of the containing entity ("" for the workspace)
    kind: Kind,
    seq: u32 = 0, // ordering key among siblings (0 for the workspace)
};

map: std.StringHashMapUnmanaged(Entry) = .empty,

const Index = @This();

pub fn put(self: *Index, alloc: std.mem.Allocator, id: []const u8, entry: Entry) !void {
    try self.map.put(alloc, id, entry);
}

pub fn lookup(self: Index, id: []const u8) ?Entry {
    return self.map.get(id);
}

pub fn count(self: Index) usize {
    return self.map.count();
}
