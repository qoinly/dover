const std = @import("std");
const model = @import("../../../model/root.zig");
const yaml = @import("../../../store/yaml.zig");

// A collection subtree as Insomnia, in both export shapes: v4 (JSON, still the most common
// Insomnia export) flattens the tree into a `resources` array linked by parentId; v5 (YAML,
// the current git-native format) keeps a nested `collection` of items with `children`. Both
// are lossy: examples and saved responses have no Insomnia equivalent and are dropped.

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Array = std.json.Array;
const Stringify = std.json.Stringify;
const Err = Stringify.Error || std.mem.Allocator.Error;
const ROOT = "wrk_root";

// Insomnia has no auth on the collection itself, so `root_auth` moves down onto the top-level
// folders and requests that inherit; deeper ones keep inheriting from their folder.
const Top = struct { folders: []const model.Folder, requests: []const model.Request };

fn push_down(a: std.mem.Allocator, root_auth: model.Auth, folders: []const model.Folder, requests: []const model.Request) !Top {
    if (root_auth.kind == .inherit) return .{ .folders = folders, .requests = requests };
    const fs = try a.dupe(model.Folder, folders);
    for (fs) |*f| if (f.auth.kind == .inherit) {
        f.auth = root_auth;
    };
    const rs = try a.dupe(model.Request, requests);
    for (rs) |*r| if (r.auth.kind == .inherit) {
        r.auth = root_auth;
    };
    return .{ .folders = fs, .requests = rs };
}

pub fn collection_bundle_v4(a: std.mem.Allocator, name: []const u8, root_auth: model.Auth, folders_in: []const model.Folder, requests_in: []const model.Request) ![]u8 {
    const top = try push_down(a, root_auth, folders_in, requests_in);
    const folders = top.folders;
    const requests = top.requests;
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var w: Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    try w.beginObject();
    try w.objectField("_type");
    try w.write("export");
    try w.objectField("__export_format");
    try w.write(@as(i64, 4));
    try w.objectField("__export_source");
    try w.write("dover");
    try w.objectField("resources");
    try w.beginArray();
    try emit_workspace(&w, name);
    var seq: i64 = 0;
    try emit_children(&w, a, &seq, folders, requests, ROOT);
    try w.endArray();
    try w.endObject();
    return aw.toOwnedSlice();
}

fn emit_workspace(w: *Stringify, name: []const u8) !void {
    try w.beginObject();
    try w.objectField("_id");
    try w.write(ROOT);
    try w.objectField("_type");
    try w.write("workspace");
    try w.objectField("name");
    try w.write(name);
    try w.endObject();
}

fn emit_children(w: *Stringify, a: std.mem.Allocator, seq: *i64, folders: []const model.Folder, requests: []const model.Request, parent: []const u8) Err!void {
    for (folders) |f| {
        const id = try std.fmt.allocPrint(a, "fld_{d}", .{seq.*});
        try emit_group(w, id, parent, f.name, f.auth, seq.*);
        seq.* += 1;
        try emit_children(w, a, seq, f.folders, f.requests, id);
    }
    for (requests) |r| {
        const id = try std.fmt.allocPrint(a, "req_{d}", .{seq.*});
        try emit_request(w, id, parent, r, seq.*);
        seq.* += 1;
    }
}

fn emit_group(w: *Stringify, id: []const u8, parent: []const u8, name: []const u8, auth: model.Auth, sort: i64) !void {
    try w.beginObject();
    try w.objectField("_id");
    try w.write(id);
    try w.objectField("_type");
    try w.write("request_group");
    try w.objectField("parentId");
    try w.write(parent);
    try w.objectField("name");
    try w.write(name);
    try w.objectField("metaSortKey");
    try w.write(sort);
    if (auth.kind != .inherit) try emit_auth(w, auth);
    try w.endObject();
}

