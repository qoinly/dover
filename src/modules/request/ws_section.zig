// The WebSocket pane's sub-tabs (App.ws_section). WS has no HTTP verb/query/body; the Message tab is
// the send composer over the live connection, and Headers/Auth carry the handshake request details.
pub const WsSection = enum {
    message,
    headers,
    auth,

    pub fn label(self: WsSection) []const u8 {
        return switch (self) {
            .message => "Message",
            .headers => "Headers",
            .auth => "Auth",
        };
    }
};
