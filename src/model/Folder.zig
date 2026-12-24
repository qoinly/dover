const Auth = @import("Auth.zig");
const Request = @import("Request.zig");

id: []const u8,
name: []const u8,
folders: []const @This() = &.{},
requests: []const Request = &.{},
auth: Auth = .{}, // what requests below set to inherit send
