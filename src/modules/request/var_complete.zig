const std = @import("std");
const zigui = @import("zigui");
// A buffer for a field's whole text, the size of the field itself.
const FIELD_BYTES = @typeInfo(@FieldType(zigui.TextField, "buf")).array.len;
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const color_maps = @import("../../core/theme/color_maps.zig");
const fonts = @import("../../core/theme/fonts.zig");
const VarStore = @import("../../store/VarStore.zig");
const ta = zigui.kit.textarea;

// {{var}} / {{$fn}} completion for the single-line request fields (URL, header/query cells,
// auth). The focused field publishes its caret rect (zigui TextInputOpts.caret_out) and, while
// a popup is open, forwards Up/Down/Tab/Enter/Esc as field-specials (zigui set_field_intercept);
// this module detects a trailing {{ / {{$ before the caret each frame, lists the matches, draws
// the popup in the hud, and accepts by replacing the fragment via zigui.text_field_replace. The
// body/scripts editors are textareas with their own completion path.

const MONO = fonts.mono;
const MAX = 8; // rows shown
// Touch: rows a finger can pick (M3's 48dp menu items) and text to match; the popup keeps
// 16 from the screen edges and stays above the soft keyboard.
const is_touch = @import("builtin").abi.isAndroid() or @import("builtin").os.tag == .ios;
const ROW_H: f32 = if (is_touch) 48 else 26;
const PAD = 4;
const W = 340;
const EDGE: f32 = if (is_touch) 16 else 0;
const LABEL_SIZE: f32 = if (is_touch) 15 else 13;
const DETAIL_SIZE: f32 = if (is_touch) 13 else 12;

pub const Kind = enum { variable, func };
const Mode = enum { field, body }; // single-line native field vs the body textarea

const Item = struct {
    label: []const u8, // the name (var) or signature (fn), shown in the row
    detail: []const u8 = "", // resolved value (var) or doc (fn), muted on the right
    name: []const u8, // bytes inserted before the closing }} (the var name / fn name)
    secret: bool = false,
};

pub const State = struct {
    nav: ta.Completion = .{}, // open/count/selected + commit/dismiss, driven by the field-specials
    caret: [4]f32 = .{ 0, 0, 0, 0 }, // window-abs caret rect, published by the focused field
    shown: [MAX]Item = undefined,
    shown_count: usize = 0,
    start: usize = 0, // byte offset where the fragment (after {{ or {{$) begins
    // Item strings are rebuilt each frame into this app-owned buffer (tick populates, the hud in
    // the same frame reads), so the popup never borrows a freed arena.
    strbuf: [4096]u8 = undefined,
    strlen: usize = 0,
    // After Esc the trailing {{ is still unterminated; suppress reopening until the text changes.
    suppressed: bool = false,
    sup_len: usize = 0,
    sup_caret: usize = 0,
    mode: Mode = .field, // which input drove the popup (dispatches accept)
    body_seq: u64 = 0, // body textarea edit_seq, to re-arm after Esc
};

const funcs = [_]struct { name: []const u8, sig: []const u8, doc: []const u8 }{
    .{ .name = "timestamp", .sig = "$timestamp", .doc = "Unix epoch seconds (UTC)." },
    .{ .name = "timestampMs", .sig = "$timestampMs", .doc = "Unix epoch milliseconds (UTC)." },
    .{ .name = "isoTimestamp", .sig = "$isoTimestamp", .doc = "ISO-8601 UTC timestamp." },
    .{ .name = "uuid", .sig = "$uuid", .doc = "Random UUID v4." },
    .{ .name = "uuid7", .sig = "$uuid7", .doc = "Time-ordered UUID v7." },
    .{ .name = "randomInt", .sig = "$randomInt(min, max)", .doc = "Random integer in [min, max]." },
    .{ .name = "randomString", .sig = "$randomString(n)", .doc = "n-char alphanumeric." },
    .{ .name = "randomEmail", .sig = "$randomEmail", .doc = "random@example.test." },
    .{ .name = "randomFromList", .sig = "$randomFromList(a, b, c)", .doc = "Random pick from the list." },
    .{ .name = "base64Encode", .sig = "$base64Encode(s)", .doc = "Base64 standard." },
    .{ .name = "base64UrlEncode", .sig = "$base64UrlEncode(s)", .doc = "Base64 URL-safe (no pad)." },
    .{ .name = "urlEncode", .sig = "$urlEncode(s)", .doc = "Percent-encode." },
};

// The single-line fields that take {{var}}: URL (40), auth bearer/user (50-51), KV cells (>=1000).
// The auth password (52) is secure and excluded; dialog and find fields are excluded too, so their
// text never triggers a variable popup.
fn is_var_field(id: u32) bool {
    return id == 40 or id == 50 or id == 51 or (id >= 1000 and id < 8000);
}

