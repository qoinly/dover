const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Rgba = zigui.Rgba;
const App = @import("../../app.zig").App;
const color_maps = @import("../../core/theme/color_maps.zig");
const fonts = @import("../../core/theme/fonts.zig");
const ScriptStage = @import("script_stage.zig").ScriptStage;
const ta = zigui.kit.textarea;

// Inline code-completion for the request scripts editor. The textarea reports the caret rect and
// routes the popup's navigation keys (see zigui `TextAreaOptions.caret_out`/`completion`); this
// module owns the catalogue, filters it against the identifier before the caret each frame, and
// draws the popup in the hud. Static catalogue + a fixed result buffer: no per-frame heap, nothing
// runs while it's closed.

const MONO = fonts.mono;
const MAX = 10; // most rows shown at once
const ROW_H = 26;
const PAD = 4;
const W = 320; // list width
const DOC_W = 236;

const api = @import("completion_api.zig");
const Kind = api.Kind;
const Item = api.Item;
const LOCALS_MAX = 24;

pub const State = struct {
    nav: ta.Completion = .{}, // shared with the textarea: it moves `selected`, sets commit/dismiss
    caret: [4]f32 = .{ 0, 0, 0, 0 }, // window-abs caret rect, written by the textarea
    shown: [MAX]Item = undefined,
    shown_count: usize = 0,
    start: usize = 0, // byte offset of the word being completed (replace target = [start, caret))
    which: ScriptStage = .pre,
    last_seq: u64 = 0, // editor edit_seq, to reopen only after real typing
    suppressed: bool = false, // set on accept/dismiss; cleared by the next keystroke
    // Snippet tabstops for an accepted function's argument placeholders. The textarea routes Tab/Esc
    // into `snip`; `paren_open` anchors the call's '(' so fields re-parse from the live text each Tab.
    snip: ta.Snippet = .{},
    paren_open: usize = 0,
    snip_which: ScriptStage = .pre,
    // The script's own names, copied out of the editor buffer (which may move as it grows).
    local_bytes: [512]u8 = undefined,
    local_items: [LOCALS_MAX]Item = undefined,
};

const Ctx = struct { base: []const u8, prefix: []const u8, start: usize };

// The identifier being typed at the caret, plus the base before a `.` (empty = top level).
fn context(buf: []const u8, caret: usize) Ctx {
    var i = caret;
    while (i > 0 and api.is_ident(buf[i - 1])) i -= 1;
    const prefix = buf[i..caret];
    if (i > 0 and buf[i - 1] == '.') {
        return .{ .base = api.base_before(buf, i - 1), .prefix = prefix, .start = i };
    }
    std.debug.assert(i <= caret);
    return .{ .base = "", .prefix = prefix, .start = i };
}

fn editor_of(app: *App, which: ScriptStage) *ta.TextAreaState {
    return if (which == .pre) &app.editors.pre else &app.editors.post;
}

fn is_code_stage(app: *App) bool {
    return app.script_stage == .pre or app.script_stage == .post;
}

// The focused script editor, or null when the scripts tab isn't showing a code editor (e.g. the
// Assert table stage, which has no textarea).
fn active_editor(app: *App) ?*ta.TextAreaState {
    if (app.request_section != .scripts or !is_code_stage(app)) return null;
    const ed = editor_of(app, app.script_stage);
    return if (ed.focused) ed else null;
}

// Runs at the top of the frame: apply a pending commit/dismiss, then recompute the open state and
// the filtered list from the editor's current text.
pub fn tick(app: *App) void {
    const st = &app.completion;
    // The editor writes its caret rect again while it is built; one it was not this frame (off
    // screen, another layout) leaves it zero, and the popup with it.
    st.caret = .{ 0, 0, 0, 0 };
    if (st.nav.commit) {
        st.nav.commit = false;
        accept(app);
    }
    if (st.nav.dismiss) {
        st.nav.dismiss = false;
        st.suppressed = true;
    }

    const ed = active_editor(app) orelse {
        st.nav.open = false;
        return;
    };
    if (ed.buf.edit_seq != st.last_seq) {
        st.suppressed = false; // a keystroke re-arms the popup
        st.last_seq = ed.buf.edit_seq;
    }
    if (st.suppressed) {
        st.nav.open = false;
        return;
    }

    const c = context(ed.buf.slice(), ed.caret);
    st.which = app.script_stage;
    st.start = c.start;
    st.shown_count = 0;
    const pre = app.script_stage == .pre; // no response yet: hide res/test/expect and the assertion chain
    if (c.base.len > 0) {
        if (pre and api.post_only_base(c.base)) {
            st.nav.open = false;
            return;
        }
        const members = api.members_for(c.base) orelse {
            st.nav.open = false;
            return;
        };
        fill(st, members, c.prefix, pre);
    } else {
        if (c.prefix.len == 0) { // top level: don't pop up on an empty word
            st.nav.open = false;
            return;
        }
        fill(st, locals_of(st, ed.buf.slice(), c.start), c.prefix, pre);
        fill(st, &api.globals, c.prefix, pre);
        fill(st, &api.keywords, c.prefix, pre);
    }
    if (st.shown_count == 0) {
        st.nav.open = false;
        return;
    }
    st.nav.open = true;
    st.nav.count = @intCast(st.shown_count);
    if (st.nav.selected >= st.nav.count) st.nav.selected = 0;
}

