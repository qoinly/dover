const std = @import("std");
const url_path = @import("../../core/url_path.zig");
const model = @import("../../model/root.zig");
const url_query = @import("../../model/url_query.zig");
const VarStore = @import("../../store/VarStore.zig");
const Sys = @import("../../platform/sys.zig").Sys;
const template = @import("../../scripting/template.zig");
const graphql = @import("../graphql.zig");
const file_gate = @import("../file_gate.zig");
const file_consent = @import("../../store/file_consent.zig");

const UPLOAD_CAP: usize = 32 << 20; // per-file upload cap: files are read whole into memory

// Turn an effective request model + resolved variables into wire-ready bytes: `{{var}}`
// substituted everywhere, enabled query params appended to the URL, auth folded into an
// Authorization header, and the body encoded with its content type. Everything is duped into
// the caller's arena so the send worker reads stable memory off the main thread.

pub const Header = struct { name: []const u8, value: []const u8 };

pub const BuiltRequest = struct {
    method: std.http.Method,
    url: []const u8,
    headers: []const Header,
    body: []const u8 = "",
    // The host a file in the body was allowed for, when only for that host (net/file_gate.zig):
    // a redirect that keeps the body may not take it anywhere else. "" when unrestricted.
    file_host: []const u8 = "",
};

// `files` decides whether a local file the request names may be read (see net/file_gate.zig).
pub fn build(sys: Sys, a: std.mem.Allocator, req: model.Request, map: VarStore.Map, files: file_gate.Gate) !BuiltRequest {
    const method = std.meta.stringToEnum(std.http.Method, @tagName(req.method)) orelse .GET;
    const tctx: template.Ctx = .{ .io = sys.io, .now_ms = @intCast(@divFloor(std.Io.Timestamp.now(sys.io, .real).nanoseconds, std.time.ns_per_ms)) };

    const url = try url_of(a, tctx, req, map);
    // A file may be allowed for one host only: the one this request goes to.
    var host_buf: [file_consent.HOST_MAX]u8 = undefined;
    var gate = files;
    gate.host = file_gate.host_of(url, &host_buf);
    var pinned = false;
    gate.pinned = &pinned;
    const built = try build_rest(sys, a, tctx, req, map, gate, method, url);
    if (!pinned) return built;
    var out = built;
    out.file_host = try a.dupe(u8, gate.host);
    std.debug.assert(built.body.len > 0);
    return out;
}

// The URL `req` goes to, variables resolved and query params appended, as build sends it.
pub fn final_url(sys: Sys, a: std.mem.Allocator, req: model.Request, map: VarStore.Map) ![]const u8 {
    const tctx: template.Ctx = .{ .io = sys.io, .now_ms = @intCast(@divFloor(std.Io.Timestamp.now(sys.io, .real).nanoseconds, std.time.ns_per_ms)) };
    return url_of(a, tctx, req, map);
}

// The URL a request goes out to: its base with {{variables}} and :path variables filled, then the
// table's enabled rows as the query. A query still in a stored or imported URL joins the table
// first (url_query.normalize), so a pair in both places goes once. A #fragment is the page's
// own and never goes on the wire, as a browser and curl leave it off too; so is one a variable
// brings in. A "?" a variable brings in stays, and the table's rows follow it with "&".
fn url_of(a: std.mem.Allocator, tctx: template.Ctx, req: model.Request, map: VarStore.Map) ![]const u8 {
    const n = try url_query.normalize(a, req.url, req.params);
    const parts = url_query.split(n.url);
    std.debug.assert(!parts.has_query);
    const resolved = try subst(a, tctx, parts.base, map);
    const no_frag = resolved[0 .. std.mem.indexOfScalar(u8, resolved, '#') orelse resolved.len];
    const base = try with_path_vars(a, tctx, no_frag, req.path_variables, map);
    return with_query(a, tctx, base, n.params, map);
}

// Fill each `:name` in the URL's path with its enabled path variable, `{{var}}`s resolved and the
// value encoded as one segment. Only the path: a port (`host:3000`) or the query is never touched.
// A `:name` with no such variable stays as written (an API's `/v1/items:batchGet` is literal).
fn with_path_vars(
    a: std.mem.Allocator,
    tctx: template.Ctx,
    url: []const u8,
    vars: []const model.KeyValueEntry,
    map: VarStore.Map,
) ![]const u8 {
    if (vars.len == 0) return url;
    const span = url_path.path_span(url) orelse return url;
    const path_at = span[0];
    const path_end = span[1];
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, url[0..path_at]);
    var i = path_at;
    while (i < path_end) {
        const name_end = url_path.name_end(url[0..path_end], i);
        const v = if (name_end > i) path_var(vars, url[i + 1 .. name_end]) else null;
        if (v) |value| {
            try encode_keeping_escapes(a, &out, try subst(a, tctx, value, map));
            i = name_end;
        } else {
            try out.append(a, url[i]);
            i += 1;
        }
    }
    try out.appendSlice(a, url[path_end..]);
    std.debug.assert(out.items.len >= path_at);
    return out.toOwnedSlice(a);
}

// A path variable's value as one segment, as Postman sends it: a valid `%XX` the user typed stays
// as written (`a%2Fb` is not sent as `a%252Fb`), everything else is encoded.
// One query key or value, each piece by where it came from. What was typed goes out as typed: a
// %XX already there is kept, and so is what RFC 3986 lets a query hold, "+" with it (so
// "q=hello+world" goes out as it reads, as Postman and curl send it). A {{variable}}'s value is
// data, not URL text: it is encoded whole, "+" and "%" with it, so a token's "+" or a secret's
// "%2F" arrives as it is stored. An unknown variable stays as typed, as text.
fn subst_query(a: std.mem.Allocator, tctx: template.Ctx, out: *std.ArrayList(u8), text: []const u8, map: VarStore.Map) !void {
    var i: usize = 0;
    var lit: usize = 0; // where the typed text since the last variable starts
    while (i < text.len) {
        if (i + 1 < text.len and text[i] == '{' and text[i + 1] == '{') {
            if (std.mem.indexOfPos(u8, text, i + 2, "}}")) |close| {
                const key = std.mem.trim(u8, text[i + 2 .. close], " \t");
                const resolved: ?[]const u8 = if (key.len > 0 and key[0] == '$')
                    template.token(a, tctx, key)
                else if (map.get(key)) |r| r.value else null;
                if (resolved) |v| {
                    try encode_query(a, out, text[lit..i]);
                    try encode(a, out, v);
                    lit = close + 2;
                }
                i = close + 2;
                continue;
            }
        }
        i += 1;
    }
    try encode_query(a, out, text[lit..]);
}