fn emit_request(w: *Stringify, id: []const u8, parent: []const u8, r: model.Request, sort: i64) !void {
    try w.beginObject();
    try w.objectField("_id");
    try w.write(id);
    try w.objectField("_type");
    try w.write("request");
    try w.objectField("parentId");
    try w.write(parent);
    try w.objectField("name");
    try w.write(r.name);
    try w.objectField("method");
    try w.write(@tagName(r.method));
    try w.objectField("url");
    try w.write(r.url);
    try w.objectField("metaSortKey");
    try w.write(sort);
    if (r.headers.len > 0) {
        try w.objectField("headers");
        try emit_kvs(w, r.headers);
    }
    if (r.params.len > 0) {
        try w.objectField("parameters");
        try emit_kvs(w, r.params);
    }
    try emit_body(w, r.body);
    try emit_auth(w, r.auth);
    if (r.script.pre_request.len > 0) {
        try w.objectField("preRequestScript");
        try w.write(r.script.pre_request);
    }
    if (r.script.post_response.len > 0) {
        try w.objectField("afterResponseScript");
        try w.write(r.script.post_response);
    }
    try w.endObject();
}

fn emit_body(w: *Stringify, b: model.Body) !void {
    try w.objectField("body");
    switch (b.kind) {
        .none => {
            try w.beginObject();
            try w.endObject();
        },
        .json => {
            try w.beginObject();
            try w.objectField("mimeType");
            try w.write("application/json");
            try w.objectField("text");
            try w.write(b.raw_text);
            try w.endObject();
        },
        .raw => {
            try w.beginObject();
            try w.objectField("mimeType");
            try w.write("text/plain");
            try w.objectField("text");
            try w.write(b.raw_text);
            try w.endObject();
        },
        .form, .multipart => {
            try w.beginObject();
            try w.objectField("mimeType");
            try w.write("application/x-www-form-urlencoded");
            try w.objectField("params");
            try emit_kvs(w, b.form_entries);
            try w.endObject();
        },
    }
}

// An empty authentication is Insomnia's inherit; none is written as its own type.
fn emit_auth(w: *Stringify, auth: model.Auth) !void {
    try w.objectField("authentication");
    switch (auth.kind) {
        .inherit => {
            try w.beginObject();
            try w.endObject();
        },
        .none => {
            try w.beginObject();
            try w.objectField("type");
            try w.write("none");
            try w.endObject();
        },
        .bearer => {
            try w.beginObject();
            try w.objectField("type");
            try w.write("bearer");
            try w.objectField("token");
            try w.write(auth.bearer_token);
            try w.endObject();
        },
        .basic => {
            try w.beginObject();
            try w.objectField("type");
            try w.write("basic");
            try w.objectField("username");
            try w.write(auth.basic_username);
            try w.objectField("password");
            try w.write(auth.basic_password);
            try w.endObject();
        },
    }
}

// [{name, value, disabled}]: disabled is the inverse of Dover's enabled.
fn emit_kvs(w: *Stringify, kvs: []const model.KeyValueEntry) !void {
    try w.beginArray();
    for (kvs) |kv| {
        try w.beginObject();
        try w.objectField("name");
        try w.write(kv.key);
        try w.objectField("value");
        try w.write(kv.value);
        if (!kv.enabled) {
            try w.objectField("disabled");
            try w.write(true);
        }
        try w.endObject();
    }
    try w.endArray();
}

pub fn collection_bundle_v5(a: std.mem.Allocator, name: []const u8, root_auth: model.Auth, folders_in: []const model.Folder, requests_in: []const model.Request) ![]u8 {
    const top = try push_down(a, root_auth, folders_in, requests_in);
    const folders = top.folders;
    const requests = top.requests;
    var root: ObjectMap = .empty;
    try root.put(a, "type", s("collection.insomnia.rest/5.0"));
    try root.put(a, "name", s(name));
    try root.put(a, "meta", try meta(a, "wrk", 0));
    var seq: i64 = 0;
    try root.put(a, "collection", try build_items(a, folders, requests, &seq));
    return yaml.stringify(a, .{ .object = root });
}

fn build_items(a: std.mem.Allocator, folders: []const model.Folder, requests: []const model.Request, seq: *i64) Err!Value {
    var arr = Array.init(a);
    for (folders) |f| {
        var item: ObjectMap = .empty;
        try item.put(a, "name", s(f.name));
        try item.put(a, "meta", try meta(a, "fld", seq.*));
        seq.* += 1;
        if (f.auth.kind != .inherit) try item.put(a, "authentication", try build_auth_v5(a, f.auth));
        try item.put(a, "children", try build_items(a, f.folders, f.requests, seq));
        try arr.append(.{ .object = item });
    }
    for (requests) |r| try arr.append(try build_request(a, r, seq));
    return .{ .array = arr };
}

