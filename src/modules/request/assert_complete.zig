const std = @import("std");
const zigui = @import("zigui");
// A buffer for a field's whole text, the size of the field itself.
const FIELD_BYTES = @typeInfo(@FieldType(zigui.TextField, "buf")).array.len;
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const ta = zigui.kit.textarea;
const fonts = @import("../../core/theme/fonts.zig");

// `res.*` completion for the Assert tab's Expression cells. The focused cell is a frameless
// text_input, which publishes its value/caret through the zigui field globals, so this reuses
// var_complete's read/replace mechanism. The popup anchors at the cell rect (AssertRow.expr_rect)
// rather than the caret. Suggestions: the static res.* roots plus res.body.<field> /
// res.headers.<name> mined from the last response.

const MONO = fonts.mono;
const ROW_H: f32 = 26;
const PAD: f32 = 4;
const W: f32 = 260;
const MAX = 24;

// Expr cells use ids 8000+row so they fall OUTSIDE var_complete's {{var}} range (1000..8000); the
// value cells stay at 2000+row, where var_complete still offers {{var}}.
pub const EXPR_BASE: u32 = 8000;
fn expr_row(id: u32) ?usize {
    if (id < EXPR_BASE or id >= EXPR_BASE + 64) return null;
    return id - EXPR_BASE;
}

pub const State = struct {
    nav: ta.Completion = .{},
    row: usize = 0,
    shown: [MAX][]const u8 = undefined,
    shown_count: usize = 0,
    strbuf: [2048]u8 = undefined,
    strlen: usize = 0,
    suppressed: bool = false,
    sup_len: usize = 0,
    sup_caret: usize = 0,
};

pub fn tick(app: *App) void {
    const st = &app.assert_complete;
    if (st.nav.commit) {
        st.nav.commit = false;
        accept(app);
        return;
    }
    const ri = expr_row(app.editors.focused_input) orelse return close(app);
    if (app.request_section != .scripts or app.script_stage != .assert or ri >= app.editors.assert_set.count) return close(app);
    st.row = ri;
    var vbuf: [FIELD_BYTES]u8 = undefined;
    const value = zigui.text_field_value(&vbuf);
    const caret = @min(zigui.text_field_caret(), value.len);
    if (st.suppressed and (value.len != st.sup_len or caret != st.sup_caret)) st.suppressed = false;
    if (st.suppressed) {
        if (st.nav.open) zigui.set_field_intercept(false);
        st.nav.open = false;
        return;
    }
    fill(app, value[0..caret]);
}

fn fill(app: *App, frag: []const u8) void {
    const st = &app.assert_complete;
    st.strlen = 0;
    st.shown_count = 0;
    const roots = [_][]const u8{ "res.status", "res.responseTime", "res.size", "res.body", "res.body.", "res.headers." };
    for (roots) |r| offer(st, r, frag);
    if (active_response(app)) |resp| {
        for (resp.headers) |h| {
            var buf: [160]u8 = undefined;
            offer(st, std.fmt.bufPrint(&buf, "res.headers.{s}", .{h.key}) catch continue, frag);
        }
        if (resp.body_text.len > 0) {
            var scratch = std.heap.ArenaAllocator.init(app.sys.gpa);
            defer scratch.deinit();
            if (std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), resp.body_text, .{})) |v| {
                body_keys(st, v, "res.body", frag, 0);
            } else |_| {}
        }
    }
    if (st.shown_count == 0) return close(app);
    if (!st.nav.open) st.nav.selected = 0;
    st.nav.open = true;
    st.nav.count = @intCast(st.shown_count);
    if (st.nav.selected >= st.shown_count) st.nav.selected = @intCast(st.shown_count - 1);
    zigui.set_field_intercept(true);
}

// Walk the response body two levels deep, offering res.body.<key>[.<subkey>] paths.
fn body_keys(st: *State, v: std.json.Value, prefix: []const u8, frag: []const u8, depth: usize) void {
    if (depth > 1 or v != .object) return;
    var it = v.object.iterator();
    while (it.next()) |e| {
        var buf: [192]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}.{s}", .{ prefix, e.key_ptr.* }) catch continue;
        offer(st, p, frag);
        body_keys(st, e.value_ptr.*, p, frag, depth + 1);
    }
}