// Typed query text: a %XX already there is kept, and so is what RFC 3986 lets a query hold as it
// is, "+" with it; what would split the pair or the query ("&", "=", "#"), a lone "%", a space and
// anything else unsafe are encoded.
fn encode_query(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        const escaped = c == '%' and i + 2 < s.len and
            std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2]);
        if (escaped) {
            try out.appendSlice(a, s[i .. i + 3]);
            i += 3;
            continue;
        }
        const keep = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~:@/?!$'()*,;+", c) != null;
        if (keep) try out.append(a, c) else try out.appendSlice(a, &.{ '%', hex(c >> 4), hex(c & 0x0f) });
        i += 1;
    }
    std.debug.assert(i == s.len);
}

fn encode_keeping_escapes(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const escaped = s[i] == '%' and i + 2 < s.len and
            std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2]);
        if (escaped) {
            try out.appendSlice(a, s[i .. i + 3]);
            i += 3;
            continue;
        }
        try encode(a, out, s[i .. i + 1]);
        i += 1;
    }
    std.debug.assert(i == s.len);
}

fn path_var(vars: []const model.KeyValueEntry, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);
    for (vars) |p| {
        if (p.enabled and std.mem.eql(u8, p.key, name)) return p.value;
    }
    return null;
}

const FORM_CT = "application/x-www-form-urlencoded";

pub const OwnsCt = enum { none, form, multipart };

// Whether the body decides the Content-Type over the Headers tab: multipart (its boundary) and
// URL-encoded forms. The editor marks a Content-Type row it overrides with the same answer.
pub fn body_owns_content_type(req: model.Request) OwnsCt {
    if (req.protocol == .graphql) return if (has_uploads(req.graphql)) .multipart else .none;
    if (req.protocol != .http and req.protocol != .sse) return .none;
    return switch (req.body.kind) {
        .multipart => .multipart,
        .form => .form,
        else => .none,
    };
}

// A GraphQL mutation with a file to send: an enabled upload row that names its variable.
fn has_uploads(gql: model.GraphQL) bool {
    for (gql.uploads) |u| if (u.enabled and u.key.len > 0) return true;
    return false;
}

// Headers, auth and body, for build.
fn build_rest(
    sys: Sys,
    a: std.mem.Allocator,
    tctx: template.Ctx,
    req: model.Request,
    map: VarStore.Map,
    gate: file_gate.Gate,
    method: std.http.Method,
    url: []const u8,
) !BuiltRequest {
    std.debug.assert(gate.consent == null or gate.workspace_id.len > 0);
    var headers: std.ArrayList(Header) = .empty;
    var has_ct = false;
    const owns_ct = body_owns_content_type(req);
    for (req.headers) |h| {
        if (!h.enabled or h.key.len == 0) continue;
        const name = std.mem.trim(u8, try subst(a, tctx, h.key, map), " \t");
        if (name.len == 0) continue; // a key of spaces names no header
        // A value from a file (`cat token.txt`) often ends in a line break, which curl drops too.
        const value = std.mem.trimEnd(u8, try subst(a, tctx, h.value, map), "\r\n");
        if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            // A multipart body works only with the boundary Dover writes, and a URL-encoded one
            // only under its own type: a Content-Type left from another body kind is dropped.
            if (owns_ct == .multipart) continue;
            if (owns_ct == .form and !std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, value, " \t"), FORM_CT)) continue;
            has_ct = true;
        }
        try headers.append(a, .{ .name = name, .value = value });
    }

    switch (req.auth.kind) {
        .none, .inherit => {}, // inherit is resolved before this; left unresolved it sends nothing
        .bearer => {
            const tok = std.mem.trimEnd(u8, try subst(a, tctx, req.auth.bearer_token, map), "\r\n");
            try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{tok}) });
        },
        .basic => {
            const user = try subst(a, tctx, req.auth.basic_username, map);
            const pass = try subst(a, tctx, req.auth.basic_password, map);
            const raw = try std.fmt.allocPrint(a, "{s}:{s}", .{ user, pass });
            const enc = try a.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
            try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Basic {s}", .{std.base64.standard.Encoder.encode(enc, raw)}) });
        },
    }

    // GraphQL is a POST of the {query, variables, operationName} envelope, regardless of the stored
    // method/body. `{{var}}` resolves inside the query and variables.
    if (req.protocol == .graphql) {
        // A mutation with file uploads goes out as multipart/form-data (the GraphQL multipart request
        // spec); everything else is the plain JSON envelope.
        if (has_uploads(req.graphql)) {
            const mp = try graphql_multipart(sys, a, tctx, req.graphql, map, gate);
            if (!has_ct) try headers.append(a, .{ .name = "Content-Type", .value = mp.content_type });
            return .{ .method = .POST, .url = url, .headers = try headers.toOwnedSlice(a), .body = mp.body };
        }
        const gql_body = try graphql_envelope(a, tctx, req.graphql, map);
        if (!has_ct) try headers.append(a, .{ .name = "Content-Type", .value = "application/json" });
        return .{ .method = .POST, .url = url, .headers = try headers.toOwnedSlice(a), .body = gql_body };
    }

    var body: []const u8 = "";
    switch (req.body.kind) {
        .none => {},
        .json => {
            body = try subst(a, tctx, req.body.raw_text, map);
            if (!has_ct and body.len > 0) try headers.append(a, .{ .name = "Content-Type", .value = "application/json" });
        },
        .raw => {
            body = try subst(a, tctx, req.body.raw_text, map);
            if (!has_ct and body.len > 0) try headers.append(a, .{ .name = "Content-Type", .value = "text/plain" });
        },
        .form => {
            body = try form_encode(a, tctx, req.body.form_entries, map);
            if (!has_ct and body.len > 0) try headers.append(a, .{ .name = "Content-Type", .value = FORM_CT });
        },
        .multipart => {
            const mp = try multipart_encode(sys, a, tctx, req.body.form_entries, map, gate);
            body = mp.body;
            if (!has_ct) try headers.append(a, .{ .name = "Content-Type", .value = mp.content_type });
        },
    }

    return .{ .method = method, .url = url, .headers = try headers.toOwnedSlice(a), .body = body };
}

