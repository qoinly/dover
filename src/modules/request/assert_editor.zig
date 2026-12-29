const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const Editors = @import("Editors.zig");
const overlay = @import("../../core/shell/overlay.zig");
const assert_eval = @import("../../net/assert_eval.zig");
const assert_complete = @import("assert_complete.zig");
const graduate = @import("graduate.zig");
const fonts = @import("../../core/theme/fonts.zig");

// The declarative-assertion table (Scripts > Assert): one row = expr + operator + value, evaluated
// natively against the response and shown in the Tests tab. Backed by a draft AssertSet on
// app.editors; mirrors the params/headers kv_editor, plus an operator dropdown per row.

const ROW_H: f32 = 40;
const ON_W: f32 = 32;
const OP_W: f32 = 132;
const GRAD_W: f32 = 34; // the "convert to test()" column
const DEL_W: f32 = 40;
const MONO = fonts.mono;
// Cell ids distinct from the kv_editor's (KV_BASE 1000, up to ~1470).
const ASSERT_BASE: u32 = 2000;
comptime {
    // Each run of row ids stops short of the next fixed id above it: the dialog names at 5000,
    // the URL field at 8100.
    std.debug.assert(ASSERT_BASE + Editors.MAX_KV < 5000);
    std.debug.assert(assert_complete.EXPR_BASE + Editors.MAX_KV < 8100);
}

pub fn view(f: *Frame, app: *App) *Node {
    const set = &app.editors.assert_set;
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, header(f)) catch {};
    var body: std.ArrayList(*Node) = .empty;
    for (set.rows[0..set.count], 0..) |*row, i| body.append(f.arena, row_view(f, app, set, row, i)) catch {};
    body.append(f.arena, add_button(f, app, set)) catch {};
    rows.append(f.arena, zigui.scroll(&app.assert_scroll, .{ .grow = 1 }, zigui.col(.{}, body.toOwnedSlice(f.arena) catch &.{}))) catch {};
    return zigui.col(.{ .grow = 1 }, rows.toOwnedSlice(f.arena) catch &.{});
}

fn header(f: *Frame) *Node {
    return bordered(f, zigui.row(.{ .height = 30, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, &.{
        fixed(ON_W, true, zigui.text("On", .{ .size = 11, .muted = true })),
        grow(zigui.text("Expression", .{ .size = 11, .muted = true })),
        fixed(OP_W, false, zigui.text("Operator", .{ .size = 11, .muted = true })),
        grow(zigui.text("Value", .{ .size = 11, .muted = true })),
        fixed(GRAD_W, true, zigui.col(.{}, &.{})),
        fixed(DEL_W, true, zigui.col(.{}, &.{})),
    }));
}

fn row_view(f: *Frame, app: *App, set: *Editors.AssertSet, row: *Editors.AssertRow, i: usize) *Node {
    // Expr cells sit at 8000+row (outside var_complete's {{var}} range, so res.* completion owns
    // them); value cells stay at 2000+row where {{var}} completion applies.
    const expr_id = assert_complete.EXPR_BASE + @as(u32, @intCast(i));
    const val_id = ASSERT_BASE + @as(u32, @intCast(i));
    return bordered(f, zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .pad = .{ .px = 12 },
        .gap = .{ .px = 8 },
        .hover_bg = zigui.mix(f.theme.background, f.theme.muted, 0.4),
    }, &.{
        fixed(ON_W, true, checkbox(f, row)),
        if (row.expr_overflow) too_long(f, row.expr_len) else cell(app, &row.expr, expr_id, "res.body.field", &row.expr_rect, i * 2),
        fixed(OP_W, false, op_trigger(f, app, row, i)),
        if (!needs_value(row.op_slice()))
            disabled_value(f)
        else if (row.value_overflow)
            too_long(f, row.value_len)
        else
            cell(app, &row.value, val_id, "Value", null, i * 2 + 1),
        fixed(GRAD_W, true, grad_button(f, app, i)),
        fixed(DEL_W, true, trash(f, set, i)),
    }));
}

// Convert one declarative row to a chai test() block appended to the Post-response editor, then drop
// the row and jump to Post-response (turning the "run tests in the editor" toggle on).
const GradRef = struct { app: *App, row: usize };
fn on_grad(r: *GradRef) void {
    graduate_row(r.app, r.row);
}

