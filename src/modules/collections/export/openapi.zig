const std = @import("std");
const model = @import("../../../model/root.zig");

// A collection subtree as an OpenAPI 3 spec (JSON). Each request becomes a
// paths[<path>][<method>] operation: the URL splits into a server + path, params map by
// where they live (query/header/path), and a body becomes a requestBody example. Folders
// become operation tags so a re-import regroups them. Lossy: a spec describes an API, so
// examples, saved responses and duplicate path+method requests collapse.

const Stringify = std.json.Stringify;
const Err = Stringify.Error || std.mem.Allocator.Error;

const Op = struct { method: model.Method, req: model.Request, tag: []const u8 };
const PathGroup = struct { path: []const u8, ops: std.ArrayList(Op) };

pub fn collection_bundle(a: std.mem.Allocator, name: []const u8, folders: []const model.Folder, requests: []const model.Request) ![]u8 {
    var groups: std.ArrayList(PathGroup) = .empty;
    var server: []const u8 = "";
    try collect(a, &groups, &server, folders, requests, "");

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var w: Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    try w.beginObject();
    try w.objectField("openapi");
    try w.write("3.0.3");
    try w.objectField("info");
    try w.beginObject();
    try w.objectField("title");
    try w.write(name);
    try w.objectField("version");
    try w.write("1.0.0");
    try w.endObject();
    if (server.len > 0) {
        try w.objectField("servers");
        try w.beginArray();
        try w.beginObject();
        try w.objectField("url");
        try w.write(server);
        try w.endObject();
        try w.endArray();
    }
    try w.objectField("paths");
    try w.beginObject();
    for (groups.items) |g| {
        try w.objectField(g.path);
        try w.beginObject();
        for (g.ops.items) |op| {
            try w.objectField(lower_method(op.method));
            try emit_operation(&w, a, op);
        }
        try w.endObject();
    }
    try w.endObject();
    try w.endObject();
    return aw.toOwnedSlice();
}

fn collect(a: std.mem.Allocator, groups: *std.ArrayList(PathGroup), server: *[]const u8, folders: []const model.Folder, requests: []const model.Request, tag: []const u8) Err!void {
    for (requests) |r| {
        const su = split_url(r.url);
        if (server.len == 0) server.* = su.server;
        const g = try path_group(a, groups, su.path);
        if (has_method(g, r.method)) continue; // one operation per path+method
        try g.ops.append(a, .{ .method = r.method, .req = r, .tag = tag });
    }
    for (folders) |f| try collect(a, groups, server, f.folders, f.requests, f.name);
}

fn path_group(a: std.mem.Allocator, groups: *std.ArrayList(PathGroup), path: []const u8) Err!*PathGroup {
    for (groups.items) |*g| if (std.mem.eql(u8, g.path, path)) return g;
    try groups.append(a, .{ .path = path, .ops = .empty });
    return &groups.items[groups.items.len - 1];
}

fn has_method(g: *PathGroup, m: model.Method) bool {
    for (g.ops.items) |op| if (op.method == m) return true;
    return false;
}

const Split = struct { server: []const u8, path: []const u8 };

// Split a URL into a server prefix and a path. The query string is stripped: those params
// live in the operation's `parameters`. A path-less URL yields "/".
fn split_url(url: []const u8) Split {
    var host_start: usize = 0;
    if (std.mem.indexOf(u8, url, "://")) |i| host_start = i + 3;
    const slash = std.mem.indexOfScalarPos(u8, url, host_start, '/') orelse return .{ .server = url, .path = "/" };
    var path = url[slash..];
    if (std.mem.indexOfScalar(u8, path, '?')) |q| path = path[0..q];
    return .{ .server = url[0..slash], .path = if (path.len == 0) "/" else path };
}

fn emit_operation(w: *Stringify, a: std.mem.Allocator, op: Op) Err!void {
    try w.beginObject();
    if (op.tag.len > 0) {
        try w.objectField("tags");
        try w.beginArray();
        try w.write(op.tag);
        try w.endArray();
    }
    try w.objectField("summary");
    try w.write(op.req.name);
    if (op.req.params.len > 0 or op.req.path_variables.len > 0 or op.req.headers.len > 0) {
        try w.objectField("parameters");
        try w.beginArray();
        for (op.req.params) |p| try emit_param(w, p, "query");
        for (op.req.path_variables) |p| try emit_param(w, p, "path");
        for (op.req.headers) |h| try emit_param(w, h, "header");
        try w.endArray();
    }
    try emit_request_body(w, a, op.req.body);
    try w.objectField("responses");
    try w.beginObject();
    try w.objectField("default");
    try w.beginObject();
    try w.objectField("description");
    try w.write("Response");
    try w.endObject();
    try w.endObject();
    try w.endObject();
}

