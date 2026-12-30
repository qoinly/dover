const std = @import("std");
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const Store = @import("../../store/Store.zig");
const State = @import("State.zig");
const switcher = @import("../workspaces/switcher.zig");
const tabs = @import("../tabs/tabs.zig");

// The search behind the desktop command palette and the phone's search screen: one index of
// every request (the active workspace, or all of them), matched case-insensitively over name,
// url and the request's labeled fields, ranked name > url > content with pins on top. Only the
// views differ; both read the index kept in `app.palette`.

const Entry = State.Entry;

fn kv_text(a: std.mem.Allocator, key: []const u8, val: []const u8) []const u8 {
    if (val.len == 0) return a.dupe(u8, key) catch key;
    return std.fmt.allocPrint(a, "{s}: {s}", .{ key, val }) catch (a.dupe(u8, key) catch key);
}

// The request's searchable fields beyond name/url, each labeled so a hit can say where it landed.
fn build_segs(a: std.mem.Allocator, req: model.Request) []const State.Seg {
    var segs: std.ArrayListUnmanaged(State.Seg) = .empty;
    segs.append(a, .{ .label = "method", .text = req.method.label() }) catch {};
    for (req.headers) |h| if (h.enabled and h.key.len > 0) {
        segs.append(a, .{ .label = "header", .text = kv_text(a, h.key, h.value) }) catch {};
    };
    for (req.params) |p| if (p.enabled and p.key.len > 0) {
        segs.append(a, .{ .label = "param", .text = kv_text(a, p.key, p.value) }) catch {};
    };
    for (req.path_variables) |p| if (p.key.len > 0) {
        segs.append(a, .{ .label = "path variable", .text = kv_text(a, p.key, p.value) }) catch {};
    };
    if (std.mem.trim(u8, req.body.raw_text, " \t\r\n").len > 0) {
        segs.append(a, .{ .label = "body", .text = a.dupe(u8, req.body.raw_text) catch "" }) catch {};
    }
    for (req.body.form_entries) |e| if (e.enabled and e.key.len > 0) {
        segs.append(a, .{ .label = "form field", .text = kv_text(a, e.key, e.value) }) catch {};
    };
    return segs.toOwnedSlice(a) catch &.{};
}

// Where a request sits, as its entry keeps it: names already copied into the index arena.
const Place = struct { ws: []const u8, ws_name: []const u8, collection: []const u8, folder: []const u8 = "", depth: usize = 0 };

fn add_entry(a: std.mem.Allocator, out: *std.ArrayListUnmanaged(Entry), req: model.Request, at: Place) void {
    out.append(a, .{
        .rid = a.dupe(u8, req.id) catch return,
        .ws = at.ws,
        .ws_name = at.ws_name,
        .protocol = req.protocol,
        .method = req.method,
        .name = a.dupe(u8, req.name) catch "",
        .url = a.dupe(u8, req.url) catch "",
        .collection = at.collection,
        .folder = at.folder,
        .deep = at.depth > 1,
        .segs = build_segs(a, req),
    }) catch {};
}

fn collect_folder(a: std.mem.Allocator, out: *std.ArrayListUnmanaged(Entry), fld: model.Folder, parent: Place) void {
    var at = parent;
    at.folder = a.dupe(u8, fld.name) catch "";
    at.depth = parent.depth + 1;
    for (fld.requests) |req| add_entry(a, out, req, at);
    for (fld.folders) |sub| collect_folder(a, out, sub, at);
}

fn collect_ws(a: std.mem.Allocator, out: *std.ArrayListUnmanaged(Entry), ws: *const model.Workspace, id: []const u8, name: []const u8) void {
    const ws_id = a.dupe(u8, id) catch "";
    const ws_name = a.dupe(u8, name) catch "";
    for (ws.collections) |col| {
        const at: Place = .{ .ws = ws_id, .ws_name = ws_name, .collection = a.dupe(u8, col.name) catch "" };
        for (col.requests) |req| add_entry(a, out, req, at);
        for (col.folders) |fld| collect_folder(a, out, fld, at);
    }
}

