const std = @import("std");

// A JavaScript tokenizer for rewriting imported scripts: it tells code from strings, template
// text, comments and regex literals, so a rewrite only ever touches real identifiers. The tokens
// tile the source exactly (every byte is in one token), so unchanged spans copy through as is.
// Template literals split at `${` / `}` and the expressions between are tokenized as code.

pub const Kind = enum {
    space, // whitespace, newlines included
    comment,
    ident, // identifiers and keywords
    number,
    string,
    template_full, // `...` with no substitution
    template_head, // `...${
    template_middle, // }...${
    template_tail, // }...`
    regex,
    punct,
};

pub const Token = struct {
    kind: Kind,
    start: u32,
    end: u32,

    pub fn text(t: Token, src: []const u8) []const u8 {
        return src[t.start..t.end];
    }
};

// Longest first, so `===` wins over `==` and `=`.
const puncts = [_][]const u8{
    ">>>=", "...", "===", "!==", "**=", "<<=", ">>=", ">>>", "&&=", "||=", "??=",
    "=>",   "==",  "!=",  "<=",  ">=",  "&&",  "||",  "??",  "?.",  "++",  "--",
    "+=",   "-=",  "*=",  "/=",  "%=",  "&=",  "|=",  "^=",  "**",  "<<",  ">>",
};

pub fn tokenize(a: std.mem.Allocator, src: []const u8) ![]Token {
    var out: std.ArrayList(Token) = .empty;
    // One entry per open `${`: the `{` depth inside that substitution, so its closing `}` is told
    // from the braces of an object or block written inside it.
    var subst: std.ArrayList(u32) = .empty;
    var i: usize = 0;
    while (i < src.len) {
        const start = i;
        const c = src[i];
        var kind: Kind = .punct;
        if (is_space(c)) {
            while (i < src.len and is_space(src[i])) i += 1;
            kind = .space;
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
            kind = .comment;
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i = if (std.mem.indexOfPos(u8, src, i + 2, "*/")) |e| e + 2 else src.len;
            kind = .comment;
        } else if (is_ident_start(c)) {
            while (i < src.len and is_ident_part(src[i])) i += 1;
            kind = .ident;
        } else if (std.ascii.isDigit(c) or (c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '.' or src[i] == '_')) i += 1;
            kind = .number;
        } else if (c == '"' or c == '\'') {
            i = skip_string(src, i);
            kind = .string;
        } else if (c == '`') {
            const r = scan_template(src, i + 1);
            i = r.end;
            kind = if (r.opens) .template_head else .template_full;
            if (r.opens) try subst.append(a, 0);
        } else if (c == '}' and subst.items.len > 0 and subst.items[subst.items.len - 1] == 0) {
            _ = subst.pop();
            const r = scan_template(src, i + 1);
            i = r.end;
            kind = if (r.opens) .template_middle else .template_tail;
            if (r.opens) try subst.append(a, 0);
        } else if (c == '/' and regex_allowed(src, out.items)) {
            i = skip_regex(src, i);
            kind = .regex;
        } else {
            i += punct_len(src[i..]);
            if (subst.items.len > 0) {
                const top = &subst.items[subst.items.len - 1];
                if (c == '{') top.* += 1;
                if (c == '}') top.* -|= 1;
            }
        }
        std.debug.assert(i > start);
        try out.append(a, .{ .kind = kind, .start = @intCast(start), .end = @intCast(i) });
    }
    return out.toOwnedSlice(a);
}

fn is_space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn is_ident_start(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80;
}

fn is_ident_part(c: u8) bool {
    return is_ident_start(c) or std.ascii.isDigit(c);
}

fn punct_len(s: []const u8) usize {
    for (puncts) |p| if (std.mem.startsWith(u8, s, p)) return p.len;
    return 1;
}

// Past a '...' or "..." string starting at `i`. An unterminated string ends at the line break.
fn skip_string(src: []const u8, i: usize) usize {
    const q = src[i];
    var j = i + 1;
    while (j < src.len) : (j += 1) {
        if (src[j] == '\\') {
            j += 1;
            continue;
        }
        if (src[j] == q) return j + 1;
        if (src[j] == '\n') return j;
    }
    return src.len;
}

const TemplateEnd = struct { end: usize, opens: bool };

// Template text from `i` up to and including the closing backtick or the next `${`.
fn scan_template(src: []const u8, i: usize) TemplateEnd {
    var j = i;
    while (j < src.len) : (j += 1) {
        if (src[j] == '\\') {
            j += 1;
            continue;
        }
        if (src[j] == '`') return .{ .end = j + 1, .opens = false };
        if (src[j] == '$' and j + 1 < src.len and src[j + 1] == '{') return .{ .end = j + 2, .opens = true };
    }
    return .{ .end = src.len, .opens = false };
}

// Past a /regex/flags literal starting at `i`. A `/` inside a [class] does not close it.
fn skip_regex(src: []const u8, i: usize) usize {
    var j = i + 1;
    var in_class = false;
    while (j < src.len) : (j += 1) {
        const c = src[j];
        if (c == '\\') {
            j += 1;
            continue;
        }
        if (c == '\n') return j;
        if (c == '[') in_class = true;
        if (c == ']') in_class = false;
        if (c == '/' and !in_class) {
            j += 1;
            while (j < src.len and is_ident_part(src[j])) j += 1;
            return j;
        }
    }
    return src.len;
}

