const std = @import("std");
const model = @import("../../../model/root.zig");
const imp = @import("import.zig");
const jv = @import("jsonval.zig");

// Insomnia import, both export shapes: v4 (a flat `resources` array linked by parentId,
// `_type` = workspace/request_group/request) and v5 (a nested `collection` where an item
// with `children` is a folder). Both share the same field shapes, so the mappers are shared.
// Auth and body kinds with no Dover equivalent (api-key, oauth, file bodies) are dropped
// rather than failing the import. All output lives in the caller's arena `a`.

const Value = jv.Value;
const Obj = jv.Obj;
const Error = std.mem.Allocator.Error;
const MAX_DEPTH = 32; // guards a malformed parentId cycle from recursing forever

pub fn is_insomnia(root: Value) bool {
    if (root != .object) return false;
    const o = root.object;
    if (jv.str(o, "type")) |t| if (std.mem.indexOf(u8, t, "insomnia.rest") != null) return true;
    if (jv.str(o, "_type")) |t| if (std.mem.eql(u8, t, "export")) return true;
    if (o.get("resources") != null and o.get("__export_format") != null) return true;
    return false;
}

pub fn parse(a: std.mem.Allocator, root: Value) !imp.Imported {
    if (root != .object) return error.NotInsomnia;
    const o = root.object;
    if (o.get("resources")) |r| if (r == .array) return parse_v4(a, o, r.array.items);
    if (o.get("collection")) |c| if (c == .array) return parse_v5(a, o, c.array.items);
    return error.NotInsomnia;
}

const Sub = struct { folders: []const model.Folder, requests: []const model.Request };

fn parse_v4(a: std.mem.Allocator, root_obj: Obj, resources: []const Value) !imp.Imported {
    _ = root_obj;
    var name: []const u8 = "Imported Collection";
    var root_id: []const u8 = "";
    for (resources) |res| {
        if (res != .object) continue;
        const t = jv.str(res.object, "_type") orelse continue;
        if (std.mem.eql(u8, t, "workspace")) {
            name = jv.str(res.object, "name") orelse name;
            root_id = jv.str(res.object, "_id") orelse "";
            break;
        }
    }
    const sub = try collect_v4(a, resources, root_id, 0);
    return .{ .name = name, .folders = sub.folders, .requests = sub.requests };
}

const Idx = struct { key: f64, idx: usize };
fn less(_: void, l: Idx, r: Idx) bool {
    return l.key < r.key;
}

fn collect_v4(a: std.mem.Allocator, resources: []const Value, parent_id: []const u8, depth: usize) Error!Sub {
    var folders: std.ArrayList(model.Folder) = .empty;
    var requests: std.ArrayList(model.Request) = .empty;
    if (depth >= MAX_DEPTH) return .{ .folders = &.{}, .requests = &.{} };

    var fsort: std.ArrayList(Idx) = .empty;
    var rsort: std.ArrayList(Idx) = .empty;
    for (resources, 0..) |res, i| {
        if (res != .object) continue;
        const po = res.object;
        if (!std.mem.eql(u8, jv.str(po, "parentId") orelse "", parent_id)) continue;
        const t = jv.str(po, "_type") orelse continue;
        if (std.mem.eql(u8, t, "request_group")) {
            try fsort.append(a, .{ .key = sort_key(po), .idx = i });
        } else if (std.mem.eql(u8, t, "request")) {
            try rsort.append(a, .{ .key = sort_key(po), .idx = i });
        }
    }
    std.sort.pdq(Idx, fsort.items, {}, less);
    std.sort.pdq(Idx, rsort.items, {}, less);

    for (fsort.items) |it| {
        const po = resources[it.idx].object;
        const sub = try collect_v4(a, resources, jv.str(po, "_id") orelse "", depth + 1);
        try folders.append(a, .{ .id = "", .name = jv.str(po, "name") orelse "", .folders = sub.folders, .requests = sub.requests, .auth = map_auth(po.get("authentication")) });
    }
    for (rsort.items) |it| try requests.append(a, try map_request(a, resources[it.idx].object));
    return .{ .folders = try folders.toOwnedSlice(a), .requests = try requests.toOwnedSlice(a) };
}

fn sort_key(o: Obj) f64 {
    const v = o.get("metaSortKey") orelse return 0;
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => 0,
    };
}

fn parse_v5(a: std.mem.Allocator, root_obj: Obj, items: []const Value) !imp.Imported {
    const name = jv.str(root_obj, "name") orelse "Imported Collection";
    const sub = try collect_v5(a, items, 0);
    return .{ .name = name, .folders = sub.folders, .requests = sub.requests };
}

