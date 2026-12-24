const std = @import("std");
const model = @import("../../model/root.zig");
const export_dover = @import("../collections/export/dover.zig");

// Two versions of one request, field by field: what differs between them, as rows a person can
// read side by side (Method, URL, a header by name, the body). A secret's literal value (a bearer
// token, a password, a credential header or param, a URL's password or api_key) only says that it
// changed; a {{variable}} reference shows.

pub const Row = struct {
    field: []const u8,
    before: []const u8, // "" when the field is absent on that side
    after: []const u8,
};

const SECRET = "(hidden)";

pub fn diff(a: std.mem.Allocator, before: *const model.Request, after: *const model.Request) []const Row {
    var rows: std.ArrayList(Row) = .empty;
    if (!std.mem.eql(u8, before.name, after.name)) add(a, &rows, "Name", before.name, after.name);
    if (before.method != after.method) add(a, &rows, "Method", before.method.label(), after.method.label());
    if (!std.mem.eql(u8, before.url, after.url)) add(a, &rows, "URL", export_dover.shown_url(a, before.url), export_dover.shown_url(a, after.url));
    kv(a, &rows, "Param", before.params, after.params);
    kv(a, &rows, "Path variable", before.path_variables, after.path_variables);
    kv(a, &rows, "Header", before.headers, after.headers);
    if (before.body.kind != after.body.kind) add(a, &rows, "Body type", @tagName(before.body.kind), @tagName(after.body.kind));
    if (!std.mem.eql(u8, before.body.raw_text, after.body.raw_text)) add(a, &rows, "Body", before.body.raw_text, after.body.raw_text);
    kv(a, &rows, "Form field", before.body.form_entries, after.body.form_entries);
    if (before.auth.kind != after.auth.kind) add(a, &rows, "Auth", @tagName(before.auth.kind), @tagName(after.auth.kind));
    if (!std.mem.eql(u8, before.auth.bearer_token, after.auth.bearer_token))
        add(a, &rows, "Bearer token", secret(before.auth.bearer_token), secret(after.auth.bearer_token));
    if (!std.mem.eql(u8, before.auth.basic_username, after.auth.basic_username))
        add(a, &rows, "Username", before.auth.basic_username, after.auth.basic_username);
    if (!std.mem.eql(u8, before.auth.basic_password, after.auth.basic_password))
        add(a, &rows, "Password", secret(before.auth.basic_password), secret(after.auth.basic_password));
    if (!std.mem.eql(u8, before.script.pre_request, after.script.pre_request))
        add(a, &rows, "Pre-request script", before.script.pre_request, after.script.pre_request);
    if (!std.mem.eql(u8, before.script.post_response, after.script.post_response))
        add(a, &rows, "Post-response script", before.script.post_response, after.script.post_response);
    if (before.assertions.len != after.assertions.len)
        add(a, &rows, "Assertions", count(a, before.assertions.len), count(a, after.assertions.len));
    if (before.examples.len != after.examples.len)
        add(a, &rows, "Saved examples", count(a, before.examples.len), count(a, after.examples.len));
    return rows.toOwnedSlice(a) catch &.{};
}

fn count(a: std.mem.Allocator, n: usize) []const u8 {
    return std.fmt.allocPrint(a, "{d}", .{n}) catch "";
}

// A secret's value as shown: a literal reads "(hidden)", while a value that is only {{var}}
// references (with at most a scheme word, "Bearer {{token}}") shows, as it carries no secret.
fn secret(v: []const u8) []const u8 {
    if (v.len == 0 or export_dover.reference_only(v)) return v;
    return SECRET;
}

fn add(a: std.mem.Allocator, rows: *std.ArrayList(Row), field: []const u8, before: []const u8, after: []const u8) void {
    rows.append(a, .{ .field = field, .before = before, .after = after }) catch {};
}

// Key/value rows matched by key: a key on one side only, or a value or on/off that differs.
fn kv(a: std.mem.Allocator, rows: *std.ArrayList(Row), what: []const u8, before: []const model.KeyValueEntry, after: []const model.KeyValueEntry) void {
    for (before) |b| {
        const field = std.fmt.allocPrint(a, "{s} {s}", .{ what, b.key }) catch continue;
        const n = find(after, b.key) orelse {
            add(a, rows, field, shown(a, b), "");
            continue;
        };
        if (!std.mem.eql(u8, b.value, n.value) or b.enabled != n.enabled) add(a, rows, field, shown(a, b), shown(a, n));
    }
    for (after) |n| {
        if (find(before, n.key) != null) continue;
        const field = std.fmt.allocPrint(a, "{s} {s}", .{ what, n.key }) catch continue;
        add(a, rows, field, "", shown(a, n));
    }
}