// The name of the first unresolved `{{var}}` left in an already-substituted string (an undefined
// variable stays literal), or null. Lets a caller explain a build failure by name instead of the
// opaque transport error a `{{...}}` host then triggers.
pub fn first_unresolved(s: []const u8) ?[]const u8 {
    const open = std.mem.indexOf(u8, s, "{{") orelse return null;
    const rest = s[open + 2 ..];
    const close = std.mem.indexOf(u8, rest, "}}") orelse return null;
    return std.mem.trim(u8, rest[0..close], " ");
}

// The first {{name}} no variable fills in the query rows that go out (the table's, and a query
// still in the URL), or null. The query goes out encoded, so a name left there would never show
// as one in the URL: a send asks for it by name instead, as for one in the base.
pub fn first_unresolved_query(sys: Sys, a: std.mem.Allocator, req: model.Request, map: VarStore.Map) !?[]const u8 {
    const n = try url_query.normalize(a, req.url, req.params);
    for (n.params) |r| {
        if (!url_query.sent(r)) continue;
        if (first_unresolved(try resolve_vars(sys, a, r.key, map))) |name| return name;
        if (first_unresolved(try resolve_vars(sys, a, r.value, map))) |name| return name;
    }
    return null;
}

// Resolve `{{var}}` / `{{$fn(...)}}` in a standalone string (not part of the wire body), for values
// the caller sends itself, e.g. the GraphQL subscription connection_init payload. Arena-owned.
pub fn resolve_vars(sys: Sys, a: std.mem.Allocator, text: []const u8, map: VarStore.Map) ![]const u8 {
    const tctx: template.Ctx = .{ .io = sys.io, .now_ms = @intCast(@divFloor(std.Io.Timestamp.now(sys.io, .real).nanoseconds, std.time.ns_per_ms)) };
    return subst(a, tctx, text, map);
}

// A gRPC call is not built into an HTTP request, so its `{{var}}`s are resolved here, the same way
// build() resolves them: the URL, each metadata key and value, the auth fields and the message.
// Everything else is the request as given.
pub fn resolve_grpc(sys: Sys, a: std.mem.Allocator, req: model.Request, map: VarStore.Map) !model.Request {
    std.debug.assert(req.protocol == .grpc);
    const tctx: template.Ctx = .{ .io = sys.io, .now_ms = @intCast(@divFloor(std.Io.Timestamp.now(sys.io, .real).nanoseconds, std.time.ns_per_ms)) };
    var out = req;
    out.url = try subst(a, tctx, req.url, map);
    const headers = try a.alloc(model.KeyValueEntry, req.headers.len);
    for (req.headers, headers) |h, *o| {
        o.* = h;
        o.key = std.mem.trim(u8, try subst(a, tctx, h.key, map), " \t");
        o.value = try subst(a, tctx, h.value, map);
    }
    out.headers = headers;
    out.auth.bearer_token = try subst(a, tctx, req.auth.bearer_token, map);
    out.auth.basic_username = try subst(a, tctx, req.auth.basic_username, map);
    out.auth.basic_password = try subst(a, tctx, req.auth.basic_password, map);
    out.grpc.message = try subst(a, tctx, req.grpc.message, map);
    return out;
}

// A GraphQL WebSocket subscription sends its credential inside the connection_init payload (not as a
// handshake header), so build `{"Authorization": "Bearer ..."}` from the request's auth, `{{var}}`
// resolved. Null when auth is none (nothing to send). The key is the common default; a server wanting
// a different shape uses the request's own connection_init override instead.
pub fn connection_init_auth(sys: Sys, a: std.mem.Allocator, auth: model.Auth, map: VarStore.Map) !?[]const u8 {
    const tctx: template.Ctx = .{ .io = sys.io, .now_ms = @intCast(@divFloor(std.Io.Timestamp.now(sys.io, .real).nanoseconds, std.time.ns_per_ms)) };
    const value = switch (auth.kind) {
        .none, .inherit => return null,
        .bearer => try std.fmt.allocPrint(a, "Bearer {s}", .{try subst(a, tctx, auth.bearer_token, map)}),
        .basic => blk: {
            const user = try subst(a, tctx, auth.basic_username, map);
            const pass = try subst(a, tctx, auth.basic_password, map);
            const raw = try std.fmt.allocPrint(a, "{s}:{s}", .{ user, pass });
            const enc = try a.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
            break :blk try std.fmt.allocPrint(a, "Basic {s}", .{std.base64.standard.Encoder.encode(enc, raw)});
        },
    };
    const val_json = try std.json.Stringify.valueAlloc(a, value, .{});
    return try std.fmt.allocPrint(a, "{{\"Authorization\":{s}}}", .{val_json});
}

// Assemble the GraphQL POST body: {"query": "...", "variables": {...}, "operationName": "..."}. The
// query and operationName are JSON-string-escaped; variables is the user's raw JSON (after `{{var}}`
// substitution), defaulting to {} when empty. operationName is omitted when unset.
fn graphql_envelope(a: std.mem.Allocator, tctx: template.Ctx, gql: model.GraphQL, map: VarStore.Map) ![]const u8 {
    const query = try subst(a, tctx, gql.query, map);
    const q_json = try std.json.Stringify.valueAlloc(a, query, .{});
    const vars_raw = std.mem.trim(u8, try subst(a, tctx, gql.variables, map), " \t\r\n");
    const vars = if (vars_raw.len > 0) vars_raw else "{}";
    // operationName: the user's pick, else the document's first named operation (so a multi-operation
    // document runs the right one without the server erroring). Empty for anonymous documents.
    const op_name = if (gql.operation_name.len > 0) try subst(a, tctx, gql.operation_name, map) else graphql.first_operation_name(query);
    if (op_name.len > 0) {
        const op_json = try std.json.Stringify.valueAlloc(a, op_name, .{});
        return std.fmt.allocPrint(a, "{{\"query\":{s},\"variables\":{s},\"operationName\":{s}}}", .{ q_json, vars, op_json });
    }
    return std.fmt.allocPrint(a, "{{\"query\":{s},\"variables\":{s}}}", .{ q_json, vars });
}