fn graduate_row(app: *App, i: usize) void {
    const set = &app.editors.assert_set;
    if (i >= set.count) return;
    var scratch = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const row = &set.rows[i];
    if (std.mem.trim(u8, row.expr.slice(), " \t").len == 0) return;
    append_to_post(app, a, graduate.to_test(a, row.expr.slice(), row.op_slice(), row.value.slice()));
    Editors.remove_assert(set, i);
    to_post(app);
    app.toast("Graduated to test()", .success);
}

fn graduate_all(app: *App) void {
    const set = &app.editors.assert_set;
    if (set.count == 0) return;
    var scratch = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var n: usize = 0;
    for (set.rows[0..set.count]) |*row| {
        if (std.mem.trim(u8, row.expr.slice(), " \t").len == 0) continue;
        append_to_post(app, a, graduate.to_test(a, row.expr.slice(), row.op_slice(), row.value.slice()));
        n += 1;
    }
    set.count = 0;
    to_post(app);
    app.toast(std.fmt.allocPrint(a, "Graduated {d} to test()", .{n}) catch "Graduated to test()", .success);
}

fn append_to_post(app: *App, a: std.mem.Allocator, block: []const u8) void {
    const post = &app.editors.post;
    const sep: []const u8 = if (std.mem.trim(u8, post.buf.slice(), " \t\r\n").len > 0) "\n\n" else "";
    const text = std.fmt.allocPrint(a, "{s}{s}", .{ sep, block }) catch block;
    post.replace_range(post.buf.len, post.buf.len, text);
}

fn to_post(app: *App) void {
    app.request_section = .scripts;
    app.script_stage = .post;
}

// The per-row "convert to test()" button (a </> glyph).
fn grad_button(f: *Frame, app: *App, i: usize) *Node {
    const t = f.theme;
    const r = f.arena.create(GradRef) catch return zigui.col(.{}, &.{});
    r.* = .{ .app = app, .row = i };
    return zigui.row(.{
        .width = 28,
        .height = 28,
        .cross = .center,
        .justify = .center,
        .radius = 6,
        .hover_bg = zigui.mix(t.background, t.muted, 0.6),
        .on_click = zigui.on(GradRef, on_grad),
        .click_ctx = r,
    }, &.{zigui.icon(.code, .{ .size = 14, .color = t.muted_foreground })});
}

// The operator trigger: borderless text + chevron, captures its rect, opens the picker for row i.
fn op_trigger(f: *Frame, app: *App, row: *Editors.AssertRow, i: usize) *Node {
    const t = f.theme;
    const ref = f.arena.create(OpRef) catch return zigui.col(.{}, &.{});
    ref.* = .{ .app = app, .row = i };
    return zigui.row(.{
        .width = OP_W,
        .height = 32,
        .cross = .center,
        .justify = .space_between,
        .pad = .{ .px = 8 },
        .radius = 6,
        .rect_out = &row.op_rect,
        .on_click = zigui.on(OpRef, open_op),
        .click_ctx = ref,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
    }, &.{
        zigui.text(assert_eval.label_of(row.op_slice()), .{ .size = 13, .font_family = MONO }),
        zigui.icon(.chevron_down, .{ .size = 14, .color = t.muted_foreground }),
    });
}

const OpRef = struct { app: *App, row: usize };
fn open_op(r: *OpRef) void {
    overlay.open_assert_op(r.app, r.row);
}

// A value cell greyed out for operators that take no value (isEmpty, isNumber, ...).
fn disabled_value(f: *Frame) *Node {
    return zigui.row(.{ .grow = 1, .basis = 0, .cross = .center, .pad = .{ .px = 10 } }, &.{
        zigui.text("-", .{ .size = 13, .color = f.theme.muted_foreground }),
    });
}

fn needs_value(op: []const u8) bool {
    const set = [_][]const u8{ "eq", "neq", "gt", "gte", "lt", "lte", "contains", "notContains", "startsWith", "endsWith", "length" };
    for (set) |o| if (std.mem.eql(u8, op, o)) return true;
    return false;
}

// text_editable reports focus asynchronously (native FocusIn, a later frame), so its on_focus ctx
// must be stable: a frame-arena ctx would dangle by the time the callback fires. Pooled on App.
pub const CellFocus = struct { app: *App, id: u32 };
fn focus_cell(c: *CellFocus) void {
    c.app.editors.focus_input(c.id);
}

