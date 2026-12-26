const std = @import("std");
const zigui = @import("zigui");
const model = @import("../../model/root.zig");

// Command-palette state. The query is app-owned, not a native text_input, so no focused
// field swallows the arrow keys (see palette.zig).
const State = @This();

pub const QUERY_MAX = 128;
pub const TIP_ROWS = 64; // rows past this many show no URL tooltip

pub const Scope = enum { this_workspace, all_workspaces };

// A labeled searchable field (a header, param, body, ...) kept alongside name/url so a content
// match can name where it hit ("body", "header") and show a snippet.
pub const Seg = struct { label: []const u8, text: []const u8 };

// One searchable request in the palette index (built when the palette opens, from the active
// workspace or every workspace). All strings live in `arena`.
pub const Entry = struct {
    rid: []const u8,
    ws: []const u8, // owning workspace id
    ws_name: []const u8, // owning workspace name (shown when searching across workspaces)
    protocol: model.Protocol = .http, // drives the badge (method verb / gRPC / WS / SSE)
    method: model.Method,
    name: []const u8,
    url: []const u8,
    // Where the request sits, to tell same-named requests apart: its collection and the folder
    // holding it ("" when it sits in the collection itself). `deep`: folders lie between the
    // two, shown as one "...". Shared by every entry of that collection or folder.
    collection: []const u8 = "",
    folder: []const u8 = "",
    deep: bool = false,
    segs: []const Seg = &.{}, // header/param/body/... fields, for deep search + match context
};

open: bool = false,
// How far the warm-up after launch has gone (palette.warm): a stage a frame; never reset.
warm_stage: u8 = 0,
query: [QUERY_MAX]u8 = undefined,
query_len: usize = 0,
// The whole query is selected (primary+A): the next typed character replaces it and
// Backspace clears it, as in a native field.
all_selected: bool = false,
selected: usize = 0, // index into the flat item list (kbd highlight)
// The field that had the keyboard when the palette opened (0 = none): dismissing the palette
// without choosing anything gives it back.
resume_input: u32 = 0,
// Where the focused field's caret is, a byte offset into its text: noted every frame the
// palette is closed, so it is the caret from just before the palette opened.
resume_caret: usize = 0,
scroll: zigui.ScrollState = .{},
// Where the list and each row's cut URL were drawn last frame, for the full URL's tooltip. A
// row whose URL shows whole leaves its rect empty.
list_rect: [4]f32 = @splat(0),
url_rects: [TIP_ROWS][4]f32 = @splat(@splat(0)),
scope: Scope = .this_workspace,
// Search index, rebuilt on open and on a scope flip. Arena-owned so a rebuild is one reset.
arena: ?*std.heap.ArenaAllocator = null,
entries: []const Entry = &.{},

// Drop the cached index and its arena (on close). Safe to call when empty.
pub fn free_index(self: *State, gpa: std.mem.Allocator) void {
    if (self.arena) |ar| {
        ar.deinit();
        gpa.destroy(ar);
        self.arena = null;
    }
    self.entries = &.{};
}

pub fn query_slice(self: *const State) []const u8 {
    return self.query[0..self.query_len];
}

pub fn reset(self: *State) void {
    self.query_len = 0;
    self.all_selected = false;
    self.selected = 0;
    self.scroll = .{};
    self.url_rects = @splat(@splat(0));
}

// Append a typed codepoint (UTF-8). Silently drops when the buffer is full.
pub fn push(self: *State, ch: u21) void {
    if (self.all_selected) self.query_len = 0;
    self.all_selected = false;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(ch, &buf) catch return;
    if (self.query_len + n > self.query.len) return;
    @memcpy(self.query[self.query_len..][0..n], buf[0..n]);
    self.query_len += n;
}

// Type `text` in, as if each character were typed: a selected query is replaced, a line
// break or tab becomes one space, other control characters and invalid UTF-8 are skipped,
// and what does not fit is dropped.
pub fn paste(self: *State, raw: []const u8) void {
    const text = whole_chars(raw);
    if (text.len == 0) return;
    const view = std.unicode.Utf8View.init(text) catch return; // checked before the query is touched
    if (self.all_selected) self.query_len = 0;
    self.all_selected = false;
    var it = view.iterator();
    var gap = false;
    while (it.nextCodepoint()) |cp| {
        if (cp == '\n' or cp == '\r' or cp == '\t') {
            gap = self.query_len > 0;
            continue;
        }
        if (cp < 0x20 or cp == 0x7f) continue;
        if (gap) self.push(' ');
        gap = false;
        self.push(cp);
    }
}

// `text` without a last character a bounded read cut in half.
fn whole_chars(text: []const u8) []const u8 {
    var i = text.len;
    var back: usize = 0;
    while (i > 0 and back < 4) : (back += 1) {
        i -= 1;
        const b = text[i];
        if (b & 0xC0 == 0x80) continue; // a continuation byte: keep backing up to its lead
        const want = std.unicode.utf8ByteSequenceLength(b) catch return text;
        return if (i + want > text.len) text[0..i] else text;
    }
    return text;
}

// Delete the last codepoint.
pub fn pop(self: *State) void {
    if (self.all_selected) {
        self.query_len = 0;
        self.all_selected = false;
        return;
    }
    if (self.query_len == 0) return;
    var i = self.query_len - 1;
    while (i > 0 and (self.query[i] & 0xC0) == 0x80) i -= 1; // back over UTF-8 continuation bytes
    self.query_len = i;
}

test "a selected query is replaced by the next character and cleared by backspace" {
    var st = State{};
    for ("get") |c| st.push(c);
    st.all_selected = true;
    st.push('p');
    try std.testing.expectEqualStrings("p", st.query_slice());
    try std.testing.expect(!st.all_selected);
    for ("ost") |c| st.push(c);
    st.all_selected = true;
    st.pop();
    try std.testing.expectEqualStrings("", st.query_slice());
    st.push('x');
    st.pop();
    try std.testing.expectEqualStrings("", st.query_slice());
}

test "a paste replaces a selected query and folds line breaks into one space" {
    var st = State{};
    for ("old") |c| st.push(c);
    st.all_selected = true;
    st.paste("list\r\nposts\x07");
    try std.testing.expectEqualStrings("list posts", st.query_slice());
    st.paste("\n");
    try std.testing.expectEqualStrings("list posts", st.query_slice());
    st.all_selected = true;
    st.paste(&[_]u8{ 'x', 0xff });
    try std.testing.expectEqualStrings("list posts", st.query_slice()); // invalid: selection kept
    try std.testing.expect(st.all_selected);
    st.paste("caf\xc3"); // a read cut the last character in half
    try std.testing.expectEqualStrings("caf", st.query_slice());
    st.paste("\xf0\x9f\x98");
    try std.testing.expectEqualStrings("caf", st.query_slice());
    st.paste("\xc3\xa9");
    try std.testing.expectEqualStrings("caf\u{e9}", st.query_slice());
    var long: [300]u8 = @splat('a');
    st.paste(&long);
    try std.testing.expectEqual(@as(usize, QUERY_MAX), st.query_len);
}