// Recompute the popup for this frame. Runs while no overlay owns the keyboard.
pub fn tick(app: *App) void {
    const st = &app.var_complete;
    // A mouse-click accept (on_row) and the body textarea's Enter defer to here, so the field
    // APIs (which need the render frame context) are never touched from an event callback.
    if (st.nav.commit) {
        st.nav.commit = false;
        accept(app);
        return;
    }
    // The GraphQL query editor reuses the body textarea but is owned by gql_complete (schema-driven);
    // var-completion still serves its single-line fields (URL / headers / auth).
    if (app.editors.body.focused) {
        if (app.editors.protocol == .graphql) {
            st.nav.open = false;
            return;
        }
        return tick_body(app);
    }
    if (is_var_field(app.editors.focused_input)) return tick_field(app);
    close(app);
}

// A focused single-line field (URL / header / auth): read its live value + caret from zigui.
fn tick_field(app: *App) void {
    const st = &app.var_complete;
    st.mode = .field;
    var vbuf: [FIELD_BYTES]u8 = undefined;
    const value = zigui.text_field_value(&vbuf);
    const caret = @min(zigui.text_field_caret(), value.len);
    // A fresh edit clears an Esc suppression.
    if (st.suppressed and (value.len != st.sup_len or caret != st.sup_caret)) st.suppressed = false;
    if (st.suppressed) return close_keep_suppress(app);
    const ctx = detect(value, caret) orelse return close(app);
    fill_and_open(app, ctx, true);
}

// The focused body textarea: it reports caret + drives the nav; this fills the list and accepts.
fn tick_body(app: *App) void {
    const st = &app.var_complete;
    const ed = &app.editors.body;
    st.mode = .body;
    // commit is drained in tick() (shared with the mouse path); handle only dismiss here.
    if (st.nav.dismiss) {
        st.nav.dismiss = false;
        st.suppressed = true;
    }
    if (ed.buf.edit_seq != st.body_seq) { // a keystroke re-arms after Esc
        st.suppressed = false;
        st.body_seq = ed.buf.edit_seq;
    }
    if (st.suppressed) {
        st.nav.open = false;
        return;
    }
    const value = ed.buf.slice();
    const caret = @min(ed.caret, value.len);
    const ctx = detect(value, caret) orelse {
        st.nav.open = false;
        return;
    };
    fill_and_open(app, ctx, false);
}

// Build the list for `ctx` and open (or close) the popup. `intercept` marks the single-line-field
// path, which turns on native key-forwarding; the textarea path drives its own keys.
fn fill_and_open(app: *App, ctx: Ctx, intercept: bool) void {
    const st = &app.var_complete;
    st.start = ctx.frag_start;
    st.strlen = 0;
    st.shown_count = 0;
    if (ctx.kind == .variable) fill_vars(app, ctx.frag) else fill_funcs(app, ctx.frag);
    if (st.shown_count == 0) {
        if (intercept) return close(app);
        st.nav.open = false;
        return;
    }
    if (!st.nav.open) st.nav.selected = 0;
    st.nav.open = true;
    st.nav.count = @intCast(st.shown_count);
    if (st.nav.selected >= st.shown_count) st.nav.selected = @intCast(st.shown_count - 1);
    if (intercept) zigui.set_field_intercept(true);
}

fn close(app: *App) void {
    const st = &app.var_complete;
    if (st.nav.open) zigui.set_field_intercept(false);
    st.nav.open = false;
    st.suppressed = false;
}

fn close_keep_suppress(app: *App) void {
    const st = &app.var_complete;
    if (st.nav.open) zigui.set_field_intercept(false);
    st.nav.open = false;
}

const Ctx = struct { kind: Kind, frag: []const u8, frag_start: usize };

// The trailing unterminated {{ / {{$ before the caret, if any. Scans back to the last "{{"; the
// fragment after it must be a bare name (no space, / or }), else there is nothing to complete.
fn detect(value: []const u8, caret: usize) ?Ctx {
    const head = value[0..caret];
    const open = std.mem.lastIndexOf(u8, head, "{{") orelse return null;
    var frag_start = open + 2;
    var kind: Kind = .variable;
    if (frag_start < caret and value[frag_start] == '$') {
        kind = .func;
        frag_start += 1;
    }
    const frag = value[frag_start..caret];
    for (frag) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or (kind == .variable and (c == '.' or c == '-'));
        if (!ok) return null; // a space / } / slash means this {{ is not an open completion
    }
    return .{ .kind = kind, .frag = frag, .frag_start = frag_start };
}

