const std = @import("std");

// The platform context the storage layer takes, by value: an allocator, a blocking Io and the
// process environment. Kept apart from App so store code doesn't depend on the whole app.
pub const Sys = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: std.process.Environ,
};