// A borderless inline cell: a frameless text_input (no box). Unlike text_editable, it drives
// native keyboard focus and publishes its caret, so res.* completion can read it. The wrapper col's
// rect_out anchors that popup.
fn cell(app: *App, field: *zigui.TextField, id: u32, placeholder: []const u8, rect_out: ?*[4]f32, slot: usize) *Node {
    const cf = &app.assert_cell_focus[slot];
    cf.* = .{ .app = app, .id = id };
    app.editors.ring_note(id);
    return zigui.col(.{ .grow = 1, .basis = 0, .rect_out = rect_out }, &.{zigui.text_input(field, .{
        .keyboard = .plain, // code-like text: no suggestions or corrections
        .id = id,
        .size = .sm,
        .placeholder = placeholder,
        .frameless = true,
        .focused = app.editors.focused_input == id,
        .on_focus = zigui.on(CellFocus, focus_cell),
        .ctx = cf,
        .font_family = MONO,
    })});
}

fn checkbox(f: *Frame, row: *Editors.AssertRow) *Node {
    const t = f.theme;
    const on = row.enabled;
    return zigui.row(.{
        .width = 16,
        .height = 16,
        .cross = .center,
        .justify = .center,
        .radius = 4,
        .border = if (on) null else t.input,
        .border_width = 1,
        .bg = if (on) t.primary else null,
        .semantics = &.{ .role = .checkbox, .label = "Enable assertion", .flags = .{ .checked = if (on) .on else .off } },
        .on_click = zigui.on(Editors.AssertRow, Editors.toggle_assert),
        .click_ctx = row,
    }, &.{
        if (on) zigui.icon(.check, .{ .size = 11, .color = t.primary_foreground }) else zigui.col(.{}, &.{}),
    });
}

const RowRef = struct { set: *Editors.AssertSet, row: usize };
fn remove_row(r: *RowRef) void {
    Editors.remove_assert(r.set, r.row);
}

fn trash(f: *Frame, set: *Editors.AssertSet, i: usize) *Node {
    const t = f.theme;
    const r = f.arena.create(RowRef) catch return zigui.col(.{}, &.{});
    r.* = .{ .set = set, .row = i };
    return zigui.row(.{
        .width = 28,
        .height = 28,
        .cross = .center,
        .justify = .center,
        .radius = 6,
        .hover_bg = zigui.mix(t.background, t.muted, 0.6),
        .semantics = &.{ .label = "Delete assertion" },
        .on_click = zigui.on(RowRef, remove_row),
        .click_ctx = r,
    }, &.{zigui.icon(.trash, .{ .size = 14, .color = t.muted_foreground })});
}

fn add_button(f: *Frame, app: *App, set: *Editors.AssertSet) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, pill(f, "Add Assertion", .plus, zigui.on(Editors.AssertSet, Editors.add_assert), set)) catch {};
    if (set.count > 0) kids.append(f.arena, pill(f, "Graduate All to test()", .code, zigui.on(App, graduate_all), app)) catch {};
    return zigui.row(.{ .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn pill(f: *Frame, label: []const u8, icon: zigui.Icon, on_click: zigui.ClickFn, ctx: ?*anyopaque) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = 32,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 12 },
        .radius = 6,
        .border = t.input,
        .border_width = 1,
        .hover_bg = zigui.mix(t.background, t.muted, 0.5),
        .on_click = on_click,
        .click_ctx = ctx,
    }, &.{
        zigui.icon(icon, .{ .size = 13, .color = t.foreground }),
        zigui.text(label, .{ .size = 13 }),
    });
}

fn fixed(width: f32, center: bool, child: *Node) *Node {
    return zigui.row(.{ .width = width, .cross = .center, .justify = if (center) .center else .flex_start }, &.{child});
}

fn grow(child: *Node) *Node {
    return zigui.row(.{ .grow = 1, .basis = 0, .cross = .center }, &.{child});
}

fn bordered(f: *Frame, r: *Node) *Node {
    return zigui.col(.{}, &.{ r, zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{}) });
}

// A phone lists the assertions as rows (what each checks, at a glance) that open an edit form,
// the way iOS Settings and Android lists edit a record, instead of a table of inline cells too
// narrow to type in. The bar's + adds one and opens it.

