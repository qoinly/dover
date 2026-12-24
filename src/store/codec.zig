const std = @import("std");
const model = @import("../model/root.zig");
const url_query = @import("../model/url_query.zig");
const ast = @import("toml/ast.zig");
const reader = @import("toml/reader.zig");
const Writer = @import("toml/writer.zig").Writer;

// Encode and decode between the model structs and the TOML subset. Explicit rather than
// reflective, so the code reads as the file format, in canonical order with defaults omitted.
// `seq` is a storage concern the Store owns, not a model field. Missing keys decode to model
// defaults, except a request's auth (see encode_auth); unknown keys and sections are ignored.
// Containers emit only id/name/seq and their own auth, since their children live in separate
// files; a Request inlines its whole subtree.

pub const SCHEMA_VERSION: i64 = 1;

pub fn encode_workspace(w: *Writer, ws: model.Workspace) !void {
    try w.string("id", ws.id);
    try w.string("name", ws.name);
    try w.int("schema_version", SCHEMA_VERSION);
}

pub fn encode_collection(w: *Writer, c: model.Collection, seq: u32) !void {
    try w.string("id", c.id);
    try w.string("name", c.name);
    try w.int("seq", seq);
    try encode_auth(w, c.auth, .inherit);
}

pub fn encode_folder(w: *Writer, f: model.Folder, seq: u32) !void {
    try w.string("id", f.id);
    try w.string("name", f.name);
    try w.int("seq", seq);
    try encode_auth(w, f.auth, .inherit);
}

pub fn encode_request(w: *Writer, r: model.Request, seq: u32) !void {
    try w.string("id", r.id);
    try w.string("name", r.name);
    try w.int("seq", seq);
    if (r.protocol != .http) try w.string("protocol", @tagName(r.protocol));
    try w.string("method", @tagName(r.method));
    try w.string("url", r.url);

    for (r.params) |kv| {
        try w.array("params");
        try encode_kv(w, kv);
    }
    for (r.path_variables) |kv| {
        try w.array("path_variables");
        try encode_kv(w, kv);
    }
    for (r.headers) |kv| {
        try w.array("headers");
        try encode_kv(w, kv);
    }

    if (!body_is_default(r.body)) {
        try w.table("body");
        try w.string("kind", @tagName(r.body.kind));
        if (r.body.raw_text.len > 0) try w.string("raw_text", r.body.raw_text);
        for (r.body.form_entries) |kv| {
            try w.array("body.form_entries");
            try encode_kv(w, kv);
        }
    }

    try encode_auth(w, r.auth, .none);

    if (!script_is_default(r.script)) {
        try w.table("script");
        if (r.script.pre_request.len > 0) try w.string("pre_request", r.script.pre_request);
        if (r.script.post_response.len > 0) try w.string("post_response", r.script.post_response);
        if (r.script.on_message.len > 0) try w.string("on_message", r.script.on_message);
    }

    if (r.protocol == .grpc) {
        try w.table("grpc");
        if (r.grpc.proto_path.len > 0) try w.string("proto_path", r.grpc.proto_path);
        if (r.grpc.service.len > 0) try w.string("service", r.grpc.service);
        if (r.grpc.method.len > 0) try w.string("method", r.grpc.method);
        if (r.grpc.message.len > 0) try w.string("message", r.grpc.message);
        if (r.grpc.client_streaming) try w.boolean("client_streaming", true);
        if (r.grpc.server_streaming) try w.boolean("server_streaming", true);
    }

    if (r.protocol == .graphql) {
        try w.table("graphql");
        if (r.graphql.query.len > 0) try w.string("query", r.graphql.query);
        if (r.graphql.variables.len > 0) try w.string("variables", r.graphql.variables);
        if (r.graphql.operation_name.len > 0) try w.string("operation_name", r.graphql.operation_name);
        if (r.graphql.sub_transport != .graphql_transport_ws) try w.string("sub_transport", @tagName(r.graphql.sub_transport));
        if (r.graphql.connection_init.len > 0) try w.string("connection_init", r.graphql.connection_init);
        for (r.graphql.uploads) |kv| {
            try w.array("graphql.uploads");
            try encode_kv(w, kv);
        }
    }

    for (r.assertions) |a| {
        try w.array("assert");
        try encode_assert(w, a);
    }

    for (r.examples) |ex| {
        try w.array("examples");
        try encode_example(w, ex);
    }
}