fn build_request(a: std.mem.Allocator, r: model.Request, seq: *i64) Err!Value {
    var item: ObjectMap = .empty;
    try item.put(a, "url", s(r.url));
    try item.put(a, "name", s(r.name));
    try item.put(a, "meta", try meta(a, "req", seq.*));
    seq.* += 1;
    try item.put(a, "method", s(@tagName(r.method)));
    if (r.headers.len > 0) try item.put(a, "headers", try build_kvs_v5(a, r.headers));
    if (r.params.len > 0) try item.put(a, "parameters", try build_kvs_v5(a, r.params));
    if (r.body.kind != .none) try item.put(a, "body", try build_body_v5(a, r.body));
    if (r.auth.kind != .inherit) try item.put(a, "authentication", try build_auth_v5(a, r.auth));
    if (r.script.pre_request.len > 0) try item.put(a, "preRequestScript", s(r.script.pre_request));
    if (r.script.post_response.len > 0) try item.put(a, "afterResponseScript", s(r.script.post_response));
    return .{ .object = item };
}

fn meta(a: std.mem.Allocator, comptime kind: []const u8, seq: i64) Err!Value {
    var m: ObjectMap = .empty;
    try m.put(a, "id", s(try std.fmt.allocPrint(a, kind ++ "_{d}", .{seq})));
    try m.put(a, "sortKey", .{ .integer = seq });
    return .{ .object = m };
}

fn build_kvs_v5(a: std.mem.Allocator, kvs: []const model.KeyValueEntry) Err!Value {
    var arr = Array.init(a);
    for (kvs) |kv| {
        var o: ObjectMap = .empty;
        try o.put(a, "name", s(kv.key));
        try o.put(a, "value", s(kv.value));
        if (!kv.enabled) try o.put(a, "disabled", .{ .bool = true });
        try arr.append(.{ .object = o });
    }
    return .{ .array = arr };
}

fn build_body_v5(a: std.mem.Allocator, b: model.Body) Err!Value {
    var o: ObjectMap = .empty;
    switch (b.kind) {
        .none => {},
        .json => {
            try o.put(a, "mimeType", s("application/json"));
            try o.put(a, "text", s(b.raw_text));
        },
        .raw => {
            try o.put(a, "mimeType", s("text/plain"));
            try o.put(a, "text", s(b.raw_text));
        },
        .form, .multipart => {
            try o.put(a, "mimeType", s("application/x-www-form-urlencoded"));
            try o.put(a, "params", try build_kvs_v5(a, b.form_entries));
        },
    }
    return .{ .object = o };
}

fn build_auth_v5(a: std.mem.Allocator, auth: model.Auth) Err!Value {
    var o: ObjectMap = .empty;
    switch (auth.kind) {
        .inherit => {},
        .none => try o.put(a, "type", s("none")),
        .bearer => {
            try o.put(a, "type", s("bearer"));
            try o.put(a, "token", s(auth.bearer_token));
        },
        .basic => {
            try o.put(a, "type", s("basic"));
            try o.put(a, "username", s(auth.basic_username));
            try o.put(a, "password", s(auth.basic_password));
        },
    }
    return .{ .object = o };
}

fn s(x: []const u8) Value {
    return .{ .string = x };
}

const testing = std.testing;
const import_insomnia = @import("../import/insomnia.zig");

test "insomnia v4 export round trips through the insomnia importer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const requests = [_]model.Request{.{
        .id = "r1",
        .name = "Create",
        .method = .POST,
        .url = "https://api/users",
        .params = &.{.{ .id = "0", .key = "dry", .value = "1", .enabled = false }},
        .headers = &.{.{ .id = "0", .key = "Accept", .value = "application/json" }},
        .body = .{ .kind = .json, .raw_text = "{\"a\":1}" },
        .auth = .{ .kind = .bearer, .bearer_token = "{{token}}" },
        .script = .{ .pre_request = "console.log(1)" },
    }};
    const folders = [_]model.Folder{.{ .id = "f1", .name = "Users", .requests = &requests }};

    const json = try collection_bundle_v4(a, "My API", .{}, &folders, &.{});
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try testing.expect(import_insomnia.is_insomnia(root));
    const back = try import_insomnia.parse(a, root);

    try testing.expectEqualStrings("My API", back.name);
    try testing.expectEqual(@as(usize, 1), back.folders.len);
    const req = back.folders[0].requests[0];
    try testing.expectEqualStrings("Create", req.name);
    try testing.expectEqual(model.Method.POST, req.method);
    try testing.expectEqualStrings("https://api/users", req.url);
    try testing.expectEqual(model.Body.Kind.json, req.body.kind);
    try testing.expectEqualStrings("{\"a\":1}", req.body.raw_text);
    try testing.expectEqual(model.Auth.Kind.bearer, req.auth.kind);
    try testing.expectEqualStrings("{{token}}", req.auth.bearer_token);
    try testing.expectEqualStrings("console.log(1)", req.script.pre_request);
    try testing.expect(!req.params[0].enabled);
}

