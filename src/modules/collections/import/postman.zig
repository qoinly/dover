const std = @import("std");
const model = @import("../../../model/root.zig");
const imp = @import("import.zig");

// Postman Collection Format v2.1 (and the compatible v2.0) import. Anything without a Dover
// equivalent (file bodies, api-key/oauth auth, multipart file parts) is dropped rather than
// failing the whole import. Output slices live in the caller's arena `a`, alongside the
// parsed JSON they borrow.

const Value = std.json.Value;
const Obj = std.json.ObjectMap;

pub fn parse(a: std.mem.Allocator, root: Value) !imp.Imported {
    if (root != .object) return error.NotPostman;
    const obj = root.object;
    const name = if (get_obj(obj, "info")) |info| (get_str(info, "name") orelse "Imported Collection") else "Imported Collection";
    var folders: std.ArrayList(model.Folder) = .empty;
    var requests: std.ArrayList(model.Request) = .empty;
    try map_items(a, arr(obj.get("item")), &folders, &requests);
    return .{
        .name = name,
        .folders = try folders.toOwnedSlice(a),
        .requests = try requests.toOwnedSlice(a),
        .auth = map_auth(obj.get("auth")),
    };
}

// An item with a nested `item` array is a folder; one with a `request` is a request.
fn map_items(a: std.mem.Allocator, items: []const Value, folders: *std.ArrayList(model.Folder), requests: *std.ArrayList(model.Request)) !void {
    for (items) |it| {
        if (it != .object) continue;
        const io = it.object;
        const iname = get_str(io, "name") orelse "";
        if (io.get("item")) |sub| {
            if (sub == .array) {
                var sub_folders: std.ArrayList(model.Folder) = .empty;
                var sub_requests: std.ArrayList(model.Request) = .empty;
                try map_items(a, sub.array.items, &sub_folders, &sub_requests);
                try folders.append(a, .{
                    .id = "",
                    .name = iname,
                    .folders = try sub_folders.toOwnedSlice(a),
                    .requests = try sub_requests.toOwnedSlice(a),
                    .auth = map_auth(io.get("auth")),
                });
                continue;
            }
        }
        if (io.get("request") != null) try requests.append(a, try map_request(a, io));
    }
}

fn map_request(a: std.mem.Allocator, io: Obj) !model.Request {
    const req = io.get("request").?;
    if (req == .string) return .{ .id = "", .name = get_str(io, "name") orelse "", .method = .GET, .url = req.string };
    if (req != .object) return .{ .id = "", .name = get_str(io, "name") orelse "", .method = .GET, .url = "" };
    const ro = req.object;
    return .{
        .id = "",
        .name = get_str(io, "name") orelse "",
        .method = parse_method(get_str(ro, "method") orelse "GET"),
        .url = map_url(ro.get("url")),
        .params = try map_kv(a, url_query(ro.get("url"))),
        .headers = try map_kv(a, arr(ro.get("header"))),
        .body = try map_body(a, ro.get("body")),
        .auth = map_auth(ro.get("auth")),
        .script = map_script(a, arr(io.get("event"))),
    };
}

// url is either a raw string or an object with a `raw` field (+ host/path/query).
fn map_url(v: ?Value) []const u8 {
    const u = v orelse return "";
    return switch (u) {
        .string => |s| s,
        .object => |o| get_str(o, "raw") orelse "",
        else => "",
    };
}

fn url_query(v: ?Value) []const Value {
    const u = v orelse return &.{};
    if (u == .object) return arr(u.object.get("query"));
    return &.{};
}

// A `[{key,value,disabled}]` list as KeyValueEntry[]. The index is the id (unique within
// the set, which is all the overflow-recovery match needs).
fn map_kv(a: std.mem.Allocator, list: []const Value) ![]const model.KeyValueEntry {
    var out: std.ArrayList(model.KeyValueEntry) = .empty;
    for (list, 0..) |e, i| {
        if (e != .object) continue;
        const o = e.object;
        try out.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{i}) catch "",
            .key = get_str(o, "key") orelse "",
            .value = get_str(o, "value") orelse "",
            .enabled = !(get_bool(o, "disabled") orelse false),
        });
    }
    return out.toOwnedSlice(a);
}

