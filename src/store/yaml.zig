const std = @import("std");

// A YAML-subset parser that produces a std.json.Value tree, so importers read JSON
// and YAML sources the same way. It covers the block-style YAML that OpenAPI 3 specs
// and Insomnia v5 collections use:
// block mappings and sequences by indentation, plain/single/double-quoted scalars,
// block scalars (| and >), inline flow ([...] and {...}), comments, and the ---/...
// document markers (the first document wins). Anchors, aliases, and tags are not
// supported. Everything is allocated in `arena`; the input buffer may be freed after.

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Array = std.json.Array;

pub const Error = error{Malformed} || std.mem.Allocator.Error;

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) Error!Value {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |raw| try lines.append(arena, std.mem.trimEnd(u8, raw, "\r"));

    var p: Parser = .{ .a = arena, .lines = lines.items };
    p.skip_blank();
    if (p.i >= p.lines.len) return .null;
    return p.parse_node(0);
}

const Parser = struct {
    a: std.mem.Allocator,
    lines: [][]const u8,
    i: usize = 0,

    fn skip_blank(self: *Parser) void {
        while (self.i < self.lines.len) {
            const t = std.mem.trim(u8, self.lines[self.i], " \t");
            if (t.len == 0 or t[0] == '#' or std.mem.eql(u8, t, "---") or std.mem.eql(u8, t, "...")) {
                self.i += 1;
            } else break;
        }
    }

    // The content of a line: leading indent removed, a trailing comment stripped.
    fn content(self: *Parser, idx: usize) []const u8 {
        const line = self.lines[idx];
        const ind = indent_of(line);
        return strip_comment(std.mem.trimEnd(u8, line[ind..], " \t"));
    }

    fn parse_node(self: *Parser, min_indent: usize) Error!Value {
        self.skip_blank();
        if (self.i >= self.lines.len) return .null;
        const ind = indent_of(self.lines[self.i]);
        if (ind < min_indent) return .null;
        const c = self.content(self.i);
        if (is_seq_entry(c)) return self.parse_seq(ind);
        if (find_colon(c) != null) return self.parse_map(ind);
        self.i += 1;
        return scalar(self.a, c);
    }

    fn parse_map(self: *Parser, map_indent: usize) Error!Value {
        var obj: ObjectMap = .empty;
        while (self.i < self.lines.len) {
            self.skip_blank();
            if (self.i >= self.lines.len) break;
            const line = self.lines[self.i];
            const ind = indent_of(line);
            if (ind != map_indent) break;
            const c = self.content(self.i);
            const colon = find_colon(c) orelse break;
            const key = try unquote(self.a, std.mem.trim(u8, c[0..colon], " \t"));
            const rest = std.mem.trim(u8, c[colon + 1 ..], " \t");
            var v: Value = undefined;
            if (rest.len == 0) {
                self.i += 1;
                v = try self.parse_node(map_indent + 1);
            } else if (rest[0] == '|' or rest[0] == '>') {
                self.i += 1;
                v = try self.block_scalar(map_indent, rest);
            } else if (rest[0] == '[' or rest[0] == '{') {
                self.i += 1;
                v = try parse_flow(self.a, rest);
            } else {
                self.i += 1;
                v = try scalar(self.a, rest);
            }
            try obj.put(self.a, key, v);
        }
        return .{ .object = obj };
    }

    fn parse_seq(self: *Parser, seq_indent: usize) Error!Value {
        var arr = Array.init(self.a);
        while (self.i < self.lines.len) {
            self.skip_blank();
            if (self.i >= self.lines.len) break;
            const line = self.lines[self.i];
            const ind = indent_of(line);
            if (ind != seq_indent) break;
            const c = self.content(self.i);
            if (!is_seq_entry(c)) break;
            const after = std.mem.trimStart(u8, c[1..], " \t");
            if (after.len == 0) {
                self.i += 1;
                try arr.append(try self.parse_node(seq_indent + 1));
            } else {
                // Rewrite "- rest" as spaces + rest so the item parses as a normal
                // node whose continuation lines align under the rewritten column.
                const item_col = seq_indent + (c.len - after.len);
                const patched = try self.a.alloc(u8, item_col + after.len);
                @memset(patched[0..item_col], ' ');
                @memcpy(patched[item_col..], after);
                self.lines[self.i] = patched;
                try arr.append(try self.parse_node(seq_indent + 1));
            }
        }
        return .{ .array = arr };
    }

    // A | (literal) or > (folded) block scalar: the run of lines indented past the
    // key. Chomping is simplified to "drop the trailing newline"; folded joins lines
    // with spaces, blank lines becoming newlines.
    fn block_scalar(self: *Parser, parent_indent: usize, indicator: []const u8) Error!Value {
        const fold = indicator[0] == '>';
        var buf: std.ArrayList(u8) = .empty;
        var block_indent: ?usize = null;
        var first = true;
        while (self.i < self.lines.len) {
            const line = self.lines[self.i];
            const blank = std.mem.trim(u8, line, " \t").len == 0;
            const ind = indent_of(line);
            if (!blank and ind <= parent_indent) break;
            if (block_indent == null and !blank) block_indent = ind;
            const bi = block_indent orelse (parent_indent + 1);
            const text = if (blank) "" else (if (line.len >= bi) line[bi..] else "");
            if (!first) try buf.append(self.a, if (fold and !blank and buf.items.len > 0 and buf.items[buf.items.len - 1] != '\n') ' ' else '\n');
            try buf.appendSlice(self.a, text);
            first = false;
            self.i += 1;
        }
        const s = std.mem.trimEnd(u8, buf.items, "\n");
        return .{ .string = s };
    }
};

