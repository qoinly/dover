const std = @import("std");
const zigui = @import("zigui");
const ta = zigui.kit.textarea;
const TextSpan = ta.TextSpan;

// Syntax highlighting that resumes anywhere. Each language is a step function that reads one
// token (a string, a comment, a word, or one uncoloured byte) from a position and a small
// context, so lexing can start at any token boundary it has seen before. A Highlighter keeps
// those boundaries every STRIDE bytes (checkpoints) and lexes only from the one before the
// window an editor draws, so a frame costs the window, not the text.

// jsonc: JSON whose // and /* */ notes are taken out before it is sent, so they read as notes.
pub const Lang = enum { json, jsonc, xml, js, gql, snippet };

// What a token is; the colour comes from the theme when it is drawn, so a theme switch keeps
// every checkpoint.
pub const Role = enum(u8) { key, str, num, lit, lit_medium, com, typ };
pub const ROLES = std.enums.values(Role).len;

// The context a step carries to the next. Only GraphQL has any: what came before a name decides
// whether it is a type. Three bits, so a checkpoint is fixed size whatever the text.
pub const Flags = packed struct(u8) {
    after_on: bool = false, // the previous keyword was `on`: the next name is a type condition
    colon_type: bool = false, // `$var :` was just seen: the next name is the variable's type
    last_var: bool = false, // the previous significant token was a `$variable`
    _pad: u5 = 0,
};

// One step: bytes [start, end) consumed, coloured as `role` (null: left in the text colour).
pub const Step = struct { start: u32, end: u32, role: ?Role, after: Flags };

// How far past a token a lexer looks to colour it (a key's ':', a call's '('). Bounded so an
// edit can only change the colour of tokens that end within this distance before it.
pub const LOOKAHEAD: usize = 256;

pub fn step(lang: Lang, src: []const u8, i: usize, f: Flags) Step {
    std.debug.assert(i < src.len);
    std.debug.assert(src.len <= std.math.maxInt(u32));
    const s = switch (lang) {
        .json => json_step(src, i, f, false),
        .jsonc => json_step(src, i, f, true),
        .xml => xml_step(src, i, f),
        .js => js_step(src, i, f, &JS_KEYWORDS, &JS_GLOBALS, false),
        .snippet => js_step(src, i, f, &SNIPPET_KEYWORDS, &.{}, true),
        .gql => gql_step(src, i, f),
    };
    std.debug.assert(s.start == i and s.end > s.start); // every step moves on
    return s;
}

// Bytes [i, end) left in the text colour.
fn untinted(i: usize, end: usize, f: Flags) Step {
    return .{ .start = @intCast(i), .end = @intCast(end), .role = null, .after = f };
}

fn is_num_part(c: u8) bool {
    return std.ascii.isHex(c) or c == '.' or c == 'x' or c == '_';
}

fn plain(i: usize, f: Flags) Step {
    return .{ .start = @intCast(i), .end = @intCast(i + 1), .role = null, .after = f };
}

fn tok(start: usize, end: usize, role: Role, f: Flags) Step {
    return .{ .start = @intCast(start), .end = @intCast(end), .role = role, .after = f };
}

// The end of a quoted run from its opening quote at `i`: past the closing quote, or the text's end.
fn quoted_end(src: []const u8, i: usize, q: u8, escapes: bool) usize {
    var j = i + 1;
    while (j < src.len and src[j] != q) : (j += 1) {
        if (escapes and src[j] == '\\' and j + 1 < src.len) j += 1;
    }
    return if (j < src.len) j + 1 else j;
}

// The first byte at or after `i` that is not in `skip`, looking at most LOOKAHEAD bytes; 0 if none.
fn ahead(src: []const u8, i: usize, comptime skip: []const u8) u8 {
    const stop = @min(src.len, i + LOOKAHEAD);
    var j = i;
    while (j < stop and std.mem.indexOfScalar(u8, skip, src[j]) != null) j += 1;
    return if (j < stop) src[j] else 0;
}

fn json_step(src: []const u8, i: usize, f: Flags, notes: bool) Step {
    const c = src[i];
    const next: u8 = if (i + 1 < src.len) src[i + 1] else 0;
    if (notes and c == '/' and next == '/') {
        const nl = std.mem.indexOfAnyPos(u8, src, i + 2, "\r\n") orelse src.len;
        return tok(i, nl, .com, f);
    }
    // An unclosed /* runs to the end, as it does in any editor: one token the checkpoints can
    // keep, where a plain / that turned into a note when a */ is typed far below could not.
    if (notes and c == '/' and next == '*') {
        const close = std.mem.indexOfPos(u8, src, i + 2, "*/");
        return tok(i, if (close) |e| e + 2 else src.len, .com, f);
    }
    if (c == '"') {
        const end = quoted_end(src, i, '"', true);
        // A string followed by ':' is an object key.
        return tok(i, end, if (ahead(src, end, " \t") == ':') .key else .str, f);
    }
    if (c == '-' or (c >= '0' and c <= '9')) {
        var j = i + 1;
        while (j < src.len and ((src[j] >= '0' and src[j] <= '9') or src[j] == '.')) j += 1;
        return tok(i, j, .num, f);
    }
    if (literal_len(src[i..])) |len| return tok(i, i + len, .lit_medium, f);
    return plain(i, f);
}