// The GraphQL multipart request spec: the operations envelope with each upload variable
// forced to null, a `map` linking each file part to its variable path, then the file parts.
fn graphql_multipart(sys: Sys, a: std.mem.Allocator, tctx: template.Ctx, gql: model.GraphQL, map: VarStore.Map, files: file_gate.Gate) !Multipart {
    var rnd: [12]u8 = undefined;
    sys.io.random(&rnd);
    const boundary = try std.fmt.allocPrint(a, "----DoverBoundary{s}", .{std.fmt.bytesToHex(rnd, .lower)});
    const operations = try graphql_operations(a, tctx, gql, map);
    const map_json = try upload_map(a, gql.uploads);

    var out: std.ArrayList(u8) = .empty;
    try app_fmt(a, &out, "--{s}\r\nContent-Disposition: form-data; name=\"operations\"\r\n\r\n{s}\r\n", .{ boundary, operations });
    try app_fmt(a, &out, "--{s}\r\nContent-Disposition: form-data; name=\"map\"\r\n\r\n{s}\r\n", .{ boundary, map_json });
    var idx: usize = 0;
    for (gql.uploads) |u| {
        if (!u.enabled or u.key.len == 0) continue;
        const path = try subst(a, tctx, u.value, map);
        const fname = std.fs.path.basename(path);
        try app_fmt(a, &out, "--{s}\r\nContent-Disposition: form-data; name=\"{d}\"; filename=\"{s}\"\r\n", .{ boundary, idx, fname });
        try app_fmt(a, &out, "Content-Type: {s}\r\n\r\n", .{mime_of(fname)});
        const bytes = try file_gate.read(sys.io, a, files, .send, path, .limited(UPLOAD_CAP));
        try out.appendSlice(a, bytes);
        try out.appendSlice(a, "\r\n");
        idx += 1;
    }
    try app_fmt(a, &out, "--{s}--\r\n", .{boundary});
    return .{
        .body = try out.toOwnedSlice(a),
        .content_type = try std.fmt.allocPrint(a, "multipart/form-data; boundary={s}", .{boundary}),
    };
}

// The operations envelope for a multipart upload: like graphql_envelope, but each upload variable is
// forced to null (the file rides in its own part).
fn graphql_operations(a: std.mem.Allocator, tctx: template.Ctx, gql: model.GraphQL, map: VarStore.Map) ![]const u8 {
    const query = try subst(a, tctx, gql.query, map);
    const q_json = try std.json.Stringify.valueAlloc(a, query, .{});
    const vars = try null_upload_vars(a, try subst(a, tctx, gql.variables, map), gql.uploads);
    const op_name = if (gql.operation_name.len > 0) try subst(a, tctx, gql.operation_name, map) else graphql.first_operation_name(query);
    if (op_name.len > 0) {
        const op_json = try std.json.Stringify.valueAlloc(a, op_name, .{});
        return std.fmt.allocPrint(a, "{{\"query\":{s},\"variables\":{s},\"operationName\":{s}}}", .{ q_json, vars, op_json });
    }
    return std.fmt.allocPrint(a, "{{\"query\":{s},\"variables\":{s}}}", .{ q_json, vars });
}

// The (already-substituted) variables JSON with each upload variable set to null. Best-effort: returns
// the input (or `{}`) unchanged if it isn't a JSON object.
fn null_upload_vars(a: std.mem.Allocator, vars_text: []const u8, uploads: []const model.KeyValueEntry) ![]const u8 {
    const trimmed = std.mem.trim(u8, vars_text, " \t\r\n");
    const text = if (trimmed.len > 0) trimmed else "{}";
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return text;
    if (parsed != .object) return text;
    for (uploads) |u| {
        if (!u.enabled or u.key.len == 0) continue;
        parsed.object.put(a, u.key, .null) catch return text;
    }
    return std.json.Stringify.valueAlloc(a, parsed, .{}) catch text;
}

// The `map` field: {"0":["variables.<var0>"], ...} pairing each file part index to its variable path
// (top-level variables only), in the same enabled-entry order the parts are written.
fn upload_map(a: std.mem.Allocator, uploads: []const model.KeyValueEntry) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    var idx: usize = 0;
    for (uploads) |u| {
        if (!u.enabled or u.key.len == 0) continue;
        const path = try std.fmt.allocPrint(a, "variables.{s}", .{u.key});
        const path_json = try std.json.Stringify.valueAlloc(a, path, .{});
        try app_fmt(a, &out, "{s}\"{d}\":[{s}]", .{ if (idx > 0) "," else "", idx, path_json });
        idx += 1;
    }
    try out.append(a, '}');
    return out.toOwnedSlice(a);
}

// Replace every `{{key}}` with its resolved value: a `$fn(...)` key runs a template function, else a
// variable lookup. An unknown key is left verbatim so it stays visible in the request rather than
// silently dropped. Always returns arena-owned bytes.
fn subst(a: std.mem.Allocator, tctx: template.Ctx, text: []const u8, map: VarStore.Map) ![]const u8 {
    if (std.mem.indexOf(u8, text, "{{") == null) return a.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (i + 1 < text.len and text[i] == '{' and text[i + 1] == '{') {
            if (std.mem.indexOfPos(u8, text, i + 2, "}}")) |close| {
                const key = std.mem.trim(u8, text[i + 2 .. close], " \t");
                const resolved: ?[]const u8 = if (key.len > 0 and key[0] == '$')
                    template.token(a, tctx, key)
                else if (map.get(key)) |r| r.value else null;
                try out.appendSlice(a, resolved orelse text[i .. close + 2]);
                i = close + 2;
                continue;
            }
        }
        try out.append(a, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

fn with_query(a: std.mem.Allocator, tctx: template.Ctx, base: []const u8, params: []const model.KeyValueEntry, map: VarStore.Map) ![]const u8 {
    var any = false;
    for (params) |p| {
        if (p.enabled and p.key.len > 0) any = true;
    }
    if (!any) return base;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, base);
    var first = std.mem.indexOfScalar(u8, base, '?') == null;
    for (params) |p| {
        if (!p.enabled or p.key.len == 0) continue;
        try out.append(a, if (first) '?' else '&');
        first = false;
        try subst_query(a, tctx, &out, p.key, map);
        try out.append(a, '=');
        try subst_query(a, tctx, &out, p.value, map);
    }
    return out.toOwnedSlice(a);
}

fn form_encode(a: std.mem.Allocator, tctx: template.Ctx, entries: []const model.KeyValueEntry, map: VarStore.Map) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    for (entries) |e| {
        if (!e.enabled or e.key.len == 0) continue;
        if (!first) try out.append(a, '&');
        first = false;
        try encode(a, &out, try subst(a, tctx, e.key, map));
        try out.append(a, '=');
        try encode(a, &out, try subst(a, tctx, e.value, map));
    }
    return out.toOwnedSlice(a);
}

