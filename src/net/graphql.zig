const std = @import("std");

// Best-effort GraphQL operation scanning: enough to drive the operationName picker and to default
// the operationName in the send envelope, not a full parser. It skips `#` comments and string/block
// strings, then reads the identifier after a top-level `query`/`mutation`/`subscription` keyword.
// Anonymous operations (`{ ... }` or `query { ... }`) contribute no name.

const keywords = [_][]const u8{ "query", "mutation", "subscription" };

// Names of the document's named operations, in source order (arena-owned).
pub fn operation_names(arena: std.mem.Allocator, query: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it: OpIter = .{ .s = query };
    while (it.next()) |name| try out.append(arena, name);
    return out.toOwnedSlice(arena);
}

// The first named operation, or "" when the document is anonymous / has none.
pub fn first_operation_name(query: []const u8) []const u8 {
    var it: OpIter = .{ .s = query };
    return it.next() orelse "";
}

// A structural syntax problem in a GraphQL document, for an inline editor hint. `line`/`col` are
// 1-based; `offset`/`len` are the byte span to underline (the offending token, or the opener for an
// unclosed bracket).
pub const SyntaxError = struct { msg: []const u8, line: u32, col: u32, offset: u32, len: u32 };

// Lightweight structural check: unterminated strings and unbalanced () [] {} brackets, the common
// typos while editing. Skips `#` comments and string/block-string bodies. Not a full parser (no
// field/argument/type validation); returns null when the structure looks well-formed.
pub fn syntax_error(query: []const u8) ?SyntaxError {
    var stack: [128]u8 = undefined; // expected closing brackets
    var op_line: [128]u32 = undefined;
    var op_col: [128]u32 = undefined;
    var op_off: [128]u32 = undefined;
    var sp: usize = 0;
    var line: u32 = 1;
    var col: u32 = 1;
    var i: usize = 0;
    while (i < query.len) {
        const c = query[i];
        if (c == '\n') {
            line += 1;
            col = 1;
            i += 1;
            continue;
        }
        if (c == '#') {
            while (i < query.len and query[i] != '\n') : (i += 1) col += 1;
            continue;
        }
        if (c == '"') {
            const sl = line;
            const sc = col;
            const soff = i;
            if (!skip_string_tracked(query, &i, &line, &col))
                return .{ .msg = "Unterminated string", .line = sl, .col = sc, .offset = @intCast(soff), .len = @intCast(@min(i - soff, 60)) };
            continue;
        }
        switch (c) {
            '{', '[', '(' => {
                if (sp < stack.len) {
                    stack[sp] = if (c == '{') '}' else if (c == '[') ']' else ')';
                    op_line[sp] = line;
                    op_col[sp] = col;
                    op_off[sp] = @intCast(i);
                    sp += 1;
                }
            },
            '}', ']', ')' => {
                if (sp == 0 or stack[sp - 1] != c) return .{ .msg = closer_msg(c), .line = line, .col = col, .offset = @intCast(i), .len = 1 };
                sp -= 1;
            },
            else => {},
        }
        col += 1;
        i += 1;
    }
    if (sp > 0) return .{ .msg = opener_msg(stack[sp - 1]), .line = op_line[sp - 1], .col = op_col[sp - 1], .offset = op_off[sp - 1], .len = 1 };
    return null;
}

fn closer_msg(c: u8) []const u8 {
    return switch (c) {
        '}' => "Unexpected '}'",
        ']' => "Unexpected ']'",
        else => "Unexpected ')'",
    };
}
fn opener_msg(closer: u8) []const u8 {
    return switch (closer) {
        '}' => "Unclosed '{'",
        ']' => "Unclosed '['",
        else => "Unclosed '('",
    };
}

// Advance past a "..." / """block""" string, tracking line/col. Returns false if unterminated.
fn skip_string_tracked(s: []const u8, i: *usize, line: *u32, col: *u32) bool {
    const block = i.* + 2 < s.len and s[i.* + 1] == '"' and s[i.* + 2] == '"';
    const q: usize = if (block) 3 else 1;
    var j = i.* + q;
    col.* += @intCast(q);
    while (j < s.len) {
        if (s[j] == '\n') {
            if (!block) break; // a plain string can't span a newline
            line.* += 1;
            col.* = 1;
            j += 1;
            continue;
        }
        if (block) {
            if (j + 2 < s.len and s[j] == '"' and s[j + 1] == '"' and s[j + 2] == '"') {
                i.* = j + 3;
                col.* += 3;
                return true;
            }
        } else {
            if (s[j] == '\\' and j + 1 < s.len) {
                j += 2;
                col.* += 2;
                continue;
            }
            if (s[j] == '"') {
                i.* = j + 1;
                col.* += 1;
                return true;
            }
        }
        j += 1;
        col.* += 1;
    }
    i.* = j;
    return false;
}

