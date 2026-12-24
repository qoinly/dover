const std = @import("std");

// Unique per-invocation test directory under the repo-local zig cache:
// cwd-relative (portable across OSes) and randomized (concurrent test runs
// never collide, stale trees from killed runs never shadow a new run).
pub fn path(io: std.Io, comptime tag: []const u8, buf: []u8) []const u8 {
    var n: u64 = undefined;
    io.random(std.mem.asBytes(&n));
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}-{x}", .{ tag, n }) catch unreachable;
}
