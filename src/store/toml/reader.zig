const std = @import("std");
const ast = @import("ast.zig");

// A parser for the TOML subset Dover writes: root scalars, `[table]` and
// `[[array]]` headers (kept as flat path-keyed sections), single-line basic
// strings, integers, booleans, and `'''` literal multi-line strings (verbatim,
// used for request bodies and scripts). Keys and string values are duped into
// `arena`, so the input buffer may be freed. Unknown keys are kept for the codec
// to ignore; missing keys fall back to model defaults at decode time.

pub const Error = error{ UnterminatedString, BadEscape, NotToml } || std.mem.Allocator.Error;

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) Error!ast.Doc {
    var root: std.ArrayList(ast.Pair) = .empty;
    var sections: std.ArrayList(ast.Section) = .empty;
    var cur: std.ArrayList(ast.Pair) = .empty;
    var cur_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < bytes.len) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, i, '\n') orelse bytes.len;
        const line = std.mem.trim(u8, bytes[i..nl], " \t\r");
        if (line.len == 0 or line[0] == '#') {
            i = nl + 1;
            continue;
        }
        if (line[0] == '[') {
            // `[name]` or `[[name]]`, then nothing but an optional comment.
            const close = std.mem.indexOfScalar(u8, line, ']') orelse return error.NotToml;
            var end = close + 1;
            while (end < line.len and line[end] == ']') end += 1;
            const tail = std.mem.trim(u8, line[end..], " \t");
            if (tail.len > 0 and tail[0] != '#') return error.NotToml;
            if (cur_path) |p| {
                try sections.append(arena, .{ .path = p, .table = .{ .pairs = try cur.toOwnedSlice(arena) } });
            }
            cur = .empty;
            cur_path = try arena.dupe(u8, parse_header(line[0..end]));
            i = nl + 1;
            continue;
        }

        // Neither a header nor `key = value`: not a file Dover wrote, so it is refused rather than
        // read as an empty one.
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.NotToml;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const rest = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (key.len == 0 or rest.len == 0) {
            i = nl + 1;
            continue;
        }

        var value: ast.Value = undefined;
        const literal = std.mem.startsWith(u8, rest, "'''");
        if (literal or std.mem.startsWith(u8, rest, "\"\"\"")) {
            const open = @intFromPtr(rest.ptr) - @intFromPtr(bytes.ptr);
            const ml = try multiline(arena, bytes, open, !literal);
            value = .{ .string = ml.value };
            const after = std.mem.indexOfScalarPos(u8, bytes, ml.end, '\n') orelse bytes.len;
            i = after + 1;
        } else {
            value = try parse_scalar(arena, rest);
            i = nl + 1;
        }

        const pair: ast.Pair = .{ .key = try arena.dupe(u8, key), .value = value };
        if (cur_path == null) try root.append(arena, pair) else try cur.append(arena, pair);
    }

    if (cur_path) |p| {
        try sections.append(arena, .{ .path = p, .table = .{ .pairs = try cur.toOwnedSlice(arena) } });
    }
    return .{
        .root = .{ .pairs = try root.toOwnedSlice(arena) },
        .sections = try sections.toOwnedSlice(arena),
    };
}

// `[body]` gives "body", `[[params]]` "params", `[[body.form_entries]]` "body.form_entries".
fn parse_header(line: []const u8) []const u8 {
    var s = line;
    if (std.mem.startsWith(u8, s, "[[")) s = s[2..] else if (s[0] == '[') s = s[1..];
    if (std.mem.endsWith(u8, s, "]]")) s = s[0 .. s.len - 2] else if (s.len > 0 and s[s.len - 1] == ']') s = s[0 .. s.len - 1];
    return std.mem.trim(u8, s, " \t");
}

fn parse_scalar(arena: std.mem.Allocator, rest: []const u8) Error!ast.Value {
    if (rest[0] == '"') return .{ .string = try parse_basic(arena, rest) };
    if (std.mem.eql(u8, rest, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, rest, "false")) return .{ .boolean = false };
    const num = strip_inline_comment(rest);
    if (std.fmt.parseInt(i64, num, 10)) |n| return .{ .int = n } else |_| {
        // A bad or overflowing hand edit stays a string rather than failing the document;
        // get_int then returns null and the decoder uses the default.
        return .{ .string = try arena.dupe(u8, rest) };
    }
}

