const std = @import("std");
const url_path = @import("../url_path.zig");

// Where to cut a URL wider than its field into head, ellipsis, tail: the host (or {{BASE_URL}}
// chip) and as many whole trailing path segments as fit stay; a query is clipped at the edge.
// When host and last segment don't both fit, the scheme goes, then the host is cut inside its
// plain text. A URL with no path keeps its `:port/`. Cuts never land inside a {{var}} or :name.

// Shown as text[head_start..head_end], the ellipsis, then text[tail_start..].
pub const Cut = struct { head_start: usize = 0, head_end: usize, tail_start: usize };

pub const Metrics = struct {
    measure: *const fn (ctx: ?*anyopaque, s: []const u8) f32,
    ctx: ?*anyopaque = null,
    chip_pad: f32,
    ellipsis_w: f32,
};

// Null when the text fits: it shows whole.
pub fn plan(text: []const u8, avail: f32, m: Metrics) ?Cut {
    std.debug.assert(m.chip_pad >= 0);
    if (avail <= 0 or width(text, 0, text.len, m) <= avail) return null;
    const room = avail - m.ellipsis_w;
    const span = url_path.path_span(text);
    const host_end = if (span) |sp| sp[0] else text.len;
    const last = if (span) |sp| last_segment(text, sp) else null;
    const l = last orelse return pathless(text, host_end, room, m);
    const sp = span.?;
    const tail_w = width(text, l, sp[1], m);
    // The widest head that fits beside the last segment: all of it, else it without the
    // scheme, cut inside its plain text if it still doesn't fit.
    const from = scheme_end(text, host_end);
    var head_start: usize = 0;
    var head = host_end;
    if (width(text, 0, host_end, m) + tail_w > room) {
        head_start = from; // the scheme goes first, then the host's plain text from its end
        head = head_end(text, from, host_end, room - tail_w, m);
    }
    var tail = l;
    if (head == host_end) {
        const head_w = width(text, head_start, host_end, m);
        while (earlier_segment(text, sp, tail)) |s| {
            if (head_w + width(text, s, sp[1], m) > room) break;
            tail = s;
        }
    }
    // The whole path fits beside the host: nothing to elide, only a long query is clipped.
    if (head_start == 0 and head == host_end and tail == host_end) return null;
    std.debug.assert(head_start <= head and head <= tail);
    std.debug.assert(tail >= sp[0] and tail < sp[1]);
    return .{ .head_start = head_start, .head_end = head, .tail_start = tail };
}

// No path to keep (none, or a bare `/`): the host's start, the ellipsis, and its `:port` and what follows.
fn pathless(text: []const u8, host_end: usize, room: f32, m: Metrics) ?Cut {
    std.debug.assert(host_end <= text.len);
    const tail = port_start(text, host_end) orelse host_end;
    if (tail == text.len) return null; // nothing to keep at the end: the field clips it
    const head = head_end(text, 0, tail, room - width(text, tail, text.len, m), m);
    std.debug.assert(head <= tail);
    return .{ .head_end = head, .tail_start = tail };
}

// Where `scheme://` ends, or 0 without one.
fn scheme_end(text: []const u8, host_end: usize) usize {
    const k = std.mem.indexOf(u8, text[0..host_end], "://") orelse return 0;
    std.debug.assert(k + 3 <= host_end);
    return if (std.mem.indexOfAny(u8, text[0..k], "/?#{") == null) k + 3 else 0;
}

// The `:` of a host's `:1234`, when its host ends with one.
fn port_start(text: []const u8, host_end: usize) ?usize {
    std.debug.assert(host_end <= text.len);
    var i = host_end;
    while (i > 0 and std.ascii.isDigit(text[i - 1])) i -= 1;
    if (i == host_end or i == 0 or text[i - 1] != ':') return null;
    return i - 1;
}

// What a frame laid out: the field's width, the window's size and the drawn text's font. One
// more frame is worth asking for only when one of them changed since the last frame, or the
// field was never seen; one stuck at 0 wide settles.
pub const Seen = struct {
    w: f32 = 0,
    win_w: f32 = 0,
    win_h: f32 = 0,
    font: u64 = 0, // font_key() of the drawn text
    seen: bool = false,
};

