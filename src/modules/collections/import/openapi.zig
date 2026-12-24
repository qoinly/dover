const std = @import("std");
const model = @import("../../../model/root.zig");
const imp = @import("import.zig");
const jv = @import("jsonval.zig");

// OpenAPI 3 (Swagger) import. A spec describes an API rather than storing concrete requests,
// so this synthesizes one request per path+method: the URL is servers[0] + path, parameters
// split into query/header/path by their `in`, and a JSON body comes from the operation's
// example, else a skeleton from its requestBody schema. Operations are grouped into folders
// by their first tag. Accepts YAML or JSON (both arrive as a Value). Output lives in arena `a`.

const Value = jv.Value;
const Obj = jv.Obj;
const Array = std.json.Array;
const Error = std.mem.Allocator.Error;

const METHODS = [_][]const u8{ "get", "post", "put", "patch", "delete", "head", "options" };

pub fn is_openapi(root: Value) bool {
    if (root != .object) return false;
    const o = root.object;
    return (o.get("openapi") != null or o.get("swagger") != null) and o.get("paths") != null;
}

const Group = struct { name: []const u8, requests: std.ArrayList(model.Request) };

pub fn parse(a: std.mem.Allocator, root: Value) !imp.Imported {
    if (root != .object) return error.NotOpenAPI;
    const o = root.object;
    const paths = jv.obj(o, "paths") orelse return error.NotOpenAPI;
    const name = if (jv.obj(o, "info")) |info| (jv.str(info, "title") orelse "Imported API") else "Imported API";
    const base = base_url(o);

    var groups: std.ArrayList(Group) = .empty;
    var root_requests: std.ArrayList(model.Request) = .empty;

    var pit = paths.iterator();
    while (pit.next()) |pe| {
        if (pe.value_ptr.* != .object) continue;
        const item = pe.value_ptr.object;
        const shared = jv.array(item.get("parameters"));
        var mit = item.iterator();
        while (mit.next()) |me| {
            if (!is_method(me.key_ptr.*)) continue;
            if (me.value_ptr.* != .object) continue;
            const op = me.value_ptr.object;
            const req = try build_op(a, base, pe.key_ptr.*, me.key_ptr.*, op, shared);
            if (first_tag(op)) |tag| {
                try group_for(a, &groups, tag).append(a, req);
            } else try root_requests.append(a, req);
        }
    }

    var folders: std.ArrayList(model.Folder) = .empty;
    for (groups.items) |*g| try folders.append(a, .{ .id = "", .name = g.name, .requests = try g.requests.toOwnedSlice(a) });
    return .{ .name = name, .folders = try folders.toOwnedSlice(a), .requests = try root_requests.toOwnedSlice(a) };
}

fn base_url(o: Obj) []const u8 {
    const servers = jv.array(o.get("servers"));
    for (servers) |s| if (s == .object) return jv.str(s.object, "url") orelse continue;
    return "";
}

fn is_method(key: []const u8) bool {
    for (METHODS) |m| if (std.mem.eql(u8, m, key)) return true;
    return false;
}

fn first_tag(op: Obj) ?[]const u8 {
    for (jv.array(op.get("tags"))) |t| if (t == .string) return t.string;
    return null;
}

fn group_for(a: std.mem.Allocator, groups: *std.ArrayList(Group), name: []const u8) *std.ArrayList(model.Request) {
    for (groups.items) |*g| if (std.mem.eql(u8, g.name, name)) return &g.requests;
    groups.append(a, .{ .name = name, .requests = .empty }) catch {};
    return &groups.items[groups.items.len - 1].requests;
}

fn build_op(a: std.mem.Allocator, base: []const u8, path: []const u8, method: []const u8, op: Obj, shared: []const Value) Error!model.Request {
    var params: std.ArrayList(model.KeyValueEntry) = .empty;
    var headers: std.ArrayList(model.KeyValueEntry) = .empty;
    var path_vars: std.ArrayList(model.KeyValueEntry) = .empty;
    try add_params(a, shared, &params, &headers, &path_vars);
    try add_params(a, jv.array(op.get("parameters")), &params, &headers, &path_vars);
    return .{
        .id = "",
        .name = op_name(a, op, method, path),
        .method = parse_method(method),
        .url = try join_url(a, base, path),
        .params = try params.toOwnedSlice(a),
        .path_variables = try path_vars.toOwnedSlice(a),
        .headers = try headers.toOwnedSlice(a),
        .body = try map_body(a, op.get("requestBody")),
    };
}