fn find(entries: []const model.KeyValueEntry, key: []const u8) ?model.KeyValueEntry {
    for (entries) |e| if (std.mem.eql(u8, e.key, key)) return e;
    return null;
}

// A row's value as shown: a credential's literal value (an Authorization header, an api_key
// param, a session cookie) only says that it is there; a {{variable}} reference shows.
fn shown(a: std.mem.Allocator, e: model.KeyValueEntry) []const u8 {
    const v = if (export_dover.credential_name(e.key)) secret(e.value) else e.value;
    if (e.enabled) return v;
    return std.fmt.allocPrint(a, "{s} (off)", .{v}) catch v;
}

const testing = std.testing;

test "diff lists only the fields that differ, matching rows by key, hiding secrets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h1 = [_]model.KeyValueEntry{
        .{ .id = "1", .key = "Accept", .value = "json" },
        .{ .id = "2", .key = "X-Old", .value = "1" },
        .{ .id = "3", .key = "X-Same", .value = "s" },
    };
    const h2 = [_]model.KeyValueEntry{
        .{ .id = "1", .key = "Accept", .value = "xml" },
        .{ .id = "3", .key = "X-Same", .value = "s" },
        .{ .id = "4", .key = "X-New", .value = "2", .enabled = false },
    };
    const before: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/a", .headers = &h1, .auth = .{ .kind = .bearer, .bearer_token = "one" } };
    const after: model.Request = .{ .id = "r", .name = "R", .method = .POST, .url = "/a", .headers = &h2, .auth = .{ .kind = .bearer, .bearer_token = "two" } };
    const rows = diff(a, &before, &after);
    try testing.expectEqual(@as(usize, 5), rows.len);
    try testing.expectEqualStrings("Method", rows[0].field);
    try testing.expectEqualStrings("GET", rows[0].before);
    try testing.expectEqualStrings("POST", rows[0].after);
    try testing.expectEqualStrings("Header Accept", rows[1].field);
    try testing.expectEqualStrings("xml", rows[1].after);
    try testing.expectEqualStrings("Header X-Old", rows[2].field);
    try testing.expectEqualStrings("", rows[2].after);
    try testing.expectEqualStrings("Header X-New", rows[3].field);
    try testing.expectEqualStrings("2 (off)", rows[3].after);
    try testing.expectEqualStrings("Bearer token", rows[4].field);
    try testing.expectEqualStrings("(hidden)", rows[4].before);
    try testing.expectEqualStrings("(hidden)", rows[4].after);
    try testing.expectEqual(@as(usize, 0), diff(a, &before, &before).len);
}

test "a credential header's or param's literal value is hidden, a reference shows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h1 = [_]model.KeyValueEntry{.{ .id = "1", .key = "Authorization", .value = "Bearer abc" }};
    const h2 = [_]model.KeyValueEntry{.{ .id = "1", .key = "Authorization", .value = "Bearer xyz" }};
    const p2 = [_]model.KeyValueEntry{.{ .id = "2", .key = "api_key", .value = "{{API_KEY}}" }};
    const before: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/a", .headers = &h1 };
    const after: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/a", .headers = &h2, .params = &p2 };
    const rows = diff(a, &before, &after);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("Param api_key", rows[0].field);
    try testing.expectEqualStrings("{{API_KEY}}", rows[0].after);
    try testing.expectEqualStrings("Header Authorization", rows[1].field);
    try testing.expectEqualStrings("(hidden)", rows[1].before);
    try testing.expectEqualStrings("(hidden)", rows[1].after);
}

test "a URL's literal credentials are hidden in its row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://h/a?api_key=one" };
    const after: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://u:pw@h/a?api_key={{KEY}}" };
    const rows = diff(a, &before, &after);
    try testing.expectEqualStrings("https://h/a?api_key=(hidden)", rows[0].before);
    try testing.expectEqualStrings("https://u:(hidden)@h/a?api_key={{KEY}}", rows[0].after);
}

test "a secret that is only a reference shows, a literal or a mixed value is hidden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/a", .auth = .{ .kind = .bearer, .bearer_token = "{{TOKEN}}", .basic_password = "abc{{x}}" } };
    const after: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/a", .auth = .{ .kind = .bearer, .bearer_token = "Bearer {{T2}}", .basic_password = "{{PW}}" } };
    const rows = diff(a, &before, &after);
    try testing.expectEqualStrings("Bearer token", rows[0].field);
    try testing.expectEqualStrings("{{TOKEN}}", rows[0].before);
    try testing.expectEqualStrings("Bearer {{T2}}", rows[0].after);
    try testing.expectEqualStrings("Password", rows[1].field);
    try testing.expectEqualStrings("(hidden)", rows[1].before);
    try testing.expectEqualStrings("{{PW}}", rows[1].after);
}
