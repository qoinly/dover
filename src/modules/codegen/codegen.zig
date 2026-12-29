const std = @import("std");
const build = @import("../../net/http/builder.zig");
const render = @import("render.zig");
const model = @import("../../model/root.zig");
const Protocol = model.Protocol;

// A resolved request as a client snippet to copy, in the clients its protocol has. Each
// (protocol, language) pair is a `.tmpl` rendered by render.zig; the caller builds the context
// (see http_ctx) and code_snippet fills in the protocol-specific fields.

pub const Ctx = render.Ctx;

pub const Lang = enum {
    curl,
    js_fetch,
    nodejs,
    python,
    php,
    go,
    rust,
    java,
    kotlin,
    swift,
    grpcurl,
    wscat,
};

pub const Entry = struct { lang: Lang, label: []const u8 };

const http_langs = [_]Entry{
    .{ .lang = .curl, .label = "cURL" },
    .{ .lang = .js_fetch, .label = "JavaScript Fetch" },
    .{ .lang = .nodejs, .label = "Node.js" },
    .{ .lang = .python, .label = "Python" },
    .{ .lang = .php, .label = "PHP" },
    .{ .lang = .go, .label = "Go" },
    .{ .lang = .rust, .label = "Rust" },
    .{ .lang = .java, .label = "Java OkHttp" },
    .{ .lang = .kotlin, .label = "Kotlin OkHttp" },
    .{ .lang = .swift, .label = "Swift URLSession" },
};
const sse_langs = [_]Entry{
    .{ .lang = .curl, .label = "cURL" },
    .{ .lang = .js_fetch, .label = "JavaScript (EventSource)" },
    .{ .lang = .nodejs, .label = "Node.js" },
    .{ .lang = .python, .label = "Python (httpx)" },
};
const ws_langs = [_]Entry{
    .{ .lang = .wscat, .label = "wscat" },
    .{ .lang = .js_fetch, .label = "JavaScript (WebSocket)" },
    .{ .lang = .python, .label = "Python (websockets)" },
    .{ .lang = .go, .label = "Go (gorilla)" },
};
const grpc_langs = [_]Entry{
    .{ .lang = .grpcurl, .label = "grpcurl" },
};
// GraphQL is an HTTP POST of the query envelope, so the HTTP clients reproduce it faithfully.
const graphql_langs = [_]Entry{
    .{ .lang = .curl, .label = "cURL" },
    .{ .lang = .js_fetch, .label = "JavaScript Fetch" },
    .{ .lang = .python, .label = "Python" },
    .{ .lang = .go, .label = "Go" },
};

// The languages offered for a protocol (the first is the default).
pub fn langs(protocol: Protocol) []const Entry {
    return switch (protocol) {
        .http => &http_langs,
        .sse => &sse_langs,
        .websocket => &ws_langs,
        .grpc => &grpc_langs,
        .graphql => &graphql_langs,
    };
}

pub fn default_lang(protocol: Protocol) Lang {
    return langs(protocol)[0].lang;
}

// Whether `lang` is offered for `protocol` (a protocol switch may leave a stale selection).
pub fn has_lang(protocol: Protocol, lang: Lang) bool {
    for (langs(protocol)) |e| if (e.lang == lang) return true;
    return false;
}

pub fn label(protocol: Protocol, lang: Lang) []const u8 {
    for (langs(protocol)) |e| if (e.lang == lang) return e.label;
    return langs(protocol)[0].label;
}

fn template(protocol: Protocol, lang: Lang) []const u8 {
    return switch (protocol) {
        .http => http_template(lang),
        .sse => switch (lang) {
            .curl => @embedFile("templates/sse_curl.tmpl"),
            .js_fetch => @embedFile("templates/sse_js.tmpl"),
            .nodejs => @embedFile("templates/sse_nodejs.tmpl"),
            .python => @embedFile("templates/sse_python.tmpl"),
            else => @embedFile("templates/sse_curl.tmpl"),
        },
        .websocket => switch (lang) {
            .js_fetch => @embedFile("templates/ws_js.tmpl"),
            .python => @embedFile("templates/ws_python.tmpl"),
            .go => @embedFile("templates/ws_go.tmpl"),
            else => @embedFile("templates/ws_wscat.tmpl"),
        },
        .grpc => @embedFile("templates/grpc_grpcurl.tmpl"),
        .graphql => http_template(lang),
    };
}