fn offer(st: *State, path: []const u8, frag: []const u8) void {
    if (st.shown_count >= MAX) return;
    if (!starts_ci(path, frag)) return;
    for (st.shown[0..st.shown_count]) |s| if (std.mem.eql(u8, s, path)) return; // dedup
    const kept = intern(st, path) orelse return;
    st.shown[st.shown_count] = kept;
    st.shown_count += 1;
}

fn close(app: *App) void {
    const st = &app.assert_complete;
    if (st.nav.open) zigui.set_field_intercept(false);
    st.nav.open = false;
    st.suppressed = false;
}

// Put an open popup away as Escape does: it stays away until the text or the caret changes.
pub fn dismiss(app: *App) void {
    const st = &app.assert_complete;
    if (!st.nav.open) return;
    var vbuf: [FIELD_BYTES]u8 = undefined;
    st.sup_len = zigui.text_field_value(&vbuf).len;
    st.sup_caret = zigui.text_field_caret();
    st.suppressed = true;
    zigui.set_field_intercept(false);
    st.nav.open = false;
}

// A field-special while the popup is open; true if it consumed the key.
pub fn field_special(app: *App, k: zigui.FieldKey) bool {
    const st = &app.assert_complete;
    if (!st.nav.open or st.shown_count == 0) return false;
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
    const st = &app.assert_complete;
    if (st.nav.selected >= st.shown_count) return;
    var vbuf: [FIELD_BYTES]u8 = undefined;
    const value = zigui.text_field_value(&vbuf);
    const caret = @min(zigui.text_field_caret(), value.len);
    zigui.text_field_replace(0, caret, st.shown[st.nav.selected]);
    close(app);
}

pub fn hud(f: *Frame, app: *App) ?*Node {
    const st = &app.assert_complete;
    if (!st.nav.open or st.shown_count == 0 or st.row >= app.editors.assert_set.count) return null;
    const rect = app.editors.assert_set.rows[st.row].expr_rect;
    if (rect[3] == 0) return null; // the cell hasn't published its rect yet
    const cx = rect[0];
    const cy = rect[1];
    const ch = rect[3];
    const list_h = @as(f32, @floatFromInt(st.shown_count)) * ROW_H + PAD * 2;

    var py = cy + ch + 2;
    if (py + list_h > f.size.height and cy - list_h >= 0) py = cy - list_h - 2;
    var px = cx;
    if (px + W > f.size.width) px = @max(0, f.size.width - W);

    var rows: std.ArrayList(*Node) = .empty;
    for (0..st.shown_count) |i| rows.append(f.arena, row(f, app, st.shown[i], i == st.nav.selected, i)) catch {};
    const list = zigui.col(.{
        .width = W,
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
    const rc: *RowClick = @ptrCast(@alignCast(ctx orelse return));
    rc.app.assert_complete.nav.selected = @intCast(rc.index);
    rc.app.assert_complete.nav.commit = true; // deferred to tick(), where the field APIs are valid
}

fn row(f: *Frame, app: *App, path: []const u8, selected: bool, index: usize) *Node {
    const t = f.theme;
    const rc = f.arena.create(RowClick) catch unreachable;
    rc.* = .{ .app = app, .index = index };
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
    }, &.{zigui.col(.{ .grow = 1 }, &.{zigui.text(path, .{
        .size = 13,
        .font_family = MONO,
        .truncate = true,
        .color = if (selected) t.accent_foreground else t.foreground,
    })})});
}

fn intern(st: *State, s: []const u8) ?[]const u8 {
    if (st.strlen + s.len > st.strbuf.len) return null;
    const out = st.strbuf[st.strlen .. st.strlen + s.len];
    @memcpy(out, s);
    st.strlen += s.len;
    return out;
}

fn starts_ci(path: []const u8, frag: []const u8) bool {
    if (frag.len == 0) return true;
    if (frag.len > path.len) return false;
    return std.ascii.eqlIgnoreCase(path[0..frag.len], frag);
}

fn active_response(app: *App) ?*const model.ResponseRecord {
    if (app.active_tab >= app.open_count) return null;
    const ot = &app.open_tabs[app.active_tab];
    if (ot.kind != .request) return null;
    return ot.response;
}