fn fill(st: *State, pool: []const Item, prefix: []const u8, pre: bool) void {
    for (pool) |it| {
        if (st.shown_count >= MAX) return;
        if (pre and it.post_only) continue;
        if (prefix_match(it.label, prefix)) {
            st.shown[st.shown_count] = it;
            st.shown_count += 1;
        }
    }
}

// The names the script declares, as items whose labels live in `st` (not the editor buffer).
fn locals_of(st: *State, text: []const u8, typing_at: usize) []const Item {
    var names: [LOCALS_MAX][]const u8 = undefined;
    const found = api.locals(text, typing_at, &names);
    var used: usize = 0;
    var n: usize = 0;
    for (found) |name| {
        if (used + name.len > st.local_bytes.len) break;
        @memcpy(st.local_bytes[used..][0..name.len], name);
        st.local_items[n] = .{
            .label = st.local_bytes[used..][0..name.len],
            .kind = .local,
            .doc = "Declared in this script.",
        };
        used += name.len;
        n += 1;
    }
    std.debug.assert(n <= LOCALS_MAX);
    return st.local_items[0..n];
}

fn prefix_match(label: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (prefix.len > label.len) return false;
    return std.ascii.eqlIgnoreCase(label[0..prefix.len], prefix);
}

const MAX_PARAMS = 8;

// Replace the typed word with the selected item and refocus the editor (a click-to-accept blurs it).
// A function with named args expands to `name(a, b, c)` with the first arg selected and a snippet
// armed (Tab jumps to the next arg); a no-arg function gets `name()` with the caret inside; anything
// else inserts the bare name.
fn accept(app: *App) void {
    const st = &app.completion;
    if (st.nav.selected >= st.shown_count) return;
    const ed = editor_of(app, st.which);
    const item = st.shown[st.nav.selected];
    if (item.kind == .function) {
        var names: [MAX_PARAMS][]const u8 = undefined;
        const params = parse_params(item.detail, &names);
        if (params.len == 0) {
            var buf: [96]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{s}()", .{item.label}) catch item.label;
            ed.replace_range(st.start, ed.caret, text);
            ed.goto(st.start + item.label.len + 1); // caret between the parens
        } else {
            var buf: [256]u8 = undefined;
            var n: usize = 0;
            n += put(&buf, n, item.label);
            n += put(&buf, n, "(");
            const first_start = st.start + n; // offset of the first arg placeholder
            for (params, 0..) |p, i| {
                if (i > 0) n += put(&buf, n, ", ");
                n += put(&buf, n, p);
            }
            n += put(&buf, n, ")");
            ed.replace_range(st.start, ed.caret, buf[0..n]);
            ed.sel_anchor = first_start; // select the first placeholder
            ed.caret = first_start + params[0].len;
            ed.scroll_to_caret = true;
            st.snip.active = true;
            st.paren_open = st.start + item.label.len; // the call's '('
            st.snip_which = st.which;
        }
    } else {
        ed.replace_range(st.start, ed.caret, item.label);
    }
    app.editors.focus(if (st.which == .pre) .pre else .post);
    st.suppressed = true;
    st.last_seq = ed.buf.edit_seq; // the replace bumped edit_seq; treat it as seen so it stays closed
    st.nav.open = false;
}

fn put(buf: []u8, at: usize, s: []const u8) usize {
    const n = @min(s.len, buf.len - at);
    @memcpy(buf[at .. at + n], s[0..n]);
    return n;
}

// Split a signature like "(name, value)" or "(...args)" into its argument names.
fn parse_params(detail: []const u8, out: *[MAX_PARAMS][]const u8) []const []const u8 {
    if (detail.len < 2 or detail[0] != '(') return &.{};
    const inner = detail[1 .. detail.len - 1];
    if (std.mem.trim(u8, inner, " ").len == 0) return &.{};
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |raw| {
        if (n >= MAX_PARAMS) break;
        var p = std.mem.trim(u8, raw, " ");
        if (std.mem.startsWith(u8, p, "...")) p = p[3..]; // ...args -> args
        if (p.len > 0 and p[p.len - 1] == '?') p = p[0 .. p.len - 1]; // value? -> value
        if (p.len == 0) continue;
        out[n] = p;
        n += 1;
    }
    return out[0..n];
}