fn map_body(a: std.mem.Allocator, v: ?Value) !model.Body {
    const b = v orelse return .{};
    if (b != .object) return .{};
    const o = b.object;
    const mode = get_str(o, "mode") orelse return .{};
    if (std.mem.eql(u8, mode, "raw")) {
        const raw = get_str(o, "raw") orelse "";
        return .{ .kind = if (raw_is_json(o)) .json else .raw, .raw_text = raw };
    }
    if (std.mem.eql(u8, mode, "urlencoded")) return .{ .kind = .form, .form_entries = try map_kv(a, arr(o.get("urlencoded"))) };
    // formdata is multipart; keep the key/value parts, drop file parts (no Dover equivalent).
    if (std.mem.eql(u8, mode, "formdata")) return .{ .kind = .form, .form_entries = try map_kv(a, arr(o.get("formdata"))) };
    return .{}; // file, graphql and none map to none
}

// body.options.raw.language == "json" marks a JSON raw body.
fn raw_is_json(body: Obj) bool {
    const opts = get_obj(body, "options") orelse return false;
    const raw = get_obj(opts, "raw") orelse return false;
    const lang = get_str(raw, "language") orelse return false;
    return std.mem.eql(u8, lang, "json");
}

// auth {type, bearer:[{key,value}], basic:[{key,value}]}. Only bearer/basic map. No auth (or
// null) is Postman's inherit-from-parent.
fn map_auth(v: ?Value) model.Auth {
    const av = v orelse return .{};
    if (av != .object) return .{};
    const o = av.object;
    const t = get_str(o, "type") orelse return .{};
    if (std.mem.eql(u8, t, "inherit")) return .{};
    if (std.mem.eql(u8, t, "bearer")) return .{ .kind = .bearer, .bearer_token = auth_val(arr(o.get("bearer")), "token") };
    if (std.mem.eql(u8, t, "basic")) return .{
        .kind = .basic,
        .basic_username = auth_val(arr(o.get("basic")), "username"),
        .basic_password = auth_val(arr(o.get("basic")), "password"),
    };
    // noauth, apikey, oauth2 and the rest send nothing; inheriting instead could send the
    // parent's credential where the source meant another scheme.
    return .{ .kind = .none };
}

// Postman stores auth params as [{key:"token", value:"..."}]; pull one out by key.
fn auth_val(list: []const Value, key: []const u8) []const u8 {
    for (list) |e| {
        if (e != .object) continue;
        if (get_str(e.object, "key")) |k| if (std.mem.eql(u8, k, key)) return get_str(e.object, "value") orelse "";
    }
    return "";
}

// event:[{listen:"prerequest"|"test", script:{exec:[lines]}}] as pre/post script text.
fn map_script(a: std.mem.Allocator, events: []const Value) model.Script {
    var out: model.Script = .{};
    for (events) |ev| {
        if (ev != .object) continue;
        const listen = get_str(ev.object, "listen") orelse continue;
        const script = get_obj(ev.object, "script") orelse continue;
        const text = join_lines(a, arr(script.get("exec"))) catch continue;
        if (std.mem.eql(u8, listen, "prerequest")) out.pre_request = text;
        if (std.mem.eql(u8, listen, "test")) out.post_response = text;
    }
    return out;
}

fn join_lines(a: std.mem.Allocator, lines: []const Value) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (lines, 0..) |l, i| {
        if (l != .string) continue;
        if (i > 0) try buf.append(a, '\n');
        try buf.appendSlice(a, l.string);
    }
    return buf.toOwnedSlice(a);
}

fn parse_method(s: []const u8) model.Method {
    var up: [12]u8 = undefined;
    if (s.len > up.len) return .GET;
    for (s, 0..) |c, i| up[i] = std.ascii.toUpper(c);
    return std.meta.stringToEnum(model.Method, up[0..s.len]) orelse .GET;
}

fn get_str(o: Obj, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}
fn get_bool(o: Obj, key: []const u8) ?bool {
    const v = o.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}
