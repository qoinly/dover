const std = @import("std");
const proto = @import("proto.zig");
const descriptor = @import("descriptor.zig");
const schema = @import("schema.zig");

// Parse a schema from a loaded source, choosing the codec by file extension: a `.fdset` is a binary
// FileDescriptorSet (from server reflection or `protoc -o`), anything else is .proto text. Both yield
// the same `schema.Schema`, so callers (the method picker, the send workers) stay codec-agnostic.
pub fn parse(a: std.mem.Allocator, path: []const u8, src: []const u8) !schema.Schema {
    if (std.mem.endsWith(u8, path, ".fdset")) return descriptor.decode_set(a, src);
    return proto.parse(a, src);
}