fn encode_kv(w: *Writer, kv: model.KeyValueEntry) !void {
    try w.string("id", kv.id);
    try w.string("key", kv.key);
    try w.string("value", kv.value);
    if (!kv.enabled) try w.boolean("enabled", false); // default true
    if (kv.file) try w.boolean("file", true); // default false; multipart file part
}

fn encode_assert(w: *Writer, a: model.Assert) !void {
    try w.string("id", a.id);
    try w.string("expr", a.expr);
    try w.string("op", a.op);
    if (a.value.len > 0) try w.string("value", a.value);
    if (!a.enabled) try w.boolean("enabled", false); // default true
}

fn encode_example(w: *Writer, ex: model.SavedResponse) !void {
    try w.string("id", ex.id);
    try w.string("name", ex.name);
    try w.int("status", ex.status);
    try w.string("status_text", ex.status_text);
    if (ex.is_default) try w.boolean("is_default", true); // default false
    if (ex.content_type.len > 0) try w.string("content_type", ex.content_type);
    if (ex.duration_ms != 0) try w.int("duration_ms", ex.duration_ms);
    if (ex.captured_at != 0) try w.int("captured_at", ex.captured_at);
    if (ex.headers.len > 0) try w.string("headers_json", try encode_headers_json(w.gpa, ex.headers));
    if (ex.body.len > 0) try w.string("body", ex.body);
}

// Example response headers as a compact JSON string, so each `[[examples]]` stays one table: the
// reader has no array-of-tables nested under an array element. Matches Dover Legacy's headers_json.
fn encode_headers_json(a: std.mem.Allocator, headers: []const model.ResponseRecord.Header) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(a, '[');
    for (headers, 0..) |h, i| {
        if (i > 0) try buf.append(a, ',');
        try buf.appendSlice(a, "{\"key\":");
        try json_str(a, &buf, h.key);
        try buf.appendSlice(a, ",\"value\":");
        try json_str(a, &buf, h.value);
        try buf.append(a, '}');
    }
    try buf.append(a, ']');
    return buf.toOwnedSlice(a);
}

fn json_str(a: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    try buf.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try buf.appendSlice(a, "\\\""),
        '\\' => try buf.appendSlice(a, "\\\\"),
        '\n' => try buf.appendSlice(a, "\\n"),
        '\r' => try buf.appendSlice(a, "\\r"),
        '\t' => try buf.appendSlice(a, "\\t"),
        else => try buf.append(a, c),
    };
    try buf.append(a, '"');
}

fn decode_headers_json(a: std.mem.Allocator, s: []const u8) []const model.ResponseRecord.Header {
    if (s.len == 0) return &.{};
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, s, .{}) catch return &.{};
    const items = switch (val) {
        .array => |arr| arr.items,
        else => return &.{},
    };
    var out: std.ArrayList(model.ResponseRecord.Header) = .empty;
    for (items) |item| {
        const o = switch (item) {
            .object => |o| o,
            else => continue,
        };
        out.append(a, .{ .key = json_field(o, "key"), .value = json_field(o, "value") }) catch break;
    }
    return out.toOwnedSlice(a) catch &.{};
}