const Multipart = struct { body: []const u8, content_type: []const u8 };

// Encode enabled entries as multipart/form-data. A file entry (`e.file`) reads its path into a
// file part with a guessed Content-Type; a text entry becomes a plain field. The boundary is
// random per build (so it never collides with content). Files are read whole into the arena.
fn multipart_encode(sys: Sys, a: std.mem.Allocator, tctx: template.Ctx, entries: []const model.KeyValueEntry, map: VarStore.Map, files: file_gate.Gate) !Multipart {
    var rnd: [12]u8 = undefined;
    sys.io.random(&rnd);
    const boundary = try std.fmt.allocPrint(a, "----DoverBoundary{s}", .{std.fmt.bytesToHex(rnd, .lower)});

    var out: std.ArrayList(u8) = .empty;
    for (entries) |e| {
        if (!e.enabled or e.key.len == 0) continue;
        const name = try subst(a, tctx, e.key, map);
        try app_fmt(a, &out, "--{s}\r\n", .{boundary});
        if (e.file) {
            const path = try subst(a, tctx, e.value, map);
            const fname = std.fs.path.basename(path);
            try app_fmt(a, &out, "Content-Disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\n", .{ name, fname });
            try app_fmt(a, &out, "Content-Type: {s}\r\n\r\n", .{mime_of(fname)});
            const bytes = try file_gate.read(sys.io, a, files, .send, path, .limited(UPLOAD_CAP));
            try out.appendSlice(a, bytes);
        } else {
            try app_fmt(a, &out, "Content-Disposition: form-data; name=\"{s}\"\r\n\r\n", .{name});
            try out.appendSlice(a, try subst(a, tctx, e.value, map));
        }
        try out.appendSlice(a, "\r\n");
    }
    try app_fmt(a, &out, "--{s}--\r\n", .{boundary});
    return .{
        .body = try out.toOwnedSlice(a),
        .content_type = try std.fmt.allocPrint(a, "multipart/form-data; boundary={s}", .{boundary}),
    };
}

fn app_fmt(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    try out.appendSlice(a, try std.fmt.allocPrint(a, fmt, args));
}

fn mime_of(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "application/octet-stream";
    const ext = name[dot + 1 ..];
    const table = [_]struct { e: []const u8, m: []const u8 }{
        .{ .e = "png", .m = "image/png" },       .{ .e = "jpg", .m = "image/jpeg" },        .{ .e = "jpeg", .m = "image/jpeg" },
        .{ .e = "gif", .m = "image/gif" },       .{ .e = "webp", .m = "image/webp" },       .{ .e = "svg", .m = "image/svg+xml" },
        .{ .e = "pdf", .m = "application/pdf" }, .{ .e = "json", .m = "application/json" }, .{ .e = "txt", .m = "text/plain" },
        .{ .e = "csv", .m = "text/csv" },        .{ .e = "html", .m = "text/html" },        .{ .e = "xml", .m = "application/xml" },
        .{ .e = "zip", .m = "application/zip" }, .{ .e = "mp4", .m = "video/mp4" },
    };
    for (table) |row| if (std.ascii.eqlIgnoreCase(ext, row.e)) return row.m;
    return "application/octet-stream";
}

// Percent-encode a query/form component (RFC 3986 unreserved set stays literal).
fn encode(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else {
            try out.appendSlice(a, &.{ '%', hex(c >> 4), hex(c & 0x0f) });
        }
    }
}

fn hex(n: u8) u8 {
    return if (n < 10) '0' + n else 'A' + (n - 10);
}

const testing = std.testing;

fn test_sys() Sys {
    return .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
}

fn hval(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

test "build: multipart text field + file part with a random boundary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // a real file to upload
    var dbuf: [96]u8 = undefined;
    const dir = @import("../../store/test_dir.zig").path(std.Io.Threaded.global_single_threaded.io(), "dover-mp", &dbuf);
    try std.Io.Dir.cwd().createDirPath(test_sys().io, dir);
    defer std.Io.Dir.cwd().deleteTree(test_sys().io, dir) catch {};
    var pbuf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/hi.txt", .{dir});
    try std.Io.Dir.cwd().writeFile(test_sys().io, .{ .sub_path = path, .data = "FILEDATA" });

    const req: model.Request = .{ .id = "", .name = "", .method = .POST, .url = "https://h/upload", .body = .{
        .kind = .multipart,
        .form_entries = &.{
            .{ .id = "1", .key = "field", .value = "hello" },
            .{ .id = "2", .key = "doc", .value = path, .file = true },
        },
    } };
    const b = try build(test_sys(), a, req, .{}, .{});
    const ct = hval(b.headers, "Content-Type").?;
    try testing.expect(std.mem.startsWith(u8, ct, "multipart/form-data; boundary=----DoverBoundary"));
    const boundary = ct["multipart/form-data; boundary=".len..];
    // structure: text field, then file part with filename + content-type, then the file bytes
    try testing.expect(std.mem.indexOf(u8, b.body, "Content-Disposition: form-data; name=\"field\"\r\n\r\nhello") != null);
    try testing.expect(std.mem.indexOf(u8, b.body, "name=\"doc\"; filename=\"hi.txt\"") != null);
    try testing.expect(std.mem.indexOf(u8, b.body, "Content-Type: text/plain") != null);
    try testing.expect(std.mem.indexOf(u8, b.body, "FILEDATA") != null);
    try testing.expect(std.mem.endsWith(u8, b.body, try std.fmt.allocPrint(a, "--{s}--\r\n", .{boundary})));
}