fn indent_of(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') n += 1;
    return n;
}

fn is_seq_entry(c: []const u8) bool {
    return std.mem.eql(u8, c, "-") or std.mem.startsWith(u8, c, "- ");
}

// The mapping-separator colon: a ':' at flow depth 0, outside quotes, followed by a
// space or end of content. Guards against URLs (https://...) reading as a key.
fn find_colon(c: []const u8) ?usize {
    var depth: usize = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < c.len) : (i += 1) {
        const ch = c[i];
        if (quote != 0) {
            if (ch == quote) quote = 0;
            continue;
        }
        switch (ch) {
            '"', '\'' => quote = ch,
            '[', '{' => depth += 1,
            ']', '}' => if (depth > 0) {
                depth -= 1;
            },
            ':' => if (depth == 0 and (i + 1 == c.len or c[i + 1] == ' ')) return i,
            else => {},
        }
    }
    return null;
}

// Cut a trailing " #..." comment: a '#' at line start, or preceded by whitespace,
// outside quotes. A '#' glued to a token (e.g. a URL fragment) is not a comment.
fn strip_comment(c: []const u8) []const u8 {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < c.len) : (i += 1) {
        const ch = c[i];
        if (quote != 0) {
            if (ch == quote) quote = 0;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == '#' and (i == 0 or c[i - 1] == ' ' or c[i - 1] == '\t')) {
            return std.mem.trimEnd(u8, c[0..i], " \t");
        }
    }
    return c;
}

fn scalar(a: std.mem.Allocator, s: []const u8) Error!Value {
    if (s.len == 0) return .null;
    if (s[0] == '"' or s[0] == '\'') return .{ .string = try unquote(a, s) };
    if (std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "~") or std.mem.eql(u8, s, "Null")) return .null;
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "True")) return .{ .bool = true };
    if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "False")) return .{ .bool = false };
    if (looks_numeric(s)) {
        if (std.fmt.parseInt(i64, s, 10)) |n| {
            return .{ .integer = n };
        } else |_| if (std.fmt.parseFloat(f64, s)) |f| {
            if (std.math.isFinite(f)) return .{ .float = f };
        } else |_| {}
    }
    return .{ .string = s };
}

fn looks_numeric(s: []const u8) bool {
    const c = s[0];
    return c == '-' or c == '+' or (c >= '0' and c <= '9');
}

