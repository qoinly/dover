const std = @import("std");
const model = @import("../../../model/root.zig");
const imp = @import("import.zig");
const jv = @import("jsonval.zig");

// Bruno import, in two shapes. A whole-collection "Export Collection" is JSON (a nested
// `items` tree of http/folder entries) and yields a full tree; a single request on disk is a
// `.bru` file, a custom block format (`meta {}`, a `get {}`/`post {}` method block, `headers`,
// `params:query`, `auth:bearer`, `body:json`, `script:pre-request`, ...), and yields a
// one-request collection. Output lives in arena `a`.

const Value = jv.Value;
const Obj = jv.Obj;
const Error = std.mem.Allocator.Error;
const MAX_DEPTH = 32;
const METHODS = [_][]const u8{ "get", "post", "put", "patch", "delete", "head", "options" };

// A .bru file always opens with a `meta {` block; the JSON export never does.
pub fn sniff_bru(bytes: []const u8) bool {
    return block_header(bytes, "meta") and (block_header(bytes, "get") or block_header(bytes, "post") or
        block_header(bytes, "put") or block_header(bytes, "patch") or block_header(bytes, "delete"));
}

fn block_header(bytes: []const u8, name: []const u8) bool {
    var buf: [24]u8 = undefined;
    if (name.len + 2 > buf.len) return false;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = ' ';
    buf[name.len + 1] = '{';
    const needle = buf[0 .. name.len + 2];
    if (std.mem.startsWith(u8, bytes, needle)) return true;
    var win: [26]u8 = undefined;
    win[0] = '\n';
    @memcpy(win[1 .. 1 + needle.len], needle);
    return std.mem.indexOf(u8, bytes, win[0 .. 1 + needle.len]) != null;
}

pub fn is_bruno(root: Value) bool {
    if (root != .object) return false;
    const o = root.object;
    if (o.get("items") == null or o.get("items").? != .array) return false;
    if (o.get("version") != null) return true;
    for (o.get("items").?.array.items) |it| if (it == .object) {
        if (it.object.get("type") != null or it.object.get("request") != null) return true;
    };
    return false;
}

pub fn parse(a: std.mem.Allocator, root: Value) !imp.Imported {
    if (root != .object) return error.NotBruno;
    const o = root.object;
    const name = jv.str(o, "name") orelse "Imported Collection";
    const sub = try collect_json(a, jv.array(o.get("items")), 0);
    return .{ .name = name, .folders = sub.folders, .requests = sub.requests, .auth = root_auth(o) };
}

// A collection's or folder's own auth sits in `root.request.auth`; none there means inherit.
fn root_auth(o: Obj) model.Auth {
    const root = jv.obj(o, "root") orelse return .{};
    const rq = jv.obj(root, "request") orelse return .{};
    return map_auth_json(rq.get("auth"));
}

const Sub = struct { folders: []const model.Folder, requests: []const model.Request };

fn collect_json(a: std.mem.Allocator, items: []const Value, depth: usize) Error!Sub {
    var folders: std.ArrayList(model.Folder) = .empty;
    var requests: std.ArrayList(model.Request) = .empty;
    if (depth >= MAX_DEPTH) return .{ .folders = &.{}, .requests = &.{} };
    for (items) |it| {
        if (it != .object) continue;
        const o = it.object;
        const is_folder = std.mem.eql(u8, jv.str(o, "type") orelse "", "folder") or (o.get("items") != null and o.get("request") == null);
        if (is_folder) {
            const sub = try collect_json(a, jv.array(o.get("items")), depth + 1);
            try folders.append(a, .{ .id = "", .name = jv.str(o, "name") orelse "", .folders = sub.folders, .requests = sub.requests, .auth = root_auth(o) });
        } else if (jv.obj(o, "request")) |rq| {
            try requests.append(a, try map_request_json(a, jv.str(o, "name") orelse "", rq));
        }
    }
    return .{ .folders = try folders.toOwnedSlice(a), .requests = try requests.toOwnedSlice(a) };
}