fn literal_len(rest: []const u8) ?usize {
    inline for (.{ "true", "false", "null" }) |kw| {
        if (std.mem.startsWith(u8, rest, kw)) {
            if (kw.len >= rest.len or !std.ascii.isAlphanumeric(rest[kw.len])) return kw.len;
        }
    }
    return null;
}

// XML: an element name after '<' (or '</'), and quoted attribute values inside a tag. Being in
// a tag, and right after its '<' (where the name goes), is context: two of the flag bits, as XML
// has no other use for them.
fn xml_step(src: []const u8, i: usize, f: Flags) Step {
    const c = src[i];
    const in_tag = f.after_on;
    const at_name = f.colon_type;
    if (!in_tag) {
        if (c != '<') return plain(i, f);
        const end = if (i + 1 < src.len and src[i + 1] == '/') i + 2 else i + 1;
        return untinted(i, end, .{ .after_on = true, .colon_type = true });
    }
    const tag: Flags = .{ .after_on = true };
    if (at_name and is_name_char(c)) {
        var j = i + 1;
        while (j < src.len and is_name_char(src[j])) j += 1;
        return tok(i, j, .key, tag);
    }
    if (c == '>') return plain(i, .{});
    if (c == '"' or c == '\'') return tok(i, quoted_end(src, i, c, false), .str, tag);
    return plain(i, tag);
}

fn is_name_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ':' or c == '.';
}

const JS_KEYWORDS = [_][]const u8{
    "const",      "let",    "var",     "function", "return", "if",       "else",   "for",
    "while",      "do",     "switch",  "case",     "break",  "continue", "new",    "typeof",
    "instanceof", "in",     "of",      "await",    "async",  "try",      "catch",  "finally",
    "throw",      "class",  "extends", "super",    "this",   "void",     "delete", "yield",
    "import",     "export", "from",    "default",  "null",   "true",     "false",  "undefined",
};
// Script globals worth spotlighting (the scripting surface + console).
// The dover.* surface + its top-level aliases + the builtins scripts reach for most, so a script
// written against the alias sugar (req/res/env/...) still reads as API, not plain identifiers.
const JS_GLOBALS = [_][]const u8{
    "dover",   "console", "req",    "res",  "env",  "vars",
    "cookies", "test",    "expect", "JSON", "Math",
};

// Keywords across the code-snippet target languages (Go/Rust/Python/PHP/Java/Kotlin/Swift/JS), so
// one tokenizer highlights all of them well enough for a read-only preview.
const SNIPPET_KEYWORDS = [_][]const u8{
    "package",  "import",   "use",       "from",     "namespace", "require",
    "func",     "fn",       "def",       "function", "fun",       "sub",
    "var",      "let",      "const",     "val",      "mut",       "static",
    "final",    "class",    "struct",    "enum",     "interface", "trait",
    "impl",     "protocol", "extension", "public",   "private",   "protected",
    "internal", "open",     "override",  "abstract", "return",    "defer",
    "if",       "else",     "elif",      "for",      "while",     "loop",
    "do",       "match",    "switch",    "case",     "when",      "break",
    "continue", "guard",    "try",       "catch",    "except",    "finally",
    "throw",    "throws",   "raise",     "new",      "await",     "async",
    "in",       "is",       "as",        "true",     "false",     "nil",
    "null",     "None",     "True",      "False",    "self",      "this",
    "super",    "void",     "print",     "println",  "echo",
};