fn json_field(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

fn body_is_default(b: model.Body) bool {
    return b.kind == .none and b.raw_text.len == 0 and b.form_entries.len == 0;
}
fn auth_is_default(a: model.Auth, missing: model.Auth.Kind) bool {
    return a.kind == missing and a.bearer_token.len == 0 and a.basic_username.len == 0 and a.basic_password.len == 0;
}

// `missing` is what no [auth] table reads as. For a request it is none, as every file written
// before inherit existed meant, so a request that inherits says so. For a collection or folder
// it is inherit: no table there passes on what is above, which sends nothing new.
fn encode_auth(w: *Writer, a: model.Auth, missing: model.Auth.Kind) !void {
    if (auth_is_default(a, missing)) return;
    try w.table("auth");
    try w.string("kind", @tagName(a.kind));
    if (a.bearer_token.len > 0) try w.string("bearer_token", a.bearer_token);
    if (a.basic_username.len > 0) try w.string("basic_username", a.basic_username);
    if (a.basic_password.len > 0) try w.string("basic_password", a.basic_password);
}

fn find_auth(doc: ast.Doc) model.Auth {
    for (doc.sections) |sec| if (eql(sec.path, "auth")) return decode_auth(sec.table);
    return .{ .kind = .inherit };
}
fn script_is_default(s: model.Script) bool {
    return s.pre_request.len == 0 and s.post_response.len == 0 and s.on_message.len == 0;
}

// The ordering key stored with each entity, outside the model.
pub fn read_seq(doc: ast.Doc) u32 {
    return clamp_u32(doc.root.get_int("seq") orelse 0);
}

pub fn decode_workspace(doc: ast.Doc) error{UnsupportedSchema}!model.Workspace {
    // A newer schema must not be half-read and rewritten, dropping its fields. A file without
    // the field reads as the current schema.
    const ver = doc.root.get_int("schema_version") orelse SCHEMA_VERSION;
    if (ver > SCHEMA_VERSION) return error.UnsupportedSchema;
    return .{
        .id = doc.root.get_string("id") orelse "",
        .name = doc.root.get_string("name") orelse "",
        // collections are filled by the directory walker
    };
}

test "a future schema version is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try reader.parse(arena.allocator(), "schema_version = 99\nid = \"w\"\nname = \"n\"\n");
    try std.testing.expectError(error.UnsupportedSchema, decode_workspace(doc));
}

pub fn decode_collection(doc: ast.Doc) model.Collection {
    return .{
        .id = doc.root.get_string("id") orelse "",
        .name = doc.root.get_string("name") orelse "",
        .auth = find_auth(doc),
    };
}

pub fn decode_folder(doc: ast.Doc) model.Folder {
    return .{
        .id = doc.root.get_string("id") orelse "",
        .name = doc.root.get_string("name") orelse "",
        .auth = find_auth(doc),
    };
}

