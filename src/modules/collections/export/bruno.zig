const std = @import("std");
const model = @import("../../../model/root.zig");
const url_query = @import("../../../model/url_query.zig");

// A collection subtree as Bruno collection JSON (the "Export Collection" shape, the inverse
// of import/bruno.zig's JSON path): a nested `items` tree of http/folder entries. Lossy:
// examples and saved responses are dropped.

const Stringify = std.json.Stringify;
const Err = Stringify.Error;

pub fn collection_bundle(a: std.mem.Allocator, name: []const u8, root_auth: model.Auth, folders: []const model.Folder, requests: []const model.Request) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var w: Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    try w.beginObject();
    try w.objectField("name");
    try w.write(name);
    try w.objectField("version");
    try w.write("1");
    try w.objectField("items");
    try emit_items(&w, folders, requests);
    try emit_root(&w, root_auth);
    try w.endObject();
    return aw.toOwnedSlice();
}

fn emit_items(w: *Stringify, folders: []const model.Folder, requests: []const model.Request) Err!void {
    try w.beginArray();
    var seq: i64 = 1;
    for (folders) |f| {
        try emit_folder(w, f, seq);
        seq += 1;
    }
    for (requests) |r| {
        try emit_request(w, r, seq);
        seq += 1;
    }
    try w.endArray();
}

fn emit_folder(w: *Stringify, f: model.Folder, seq: i64) !void {
    try w.beginObject();
    try w.objectField("type");
    try w.write("folder");
    try w.objectField("name");
    try w.write(f.name);
    try w.objectField("seq");
    try w.write(seq);
    try w.objectField("items");
    try emit_items(w, f.folders, f.requests);
    try emit_root(w, f.auth);
    try w.endObject();
}

// A collection's or folder's own auth, as Bruno keeps it: `root.request.auth`.
fn emit_root(w: *Stringify, auth: model.Auth) !void {
    if (auth.kind == .inherit) return;
    try w.objectField("root");
    try w.beginObject();
    try w.objectField("request");
    try w.beginObject();
    try w.objectField("auth");
    try emit_auth(w, auth);
    try w.endObject();
    try w.endObject();
}

fn emit_request(w: *Stringify, r: model.Request, seq: i64) !void {
    try w.beginObject();
    try w.objectField("type");
    try w.write("http");
    try w.objectField("name");
    try w.write(r.name);
    try w.objectField("seq");
    try w.write(seq);
    try w.objectField("request");
    try w.beginObject();
    try w.objectField("url");
    // Bruno's URL carries the query its params list holds, as Bruno writes it.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    try w.write(url_query.full(scratch.allocator(), r.url, r.params) catch r.url);
    try w.objectField("method");
    try w.write(@tagName(r.method));
    try w.objectField("headers");
    try emit_kvs(w, r.headers);
    try w.objectField("params");
    try emit_params(w, r.params, r.path_variables);
    try w.objectField("body");
    try emit_body(w, r.body);
    try w.objectField("auth");
    try emit_auth(w, r.auth);
    try emit_script(w, r.script);
    try w.endObject();
    try w.endObject();
}

fn emit_params(w: *Stringify, params: []const model.KeyValueEntry, path_vars: []const model.KeyValueEntry) !void {
    try w.beginArray();
    for (params) |p| try emit_param(w, p, "query");
    for (path_vars) |p| try emit_param(w, p, "path");
    try w.endArray();
}

fn emit_param(w: *Stringify, kv: model.KeyValueEntry, kind: []const u8) !void {
    try w.beginObject();
    try w.objectField("name");
    try w.write(kv.key);
    try w.objectField("value");
    try w.write(kv.value);
    try w.objectField("type");
    try w.write(kind);
    try w.objectField("enabled");
    try w.write(kv.enabled);
    try w.endObject();
}

fn emit_kvs(w: *Stringify, kvs: []const model.KeyValueEntry) !void {
    try w.beginArray();
    for (kvs) |kv| {
        try w.beginObject();
        try w.objectField("name");
        try w.write(kv.key);
        try w.objectField("value");
        try w.write(kv.value);
        try w.objectField("enabled");
        try w.write(kv.enabled);
        try w.endObject();
    }
    try w.endArray();
}

