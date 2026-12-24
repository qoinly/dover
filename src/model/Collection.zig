const Auth = @import("Auth.zig");
const Folder = @import("Folder.zig");
const Request = @import("Request.zig");

id: []const u8,
name: []const u8,
folders: []const Folder = &.{},
requests: []const Request = &.{},
auth: Auth = .{}, // what requests below set to inherit send