pub fn decode_request(arena: std.mem.Allocator, doc: ast.Doc) !model.Request {
    var params: std.ArrayList(model.KeyValueEntry) = .empty;
    var path_vars: std.ArrayList(model.KeyValueEntry) = .empty;
    var headers: std.ArrayList(model.KeyValueEntry) = .empty;
    var form_entries: std.ArrayList(model.KeyValueEntry) = .empty;
    var gql_uploads: std.ArrayList(model.KeyValueEntry) = .empty;
    var examples: std.ArrayList(model.SavedResponse) = .empty;
    var assertions: std.ArrayList(model.Assert) = .empty;
    var body = model.Body{};
    var auth = model.Auth{ .kind = .none }; // no [auth] table: see encode_auth
    var script = model.Script{};
    var grpc = model.Grpc{};
    var graphql = model.GraphQL{};

    for (doc.sections) |sec| {
        const t = sec.table;
        if (eql(sec.path, "params")) {
            try params.append(arena, decode_kv(t));
        } else if (eql(sec.path, "path_variables")) {
            try path_vars.append(arena, decode_kv(t));
        } else if (eql(sec.path, "headers")) {
            try headers.append(arena, decode_kv(t));
        } else if (eql(sec.path, "body")) {
            body = decode_body(t);
        } else if (eql(sec.path, "body.form_entries")) {
            try form_entries.append(arena, decode_kv(t));
        } else if (eql(sec.path, "graphql.uploads")) {
            try gql_uploads.append(arena, decode_kv(t));
        } else if (eql(sec.path, "auth")) {
            auth = decode_auth(t);
        } else if (eql(sec.path, "script")) {
            script = decode_script(t);
        } else if (eql(sec.path, "grpc")) {
            grpc = .{
                .proto_path = t.get_string("proto_path") orelse "",
                .service = t.get_string("service") orelse "",
                .method = t.get_string("method") orelse "",
                .message = t.get_string("message") orelse "",
                .client_streaming = t.get_bool("client_streaming") orelse false,
                .server_streaming = t.get_bool("server_streaming") orelse false,
            };
        } else if (eql(sec.path, "graphql")) {
            graphql = .{
                .query = t.get_string("query") orelse "",
                .variables = t.get_string("variables") orelse "",
                .operation_name = t.get_string("operation_name") orelse "",
                .sub_transport = std.meta.stringToEnum(model.GraphQL.SubTransport, t.get_string("sub_transport") orelse "") orelse .graphql_transport_ws,
                .connection_init = t.get_string("connection_init") orelse "",
            };
        } else if (eql(sec.path, "assert")) {
            try assertions.append(arena, decode_assert(t));
        } else if (eql(sec.path, "examples")) {
            try examples.append(arena, decode_example(arena, t));
        }
    }
    body.form_entries = try form_entries.toOwnedSlice(arena);
    graphql.uploads = try gql_uploads.toOwnedSlice(arena);

    // A query a file still keeps in its url joins the params table here, in memory only: the
    // file is written in the new form when the request is next saved, never on load.
    const protocol = std.meta.stringToEnum(model.Protocol, doc.root.get_string("protocol") orelse "") orelse .http;
    const stored_url = doc.root.get_string("url") orelse "";
    const stored_params = try params.toOwnedSlice(arena);
    const q = if (protocol == .grpc)
        url_query.Normal{ .url = stored_url, .params = stored_params }
    else
        try url_query.normalize(arena, stored_url, stored_params);
    return .{
        .id = doc.root.get_string("id") orelse "",
        .name = doc.root.get_string("name") orelse "",
        .protocol = protocol,
        .method = std.meta.stringToEnum(model.Method, doc.root.get_string("method") orelse "") orelse .GET,
        .url = q.url,
        .params = q.params,
        .path_variables = try path_vars.toOwnedSlice(arena),
        .headers = try headers.toOwnedSlice(arena),
        .body = body,
        .auth = auth,
        .script = script,
        .grpc = grpc,
        .graphql = graphql,
        .assertions = try assertions.toOwnedSlice(arena),
        .examples = try examples.toOwnedSlice(arena),
    };
}

fn decode_kv(t: ast.Table) model.KeyValueEntry {
    return .{
        .id = t.get_string("id") orelse "",
        .key = t.get_string("key") orelse "",
        .value = t.get_string("value") orelse "",
        .enabled = t.get_bool("enabled") orelse true,
        .file = t.get_bool("file") orelse false,
    };
}

fn decode_body(t: ast.Table) model.Body {
    return .{
        .kind = std.meta.stringToEnum(model.Body.Kind, t.get_string("kind") orelse "") orelse .none,
        .raw_text = t.get_string("raw_text") orelse "",
        // form_entries filled by the caller from body.form_entries sections
    };
}

fn decode_auth(t: ast.Table) model.Auth {
    return .{
        // An [auth] table with a missing or unknown kind sends nothing rather than guess.
        .kind = std.meta.stringToEnum(model.Auth.Kind, t.get_string("kind") orelse "") orelse .none,
        .bearer_token = t.get_string("bearer_token") orelse "",
        .basic_username = t.get_string("basic_username") orelse "",
        .basic_password = t.get_string("basic_password") orelse "",
    };
}