const Multiline = struct { value: []const u8, end: usize };

// A multi-line string whose delimiter (''' literal, """ basic) starts at `open`. As TOML has it,
// the content starts right after the delimiter, less a newline straight after it, and runs to
// the closing delimiter; a basic one takes escapes and a line-ending backslash. `end` is the
// index after the closing delimiter.
fn multiline(
    arena: std.mem.Allocator,
    bytes: []const u8,
    open: usize,
    basic: bool,
) Error!Multiline {
    std.debug.assert(open + 3 <= bytes.len);
    const delim: []const u8 = if (basic) "\"\"\"" else "'''";
    var start = open + 3;
    if (std.mem.startsWith(u8, bytes[start..], "\r\n")) {
        start += 2;
    } else if (start < bytes.len and bytes[start] == '\n') start += 1;
    if (!basic) {
        const close = std.mem.indexOfPos(u8, bytes, start, delim) orelse
            return error.UnterminatedString;
        const extra = extra_quotes(bytes, close, '\'');
        const value = try arena.dupe(u8, bytes[start .. close + extra]);
        return .{ .value = value, .end = close + 3 + extra };
    }
    var out: std.ArrayList(u8) = .empty;
    var j = start;
    while (j < bytes.len) {
        if (std.mem.startsWith(u8, bytes[j..], delim)) {
            std.debug.assert(j >= start);
            const extra = extra_quotes(bytes, j, '"');
            try out.appendNTimes(arena, '"', extra);
            return .{ .value = try out.toOwnedSlice(arena), .end = j + 3 + extra };
        }
        if (bytes[j] == '\\' and j + 1 < bytes.len) {
            j = try basic_escape(arena, &out, bytes, j);
            continue;
        }
        try out.append(arena, bytes[j]);
        j += 1;
    }
    return error.UnterminatedString;
}

// One or two quotes just before a closing delimiter at `close` belong to the content (TOML):
// `'''a''''` reads "a'". The delimiter is the last three of the run.
fn extra_quotes(bytes: []const u8, close: usize, q: u8) usize {
    std.debug.assert(close + 3 <= bytes.len);
    var n: usize = 0;
    while (n < 2 and close + 3 + n < bytes.len and bytes[close + 3 + n] == q) n += 1;
    std.debug.assert(n <= 2);
    return n;
}

// The escape at `j` (a backslash) in a multi-line basic string: its character, or for a
// backslash ending a line, nothing up to the next non-blank. Returns the index after it.
fn basic_escape(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    bytes: []const u8,
    j: usize,
) Error!usize {
    std.debug.assert(bytes[j] == '\\' and j + 1 < bytes.len);
    var k = j + 1;
    while (k < bytes.len and (bytes[k] == ' ' or bytes[k] == '\t')) k += 1;
    if (k < bytes.len and (bytes[k] == '\n' or bytes[k] == '\r')) {
        while (k < bytes.len and std.ascii.isWhitespace(bytes[k])) k += 1;
        return k; // a line-ending backslash: the newline and the indent after it go
    }
    std.debug.assert(k <= bytes.len);
    return escape(arena, out, bytes, j);
}

// A single-line basic (double-quoted) string with the escapes the writer emits.
fn parse_basic(arena: std.mem.Allocator, rest: []const u8) Error![]const u8 {
    std.debug.assert(rest.len > 0 and rest[0] == '"');
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < rest.len) {
        const ch = rest[i];
        if (ch == '"') break;
        if (ch == '\\') {
            i = try escape(arena, &out, rest, i);
            continue;
        }
        try out.append(arena, ch);
        i += 1;
    }
    std.debug.assert(i <= rest.len);
    return out.toOwnedSlice(arena);
}