// Strip surrounding quotes and apply the minimal escapes each quoting style needs.
fn unquote(a: std.mem.Allocator, s: []const u8) Error![]const u8 {
    if (s.len < 2) return s;
    if (s[0] == '\'' and s[s.len - 1] == '\'') {
        // Single-quoted: the only escape is '' for '.
        const inner = s[1 .. s.len - 1];
        if (std.mem.indexOf(u8, inner, "''") == null) return inner;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            try out.append(a, inner[i]);
            if (inner[i] == '\'' and i + 1 < inner.len and inner[i + 1] == '\'') i += 1;
        }
        return out.items;
    }
    if (s[0] == '"' and s[s.len - 1] == '"') {
        const inner = s[1 .. s.len - 1];
        if (std.mem.indexOfScalar(u8, inner, '\\') == null) return inner;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            if (inner[i] == '\\' and i + 1 < inner.len) {
                i += 1;
                try out.append(a, switch (inner[i]) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    else => inner[i],
                });
            } else try out.append(a, inner[i]);
        }
        return out.items;
    }
    return s;
}

// A single-line flow collection: [a, b, {k: v}] or {k: v, k2: [1, 2]}. Recursive.
fn parse_flow(a: std.mem.Allocator, s: []const u8) Error!Value {
    var p: Flow = .{ .a = a, .s = s };
    const v = try p.value();
    return v;
}

const Flow = struct {
    a: std.mem.Allocator,
    s: []const u8,
    i: usize = 0,

    fn ws(self: *Flow) void {
        while (self.i < self.s.len and (self.s[self.i] == ' ' or self.s[self.i] == '\t')) self.i += 1;
    }

    fn value(self: *Flow) Error!Value {
        self.ws();
        if (self.i >= self.s.len) return .null;
        const ch = self.s[self.i];
        if (ch == '[') return self.array();
        if (ch == '{') return self.object();
        return scalar(self.a, self.token());
    }

    fn array(self: *Flow) Error!Value {
        var arr = Array.init(self.a);
        self.i += 1; // '['
        self.ws();
        if (self.i < self.s.len and self.s[self.i] == ']') {
            self.i += 1;
            return .{ .array = arr };
        }
        while (self.i < self.s.len) {
            try arr.append(try self.value());
            self.ws();
            if (self.i < self.s.len and self.s[self.i] == ',') {
                self.i += 1;
                continue;
            }
            if (self.i < self.s.len and self.s[self.i] == ']') self.i += 1;
            break;
        }
        return .{ .array = arr };
    }

    fn object(self: *Flow) Error!Value {
        var obj: ObjectMap = .empty;
        self.i += 1; // '{'
        self.ws();
        if (self.i < self.s.len and self.s[self.i] == '}') {
            self.i += 1;
            return .{ .object = obj };
        }
        while (self.i < self.s.len) {
            self.ws();
            const key = try unquote(self.a, self.token_until_colon());
            self.ws();
            if (self.i < self.s.len and self.s[self.i] == ':') self.i += 1;
            try obj.put(self.a, key, try self.value());
            self.ws();
            if (self.i < self.s.len and self.s[self.i] == ',') {
                self.i += 1;
                continue;
            }
            if (self.i < self.s.len and self.s[self.i] == '}') self.i += 1;
            break;
        }
        return .{ .object = obj };
    }

    // A scalar token up to the next , ] } (respecting quotes).
    fn token(self: *Flow) []const u8 {
        self.ws();
        const start = self.i;
        var quote: u8 = 0;
        while (self.i < self.s.len) : (self.i += 1) {
            const ch = self.s[self.i];
            if (quote != 0) {
                if (ch == quote) quote = 0;
                continue;
            }
            if (ch == '"' or ch == '\'') quote = ch else if (ch == ',' or ch == ']' or ch == '}') break;
        }
        return std.mem.trim(u8, self.s[start..self.i], " \t");
    }

    fn token_until_colon(self: *Flow) []const u8 {
        const start = self.i;
        var quote: u8 = 0;
        while (self.i < self.s.len) : (self.i += 1) {
            const ch = self.s[self.i];
            if (quote != 0) {
                if (ch == quote) quote = 0;
                continue;
            }
            if (ch == '"' or ch == '\'') quote = ch else if (ch == ':' or ch == ',' or ch == '}') break;
        }
        return std.mem.trim(u8, self.s[start..self.i], " \t");
    }
};

