const std = @import("std");

// Re-indent JSON / XML into `dst` (clamped to dst.len), returning the byte count. These are
// display formatters: they normalize whitespace for the Preview view, not validators, so a
// malformed body still produces best-effort output rather than an error.

const INDENT = 2;

const Out = struct {
    dst: []u8,
    n: usize = 0,
    total: usize = 0, // what the whole output takes, written or not
    fn ch(self: *Out, c: u8) void {
        self.total += 1;
        if (self.n < self.dst.len) {
            self.dst[self.n] = c;
            self.n += 1;
        }
    }
    fn str(self: *Out, s: []const u8) void {
        for (s) |c| self.ch(c);
    }
    fn indent(self: *Out, depth: usize) void {
        self.ch('\n');
        var k: usize = 0;
        while (k < depth * INDENT) : (k += 1) self.ch(' ');
    }
};

pub fn json(dst: []u8, src: []const u8) usize {
    var o = Out{ .dst = dst };
    json_into(&o, src);
    return o.n;
}

// The length json() would write with room for all of it, to size its buffer exactly.
pub fn json_len(src: []const u8) usize {
    var o = Out{ .dst = &.{} };
    json_into(&o, src);
    std.debug.assert(o.n == 0);
    return o.total;
}

fn json_into(o: *Out, src: []const u8) void {
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (in_str) {
            o.ch(c);
            if (esc) esc = false else if (c == '\\') esc = true else if (c == '"') in_str = false;
            continue;
        }
        switch (c) {
            ' ', '\t', '\n', '\r' => {},
            '"' => {
                in_str = true;
                o.ch(c);
            },
            '{', '[' => {
                o.ch(c);
                const close: u8 = if (c == '{') '}' else ']';
                var j = i + 1;
                while (j < src.len and is_space(src[j])) : (j += 1) {}
                if (j < src.len and src[j] == close) {
                    o.ch(close); // empty container stays compact: {} / []
                    i = j;
                    continue;
                }
                depth += 1;
                o.indent(depth);
            },
            '}', ']' => {
                depth -|= 1;
                o.indent(depth);
                o.ch(c);
            },
            ',' => {
                o.ch(c);
                o.indent(depth);
            },
            ':' => o.str(": "),
            else => o.ch(c),
        }
    }
}

fn is_space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

pub fn xml(dst: []u8, src: []const u8) usize {
    var o = Out{ .dst = dst };
    xml_into(&o, src);
    return o.n;
}

// The length xml() would write with room for all of it.
pub fn xml_len(src: []const u8) usize {
    var o = Out{ .dst = &.{} };
    xml_into(&o, src);
    std.debug.assert(o.n == 0);
    return o.total;
}

fn xml_into(o: *Out, src: []const u8) void {
    var depth: usize = 0;
    var i: usize = 0;
    var wrote_any = false;
    var last_text = false; // keep </b> inline right after text content
    while (i < src.len) {
        if (src[i] == '<') {
            const end = std.mem.indexOfScalarPos(u8, src, i, '>') orelse {
                o.str(src[i..]); // unterminated tag: dump the rest
                break;
            };
            const tag = src[i .. end + 1];
            const kind = tag_kind(tag);
            if (kind == .close) depth -|= 1;
            if (wrote_any and !(kind == .close and last_text)) o.indent(depth);
            o.str(tag);
            wrote_any = true;
            last_text = false;
            if (kind == .open) depth += 1;
            i = end + 1;
        } else {
            // text between tags: collapse surrounding whitespace, keep non-empty content inline
            const start = i;
            while (i < src.len and src[i] != '<') : (i += 1) {}
            const text = std.mem.trim(u8, src[start..i], " \t\r\n");
            if (text.len > 0) {
                o.str(text);
                last_text = true;
            }
        }
    }
}

const TagKind = enum { open, close, selfclose, other };

fn tag_kind(tag: []const u8) TagKind {
    if (tag.len < 2) return .other;
    if (tag[1] == '/') return .close;
    if (tag[1] == '?' or tag[1] == '!') return .other; // <?xml?>, <!-- -->, <![CDATA[
    if (tag.len >= 2 and tag[tag.len - 2] == '/') return .selfclose;
    return .open;
}

const testing = std.testing;

test "json: reindent a minified object" {
    var buf: [256]u8 = undefined;
    const n = json(&buf, "{\"a\":1,\"b\":[2,3],\"c\":{}}");
    try testing.expectEqualStrings(
        "{\n  \"a\": 1,\n  \"b\": [\n    2,\n    3\n  ],\n  \"c\": {}\n}",
        buf[0..n],
    );
}

test "json: strings with braces/commas are untouched" {
    var buf: [128]u8 = undefined;
    const n = json(&buf, "{\"k\":\"a,b{c}\"}");
    try testing.expectEqualStrings("{\n  \"k\": \"a,b{c}\"\n}", buf[0..n]);
}

test "xml: reindent nested elements" {
    var buf: [256]u8 = undefined;
    const n = xml(&buf, "<a><b>hi</b><c/></a>");
    try testing.expectEqualStrings("<a>\n  <b>hi</b>\n  <c/>\n</a>", buf[0..n]);
}