// The escape at `j` (a backslash) in a basic string, as TOML defines them: \b \t \n \f \r \"
// \\ \uXXXX \UXXXXXXXX. Any other, or a code point that isn't one, is an error rather than
// text read differently from what was meant. Returns the index after it.
fn escape(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    bytes: []const u8,
    j: usize,
) Error!usize {
    std.debug.assert(bytes[j] == '\\');
    if (j + 1 >= bytes.len) return error.BadEscape;
    const simple: ?u8 = switch (bytes[j + 1]) {
        'b' => 0x08,
        't' => '\t',
        'n' => '\n',
        'f' => 0x0c,
        'r' => '\r',
        '"' => '"',
        '\\' => '\\',
        else => null,
    };
    if (simple) |c| {
        try out.append(arena, c);
        return j + 2;
    }
    const digits: usize = switch (bytes[j + 1]) {
        'u' => 4,
        'U' => 8,
        else => return error.BadEscape,
    };
    if (j + 2 + digits > bytes.len) return error.BadEscape;
    const hex = bytes[j + 2 .. j + 2 + digits];
    for (hex) |c| if (!std.ascii.isHex(c)) return error.BadEscape; // parseInt would take '+' and '_'
    const cp = std.fmt.parseInt(u21, hex, 16) catch return error.BadEscape;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return error.BadEscape;
    try out.appendSlice(arena, buf[0..n]);
    std.debug.assert(n >= 1);
    return j + 2 + digits;
}

// Trim a trailing ` # comment` from a non-string value (hand edits may add one).
fn strip_inline_comment(rest: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, rest, '#')) |h| {
        return std.mem.trim(u8, rest[0..h], " \t");
    }
    return rest;
}

const writer = @import("writer.zig");

test "scalar round trip" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var w = writer.Writer{ .buf = &buf, .gpa = std.testing.allocator };
    try w.string("name", "List Posts");
    try w.int("seq", 20);
    try w.boolean("enabled", true);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), buf.items);
    try std.testing.expectEqualStrings("List Posts", doc.root.get_string("name").?);
    try std.testing.expectEqual(@as(i64, 20), doc.root.get_int("seq").?);
    try std.testing.expectEqual(true, doc.root.get_bool("enabled").?);
}

test "string escapes round trip" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var w = writer.Writer{ .buf = &buf, .gpa = std.testing.allocator };
    try w.string("url", "a\"b\\c\td");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), buf.items);
    try std.testing.expectEqualStrings("a\"b\\c\td", doc.root.get_string("url").?);
}

test "literal multiline round trip verbatim" {
    const body = "{\n  \"title\": \"a\\nb\",\n  \"n\": 1\n}";
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var w = writer.Writer{ .buf = &buf, .gpa = std.testing.allocator };
    try w.string("raw_text", body);
    // written as a ''' block, so the JSON \n is not escaped
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "'''") != null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), buf.items);
    try std.testing.expectEqualStrings(body, doc.root.get_string("raw_text").?);
}

test "multiline value ending in a quote round trips" {
    // A multi-line value ending in ' must not go into a ''' block: its trailing quote would
    // merge with the closing delimiter.
    for ([_][]const u8{ "a\nb'", "a\nb''", "SELECT *\nFROM t WHERE name = 'x'", "run();\necho 'done'" }) |val| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        var w = writer.Writer{ .buf = &buf, .gpa = std.testing.allocator };
        try w.string("v", val);

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const doc = try parse(arena.allocator(), buf.items);
        try std.testing.expectEqualStrings(val, doc.root.get_string("v").?);
    }
}

test "malformed integer does not abort the document" {
    const src =
        \\id = "req_1"
        \\seq = not-a-number
        \\big = 10000000000000000000
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), src);
    try std.testing.expectEqualStrings("req_1", doc.root.get_string("id").?);
    try std.testing.expect(doc.root.get_int("seq") == null);
    try std.testing.expect(doc.root.get_int("big") == null);
}

