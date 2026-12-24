// Pre-request / post-response hooks (JavaScript). `on_message` is gRPC-only (runs per
// received message; HTTP never runs it). For gRPC these read as Before Invoke / After Response / On Message.
pre_request: []const u8 = "",
post_response: []const u8 = "",
on_message: []const u8 = "",