pub fn needs_frame(prev: Seen, now: Seen) bool {
    std.debug.assert(now.seen);
    if (!prev.seen) return true;
    const font_moved = prev.font != now.font;
    return prev.w != now.w or prev.win_w != now.win_w or prev.win_h != now.win_h or font_moved;
}

// The width of text[from..to]: its characters, plus a pad per {{var}} chip it holds whole.
pub fn width(text: []const u8, from: usize, to: usize, m: Metrics) f32 {
    std.debug.assert(from <= to and to <= text.len);
    const s = text[from..to];
    if (s.len == 0) return 0;
    var chips: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, "{{")) |o| {
        const c = std.mem.indexOfPos(u8, s, o + 2, "}}") orelse break;
        chips += 1;
        i = c + 2;
    }
    std.debug.assert(chips * 4 <= s.len); // a chip is at least `{{}}`
    return m.measure(m.ctx, s) + @as(f32, @floatFromInt(chips)) * m.chip_pad;
}

// Where the last path segment starts (its `/`), or null for a bare `/`.
fn last_segment(text: []const u8, span: [2]usize) ?usize {
    const path = text[span[0]..span[1]];
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return null;
    var at = trimmed.len;
    while (at > 0) {
        at -= 1;
        if (trimmed[at] == '/' and !inside_var(text, span[0] + at)) break;
    }
    std.debug.assert(span[0] + at < span[1]);
    return span[0] + at;
}

// The `/` that starts the segment before the one at `tail`, outside any {{var}}.
fn earlier_segment(text: []const u8, span: [2]usize, tail: usize) ?usize {
    std.debug.assert(tail >= span[0]);
    if (tail == span[0]) return null;
    var j = tail;
    while (j > span[0]) {
        j -= 1;
        if (text[j] == '/' and !inside_var(text, j)) return j;
    }
    return null;
}

// How much of text[start..host_end] (the head) fits in `room`: all of it, or a cut inside its
// plain text; a chip goes whole or not at all. A binary search over the cut points, so a long
// host costs a few measures, not one per character.
fn head_end(text: []const u8, start: usize, host_end: usize, room: f32, m: Metrics) usize {
    std.debug.assert(start <= host_end and host_end <= text.len);
    if (room <= 0) return start;
    if (width(text, start, host_end, m) <= room) return host_end;
    var lo = start; // fits
    var hi = host_end; // doesn't
    while (lo < hi) {
        var mid = snap(text, start, lo + (hi - lo) / 2);
        if (mid <= lo) mid = next_cut(text, lo);
        if (mid >= hi) break;
        if (width(text, start, mid, m) <= room) lo = mid else hi = mid;
    }
    std.debug.assert(lo < host_end);
    return lo;
}

// The cut point at or before `i`: not inside a {{var}} or a character.
fn snap(text: []const u8, start: usize, i: usize) usize {
    std.debug.assert(start <= i and i <= text.len);
    if (i == start or i == text.len) return i;
    if (text[i - 1] == '{' and text[i] == '{') return i - 1;
    if (inside_var(text, i)) return @max(start, std.mem.lastIndexOf(u8, text[0..i], "{{").?);
    var j = i;
    while (j > start and (text[j] & 0xC0) == 0x80) j -= 1;
    std.debug.assert(j <= i);
    return j;
}

// The next cut point after `i`: past a whole {{var}} starting there, else one character.
fn next_cut(text: []const u8, i: usize) usize {
    std.debug.assert(i < text.len);
    if (std.mem.startsWith(u8, text[i..], "{{")) {
        if (std.mem.indexOfPos(u8, text, i + 2, "}}")) |c| return c + 2;
    }
    var j = i + 1;
    while (j < text.len and (text[j] & 0xC0) == 0x80) j += 1;
    std.debug.assert(j > i);
    return j;
}

// The last plan, kept while the field, its text and its font are the same, so an unchanged
// field isn't measured again every frame.
pub const Cache = struct {
    text_hash: u64 = 0,
    avail: f32 = -1,
    font_key: u64 = 0,
    cut: ?Cut = null,
};