fn collect_v5(a: std.mem.Allocator, items: []const Value, depth: usize) Error!Sub {
    var folders: std.ArrayList(model.Folder) = .empty;
    var requests: std.ArrayList(model.Request) = .empty;
    if (depth >= MAX_DEPTH) return .{ .folders = &.{}, .requests = &.{} };
    for (items) |it| {
        if (it != .object) continue;
        const o = it.object;
        if (o.get("children")) |ch| {
            if (ch == .array) {
                const sub = try collect_v5(a, ch.array.items, depth + 1);
                try folders.append(a, .{ .id = "", .name = jv.str(o, "name") orelse "", .folders = sub.folders, .requests = sub.requests, .auth = map_auth(o.get("authentication")) });
                continue;
            }
        }
        if (o.get("url") != null or o.get("method") != null) try requests.append(a, try map_request(a, o));
    }
    return .{ .folders = try folders.toOwnedSlice(a), .requests = try requests.toOwnedSlice(a) };
}

fn map_request(a: std.mem.Allocator, po: Obj) Error!model.Request {
    return .{
        .id = "",
        .name = jv.str(po, "name") orelse "",
        .method = parse_method(jv.str(po, "method") orelse "GET"),
        .url = jv.str(po, "url") orelse "",
        .params = try map_kv(a, jv.array(po.get("parameters"))),
        .headers = try map_kv(a, jv.array(po.get("headers"))),
        .body = try map_body(a, po.get("body")),
        .auth = map_auth(po.get("authentication")),
        .script = map_script(po),
    };
}

// [{name, value, disabled}] as KeyValueEntry[]. The index is the id (unique within the set).
fn map_kv(a: std.mem.Allocator, list: []const Value) ![]const model.KeyValueEntry {
    var out: std.ArrayList(model.KeyValueEntry) = .empty;
    for (list, 0..) |e, i| {
        if (e != .object) continue;
        const o = e.object;
        try out.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{i}) catch "",
            .key = jv.str(o, "name") orelse "",
            .value = jv.str(o, "value") orelse "",
            .enabled = !(jv.boolean(o, "disabled") orelse false),
        });
    }
    return out.toOwnedSlice(a);
}

// body {mimeType, text} or {mimeType, params:[...]} for form bodies.
fn map_body(a: std.mem.Allocator, v: ?Value) !model.Body {
    const b = v orelse return .{};
    if (b != .object) return .{};
    const o = b.object;
    if (o.get("params")) |p| if (p == .array) return .{ .kind = .form, .form_entries = try map_kv(a, p.array.items) };
    const mime = jv.str(o, "mimeType") orelse "";
    const text = jv.str(o, "text") orelse return .{};
    if (text.len == 0) return .{};
    if (std.mem.indexOf(u8, mime, "json") != null) return .{ .kind = .json, .raw_text = text };
    return .{ .kind = .raw, .raw_text = text };
}

// An empty or missing authentication inherits from the folder above, as in Insomnia.
fn map_auth(v: ?Value) model.Auth {
    const av = v orelse return .{};
    if (av != .object) return .{};
    const o = av.object;
    const t = jv.str(o, "type") orelse return .{};
    if (std.mem.eql(u8, t, "inherit")) return .{};
    if (jv.boolean(o, "disabled") orelse false) return .{ .kind = .none };
    if (std.mem.eql(u8, t, "bearer")) return .{ .kind = .bearer, .bearer_token = jv.str(o, "token") orelse "" };
    if (std.mem.eql(u8, t, "basic")) return .{
        .kind = .basic,
        .basic_username = jv.str(o, "username") orelse "",
        .basic_password = jv.str(o, "password") orelse "",
    };
    return .{ .kind = .none }; // none, and schemes Dover lacks, send nothing
}

// Scripts live either flat (preRequestScript) or nested (scripts.preRequest/afterResponse).
fn map_script(po: Obj) model.Script {
    var s: model.Script = .{};
    if (jv.str(po, "preRequestScript")) |t| s.pre_request = t;
    if (jv.str(po, "afterResponseScript")) |t| s.post_response = t;
    if (jv.obj(po, "scripts")) |sc| {
        if (jv.str(sc, "preRequest")) |t| s.pre_request = t;
        if (jv.str(sc, "afterResponse")) |t| s.post_response = t;
    }
    return s;
}

fn parse_method(s: []const u8) model.Method {
    var up: [12]u8 = undefined;
    if (s.len > up.len) return .GET;
    for (s, 0..) |c, i| up[i] = std.ascii.toUpper(c);
    return std.meta.stringToEnum(model.Method, up[0..s.len]) orelse .GET;
}

const testing = std.testing;
const yaml = @import("../../../store/yaml.zig");

