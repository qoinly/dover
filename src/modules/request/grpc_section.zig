// The gRPC pane's sub-tab sections (App.grpc_section). gRPC has no HTTP verb / query / body; the call
// is defined by the proto + service/method above, and these tabs carry the rest of the call details.
pub const GrpcSection = enum {
    message,
    metadata,
    auth,
    scripts,

    pub fn label(self: GrpcSection) []const u8 {
        return switch (self) {
            .message => "Message",
            .metadata => "Metadata",
            .auth => "Auth",
            .scripts => "Scripts",
        };
    }
};

// The three gRPC script hooks (App.grpc_script_stage), each its own editor: Before Invoke reuses the
// pre editor, On Message the msg editor, After Response the post editor.
pub const GrpcScriptStage = enum {
    before,
    message,
    after,

    pub fn label(self: GrpcScriptStage) []const u8 {
        return switch (self) {
            .before => "Before Invoke",
            .message => "On Message",
            .after => "After Response",
        };
    }
};