pub const OpType = enum { query, mutation, subscription };

// The operation type of the operation named `op_name` (or the first operation when `op_name` is empty
// or unmatched). Anonymous `{ ... }` or `query { ... }` reads as a query; defaults to query.
pub fn selected_operation_type(query: []const u8, op_name: []const u8) OpType {
    var it: TypeIter = .{ .s = query };
    var first: ?OpType = null;
    while (it.next()) |op| {
        if (first == null) first = op.ty;
        if (op_name.len > 0 and std.mem.eql(u8, op.name, op_name)) return op.ty;
    }
    return first orelse .query;
}

// True when the operation to run is a subscription (which streams rather than a one-shot POST).
pub fn is_subscription(query: []const u8, op_name: []const u8) bool {
    return selected_operation_type(query, op_name) == .subscription;
}

const OpInfo = struct { ty: OpType, name: []const u8 };

// Like OpIter but yields every top-level operation (named or anonymous) with its type, for op-type
// resolution. `name` is "" for an anonymous operation.
const TypeIter = struct {
    s: []const u8,
    i: usize = 0,

    fn next(self: *TypeIter) ?OpInfo {
        while (self.i < self.s.len) {
            const c = self.s[self.i];
            if (c == '#') {
                while (self.i < self.s.len and self.s[self.i] != '\n') self.i += 1;
                continue;
            }
            if (c == '"') {
                skip_str(self.s, &self.i);
                continue;
            }
            if (!is_ident_start(c)) {
                self.i += 1;
                continue;
            }
            const start = self.i;
            while (self.i < self.s.len and is_ident_part(self.s[self.i])) self.i += 1;
            const word = self.s[start..self.i];
            const ty = keyword_type(word) orelse continue;
            const ns = skip_ws_from(self.s, self.i);
            if (ns < self.s.len and is_ident_start(self.s[ns])) {
                const nstart = ns;
                self.i = ns;
                while (self.i < self.s.len and is_ident_part(self.s[self.i])) self.i += 1;
                return .{ .ty = ty, .name = self.s[nstart..self.i] };
            }
            self.i = ns;
            return .{ .ty = ty, .name = "" };
        }
        return null;
    }
};

fn keyword_type(w: []const u8) ?OpType {
    if (std.mem.eql(u8, w, "query")) return .query;
    if (std.mem.eql(u8, w, "mutation")) return .mutation;
    if (std.mem.eql(u8, w, "subscription")) return .subscription;
    return null;
}

// Advance `i.*` past a "..." / """block""" string.
pub fn skip_str(s: []const u8, i: *usize) void {
    if (i.* + 2 < s.len and s[i.* + 1] == '"' and s[i.* + 2] == '"') {
        i.* += 3;
        while (i.* + 2 < s.len and !(s[i.*] == '"' and s[i.* + 1] == '"' and s[i.* + 2] == '"')) i.* += 1;
        i.* = if (i.* + 2 < s.len) i.* + 3 else s.len;
        return;
    }
    i.* += 1;
    while (i.* < s.len and s[i.*] != '"') : (i.* += 1) {
        if (s[i.*] == '\\' and i.* + 1 < s.len) i.* += 1;
    }
    if (i.* < s.len) i.* += 1;
}

pub fn skip_ws_from(s: []const u8, from: usize) usize {
    var j = from;
    while (j < s.len and (s[j] == ' ' or s[j] == '\t' or s[j] == '\n' or s[j] == '\r' or s[j] == ',')) j += 1;
    return j;
}

