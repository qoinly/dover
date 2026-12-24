// The transport a request speaks. HTTP is the one-shot request/response; SSE opens a persistent
// text/event-stream connection. Chosen explicitly per request (not sniffed from headers) so each
// protocol's behaviour (send vs connect, the response pane, request building) dispatches from one
// field instead of scattering special cases.
pub const Protocol = enum {
    http,
    sse,
    grpc,
    websocket,
    graphql,

    pub fn label(self: Protocol) []const u8 {
        return switch (self) {
            .http => "HTTP",
            .sse => "SSE",
            .grpc => "gRPC",
            .websocket => "WebSocket",
            .graphql => "GraphQL",
        };
    }

    // The compact badge label shown wherever space is tight (URL-bar badge, sidebar method column,
    // tab prefix), kept identical across all three so a request reads the same everywhere.
    pub fn short_label(self: Protocol) []const u8 {
        return switch (self) {
            .http => "HTTP",
            .sse => "SSE",
            .grpc => "gRPC",
            .websocket => "WS",
            .graphql => "GQL",
        };
    }

    // A persistent connection (Connect/Disconnect) rather than a one-shot request (Send/Cancel).
    // GraphQL query/mutation is one-shot HTTP; a subscription streams, decided per operation.
    pub fn streaming(self: Protocol) bool {
        return switch (self) {
            .http, .grpc, .graphql => false,
            .sse, .websocket => true,
        };
    }
};