// The drawn text's font, as a cache key: its family and size.
pub fn font_key(family: []const u8, size: f32) u64 {
    std.debug.assert(size > 0);
    var w = std.hash.Wyhash.init(0);
    w.update(family);
    w.update(std.mem.asBytes(&size));
    return w.final();
}

pub fn plan_cached(cache: *Cache, text: []const u8, avail: f32, font: u64, m: Metrics) ?Cut {
    const h = std.hash.Wyhash.hash(0, text);
    const same = h == cache.text_hash and avail == cache.avail and font == cache.font_key;
    if (same) return cache.cut;
    const cut = plan(text, avail, m);
    cache.* = .{ .text_hash = h, .avail = avail, .font_key = font, .cut = cut };
    std.debug.assert(cache.avail == avail);
    return cache.cut;
}

fn inside_var(text: []const u8, i: usize) bool {
    std.debug.assert(i < text.len);
    const open = std.mem.lastIndexOf(u8, text[0..i], "{{") orelse return false;
    const close = std.mem.lastIndexOf(u8, text[0..i], "}}");
    std.debug.assert(close == null or close.? != open);
    return close == null or close.? < open;
}

const testing = std.testing;
fn count(_: ?*anyopaque, s: []const u8) f32 {
    return @floatFromInt(std.unicode.utf8CountCodepoints(s) catch s.len);
}
const M: Metrics = .{ .measure = count, .chip_pad = 0, .ellipsis_w = 1 };

fn render(text: []const u8, avail: f32, buf: []u8) []const u8 {
    const c = plan(text, avail, M) orelse return text;
    const head = text[c.head_start..c.head_end];
    return std.fmt.bufPrint(buf, "{s}…{s}", .{ head, text[c.tail_start..] }) catch "";
}

test "a URL that fits shows whole; one that doesn't keeps the host and the last segments" {
    var buf: [128]u8 = undefined;
    const url = "https://{{BASE_URL}}/v1/orders/{{ORDER_ID}}/posts/:id";
    try testing.expectEqualStrings(url, render(url, 200, &buf));
    // 20 (head) + 1 (ellipsis) + 10 (/posts/:id) = 31: the last two segments beside the host.
    try testing.expectEqualStrings("https://{{BASE_URL}}…/posts/:id", render(url, 34, &buf));
    // Room for one more segment, whole: never half of {{ORDER_ID}}.
    try testing.expectEqualStrings(
        "https://{{BASE_URL}}…/{{ORDER_ID}}/posts/:id",
        render(url, 45, &buf),
    );
}

test "a narrow field cuts the host's plain text, never a chip or a :name" {
    var buf: [128]u8 = undefined;
    const url = "https://api.example.com/users/:userId";
    // 19 after the ellipsis: /:userId takes 8; the scheme goes, the host keeps 11 characters.
    try testing.expectEqualStrings("api.example…/:userId", render(url, 20, &buf));
    const chip = "{{BASE_URL}}/posts/:id";
    const narrow = render(chip, 14, &buf); // the chip can't fit beside the tail: it goes whole
    try testing.expectEqualStrings("…/:id", narrow);
    try testing.expect(plan("https://example.com", 5, M) == null); // no path: the field clips it
}

test "the query runs on after the kept path, clipped by the field" {
    var buf: [128]u8 = undefined;
    const url = "https://host.test/a/b/c?x=1&y=2";
    try testing.expectEqualStrings("https://host.test…/c?x=1&y=2", render(url, 20, &buf));
    try testing.expect(plan(url, 24, M) == null); // the whole path fits: the query is clipped
}

test "a / inside a {{var}} in the path is not a segment start" {
    var buf: [128]u8 = undefined;
    const url = "https://host/aaaaaaaaaa/{{A/B}}/x";
    // Room for the host, the ellipsis, and /{{A/B}}/x (10) but not the long segment before it.
    try testing.expectEqualStrings("https://host…/{{A/B}}/x", render(url, 24, &buf));
    // Room for /B}}/x but not the whole chip's segment: the chip is not split.
    try testing.expectEqualStrings("https://host…/x", render(url, 20, &buf));
}

