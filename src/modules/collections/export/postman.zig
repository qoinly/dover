const std = @import("std");
const model = @import("../../../model/root.zig");
const url_query = @import("../../../model/url_query.zig");

// A collection subtree as Postman Collection Format v2.1 JSON, the inverse of
// import/postman.zig. Lossy: examples, path variables and saved responses have no Postman
// equivalent and are dropped.

const Stringify = std.json.Stringify;
const Err = Stringify.Error; // explicit set breaks the emit_item recursion loop

const SCHEMA = "https://schema.getpostman.com/json/collection/v2.1.0/collection.json";

pub fn collection_bundle(a: std.mem.Allocator, name: []const u8, root_auth: model.Auth, folders: []const model.Folder, requests: []const model.Request) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var w: Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    try w.beginObject();
    try w.objectField("info");
    try w.beginObject();
    try w.objectField("name");
    try w.write(name);
    try w.objectField("schema");
    try w.write(SCHEMA);
    try w.endObject();
    try w.objectField("item");
    try emit_items(&w, folders, requests);
    try emit_auth(&w, root_auth);
    try w.endObject();
    return aw.toOwnedSlice();
}

fn emit_items(w: *Stringify, folders: []const model.Folder, requests: []const model.Request) Err!void {
    try w.beginArray();
    for (folders) |f| try emit_folder(w, f);
    for (requests) |r| try emit_request(w, r);
    try w.endArray();
}

fn emit_folder(w: *Stringify, f: model.Folder) !void {
    try w.beginObject();
    try w.objectField("name");
    try w.write(f.name);
    try w.objectField("item");
    try emit_items(w, f.folders, f.requests);
    try emit_auth(w, f.auth);
    try w.endObject();
}

fn emit_request(w: *Stringify, r: model.Request) !void {
    try w.beginObject();
    try w.objectField("name");
    try w.write(r.name);
    try w.objectField("request");
    try w.beginObject();
    try w.objectField("method");
    try w.write(@tagName(r.method));
    if (r.headers.len > 0) {
        try w.objectField("header");
        try emit_kvs(w, r.headers);
    }
    try w.objectField("url");
    try w.beginObject();
    try w.objectField("raw");
    // Postman's raw URL carries the query its "query" list holds, as Postman writes it.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    try w.write(url_query.full(scratch.allocator(), r.url, r.params) catch r.url);
    if (r.params.len > 0) {
        try w.objectField("query");
        try emit_kvs(w, r.params);
    }
    try w.endObject();
    try emit_body(w, r.body);
    try emit_auth(w, r.auth);
    try w.endObject(); // request
    try emit_events(w, r.script);
    try w.endObject(); // item
}

fn emit_body(w: *Stringify, b: model.Body) !void {
    switch (b.kind) {
        .none => return,
        .json, .raw => {
            try w.objectField("body");
            try w.beginObject();
            try w.objectField("mode");
            try w.write("raw");
            try w.objectField("raw");
            try w.write(b.raw_text);
            if (b.kind == .json) {
                try w.objectField("options");
                try w.beginObject();
                try w.objectField("raw");
                try w.beginObject();
                try w.objectField("language");
                try w.write("json");
                try w.endObject();
                try w.endObject();
            }
            try w.endObject();
        },
        .form, .multipart => {
            try w.objectField("body");
            try w.beginObject();
            try w.objectField("mode");
            try w.write("urlencoded");
            try w.objectField("urlencoded");
            try emit_kvs(w, b.form_entries);
            try w.endObject();
        },
    }
}

// No auth key is Postman's inherit-from-parent; none is written as noauth.
fn emit_auth(w: *Stringify, auth: model.Auth) !void {
    switch (auth.kind) {
        .inherit => return,
        .none => {
            try w.objectField("auth");
            try w.beginObject();
            try w.objectField("type");
            try w.write("noauth");
            try w.endObject();
        },
        .bearer => {
            try w.objectField("auth");
            try w.beginObject();
            try w.objectField("type");
            try w.write("bearer");
            try w.objectField("bearer");
            try auth_params(w, &.{.{ "token", auth.bearer_token }});
            try w.endObject();
        },
        .basic => {
            try w.objectField("auth");
            try w.beginObject();
            try w.objectField("type");
            try w.write("basic");
            try w.objectField("basic");
            try auth_params(w, &.{ .{ "username", auth.basic_username }, .{ "password", auth.basic_password } });
            try w.endObject();
        },
    }
}

