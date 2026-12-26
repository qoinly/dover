const std = @import("std");

// How the palette fits a URL into its column, counted in columns of the mono font it is drawn
// in. Saved URLs often start with the same {{HOST}}:{{PORT}} or scheme://host on every row, so
// the head goes first: an ellipsis stands for it, then for whole leading path segments, until
// the tail fits. A search hit inside the URL stays in view, with an ellipsis on either side.

// Shown as an ellipsis when start > 0, text[start..end], and an ellipsis when end < text.len.
pub const Cut = struct { start: usize, end: usize };

pub fn cut(text: []const u8, cols: usize, hit: ?usize, hit_len: usize) Cut {
    const whole: Cut = .{ .start = 0, .end = text.len };
    if (cols < 3 or chars(text) <= cols) return whole;
    var at: ?usize = path_start(text);
    while (at) |v| {
        if (v > 0 and 1 + chars(text[v..]) <= cols) break;
        at = slash_from(text, v + 1);
    }
    const start = at orelse back_chars(text, text.len, cols - 1);
    std.debug.assert(start > 0 and start <= text.len);
    const p = hit orelse return .{ .start = start, .end = text.len };
    std.debug.assert(p <= text.len);
    const hit_end = @min(p + hit_len, text.len);
    if (p >= start) return .{ .start = start, .end = text.len };
    return around(text, cols, p, hit_end);
}

// A window of `cols` columns, ellipses included, holding text[p..hit_end] with a little of
// what comes before it.
fn around(text: []const u8, cols: usize, p: usize, hit_end: usize) Cut {
    std.debug.assert(p <= hit_end and hit_end <= text.len);
    const room = cols - 2;
    const span = chars(text[p..hit_end]);
    const lead = if (span >= room) 0 else (room - span) / 3;
    var start = back_chars(text, p, lead);
    if (chars(text[0..start]) <= 1) start = 0; // an ellipsis would hide no more than itself
    const left = if (start > 0) room else room + 1;
    var end = fwd_chars(text, start, left);
    if (end < hit_end) end = hit_end;
    if (end + 1 >= text.len) {
        // Nothing worth an ellipsis after it: give the room back to the start.
        end = text.len;
        start = @min(start, back_chars(text, text.len, cols - 1));
        if (start > p) start = p;
    }
    std.debug.assert(start <= p and end >= hit_end);
    return .{ .start = start, .end = end };
}

// Where the path starts: its first `/` after a leading scheme://host, or after a leading run
// of {{vars}} and the host text around them. Null when there is none.
fn path_start(text: []const u8) ?usize {
    var from: usize = 0;
    if (std.mem.indexOf(u8, text, "://")) |k| {
        if (std.mem.indexOfAny(u8, text[0..k], "/?#{") == null) from = k + 3;
    }
    return slash_from(text, from);
}

// The first `/` at or after `from` outside any {{var}}.
fn slash_from(text: []const u8, from: usize) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (i + 1 < text.len and text[i] == '{' and text[i + 1] == '{') {
            depth += 1;
            i += 1;
        } else if (depth > 0 and i + 1 < text.len and text[i] == '}' and text[i + 1] == '}') {
            depth -= 1;
            i += 1;
        } else if (depth == 0 and text[i] == '/' and i >= from) return i;
    }
    return null;
}

fn chars(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

// The start of the `n`th character back from `at`.
fn back_chars(text: []const u8, at: usize, n: usize) usize {
    std.debug.assert(at <= text.len);
    var i = at;
    var k: usize = 0;
    while (i > 0 and k < n) : (k += 1) {
        i -= 1;
        while (i > 0 and (text[i] & 0xC0) == 0x80) i -= 1;
    }
    return i;
}

// Where `n` characters on from `at` end.
fn fwd_chars(text: []const u8, at: usize, n: usize) usize {
    std.debug.assert(at <= text.len);
    var i = at;
    var k: usize = 0;
    while (i < text.len and k < n) : (k += 1) {
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    }
    return @min(i, text.len);
}

fn shown(text: []const u8, c: Cut) usize {
    return chars(text[c.start..c.end]) + @intFromBool(c.start > 0) + @intFromBool(c.end < text.len);
}

const testing = std.testing;

test "a short URL shows whole" {
    const c = cut("{{HOST}}/ping", 36, null, 0);
    try testing.expectEqual(@as(usize, 0), c.start);
    try testing.expectEqual(@as(usize, 13), c.end);
}

test "a variable head goes first and the path tail stays" {
    const url = "{{HOST}}:{{PORT}}/{{GROUP}}/inquiry/domestic-transfer-callback";
    const c = cut(url, 36, null, 0);
    try testing.expectEqualStrings("/inquiry/domestic-transfer-callback", url[c.start..c.end]);
    try testing.expect(shown(url, c) <= 36);
    const wide = cut(url, 48, null, 0);
    try testing.expectEqualStrings("/{{GROUP}}/inquiry/domestic-transfer-callback", url[wide.start..wide.end]);
}

test "a run of variables with no gap goes as one head" {
    const url = "{{EASYLINK_TRUSTPAY_URL}}{{EASYLINK_TRUSTPAY_PORT}}/{{EASYLINK_TRUSTPAY_PATH}}/v1/transfer/inquiry";
    const c = cut(url, 36, null, 0);
    try testing.expectEqualStrings("/v1/transfer/inquiry", url[c.start..c.end]);
    try testing.expect(shown(url, c) <= 36);
}

test "a scheme and host go before the path" {
    const url = "https://sandbox.partner-bank.example.com/v2/transfers/domestic/inquiry/status";
    const c = cut(url, 36, null, 0);
    try testing.expectEqualStrings("/transfers/domestic/inquiry/status", url[c.start..c.end]);
}

test "a last segment too long for the column keeps its end" {
    const url = "{{HOST}}/a-very-long-final-segment-that-never-fits-in-the-column";
    const c = cut(url, 20, null, 0);
    try testing.expect(std.mem.endsWith(u8, url, url[c.start..c.end]));
    try testing.expectEqual(@as(usize, 20), shown(url, c));
}

test "a hit in the hidden head stays in view between two ellipses" {
    const url = "{{EASYLINK_TRUSTPAY_URL}}{{EASYLINK_TRUSTPAY_PORT}}/{{EASYLINK_TRUSTPAY_PATH}}/v1/transfer/inquiry";
    const p = std.mem.indexOf(u8, url, "PORT").?;
    const c = cut(url, 36, p, 4);
    try testing.expect(c.start > 0 and c.start <= p);
    try testing.expect(c.end >= p + 4 and c.end < url.len);
    try testing.expect(shown(url, c) <= 36);
}

test "a hit in the tail keeps the tail view" {
    const url = "{{HOST}}:{{PORT}}/{{GROUP}}/inquiry/domestic-transfer-callback";
    const p = std.mem.indexOf(u8, url, "callback").?;
    const c = cut(url, 36, p, 8);
    try testing.expectEqualStrings("/inquiry/domestic-transfer-callback", url[c.start..c.end]);
}

test "a hit at the very start needs no leading ellipsis" {
    const url = "{{HOST}}:{{PORT}}/{{GROUP}}/inquiry/domestic-transfer-callback";
    const c = cut(url, 36, 2, 4);
    try testing.expectEqual(@as(usize, 0), c.start);
    try testing.expect(c.end < url.len);
    try testing.expect(shown(url, c) <= 36);
}
