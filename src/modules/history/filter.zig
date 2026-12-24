// What the desktop History view lists: this workspace's sends, narrowed by a typed query and
// the All/Failed filter. Pure, so the view and its tests agree on every rule.
const std = @import("std");
const history = @import("../../history.zig");
const model = @import("../../model/root.zig");
const stats = @import("../../history_stats.zig");

const Entry = history.Entry;

pub const Filter = enum { all, failed };

pub const failed = stats.failed;

// Case-insensitive: every space-separated word of `query` must appear in the method, the URL,
// the request's name or the status ("failed" for a send that never got one).
pub fn matches(e: *const Entry, name: []const u8, query: []const u8, filter: Filter) bool {
    if (filter == .failed and !failed(e)) return false;
    var status_buf: [8]u8 = undefined;
    const status = if (e.status == 0) "failed" else std.fmt.bufPrint(&status_buf, "{d}", .{e.status}) catch "";
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |w| {
        const hit = contains(e.method.label(), w) or contains(e.url(), w) or contains(name, w) or
            contains(status, w);
        if (!hit) return false;
    }
    return true;
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(hay, needle) != null;
}

// Narrow `all` (newest first) into `out`, keeping the order.
pub fn select(
    all: []const *const Entry,
    names: []const []const u8,
    query: []const u8,
    filter: Filter,
    out: []*const Entry,
) []*const Entry {
    std.debug.assert(names.len == all.len);
    var n: usize = 0;
    for (all, names) |e, name| {
        if (n == out.len) break;
        if (!matches(e, name, query, filter)) continue;
        out[n] = e;
        n += 1;
    }
    return out[0..n];
}

const wdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

// The heading of a day group: Today, Yesterday, else "Mon, 7 Dec".
pub fn day_label(buf: []u8, day: i64, today: i64, wday: u8, mday: u8, mon: u8) []const u8 {
    if (day == today) return "Today";
    if (day == today - 1) return "Yesterday";
    return std.fmt.bufPrint(buf, "{s}, {d} {s}", .{ wdays[wday % 7], mday, months[mon % 12] }) catch "";
}

// A URL as a list row shows it: without the scheme, and the path alone after a {{variable}}
// host (the host is the environment's business).
pub fn short_url(url: []const u8) []const u8 {
    var u = url;
    if (std.mem.startsWith(u8, u, "https://")) u = u["https://".len..] else if (std.mem.startsWith(u8, u, "http://")) u = u["http://".len..];
    if (!std.mem.startsWith(u8, u, "{{")) return u;
    const end = std.mem.indexOf(u8, u, "}}") orelse return u;
    const rest = u[end + 2 ..];
    return if (rest.len > 0) rest else "/";
}

pub fn find_request(ws: *const model.Workspace, rid: []const u8) ?*const model.Request {
    if (rid.len == 0) return null;
    for (ws.collections) |*c| if (find_in(c.requests, c.folders, rid)) |r| return r;
    return null;
}

fn find_in(requests: []const model.Request, folders: []const model.Folder, rid: []const u8) ?*const model.Request {
    for (requests) |*r| if (std.mem.eql(u8, r.id, rid)) return r;
    for (folders) |*fl| if (find_in(fl.requests, fl.folders, rid)) |r| return r;
    return null;
}

const testing = std.testing;

fn sample() history.Log {
    var log = history.Log{};
    log.record("ws", .GET, "https://api.test/users", "r1", 200, 12, 1, 0);
    log.record("ws", .POST, "https://api.test/orders", "r2", 500, 40, 2, 0);
    log.record("ws", .GET, "https://api.test/users", "r1", 200, 9, 3, 2);
    log.record("ws", .DELETE, "https://other.test/x", "r3", 0, 0, 4, 0);
    return log;
}

test "the query matches method, url, name and status, every word, any case" {
    const log = sample();
    const e = log.at(2); // POST orders 500
    try testing.expect(matches(e, "Create order", "", .all));
    try testing.expect(matches(e, "Create order", "post", .all));
    try testing.expect(matches(e, "Create order", "ORDERS 500", .all));
    try testing.expect(matches(e, "Create order", "create", .all));
    try testing.expect(!matches(e, "Create order", "post 200", .all));
    try testing.expect(!matches(e, "Create order", "users", .all));
    try testing.expect(matches(log.at(0), "", "failed", .all));
    try testing.expect(!matches(log.at(3), "", "failed", .all));
}

test "the failed filter keeps only failed sends, in order" {
    const log = sample();
    var all: [4]*const Entry = undefined;
    for (&all, 0..) |*p, i| p.* = log.at(i);
    const names = [_][]const u8{ "", "", "", "" };
    var out: [4]*const Entry = undefined;
    const got = select(&all, &names, "", .failed, &out);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(@as(u64, 3), got[0].seq);
    try testing.expectEqual(@as(u64, 1), got[2].seq);
    const users = select(&all, &names, "users", .all, &out);
    try testing.expectEqual(@as(usize, 2), users.len);
    const short: []*const Entry = out[0..1];
    try testing.expectEqual(@as(usize, 1), select(&all, &names, "", .all, short).len);
}

test "day groups read Today, Yesterday, then the date" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("Today", day_label(&buf, 100, 100, 1, 7, 11));
    try testing.expectEqualStrings("Yesterday", day_label(&buf, 99, 100, 0, 6, 11));
    try testing.expectEqualStrings("Sat, 5 Dec", day_label(&buf, 98, 100, 6, 5, 11));
}

test "a row's URL drops the scheme and a variable host" {
    try testing.expectEqualStrings("/posts?_limit=5", short_url("https://{{BASE_URL}}/posts?_limit=5"));
    try testing.expectEqualStrings("/", short_url("https://{{BASE_URL}}"));
    try testing.expectEqualStrings("127.0.0.1:8080/a", short_url("http://127.0.0.1:8080/a"));
    try testing.expectEqualStrings("{{x", short_url("{{x"));
}