const regex_keywords = [_][]const u8{
    "return", "typeof", "instanceof", "in", "of",   "new",   "delete",
    "void",   "throw",  "case",       "do", "else", "yield", "await",
};

// A `/` starts a regex where an expression may begin: at the start, after an operator or an
// opening bracket, after a keyword like `return`, or after the `)` closing an if/while/for
// head. After a value (name, number, string, `)`, `]`) it is division; so is a `/` after a
// keyword used as a property name (`b.in / 2`).
fn regex_allowed(src: []const u8, toks: []const Token) bool {
    const k = prev_sig(toks, toks.len) orelse return true;
    const t = toks[k];
    switch (t.kind) {
        .space, .comment => unreachable,
        .number, .string, .regex, .template_full, .template_tail => return false,
        .template_head, .template_middle => return true,
        .ident => {
            if (prev_sig(toks, k)) |d| if (is_dot(src, toks[d])) return false;
            for (regex_keywords) |kw| if (std.mem.eql(u8, t.text(src), kw)) return true;
            return false;
        },
        .punct => {
            const p = t.text(src);
            if (std.mem.eql(u8, p, ")")) return closes_statement_head(src, toks, k);
            return !(std.mem.eql(u8, p, "]") or std.mem.eql(u8, p, "}") or
                std.mem.eql(u8, p, "++") or std.mem.eql(u8, p, "--"));
        },
    }
}

fn prev_sig(toks: []const Token, before: usize) ?usize {
    var k = before;
    while (k > 0) {
        k -= 1;
        if (toks[k].kind != .space and toks[k].kind != .comment) return k;
    }
    return null;
}

fn is_dot(src: []const u8, t: Token) bool {
    return t.kind == .punct and (std.mem.eql(u8, t.text(src), ".") or std.mem.eql(u8, t.text(src), "?."));
}

// Whether the `)` at `close` ends the head of an if/while/for/with statement, after which an
// expression statement (and so a regex) may begin.
fn closes_statement_head(src: []const u8, toks: []const Token, close: usize) bool {
    var depth: usize = 0;
    var k = close + 1;
    while (k > 0) {
        k -= 1;
        if (toks[k].kind != .punct) continue;
        const p = toks[k].text(src);
        if (std.mem.eql(u8, p, ")")) depth += 1;
        if (std.mem.eql(u8, p, "(")) {
            depth -= 1;
            if (depth > 0) continue;
            const kw = prev_sig(toks, k) orelse return false;
            if (toks[kw].kind != .ident) return false;
            const heads = [_][]const u8{ "if", "while", "for", "with" };
            for (heads) |h| if (std.mem.eql(u8, toks[kw].text(src), h)) return true;
            return false;
        }
    }
    return false;
}

const testing = std.testing;

fn kinds(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    const toks = try tokenize(a, src);
    var out: std.ArrayList(u8) = .empty;
    for (toks) |t| {
        if (t.kind == .space) continue;
        try out.append(a, switch (t.kind) {
            .comment => 'c',
            .ident => 'i',
            .number => 'n',
            .string => 's',
            .template_full => 'T',
            .template_head => 'H',
            .template_middle => 'M',
            .template_tail => 'L',
            .regex => 'r',
            .punct => 'p',
            .space => unreachable,
        });
    }
    return out.items;
}

test "tokens tile the source exactly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src = "var a = `x${ {b: 1}.b }y` + 'q\\'s' /* c */ // d\n/re[/]x/g.test(s) / 2";
    const toks = try tokenize(arena.allocator(), src);
    var at: u32 = 0;
    for (toks) |t| {
        try testing.expectEqual(at, t.start);
        at = t.end;
    }
    try testing.expectEqual(@as(u32, src.len), at);
}

test "strings, comments, templates and regex are single tokens" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ipicp", try kinds(a, "a.b // pm.x\n;"));
    try testing.expectEqualStrings("ipsp", try kinds(a, "f('pm.environment.get(1)')"));
    try testing.expectEqualStrings("ipT", try kinds(a, "x=`pm.a`"));
    try testing.expectEqualStrings("ipHipiL", try kinds(a, "x=`a${pm.b}c`"));
    // A brace inside the substitution does not end it.
    try testing.expectEqualStrings("HpipnppiL", try kinds(a, "`${ {k: 1}.k }`"));
    // Nested template inside a substitution.
    try testing.expectEqualStrings("HHiLL", try kinds(a, "`a${`b${c}d`}e`"));
}

test "regex versus division" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ipr", try kinds(a, "x = /pm.x[/]/g"));
    try testing.expectEqualStrings("ipipi", try kinds(a, "a / b / c"));
    try testing.expectEqualStrings("pnppn", try kinds(a, "(1) / 2"));
    try testing.expectEqualStrings("ir", try kinds(a, "return /a/"));
    try testing.expectEqualStrings("cr", try kinds(a, "/* x */ /pm/"));
    // After the head of an if/while/for an expression statement starts, so a regex can.
    try testing.expectEqualStrings("ipiprpipip", try kinds(a, "if (ok) /pm.x/.test(s)"));
    try testing.expectEqualStrings("ipipipprpi", try kinds(a, "while (f(a)) /re/.x"));
    try testing.expectEqualStrings("pipipppn", try kinds(a, "(f(a)) / 2"));
    // A keyword used as a property name is a value, so the slash divides.
    try testing.expectEqualStrings("ipipn", try kinds(a, "b.in / 2"));
    try testing.expectEqualStrings("ipipipn", try kinds(a, "b.of / c / 2"));
}