fn is_ident_start(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}
fn is_ident_part(c: u8) bool {
    return is_ident_start(c) or (c >= '0' and c <= '9');
}
fn word_in(list: []const []const u8, word: []const u8) bool {
    for (list) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

// JavaScript, and the snippet preview's language-agnostic variant: comments, strings (', ", `),
// numbers, keywords, and the script globals (JS) or a name before '(' (snippet, as a call).
fn js_step(
    src: []const u8,
    i: usize,
    f: Flags,
    keywords: []const []const u8,
    globals: []const []const u8,
    calls: bool,
) Step {
    const c = src[i];
    const next: u8 = if (i + 1 < src.len) src[i + 1] else 0;
    // In a snippet a URL is often written bare (curl's --url http://localhost:3000), so there
    // `//` opens a comment only where a comment can start: a line's start or after a space.
    const comment_here = !calls or i == 0 or std.ascii.isWhitespace(src[i - 1]);
    if (c == '/' and next == '/' and comment_here) {
        const nl = std.mem.indexOfScalarPos(u8, src, i + 2, '\n') orelse src.len;
        return tok(i, nl, .com, f);
    }
    if (c == '/' and next == '*') {
        const close = std.mem.indexOfPos(u8, src, i + 2, "*/");
        return tok(i, if (close) |e| e + 2 else src.len, .com, f);
    }
    if (c == '"' or c == '\'' or c == '`') return tok(i, quoted_end(src, i, c, true), .str, f);
    const dot_num = !calls and c == '.' and next >= '0' and next <= '9';
    if ((c >= '0' and c <= '9') or dot_num) {
        var j = i + 1;
        while (j < src.len and is_num_part(src[j])) j += 1;
        return tok(i, j, .num, f);
    }
    if (is_ident_start(c)) {
        var j = i + 1;
        while (j < src.len and is_ident_part(src[j])) j += 1;
        const word = src[i..j];
        if (word_in(keywords, word)) return tok(i, j, .lit_medium, f);
        if (word_in(globals, word)) return tok(i, j, .key, f);
        if (calls and ahead(src, j, " ") == '(') return tok(i, j, .key, f);
        return untinted(i, j, f);
    }
    return plain(i, f);
}

const GQL_KEYWORDS = [_][]const u8{
    "query",  "mutation",   "subscription", "fragment",  "on",    "true",   "false",  "null",
    "type",   "input",      "enum",         "interface", "union", "scalar", "schema", "directive",
    "extend", "implements",
};

// A GraphQL query document. Beyond comments/strings/numbers/keywords, a name's role (field, type,
// enum value) comes from what precedes it (the flags) and what follows it.
fn gql_step(src: []const u8, i: usize, f: Flags) Step {
    const c = src[i];
    const none: Flags = .{};
    if (c == '#') {
        const nl = std.mem.indexOfScalarPos(u8, src, i + 1, '\n') orelse src.len;
        return tok(i, nl, .com, f);
    }
    if (std.mem.startsWith(u8, src[i..], "\"\"\"")) {
        const close = std.mem.indexOfPos(u8, src, i + 3, "\"\"\"");
        return tok(i, if (close) |e| e + 3 else src.len, .str, none);
    }
    if (c == '"') return tok(i, quoted_end(src, i, '"', true), .str, none);
    if (c == '$' or c == '@') {
        var j = i + 1;
        while (j < src.len and is_ident_part(src[j])) j += 1;
        // `$var` reads as a variable (peach); `@directive` as meta (mauve, medium).
        return tok(i, j, if (c == '$') .num else .lit_medium, .{ .last_var = c == '$' });
    }
    if (c == ':') {
        // A type follows ':' only in a variable definition (`$var: Type`).
        return untinted(i, i + 1, .{ .colon_type = f.last_var });
    }
    if (c >= '0' and c <= '9') {
        var j = i + 1;
        while (j < src.len and ((src[j] >= '0' and src[j] <= '9') or src[j] == '.')) j += 1;
        return tok(i, j, .num, none);
    }
    if (is_ident_start(c) and c != '$') {
        var j = i + 1;
        while (j < src.len and is_ident_part(src[j])) j += 1;
        const word = src[i..j];
        if (word_in(&GQL_KEYWORDS, word)) {
            return tok(i, j, .lit_medium, .{ .after_on = std.mem.eql(u8, word, "on") });
        }
        const next = ahead(src, j, " \t\r\n");
        const role: Role = if (f.after_on or f.colon_type)
            .typ // a type name (type condition or variable type)
        else if (next == ':' or next == '(')
            .key // a field / argument / alias / operation name
        else if (c >= 'A' and c <= 'Z')
            .lit // an uppercase value in argument position reads as an enum atom
        else
            .key; // a leaf field selection
        return tok(i, j, role, none);
    }
    return plain(i, f);
}

// Every coloured token of `src`, in order, as spans coloured by `colors` (one per Role). Stops
// when `out` is full. For a short text, and the reference the windowed lexing is tested against.
pub fn lex_all(
    lang: Lang,
    src: []const u8,
    out: []TextSpan,
    colors: *const [ROLES]zigui.Rgba,
) usize {
    var n: usize = 0;
    var i: usize = 0;
    var f: Flags = .{};
    while (i < src.len and n < out.len) {
        const s = step(lang, src, i, f);
        if (s.role) |r| {
            out[n] = span(s.start, s.end, r, colors);
            n += 1;
        }
        i = s.end;
        f = s.after;
    }
    std.debug.assert(n <= out.len);
    std.debug.assert(i <= src.len);
    return n;
}

fn span(start: u32, end: u32, r: Role, colors: *const [ROLES]zigui.Rgba) TextSpan {
    std.debug.assert(start < end);
    std.debug.assert(@backingInt(r) < ROLES);
    const weight: ta.FontWeight = if (r == .lit_medium) .medium else .normal;
    return .{ .start = start, .end = end, .color = colors[@backingInt(r)], .weight = weight };
}

// Checkpoints every STRIDE bytes: the window lexes at most this far back before its start.
pub const STRIDE: usize = 4096;
// How much text one call lexes to make checkpoints on the way to a window far ahead of the last
// one (a jump into a long body): about 1.5 ms. Past it the window stays plain this frame and
// `pending` says to draw again, so a 16 MB jump fills in over a second instead of one long frame.
pub const BUILD_BUDGET: usize = 256 * 1024;

// The lexer's state at a token boundary at or before a multiple of STRIDE: lexing resumes at
// `at` with `flags`. The token starting there, when it runs past the multiple, is kept whole
// (`end`, `role`, `after`), so a string or comment longer than STRIDE is not scanned again.
const Mark = struct {
    at: u32,
    flags: Flags,
    end: u32 = 0, // 0: no token kept
    role: ?Role = null,
    after: Flags = .{},
};

// The spans of one editor's text, kept current against its buffer's edits. Owned by the editor's
// owner; deinit frees it.
pub const Highlighter = struct {
    lang: Lang,
    marks: std.ArrayList(Mark) = .empty, // marks[k] is the state at or before k * STRIDE
    out: std.ArrayList(TextSpan) = .empty, // the last window's spans, reused
    seq: u64 = std.math.maxInt(u64), // the buffer's edit_seq the marks are for; max: none yet
    budget: usize = BUILD_BUDGET, // bytes lexed per call to make checkpoints (tests may raise it)
    // The last call stopped short of the checkpoint it needed: its window came back plain, and
    // another frame continues the build.
    pending: bool = false,

    pub fn deinit(self: *Highlighter, gpa: std.mem.Allocator) void {
        self.marks.deinit(gpa);
        self.out.deinit(gpa);
        self.* = .{ .lang = self.lang };
    }

    // Spans for bytes [from, to) of the buffer's text, clipped to the window, valid until the
    // next call. A failed allocation lexes from further back or leaves text plain; never wrong.
    pub fn window(
        self: *Highlighter,
        gpa: std.mem.Allocator,
        buf: *const ta.TextBuffer,
        from: usize,
        to: usize,
        colors: *const [ROLES]zigui.Rgba,
    ) []const TextSpan {
        const src = buf.slice();
        std.debug.assert(from <= to and to <= src.len);
        self.forget_edits(buf);
        self.out.clearRetainingCapacity();
        self.pending = false;
        if (from == to) return self.out.items;
        const m = self.mark_before(gpa, src, from) orelse {
            self.pending = true; // plain this frame; the checkpoints are still on their way
            return self.out.items;
        };
        var i: usize = m.at;
        var f = m.flags;
        if (m.end != 0) { // the kept token: no rescan
            const kept: Step = .{ .start = m.at, .end = m.end, .role = m.role, .after = m.after };
            self.emit(gpa, kept, from, to, colors);
            i = m.end;
            f = m.after;
        }
        while (i < to) {
            const s = step(self.lang, src, i, f);
            self.emit(gpa, s, from, to, colors);
            i = s.end;
            f = s.after;
        }
        std.debug.assert(self.out.items.len == 0 or self.out.items[0].start >= from);
        return self.out.items;
    }

    // The token covering byte `offset` of the buffer's text (coloured or not), lexed from the
    // checkpoint before it: what a pointer is on, without a scan from the start.
    pub fn token_at(
        self: *Highlighter,
        gpa: std.mem.Allocator,
        buf: *const ta.TextBuffer,
        offset: usize,
    ) ?Step {
        const src = buf.slice();
        if (offset >= src.len) return null;
        self.forget_edits(buf);
        self.pending = false;
        const m = self.mark_before(gpa, src, offset) orelse {
            self.pending = true; // not known yet: the checkpoints are still on their way
            return null;
        };
        std.debug.assert(m.at <= offset);
        if (m.end != 0 and offset < m.end) {
            return .{ .start = m.at, .end = m.end, .role = m.role, .after = m.after };
        }
        var i: usize = if (m.end != 0) m.end else m.at;
        var f = if (m.end != 0) m.after else m.flags;
        while (i < src.len) {
            const s = step(self.lang, src, i, f);
            if (offset < s.end) return s;
            i = s.end;
            f = s.after;
        }
        unreachable; // offset < src.len, and the steps cover every byte
    }

    // A coloured token's part inside [from, to), added to the window's spans.
    fn emit(
        self: *Highlighter,
        gpa: std.mem.Allocator,
        s: Step,
        from: usize,
        to: usize,
        colors: *const [ROLES]zigui.Rgba,
    ) void {
        const r = s.role orelse return;
        if (s.end <= from or s.start >= to) return;
        const a: u32 = @intCast(@max(s.start, from));
        const e: u32 = @intCast(@min(s.end, to));
        self.out.append(gpa, span(a, e, r, colors)) catch {}; // no room: this token stays plain
    }

    // Drops what an edit since the marks were made could have changed: a mark is the state after
    // the text before it, so it holds while every change is at or past it; a kept token also
    // needs its look-ahead untouched.
    fn forget_edits(self: *Highlighter, buf: *const ta.TextBuffer) void {
        defer self.seq = buf.edit_seq;
        if (self.seq == buf.edit_seq) return;
        const known = self.seq != std.math.maxInt(u64);
        const lo = (if (known) buf.changed_since(self.seq) else null) orelse {
            self.marks.clearRetainingCapacity();
            return;
        };
        // Strictly before: a token ending at a mark read the byte at it to find its end.
        var keep: usize = 0;
        while (keep < self.marks.items.len and self.marks.items[keep].at < lo) keep += 1;
        self.marks.shrinkRetainingCapacity(keep);
        for (self.marks.items) |*m| {
            if (m.end != 0 and m.end + LOOKAHEAD >= lo) m.end = 0; // lex it again from `at`
        }
        std.debug.assert(self.marks.items.len == keep);
        std.debug.assert(keep == 0 or self.marks.items[keep - 1].at < lo);
    }

    // The latest mark at or before `pos`, made by lexing on from the last one as needed.
    // Null when the budget ran out before reaching it: call again on a later frame.
    fn mark_before(self: *Highlighter, gpa: std.mem.Allocator, src: []const u8, pos: usize) ?Mark {
        if (self.marks.items.len == 0) self.marks.append(gpa, .{ .at = 0, .flags = .{} }) catch
            return .{ .at = 0, .flags = .{} };
        const want = pos / STRIDE; // marks[k] covers k * STRIDE
        const start_at: usize = self.marks.items[self.marks.items.len - 1].at;
        while (self.marks.items.len <= want) {
            const last = self.marks.items[self.marks.items.len - 1];
            if (last.at - start_at >= self.budget) return null; // the rest on later frames
            const next = self.lex_to_mark(src, last, self.marks.items.len * STRIDE) orelse break;
            self.marks.append(gpa, next) catch break; // no room: resume from the last one kept
        }
        var k = @min(want, self.marks.items.len - 1);
        while (k > 0 and self.marks.items[k].at > pos) k -= 1;
        std.debug.assert(self.marks.items[k].at <= pos);
        return self.marks.items[k];
    }

    // Lexes on from `m` to the token boundary at or before `target`, keeping the token that runs
    // past it. Null past the end of the text.
    fn lex_to_mark(self: *Highlighter, src: []const u8, m: Mark, target: usize) ?Mark {
        if (target >= src.len) return null;
        var i: usize = m.at;
        var f = m.flags;
        if (m.end != 0) {
            i = m.end;
            f = m.after;
        }
        while (i < src.len) {
            const s = step(self.lang, src, i, f);
            if (s.end > target) {
                const keep = s.end - s.start > 1;
                const end: u32 = if (keep) s.end else 0;
                return .{ .at = s.start, .flags = f, .end = end, .role = s.role, .after = s.after };
            }
            i = s.end;
            f = s.after;
        }
        return null;
    }
};

const testing = std.testing;

fn test_colors() [ROLES]zigui.Rgba {
    var c: [ROLES]zigui.Rgba = undefined;
    for (&c, 0..) |*x, k| x.* = .{ .r = @floatFromInt(k), .g = 0, .b = 0, .a = 1 };
    return c;
}

// The reference: every token of the whole text, kept where it overlaps [from, to) and clipped.
fn reference(
    a: std.mem.Allocator,
    lang: Lang,
    src: []const u8,
    from: usize,
    to: usize,
) ![]TextSpan {
    const colors = test_colors();
    const all = try a.alloc(TextSpan, src.len + 1);
    defer a.free(all);
    const n = lex_all(lang, src, all, &colors);
    var out: std.ArrayList(TextSpan) = .empty;
    for (all[0..n]) |s| {
        if (s.end <= from or s.start >= to or from == to) continue;
        var c = s;
        c.start = @intCast(@max(s.start, from));
        c.end = @intCast(@min(s.end, to));
        try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

fn expect_window(h: *Highlighter, buf: *const ta.TextBuffer, from: usize, to: usize) !void {
    const colors = test_colors();
    const want = try reference(testing.allocator, h.lang, buf.slice(), from, to);
    defer testing.allocator.free(want);
    // A far window may take a few frames of checkpoint building first, plain until then.
    var got = h.window(testing.allocator, buf, from, to, &colors);
    var frames: usize = 0;
    while (h.pending) : (frames += 1) {
        try testing.expectEqual(@as(usize, 0), got.len);
        try testing.expect(frames < buf.len / h.budget + 2);
        got = h.window(testing.allocator, buf, from, to, &colors);
    }
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(w.start, g.start);
        try testing.expectEqual(w.end, g.end);
        try testing.expect(std.meta.eql(w.color, g.color));
        try testing.expectEqual(w.weight, g.weight);
    }
}

// Text made of what each lexer reacts to, so strings, comments, keywords and tags open and close
// at random, including unterminated ones that run to the end.
fn random_text(rng: std.Random, out: []u8) void {
    const bits = [_][]const u8{
        "\"",    "'",      "`",     "/*",       "*/", "//", "\n",  " ",    "  ",   ":",  "{",
        "}",     "[",      "]",     "(",        ")",  "<",  "</",  ">",    "=",    "#",  "$v",
        "@skip", "on",     "query", "function", "x",  "Ab", "42",  "3.14", "-7",   "\\", "true",
        "null",  "\"\"\"", "res",   "fn",       "\t", ",",  "<a ", "/>",   "data",
    };
    var i: usize = 0;
    while (i < out.len) {
        const b = bits[rng.uintLessThan(usize, bits.len)];
        const n = @min(b.len, out.len - i);
        @memcpy(out[i..][0..n], b[0..n]);
        i += n;
    }
}

fn check_random_windows(lang: Lang, src: []u8, rng: std.Random, rounds: usize) !void {
    var h: Highlighter = .{ .lang = lang };
    defer h.deinit(testing.allocator);
    const buf: ta.TextBuffer = .{ .bytes = src, .len = src.len };
    for (0..rounds) |_| {
        const a = rng.uintLessThan(usize, src.len + 1);
        const b = @min(src.len, a + rng.uintLessThan(usize, 3 * STRIDE));
        try expect_window(&h, &buf, a, b);
    }
    try expect_window(&h, &buf, 0, src.len);
}

test "a window's spans equal the whole text's, clipped, for every language" {
    var prng = std.Random.DefaultPrng.init(0x5EED_5A1E);
    const rng = prng.random();
    const text = try testing.allocator.alloc(u8, 6 * STRIDE + 123);
    defer testing.allocator.free(text);
    for (std.enums.values(Lang)) |lang| {
        for (0..4) |_| {
            random_text(rng, text);
            try check_random_windows(lang, text, rng, 60);
        }
    }
}

// Edits through the buffer, as the editor makes them: after each, the marks kept for the text
// before the change still give the same spans as lexing everything again.
test "after random edits a window still equals the whole text's" {
    var prng = std.Random.DefaultPrng.init(0xED17);
    const rng = prng.random();
    const backing = try testing.allocator.alloc(u8, 12 * STRIDE);
    defer testing.allocator.free(backing);
    for (std.enums.values(Lang)) |lang| {
        var buf: ta.TextBuffer = .{ .bytes = backing, .len = 8 * STRIDE };
        random_text(rng, backing[0..buf.len]);
        var h: Highlighter = .{ .lang = lang };
        defer h.deinit(testing.allocator);
        var piece: [24]u8 = undefined;
        for (0..300) |_| {
            const at = rng.uintLessThan(usize, buf.len + 1);
            if (rng.boolean() and buf.len > 64) {
                buf.delete_range(at -| 1, @min(buf.len, at + rng.uintLessThan(usize, 40)));
            } else {
                random_text(rng, piece[0 .. 1 + rng.uintLessThan(usize, piece.len - 1)]);
                const n = 1 + rng.uintLessThan(usize, piece.len - 1);
                _ = buf.insert_bytes(at, piece[0..n]);
            }
            const a = rng.uintLessThan(usize, buf.len + 1);
            try expect_window(&h, &buf, a, @min(buf.len, a + rng.uintLessThan(usize, 2 * STRIDE)));
        }
    }
}

// The cases a fixed state could get wrong: a string or comment opened at byte 0 and never
// closed, so every window is inside one token; and nesting far deeper than any stack.
test "pathological texts: an unterminated token from byte 0, and deep nesting" {
    var prng = std.Random.DefaultPrng.init(0xBAD);
    const rng = prng.random();
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    const openers = [_]struct { lang: Lang, head: []const u8 }{
        .{ .lang = .json, .head = "\"" },
        .{ .lang = .js, .head = "/*" },
        .{ .lang = .js, .head = "`" },
        .{ .lang = .gql, .head = "\"\"\"" },
        .{ .lang = .xml, .head = "<a b=\"" },
        .{ .lang = .snippet, .head = "'" },
    };
    for (openers) |o| {
        @memset(big, 'x');
        for (0..big.len / 97) |k| big[k * 97] = '\n';
        @memcpy(big[0..o.head.len], o.head);
        try check_random_windows(o.lang, big, rng, 20);
    }
    for (big, 0..) |*c, k| c.* = if (k < big.len / 2) '[' else ']'; // 512 K deep
    try check_random_windows(.json, big, rng, 20);
}

// Ten edits at the end of a long text keep every mark before them: the window near the end
// lexes from the last mark, not from 0 again.
test "an edit near the end keeps the marks before it" {
    const text = try testing.allocator.alloc(u8, 64 * STRIDE);
    defer testing.allocator.free(text);
    for (text, 0..) |*c, k| c.* = if (k % 50 == 49) '\n' else 'a';
    var buf: ta.TextBuffer = .{ .bytes = text, .len = text.len - 100 };
    var h: Highlighter = .{ .lang = .js };
    defer h.deinit(testing.allocator);
    try expect_window(&h, &buf, buf.len - 2000, buf.len);
    const made = h.marks.items.len;
    try testing.expect(made >= 60);
    for (0..10) |_| _ = buf.insert_bytes(buf.len, "x");
    try expect_window(&h, &buf, buf.len - 2000, buf.len);
    try testing.expect(h.marks.items.len >= made - 1); // only marks at or past the edit go
}

// Edits right at the marks, where keeping one too many or a stale kept token would show: before,
// on and just inside each mark (inside the long token it keeps), then the windows around it.
test "edits at and just around every mark" {
    var prng = std.Random.DefaultPrng.init(0x3A2C);
    const rng = prng.random();
    const backing = try testing.allocator.alloc(u8, 10 * STRIDE);
    defer testing.allocator.free(backing);
    for (std.enums.values(Lang)) |lang| {
        for (0..3) |_| {
            var buf: ta.TextBuffer = .{ .bytes = backing, .len = 6 * STRIDE };
            random_text(rng, backing[0..buf.len]);
            // Long tokens across the boundaries, so marks keep them.
            const opener: []const u8 = if (lang == .gql) "\"\"\"" else "\"/*";
            for (1..6) |k| @memcpy(backing[k * STRIDE - 40 ..][0..3], opener);
            var h: Highlighter = .{ .lang = lang };
            defer h.deinit(testing.allocator);
            // A window at each boundary makes the marks up to it.
            var w: usize = 0;
            while (w < buf.len) : (w += STRIDE) {
                try expect_window(&h, &buf, w, @min(buf.len, w + 64));
            }
            try testing.expect(h.marks.items.len >= 5);
            var k: usize = 1;
            while (k < h.marks.items.len) : (k += 1) {
                const at: usize = h.marks.items[k].at;
                const delta = rng.uintLessThan(usize, 5);
                const pos = @min(buf.len, (at + delta) -| 2);
                var piece: [6]u8 = undefined;
                random_text(rng, &piece);
                _ = buf.insert_bytes(pos, piece[0 .. 1 + rng.uintLessThan(usize, piece.len)]);
                try expect_window(&h, &buf, at -| 30, @min(buf.len, at + STRIDE));
                try expect_window(&h, &buf, @min(buf.len, at + 3), buf.len);
                // From the boundary itself, the window resumes at mark k: kept or rightly dropped.
                try expect_window(&h, &buf, @min(buf.len, k * STRIDE), buf.len);
                if (k >= h.marks.items.len) break;
            }
        }
    }
}

// token_at agrees with the whole text's tokens at every offset, through the checkpoints.
test "token_at gives the token a whole-text lex puts at each offset" {
    var prng = std.Random.DefaultPrng.init(0x70CA);
    const rng = prng.random();
    const text = try testing.allocator.alloc(u8, 5 * STRIDE);
    defer testing.allocator.free(text);
    random_text(rng, text);
    const buf: ta.TextBuffer = .{ .bytes = text, .len = text.len };
    var h: Highlighter = .{ .lang = .json };
    defer h.deinit(testing.allocator);
    // Every token of the whole text, by the offsets it covers.
    var i: usize = 0;
    var f: Flags = .{};
    while (i < text.len) {
        const s = step(.json, text, i, f);
        for (0..3) |_| {
            const at = s.start + rng.uintLessThan(u32, s.end - s.start);
            var got_or = h.token_at(testing.allocator, &buf, at);
            while (h.pending) got_or = h.token_at(testing.allocator, &buf, at);
            const got = got_or.?;
            try testing.expectEqual(s.start, got.start);
            try testing.expectEqual(s.end, got.end);
            try testing.expectEqual(s.role, got.role);
        }
        i = s.end;
        f = s.after;
    }
    try testing.expectEqual(@as(?Step, null), h.token_at(testing.allocator, &buf, text.len));
}

// A jump to the end of a long text lexes at most the budget per call: the window is plain and
// pending for a few frames, each call's checkpoints reach about one budget further, and then it
// is coloured like the whole-text lex.
test "a far jump builds its checkpoints a budget at a time" {
    const n = 40 * STRIDE * 16; // 2.5 MB: about ten budgets
    const text = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(text);
    const rec = "{ \"id\": 1, \"name\": \"item\", \"ok\": true },\n";
    for (0..n) |k| text[k] = rec[k % rec.len];
    const buf: ta.TextBuffer = .{ .bytes = text, .len = n };
    var h: Highlighter = .{ .lang = .json };
    defer h.deinit(testing.allocator);
    const colors = test_colors();
    var calls: usize = 0;
    var last_reach: usize = 0;
    while (true) : (calls += 1) {
        const got = h.window(testing.allocator, &buf, n - 3000, n, &colors);
        const reach = h.marks.items[h.marks.items.len - 1].at;
        if (!h.pending) {
            try testing.expect(got.len > 0);
            break;
        }
        try testing.expectEqual(@as(usize, 0), got.len); // plain while it builds
        try testing.expect(reach - last_reach <= BUILD_BUDGET + STRIDE); // one budget a call
        last_reach = reach;
    }
    try testing.expect(calls >= n / BUILD_BUDGET - 1 and calls <= n / BUILD_BUDGET + 1);
    try expect_window(&h, &buf, n - 3000, n); // and the same as lexing everything
}

// More edits between two reads than the buffer's ring remembers: changed_since says it can't
// tell (null), the highlighter drops every mark and starts over, and still colours like the
// whole-text lex.
test "past the edit ring the highlighter starts over and stays right" {
    var prng = std.Random.DefaultPrng.init(0x65ED);
    const rng = prng.random();
    const backing = try testing.allocator.alloc(u8, 12 * STRIDE);
    defer testing.allocator.free(backing);
    var buf: ta.TextBuffer = .{ .bytes = backing, .len = 8 * STRIDE };
    random_text(rng, backing[0..buf.len]);
    var h: Highlighter = .{ .lang = .js };
    defer h.deinit(testing.allocator);
    try expect_window(&h, &buf, buf.len - STRIDE, buf.len); // marks to the end
    try testing.expect(h.marks.items.len > 4);
    const seen = h.seq;
    for (0..ta.EDIT_RING + 1) |_| { // near the end, so a kept mark would survive a known edit
        var piece: [3]u8 = undefined;
        random_text(rng, &piece);
        _ = buf.insert_bytes(buf.len - 10, &piece);
    }
    try testing.expectEqual(@as(?usize, null), buf.changed_since(seen));
    try expect_window(&h, &buf, STRIDE, 2 * STRIDE);
    try testing.expect(h.marks.items.len <= 2); // started over from the text's start
    try expect_window(&h, &buf, buf.len - STRIDE, buf.len);
}

test "a bare URL in a snippet is not a comment; a comment after a space still is" {
    const src = "curl --url http://localhost:3000/v1 \\\n  // the body\nx = 1 // trailing\n";
    var i: usize = 0;
    var f: Flags = .{};
    var comments: usize = 0;
    while (i < src.len) {
        const s = step(.snippet, src, i, f);
        if (s.role == .com) {
            comments += 1;
            try testing.expect(src[s.start - 1] == ' '); // both start after a space
            try testing.expect(std.mem.indexOf(u8, src[s.start..s.end], "localhost") == null);
        }
        i = s.end;
        f = s.after;
    }
    try testing.expectEqual(@as(usize, 2), comments);
    // JavaScript keeps reading `//` anywhere as a comment.
    try testing.expectEqual(Role.com, step(.js, "a//b", 1, .{}).role.?);
}

test "json notes are comments and a // inside a string is not" {
    const src = "/* a\nb */\n// c\n{\n  // d\r\n  \"u\": \"https://x//y\", /* e */ \"n\": 1\n}";
    var i: usize = 0;
    var f: Flags = .{};
    var notes: std.ArrayList([]const u8) = .empty;
    defer notes.deinit(testing.allocator);
    while (i < src.len) {
        const s = step(.jsonc, src, i, f);
        if (s.role == .com) try notes.append(testing.allocator, src[s.start..s.end]);
        if (s.role == .str) try testing.expectEqualStrings("\"https://x//y\"", src[s.start..s.end]);
        i = s.end;
        f = s.after;
    }
    const want = [_][]const u8{ "/* a\nb */", "// c", "// d", "/* e */" };
    try testing.expectEqual(want.len, notes.items.len);
    for (want, notes.items) |w, g| try testing.expectEqualStrings(w, g);
    // Plain JSON is sent as typed: no notes there.
    try testing.expect(step(.json, src, 0, .{}).role != .com);
}
