const std = @import("std");
const build = @import("../../net/http/builder.zig");

// A Mustache subset for the code-snippet templates:
//   {{method}} {{url}} {{body}} {{content_type}}   scalar interpolation
//   {{#has_body}}...{{/has_body}}  {{^has_body}}...{{/has_body}}   (inverted) conditional sections
//   {{#headers}}...{{name}}...{{value}}...{{/headers}}   loop over the request headers
// Values are inserted raw: the template owns the quoting.

pub const Ctx = struct {
    method: []const u8 = "GET",
    url: []const u8 = "",
    body: []const u8 = "", // request body, WebSocket message, or gRPC request JSON
    content_type: []const u8 = "application/json",
    has_body: bool = false,
    headers: []const build.Header = &.{},
    // gRPC (grpcurl): host:port + the fully-qualified `package.Service/Method` symbol.
    host: []const u8 = "",
    symbol: []const u8 = "",
    proto: []const u8 = "", // .proto path (grpcurl -proto)
    plaintext: bool = false, // grpc:// (no TLS) -> grpcurl -plaintext
    has_proto: bool = false,
};

pub fn render(w: *std.Io.Writer, tmpl: []const u8, ctx: Ctx) !void {
    try block(w, tmpl, ctx, null);
}

// `cur` is the header in scope while rendering a {{#headers}} body, else null.
fn block(w: *std.Io.Writer, tmpl: []const u8, ctx: Ctx, cur: ?build.Header) (std.Io.Writer.Error)!void {
    var i: usize = 0;
    while (i < tmpl.len) {
        const open = std.mem.indexOfPos(u8, tmpl, i, "{{") orelse {
            try w.writeAll(tmpl[i..]);
            return;
        };
        try w.writeAll(tmpl[i..open]);
        const close = std.mem.indexOfPos(u8, tmpl, open + 2, "}}") orelse {
            try w.writeAll(tmpl[open..]);
            return;
        };
        const tag = tmpl[open + 2 .. close];
        i = close + 2;
        if (tag.len == 0) continue;
        switch (tag[0]) {
            '#', '^' => {
                const name = tag[1..];
                const sec = section(tmpl, i, name) orelse return; // unbalanced: stop
                const truth = truthy(ctx, name);
                if ((tag[0] == '#') == truth) {
                    if (tag[0] == '#' and std.mem.eql(u8, name, "headers")) {
                        for (ctx.headers) |h| try block(w, sec.inner, ctx, h);
                    } else {
                        try block(w, sec.inner, ctx, cur);
                    }
                }
                i = sec.after;
            },
            '/' => {}, // a stray close: ignore
            else => try scalar(w, tag, ctx, cur),
        }
    }
}

const Section = struct { inner: []const u8, after: usize };

// The body of the section named `name` opened just before `start`, matching nested same-name
// sections; null if its {{/name}} is missing.
fn section(tmpl: []const u8, start: usize, name: []const u8) ?Section {
    var depth: usize = 1;
    var i = start;
    while (std.mem.indexOfPos(u8, tmpl, i, "{{")) |open| {
        const close = std.mem.indexOfPos(u8, tmpl, open + 2, "}}") orelse return null;
        const tag = tmpl[open + 2 .. close];
        if (tag.len > 0 and (tag[0] == '#' or tag[0] == '^') and std.mem.eql(u8, tag[1..], name)) {
            depth += 1;
        } else if (tag.len > 0 and tag[0] == '/' and std.mem.eql(u8, tag[1..], name)) {
            depth -= 1;
            if (depth == 0) return .{ .inner = tmpl[start..open], .after = close + 2 };
        }
        i = close + 2;
    }
    return null;
}

fn truthy(ctx: Ctx, name: []const u8) bool {
    if (std.mem.eql(u8, name, "has_body")) return ctx.has_body;
    if (std.mem.eql(u8, name, "headers")) return ctx.headers.len > 0;
    if (std.mem.eql(u8, name, "plaintext")) return ctx.plaintext;
    if (std.mem.eql(u8, name, "has_proto")) return ctx.has_proto;
    return false;
}

fn scalar(w: *std.Io.Writer, tag: []const u8, ctx: Ctx, cur: ?build.Header) !void {
    const eq = std.mem.eql;
    if (eq(u8, tag, "method")) return w.writeAll(ctx.method);
    if (eq(u8, tag, "url")) return w.writeAll(ctx.url);
    if (eq(u8, tag, "body")) return w.writeAll(ctx.body);
    if (eq(u8, tag, "content_type")) return w.writeAll(ctx.content_type);
    if (eq(u8, tag, "host")) return w.writeAll(ctx.host);
    if (eq(u8, tag, "symbol")) return w.writeAll(ctx.symbol);
    if (eq(u8, tag, "proto")) return w.writeAll(ctx.proto);
    if (eq(u8, tag, "name")) return w.writeAll(if (cur) |h| h.name else "");
    if (eq(u8, tag, "value")) return w.writeAll(if (cur) |h| h.value else "");
    // The sh_ forms go inside '...' in a shell command, where only a ' needs care.
    if (eq(u8, tag, "sh_url")) return sh_quoted(w, ctx.url);
    if (eq(u8, tag, "sh_body")) return sh_quoted(w, ctx.body);
    if (eq(u8, tag, "sh_name")) return sh_quoted(w, if (cur) |h| h.name else "");
    if (eq(u8, tag, "sh_value")) return sh_quoted(w, if (cur) |h| h.value else "");
    // unknown tag: emit nothing
}

// A ' closes the quote, so it is written as '\'' (close, an escaped quote, open again).
fn sh_quoted(w: *std.Io.Writer, s: []const u8) !void {
    var rest = s;
    while (std.mem.indexOfScalar(u8, rest, '\'')) |i| {
        try w.writeAll(rest[0..i]);
        try w.writeAll("'\\''");
        rest = rest[i + 1 ..];
    }
    try w.writeAll(rest);
}