test "sections and dotted paths" {
    const src =
        \\id = "req_1"
        \\
        \\[[params]]
        \\key = "a"
        \\
        \\[[params]]
        \\key = "b"
        \\
        \\[body]
        \\kind = "form"
        \\
        \\[[body.form_entries]]
        \\key = "f"
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), src);
    try std.testing.expectEqualStrings("req_1", doc.root.get_string("id").?);
    try std.testing.expectEqual(@as(usize, 4), doc.sections.len);
    try std.testing.expectEqualStrings("params", doc.sections[0].path);
    try std.testing.expectEqualStrings("a", doc.sections[0].table.get_string("key").?);
    try std.testing.expectEqualStrings("b", doc.sections[1].table.get_string("key").?);
    try std.testing.expectEqualStrings("body", doc.sections[2].path);
    try std.testing.expectEqualStrings("body.form_entries", doc.sections[3].path);
}

test "a multi-line string keeps text on its delimiter's line and drops only a newline after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\same = '''{
        \\  "a": 1
        \\}'''
        \\next = '''
        \\first
        \\second'''
        \\one = '''inline'''
        \\basic = """{\t\"b\": 2}
        \\"""
        \\folded = """
        \\one \
        \\   two"""
        \\after = 7
        \\
    ;
    const doc = try parse(a, src);
    try std.testing.expectEqualStrings("{\n  \"a\": 1\n}", doc.root.get_string("same").?);
    try std.testing.expectEqualStrings("first\nsecond", doc.root.get_string("next").?);
    try std.testing.expectEqualStrings("inline", doc.root.get_string("one").?);
    try std.testing.expectEqualStrings("{\t\"b\": 2}\n", doc.root.get_string("basic").?);
    try std.testing.expectEqualStrings("one two", doc.root.get_string("folded").?);
    try std.testing.expectEqual(@as(?i64, 7), doc.root.get_int("after"));
    const crlf = try parse(a, "x = '''\r\nline'''\r\n");
    try std.testing.expectEqualStrings("line", crlf.root.get_string("x").?);
}

test "basic strings take TOML's escapes, reject any other, and closing quotes may hold one or two" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\one = "a\b\f\u00e9\U0001F600z"
        \\many = """\u00e9\
        \\   x"""
        \\lit = '''a''''
        \\lit2 = '''b'''''
        \\bas = """c""""
        \\
    ;
    const doc = try parse(a, src);
    try std.testing.expectEqualStrings("a\x08\x0c\u{e9}\u{1f600}z", doc.root.get_string("one").?);
    try std.testing.expectEqualStrings("\u{e9}x", doc.root.get_string("many").?);
    try std.testing.expectEqualStrings("a'", doc.root.get_string("lit").?);
    try std.testing.expectEqualStrings("b''", doc.root.get_string("lit2").?);
    try std.testing.expectEqualStrings("c\"", doc.root.get_string("bas").?);
    try std.testing.expectError(error.BadEscape, parse(a, "x = \"a\\qb\"\n"));
    try std.testing.expectError(error.BadEscape, parse(a, "x = \"\"\"\\u12\"\"\"\n"));
    try std.testing.expectError(error.BadEscape, parse(a, "x = \"\\uD800\"\n")); // not a scalar
}

test "a \\u escape takes exactly hex digits, no sign or separators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.BadEscape, parse(a, "k = \"\\u+123\"\n"));
    try std.testing.expectError(error.BadEscape, parse(a, "k = \"\\u1_23\"\n"));
}

test "a line that is neither a header nor key = value is refused" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectError(error.NotToml, parse(a, "this is [not toml\n"));
    try std.testing.expectError(error.NotToml, parse(a, "name = \"x\"\n[body\n"));
    try std.testing.expectError(error.NotToml, parse(a, "[request]\nname = \"x\"\njunk\n"));
    try std.testing.expectError(error.NotToml, parse(a, "[body] junk\n"));
    const commented = try parse(a, "[body] # a note\ntext = \"y\"\n");
    try std.testing.expectEqualStrings("body", commented.sections[0].path);
    const ok = try parse(a, "# note\n\nname = \"x\"\n[body]\ntext = '''\nno equals here\n[nor a header\n'''\n");
    try std.testing.expectEqualStrings("x", ok.root.get_string("name").?);
}