fn map_request_json(a: std.mem.Allocator, name: []const u8, rq: Obj) Error!model.Request {
    var params: std.ArrayList(model.KeyValueEntry) = .empty;
    var path_vars: std.ArrayList(model.KeyValueEntry) = .empty;
    for (jv.array(rq.get("params"))) |e| {
        if (e != .object) continue;
        const o = e.object;
        const target = if (std.mem.eql(u8, jv.str(o, "type") orelse "query", "path")) &path_vars else &params;
        try target.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{target.items.len}) catch "",
            .key = jv.str(o, "name") orelse "",
            .value = jv.str(o, "value") orelse "",
            .enabled = jv.boolean(o, "enabled") orelse true,
        });
    }
    return .{
        .id = "",
        .name = name,
        .method = parse_method(jv.str(rq, "method") orelse "GET"),
        .url = jv.str(rq, "url") orelse "",
        .params = try params.toOwnedSlice(a),
        .path_variables = try path_vars.toOwnedSlice(a),
        .headers = try map_kv_json(a, jv.array(rq.get("headers"))),
        .body = try map_body_json(a, rq.get("body")),
        .auth = map_auth_json(rq.get("auth")),
        .script = try with_tests(a, map_script_json(rq.get("script")), jv.str(rq, "tests") orelse ""),
    };
}

fn map_kv_json(a: std.mem.Allocator, list: []const Value) ![]const model.KeyValueEntry {
    var out: std.ArrayList(model.KeyValueEntry) = .empty;
    for (list, 0..) |e, i| {
        if (e != .object) continue;
        const o = e.object;
        try out.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{i}) catch "",
            .key = jv.str(o, "name") orelse "",
            .value = jv.str(o, "value") orelse "",
            .enabled = jv.boolean(o, "enabled") orelse true,
        });
    }
    return out.toOwnedSlice(a);
}

fn map_body_json(a: std.mem.Allocator, v: ?Value) !model.Body {
    const b = v orelse return .{};
    if (b != .object) return .{};
    const o = b.object;
    const mode = jv.str(o, "mode") orelse "none";
    if (std.mem.eql(u8, mode, "json")) return .{ .kind = .json, .raw_text = jv.str(o, "json") orelse "" };
    if (std.mem.eql(u8, mode, "text")) return .{ .kind = .raw, .raw_text = jv.str(o, "text") orelse "" };
    if (std.mem.eql(u8, mode, "xml")) return .{ .kind = .raw, .raw_text = jv.str(o, "xml") orelse "" };
    if (std.mem.eql(u8, mode, "sparql")) return .{ .kind = .raw, .raw_text = jv.str(o, "sparql") orelse "" };
    if (std.mem.eql(u8, mode, "formUrlEncoded")) return .{ .kind = .form, .form_entries = try map_kv_json(a, jv.array(o.get("formUrlEncoded"))) };
    if (std.mem.eql(u8, mode, "multipartForm")) return .{ .kind = .form, .form_entries = try map_kv_json(a, jv.array(o.get("multipartForm"))) };
    return .{};
}

fn map_auth_json(v: ?Value) model.Auth {
    const av = v orelse return .{};
    if (av != .object) return .{};
    const o = av.object;
    const mode = jv.str(o, "mode") orelse return .{};
    if (std.mem.eql(u8, mode, "inherit")) return .{};
    if (std.mem.eql(u8, mode, "bearer")) {
        const b = jv.obj(o, "bearer") orelse return .{ .kind = .bearer };
        return .{ .kind = .bearer, .bearer_token = jv.str(b, "token") orelse "" };
    }
    if (std.mem.eql(u8, mode, "basic")) {
        const b = jv.obj(o, "basic") orelse return .{ .kind = .basic };
        return .{ .kind = .basic, .basic_username = jv.str(b, "username") orelse "", .basic_password = jv.str(b, "password") orelse "" };
    }
    return .{ .kind = .none }; // none, and schemes Dover lacks, send nothing
}

fn map_script_json(v: ?Value) model.Script {
    const sv = v orelse return .{};
    if (sv != .object) return .{};
    const o = sv.object;
    return .{ .pre_request = jv.str(o, "req") orelse "", .post_response = jv.str(o, "res") orelse "" };
}