fn decode_script(t: ast.Table) model.Script {
    return .{
        .pre_request = t.get_string("pre_request") orelse "",
        .post_response = t.get_string("post_response") orelse "",
        .on_message = t.get_string("on_message") orelse "",
    };
}

fn decode_assert(t: ast.Table) model.Assert {
    return .{
        .id = t.get_string("id") orelse "",
        .expr = t.get_string("expr") orelse "",
        .op = t.get_string("op") orelse "eq",
        .value = t.get_string("value") orelse "",
        .enabled = t.get_bool("enabled") orelse true,
    };
}

fn decode_example(a: std.mem.Allocator, t: ast.Table) model.SavedResponse {
    return .{
        .id = t.get_string("id") orelse "",
        .name = t.get_string("name") orelse "",
        .status = clamp_u16(t.get_int("status") orelse 0),
        .status_text = t.get_string("status_text") orelse "",
        .is_default = t.get_bool("is_default") orelse false,
        .content_type = t.get_string("content_type") orelse "",
        .duration_ms = clamp_u32(t.get_int("duration_ms") orelse 0),
        .captured_at = t.get_int("captured_at") orelse 0,
        .headers = decode_headers_json(a, t.get_string("headers_json") orelse ""),
        .body = t.get_string("body") orelse "",
    };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn clamp_u16(n: i64) u16 {
    return @intCast(std.math.clamp(n, 0, std.math.maxInt(u16)));
}
fn clamp_u32(n: i64) u32 {
    return @intCast(std.math.clamp(n, 0, std.math.maxInt(u32)));
}

const testing = std.testing;

fn round_trip_request(arena: std.mem.Allocator, req: model.Request, seq: u32) !struct { req: model.Request, seq: u32, text: []const u8 } {
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = arena };
    try encode_request(&w, req, seq);
    const text = try buf.toOwnedSlice(arena);
    const doc = try reader.parse(arena, text);
    return .{ .req = try decode_request(arena, doc), .seq = read_seq(doc), .text = text };
}

test "full request round trips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const req = model.Request{
        .id = "req_list_posts",
        .name = "List Posts",
        .method = .GET,
        .url = "{{base_url}}/posts",
        .params = &.{
            .{ .id = "kv_1", .key = "userId", .value = "1" },
            .{ .id = "kv_2", .key = "_limit", .value = "10", .enabled = false },
        },
        .headers = &.{
            .{ .id = "kv_3", .key = "Accept", .value = "application/json" },
        },
        .body = .{ .kind = .json, .raw_text = "{\n  \"title\": \"hi\"\n}" },
        .auth = .{ .kind = .bearer, .bearer_token = "{{token}}" },
        .script = .{ .post_response = "pm.test(\"ok\", () => {\n  x();\n});" },
        .assertions = &.{
            .{ .id = "as_1", .expr = "res.status", .op = "eq", .value = "200" },
            .{ .id = "as_2", .expr = "res.body.id", .op = "isNotEmpty" },
            .{ .id = "as_3", .expr = "res.responseTime", .op = "lt", .value = "500", .enabled = false },
        },
        .examples = &.{
            .{ .id = "ex_1", .name = "200 OK", .status = 200, .status_text = "OK", .is_default = true },
        },
    };

    const rt = try round_trip_request(a, req, 20);
    try testing.expectEqual(@as(u32, 20), rt.seq);
    try testing.expectEqualDeep(req, rt.req);
}