fn op_name(a: std.mem.Allocator, op: Obj, method: []const u8, path: []const u8) []const u8 {
    if (jv.str(op, "summary")) |s| if (s.len > 0) return s;
    if (jv.str(op, "operationId")) |s| if (s.len > 0) return s;
    var up: [8]u8 = undefined;
    const n = @min(method.len, up.len);
    for (method[0..n], 0..) |c, i| up[i] = std.ascii.toUpper(c);
    return std.fmt.allocPrint(a, "{s} {s}", .{ up[0..n], path }) catch path;
}

fn add_params(
    a: std.mem.Allocator,
    list: []const Value,
    params: *std.ArrayList(model.KeyValueEntry),
    headers: *std.ArrayList(model.KeyValueEntry),
    path_vars: *std.ArrayList(model.KeyValueEntry),
) Error!void {
    for (list) |e| {
        if (e != .object) continue;
        const o = e.object;
        const nm = jv.str(o, "name") orelse continue;
        const where = jv.str(o, "in") orelse "query";
        const target = if (std.mem.eql(u8, where, "header")) headers else if (std.mem.eql(u8, where, "path")) path_vars else if (std.mem.eql(u8, where, "query")) params else continue;
        try target.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{target.items.len}) catch "",
            .key = nm,
            .value = param_value(a, o),
            .enabled = !(jv.boolean(o, "deprecated") orelse false),
        });
    }
}

fn param_value(a: std.mem.Allocator, o: Obj) []const u8 {
    if (o.get("example")) |ex| return value_text(a, ex);
    if (jv.obj(o, "schema")) |sc| {
        if (sc.get("example")) |ex| return value_text(a, ex);
        if (sc.get("default")) |ex| return value_text(a, ex);
    }
    return "";
}

fn map_body(a: std.mem.Allocator, v: ?Value) Error!model.Body {
    const rb = v orelse return .{};
    if (rb != .object) return .{};
    const content = jv.obj(rb.object, "content") orelse return .{};
    if (jv.obj(content, "application/json")) |mt| return try json_body(a, mt);
    if (jv.obj(content, "application/x-www-form-urlencoded")) |mt| return try form_body(a, mt);
    var it = content.iterator();
    while (it.next()) |e| if (e.value_ptr.* == .object) {
        if (try media_example(a, e.value_ptr.object)) |ex| return .{ .kind = .raw, .raw_text = value_text(a, ex) };
        return .{};
    };
    return .{};
}

fn json_body(a: std.mem.Allocator, mt: Obj) Error!model.Body {
    if (try media_example(a, mt)) |ex| return .{ .kind = .json, .raw_text = value_to_json(a, ex) };
    if (jv.obj(mt, "schema")) |sc| if (try schema_example(a, sc, 0)) |ex| return .{ .kind = .json, .raw_text = value_to_json(a, ex) };
    return .{ .kind = .json, .raw_text = "" };
}

// urlencoded body: one form row per schema property.
fn form_body(a: std.mem.Allocator, mt: Obj) Error!model.Body {
    var out: std.ArrayList(model.KeyValueEntry) = .empty;
    if (jv.obj(mt, "schema")) |sc| if (jv.obj(sc, "properties")) |props| {
        var it = props.iterator();
        while (it.next()) |e| try out.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{out.items.len}) catch "",
            .key = e.key_ptr.*,
            .value = "",
        });
    };
    return .{ .kind = .form, .form_entries = try out.toOwnedSlice(a) };
}

// The concrete example for a media type: `example`, else the first of `examples`.
fn media_example(a: std.mem.Allocator, mt: Obj) Error!?Value {
    _ = a;
    if (mt.get("example")) |e| return e;
    if (jv.obj(mt, "examples")) |exs| {
        var it = exs.iterator();
        while (it.next()) |e| if (e.value_ptr.* == .object) if (e.value_ptr.object.get("value")) |val| return val;
    }
    return null;
}

// A placeholder value tree from a JSON Schema: an object gets each property, an array one
// item, a primitive the zero of its type. Depth-capped against $ref cycles.
fn schema_example(a: std.mem.Allocator, sc: Obj, depth: usize) Error!?Value {
    if (depth > 6) return null;
    if (sc.get("example")) |e| return e;
    if (sc.get("default")) |e| return e;
    const props = jv.obj(sc, "properties");
    const type_str = jv.str(sc, "type") orelse (if (props != null) "object" else return null);
    if (std.mem.eql(u8, type_str, "object")) {
        var obj: Obj = .empty;
        if (props) |p| {
            var it = p.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != .object) continue;
                const sub = (try schema_example(a, e.value_ptr.object, depth + 1)) orelse Value{ .string = "" };
                try obj.put(a, e.key_ptr.*, sub);
            }
        }
        return .{ .object = obj };
    }
    if (std.mem.eql(u8, type_str, "array")) {
        var arr = Array.init(a);
        if (jv.obj(sc, "items")) |items| if (try schema_example(a, items, depth + 1)) |sub| try arr.append(sub);
        return .{ .array = arr };
    }
    if (std.mem.eql(u8, type_str, "integer") or std.mem.eql(u8, type_str, "number")) return .{ .integer = 0 };
    if (std.mem.eql(u8, type_str, "boolean")) return .{ .bool = false };
    return .{ .string = "" };
}

