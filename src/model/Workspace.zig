const Collection = @import("Collection.zig");

id: []const u8,
name: []const u8,
collections: []const Collection = &.{},