fn emit_body(w: *Stringify, b: model.Body) !void {
    try w.beginObject();
    try w.objectField("mode");
    switch (b.kind) {
        .none => try w.write("none"),
        .json => {
            try w.write("json");
            try w.objectField("json");
            try w.write(b.raw_text);
        },
        .raw => {
            try w.write("text");
            try w.objectField("text");
            try w.write(b.raw_text);
        },
        .form, .multipart => {
            try w.write("formUrlEncoded");
            try w.objectField("formUrlEncoded");
            try emit_kvs(w, b.form_entries);
        },
    }
    try w.endObject();
}

fn emit_auth(w: *Stringify, auth: model.Auth) !void {
    try w.beginObject();
    try w.objectField("mode");
    switch (auth.kind) {
        .inherit => try w.write("inherit"),
        .none => try w.write("none"),
        .bearer => {
            try w.write("bearer");
            try w.objectField("bearer");
            try w.beginObject();
            try w.objectField("token");
            try w.write(auth.bearer_token);
            try w.endObject();
        },
        .basic => {
            try w.write("basic");
            try w.objectField("basic");
            try w.beginObject();
            try w.objectField("username");
            try w.write(auth.basic_username);
            try w.objectField("password");
            try w.write(auth.basic_password);
            try w.endObject();
        },
    }
    try w.endObject();
}

fn emit_script(w: *Stringify, s: model.Script) !void {
    if (s.pre_request.len == 0 and s.post_response.len == 0) return;
    try w.objectField("script");
    try w.beginObject();
    if (s.pre_request.len > 0) {
        try w.objectField("req");
        try w.write(s.pre_request);
    }
    if (s.post_response.len > 0) {
        try w.objectField("res");
        try w.write(s.post_response);
    }
    try w.endObject();
}

const testing = std.testing;
const import_bruno = @import("../import/bruno.zig");

test "bruno export round trips through the bruno importer" {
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
        .script = .{ .post_response = "test()" },
    }};
    const folders = [_]model.Folder{.{ .id = "f1", .name = "Users", .requests = &requests }};

    const json = try collection_bundle(a, "My API", .{}, &folders, &.{});
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try testing.expect(import_bruno.is_bruno(root));
    const back = try import_bruno.parse(a, root);

    try testing.expectEqualStrings("My API", back.name);
    try testing.expectEqual(@as(usize, 1), back.folders.len);
    const req = back.folders[0].requests[0];
    try testing.expectEqualStrings("Create", req.name);
    try testing.expectEqual(model.Method.POST, req.method);
    try testing.expectEqual(model.Body.Kind.json, req.body.kind);
    try testing.expectEqualStrings("{\"a\":1}", req.body.raw_text);
    try testing.expectEqual(model.Auth.Kind.bearer, req.auth.kind);
    try testing.expectEqualStrings("{{token}}", req.auth.bearer_token);
    try testing.expectEqualStrings("test()", req.script.post_response);
    try testing.expect(!req.params[0].enabled);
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

test "auth: collection, folder, inherit and none survive a round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = auth_tree();
    const json = try collection_bundle(a, "API", t.root, &t.folders, &t.requests);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const back = try import_bruno.parse(a, root);
    try testing.expectEqual(model.Auth.Kind.bearer, back.auth.kind);
    try testing.expectEqualStrings("{{token}}", back.auth.bearer_token);
    try testing.expectEqual(model.Auth.Kind.basic, back.folders[0].auth.kind);
    try testing.expectEqualStrings("ann", back.folders[0].auth.basic_username);
    try testing.expectEqual(model.Auth.Kind.inherit, back.folders[1].auth.kind);
    try testing.expectEqual(model.Auth.Kind.inherit, back.folders[0].requests[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.none, back.folders[0].requests[1].auth.kind);
    try testing.expectEqual(model.Auth.Kind.inherit, back.requests[0].auth.kind);
}