test "build: query encoding + disabled skip, {{var}} resolve/literal, bearer, json" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: VarStore.Map = .{};
    try map.put(a, "TOKEN", .{ .value = "abc123", .secret = false });
    const req: model.Request = .{
        .id = "",
        .name = "",
        .method = .POST,
        .url = "https://{{HOST}}/api", // HOST undefined: left literal
        .params = &.{
            .{ .id = "1", .key = "q", .value = "a b", .enabled = true },
            .{ .id = "2", .key = "off", .value = "x", .enabled = false },
        },
        .headers = &.{.{ .id = "h", .key = "X-Test", .value = "{{TOKEN}}", .enabled = true }},
        .body = .{ .kind = .json, .raw_text = "{\"n\":1}" },
        .auth = .{ .kind = .bearer, .bearer_token = "{{TOKEN}}" },
    };
    const b = try build(test_sys(), a, req, map, .{});
    try testing.expectEqual(std.http.Method.POST, b.method);
    try testing.expectEqualStrings("https://{{HOST}}/api?q=a%20b", b.url);
    try testing.expectEqualStrings("abc123", hval(b.headers, "X-Test").?); // {{TOKEN}} resolved
    try testing.expectEqualStrings("Bearer abc123", hval(b.headers, "Authorization").?);
    try testing.expectEqualStrings("application/json", hval(b.headers, "Content-Type").?);
    try testing.expectEqualStrings("{\"n\":1}", b.body);
}

test "build: the table is the query: escapes kept, one pair sent once, no fragment on the wire" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: VarStore.Map = .{};
    try map.put(a, "V", .{ .value = "x&y=z#w?", .secret = false });
    try map.put(a, "BASE", .{ .value = "http://h/p?k=1#top", .secret = false });
    try map.put(a, "TOK", .{ .value = "ab+c/==", .secret = false });
    try map.put(a, "SEC", .{ .value = "a%2Fb", .secret = true });
    const Case = struct { url: []const u8, params: []const model.KeyValueEntry, want: []const u8 };
    const cases = [_]Case{
        // A %XX typed in a value goes out as it is; a lone "%" is encoded.
        .{ .url = "https://h/p", .params = &.{
            .{ .id = "1", .key = "a", .value = "a%20b" },
            .{ .id = "2", .key = "pct", .value = "100%" },
        }, .want = "https://h/p?a=a%20b&pct=100%25" },
        // A variable's value is data: encoded whole, "?" "+" and "%" with it.
        .{ .url = "https://h/p", .params = &.{.{ .id = "1", .key = "v", .value = "{{V}}" }}, .want = "https://h/p?v=x%26y%3Dz%23w%3F" },
        .{ .url = "https://h/p", .params = &.{.{ .id = "1", .key = "t", .value = "Bearer.{{TOK}}" }}, .want = "https://h/p?t=Bearer.ab%2Bc%2F%3D%3D" },
        .{ .url = "https://h/p", .params = &.{.{ .id = "1", .key = "s", .value = "{{SEC}}" }}, .want = "https://h/p?s=a%252Fb" },
        // Typed "+" goes out as typed, as Postman and curl send it; an unknown variable as text.
        .{ .url = "https://h/p", .params = &.{.{ .id = "1", .key = "q", .value = "hello+world" }}, .want = "https://h/p?q=hello+world" },
        .{ .url = "https://h/p", .params = &.{.{ .id = "1", .key = "u", .value = "{{NOPE}}" }}, .want = "https://h/p?u=%7B%7BNOPE%7D%7D" },
        // A "?" a variable brings into the base is followed by "&"; its fragment is dropped.
        .{ .url = "{{BASE}}", .params = &.{.{ .id = "1", .key = "a", .value = "1" }}, .want = "http://h/p?k=1&a=1" },
        // A URL with only a fragment: the rows go before it, and it stays off the wire.
        .{ .url = "https://h/p#frag", .params = &.{.{ .id = "1", .key = "a", .value = "1" }}, .want = "https://h/p?a=1" },
        // An import with the same pair in the URL and the table sends it once.
        .{ .url = "https://h/p?a=1&b=2", .params = &.{.{ .id = "1", .key = "a", .value = "1" }}, .want = "https://h/p?a=1&b=2" },
        // A pasted URL goes out as pasted.
        .{ .url = "https://h/cb?next=http://x/y%3Fz&f=a,b;c", .params = &.{}, .want = "https://h/cb?next=http://x/y%3Fz&f=a,b;c" },
    };
    for (cases) |c| {
        const req: model.Request = .{ .id = "", .name = "", .method = .GET, .url = c.url, .params = c.params };
        const b = try build(test_sys(), a, req, map, .{});
        try testing.expectEqualStrings(c.want, b.url);
    }
}

test "first_unresolved_query names an unknown variable in a row that goes out, wherever it was typed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: VarStore.Map = .{};
    try map.put(a, "KNOWN", .{ .value = "1", .secret = false });
    const ok: model.Request = .{
        .id = "",
        .name = "",
        .method = .GET,
        .url = "https://h/p?a={{KNOWN}}",
        .params = &.{
            .{ .id = "1", .key = "off", .value = "{{GONE}}", .enabled = false }, // not sent: not asked
        },
    };
    try testing.expectEqual(@as(?[]const u8, null), try first_unresolved_query(test_sys(), a, ok, map));
    const in_table: model.Request = .{ .id = "", .name = "", .method = .GET, .url = "https://h/p", .params = &.{
        .{ .id = "1", .key = "q", .value = "x{{ MISSING }}" },
    } };
    try testing.expectEqualStrings("MISSING", (try first_unresolved_query(test_sys(), a, in_table, map)).?);
    const in_url: model.Request = .{ .id = "", .name = "", .method = .GET, .url = "https://h/p?{{KEYVAR}}=1" };
    try testing.expectEqualStrings("KEYVAR", (try first_unresolved_query(test_sys(), a, in_url, map)).?);
}