const OpIter = struct {
    s: []const u8,
    i: usize = 0,

    fn next(self: *OpIter) ?[]const u8 {
        while (self.i < self.s.len) {
            const c = self.s[self.i];
            if (c == '#') { // comment to end of line
                while (self.i < self.s.len and self.s[self.i] != '\n') self.i += 1;
                continue;
            }
            if (c == '"') { // string or """block"""
                self.skip_string();
                continue;
            }
            if (!is_ident_start(c)) {
                self.i += 1;
                continue;
            }
            const start = self.i;
            while (self.i < self.s.len and is_ident_part(self.s[self.i])) self.i += 1;
            const word = self.s[start..self.i];
            if (!is_keyword(word)) continue;
            // A keyword: the next token is the operation name, unless it's `{`/`(`/`@` (anonymous).
            const ns = self.skip_ws();
            if (ns >= self.s.len or !is_ident_start(self.s[ns])) {
                self.i = ns;
                continue;
            }
            const nstart = ns;
            self.i = ns;
            while (self.i < self.s.len and is_ident_part(self.s[self.i])) self.i += 1;
            return self.s[nstart..self.i];
        }
        return null;
    }

    fn skip_string(self: *OpIter) void {
        if (self.i + 2 < self.s.len and self.s[self.i + 1] == '"' and self.s[self.i + 2] == '"') {
            self.i += 3;
            while (self.i + 2 < self.s.len and !(self.s[self.i] == '"' and self.s[self.i + 1] == '"' and self.s[self.i + 2] == '"')) self.i += 1;
            self.i = if (self.i + 2 < self.s.len) self.i + 3 else self.s.len;
            return;
        }
        self.i += 1;
        while (self.i < self.s.len and self.s[self.i] != '"') : (self.i += 1) {
            if (self.s[self.i] == '\\' and self.i + 1 < self.s.len) self.i += 1;
        }
        if (self.i < self.s.len) self.i += 1;
    }

    fn skip_ws(self: *OpIter) usize {
        var j = self.i;
        while (j < self.s.len and (self.s[j] == ' ' or self.s[j] == '\t' or self.s[j] == '\n' or self.s[j] == '\r' or self.s[j] == ',')) j += 1;
        return j;
    }
};

fn is_keyword(w: []const u8) bool {
    for (keywords) |k| if (std.mem.eql(u8, k, w)) return true;
    return false;
}
pub fn is_ident_start(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}
pub fn is_ident_part(c: u8) bool {
    return is_ident_start(c) or (c >= '0' and c <= '9');
}

const testing = std.testing;

test "first_operation_name: anonymous shorthand and explicit anonymous have none" {
    try testing.expectEqualStrings("", first_operation_name("{ country(code: \"ID\") { name } }"));
    try testing.expectEqualStrings("", first_operation_name("query { me { id } }"));
}

test "first_operation_name: named query/mutation" {
    try testing.expectEqualStrings("GetCountry", first_operation_name("query GetCountry($c: ID!) { country(code: $c) { name } }"));
    try testing.expectEqualStrings("AddUser", first_operation_name("mutation AddUser { addUser { id } }"));
}

test "operation_names: multiple named operations in order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\# pick one
        \\query A { a }
        \\mutation B { b }
        \\subscription C { c }
    ;
    const names = try operation_names(arena.allocator(), src);
    try testing.expectEqual(@as(usize, 3), names.len);
    try testing.expectEqualStrings("A", names[0]);
    try testing.expectEqualStrings("B", names[1]);
    try testing.expectEqualStrings("C", names[2]);
}

test "syntax_error: balance + strings" {
    // well-formed: no error
    try testing.expect(syntax_error("query { a b { c } }") == null);
    try testing.expect(syntax_error("{ f(x: \"a}b\") }") == null); // brace inside a string is ignored
    try testing.expect(syntax_error("# } comment\nquery { a }") == null); // brace in a comment ignored
    // unclosed brace points at the opener
    const e1 = syntax_error("query {\n  a\n").?;
    try testing.expectEqualStrings("Unclosed '{'", e1.msg);
    try testing.expectEqual(@as(u32, 1), e1.line);
    try testing.expectEqual(@as(u32, 7), e1.col);
    // stray / mismatched closer both read "Unexpected"
    try testing.expectEqualStrings("Unexpected '}'", syntax_error("}").?.msg);
    try testing.expectEqualStrings("Unexpected ']'", syntax_error("{ a ] }").?.msg);
    // unterminated string
    try testing.expectEqualStrings("Unterminated string", syntax_error("{ f(x: \"oops) }").?.msg);
}

test "selected_operation_type: anonymous, named, and the picked op" {
    try testing.expectEqual(OpType.query, selected_operation_type("{ me { id } }", ""));
    try testing.expectEqual(OpType.query, selected_operation_type("query { me { id } }", ""));
    try testing.expectEqual(OpType.subscription, selected_operation_type("subscription { ticks }", ""));
    try testing.expectEqual(OpType.mutation, selected_operation_type("mutation AddUser { addUser { id } }", ""));
    // multi-op: default = first; a named pick selects that op's type
    const doc = "query A { a }\nsubscription B { b }";
    try testing.expectEqual(OpType.query, selected_operation_type(doc, ""));
    try testing.expectEqual(OpType.subscription, selected_operation_type(doc, "B"));
    try testing.expect(is_subscription("subscription Live { onMsg { text } }", ""));
    try testing.expect(!is_subscription("query Q { a }", ""));
}

test "operation_names: keywords inside strings and comments are ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\# query Fake
        \\query Real { field(arg: "mutation NotReal") }
    ;
    const names = try operation_names(arena.allocator(), src);
    try testing.expectEqual(@as(usize, 1), names.len);
    try testing.expectEqualStrings("Real", names[0]);
}