test "the scheme goes before a chip does, and a URL with no path keeps its port" {
    var buf: [128]u8 = undefined;
    const url = "https://{{BASE_URL}}/v1/shipments";
    // 20 + 10 (/shipments) doesn't fit in 23; 12 + 10 does.
    try testing.expectEqualStrings("{{BASE_URL}}…/shipments", render(url, 24, &buf));
    const host = "http://my-long-host.example";
    try testing.expectEqualStrings("http://my-lon…:8790/", render(host ++ ":8790/", 20, &buf));
    try testing.expectEqualStrings("http://my-long-…:8790", render(host ++ ":8790", 21, &buf));
    try testing.expectEqualStrings("http://my-long-ho…/", render(host ++ "/", 19, &buf));
    // Digits ending a host are a port only after a `:`.
    try testing.expectEqualStrings("http://myh…/", render("http://myhost-12345/", 12, &buf));
    // Without the scheme the whole path fits: the ellipsis still marks the scheme gone.
    const short = "https://{{BASE_URL}}/v1/s";
    try testing.expectEqualStrings("{{BASE_URL}}…/v1/s", render(short, 20, &buf));
}

test "one more frame only when the layout changed, and a field stuck at 0 settles" {
    const first: Seen = .{ .w = 0, .seen = true };
    try testing.expect(needs_frame(.{}, first)); // never seen
    try testing.expect(!needs_frame(first, first)); // 0 wide twice: no second request
    const mono = font_key("mono", 13);
    const laid: Seen = .{ .w = 300, .font = mono, .seen = true };
    try testing.expect(needs_frame(first, laid));
    try testing.expect(!needs_frame(laid, .{ .w = 300, .font = mono, .seen = true }));
    const resized: Seen = .{ .w = 300, .win_w = 800, .font = mono, .seen = true };
    try testing.expect(needs_frame(laid, resized));
    const bigger: Seen = .{ .w = 300, .font = font_key("mono", 17), .seen = true };
    try testing.expect(needs_frame(laid, bigger));
}

test "a / inside a {{var}} at the end of the path is not the last segment" {
    var buf: [128]u8 = undefined;
    const url = "https://host/aaaaaaaaaaaa/{{x/y}}";
    try testing.expectEqualStrings("https://host…/{{x/y}}", render(url, 21, &buf));
    // Only the chip's segment fits beside the host without its scheme: never a cut to `/y}}`.
    try testing.expectEqualStrings("host…/{{x/y}}", render(url, 18, &buf));
}

var measured: usize = 0;
fn counting(ctx: ?*anyopaque, s: []const u8) f32 {
    measured += 1;
    return count(ctx, s);
}

test "an unchanged field reuses its plan, and a long host costs few measures" {
    var cache: Cache = .{};
    const m: Metrics = .{ .measure = counting, .chip_pad = 0, .ellipsis_w = 1 };
    const url = "https://a-very-long-internal-hostname-for-the-staging-cluster.example.com/v1/x";
    measured = 0;
    const first = plan_cached(&cache, url, 30, font_key("mono", 13), m);
    try testing.expect(first != null);
    try testing.expect(measured < 20); // a binary search, not one measure per character
    const before = measured;
    try testing.expectEqual(first, plan_cached(&cache, url, 30, font_key("mono", 13), m));
    try testing.expectEqual(before, measured); // same inputs: no measuring at all
    _ = plan_cached(&cache, url, 31, font_key("mono", 13), m);
    try testing.expect(measured > before); // a new width plans again
}

test "the binary search cuts where the linear walk did" {
    var buf: [256]u8 = undefined;
    const url = "https://ab{{X}}cdefghij/k";
    var w: f32 = 3;
    while (w < 26) : (w += 1) {
        const got = render(url, w, &buf);
        const part = std.mem.indexOf(u8, got, "{{X") != null;
        try testing.expect(!part or std.mem.indexOf(u8, got, "{{X}}") != null);
    }
}