pub fn touch_list(f: *Frame, app: *App) *Node {
    const set = &app.editors.assert_set;
    if (set.count == 0) return touch_empty(f);
    var tiles: std.ArrayList(*Node) = .empty;
    for (set.rows[0..set.count], 0..) |*row, i| {
        const r = f.arena.create(OpenRef) catch continue;
        r.* = .{ .app = app, .row = i };
        tiles.append(f.arena, zigui.adaptive.list_tile(.{
            .title = if (row.expr.slice().len > 0) row.expr.slice() else "New assertion",
            .subtitle = row_summary(f, row),
            .navigates = true,
            .on_click = zigui.on(OpenRef, open_row),
            .ctx = r,
        })) catch {};
    }
    const list = zigui.adaptive.list_section(.{ .first = true, .divider_inset = 20 }, tiles.toOwnedSlice(f.arena) catch &.{});
    return zigui.col(.{ .grow = 1, .bg = zigui.adaptive.list_background() }, &.{
        zigui.col(.{ .height = PAGE_TOP, .shrink = 0 }, &.{}),
        zigui.scroll(&app.assert_scroll, .{ .grow = 1 }, list),
    });
}

// "== 200", "is empty", or "Off" for a row that is switched off.
fn row_summary(f: *Frame, row: *Editors.AssertRow) []const u8 {
    if (!row.enabled) return "Off";
    const op = assert_eval.label_of(row.op_slice());
    if (!needs_value(row.op_slice())) return op;
    return std.fmt.allocPrint(f.arena, "{s} {s}", .{ op, row.value.slice() }) catch op;
}

fn touch_empty(f: *Frame) *Node {
    const t = f.theme;
    return zigui.col(.{ .grow = 1, .bg = zigui.adaptive.list_background(), .cross = .center, .pad = .{ .px = 32 }, .gap = .{ .px = 6 } }, &.{
        zigui.text("No assertions", .{ .size = 17, .weight = .semi_bold, .color = t.foreground }),
        // Two short lines, each centered: a wrapped line would sit left under a centered title.
        zigui.text("Tap + to check the response:", .{ .size = 15, .color = t.muted_foreground }),
        zigui.text("its status, a header, a body field.", .{ .size = 15, .color = t.muted_foreground }),
    });
}

const OpenRef = struct { app: *App, row: usize };
const FIELD_INSET: f32 = 12; // a frameless field's text inset

// The phone form's metrics: iOS Settings rows (17pt, 52pt rows, 20pt in) or Material 3 list
// items (16sp, 56dp rows, 16dp in). The operator's glyph is a pop-up button's up-down chevron
// on iOS and the down arrow Material puts on a dropdown field.
const is_cupertino = builtin.os.tag == .ios;
const FORM_TEXT: f32 = if (is_cupertino) 17 else 16;
const FORM_ROW_H: f32 = if (is_cupertino) 52 else 56;
const FORM_PAD: f32 = if (is_cupertino) 20 else 16;
const OP_GLYPH: zigui.Icon = if (is_cupertino) .chevron_up_down else .chevron_down;
const OP_GLYPH_SIZE: f32 = if (is_cupertino) 16 else 20;
// The space over a stage page's first list. A material section already sits 16dp below the
// page's top; a cupertino one starts at it.
pub const PAGE_TOP: f32 = if (is_cupertino) 16 else 0;
fn open_row(r: *OpenRef) void {
    r.app.assert_draft = null; // an existing assertion, kept whatever it holds
    r.app.assert_open = r.row;
}

// The bar's +: a new row (equals, empty), opened for editing.
pub fn touch_add(app: *App) void {
    const set = &app.editors.assert_set;
    if (set.count >= set.rows.len) return app.toast("That's as many assertions as a request holds", .default);
    Editors.add_assert(set);
    app.assert_open = set.count - 1;
    app.assert_draft = set.count - 1;
}

