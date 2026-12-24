// A request's query lives in one place: its params table. The stored URL is the base (scheme,
// host, path, and a #fragment if any) and the URL a person sees is that base with the enabled
// rows put back in as "?key=value&..." before the fragment. These are the pieces both sides
// use: splitting a URL typed or stored with a query, reading its pairs, and writing them back.
//
// "?", "&", "=" and "#" inside a {{variable}} are part of the variable, never structure, and
// nothing is decoded or encoded here: text moves between the URL and the table as typed.

const std = @import("std");
const KeyValueEntry = @import("KeyValueEntry.zig");

pub const Parts = struct {
    base: []const u8, // up to the query (or the fragment, or the end)
    query: []const u8, // between "?" and "#" or the end, without the "?"; empty when none
    has_query: bool, // a "?" was there, even with nothing after it
    fragment: []const u8, // "#..." with its "#", or empty
};

// Where the first `c` outside a {{...}} sits at or after `from`, or null.
fn find_outside(s: []const u8, from: usize, c: u8) ?usize {
    var i = from;
    while (i < s.len) {
        if (s[i] == '{' and i + 1 < s.len and s[i + 1] == '{') {
            const close = std.mem.indexOfPos(u8, s, i + 2, "}}") orelse return null_or_plain(s, i, c);
            i = close + 2;
            continue;
        }
        if (s[i] == c) return i;
        i += 1;
    }
    return null;
}

// An unclosed "{{" (half typed) is plain text from there on.
fn null_or_plain(s: []const u8, from: usize, c: u8) ?usize {
    const at = std.mem.indexOfScalarPos(u8, s, from, c) orelse return null;
    return at;
}

pub fn split(url: []const u8) Parts {
    const hash = find_outside(url, 0, '#');
    const before_frag = url[0 .. hash orelse url.len];
    const fragment = if (hash) |h| url[h..] else "";
    const q = find_outside(before_frag, 0, '?') orelse
        return .{ .base = before_frag, .query = "", .has_query = false, .fragment = fragment };
    return .{ .base = before_frag[0..q], .query = before_frag[q + 1 ..], .has_query = true, .fragment = fragment };
}

pub const Pair = struct { key: []const u8, value: []const u8 };

// The pairs of a query, in order, as typed: split on "&" and each at its first "=", both outside
// {{...}}. Empty pieces ("&&", a trailing "&", a lone "?") give no pair; "a" is key a with an
// empty value, "=v" a pair with an empty key.
pub fn pairs(a: std.mem.Allocator, query: []const u8) ![]Pair {
    var out: std.ArrayList(Pair) = .empty;
    var start: usize = 0;
    while (start <= query.len) {
        const amp = find_outside(query, start, '&') orelse query.len;
        const piece = query[start..amp];
        if (piece.len > 0) {
            const eq = find_outside(piece, 0, '=');
            try out.append(a, if (eq) |e|
                .{ .key = piece[0..e], .value = piece[e + 1 ..] }
            else
                .{ .key = piece, .value = "" });
        }
        start = amp + 1;
    }
    return out.toOwnedSlice(a);
}

// The base and the fragment put back around the rows that go out: "base?k=v&k2=#frag". Those are
// the enabled rows with a key, as the sender has them; a row's empty value is written "key=".
// None: no "?".
pub fn compose(a: std.mem.Allocator, base: []const u8, fragment: []const u8, rows: []const KeyValueEntry) ![]const u8 {
    std.debug.assert(fragment.len == 0 or fragment[0] == '#');
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, base);
    var first = true;
    for (rows) |r| {
        if (!sent(r)) continue;
        try out.append(a, if (first) '?' else '&');
        first = false;
        try out.appendSlice(a, r.key);
        try out.append(a, '=');
        try out.appendSlice(a, r.value);
    }
    try out.appendSlice(a, fragment);
    return out.toOwnedSlice(a);
}

// Whether a row goes out in the query: enabled, with a key.
pub fn sent(r: KeyValueEntry) bool {
    return r.enabled and r.key.len > 0;
}

pub const Normal = struct { url: []const u8, params: []const KeyValueEntry };

// A URL stored or imported with a query, and its table, as one: the URL's pairs become rows,
// ahead of the table's, and a table row that is the same pair (enabled, same key and value) as
// one of the URL's is dropped, so a pair kept in both places is sent once. The URL keeps its
// base and fragment. A URL without "?" comes back as it was.
pub fn normalize(a: std.mem.Allocator, url: []const u8, params: []const KeyValueEntry) !Normal {
    const p = split(url);
    if (!p.has_query) return .{ .url = url, .params = params };
    const from_url = try pairs(a, p.query);
    var rows: std.ArrayList(KeyValueEntry) = .empty;
    var taken = try a.alloc(bool, from_url.len);
    @memset(taken, false);
    for (from_url, 0..) |q, i| try rows.append(a, .{
        .id = try url_row_id(a, params, i),
        .key = q.key,
        .value = q.value,
    });
    for (params) |r| {
        // One table row stands for one URL pair: a pair written twice in the URL keeps its
        // second copy from the table.
        const dup = if (!r.enabled) null else for (from_url, 0..) |q, i| {
            if (!taken[i] and std.mem.eql(u8, q.key, r.key) and std.mem.eql(u8, q.value, r.value)) break i;
        } else null;
        if (dup) |i| {
            taken[i] = true;
            rows.items[i].id = r.id; // the row keeps the table's id, which its edits follow
            continue;
        }
        try rows.append(a, r);
    }
    const base = try std.mem.concat(a, u8, &.{ p.base, p.fragment });
    return .{ .url = base, .params = try rows.toOwnedSlice(a) };
}