// A std.json.Value tree as block YAML, for Insomnia v5 exports. Scalars are double-quoted so none
// needs plain-scalar disambiguation, and a sequence entry is a bare `-` with its item indented
// below, which parse() reads back.
pub fn stringify(a: std.mem.Allocator, value: Value) std.mem.Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try emit_node(a, &buf, value, 0);
    return buf.toOwnedSlice(a);
}

fn emit_node(a: std.mem.Allocator, buf: *std.ArrayList(u8), value: Value, indent: usize) std.mem.Allocator.Error!void {
    switch (value) {
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| {
                try pad(a, buf, indent);
                try emit_key(a, buf, e.key_ptr.*);
                try buf.append(a, ':');
                try emit_after_prefix(a, buf, e.value_ptr.*, indent + 2);
            }
        },
        .array => |arr| {
            for (arr.items) |item| {
                try pad(a, buf, indent);
                try buf.append(a, '-');
                try emit_after_prefix(a, buf, item, indent + 2);
            }
        },
        else => {
            try buf.append(a, ' ');
            try emit_scalar(a, buf, value);
            try buf.append(a, '\n');
        },
    }
}

// The value part after a `key:` or `-`: a scalar inline, a non-empty block on the next
// line indented, an empty collection as {}/[].
fn emit_after_prefix(a: std.mem.Allocator, buf: *std.ArrayList(u8), v: Value, child_indent: usize) std.mem.Allocator.Error!void {
    switch (v) {
        .object => |o| {
            if (o.count() == 0) {
                try buf.appendSlice(a, " {}\n");
            } else {
                try buf.append(a, '\n');
                try emit_node(a, buf, v, child_indent);
            }
        },
        .array => |arr| {
            if (arr.items.len == 0) {
                try buf.appendSlice(a, " []\n");
            } else {
                try buf.append(a, '\n');
                try emit_node(a, buf, v, child_indent);
            }
        },
        else => {
            try buf.append(a, ' ');
            try emit_scalar(a, buf, v);
            try buf.append(a, '\n');
        },
    }
}

fn emit_scalar(a: std.mem.Allocator, buf: *std.ArrayList(u8), v: Value) std.mem.Allocator.Error!void {
    switch (v) {
        .string => |s| try emit_quoted(a, buf, s),
        .number_string => |s| try buf.appendSlice(a, s),
        .integer => |n| {
            var tmp: [24]u8 = undefined;
            try buf.appendSlice(a, std.fmt.bufPrint(&tmp, "{d}", .{n}) catch "0");
        },
        .float => |f| {
            var tmp: [32]u8 = undefined;
            try buf.appendSlice(a, std.fmt.bufPrint(&tmp, "{d}", .{f}) catch "0");
        },
        .bool => |x| try buf.appendSlice(a, if (x) "true" else "false"),
        .null => try buf.appendSlice(a, "null"),
        else => try buf.appendSlice(a, "null"),
    }
}

// Keys are plain unless they carry a char that would break the `key:` form.
fn emit_key(a: std.mem.Allocator, buf: *std.ArrayList(u8), key: []const u8) std.mem.Allocator.Error!void {
    if (key.len == 0 or std.mem.indexOfAny(u8, key, ": #\"'") != null) {
        try emit_quoted(a, buf, key);
    } else try buf.appendSlice(a, key);
}

fn emit_quoted(a: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) std.mem.Allocator.Error!void {
    try buf.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try buf.appendSlice(a, "\\\""),
        '\\' => try buf.appendSlice(a, "\\\\"),
        '\n' => try buf.appendSlice(a, "\\n"),
        '\t' => try buf.appendSlice(a, "\\t"),
        '\r' => try buf.appendSlice(a, "\\r"),
        else => try buf.append(a, c),
    };
    try buf.append(a, '"');
}

fn pad(a: std.mem.Allocator, buf: *std.ArrayList(u8), n: usize) std.mem.Allocator.Error!void {
    var k: usize = 0;
    while (k < n) : (k += 1) try buf.append(a, ' ');
}

const testing = std.testing;

fn get(v: Value, key: []const u8) Value {
    return v.object.get(key).?;
}