// Bruno keeps test code in its own `tests` block, run after the post-response script; Dover
// runs both as one post-response script, in that order.
fn with_tests(a: std.mem.Allocator, s: model.Script, tests: []const u8) !model.Script {
    var out = s;
    out.post_response = try join_post(a, s.post_response, tests);
    return out;
}

fn join_post(a: std.mem.Allocator, first: []const u8, second: []const u8) ![]const u8 {
    if (second.len == 0) return first;
    if (first.len == 0) return second;
    return std.fmt.allocPrint(a, "{s}\n{s}", .{ first, second });
}

const Block = struct { head: []const u8, body: []const u8 };

pub fn parse_bru(a: std.mem.Allocator, text: []const u8) !imp.Imported {
    const blocks = try parse_blocks(a, text);
    var req: model.Request = .{ .id = "", .name = "Imported Request", .method = .GET, .url = "" };
    var auth_mode: []const u8 = "";
    for (blocks.items) |blk| {
        if (std.mem.eql(u8, blk.head, "meta")) {
            if (dict_get(a, blk.body, "name")) |nm| req.name = nm;
        } else if (is_method(blk.head)) {
            req.method = parse_method(blk.head);
            if (dict_get(a, blk.body, "url")) |u| req.url = u;
            if (dict_get(a, blk.body, "auth")) |m| auth_mode = m;
        } else if (std.mem.eql(u8, blk.head, "headers")) {
            req.headers = try parse_dict(a, blk.body);
        } else if (std.mem.eql(u8, blk.head, "params:query")) {
            req.params = try parse_dict(a, blk.body);
        } else if (std.mem.eql(u8, blk.head, "params:path")) {
            req.path_variables = try parse_dict(a, blk.body);
        } else if (std.mem.eql(u8, blk.head, "auth:bearer")) {
            req.auth = .{ .kind = .bearer, .bearer_token = dict_get(a, blk.body, "token") orelse "" };
        } else if (std.mem.eql(u8, blk.head, "auth:basic")) {
            req.auth = .{ .kind = .basic, .basic_username = dict_get(a, blk.body, "username") orelse "", .basic_password = dict_get(a, blk.body, "password") orelse "" };
        } else if (std.mem.eql(u8, blk.head, "body:json")) {
            req.body = .{ .kind = .json, .raw_text = dedent(a, blk.body) };
        } else if (std.mem.eql(u8, blk.head, "body:text") or std.mem.eql(u8, blk.head, "body:xml") or std.mem.eql(u8, blk.head, "body:sparql")) {
            req.body = .{ .kind = .raw, .raw_text = dedent(a, blk.body) };
        } else if (std.mem.eql(u8, blk.head, "body:form-urlencoded") or std.mem.eql(u8, blk.head, "body:multipart-form")) {
            req.body = .{ .kind = .form, .form_entries = try parse_dict(a, blk.body) };
        } else if (std.mem.eql(u8, blk.head, "script:pre-request")) {
            req.script.pre_request = dedent(a, blk.body);
        } else if (std.mem.eql(u8, blk.head, "script:post-response")) {
            req.script.post_response = try join_post(a, dedent(a, blk.body), req.script.post_response);
        } else if (std.mem.eql(u8, blk.head, "tests")) {
            req.script.post_response = try join_post(a, req.script.post_response, dedent(a, blk.body));
        }
    }
    // `auth: inherit` (or no mode) inherits; bearer and basic come from their blocks; any other
    // mode sends nothing.
    if (auth_mode.len > 0 and !std.mem.eql(u8, auth_mode, "inherit") and
        !std.mem.eql(u8, auth_mode, "bearer") and !std.mem.eql(u8, auth_mode, "basic")) req.auth = .{ .kind = .none };
    if (std.mem.eql(u8, auth_mode, "inherit")) req.auth = .{};
    const reqs = try a.alloc(model.Request, 1);
    reqs[0] = req;
    return .{ .name = req.name, .requests = reqs };
}

