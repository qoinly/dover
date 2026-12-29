const std = @import("std");

// A JSON body may carry // and /* */ notes; a server would reject them, so they go before the
// body is sent. Text inside a "string" is kept as written, so "https://a//b" stays whole. A line
// left with nothing but a note goes with its newline; a note after a value takes the spaces
// before it. An unclosed /* is kept from there on, so the server's error points at it.
pub fn strip(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '/') == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(a, text.len);
    var line_start: usize = 0; // where the current line starts in `out`
    var noted = false; // the current line had a note taken out
    var in_string = false;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_string) {
            out.appendAssumeCapacity(c);
            if (c == '\\' and i + 1 < text.len) {
                out.appendAssumeCapacity(text[i + 1]);
                i += 2;
                continue;
            }
            if (c == '"' or c == '\n') in_string = false;
            if (c == '\n') {
                line_start = out.items.len;
                noted = false;
            }
            i += 1;
            continue;
        }
        if (c == '"') {
            in_string = true;
            out.appendAssumeCapacity(c);
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < text.len and text[i + 1] == '/') {
            const nl = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
            i = if (nl > i and nl < text.len and text[nl - 1] == '\r') nl - 1 else nl;
            noted = true;
            continue;
        }
        if (c == '/' and i + 1 < text.len and text[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, text, i + 2, "*/") orelse {
                out.appendSliceAssumeCapacity(text[i..]);
                break;
            };
            i = close + 2;
            noted = true;
            continue;
        }
        const nl_len: usize = if (c == '\n') 1 else if (c == '\r' and i + 1 < text.len and text[i + 1] == '\n') 2 else 0;
        if (nl_len > 0) {
            end_line(&out, line_start, noted);
            if (!(noted and out.items.len == line_start)) out.appendSliceAssumeCapacity(text[i .. i + nl_len]);
            line_start = out.items.len;
            noted = false;
            i += nl_len;
            continue;
        }
        out.appendAssumeCapacity(c);
        i += 1;
    }
    end_line(&out, line_start, noted);
    // A last line that held only a note takes the newline before it too.
    if (noted and out.items.len == line_start and line_start > 0) {
        var end = line_start - 1;
        if (end > 0 and out.items[end - 1] == '\r') end -= 1;
        out.shrinkRetainingCapacity(end);
    }
    std.debug.assert(out.items.len <= text.len);
    return out.items;
}

// A line a note was taken from loses its trailing spaces, and all of itself when that was all.
fn end_line(out: *std.ArrayList(u8), line_start: usize, noted: bool) void {
    std.debug.assert(line_start <= out.items.len);
    if (!noted) return;
    const kept = std.mem.trimEnd(u8, out.items[line_start..], " \t");
    out.shrinkRetainingCapacity(line_start + kept.len);
}

const testing = std.testing;

fn expect_strip(want: []const u8, text: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(want, try strip(arena.allocator(), text));
}

test "json_comments: text with no slash comes back as it is" {
    const text = "{\"a\": 1}";
    try testing.expectEqual(text.ptr, (try strip(testing.allocator, text)).ptr);
}

test "json_comments: line notes go, with a line that held only a note" {
    try expect_strip("{\n  \"id\": 42,\n  \"name\": \"Budi\",\n  \"on\": true\n}",
        \\{
        \\  // user id
        \\  "id": 42,
        \\  "name": "Budi", // after a value
        \\  "on": true
        \\}
    );
}

test "json_comments: block notes go, across lines and inside an array" {
    try expect_strip("{\n  \"items\": [  1, 2 ],\n  \"n\": 1\n}",
        \\{
        \\  /* two
        \\     lines */
        \\  "items": [ /* inline */ 1, 2 ],
        \\  "n": 1
        \\}
    );
}

test "json_comments: a note before and after the object" {
    try expect_strip("{\n  \"a\": 1\n}", "/* Root */\n{\n  \"a\": 1\n}\n// end");
    try expect_strip(" { \"a\": 1 }", "/* Root */ { \"a\": 1 }");
}

test "json_comments: slashes inside strings stay" {
    const text =
        \\{"url": "https://example.com/a//b", "t": "x // y", "g": "/* z */", "e": "q \" // w"}
    ;
    try expect_strip(text, text);
}

test "json_comments: variables stay, in strings and out" {
    try expect_strip("{\"env\": \"{{env}}\",\n\"n\": {{n}}}", "{\"env\": \"{{env}}\", // {{note}}\n\"n\": {{n}}} /* {{x}} */");
}

test "json_comments: a slash that starts no note stays" {
    try expect_strip("{\"a\": 1 / 2}", "{\"a\": 1 / 2}");
    try expect_strip("[1]/", "[1]/");
}

test "json_comments: an unclosed block note is kept from where it opens" {
    try expect_strip("{\"a\": 1 /* open", "{\"a\": 1 /* open");
}

test "json_comments: CRLF lines keep their endings" {
    try expect_strip("{\r\n\"a\": 1\r\n}", "{\r\n// x\r\n\"a\": 1 // y\r\n}");
}

test "json_comments: every result parses as JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][]const u8{
        "// head\n{\n\n  // first\n  \"a\": 1,\n\n  /* last */\n  \"b\": [\n    // in\n    \"x\",\n    \"y\" // end\n  ]\n}\n// foot",
        "{\n  \"keep\": 1,\n  // \"removed\": 2,\n  /* \"also\": 3, */\n  \"end\": true\n}",
    };
    for (cases) |c| {
        const s = try strip(a, c);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, s, .{});
        try testing.expect(v == .object);
        try testing.expect(v.object.get("removed") == null);
    }
}