fn http_template(lang: Lang) []const u8 {
    return switch (lang) {
        .curl => @embedFile("templates/curl.tmpl"),
        .js_fetch => @embedFile("templates/js_fetch.tmpl"),
        .nodejs => @embedFile("templates/nodejs.tmpl"),
        .python => @embedFile("templates/python.tmpl"),
        .php => @embedFile("templates/php.tmpl"),
        .go => @embedFile("templates/go.tmpl"),
        .rust => @embedFile("templates/rust.tmpl"),
        .java => @embedFile("templates/java.tmpl"),
        .kotlin => @embedFile("templates/kotlin.tmpl"),
        .swift => @embedFile("templates/swift.tmpl"),
        else => @embedFile("templates/curl.tmpl"),
    };
}

pub fn generate(a: std.mem.Allocator, protocol: Protocol, lang: Lang, ctx: render.Ctx) []const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    render.render(&aw.writer, template(protocol, lang), ctx) catch return "";
    return aw.written();
}

// Build the render context for an HTTP or SSE request from its resolved wire request.
pub fn http_ctx(req: build.BuiltRequest) render.Ctx {
    return .{
        .method = @tagName(req.method),
        .url = req.url,
        .body = req.body,
        .content_type = content_type(req),
        .has_body = req.body.len > 0,
        .headers = req.headers,
    };
}

// The Content-Type (for OkHttp/Kotlin MediaType, which need one to build a body); default JSON.
fn content_type(req: build.BuiltRequest) []const u8 {
    for (req.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) return h.value;
    }
    return "application/json";
}

const testing = std.testing;

test "language lists are protocol-specific" {
    try testing.expectEqual(Lang.grpcurl, default_lang(.grpc));
    try testing.expectEqual(Lang.wscat, default_lang(.websocket));
    try testing.expect(has_lang(.websocket, .wscat) and !has_lang(.websocket, .php));
    try testing.expect(has_lang(.sse, .js_fetch) and !has_lang(.sse, .go));
    try testing.expect(has_lang(.http, .php));
}

test "grpcurl snippet" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const code = generate(a, .grpc, .grpcurl, .{
        .host = "127.0.0.1:8480",
        .symbol = "dover.Echo/Unary",
        .proto = "echo.proto",
        .has_proto = true,
        .plaintext = true,
        .body = "{ \"text\": \"hi\" }",
        .has_body = true,
    });
    try testing.expect(std.mem.indexOf(u8, code, "grpcurl -plaintext") != null);
    try testing.expect(std.mem.indexOf(u8, code, "-proto echo.proto") != null);
    try testing.expect(std.mem.indexOf(u8, code, "-d '{ \"text\": \"hi\" }'") != null);
    try testing.expect(std.mem.indexOf(u8, code, "127.0.0.1:8480 dover.Echo/Unary") != null);
}

test "websocket + sse snippets use the right client" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ws = generate(a, .websocket, .js_fetch, .{ .url = "ws://host/socket", .body = "ping", .has_body = true });
    try testing.expect(std.mem.indexOf(u8, ws, "new WebSocket('ws://host/socket')") != null);
    try testing.expect(std.mem.indexOf(u8, ws, "ws.send('ping')") != null);

    const sse = generate(a, .sse, .curl, .{ .method = "GET", .url = "https://host/events", .headers = &.{.{ .name = "Accept", .value = "text/event-stream" }} });
    try testing.expect(std.mem.indexOf(u8, sse, "curl -N --request GET") != null);
    try testing.expect(std.mem.indexOf(u8, sse, "Accept: text/event-stream") != null);

    const sse_js = generate(a, .sse, .js_fetch, .{ .url = "https://host/events" });
    try testing.expect(std.mem.indexOf(u8, sse_js, "new EventSource('https://host/events')") != null);
}

test "curl snippet: values are quoted for a shell and the body is sent as written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const code = generate(arena.allocator(), .http, .curl, .{
        .method = "POST",
        .url = "https://a.test/?q=1&b=o'k",
        .headers = &.{.{ .name = "X-A", .value = "it's" }},
        .body = "@x 'y'",
        .has_body = true,
    });
    try testing.expectEqualStrings(
        \\curl --request POST \
        \\  --url 'https://a.test/?q=1&b=o'\''k' \
        \\  --header 'X-A: it'\''s' \
        \\  --data-raw '@x '\''y'\'''
        \\
    , code);
}