fn auth_params(w: *Stringify, pairs: []const struct { []const u8, []const u8 }) !void {
    try w.beginArray();
    for (pairs) |p| {
        try w.beginObject();
        try w.objectField("key");
        try w.write(p[0]);
        try w.objectField("value");
        try w.write(p[1]);
        try w.endObject();
    }
    try w.endArray();
}

// event: [ {listen:"prerequest"|"test", script:{ exec:[lines], type:"text/javascript" }} ]
fn emit_events(w: *Stringify, s: model.Script) !void {
    if (s.pre_request.len == 0 and s.post_response.len == 0) return;
    try w.objectField("event");
    try w.beginArray();
    if (s.pre_request.len > 0) try emit_event(w, "prerequest", s.pre_request);
    if (s.post_response.len > 0) try emit_event(w, "test", s.post_response);
    try w.endArray();
}

fn emit_event(w: *Stringify, listen: []const u8, text: []const u8) !void {
    try w.beginObject();
    try w.objectField("listen");
    try w.write(listen);
    try w.objectField("script");
    try w.beginObject();
    try w.objectField("type");
    try w.write("text/javascript");
    try w.objectField("exec");
    try w.beginArray();
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try w.write(line);
    try w.endArray();
    try w.endObject();
    try w.endObject();
}

// [{ key, value, disabled }]: disabled is the inverse of Dover's enabled.
fn emit_kvs(w: *Stringify, kvs: []const model.KeyValueEntry) !void {
    try w.beginArray();
    for (kvs) |kv| {
        try w.beginObject();
        try w.objectField("key");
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

const testing = std.testing;
const import_postman = @import("../import/postman.zig");

test "postman export round trips through the postman importer (lossy fields aside)" {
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
        .script = .{ .post_response = "line1\nline2" },
    }};
    const folders = [_]model.Folder{.{ .id = "f1", .name = "Users", .requests = &requests }};

    const json = try collection_bundle(a, "My API", .{}, &folders, &.{});
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const back = try import_postman.parse(a, root);

    try testing.expectEqualStrings("My API", back.name);
    try testing.expectEqual(@as(usize, 1), back.folders.len);
    const req = back.folders[0].requests[0];
    try testing.expectEqual(model.Method.POST, req.method);
    try testing.expectEqualStrings("https://api/users", req.url);
    try testing.expectEqual(model.Body.Kind.json, req.body.kind);
    try testing.expectEqualStrings("{\"a\":1}", req.body.raw_text);
    try testing.expectEqual(model.Auth.Kind.bearer, req.auth.kind);
    try testing.expectEqualStrings("{{token}}", req.auth.bearer_token);
    try testing.expectEqualStrings("line1\nline2", req.script.post_response);
    try testing.expect(!req.params[0].enabled); // disabled round trips
    try testing.expectEqualStrings("Accept", req.headers[0].key);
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
    const back = try import_postman.parse(a, root);
    try testing.expectEqual(model.Auth.Kind.bearer, back.auth.kind);
    try testing.expectEqualStrings("{{token}}", back.auth.bearer_token);
    try testing.expectEqual(model.Auth.Kind.basic, back.folders[0].auth.kind);
    try testing.expectEqualStrings("ann", back.folders[0].auth.basic_username);
    try testing.expectEqual(model.Auth.Kind.inherit, back.folders[1].auth.kind);
    try testing.expectEqual(model.Auth.Kind.inherit, back.folders[0].requests[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.none, back.folders[0].requests[1].auth.kind);
    try testing.expectEqual(model.Auth.Kind.inherit, back.requests[0].auth.kind);
}