test "insomnia v4: parentId tree, headers/params/body/auth map to model" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{
        \\  "_type": "export", "__export_format": 4,
        \\  "resources": [
        \\    { "_id": "wrk_1", "_type": "workspace", "name": "My API" },
        \\    { "_id": "fld_1", "_type": "request_group", "parentId": "wrk_1", "name": "Users", "metaSortKey": -100 },
        \\    { "_id": "req_1", "_type": "request", "parentId": "fld_1", "name": "Get User", "method": "GET",
        \\      "url": "https://api/users/1",
        \\      "headers": [ {"name":"Accept","value":"application/json"}, {"name":"X-Debug","value":"1","disabled":true} ],
        \\      "parameters": [ {"name":"full","value":"true"} ],
        \\      "authentication": {"type":"bearer","token":"abc"} },
        \\    { "_id": "req_2", "_type": "request", "parentId": "wrk_1", "name": "Create", "method": "POST",
        \\      "url": "https://api/users",
        \\      "body": {"mimeType":"application/json","text":"{\"a\":1}"} }
        \\  ]
        \\}
    ;
    const root = try std.json.parseFromSliceLeaky(Value, a, src, .{});
    try testing.expect(is_insomnia(root));
    const r = try parse(a, root);

    try testing.expectEqualStrings("My API", r.name);
    try testing.expectEqual(@as(usize, 1), r.folders.len);
    try testing.expectEqual(@as(usize, 1), r.requests.len);

    const gu = r.folders[0].requests[0];
    try testing.expectEqualStrings("Get User", gu.name);
    try testing.expectEqual(model.Method.GET, gu.method);
    try testing.expectEqual(@as(usize, 2), gu.headers.len);
    try testing.expect(gu.headers[0].enabled and !gu.headers[1].enabled);
    try testing.expectEqualStrings("full", gu.params[0].key);
    try testing.expectEqual(model.Auth.Kind.bearer, gu.auth.kind);
    try testing.expectEqualStrings("abc", gu.auth.bearer_token);

    const cu = r.requests[0];
    try testing.expectEqual(model.Method.POST, cu.method);
    try testing.expectEqual(model.Body.Kind.json, cu.body.kind);
    try testing.expectEqualStrings("{\"a\":1}", cu.body.raw_text);
}

test "insomnia v5: nested collection from YAML" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\type: collection.insomnia.rest/5.0
        \\name: My API
        \\collection:
        \\  - name: Users
        \\    children:
        \\      - name: Get User
        \\        method: GET
        \\        url: https://api/users/1
        \\        headers:
        \\          - name: Accept
        \\            value: application/json
        \\        authentication:
        \\          type: bearer
        \\          token: abc
        \\  - name: Create
        \\    method: POST
        \\    url: https://api/users
        \\    body:
        \\      mimeType: application/json
        \\      text: '{"a":1}'
    ;
    const root = try yaml.parse(a, src);
    try testing.expect(is_insomnia(root));
    const r = try parse(a, root);

    try testing.expectEqualStrings("My API", r.name);
    try testing.expectEqual(@as(usize, 1), r.folders.len);
    try testing.expectEqual(@as(usize, 1), r.requests.len);

    const gu = r.folders[0].requests[0];
    try testing.expectEqualStrings("Get User", gu.name);
    try testing.expectEqualStrings("https://api/users/1", gu.url);
    try testing.expectEqual(model.Auth.Kind.bearer, gu.auth.kind);
    try testing.expectEqualStrings("abc", gu.auth.bearer_token);

    const cu = r.requests[0];
    try testing.expectEqual(model.Method.POST, cu.method);
    try testing.expectEqual(model.Body.Kind.json, cu.body.kind);
    try testing.expectEqualStrings("{\"a\":1}", cu.body.raw_text);
}

test "insomnia: a disabled or unknown auth sends nothing; empty inherits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{ "_type": "export", "__export_format": 4, "resources": [
        \\  {"_id": "wrk", "_type": "workspace", "name": "X"},
        \\  {"_id": "r1", "_type": "request", "parentId": "wrk", "name": "Off", "method": "GET", "url": "/a",
        \\   "authentication": {"type": "bearer", "token": "t", "disabled": true}},
        \\  {"_id": "r2", "_type": "request", "parentId": "wrk", "name": "Key", "method": "GET", "url": "/b",
        \\   "authentication": {"type": "apikey", "key": "k", "value": "v"}},
        \\  {"_id": "r3", "_type": "request", "parentId": "wrk", "name": "Parent", "method": "GET", "url": "/c",
        \\   "authentication": {}}
        \\] }
    ;
    const r = try parse(a, try std.json.parseFromSliceLeaky(Value, a, src, .{}));
    try std.testing.expectEqual(@as(usize, 3), r.requests.len);
    for (r.requests) |q| {
        const want: model.Auth.Kind = if (std.mem.eql(u8, q.name, "Parent")) .inherit else .none;
        try std.testing.expectEqual(want, q.auth.kind);
    }
}