// A scalar Value as plain text; a structured one as JSON.
fn value_text(a: std.mem.Allocator, v: Value) []const u8 {
    return switch (v) {
        .object, .array => value_to_json(a, v),
        else => jv.as_str(a, v),
    };
}

fn value_to_json(a: std.mem.Allocator, v: Value) []const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var w: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    w.write(v) catch return "";
    return aw.toOwnedSlice() catch "";
}

// Slashes reconciled so base + path never doubles or drops the '/'.
fn join_url(a: std.mem.Allocator, base: []const u8, path: []const u8) Error![]const u8 {
    if (base.len == 0) return path;
    const b = std.mem.trimEnd(u8, base, "/");
    if (path.len == 0) return b;
    if (path[0] == '/') return std.fmt.allocPrint(a, "{s}{s}", .{ b, path });
    return std.fmt.allocPrint(a, "{s}/{s}", .{ b, path });
}

fn parse_method(s: []const u8) model.Method {
    var up: [12]u8 = undefined;
    if (s.len > up.len) return .GET;
    for (s, 0..) |c, i| up[i] = std.ascii.toUpper(c);
    return std.meta.stringToEnum(model.Method, up[0..s.len]) orelse .GET;
}

const testing = std.testing;
const yaml = @import("../../../store/yaml.zig");

test "openapi yaml: paths become requests grouped by tag, params split, body from schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\openapi: 3.0.0
        \\info:
        \\  title: Pet API
        \\servers:
        \\  - url: https://api.pets.com/v1/
        \\paths:
        \\  /pets:
        \\    get:
        \\      summary: List pets
        \\      tags: [pets]
        \\      parameters:
        \\        - name: limit
        \\          in: query
        \\          schema:
        \\            type: integer
        \\            default: 20
        \\    post:
        \\      summary: Create pet
        \\      tags: [pets]
        \\      requestBody:
        \\        content:
        \\          application/json:
        \\            schema:
        \\              type: object
        \\              properties:
        \\                name:
        \\                  type: string
        \\                age:
        \\                  type: integer
        \\  /pets/{id}:
        \\    get:
        \\      operationId: getPet
        \\      parameters:
        \\        - name: id
        \\          in: path
        \\          required: true
    ;
    const root = try yaml.parse(a, src);
    try testing.expect(is_openapi(root));
    const r = try parse(a, root);

    try testing.expectEqualStrings("Pet API", r.name);
    try testing.expectEqual(@as(usize, 1), r.folders.len); // "pets" tag
    try testing.expectEqualStrings("pets", r.folders[0].name);
    try testing.expectEqual(@as(usize, 2), r.folders[0].requests.len);
    try testing.expectEqual(@as(usize, 1), r.requests.len); // untagged getPet at root

    const list = r.folders[0].requests[0];
    try testing.expectEqualStrings("List pets", list.name);
    try testing.expectEqual(model.Method.GET, list.method);
    try testing.expectEqualStrings("https://api.pets.com/v1/pets", list.url);
    try testing.expectEqual(@as(usize, 1), list.params.len);
    try testing.expectEqualStrings("limit", list.params[0].key);
    try testing.expectEqualStrings("20", list.params[0].value);

    const create = r.folders[0].requests[1];
    try testing.expectEqual(model.Body.Kind.json, create.body.kind);
    try testing.expect(std.mem.indexOf(u8, create.body.raw_text, "\"name\"") != null);
    try testing.expect(std.mem.indexOf(u8, create.body.raw_text, "\"age\"") != null);

    const get_pet = r.requests[0];
    try testing.expectEqualStrings("getPet", get_pet.name);
    try testing.expectEqualStrings("https://api.pets.com/v1/pets/{id}", get_pet.url);
    try testing.expectEqual(@as(usize, 1), get_pet.path_variables.len);
    try testing.expectEqualStrings("id", get_pet.path_variables[0].key);
}
