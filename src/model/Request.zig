const Method = @import("method.zig").Method;
const Protocol = @import("protocol.zig").Protocol;
const SavedResponse = @import("SavedResponse.zig");
const KeyValueEntry = @import("KeyValueEntry.zig");
const Body = @import("Body.zig");
const Auth = @import("Auth.zig");
const Script = @import("Script.zig");
const Assert = @import("Assert.zig");
const Grpc = @import("Grpc.zig");
const GraphQL = @import("GraphQL.zig");

id: []const u8,
name: []const u8,
protocol: Protocol = .http,
method: Method,
url: []const u8,
grpc: Grpc = .{},
graphql: GraphQL = .{},
params: []const KeyValueEntry = &.{},
path_variables: []const KeyValueEntry = &.{},
headers: []const KeyValueEntry = &.{},
body: Body = .{},
auth: Auth = .{},
script: Script = .{},
assertions: []const Assert = &.{},
examples: []const SavedResponse = &.{},

// An empty, unnamed request: the seed for a fresh draft tab and the base a draft
// Save overlays the editor onto.
pub const blank: @This() = .{ .id = "", .name = "Untitled Request", .method = .GET, .url = "" };
