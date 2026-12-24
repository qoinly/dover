const Method = @import("method.zig").Method;
const Protocol = @import("protocol.zig").Protocol;
const Request = @import("Request.zig");
const ResponseRecord = @import("ResponseRecord.zig");
const Scope = @import("scope.zig").Scope;
const SseStream = @import("../net/sse.zig").SseStream;

pub const Kind = enum { request, variables, addon, runner };

// Marks a request tab as showing a saved example rather than a live send. Set when the
// user clicks an example in the sidebar; drives the attribution banner. Cleared on the
// next send / close. `name` lives in the tab's response arena.
pub const ViewingExample = struct {
    id: []const u8,
    name: []const u8,
    captured_at: i64,
};

id: []const u8,
kind: Kind,
title: []const u8,
method: Method = .GET, // request tabs only (HTTP verb badge)
// For gRPC the strip badge reads "gRPC" and a call-type icon instead of the verb.
protocol: Protocol = .http,
// Only meaningful when protocol == .grpc.
grpc_client_streaming: bool = false,
grpc_server_streaming: bool = false,
dirty: bool = false,
// Variables tabs only: the scope they edit (scope_id "" for .workspace) and the active
// variant ("" = scope defaults).
scope_type: Scope = .workspace,
scope_id: []const u8 = "",
variant_id: []const u8 = "",
// An unsaved request tab, not in the collection tree; Save picks a destination. `request` points at
// a blank template so the panel still renders an editable request.
draft: bool = false,

// Display data for the request panel, resolved from the tree by request id each
// frame (tabs.zig builds the breadcrumb from the request's ancestors).
url: []const u8 = "",
crumbs: []const []const u8 = &.{}, // breadcrumb ancestors: collection, then folders
// Null for the variables tab, which routes to its own view.
request: ?*const Request = null,
// Null before the first send; the response pane then shows its placeholder.
response: ?*const ResponseRecord = null,
// A live SSE stream, mutually exclusive with `response`.
sse: ?*SseStream = null,
// Set when `response` is a saved example rather than a live send.
viewing_example: ?ViewingExample = null,