// Rebuild the cached index from the store: the active workspace, or every registered workspace
// (opened read-only, so app.store is untouched). Called on open and on a scope flip.
pub fn rebuild_index(app: *App) void {
    const gpa = app.sys.gpa;
    if (app.palette.arena == null) {
        const ar = gpa.create(std.heap.ArenaAllocator) catch return;
        ar.* = std.heap.ArenaAllocator.init(gpa);
        app.palette.arena = ar;
    } else {
        _ = app.palette.arena.?.reset(.retain_capacity);
    }
    const a = app.palette.arena.?.allocator();
    var out: std.ArrayListUnmanaged(Entry) = .empty;

    const active_id = if (app.registry.active_entry()) |e| e.id.slice() else "";
    switch (app.palette.scope) {
        .this_workspace => {
            const name = if (app.registry.active_entry()) |e| e.name.slice() else "";
            collect_ws(a, &out, app.store.workspace, active_id, name);
        },
        .all_workspaces => {
            const reg = app.registry;
            for (reg.entries[0..reg.len]) |*e| {
                if (std.mem.eql(u8, e.id.slice(), active_id)) {
                    collect_ws(a, &out, app.store.workspace, e.id.slice(), e.name.slice());
                } else {
                    var tmp = Store.open(app.sys, e.path.slice()) catch continue;
                    defer tmp.deinit();
                    collect_ws(a, &out, tmp.workspace, e.id.slice(), e.name.slice());
                }
            }
        },
    }
    app.palette.entries = out.toOwnedSlice(a) catch &.{};
}

// The query lowercased into `buf` (cut to its length), as ci_index wants its needle.
pub fn lower(raw: []const u8, buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    const n = char_floor(raw, @min(raw.len, buf.len)); // a long query ends on a whole character
    std.debug.assert(n <= buf.len);
    return std.ascii.lowerString(buf[0..n], raw[0..n]);
}

// Snippet cuts land on character starts: a cut through a multi-byte character makes invalid
// UTF-8, which the text system refuses (CoreText gets no string at all). char_floor moves a cut
// back to the character it fell in, char_ceil on to the next one; both stay within the text.
pub fn char_floor(text: []const u8, i: usize) usize {
    std.debug.assert(i <= text.len);
    var j = i;
    while (j > 0 and j < text.len and (text[j] & 0xC0) == 0x80) j -= 1;
    std.debug.assert(j <= i);
    return j;
}

pub fn char_ceil(text: []const u8, i: usize) usize {
    std.debug.assert(i <= text.len);
    var j = i;
    while (j < text.len and (text[j] & 0xC0) == 0x80) j += 1;
    std.debug.assert(j >= i);
    return j;
}

test "snippet cuts stay on character starts" {
    const s = "a\u{e9}b\u{1f600}"; // a, e-acute (2 bytes), b, an emoji (4 bytes)
    try std.testing.expectEqual(@as(usize, 1), char_floor(s, 2));
    try std.testing.expectEqual(@as(usize, 3), char_ceil(s, 2));
    try std.testing.expectEqual(@as(usize, 4), char_floor(s, 6));
    try std.testing.expectEqual(@as(usize, s.len), char_ceil(s, 5));
    var buf: [3]u8 = undefined;
    try std.testing.expectEqualStrings("a\u{e9}", lower("A\u{e9}b", &buf));
    var short: [2]u8 = undefined;
    try std.testing.expectEqualStrings("a", lower("A\u{e9}", &short)); // never half the e-acute
}

// Case-insensitive substring index (ASCII); `needle` must already be lowercased. The scan jumps
// between candidate first bytes with indexOfScalar (vectorized), so a query absent from a big
// body costs one memchr pass, not a byte-by-byte walk.
pub fn ci_index(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > hay.len) return null;
    const c0 = needle[0]; // already lowercase
    const up0 = std.ascii.toUpper(c0); // == c0 when c0 is not a letter
    const last = hay.len - needle.len;
    var i: usize = 0;
    while (i <= last) : (i += 1) {
        const lo = std.mem.indexOfScalar(u8, hay[i..], c0);
        const hit = if (up0 != c0) min_opt(lo, std.mem.indexOfScalar(u8, hay[i..], up0)) else lo;
        i += hit orelse return null;
        if (i > last) return null;
        var j: usize = 1;
        while (j < needle.len and std.ascii.toLower(hay[i + j]) == needle[j]) : (j += 1) {}
        if (j == needle.len) return i;
    }
    return null;
}

fn min_opt(a: ?usize, b: ?usize) ?usize {
    const x = a orelse return b;
    const y = b orelse return x;
    return @min(x, y);
}

test "ci_index matches case-insensitively at the right position" {
    try std.testing.expectEqual(@as(?usize, 0), ci_index("hello", ""));
    try std.testing.expectEqual(@as(?usize, 6), ci_index("Hello World", "wor"));
    try std.testing.expectEqual(@as(?usize, 0), ci_index("ABCabc", "abc"));
    try std.testing.expectEqual(@as(?usize, 3), ci_index("xxxGET", "get"));
    try std.testing.expectEqual(@as(?usize, 2), ci_index("v=200", "200")); // non-letters: exact
    try std.testing.expectEqual(@as(?usize, 3), ci_index("aXaXbc", "xbc")); // overlapping candidate
    try std.testing.expectEqual(@as(?usize, null), ci_index("abcdef", "xyz"));
    try std.testing.expectEqual(@as(?usize, null), ci_index("ab", "abc"));
}