fn emit_param(w: *Stringify, kv: model.KeyValueEntry, where: []const u8) Err!void {
    try w.beginObject();
    try w.objectField("name");
    try w.write(kv.key);
    try w.objectField("in");
    try w.write(where);
    if (std.mem.eql(u8, where, "path")) {
        try w.objectField("required");
        try w.write(true);
    }
    if (!kv.enabled) {
        try w.objectField("deprecated");
        try w.write(true);
    }
    try w.objectField("schema");
    try w.beginObject();
    try w.objectField("type");
    try w.write("string");
    try w.endObject();
    if (kv.value.len > 0) {
        try w.objectField("example");
        try w.write(kv.value);
    }
    try w.endObject();
}

fn emit_request_body(w: *Stringify, a: std.mem.Allocator, b: model.Body) Err!void {
    switch (b.kind) {
        .none => return,
        .json => {
            try open_content(w, "application/json");
            try w.objectField("example");
            if (std.json.parseFromSliceLeaky(std.json.Value, a, b.raw_text, .{})) |v| {
                try w.write(v);
            } else |_| try w.write(b.raw_text);
            try close_content(w);
        },
        .raw => {
            try open_content(w, "text/plain");
            try w.objectField("example");
            try w.write(b.raw_text);
            try close_content(w);
        },
        .form, .multipart => {
            try open_content(w, "application/x-www-form-urlencoded");
            try w.objectField("schema");
            try w.beginObject();
            try w.objectField("type");
            try w.write("object");
            try w.objectField("properties");
            try w.beginObject();
            for (b.form_entries) |e| {
                try w.objectField(e.key);
                try w.beginObject();
                try w.objectField("type");
                try w.write("string");
                try w.endObject();
            }
            try w.endObject();
            try close_content(w);
        },
    }
}

fn open_content(w: *Stringify, mime: []const u8) Err!void {
    try w.objectField("requestBody");
    try w.beginObject();
    try w.objectField("content");
    try w.beginObject();
    try w.objectField(mime);
    try w.beginObject();
}

fn close_content(w: *Stringify) Err!void {
    try w.endObject(); // media type
    try w.endObject(); // content
    try w.endObject(); // requestBody
}

fn lower_method(m: model.Method) []const u8 {
    return switch (m) {
        .GET => "get",
        .POST => "post",
        .PUT => "put",
        .PATCH => "patch",
        .DELETE => "delete",
        .HEAD => "head",
        .OPTIONS => "options",
    };
}

const testing = std.testing;
const import_openapi = @import("../import/openapi.zig");

test "openapi export produces a spec the openapi importer reads back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const requests = [_]model.Request{.{
        .id = "r1",
        .name = "List Posts",
        .method = .GET,
        .url = "https://{{BASE_URL}}/posts?userId=1",
        .params = &.{.{ .id = "0", .key = "userId", .value = "1" }},
    }};
    const create = [_]model.Request{.{
        .id = "r2",
        .name = "Create Post",
        .method = .POST,
        .url = "https://{{BASE_URL}}/posts",
        .body = .{ .kind = .json, .raw_text = "{\"title\":\"x\"}" },
    }};
    const folders = [_]model.Folder{.{ .id = "f1", .name = "Posts", .requests = &create }};

    const json = try collection_bundle(a, "Blog API", &folders, &requests);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try testing.expect(import_openapi.is_openapi(root));
    const back = try import_openapi.parse(a, root);

    try testing.expectEqualStrings("Blog API", back.name);
    // "List Posts" is untagged, so it comes back at the root; "Create Post" is tagged
    // "Posts", so it comes back in a folder.
    try testing.expectEqual(@as(usize, 1), back.requests.len);
    try testing.expectEqualStrings("List Posts", back.requests[0].name);
    try testing.expectEqualStrings("https://{{BASE_URL}}/posts", back.requests[0].url);
    try testing.expectEqual(@as(usize, 1), back.folders.len);
    try testing.expectEqualStrings("Posts", back.folders[0].name);
    const cp = back.folders[0].requests[0];
    try testing.expectEqual(model.Method.POST, cp.method);
    try testing.expectEqual(model.Body.Kind.json, cp.body.kind);
    try testing.expect(std.mem.indexOf(u8, cp.body.raw_text, "title") != null);
}