// The URL with the rows that go out as its query, as the bar shows it: for a script, an export
// that keeps one URL string, or anything else that reads the request whole.
pub fn full(a: std.mem.Allocator, url: []const u8, params: []const KeyValueEntry) ![]const u8 {
    const n = try normalize(a, url, params);
    const p = split(n.url);
    std.debug.assert(!p.has_query);
    return compose(a, p.base, p.fragment, n.params);
}

// The id of the row the URL's `i`th pair becomes: "url-query-<i>", the same each time it is read,
// with a "-" more for as long as a table row already has it.
fn url_row_id(a: std.mem.Allocator, params: []const KeyValueEntry, i: usize) ![]const u8 {
    var id = try std.fmt.allocPrint(a, "url-query-{d}", .{i});
    while (for (params) |r| {
        if (std.mem.eql(u8, r.id, id)) break true;
    } else false) id = try std.fmt.allocPrint(a, "{s}-", .{id});
    return id;
}

const testing = std.testing;

test "split finds the query and fragment outside {{variables}}" {
    const p = split("https://{{host?x}}/p/{{a#b}}?q={{c&d=e}}&z#top");
    try testing.expectEqualStrings("https://{{host?x}}/p/{{a#b}}", p.base);
    try testing.expectEqualStrings("q={{c&d=e}}&z", p.query);
    try testing.expectEqualStrings("#top", p.fragment);
    const only_frag = split("https://h/p#frag");
    try testing.expectEqualStrings("https://h/p", only_frag.base);
    try testing.expect(!only_frag.has_query);
    try testing.expectEqualStrings("#frag", only_frag.fragment);
    const half = split("https://h/{{par?x=1");
    try testing.expectEqualStrings("https://h/{{par", half.base); // an unclosed {{ is plain text
}

test "pairs: as typed, empty pieces skipped, a bare key, an empty key, {{}} kept whole" {
    const a = testing.allocator;
    const got = try pairs(a, "a=1&&b&=v&k={{x&y=z}}&a=2&");
    defer a.free(got);
    const want = [_]Pair{
        .{ .key = "a", .value = "1" },
        .{ .key = "b", .value = "" },
        .{ .key = "", .value = "v" },
        .{ .key = "k", .value = "{{x&y=z}}" },
        .{ .key = "a", .value = "2" },
    };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqualStrings(w.key, g.key);
        try testing.expectEqualStrings(w.value, g.value);
    }
    const none = try pairs(a, "");
    defer a.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "compose writes the enabled rows before the fragment, an empty value as key=" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = [_]KeyValueEntry{
        .{ .id = "1", .key = "a", .value = "a%20b" },
        .{ .id = "2", .key = "off", .value = "x", .enabled = false },
        .{ .id = "3", .key = "e", .value = "" },
        .{ .id = "4", .key = "", .value = "half typed" }, // no key: not sent, not shown
    };
    try testing.expectEqualStrings("https://h/p?a=a%20b&e=#top", try compose(arena.allocator(), "https://h/p", "#top", &rows));
    try testing.expectEqualStrings("https://h/p", try compose(arena.allocator(), "https://h/p", "", rows[1..2]));
}

test "normalize moves the URL's pairs into the table, a pair in both places kept once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = [_]KeyValueEntry{
        .{ .id = "t1", .key = "full", .value = "true" }, // the same pair as the URL's: one row
        .{ .id = "t2", .key = "page", .value = "2", .enabled = false }, // disabled: stays
        .{ .id = "t3", .key = "x", .value = "1" },
    };
    const n = try normalize(a, "https://api/users?full=true&sort={{s}}#frag", &table);
    try testing.expectEqualStrings("https://api/users#frag", n.url);
    const keys = [_][]const u8{ "full", "sort", "page", "x" };
    try testing.expectEqual(keys.len, n.params.len);
    for (keys, n.params) |k, r| try testing.expectEqualStrings(k, r.key);
    try testing.expectEqualStrings("t1", n.params[0].id);
    try testing.expect(!n.params[2].enabled);
    try testing.expectEqualStrings("url-query-1", n.params[1].id); // the same on every read
    const taken = [_]KeyValueEntry{.{ .id = "url-query-0", .key = "z", .value = "9" }};
    const clash = try normalize(a, "https://h/p?a=1", &taken);
    try testing.expectEqualStrings("url-query-0-", clash.params[0].id); // never a table row's id
    const plain = try normalize(a, "https://api/users", &table);
    try testing.expectEqualStrings("https://api/users", plain.url);
    try testing.expectEqual(@as(usize, 3), plain.params.len);
}
