// GraphQL request state. The request's `url` is the endpoint; a query or mutation goes as an HTTP
// POST of {query, variables, operationName}, a subscription streams over `sub_transport`.

// Transport for a `subscription` operation. Query/mutation always go over HTTP POST regardless.
pub const SubTransport = enum {
    graphql_transport_ws, // graphql-ws protocol (the modern standard)
    graphql_ws_legacy, // subscriptions-transport-ws (Apollo legacy)
    graphql_sse, // graphql-sse
    multipart, // Apollo multipart/mixed over HTTP

    // Name for the picker button and menu.
    pub fn label(self: SubTransport) []const u8 {
        return switch (self) {
            .graphql_transport_ws => "WebSocket",
            .graphql_ws_legacy => "WebSocket (legacy)",
            .graphql_sse => "Server-Sent Events",
            .multipart => "Multipart",
        };
    }

    // Protocol spec name, shown as a hint in the picker menu.
    pub fn spec_name(self: SubTransport) []const u8 {
        return switch (self) {
            .graphql_transport_ws => "graphql-transport-ws",
            .graphql_ws_legacy => "subscriptions-transport-ws",
            .graphql_sse => "graphql-sse",
            .multipart => "multipart/mixed",
        };
    }

    // The Sec-WebSocket-Protocol subprotocol for the WS transports ("" for the HTTP ones).
    pub fn subprotocol(self: SubTransport) []const u8 {
        return switch (self) {
            .graphql_transport_ws => "graphql-transport-ws",
            .graphql_ws_legacy => "graphql-ws",
            else => "",
        };
    }
};

const KeyValueEntry = @import("KeyValueEntry.zig");

query: []const u8 = "",
variables: []const u8 = "", // raw JSON object, or "" for none
operation_name: []const u8 = "",
sub_transport: SubTransport = .graphql_transport_ws,
connection_init: []const u8 = "", // JSON payload for the WS connection_init (auth), or "" for none
// File uploads (GraphQL multipart request spec): each entry's `key` is a variable name and `value` is
// a file path (`file` is always true). Present entries switch the send to multipart/form-data.
uploads: []const KeyValueEntry = &.{},