// Runs each frame after tick(): while a snippet is armed, Tab/Shift+Tab move the selection between
// argument placeholders (re-parsed from the live text, so it survives edits) and Esc / leaving the
// call exits.
pub fn snippet_tick(app: *App) void {
    const st = &app.completion;
    const sn = &st.snip;
    if (!sn.active) return;
    const ed = editor_of(app, st.snip_which);
    if (!ed.focused or sn.cancel) return exit_snippet(sn, ed);
    const buf = ed.buf.slice();
    const close = matching_paren(buf, st.paren_open) orelse {
        sn.active = false;
        return;
    };
    if (ed.caret < st.paren_open or ed.caret > close + 1) { // caret left the call
        sn.active = false;
        return;
    }
    if (sn.next or sn.prev) {
        const forward = sn.next;
        sn.next = false;
        sn.prev = false;
        move_field(ed, st.paren_open, close, forward, sn);
    }
}

fn exit_snippet(sn: *ta.Snippet, ed: *ta.TextAreaState) void {
    sn.active = false;
    sn.next = false;
    sn.prev = false;
    sn.cancel = false;
    ed.sel_anchor = null;
}

// The ')' matching the '(' at `open`, respecting strings; null if unbalanced.
fn matching_paren(buf: []const u8, open: usize) ?usize {
    if (open >= buf.len or buf[open] != '(') return null;
    var depth: usize = 0;
    var q: u8 = 0;
    var i = open;
    while (i < buf.len) : (i += 1) {
        const ch = buf[i];
        if (q != 0) {
            if (ch == q) q = 0;
            continue;
        }
        switch (ch) {
            '"', '\'', '`' => q = ch,
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

// Select the next/previous top-level comma-separated field inside the parens; past the last field,
// exit the snippet with the caret after ')'.
fn move_field(ed: *ta.TextAreaState, open: usize, close: usize, forward: bool, sn: *ta.Snippet) void {
    const buf = ed.buf.slice();
    var starts: [MAX_PARAMS + 1]usize = undefined;
    var ends: [MAX_PARAMS + 1]usize = undefined;
    var count: usize = 0;
    var depth: usize = 0;
    var q: u8 = 0;
    var fstart = open + 1;
    var i = open + 1;
    while (i < close) : (i += 1) {
        const ch = buf[i];
        if (q != 0) {
            if (ch == q) q = 0;
            continue;
        }
        switch (ch) {
            '"', '\'', '`' => q = ch,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ',' => if (depth == 0 and count < starts.len) {
                starts[count] = fstart;
                ends[count] = i;
                count += 1;
                fstart = i + 1;
            },
            else => {},
        }
    }
    if (count < starts.len) {
        starts[count] = fstart;
        ends[count] = close;
        count += 1;
    }
    for (0..count) |k| { // trim surrounding spaces
        while (starts[k] < ends[k] and buf[starts[k]] == ' ') starts[k] += 1;
        while (ends[k] > starts[k] and buf[ends[k] - 1] == ' ') ends[k] -= 1;
    }
    var cur: usize = 0;
    for (0..count) |k| if (ed.caret >= starts[k] and ed.caret <= ends[k]) {
        cur = k;
        break;
    };
    if (forward) {
        if (cur + 1 < count) {
            ed.sel_anchor = starts[cur + 1];
            ed.caret = ends[cur + 1];
            ed.scroll_to_caret = true;
        } else { // past the last arg: land after ')' and end the snippet
            ed.sel_anchor = null;
            ed.goto(close + 1);
            sn.active = false;
        }
    } else if (cur > 0) {
        ed.sel_anchor = starts[cur - 1];
        ed.caret = ends[cur - 1];
        ed.scroll_to_caret = true;
    }
}

const RowClick = struct { app: *App, index: usize };

fn on_row(ctx: ?*anyopaque) void {
    const rc: *RowClick = @ptrCast(@alignCast(ctx.?));
    rc.app.completion.nav.selected = @intCast(rc.index);
    rc.app.completion.nav.commit = true; // accepted on the next tick
}

pub fn hud(f: *Frame, app: *App) ?*Node {
    const st = &app.completion;
    if (!st.nav.open or st.shown_count == 0 or st.caret[3] == 0) return null;
    const cx = st.caret[0];
    const cy = st.caret[1];
    const ch = st.caret[3];

    const sel = st.shown[st.nav.selected];
    const list_w = @min(W, f.size.width);
    const place = side_by_side(cx, list_w, f.size.width, sel.doc.len > 0);

    // What the soft keyboard leaves of the window: below the caret, else above it, with as many
    // rows as the larger side holds (the selection kept in view).
    // Clear of what rides on the keyboard too (the code keys).
    const bottom = @min(f.size.height - zigui.keyboard_inset(), zigui.keyboard_line());
    const below = bottom - (cy + ch + 2);
    const room = @max(below, cy - 2) - PAD * 2;
    const fit: usize = @intFromFloat(@max(1, @floor(room / ROW_H)));
    const count = @min(st.shown_count, fit);
    const first = if (st.nav.selected >= count) st.nav.selected + 1 - count else 0;
    const list_h = @as(f32, @floatFromInt(count)) * ROW_H + PAD * 2;
    std.debug.assert(count > 0 and first + count <= st.shown_count);
    // Flipped above the caret when it doesn't fit below; the panel then hangs from its bottom.
    const above = list_h > below;
    const py = if (above) @max(0, cy - 2) else cy + ch + 2;

    var rows: std.ArrayList(*Node) = .empty;
    for (first..first + count) |i| {
        rows.append(f.arena, row(f, app, st.shown[i], i == st.nav.selected, i)) catch {};
    }
    const list = zigui.col(.{
        .width = list_w,
        .bg = f.theme.popover,
        .border = f.theme.border,
        .radius = 8,
        .pad = .{ .px = PAD },
        .backdrop_mask = true, // mask the editor glyphs behind it (GPU draws quads then sprites)
    }, rows.toOwnedSlice(f.arena) catch &.{});

    const gap: zigui.Spacing = .{ .px = DOC_GAP };
    // Above the caret the doc lines up with the list's bottom, so a doc taller than a short list
    // grows upward, away from the caret line, instead of reaching down over it.
    const cross: zigui.style.AlignItems = if (above) .flex_end else .flex_start;
    const panel: *Node = switch (place.doc) {
        .right => zigui.row(.{ .gap = gap, .cross = cross }, &.{ list, doc_panel(f, sel) }),
        .left => zigui.row(.{ .gap = gap, .cross = cross }, &.{ doc_panel(f, sel), list }),
        .none => list,
    };
    const placed = zigui.row(.{}, &.{ zigui.col(.{ .width = place.x }, &.{}), panel });
    if (above) {
        std.debug.assert(py <= cy);
        // In a band from the top down to the caret: the hud's layers stretch a lone child to
        // the whole window, which would hang the panel from the window's foot instead.
        const band = zigui.col(.{
            .height = py,
            .shrink = 0,
            .justify = .flex_end,
            .cross = .flex_start,
        }, &.{placed});
        return zigui.col(.{ .cross = .flex_start }, &.{band});
    }
    std.debug.assert(py > cy);
    return zigui.col(.{ .cross = .flex_start }, &.{ zigui.col(.{ .height = py }, &.{}), placed });
}

const DOC_GAP = 6;
const Place = struct { x: f32, doc: enum { right, left, none } };

// Where the popup goes on the caret's line: the list at the caret (pulled left only as far as
// the list itself needs), the doc panel beside it where it fits, right first, then left, else
// left out. The list never jumps away from the word being typed to make room for the doc.
fn side_by_side(cx: f32, list_w: f32, win_w: f32, has_doc: bool) Place {
    std.debug.assert(list_w <= win_w);
    const x = @max(0, @min(cx, win_w - list_w));
    const beside = DOC_W + DOC_GAP;
    const out: Place = if (!has_doc)
        .{ .x = x, .doc = .none }
    else if (x + list_w + beside <= win_w)
        .{ .x = x, .doc = .right }
    else if (x >= beside)
        .{ .x = x - beside, .doc = .left }
    else
        .{ .x = x, .doc = .none };
    std.debug.assert(out.x >= 0);
    return out;
}

test "the list stays at the caret and the doc goes where it fits" {
    const t = std.testing;
    // Room on the right: list at the caret, doc beside it.
    try t.expectEqualDeep(Place{ .x = 100, .doc = .right }, side_by_side(100, W, 1200, true));
    // Near the right edge: the list stays put, the doc moves to its left.
    const near = side_by_side(380, W, 841, true);
    try t.expectEqual(@as(f32, 380 - DOC_W - DOC_GAP), near.x);
    try t.expectEqual(.left, near.doc);
    // A phone: no room either side, the list alone at the caret.
    try t.expectEqualDeep(Place{ .x = 60, .doc = .none }, side_by_side(60, W, 392, true));
    // The list itself past the edge: pulled back just enough.
    try t.expectEqualDeep(Place{ .x = 72, .doc = .none }, side_by_side(300, W, 392, true));
    try t.expectEqualDeep(Place{ .x = 10, .doc = .none }, side_by_side(10, W, 1200, false));
}

fn row(f: *Frame, app: *App, it: Item, selected: bool, index: usize) *Node {
    const t = f.theme;
    const rc = f.arena.create(RowClick) catch unreachable;
    rc.* = .{ .app = app, .index = index };
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.icon(icon_for(it.kind), .{ .size = 13, .color = kind_color(it.kind, t) })) catch {};
    kids.append(f.arena, zigui.text(it.label, .{
        .size = 13,
        .font_family = MONO,
        .color = if (selected) t.accent_foreground else t.foreground,
    })) catch {};
    if (it.detail.len > 0) kids.append(f.arena, zigui.text(it.detail, .{
        .size = 12,
        .muted = true,
        .font_family = MONO,
    })) catch {};
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 8 },
        .height = ROW_H,
        .radius = 5,
        .bg = if (selected) t.accent else null,
        .hover_bg = if (selected) null else zigui.mix(t.popover, t.muted, 0.5),
        .on_click = on_row,
        .click_ctx = rc,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn doc_panel(f: *Frame, it: Item) *Node {
    const t = f.theme;
    return zigui.col(.{
        .width = DOC_W,
        .bg = t.popover,
        .border = t.border,
        .radius = 8,
        .pad = .{ .px = 10 },
        .gap = .{ .px = 4 },
        .backdrop_mask = true,
    }, &.{
        zigui.text(it.label, .{ .size = 12, .font_family = MONO, .weight = .semi_bold }),
        zigui.text(it.doc, .{ .size = 12, .muted = true }),
    });
}

fn kind_color(k: Kind, t: *const zigui.Theme) Rgba {
    return switch (k) {
        .object => color_maps.info(t),
        .function => color_maps.warn(t),
        .property => color_maps.json_string(t),
        .keyword => color_maps.json_boolean(t),
        .local => t.foreground,
    };
}

fn icon_for(k: Kind) zigui.Icon {
    return switch (k) {
        .object => .braces,
        .function => .code,
        .property => .dollar_sign,
        .keyword => .bolt,
        .local => .pencil,
    };
}

test "completion resolves the expect(...) chai chain" {
    const expectEq = std.testing.expectEqualStrings;
    // A call result resolves to its callee, so `expect(...).` opens the chai chain.
    {
        const c = context("expect(res).", "expect(res).".len);
        try expectEq("expect", c.base);
        try expectEq("", c.prefix);
    }
    // A prefix after the dot still resolves the callee and filters.
    {
        const c = context("expect(res).to", "expect(res).to".len);
        try expectEq("expect", c.base);
        try expectEq("to", c.prefix);
    }
    // The language words chain back to the same table.
    {
        const c = context("expect(res).to.", "expect(res).to.".len);
        try expectEq("to", c.base);
    }
    // Nested parens balance, so json() inside expect() doesn't confuse the callee.
    {
        const c = context("expect(res.json()).", "expect(res.json()).".len);
        try expectEq("expect", c.base);
    }
    // Plain identifier bases are unaffected.
    {
        const c = context("res.", "res.".len);
        try expectEq("res", c.base);
    }
    // expect / to both surface the matcher table; res still surfaces the response table.
    try expectEq("to", api.members_for("expect").?[0].label);
    try expectEq("to", api.members_for("to").?[0].label);
    try expectEq("code", api.members_for("res").?[0].label);
    try std.testing.expect(api.members_for("nope") == null);
}

test "completion hides response + assertion bases in the pre-request stage" {
    try std.testing.expect(api.post_only_base("res"));
    try std.testing.expect(api.post_only_base("response"));
    try std.testing.expect(api.post_only_base("expect"));
    try std.testing.expect(api.post_only_base("to"));
    try std.testing.expect(!api.post_only_base("env"));
    try std.testing.expect(!api.post_only_base("dover"));
    // The globals table marks res/test/expect post-only so the pre stage can drop them.
    var seen_res = false;
    for (api.globals) |it| {
        if (std.mem.eql(u8, it.label, "res") or std.mem.eql(u8, it.label, "test") or std.mem.eql(u8, it.label, "expect")) {
            try std.testing.expect(it.post_only);
            seen_res = true;
        }
    }
    try std.testing.expect(seen_res);
}