test "resolve_grpc: {{var}} in the URL, metadata, auth and message, an unknown one left as typed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: VarStore.Map = .{};
    try map.put(a, "host", .{ .value = "127.0.0.1:50051", .secret = false });
    try map.put(a, "token", .{ .value = "s3cret", .secret = true });
    try map.put(a, "who", .{ .value = "Ada", .secret = false });
    try map.put(a, "tenant", .{ .value = "acme", .secret = false });
    const req: model.Request = .{
        .id = "",
        .name = "",
        .protocol = .grpc,
        .method = .POST,
        .url = "grpc://{{host}}",
        .headers = &.{
            .{ .id = "1", .key = "x-tenant", .value = "{{tenant}}", .enabled = true },
            .{ .id = "2", .key = "x-{{tenant}}-id", .value = "7", .enabled = true },
            .{ .id = "3", .key = "x-left", .value = "{{nope}}", .enabled = true },
        },
        .auth = .{ .kind = .bearer, .bearer_token = "{{token}}", .basic_username = "{{who}}" },
        .grpc = .{ .message = "{\"name\": \"{{who}}\"}" },
    };
    const r = try resolve_grpc(test_sys(), a, req, map);
    try testing.expectEqualStrings("grpc://127.0.0.1:50051", r.url);
    try testing.expectEqualStrings("acme", r.headers[0].value);
    try testing.expectEqualStrings("x-acme-id", r.headers[1].key);
    try testing.expectEqualStrings("{{nope}}", r.headers[2].value);
    try testing.expect(r.headers[0].enabled);
    try testing.expectEqualStrings("s3cret", r.auth.bearer_token);
    try testing.expectEqualStrings("Ada", r.auth.basic_username);
    try testing.expectEqualStrings("{\"name\": \"Ada\"}", r.grpc.message);
    try testing.expectEqualStrings("grpc://{{host}}", req.url); // the stored request is left as it was
}

test "build: graphql envelope is a POST of {query, variables} with {{var}} resolved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: VarStore.Map = .{};
    try map.put(a, "ID", .{ .value = "42", .secret = false });
    const req: model.Request = .{
        .id = "",
        .name = "",
        .protocol = .graphql,
        .method = .GET, // overridden to POST
        .url = "https://api/graphql",
        .graphql = .{ .query = "{ user(id: {{ID}}) { name } }", .variables = "{ \"x\": 1 }" },
    };
    const b = try build(test_sys(), a, req, map, .{});
    try testing.expectEqual(std.http.Method.POST, b.method);
    try testing.expectEqualStrings("application/json", hval(b.headers, "Content-Type").?);
    try testing.expectEqualStrings("{\"query\":\"{ user(id: 42) { name } }\",\"variables\":{ \"x\": 1 }}", b.body);
}

test "build: graphql escapes newlines, defaults empty variables to {}, includes operationName" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req: model.Request = .{
        .id = "",
        .name = "",
        .protocol = .graphql,
        .method = .POST,
        .url = "https://api/graphql",
        .graphql = .{ .query = "query Q {\n  ok\n}", .variables = "   ", .operation_name = "Q" },
    };
    const b = try build(test_sys(), a, req, .{}, .{});
    try testing.expectEqualStrings("{\"query\":\"query Q {\\n  ok\\n}\",\"variables\":{},\"operationName\":\"Q\"}", b.body);
}

test "null_upload_vars forces upload variables to null, keeping the rest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const uploads = [_]model.KeyValueEntry{
        .{ .id = "1", .key = "file", .value = "/tmp/a.png", .file = true },
        .{ .id = "2", .key = "off", .value = "/tmp/b.png", .file = true, .enabled = false }, // disabled: ignored
    };
    const out = try null_upload_vars(a, "{\"name\":\"x\",\"file\":\"placeholder\"}", &uploads);
    try testing.expect(std.mem.indexOf(u8, out, "\"file\":null") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"x\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "placeholder") == null);
    // Empty variables become an object holding just the (null) upload variable.
    try testing.expectEqualStrings("{\"file\":null}", try null_upload_vars(a, "", &uploads));
}

test "upload_map pairs each enabled file part with its variable path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const uploads = [_]model.KeyValueEntry{
        .{ .id = "1", .key = "avatar", .value = "/tmp/a.png", .file = true },
        .{ .id = "2", .key = "skip", .value = "/tmp/x.png", .file = true, .enabled = false },
        .{ .id = "3", .key = "doc", .value = "/tmp/d.pdf", .file = true },
    };
    try testing.expectEqualStrings("{\"0\":[\"variables.avatar\"],\"1\":[\"variables.doc\"]}", try upload_map(a, &uploads));
    try testing.expectEqualStrings("{}", try upload_map(a, &.{}));
}

test "build: basic auth is base64(user:pass)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req: model.Request = .{
        .id = "",
        .name = "",
        .method = .GET,
        .url = "http://x/",
        .auth = .{ .kind = .basic, .basic_username = "aladdin", .basic_password = "opensesame" },
    };
    const b = try build(test_sys(), a, req, .{}, .{});
    try testing.expectEqualStrings("Basic YWxhZGRpbjpvcGVuc2VzYW1l", hval(b.headers, "Authorization").?);
}

test "build: form body is url-encoded with a form content type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req: model.Request = .{
        .id = "",
        .name = "",
        .method = .POST,
        .url = "http://x/",
        .body = .{ .kind = .form, .form_entries = &.{
            .{ .id = "1", .key = "a", .value = "1", .enabled = true },
            .{ .id = "2", .key = "msg", .value = "hi there", .enabled = true },
        } },
    };
    const b = try build(test_sys(), a, req, .{}, .{});
    try testing.expectEqualStrings("a=1&msg=hi%20there", b.body);
    try testing.expectEqualStrings("application/x-www-form-urlencoded", hval(b.headers, "Content-Type").?);
}