test "insomnia v5 export is YAML that round trips through the v5 importer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const requests = [_]model.Request{.{
        .id = "r1",
        .name = "Create",
        .method = .POST,
        .url = "https://api/users",
        .headers = &.{.{ .id = "0", .key = "Accept", .value = "application/json" }},
        .body = .{ .kind = .json, .raw_text = "{\"a\":1}" },
        .auth = .{ .kind = .bearer, .bearer_token = "{{token}}" },
    }};
    const folders = [_]model.Folder{.{ .id = "f1", .name = "Users", .requests = &requests }};

    const doc = try collection_bundle_v5(a, "My API", .{}, &folders, &.{});
    try testing.expect(std.mem.indexOf(u8, doc, "collection.insomnia.rest/5.0") != null); // real v5 marker
    const root = try yaml.parse(a, doc);
    try testing.expect(import_insomnia.is_insomnia(root));
    const back = try import_insomnia.parse(a, root);

    try testing.expectEqualStrings("My API", back.name);
    try testing.expectEqual(@as(usize, 1), back.folders.len);
    const req = back.folders[0].requests[0];
    try testing.expectEqualStrings("Create", req.name);
    try testing.expectEqual(model.Method.POST, req.method);
    try testing.expectEqual(model.Body.Kind.json, req.body.kind);
    try testing.expectEqualStrings("{\"a\":1}", req.body.raw_text);
    try testing.expectEqual(model.Auth.Kind.bearer, req.auth.kind);
    try testing.expectEqualStrings("{{token}}", req.auth.bearer_token);
    try testing.expectEqualStrings("application/json", req.headers[0].value);
}

// A tree exercising every auth placement: the collection's own, a folder that sets one, a
// folder that inherits, and requests that inherit or say none.
fn auth_tree() struct { root: model.Auth, folders: [2]model.Folder, requests: [1]model.Request } {
    const inner = &[_]model.Request{
        .{ .id = "r1", .name = "Inherits", .method = .GET, .url = "/a" },
        .{ .id = "r2", .name = "Open", .method = .GET, .url = "/b", .auth = .{ .kind = .none } },
    };
    return .{
        .root = .{ .kind = .bearer, .bearer_token = "{{token}}" },
        .folders = .{
            .{ .id = "f1", .name = "Admin", .auth = .{ .kind = .basic, .basic_username = "ann", .basic_password = "{{pw}}" }, .requests = inner },
            .{ .id = "f2", .name = "Plain", .requests = inner },
        },
        .requests = .{.{ .id = "r3", .name = "Top", .method = .GET, .url = "/c" }},
    };
}

test "auth: Insomnia has no collection auth, so it moves onto what inherits at the top" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = auth_tree();
    const json = try collection_bundle_v4(a, "API", t.root, &t.folders, &t.requests);
    const back = try import_insomnia.parse(a, try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}));
    try testing.expectEqual(model.Auth.Kind.basic, back.folders[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.bearer, back.folders[1].auth.kind); // took the collection's
    try testing.expectEqual(model.Auth.Kind.bearer, back.requests[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.inherit, back.folders[0].requests[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.none, back.folders[0].requests[1].auth.kind);

    const doc = try collection_bundle_v5(a, "API", t.root, &t.folders, &t.requests);
    const back5 = try import_insomnia.parse(a, try yaml.parse(a, doc));
    try testing.expectEqual(model.Auth.Kind.basic, back5.folders[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.bearer, back5.folders[1].auth.kind);
    try testing.expectEqual(model.Auth.Kind.inherit, back5.folders[0].requests[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.none, back5.folders[0].requests[1].auth.kind);
}