fn get_obj(o: Obj, key: []const u8) ?Obj {
    const v = o.get(key) orelse return null;
    return if (v == .object) v.object else null;
}
fn arr(v: ?Value) []const Value {
    const x = v orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}

test "postman v2.1: folders, headers, params, body, auth, scripts map to model" {
    const src =
        \\{
        \\  "info": { "name": "My API", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json" },
        \\  "item": [
        \\    { "name": "Users", "item": [
        \\      { "name": "Get User",
        \\        "request": {
        \\          "method": "get",
        \\          "header": [ {"key":"Accept","value":"application/json"}, {"key":"X-Debug","value":"1","disabled":true} ],
        \\          "url": { "raw": "https://api/users/1?full=true", "query": [ {"key":"full","value":"true"} ] },
        \\          "auth": { "type": "bearer", "bearer": [ {"key":"token","value":"abc"} ] }
        \\        },
        \\        "event": [ {"listen":"prerequest","script":{"exec":["console.log('a')","console.log('b')"]}} ]
        \\      }
        \\    ] },
        \\    { "name": "Create User",
        \\      "request": { "method": "POST", "url": "https://api/users",
        \\        "body": {"mode":"raw","raw":"{\"a\":1}","options":{"raw":{"language":"json"}}} } }
        \\  ]
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, a, src, .{});
    const r = try parse(a, root);

    try std.testing.expectEqualStrings("My API", r.name);
    try std.testing.expectEqual(@as(usize, 1), r.folders.len);
    try std.testing.expectEqual(@as(usize, 1), r.requests.len); // Create User at root

    const fld = r.folders[0];
    try std.testing.expectEqualStrings("Users", fld.name);
    try std.testing.expectEqual(@as(usize, 1), fld.requests.len);
    const gu = fld.requests[0];
    try std.testing.expectEqualStrings("Get User", gu.name);
    try std.testing.expectEqual(model.Method.GET, gu.method);
    try std.testing.expectEqualStrings("https://api/users/1?full=true", gu.url);
    try std.testing.expectEqual(@as(usize, 2), gu.headers.len);
    try std.testing.expect(gu.headers[0].enabled and !gu.headers[1].enabled);
    try std.testing.expectEqual(@as(usize, 1), gu.params.len);
    try std.testing.expectEqualStrings("full", gu.params[0].key);
    try std.testing.expectEqual(model.Auth.Kind.bearer, gu.auth.kind);
    try std.testing.expectEqualStrings("abc", gu.auth.bearer_token);
    try std.testing.expectEqualStrings("console.log('a')\nconsole.log('b')", gu.script.pre_request);

    const cu = r.requests[0];
    try std.testing.expectEqual(model.Method.POST, cu.method);
    try std.testing.expectEqualStrings("https://api/users", cu.url);
    try std.testing.expectEqual(model.Body.Kind.json, cu.body.kind);
    try std.testing.expectEqualStrings("{\"a\":1}", cu.body.raw_text);
}

test "postman: a scheme Dover lacks sends nothing, never the parent's; no auth inherits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{ "info": {"name": "X"}, "auth": {"type": "bearer", "bearer": [{"key":"token","value":"t"}]},
        \\  "item": [
        \\    {"name": "Key", "request": {"method": "GET", "url": "/a", "auth": {"type": "apikey"}}},
        \\    {"name": "OAuth", "request": {"method": "GET", "url": "/b", "auth": {"type": "oauth2"}}},
        \\    {"name": "Off", "request": {"method": "GET", "url": "/c", "auth": {"type": "noauth"}}},
        \\    {"name": "Parent", "request": {"method": "GET", "url": "/d"}}
        \\  ] }
    ;
    const r = try parse(a, try std.json.parseFromSliceLeaky(Value, a, src, .{}));
    try std.testing.expectEqual(model.Auth.Kind.bearer, r.auth.kind);
    try std.testing.expectEqual(model.Auth.Kind.none, r.requests[0].auth.kind);
    try std.testing.expectEqual(model.Auth.Kind.none, r.requests[1].auth.kind);
    try std.testing.expectEqual(model.Auth.Kind.none, r.requests[2].auth.kind);
    try std.testing.expectEqual(model.Auth.Kind.inherit, r.requests[3].auth.kind);
}