test "stringify emits block yaml that parses back to the same tree" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\type: collection.insomnia.rest/5.0
        \\name: My API
        \\collection:
        \\  - name: Users
        \\    children:
        \\      - name: Get User
        \\        method: GET
        \\        url: https://api/users/1
        \\        body:
        \\          text: '{"a":1}'
    ;
    const tree = try parse(a, src);
    const out = try stringify(a, tree);
    const back = try parse(a, out);
    try testing.expectEqualStrings("collection.insomnia.rest/5.0", get(back, "type").string);
    try testing.expectEqualStrings("My API", get(back, "name").string);
    const users = get(back, "collection").array.items[0];
    try testing.expectEqualStrings("Users", get(users, "name").string);
    const gu = get(users, "children").array.items[0];
    try testing.expectEqualStrings("Get User", get(gu, "name").string);
    try testing.expectEqualStrings("https://api/users/1", get(gu, "url").string);
    try testing.expectEqualStrings("{\"a\":1}", get(get(gu, "body"), "text").string);
}

test "block mapping, nesting, and scalar typing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\openapi: 3.0.0
        \\info:
        \\  title: My API
        \\  version: 2
        \\enabled: true
        \\missing: null
    ;
    const root = try parse(arena.allocator(), src);
    try testing.expectEqualStrings("3.0.0", get(root, "openapi").string);
    try testing.expectEqualStrings("My API", get(get(root, "info"), "title").string);
    try testing.expectEqual(@as(i64, 2), get(get(root, "info"), "version").integer);
    try testing.expectEqual(true, get(root, "enabled").bool);
    try testing.expectEqual(Value.null, get(root, "missing"));
}

test "block sequence of mappings with inline first key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\headers:
        \\  - name: Accept
        \\    value: application/json
        \\  - name: X-Debug
        \\    value: "1"
        \\servers:
        \\  - url: https://api.example.com/v1
    ;
    const root = try parse(arena.allocator(), src);
    const headers = get(root, "headers").array;
    try testing.expectEqual(@as(usize, 2), headers.items.len);
    try testing.expectEqualStrings("Accept", get(headers.items[0], "name").string);
    try testing.expectEqualStrings("application/json", get(headers.items[0], "value").string);
    try testing.expectEqualStrings("1", get(headers.items[1], "value").string);
    const servers = get(root, "servers").array;
    try testing.expectEqualStrings("https://api.example.com/v1", get(servers.items[0], "url").string);
}

test "block scalar, flow collections, quotes, comments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\name: Get Users # trailing comment
        \\tags: [users, admin]
        \\limits: {min: 1, max: 10}
        \\quoted: "he said \"hi\""
        \\body: |
        \\  line one
        \\  line two
        \\after: done
    ;
    const root = try parse(arena.allocator(), src);
    try testing.expectEqualStrings("Get Users", get(root, "name").string);
    const tags = get(root, "tags").array;
    try testing.expectEqual(@as(usize, 2), tags.items.len);
    try testing.expectEqualStrings("admin", tags.items[1].string);
    try testing.expectEqual(@as(i64, 10), get(get(root, "limits"), "max").integer);
    try testing.expectEqualStrings("he said \"hi\"", get(root, "quoted").string);
    try testing.expectEqualStrings("line one\nline two", get(root, "body").string);
    try testing.expectEqualStrings("done", get(root, "after").string);
}

test "nested sequences and deep mapping under a sequence item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\collection:
        \\  - name: Folder A
        \\    children:
        \\      - name: Get One
        \\        method: GET
        \\        url: https://api/one
        \\  - name: Root Request
        \\    method: POST
    ;
    const root = try parse(arena.allocator(), src);
    const col = get(root, "collection").array;
    try testing.expectEqual(@as(usize, 2), col.items.len);
    try testing.expectEqualStrings("Folder A", get(col.items[0], "name").string);
    const kids = get(col.items[0], "children").array;
    try testing.expectEqual(@as(usize, 1), kids.items.len);
    try testing.expectEqualStrings("Get One", get(kids.items[0], "name").string);
    try testing.expectEqualStrings("https://api/one", get(kids.items[0], "url").string);
    try testing.expectEqualStrings("Root Request", get(col.items[1], "name").string);
}