test "graphql request round trips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = model.Request{
        .id = "r_gql",
        .name = "List users",
        .protocol = .graphql,
        .method = .POST,
        .url = "https://api/graphql",
        .graphql = .{
            .query = "query Users($n: Int) {\n  users(first: $n) { id name }\n}",
            .variables = "{ \"n\": 5 }",
            .operation_name = "Users",
        },
    };
    const rt = try round_trip_request(a, req, 7);
    try testing.expectEqualDeep(req, rt.req);
    try testing.expect(std.mem.indexOf(u8, rt.text, "[graphql]") != null);
    try testing.expect(std.mem.indexOf(u8, rt.text, "protocol = \"graphql\"") != null);
}

test "form body with entries round trips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = model.Request{
        .id = "r",
        .name = "Form",
        .method = .POST,
        .url = "/x",
        .body = .{ .kind = .form, .form_entries = &.{
            .{ .id = "f1", .key = "a", .value = "1" },
            .{ .id = "f2", .key = "b", .value = "2", .enabled = false },
        } },
    };
    const rt = try round_trip_request(a, req, 10);
    try testing.expectEqualDeep(req, rt.req);
}

test "default request is minimal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = model.Request{ .id = "r", .name = "Bare", .method = .GET, .url = "/x", .auth = .{ .kind = .none } };
    const rt = try round_trip_request(a, req, 10);
    try testing.expectEqualDeep(req, rt.req);
    // empty body/auth/script tables are omitted entirely
    try testing.expect(std.mem.indexOf(u8, rt.text, "[body]") == null);
    try testing.expect(std.mem.indexOf(u8, rt.text, "[auth]") == null);
    try testing.expect(std.mem.indexOf(u8, rt.text, "[script]") == null);
    // default enabled=true is not written
    try testing.expect(std.mem.indexOf(u8, rt.text, "enabled") == null);
}

test "basic auth round trips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = model.Request{
        .id = "r",
        .name = "Basic",
        .method = .GET,
        .url = "/x",
        .auth = .{ .kind = .basic, .basic_username = "user", .basic_password = "pass" },
    };
    const rt = try round_trip_request(a, req, 10);
    try testing.expectEqualDeep(req, rt.req);
}

test "saved example round trips (headers json, multiline body, quotes)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ex = model.SavedResponse{
        .id = "ex-1",
        .name = "200 OK",
        .status = 200,
        .status_text = "OK",
        .is_default = true,
        .headers = &.{
            .{ .key = "content-type", .value = "application/json" },
            .{ .key = "x-note", .value = "has \"quote\" and \\slash" },
        },
        .body = "{\n  \"ok\": true\n}",
        .content_type = "application/json",
        .duration_ms = 276,
        .captured_at = 1747386480000,
    };
    const req = model.Request{ .id = "r", .name = "R", .method = .GET, .url = "/x", .examples = &.{ex} };
    const rt = try round_trip_request(a, req, 10);
    try testing.expectEqualDeep(req, rt.req);
}