pub const Where = enum { name, url, collection, folder, content };
// Where the query landed in an entry, so the row can highlight the right field and, for a
// content hit, name it ("body") and show a snippet.
pub const Match = struct { where: Where, pos: usize, label: []const u8 = "", text: []const u8 = "" };

// First hit wins by priority: name, url, the folder holding it, its collection, then the labeled
// segments (header/param/body/...).
pub fn match_of(e: *const Entry, q: []const u8) ?Match {
    if (ci_index(e.name, q)) |p| return .{ .where = .name, .pos = p };
    if (ci_index(e.url, q)) |p| return .{ .where = .url, .pos = p };
    if (ci_index(e.folder, q)) |p| return .{ .where = .folder, .pos = p };
    if (ci_index(e.collection, q)) |p| return .{ .where = .collection, .pos = p };
    for (e.segs) |s| if (ci_index(s.text, q)) |p| return .{ .where = .content, .pos = p, .label = s.label, .text = s.text };
    return null;
}

// A name hit beats a URL hit beats a folder or collection hit beats a content-only hit; earlier
// name positions rank slightly higher.
pub fn score_of(m: Match) i32 {
    return switch (m.where) {
        .name => 300 - @as(i32, @intCast(@min(m.pos, 50))),
        .url => 100,
        .folder, .collection => 50,
        .content => 10,
    };
}

test "a request's folder and collection match after its name and url" {
    const e: Entry = .{ .rid = "r", .ws = "w", .ws_name = "", .method = .GET, .name = "Status", .url = "/v2/status", .collection = "Bank Gateway", .folder = "Inquiry" };
    try std.testing.expectEqual(Where.name, match_of(&e, "stat").?.where);
    try std.testing.expectEqual(Where.url, match_of(&e, "v2").?.where);
    const fld = match_of(&e, "inq").?;
    try std.testing.expectEqual(Where.folder, fld.where);
    try std.testing.expectEqual(@as(usize, 0), fld.pos);
    const col = match_of(&e, "gate").?;
    try std.testing.expectEqual(Where.collection, col.where);
    try std.testing.expectEqual(@as(usize, 5), col.pos);
    try std.testing.expect(score_of(fld) < score_of(.{ .where = .url, .pos = 0 }));
    try std.testing.expect(score_of(col) > score_of(.{ .where = .content, .pos = 0 }));
}

pub fn matches(label: []const u8, q: []const u8) bool {
    return ci_index(label, q) != null;
}

pub fn is_pinned(app: *App, e: *const Entry) bool {
    return app.pins.is_pinned(e.ws, e.rid);
}

pub const Scored = struct { e: *const Entry, m: Match, s: i32 };
fn less_scored(_: void, a: Scored, b: Scored) bool {
    if (a.s != b.s) return a.s > b.s;
    return std.ascii.lessThanIgnoreCase(a.e.name, b.e.name);
}

// The hits for `q` (lowercased), best first, at most `max`. Pure over the index and the pins,
// so a view can rebuild it every frame and keyboard navigation always agrees with what shows.
pub fn rank(a: std.mem.Allocator, app: *App, q: []const u8, max: usize) []const Scored {
    std.debug.assert(max > 0);
    std.debug.assert(q.len > 0);
    var hits: std.ArrayList(Scored) = .empty;
    for (app.palette.entries) |*e| {
        const m = match_of(e, q) orelse continue;
        var s = score_of(m);
        if (is_pinned(app, e)) s += 1000; // pins float to the top of the results
        hits.append(a, .{ .e = e, .m = m, .s = s }) catch {};
    }
    std.mem.sort(Scored, hits.items, {}, less_scored);
    return hits.items[0..@min(hits.items.len, max)];
}

// Open a hit as a tab. One from another workspace switches to it first (the id copies into the
// tab, so it outlives the index). A switch that waits for a sync opens the hit when it lands:
// its id means nothing in the workspace still open.
pub fn open_entry(app: *App, e: *const Entry) switcher.Switch {
    std.debug.assert(e.rid.len > 0);
    const active_id = if (app.registry.active_entry()) |a| a.id.slice() else "";
    if (!std.mem.eql(u8, e.ws, active_id)) {
        const sw = switcher.switch_to(app, e.ws);
        if (sw == .deferred) switcher.open_after(e.rid);
        if (sw != .switched) return sw;
    }
    app.collections.select(e.rid);
    tabs.open(app, e.rid);
    std.debug.assert(app.registry.active_entry() != null);
    return .switched;
}