test "build: a Content-Type left from another body kind gives way to multipart and form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json_ct = [_]model.KeyValueEntry{.{ .id = "h", .key = "content-type", .value = "application/json" }};
    const entries = [_]model.KeyValueEntry{.{ .id = "1", .key = "a", .value = "1" }};
    var req: model.Request = .{ .id = "", .name = "", .method = .POST, .url = "http://x/", .headers = &json_ct, .body = .{ .kind = .multipart, .form_entries = &entries } };
    var b = try build(test_sys(), a, req, .{}, .{});
    var n: usize = 0;
    for (b.headers) |h| n += @intFromBool(std.ascii.eqlIgnoreCase(h.name, "content-type"));
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expect(std.mem.startsWith(u8, hval(b.headers, "Content-Type").?, "multipart/form-data; boundary="));

    req.body.kind = .form;
    b = try build(test_sys(), a, req, .{}, .{});
    try testing.expectEqualStrings("application/x-www-form-urlencoded", hval(b.headers, "Content-Type").?);

    // A form type the person wrote with a charset stays theirs.
    const form_ct = [_]model.KeyValueEntry{.{ .id = "h", .key = "Content-Type", .value = "application/x-www-form-urlencoded; charset=utf-8" }};
    req.headers = &form_ct;
    b = try build(test_sys(), a, req, .{}, .{});
    try testing.expectEqualStrings("application/x-www-form-urlencoded; charset=utf-8", hval(b.headers, "Content-Type").?);

    // A GraphQL request whose only upload row is off is the plain JSON envelope, header kept.
    const off = [_]model.KeyValueEntry{.{ .id = "u", .key = "file", .value = "/x", .enabled = false, .file = true }};
    var gq: model.Request = .{ .id = "", .name = "", .method = .POST, .url = "http://x/", .protocol = .graphql, .headers = &json_ct };
    gq.graphql.query = "mutation { a }";
    gq.graphql.uploads = &off;
    try testing.expectEqual(OwnsCt.none, body_owns_content_type(gq));
    b = try build(test_sys(), a, gq, .{}, .{});
    try testing.expectEqualStrings("application/json", hval(b.headers, "content-type").?);

    // A JSON body keeps whatever Content-Type the person set.
    const api_ct = [_]model.KeyValueEntry{.{ .id = "h", .key = "Content-Type", .value = "application/vnd.api+json" }};
    req.headers = &api_ct;
    req.body = .{ .kind = .json, .raw_text = "{}" };
    b = try build(test_sys(), a, req, .{}, .{});
    try testing.expectEqualStrings("application/vnd.api+json", hval(b.headers, "Content-Type").?);
}

test "build: {{$fn}} template tokens resolve, unknown left literal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req: model.Request = .{
        .id = "",
        .name = "",
        .method = .GET,
        .url = "https://x/{{$base64Encode(hello)}}/{{$nope}}", // known resolves, unknown stays literal
        .headers = &.{.{ .id = "h", .key = "X-Id", .value = "{{$uuid}}", .enabled = true }},
    };
    const b = try build(test_sys(), a, req, .{}, .{});
    try testing.expectEqualStrings("https://x/aGVsbG8=/{{$nope}}", b.url);
    try testing.expectEqual(@as(usize, 36), hval(b.headers, "X-Id").?.len); // a generated uuid, not the token
}

test "build: path variables fill their :name segments, the port and the query untouched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    const sys: Sys = .{ .gpa = a, .io = io, .env = std.process.Environ.empty };
    var map: VarStore.Map = .empty;
    try map.put(a, "BASE", .{ .value = "http://localhost:3000", .secret = false });
    try map.put(a, "ORDER", .{ .value = "ord_10482", .secret = false });
    const req: model.Request = .{
        .id = "r",
        .name = "r",
        .method = .GET,
        .url = "{{BASE}}/v1/orders/:id/lines/:line:refund?at=:id",
        .path_variables = &.{
            .{ .id = "a", .key = "id", .value = "{{ORDER}}" },
            .{ .id = "b", .key = "line", .value = "a/b c" },
            .{ .id = "c", .key = "refund", .value = "x", .enabled = false },
        },
    };
    const url = try final_url(sys, a, req, map);
    // {{var}} resolved inside the value, a value encoded as one segment, a disabled variable and
    // a name without one left as written, and nothing past the path changed.
    const want = "http://localhost:3000/v1/orders/ord_10482/lines/a%2Fb%20c:refund?at=:id";
    try testing.expectEqualStrings(want, url);
    // A URL in the query is not the scheme: the path still starts at the first `/`.
    const nested: model.Request = .{
        .id = "r",
        .name = "r",
        .method = .GET,
        .url = "localhost:3000/a/:id?next=http://x/y",
        .path_variables = &.{.{ .id = "a", .key = "id", .value = "7" }},
    };
    const nested_url = try final_url(sys, a, nested, map);
    try testing.expectEqualStrings("localhost:3000/a/7?next=http://x/y", nested_url);
    // A valid escape the user typed is kept; a lone `%` and the rest are encoded.
    const escaped: model.Request = .{
        .id = "r",
        .name = "r",
        .method = .GET,
        .url = "https://api/f/:p",
        .path_variables = &.{.{ .id = "a", .key = "p", .value = "a%2Fb c%zz%" }},
    };
    const kept = try final_url(sys, a, escaped, map);
    try testing.expectEqualStrings("https://api/f/a%2Fb%20c%25zz%25", kept);
    const bare: model.Request = .{
        .id = "r",
        .name = "r",
        .method = .GET,
        .url = "https://api/items:batchGet",
    };
    try testing.expectEqualStrings("https://api/items:batchGet", try final_url(sys, a, bare, map));
}

test "build: a header or token value ending in a line break goes without it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: VarStore.Map = .{};
    try map.put(a, "tok", .{ .value = "abc\n", .secret = false });
    const req: model.Request = .{
        .id = "",
        .name = "",
        .method = .GET,
        .url = "https://a.test",
        .headers = &.{.{ .id = "h", .key = "X-Key", .value = "{{tok}}" }},
        .auth = .{ .kind = .bearer, .bearer_token = "{{tok}}\r\n" },
    };
    const b = try build(test_sys(), a, req, map, .{});
    try testing.expectEqualStrings("abc", hval(b.headers, "X-Key").?);
    try testing.expectEqualStrings("Bearer abc", hval(b.headers, "Authorization").?);
}