test "containers round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // workspace (schema_version, no seq)
    {
        var buf: std.ArrayList(u8) = .empty;
        var w = Writer{ .buf = &buf, .gpa = a };
        const ws = model.Workspace{ .id = "ws_1", .name = "Personal Workspace" };
        try encode_workspace(&w, ws);
        const doc = try reader.parse(a, buf.items);
        try testing.expectEqualDeep(ws, try decode_workspace(doc));
        try testing.expectEqual(SCHEMA_VERSION, doc.root.get_int("schema_version").?);
    }
    // collection + folder (id/name/seq)
    {
        var buf: std.ArrayList(u8) = .empty;
        var w = Writer{ .buf = &buf, .gpa = a };
        const c = model.Collection{ .id = "col_1", .name = "JSONPlaceholder" };
        try encode_collection(&w, c, 30);
        const doc = try reader.parse(a, buf.items);
        try testing.expectEqualDeep(c, decode_collection(doc));
        try testing.expectEqual(@as(u32, 30), read_seq(doc));
    }
    {
        var buf: std.ArrayList(u8) = .empty;
        var w = Writer{ .buf = &buf, .gpa = a };
        const f = model.Folder{ .id = "folder_1", .name = "Posts" };
        try encode_folder(&w, f, 40);
        const doc = try reader.parse(a, buf.items);
        try testing.expectEqualDeep(f, decode_folder(doc));
        try testing.expectEqual(@as(u32, 40), read_seq(doc));
    }
    // container auth round trips; none is written, inherit is not
    {
        var buf: std.ArrayList(u8) = .empty;
        var w = Writer{ .buf = &buf, .gpa = a };
        const c = model.Collection{ .id = "col_2", .name = "API", .auth = .{ .kind = .bearer, .bearer_token = "{{token}}" } };
        try encode_collection(&w, c, 1);
        try testing.expectEqualDeep(c, decode_collection(try reader.parse(a, buf.items)));
    }
    {
        var buf: std.ArrayList(u8) = .empty;
        var w = Writer{ .buf = &buf, .gpa = a };
        const f = model.Folder{ .id = "folder_2", .name = "Public", .auth = .{ .kind = .none } };
        try encode_folder(&w, f, 1);
        try testing.expect(std.mem.indexOf(u8, buf.items, "kind = \"none\"") != null);
        try testing.expectEqualDeep(f, decode_folder(try reader.parse(a, buf.items)));
    }
}

test "a request file without [auth] sends nothing; inherit is written out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Every file from before inherit existed, and from an older Dover, has no table for none.
    const bare = try decode_request(a, try reader.parse(a, "id = \"r\"\nname = \"R\"\nmethod = \"GET\"\nurl = \"/x\"\n"));
    try testing.expectEqual(model.Auth.Kind.none, bare.auth.kind);
    const inh = model.Request{ .id = "r", .name = "R", .method = .GET, .url = "/x", .auth = .{ .kind = .inherit } };
    const rt = try round_trip_request(a, inh, 1);
    try testing.expectEqual(model.Auth.Kind.inherit, rt.req.auth.kind);
    try testing.expect(std.mem.indexOf(u8, rt.text, "kind = \"inherit\"") != null);
    // A folder without a table passes on what is above it.
    const f = decode_folder(try reader.parse(a, "id = \"f\"\nname = \"F\"\n"));
    try testing.expectEqual(model.Auth.Kind.inherit, f.auth.kind);
}

test "unknown keys and sections are ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\id = "r"
        \\name = "Future"
        \\method = "GET"
        \\url = "/x"
        \\future_scalar = "ignored"
        \\
        \\[[headers]]
        \\id = "h1"
        \\key = "Accept"
        \\value = "*/*"
        \\extra = "kept-but-unused"
        \\
        \\[future_section]
        \\whatever = 1
    ;
    const doc = try reader.parse(a, src);
    const req = try decode_request(a, doc);
    try testing.expectEqualStrings("r", req.id);
    try testing.expectEqual(@as(usize, 1), req.headers.len);
    try testing.expectEqualStrings("Accept", req.headers[0].key);
}

test "multiline body and script ending in a quote round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = model.Request{
        .id = "r",
        .name = "Quotes",
        .method = .POST,
        .url = "/x",
        .body = .{ .kind = .raw, .raw_text = "SELECT *\nFROM t WHERE name = 'x'" },
        .script = .{ .pre_request = "run();\necho 'done'", .post_response = "a\nb''" },
    };
    const rt = try round_trip_request(a, req, 10);
    try testing.expectEqualDeep(req, rt.req);
}

test "seed requests round trip" {
    const seed = @import("../seed.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (seed.workspace.collections) |col| {
        for (col.requests) |req| {
            const rt = try round_trip_request(a, req, 10);
            try testing.expectEqualDeep(req, rt.req);
        }
        for (col.folders) |folder| {
            for (folder.requests) |req| {
                const rt = try round_trip_request(a, req, 10);
                try testing.expectEqualDeep(req, rt.req);
            }
        }
    }
}