// One assertion as a form: what to check, how, against what; on or off; and its two exits
// (convert it to a script test, or delete it).
pub fn touch_edit(f: *Frame, app: *App, i: usize) *Node {
    std.debug.assert(app.editors.assert_set.count <= app.editors.assert_set.rows.len);
    const set = &app.editors.assert_set;
    const row = if (app.assert_gone != null and app.assert_gone_at == i)
        &app.assert_gone.?
    else if (i < set.count) &set.rows[i] else return touch_empty(f);
    const expr_id = assert_complete.EXPR_BASE + @as(u32, @intCast(i));
    const val_id = ASSERT_BASE + @as(u32, @intCast(i));
    var check: std.ArrayList(*Node) = .empty;
    // "e.g.": an empty field's hint must not read as a value already set.
    const expr_cut: ?usize = if (row.expr_overflow) row.expr_len else null;
    check.append(f.arena, form_field(f, app, "Check", &row.expr, expr_id, "e.g. res.status", &row.expr_rect, i * 2, expr_cut)) catch {};
    check.append(f.arena, op_row(f, app, row, i)) catch {};
    const value_cut: ?usize = if (row.value_overflow) row.value_len else null;
    if (needs_value(row.op_slice())) check.append(f.arena, form_field(f, app, "Value", &row.value, val_id, "e.g. 200", null, i * 2 + 1, value_cut)) catch {};
    const on = zigui.adaptive.list_tile(.{
        .title = "Enabled",
        .switch_state = &app.assert_switch,
        .switch_on = row.enabled,
        .on_click = zigui.on(Editors.AssertRow, Editors.toggle_assert),
        .ctx = row,
    });
    const r = f.arena.create(OpenRef) catch return touch_empty(f);
    r.* = .{ .app = app, .row = i };
    const grad = action_row(f, "Convert to test()", f.theme.primary, zigui.on(OpenRef, grad_row), r);
    const del = action_row(f, "Delete Assertion", f.theme.destructive, zigui.on(OpenRef, delete_row), r);
    return zigui.col(.{ .grow = 1, .bg = zigui.adaptive.list_background() }, &.{
        zigui.col(.{ .height = PAGE_TOP, .shrink = 0 }, &.{}),
        zigui.adaptive.list_section(.{ .first = true, .divider_inset = 20 }, check.toOwnedSlice(f.arena) catch &.{}),
        zigui.adaptive.list_section(.{ .divider_inset = 20 }, &.{on}),
        zigui.adaptive.list_section(.{ .divider_inset = 20 }, &.{ grad, del }),
    });
}

// A form row: its label, then the field filling the rest (the keyboard edits it in place).
// The whole row is the field's tap target (its label too), not just the text box inside it.
// A stored expression or value too long for its field: said in its place, read-only. It is saved
// whole, as stored, so an edit here could only cut it.
fn too_long(f: *Frame, len: usize) *Node {
    return zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{
        zigui.text(Editors.too_long_text(f.arena, len), .{ .size = 12, .muted = true, .truncate = true }),
    });
}

fn form_field(f: *Frame, app: *App, label: []const u8, field: *zigui.TextField, id: u32, hint: []const u8, rect_out: ?*[4]f32, slot: usize, cut: ?usize) *Node {
    const cf = &app.assert_cell_focus[slot];
    cf.* = .{ .app = app, .id = id };
    return zigui.row(.{
        .height = FORM_ROW_H,
        .cross = .center,
        .pad = .{ .px = FORM_PAD },
        .gap = .{ .px = 12 },
        .on_click = zigui.on(CellFocus, focus_cell),
        .click_ctx = cf,
    }, &.{
        zigui.col(.{ .width = 64, .shrink = 0 }, &.{zigui.text(label, .{ .size = FORM_TEXT, .color = f.theme.foreground })}),
        if (cut) |n| too_long(f, n) else touch_cell(app, field, id, hint, rect_out, slot),
    });
}

// A form field at the platform's body size (the desktop table's cells are 13pt mono).
fn touch_cell(app: *App, field: *zigui.TextField, id: u32, hint: []const u8, rect_out: ?*[4]f32, slot: usize) *Node {
    const cf = &app.assert_cell_focus[slot]; // set by form_field, its only caller
    return zigui.col(.{ .grow = 1, .basis = 0, .rect_out = rect_out }, &.{zigui.text_input(field, .{
        .keyboard = .plain, // code-like text: no suggestions or corrections
        .id = id,
        .placeholder = hint,
        .frameless = true,
        .focused = app.editors.focused_input == id,
        .on_focus = zigui.on(CellFocus, focus_cell),
        .ctx = cf,
        .font_size = FORM_TEXT,
    })});
}