fn fill_vars(app: *App, frag: []const u8) void {
    if (!app.vars_ok) return;
    var scratch = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const rid = active_request_id(app) orelse "";
    const place = if (rid.len > 0) (app.store.place_of(a, rid) catch &.{}) else &.{};
    var map = app.var_store.resolve(a, place) catch return;
    defer map.deinit(a);

    // Collect matching names, sort alphabetically for a stable list.
    var names: [256][]const u8 = undefined;
    var n: usize = 0;
    var it = map.iterator();
    while (it.next()) |e| {
        if (n >= names.len) break;
        if (!contains_ci(e.key_ptr.*, frag)) continue;
        names[n] = e.key_ptr.*;
        n += 1;
    }
    std.mem.sort([]const u8, names[0..n], {}, less_str);

    const st = &app.var_complete;
    for (names[0..n]) |name| {
        if (st.shown_count >= MAX) break;
        const res = map.get(name) orelse continue;
        const shown_val = if (res.secret) "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}" else res.value;
        const label = intern(st, name) orelse break;
        const detail = intern(st, shown_val) orelse "";
        st.shown[st.shown_count] = .{ .label = label, .detail = detail, .name = label, .secret = res.secret };
        st.shown_count += 1;
    }
}

fn fill_funcs(app: *App, frag: []const u8) void {
    const st = &app.var_complete;
    for (funcs) |fn_| {
        if (st.shown_count >= MAX) break;
        if (!contains_ci(fn_.name, frag)) continue;
        const label = intern(st, fn_.sig) orelse break;
        const detail = intern(st, fn_.doc) orelse "";
        const nm = intern(st, fn_.name) orelse break;
        st.shown[st.shown_count] = .{ .label = label, .detail = detail, .name = nm };
        st.shown_count += 1;
    }
}

// Put an open popup away as Escape does: it stays away until the text or the caret changes.
// For the send shortcut too, which takes its key with the popup still under the caret.
pub fn dismiss(app: *App) void {
    const st = &app.var_complete;
    if (!st.nav.open) return;
    if (st.mode != .field) {
        st.nav.dismiss = true; // the text area's popup: its tick puts it away
        return;
    }
    var vbuf: [FIELD_BYTES]u8 = undefined;
    st.sup_len = zigui.text_field_value(&vbuf).len;
    st.sup_caret = zigui.text_field_caret();
    st.suppressed = true;
    close_keep_suppress(app);
}

// A field-special while the popup is open, from find.zig's field-special drain; true if it
// consumed the key.
pub fn field_special(app: *App, k: zigui.FieldKey) bool {
    const st = &app.var_complete;
    if (st.mode != .field or !st.nav.open or st.shown_count == 0) return false;
    switch (k) {
        .down => st.nav.selected = @intCast((st.nav.selected + 1) % st.shown_count),
        .up => st.nav.selected = @intCast((@as(usize, st.nav.selected) + st.shown_count - 1) % st.shown_count),
        .enter, .tab => accept(app),
        .escape => dismiss(app),
        .shift_enter, .shift_tab, .dismiss => return false, // the field's own handling lets go of it
    }
    return true;
}

fn accept(app: *App) void {
    if (app.var_complete.mode == .body) return accept_body(app);
    const st = &app.var_complete;
    if (st.nav.selected >= st.shown_count) return;
    var vbuf: [FIELD_BYTES]u8 = undefined;
    const value = zigui.text_field_value(&vbuf);
    const caret = @min(zigui.text_field_caret(), value.len);
    var rbuf: [96]u8 = undefined;
    const repl = replacement(st.shown[st.nav.selected].name, value[caret..], &rbuf);
    zigui.text_field_replace(st.start, caret, repl);
    close(app);
}

fn accept_body(app: *App) void {
    const st = &app.var_complete;
    const ed = &app.editors.body;
    if (st.nav.selected >= st.shown_count) return;
    const value = ed.buf.slice();
    const caret = @min(ed.caret, value.len);
    var rbuf: [96]u8 = undefined;
    const repl = replacement(st.shown[st.nav.selected].name, value[caret..], &rbuf);
    ed.replace_range(st.start, caret, repl);
    app.editors.focus(.body); // a click-to-accept blurred the editor
    st.suppressed = true;
    st.body_seq = ed.buf.edit_seq;
    st.nav.open = false;
}

// name + closing "}}", unless the text right after the caret already starts with "}}" (the
// editor auto-closed the braces) - then just the name, so it never becomes "}}}}".
fn replacement(name: []const u8, after: []const u8, buf: []u8) []const u8 {
    const tail: []const u8 = if (std.mem.startsWith(u8, after, "}}")) "" else "}}";
    return std.fmt.bufPrint(buf, "{s}{s}", .{ name, tail }) catch name;
}

