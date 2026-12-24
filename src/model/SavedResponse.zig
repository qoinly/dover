// A stored example response, shown as a child node under its request. Clicking it opens
// the request tab with this payload loaded into the response panel (a "saved example").

const ResponseRecord = @import("ResponseRecord.zig");

id: []const u8,
name: []const u8,
status: u16,
status_text: []const u8,
is_default: bool = false,
headers: []const ResponseRecord.Header = &.{},
body: []const u8 = "",
content_type: []const u8 = "",
duration_ms: u32 = 0,
captured_at: i64 = 0, // epoch ms (realtime); 0 until saved
