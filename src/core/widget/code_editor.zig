const std = @import("std");
const zigui = @import("zigui");
const ta = zigui.kit.textarea;
const TextSpan = ta.TextSpan;
const hl = @import("highlight.zig");

// Syntax-highlight span generators for the real `zigui.textarea` editor. The
// editor owns its buffer + caret + undo; these only feed it caller-supplied spans
// (sorted by start, non-overlapping).

// Dark syntax palette (Catppuccin Mocha).
const D_KEY = zigui.Rgba.from_hex(0x89b4fa); // property keys (blue)
const D_STR = zigui.Rgba.from_hex(0xa6e3a1); // strings (green)
const D_NUM = zigui.Rgba.from_hex(0xfab387); // numbers (peach)
const D_LIT = zigui.Rgba.from_hex(0xcba6f7); // true/false/null + keywords (mauve)
const D_COM = zigui.Rgba.from_hex(0x6c7086); // comments (overlay0)
const D_TYP = zigui.Rgba.from_hex(0xf9e2af); // type names (yellow)
// Light syntax palette (Tailwind-700, legible on the Mist surface).
const L_KEY = zigui.Rgba.from_hex(0x1d4ed8); // blue-700
const L_STR = zigui.Rgba.from_hex(0x15803d); // green-700
const L_NUM = zigui.Rgba.from_hex(0xc2410c); // orange-700
const L_LIT = zigui.Rgba.from_hex(0x7e22ce); // purple-700
const L_COM = zigui.Rgba.from_hex(0x94a3b8); // slate-400
const L_TYP = zigui.Rgba.from_hex(0xa16207); // yellow-700

// The comment markers each editor's language has, for the textarea's Cmd+/ toggles.
pub const C_COMMENTS: ta.CommentSyntax = .{ .line = "//", .block_open = "/*", .block_close = "*/" };
pub const GQL_COMMENTS: ta.CommentSyntax = .{ .line = "#" };

const Palette = struct { key: zigui.Rgba, str: zigui.Rgba, num: zigui.Rgba, lit: zigui.Rgba, com: zigui.Rgba, typ: zigui.Rgba };

// True when the theme background reads light: same luminance test as color_maps,
// so the syntax colors track any light/dark theme without an appearance flag.
pub fn is_light(theme: *const zigui.Theme) bool {
    const bg = theme.background;
    return (0.299 * bg.r + 0.587 * bg.g + 0.114 * bg.b) > 0.5;
}

fn palette(theme: *const zigui.Theme) Palette {
    return if (is_light(theme))
        .{ .key = L_KEY, .str = L_STR, .num = L_NUM, .lit = L_LIT, .com = L_COM, .typ = L_TYP }
    else
        .{ .key = D_KEY, .str = D_STR, .num = D_NUM, .lit = D_LIT, .com = D_COM, .typ = D_TYP };
}

// The theme's colour for each highlight role (highlight.Role order).
pub fn role_colors(theme: *const zigui.Theme) [hl.ROLES]zigui.Rgba {
    const p = palette(theme);
    var c: [hl.ROLES]zigui.Rgba = undefined;
    c[@backingInt(hl.Role.key)] = p.key;
    c[@backingInt(hl.Role.str)] = p.str;
    c[@backingInt(hl.Role.num)] = p.num;
    c[@backingInt(hl.Role.lit)] = p.lit;
    c[@backingInt(hl.Role.lit_medium)] = p.lit;
    c[@backingInt(hl.Role.com)] = p.com;
    c[@backingInt(hl.Role.typ)] = p.typ;
    return c;
}

// The whole text's spans, up to `out.len`: for a short text. A long one goes through a
// highlight.Highlighter, which colours only the rows in view.
fn spans_of(lang: hl.Lang, src: []const u8, out: []TextSpan, theme: *const zigui.Theme) usize {
    const colors = role_colors(theme);
    return hl.lex_all(lang, src, out, &colors);
}

pub fn json_spans(src: []const u8, out: []TextSpan, theme: *const zigui.Theme) usize {
    return spans_of(.json, src, out, theme);
}
pub fn xml_spans(src: []const u8, out: []TextSpan, theme: *const zigui.Theme) usize {
    return spans_of(.xml, src, out, theme);
}
pub fn js_spans(src: []const u8, out: []TextSpan, theme: *const zigui.Theme) usize {
    return spans_of(.js, src, out, theme);
}
pub fn gql_spans(src: []const u8, out: []TextSpan, theme: *const zigui.Theme) usize {
    return spans_of(.gql, src, out, theme);
}
pub fn snippet_spans(src: []const u8, out: []TextSpan, theme: *const zigui.Theme) usize {
    return spans_of(.snippet, src, out, theme);
}

const testing = std.testing;

// The color of the first span whose text equals `needle`, or null if no span covers exactly that text.
fn span_color(src: []const u8, spans: []const TextSpan, needle: []const u8) ?zigui.Rgba {
    for (spans) |s| {
        if (std.mem.eql(u8, src[s.start..s.end], needle)) return s.color;
    }
    return null;
}

test "gql_spans: field / type / variable / enum roles" {
    const theme = zigui.Theme.default_dark();
    const src =
        \\query Get($code: ID!) {
        \\  country(code: $code) {
        \\    name
        \\    ... on Country { capital }
        \\  }
        \\}
    ;
    var buf: [128]TextSpan = undefined;
    const n = gql_spans(src, &buf, &theme);
    const spans = buf[0..n];

    // Keywords are mauve (medium).
    try testing.expect(std.meta.eql(span_color(src, spans, "query").?, D_LIT));
    try testing.expect(std.meta.eql(span_color(src, spans, "on").?, D_LIT));
    // Field / argument names are blue.
    try testing.expect(std.meta.eql(span_color(src, spans, "country").?, D_KEY));
    try testing.expect(std.meta.eql(span_color(src, spans, "code").?, D_KEY)); // arg name before ':'
    try testing.expect(std.meta.eql(span_color(src, spans, "name").?, D_KEY)); // leaf field
    try testing.expect(std.meta.eql(span_color(src, spans, "capital").?, D_KEY));
    // A variable is peach; its declared type is yellow; the type condition after `on` is yellow.
    try testing.expect(std.meta.eql(span_color(src, spans, "$code").?, D_NUM));
    try testing.expect(std.meta.eql(span_color(src, spans, "ID").?, D_TYP)); // $code: ID!
    try testing.expect(std.meta.eql(span_color(src, spans, "Country").?, D_TYP)); // ... on Country
}

test "gql_spans: enum values read as atoms, directives as meta" {
    const theme = zigui.Theme.default_dark();
    const src = "{ posts(order: DESC) @skip(if: true) { id } }";
    var buf: [64]TextSpan = undefined;
    const n = gql_spans(src, &buf, &theme);
    const spans = buf[0..n];
    try testing.expect(std.meta.eql(span_color(src, spans, "DESC").?, D_LIT)); // enum value atom
    try testing.expect(std.meta.eql(span_color(src, spans, "@skip").?, D_LIT)); // directive meta
    try testing.expect(std.meta.eql(span_color(src, spans, "posts").?, D_KEY)); // field with args
    try testing.expect(std.meta.eql(span_color(src, spans, "id").?, D_KEY));
}