pub fn hud(f: *Frame, app: *App) ?*Node {
    const st = &app.var_complete;
    if (!st.nav.open or st.shown_count == 0 or st.caret[3] == 0) return null;
    const cx = st.caret[0];
    const cy = st.caret[1];
    const ch = st.caret[3];
    // What the keyboard leaves of the window: the popup goes below the caret, else above it,
    // with as many rows as the larger side holds.
    const bottom = f.size.height - zigui.keyboard_inset();
    const room = @max(bottom - (cy + ch + 2), cy - 2) - PAD * 2;
    const fit: usize = @intFromFloat(@max(1, @floor(room / ROW_H)));
    const count = @min(st.shown_count, fit);
    const list_h = @as(f32, @floatFromInt(count)) * ROW_H + PAD * 2;
    const w = @min(W, f.size.width - 2 * EDGE);
    std.debug.assert(count > 0);

    var py = cy + ch + 2;
    if (py + list_h > bottom and cy - list_h >= 0) py = cy - list_h - 2;
    var px = @max(EDGE, cx);
    if (px + w > f.size.width - EDGE) px = @max(EDGE, f.size.width - EDGE - w);

    // Rows capped to the room left: the pick stays on a row that is drawn.
    if (st.nav.selected >= count) st.nav.selected = @intCast(count - 1);
    var rows: std.ArrayList(*Node) = .empty;
    for (0..count) |i| {
        rows.append(f.arena, row(f, app, st.shown[i], i == st.nav.selected, i)) catch {};
    }
    const list = zigui.col(.{
        .width = w,
        .bg = f.theme.popover,
        .border = f.theme.border,
        .radius = 8,
        .pad = .{ .px = PAD },
        .backdrop_mask = true,
    }, rows.toOwnedSlice(f.arena) catch &.{});

    return zigui.col(.{ .cross = .flex_start }, &.{
        zigui.col(.{ .height = py }, &.{}),
        zigui.row(.{}, &.{ zigui.col(.{ .width = px }, &.{}), list }),
    });
}

const RowClick = struct { app: *App, index: usize };

fn on_row(ctx: ?*anyopaque) void {
    // Runs from the mouse-down callback (outside render()); defer the accept to tick(), which
    // runs inside render() where the field APIs are valid. Calling accept() here panics.
    const rc: *RowClick = @ptrCast(@alignCast(ctx orelse return));
    rc.app.var_complete.nav.selected = @intCast(rc.index);
    rc.app.var_complete.nav.commit = true;
}

fn row(f: *Frame, app: *App, it: Item, selected: bool, index: usize) *Node {
    const t = f.theme;
    const rc = f.arena.create(RowClick) catch unreachable;
    rc.* = .{ .app = app, .index = index };
    var kids: std.ArrayList(*Node) = .empty;
    // Label in a grow column so a long signature truncates on one line instead of wrapping.
    kids.append(f.arena, zigui.col(.{ .grow = 1 }, &.{zigui.text(it.label, .{
        .size = LABEL_SIZE,
        .font_family = MONO,
        .truncate = true,
        .color = if (selected) t.accent_foreground else t.foreground,
    })})) catch {};
    if (it.secret) kids.append(f.arena, badge(f, "secret", color_maps.variant(t))) catch {};
    if (it.detail.len > 0) kids.append(f.arena, zigui.col(.{ .shrink = 0, .max_width = 150 }, &.{zigui.text(it.detail, .{
        .size = DETAIL_SIZE,
        .muted = true,
        .font_family = MONO,
        .truncate = true,
    })})) catch {};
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

fn badge(f: *Frame, label: []const u8, accent: zigui.Rgba) *Node {
    const t = f.theme;
    return zigui.row(.{ .bg = zigui.mix(t.popover, accent, 0.18), .radius = 4, .height = 16, .cross = .center }, &.{
        zigui.col(.{ .width = 5 }, &.{}),
        zigui.text(label, .{ .size = 10, .color = accent }),
        zigui.col(.{ .width = 5 }, &.{}),
    });
}

fn intern(st: *State, s: []const u8) ?[]const u8 {
    if (st.strlen + s.len > st.strbuf.len) return null;
    const out = st.strbuf[st.strlen .. st.strlen + s.len];
    @memcpy(out, s);
    st.strlen += s.len;
    return out;
}

fn contains_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn less_str(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn active_request_id(app: *App) ?[]const u8 {
    if (app.active_tab >= app.open_count) return null;
    const ot = &app.open_tabs[app.active_tab];
    if (ot.kind != .request) return null;
    const rid = ot.request_id();
    return if (rid.len == 0) null else rid;
}