// The operator row: its label and the current operator; a tap opens the operator menu from it.
fn op_row(f: *Frame, app: *App, row: *Editors.AssertRow, i: usize) *Node {
    const t = f.theme;
    const ref = f.arena.create(OpRef) catch return zigui.col(.{}, &.{});
    ref.* = .{ .app = app, .row = i };
    return zigui.row(.{
        .height = FORM_ROW_H,
        .cross = .center,
        .pad = .{ .px = FORM_PAD },
        // The label to the value as the fields' text sits: their gap plus their own text inset.
        .gap = .{ .px = 12 + FIELD_INSET },
        .rect_out = &row.op_rect,
        .on_click = zigui.on(OpRef, open_op),
        .click_ctx = ref,
        .hover_bg = zigui.mix(t.card, t.foreground, 0.08),
    }, &.{
        zigui.col(.{ .width = 64, .shrink = 0 }, &.{zigui.text("Is", .{ .size = FORM_TEXT, .color = t.foreground })}),
        // Mono: an operator ("==", ">=") set in the text face spreads its glyphs apart.
        zigui.col(.{ .grow = 1 }, &.{zigui.text(assert_eval.label_of(row.op_slice()), .{ .size = FORM_TEXT, .color = t.muted_foreground, .font_family = fonts.mono })}),
        zigui.icon(OP_GLYPH, .{ .size = OP_GLYPH_SIZE, .color = t.muted_foreground }),
    });
}

fn action_row(f: *Frame, label: []const u8, color: zigui.Rgba, on: zigui.ClickFn, ctx: ?*anyopaque) *Node {
    return zigui.row(.{
        .height = FORM_ROW_H,
        .cross = .center,
        .pad = .{ .px = FORM_PAD },
        .on_click = on,
        .click_ctx = ctx,
        .hover_bg = zigui.mix(f.theme.card, f.theme.foreground, 0.08),
    }, &.{zigui.text(label, .{ .size = FORM_TEXT, .color = color })});
}

// The test lands in Post-response; the phone goes back to the Assert list it came from (its
// page is titled for it).
fn grad_row(r: *OpenRef) void {
    if (r.row >= r.app.editors.assert_set.count) return; // a second tap before the form closed
    const row = &r.app.editors.assert_set.rows[r.row];
    if (std.mem.trim(u8, row.expr.slice(), " \t").len == 0)
        return r.app.toast("Fill in what to check first", .default);
    keep_gone(r.app, r.row);
    graduate_row(r.app, r.row);
    r.app.script_stage = .assert;
    r.app.assert_close = true;
}

fn delete_row(r: *OpenRef) void {
    if (r.row >= r.app.editors.assert_set.count) return; // a second tap before the form closed
    keep_gone(r.app, r.row);
    Editors.remove_assert(&r.app.editors.assert_set, r.row);
    r.app.assert_close = true;
}

// The form of row `i` was left by the user (Back, the swipe, the arrow). A row the bar's +
// made and the user left untouched (nothing to check, no value, the default operator) was
// only a draft: drop it, as a native list drops an empty new item. An assertion opened from
// the list stays whatever it holds. The form sliding out keeps showing it via assert_gone.
pub fn drop_if_blank(app: *App, i: usize) void {
    const set = &app.editors.assert_set;
    std.debug.assert(set.count <= set.rows.len);
    const draft = app.assert_draft;
    app.assert_draft = null; // left: whatever happens, it is no longer the draft
    if (draft != i or i >= set.count) return;
    if (!untouched(&set.rows[i])) return;
    keep_gone(app, i);
    Editors.remove_assert(set, i);
    std.debug.assert(app.assert_gone != null);
}

fn untouched(row: *const Editors.AssertRow) bool {
    const blank = " \t";
    if (std.mem.trim(u8, row.expr.slice(), blank).len > 0) return false;
    if (std.mem.trim(u8, row.value.slice(), blank).len > 0) return false;
    return std.mem.eql(u8, row.op_slice(), "eq");
}

fn keep_gone(app: *App, i: usize) void {
    std.debug.assert(i < app.editors.assert_set.count);
    std.debug.assert(app.editors.assert_set.count <= app.editors.assert_set.rows.len);
    app.assert_gone = app.editors.assert_set.rows[i];
    app.assert_gone_at = i;
}
