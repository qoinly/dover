// gRPC request state. The request's `url` is host:port; `message` is JSON, encoded to protobuf at
// send time. The streaming flags mirror the method's kind so the badge needn't re-parse the .proto.
proto_path: []const u8 = "",
service: []const u8 = "",
method: []const u8 = "",
message: []const u8 = "", // the request message as JSON
client_streaming: bool = false,
server_streaming: bool = false,

// The call type shown on the request badge (there is no HTTP verb for gRPC).
pub fn call_type(self: @This()) []const u8 {
    if (self.method.len == 0) return "gRPC";
    if (self.client_streaming and self.server_streaming) return "BIDI";
    if (self.server_streaming) return "SERVER";
    if (self.client_streaming) return "CLIENT";
    return "UNARY";
}