// Split into top-level `head { ... }` blocks. A block closes at a `}` in column 0, so
// braces inside a JSON body (which Bruno always indents) never end the block early.
fn parse_blocks(a: std.mem.Allocator, text: []const u8) Error!std.ArrayList(Block) {
    var out: std.ArrayList(Block) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        const trimmed = std.mem.trim(u8, text[i..nl], " \t\r");
        if (trimmed.len == 0 or !std.mem.endsWith(u8, trimmed, "{")) {
            i = nl + 1;
            continue;
        }
        const head = std.mem.trim(u8, trimmed[0 .. trimmed.len - 1], " \t");
        const body_start = nl + 1;
        var j = body_start;
        var body_end = body_start;
        var next = text.len;
        while (j < text.len) {
            const jnl = std.mem.indexOfScalarPos(u8, text, j, '\n') orelse text.len;
            if (text[j] == '}' and std.mem.trim(u8, text[j..jnl], " \t\r").len == 1) {
                body_end = j;
                next = jnl + 1;
                break;
            }
            j = jnl + 1;
        }
        try out.append(a, .{ .head = head, .body = std.mem.trimEnd(u8, text[body_start..body_end], "\n") });
        i = next;
    }
    return out;
}

// A dictionary block: `key: value` per line, a leading `~` marking a disabled row.
fn parse_dict(a: std.mem.Allocator, body: []const u8) ![]const model.KeyValueEntry {
    var out: std.ArrayList(model.KeyValueEntry) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//")) continue;
        var enabled = true;
        if (line[0] == '~') {
            enabled = false;
            line = std.mem.trim(u8, line[1..], " \t");
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        try out.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{out.items.len}) catch "",
            .key = std.mem.trim(u8, line[0..colon], " \t"),
            .value = std.mem.trim(u8, line[colon + 1 ..], " \t"),
            .enabled = enabled,
        });
    }
    return out.toOwnedSlice(a);
}

fn dict_get(a: std.mem.Allocator, body: []const u8, key: []const u8) ?[]const u8 {
    const entries = parse_dict(a, body) catch return null;
    for (entries) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
    return null;
}

// Strip the common leading indent from a raw block body and its surrounding blank lines.
fn dedent(a: std.mem.Allocator, body: []const u8) []const u8 {
    var min: usize = std.math.maxInt(usize);
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        const t = std.mem.trimEnd(u8, line, " \t\r");
        if (t.len == 0) continue;
        var n: usize = 0;
        while (n < line.len and line[n] == ' ') n += 1;
        min = @min(min, n);
    }
    if (min == std.math.maxInt(usize)) return "";
    var out: std.ArrayList(u8) = .empty;
    it = std.mem.splitScalar(u8, body, '\n');
    var first = true;
    while (it.next()) |line| {
        const clip = if (line.len >= min) line[min..] else line;
        if (!first) out.append(a, '\n') catch return body;
        out.appendSlice(a, std.mem.trimEnd(u8, clip, "\r")) catch return body;
        first = false;
    }
    return std.mem.trim(u8, out.items, "\n");
}

fn is_method(head: []const u8) bool {
    for (METHODS) |m| if (std.mem.eql(u8, m, head)) return true;
    return false;
}

fn parse_method(s: []const u8) model.Method {
    var up: [12]u8 = undefined;
    if (s.len > up.len) return .GET;
    for (s, 0..) |c, i| up[i] = std.ascii.toUpper(c);
    return std.meta.stringToEnum(model.Method, up[0..s.len]) orelse .GET;
}

const testing = std.testing;

