// A request run's result. Console/tests come from the pre/post scripts, flattened here
// for the response sub-tabs.

// The most of a response body Dover keeps: the network stops reading there and the body view
// says the rest was left out. One number for both, so the note never disagrees with the cut.
pub const BODY_CAP: usize = 16 << 20;

pub const Header = struct { key: []const u8, value: []const u8 };

pub const ConsoleLevel = enum { log, info, warn, err };

pub const ConsoleEntry = struct {
    level: ConsoleLevel = .log,
    stage: []const u8 = "Post", // "Pre" / "Post"
    timestamp_ms: i64 = 0,
    // One entry per console argument, pre-stringified (objects via JSON.stringify).
    args: []const []const u8 = &.{},
};

pub const TestResult = struct {
    name: []const u8,
    passed: bool,
    stage: []const u8 = "Post", // "Pre" / "Post" (scripted) or "Assert" (declarative)
    err: []const u8 = "",
    skipped: bool = false, // a disabled assertion row: neither passed nor failed
};

// Where the latency went, phase by phase. Populated by the send loop; the timeline
// view breaks a request's total time into its network stages. tls_ns is 0 on plain
// http; a reused connection would leave dns/tcp/tls at 0.
pub const Timings = struct {
    dns_ns: u64 = 0,
    tcp_ns: u64 = 0,
    tls_ns: u64 = 0,
    send_ns: u64 = 0, // writing and flushing the request bytes
    wait_ns: u64 = 0, // flush done to first response byte (TTFB)
    download_ns: u64 = 0, // first byte to body complete
    total_ns: u64 = 0, // dial to body complete; excludes scripts
    // Script time, so a slow user script shows in the waterfall. Pre runs on the main thread, post on
    // the worker.
    pre_script_ns: u64 = 0,
    post_script_ns: u64 = 0,
};

status_code: u16,
status_text: []const u8,
duration_ms: u32,
size_bytes: u64,
req_header_bytes: u64 = 0, // wire size of the request head (request line + headers), for the size HUD
req_body_bytes: u64 = 0, // wire size of the request body
sent_at: i64 = 0, // realtime epoch ms when the request was sent (share-image stamp)
url: []const u8 = "", // final URL after redirects; the base for relative resources
headers: []const Header = &.{},
body_text: []const u8 = "",
// The body was longer than BODY_CAP and body_text holds only its first BODY_CAP bytes.
body_cut: bool = false,
// Forces the body format regardless of Content-Type (gRPC decodes protobuf to JSON but its wire
// Content-Type is application/grpc). Empty = derive from the Content-Type header.
body_format: []const u8 = "",
console: []const ConsoleEntry = &.{},
tests: []const TestResult = &.{},
timings: Timings = .{},