test "bruno json export: nested items, params split, body/auth/script" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{
        \\  "name": "My Collection", "version": "1",
        \\  "items": [
        \\    { "type": "http", "name": "Get Users",
        \\      "request": { "url": "https://api/users", "method": "GET",
        \\        "headers": [{"name":"Accept","value":"application/json","enabled":true}],
        \\        "params": [{"name":"q","value":"1","type":"query","enabled":true}],
        \\        "body": {"mode":"json","json":"{\"a\":1}"},
        \\        "auth": {"mode":"bearer","bearer":{"token":"abc"}},
        \\        "script": {"req":"pre","res":"post"}, "tests": "test('t', () => {});" } },
        \\    { "type": "folder", "name": "Sub", "items": [
        \\      { "type": "http", "name": "Ping", "request": {"url":"https://api/ping","method":"GET"} } ] }
        \\  ]
        \\}
    ;
    const root = try std.json.parseFromSliceLeaky(Value, a, src, .{});
    try testing.expect(is_bruno(root));
    const r = try parse(a, root);

    try testing.expectEqualStrings("My Collection", r.name);
    try testing.expectEqual(@as(usize, 1), r.folders.len);
    try testing.expectEqual(@as(usize, 1), r.requests.len);

    const gu = r.requests[0];
    try testing.expectEqualStrings("Get Users", gu.name);
    try testing.expectEqual(@as(usize, 1), gu.params.len);
    try testing.expectEqualStrings("q", gu.params[0].key);
    try testing.expectEqual(model.Auth.Kind.bearer, gu.auth.kind);
    try testing.expectEqualStrings("abc", gu.auth.bearer_token);
    try testing.expectEqual(model.Body.Kind.json, gu.body.kind);
    try testing.expectEqualStrings("pre", gu.script.pre_request);
    try testing.expectEqualStrings("post\ntest('t', () => {});", gu.script.post_response);
    try testing.expectEqualStrings("Ping", r.folders[0].requests[0].name);
}

test "bruno .bru single request: blocks, disabled row, json body dedent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\meta {
        \\  name: Get Users
        \\  type: http
        \\  seq: 1
        \\}
        \\
        \\get {
        \\  url: https://api.example.com/users
        \\  body: json
        \\  auth: bearer
        \\}
        \\
        \\params:query {
        \\  q: 1
        \\}
        \\
        \\headers {
        \\  Accept: application/json
        \\  ~X-Debug: 1
        \\}
        \\
        \\auth:bearer {
        \\  token: {{token}}
        \\}
        \\
        \\body:json {
        \\  {
        \\    "a": 1
        \\  }
        \\}
        \\
        \\tests {
        \\  test("ok", function () {});
        \\}
        \\
        \\script:post-response {
        \\  bru.setEnvVar("a", 1);
        \\}
    ;
    try testing.expect(sniff_bru(src));
    const r = try parse_bru(a, src);

    try testing.expectEqualStrings("Get Users", r.name);
    try testing.expectEqual(@as(usize, 1), r.requests.len);
    const rq = r.requests[0];
    try testing.expectEqual(model.Method.GET, rq.method);
    try testing.expectEqualStrings("https://api.example.com/users", rq.url);
    try testing.expectEqual(@as(usize, 1), rq.params.len);
    try testing.expectEqualStrings("q", rq.params[0].key);
    try testing.expectEqual(@as(usize, 2), rq.headers.len);
    try testing.expect(rq.headers[0].enabled and !rq.headers[1].enabled);
    try testing.expectEqualStrings("X-Debug", rq.headers[1].key);
    try testing.expectEqual(model.Auth.Kind.bearer, rq.auth.kind);
    try testing.expectEqualStrings("{{token}}", rq.auth.bearer_token);
    try testing.expectEqual(model.Body.Kind.json, rq.body.kind);
    try testing.expectEqualStrings("{\n  \"a\": 1\n}", rq.body.raw_text);
    try testing.expectEqualStrings("bru.setEnvVar(\"a\", 1);\ntest(\"ok\", function () {});", rq.script.post_response);
}

test "bruno: inherit maps to inherit, a mode Dover lacks to none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{ "name": "X", "version": "1", "items": [
        \\  {"type": "http", "name": "In", "request": {"method": "GET", "url": "/a", "auth": {"mode": "inherit"}}},
        \\  {"type": "http", "name": "Digest", "request": {"method": "GET", "url": "/b", "auth": {"mode": "digest"}}}
        \\] }
    ;
    const r = try parse(a, try std.json.parseFromSliceLeaky(Value, a, src, .{}));
    try testing.expectEqual(model.Auth.Kind.inherit, r.requests[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.none, r.requests[1].auth.kind);
    const bru = try parse_bru(a, "meta {\n  name: D\n}\n\nget {\n  url: /x\n  auth: oauth2\n}\n");
    try testing.expectEqual(model.Auth.Kind.none, bru.requests[0].auth.kind);
}
