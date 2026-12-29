const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const color_maps = @import("../theme/color_maps.zig");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const Editors = @import("../../modules/request/Editors.zig");
const variable_input = @import("variable_input.zig");
const var_hint = @import("var_hint.zig");

const ROW_H: f32 = 40;
const ON_W: f32 = 32; // "On" checkbox column
const DEL_W: f32 = 40; // trash column
const fonts = @import("../theme/fonts.zig");
const file_pick = @import("../file_pick.zig");
const file_prompt = @import("../../modules/request/file_prompt.zig");
const MONO = fonts.mono;
// Distinct text_input id per cell: KV_BASE + set*100 + row*2 + col. Clear of the
// URL field (40) and the dialog fields.
const KV_BASE: u32 = 1000;
comptime {
    // A table's cells must stay inside its block of 100 ids.
    std.debug.assert(@import("../../modules/request/Editors.zig").MAX_KV * 2 <= 100);
}

// The touch list in the platform's own terms. Material: the section label as its list
// headers set it (14sp medium, primary), M3's 12dp card corner, and the Text/File switch as
// an M3 chip (32dp tall, 8dp corner, 14sp label), a full touch target. iOS keeps its own.
const is_cupertino = builtin.os.tag == .ios;
const TITLE_SIZE: f32 = if (is_cupertino) 11 else 14;
// The count beside it: M3 supporting text (Label Medium, 12sp), a step under the label.
const TALLY_SIZE: f32 = if (is_cupertino) 11 else 12;
const CARD_RADIUS: f32 = if (is_cupertino) 14 else 12;
const CHIP_H: f32 = if (is_cupertino) 24 else 32;
const CHIP_RADIUS: f32 = if (is_cupertino) 12 else 8;
const CHIP_PAD: f32 = if (is_cupertino) 10 else 12;
const CHIP_TEXT: f32 = if (is_cupertino) 12 else 14;

pub const Opts = struct {
    set_index: u32 = 0, // 0 params, 1 headers, 2 form, 3 gql uploads (keeps cell ids distinct)
    key_placeholder: []const u8 = "Key",
    value_placeholder: []const u8 = "Value",
    multipart: bool = false, // adds a Text/File type column + a file picker per row
    files_only: bool = false, // every row is a file (no type column); used for GraphQL uploads
    mobile: bool = false, // touch sizing: bigger t.primary checkbox, no On/Key/Value header, t.primary Add
    add_label: []const u8 = "Add", // the add-row label (e.g. "Add Param" / "Add Header" on mobile)
    title: []const u8 = "", // mobile: the section label over the card
    scroll: bool = true, // false when the caller already scrolls this with the content around it
    // The rows come from elsewhere (a URL's path variables): keys read-only, no delete, no Add.
    fixed_keys: bool = false,
};

const TYPE_W: f32 = 64; // Text/File toggle column (multipart)

// Per-cell focus ctx: a shared on_focus can't tell which cell was clicked (the
// text_input's ctx is otherwise the app), so each cell carries its own id.
const CellFocus = struct { app: *App, id: u32 };
fn focus_cell(c: *CellFocus) void {
    c.app.editors.focus_input(c.id);
}

// Trash ctx: the set + the row index to drop.
// The focus moved to cell `id` by the keyboard: scroll the table just enough that its row is
// in view. A field that isn't one of the table's cells is left alone.
pub fn reveal(app: *App, id: u32) void {
    if (id < KV_BASE or id >= KV_BASE + 100 * 10) return;
    // Only where this table's rows start at the top of the scroll: a row's place is then its
    // number times the pitch. Elsewhere the scroll holds more than the table, and stays put.
    if ((id - KV_BASE) / 100 != app.editors.reveal_set) return;
    const row = ((id - KV_BASE) % 100) / 2;
    app.kv_scroll.y = reveal_y(app.kv_scroll.y, app.kv_scroll.viewport_h, row, ROW_PITCH);
    app.kv_scroll.vel = 0;
}

const ROW_PITCH = ROW_H + 1; // a row and the line under it

// The scroll offset that shows row `row` whole: unchanged when it already is, and before the
// table was laid out once (the view's height unknown) only a row above the offset moves it.
fn reveal_y(y: f32, shown_h: f32, row: usize, row_h: f32) f32 {
    std.debug.assert(row_h > 0);
    std.debug.assert(shown_h >= 0);
    const top = @as(f32, @floatFromInt(row)) * row_h;
    if (top < y) return top;
    if (shown_h > 0 and top + row_h > y + shown_h) return top + row_h - shown_h;
    return y;
}

test "a row reached by Tab is scrolled just into view, and one already in view stays put" {
    try std.testing.expectEqual(@as(f32, 0), reveal_y(0, 200, 2, 40)); // rows 0..4 show
    try std.testing.expectEqual(@as(f32, 40), reveal_y(0, 200, 5, 40)); // row 5 ends at 240
    try std.testing.expectEqual(@as(f32, 280), reveal_y(0, 200, 11, 40));
    try std.testing.expectEqual(@as(f32, 80), reveal_y(280, 200, 2, 40)); // back up to a row above
    try std.testing.expectEqual(@as(f32, 280), reveal_y(280, 200, 8, 40));
    try std.testing.expectEqual(@as(f32, 0), reveal_y(0, 0, 11, 40)); // not laid out yet
}

const RowRef = struct { set: *Editors.KvSet, row: usize };
fn remove_row(r: *RowRef) void {
    Editors.remove_kv(r.set, r.row);
}

// The editable params/headers/form table, backed by a draft KvSet on app.editors.
// The column header stays pinned; the rows + Add scroll and clip to the pane (so
// adding rows never bleeds past the fixed-height request pane).
pub fn view(f: *Frame, app: *App, set: *Editors.KvSet, opts: Opts) *Node {
    if (opts.mobile and !opts.files_only) return mobile_view(f, app, set, opts);
    var rows: std.ArrayList(*Node) = .empty;
    for (set.rows[0..set.count], 0..) |*row, i| {
        rows.append(f.arena, row_view(f, app, set, row, i, opts)) catch {};
    }
    if (!opts.fixed_keys) rows.append(f.arena, add_button(f, set, opts)) catch {};
    if (kept_note(f, set)) |note| rows.append(f.arena, note) catch {};
    const table = zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{});
    if (!opts.scroll) return zigui.col(.{}, &.{ header(f, opts), table });
    const list = zigui.scroll(&app.kv_scroll, .{ .grow = 1 }, table);
    if (opts.mobile) return zigui.col(.{ .grow = 1 }, &.{list});
    app.editors.reveal_set_built = opts.set_index; // the header is pinned: row 0 is the scroll's top
    return zigui.col(.{ .grow = 1 }, &.{ header(f, opts), list });
}

// Rows the request holds past the table's room: said under the table, since they are sent and
// saved with the rest but can't be seen or changed here.
fn kept_note(f: *Frame, set: *const Editors.KvSet) ?*Node {
    if (set.hidden == 0) return null;
    const text = std.fmt.allocPrint(f.arena, "{s} kept and sent as saved. This table shows the first {d}.", .{ kept_words(f, set.hidden), set.count }) catch return null;
    return zigui.row(.{ .pad = .{ .px = 12 }, .height = 32, .cross = .center }, &.{zigui.text(text, .{ .size = 12, .muted = true })});
}

fn kept_words(f: *Frame, n: usize) []const u8 {
    std.debug.assert(n > 0);
    if (n == 1) return "1 more row is";
    return std.fmt.allocPrint(f.arena, "{d} more rows are", .{n}) catch "More rows are";
}

fn header(f: *Frame, opts: Opts) *Node {
    var cells: std.ArrayList(*Node) = .empty;
    cells.append(f.arena, fixed_cell(ON_W, true, zigui.text("On", .{ .size = 11, .muted = true }))) catch {};
    cells.append(f.arena, grow_cell(zigui.text(if (opts.files_only) "Variable" else "Key", .{ .size = 11, .muted = true }))) catch {};
    if (opts.multipart) cells.append(f.arena, fixed_cell(TYPE_W, false, zigui.text("Type", .{ .size = 11, .muted = true }))) catch {};
    cells.append(f.arena, grow_cell(zigui.text(if (opts.files_only) "File" else "Value", .{ .size = 11, .muted = true }))) catch {};
    cells.append(f.arena, fixed_cell(DEL_W, true, zigui.col(.{}, &.{}))) catch {};
    return bordered(f, zigui.row(.{ .height = 30, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, cells.toOwnedSlice(f.arena) catch &.{}));
}

fn row_view(f: *Frame, app: *App, set: *Editors.KvSet, row: *Editors.KvRow, i: usize, opts: Opts) *Node {
    const key_id = KV_BASE + opts.set_index * 100 + @as(u32, @intCast(i)) * 2;
    const val_id = key_id + 1;
    var cells: std.ArrayList(*Node) = .empty;
    cells.append(f.arena, fixed_cell(ON_W, true, checkbox(f, row, opts.mobile))) catch {};
    const key = if (opts.fixed_keys)
        fixed_key(f, row, false)
    else if (row.key_overflow)
        too_long(f, row.key_len, false)
    else
        cell(f, app, &row.key, key_id, opts.key_placeholder, false);
    cells.append(f.arena, key) catch {};
    const value = if (row.value_overflow)
        too_long(f, row.value_len, false)
    else
        cell(f, app, &row.value, val_id, opts.value_placeholder, true);
    if (opts.files_only) {
        cells.append(f.arena, file_cell(f, app, row)) catch {};
    } else if (opts.multipart) {
        cells.append(f.arena, fixed_cell(TYPE_W, false, type_toggle(f, row))) catch {};
        cells.append(f.arena, if (row.file) file_cell(f, app, row) else value) catch {};
    } else {
        cells.append(f.arena, value) catch {};
    }
    const del = if (opts.fixed_keys) zigui.col(.{}, &.{}) else trash(f, set, i);
    cells.append(f.arena, fixed_cell(DEL_W, true, del)) catch {};
    return bordered(f, zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .pad = .{ .px = 12 },
        .gap = .{ .px = 8 },
        .hover_bg = zigui.mix(f.theme.background, f.theme.muted, 0.4),
    }, cells.toOwnedSlice(f.arena) catch &.{}));
}

// The Text/File pill for a multipart row: click flips row.file (ctx = the .bss-stable row).
fn type_toggle(f: *Frame, row: *Editors.KvRow) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = 26,
        .cross = .center,
        .justify = .center,
        .pad = .{ .px = 8 },
        .radius = 6,
        .bg = zigui.mix(t.background, t.muted, 0.5),
        .hover_bg = zigui.mix(t.background, t.muted, 0.8),
        .on_click = zigui.on(Editors.KvRow, Editors.toggle_file),
        .click_ctx = row,
    }, &.{zigui.text(if (row.file) "File" else "Text", .{ .size = 12, .color = t.foreground })});
}

// A multipart file part: a "Choose File" button showing the picked file's name.
fn file_cell(f: *Frame, app: *App, row: *Editors.KvRow) *Node {
    const t = f.theme;
    const pick = upload_pick(f, app, row); // null when out of memory: the cell stays inert
    const path = row.value.slice();
    const label = if (path.len > 0) std.fs.path.basename(path) else "Choose File";
    return zigui.col(.{ .grow = 1, .basis = 0 }, &.{
        zigui.row(.{
            .height = 32,
            .cross = .center,
            .gap = .{ .px = 6 },
            .pad = .{ .px = 10 },
            .radius = 6,
            .border = t.input,
            .border_width = 1,
            .hover_bg = zigui.mix(t.background, t.muted, 0.5),
            .on_click = if (pick != null) zigui.on(UploadPick, choose_file) else null,
            .click_ctx = pick,
        }, &.{
            zigui.icon(.file_up, .{ .size = 13, .color = t.muted_foreground }),
            zigui.text(label, .{ .size = 12, .color = if (path.len > 0) t.foreground else t.muted_foreground, .truncate = true }),
        }),
    });
}

const UploadPick = struct { app: *App, row: *Editors.KvRow };

fn upload_pick(f: *Frame, app: *App, row: *Editors.KvRow) ?*anyopaque {
    const p = f.arena.create(UploadPick) catch return null;
    p.* = .{ .app = app, .row = row };
    return p;
}

// The pick may land frames later (a phone's picker), so the row waits on the App, not the frame.
fn choose_file(p: *UploadPick) void {
    p.app.upload_pick_row = p.row;
    file_prompt.pick_started(p.app);
    file_pick.open(.{ .title = "Choose file to upload" }, p.app, on_upload_pick);
}

fn on_upload_pick(ctx: *anyopaque, path: []const u8, _: []const u8) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const row = app.upload_pick_row orelse return;
    app.upload_pick_row = null;
    file_prompt.pick_landed(app, path);
    row.value.set(path);
}

// One editable cell, the URL bar's focus swap: idle renders the {{var}} / :path
// chip highlighter in mono (click to edit), focused becomes a real text_input with
// the same tokens colored live in the editor. Keys get the swap too (a header key
// can hold a {{var}}; plain text renders unchanged).
fn cell(f: *Frame, app: *App, field: *zigui.TextField, id: u32, placeholder: []const u8, is_value: bool) *Node {
    _ = is_value;
    const ed = app.editors;
    const cf = f.arena.create(CellFocus) catch return zigui.col(.{ .grow = 1, .basis = 0 }, &.{});
    cf.* = .{ .app = app, .id = id };
    ed.ring_note(id);
    if (ed.focused_input == id) {
        return zigui.col(.{ .grow = 1, .basis = 0 }, &.{
            zigui.text_input(field, .{
                .keyboard = .plain, // code-like text: no suggestions or corrections
                .id = id,
                .size = .sm,
                .placeholder = placeholder,
                .focused = true,
                .on_focus = zigui.on(CellFocus, focus_cell),
                .ctx = cf,
                .spans = variable_input.token_spans(f, field.slice(), &ed.kv_spans, var_hint.make(f, app)),
                .font_family = MONO,
                .font_size = variable_input.SIZE,
                .caret_out = &app.var_complete.caret,
            }),
        });
    }
    return zigui.col(.{ .grow = 1, .basis = 0 }, &.{
        variable_input.view(f, field.slice(), .{
            .height = 32, // match the focused .sm input, so the swap doesn't jump
            .lead = variable_input.EDITOR_LEAD,
            .on_click = zigui.on(CellFocus, focus_cell),
            .ctx = cf,
            .placeholder = placeholder,
            .hint = var_hint.make(f, app),
        }),
    });
}

// A key that is not edited here (a path variable's name, set by the URL): plain mono text in the
// key column, inset like an input's text so the column lines up with editable rows.
fn fixed_key(f: *Frame, row: *const Editors.KvRow, mobile: bool) *Node {
    const t = f.theme;
    std.debug.assert(row.key.len > 0);
    std.debug.assert(row.key.len <= row.key.buf.len);
    const label = zigui.text(row.key.slice(), .{
        .size = if (mobile) 14 else 13,
        .font_family = MONO,
        .color = if (row.enabled) t.foreground else t.muted_foreground,
        .truncate = true,
    });
    // Where an input's text starts, so the key lines up with the editable text beside it.
    const inset: zigui.Spacing = .{ .px = if (mobile) 12 else 10 };
    // On a phone it is the first of two stacked lines; on desktop a table cell beside the value.
    if (mobile) return zigui.row(.{ .height = LINE_H, .cross = .center, .pad = inset }, &.{label});
    return zigui.row(.{
        .grow = 1,
        .basis = 0,
        .min_width = 0,
        .height = 32,
        .cross = .center,
        .pad = inset,
    }, &.{label});
}

fn checkbox(f: *Frame, row: *Editors.KvRow, mobile: bool) *Node {
    const t = f.theme;
    const on = row.enabled;
    const sz: f32 = if (mobile) 21 else 16;
    const fill = t.primary;
    const tick = t.primary_foreground;
    return zigui.row(.{
        .width = sz,
        .height = sz,
        .cross = .center,
        .justify = .center,
        .radius = if (mobile) 6 else 4,
        .border = if (on) null else t.input,
        .border_width = if (mobile) 2 else 1,
        .bg = if (on) fill else null,
        .on_click = zigui.on(Editors.KvRow, Editors.toggle_kv),
        .click_ctx = row,
        .semantics = &.{ .role = .checkbox, .label = named(f, "Enable", row), .flags = .{ .checked = if (on) .on else .off } },
    }, &.{
        if (on) zigui.icon(.check, .{ .size = if (mobile) 13 else 11, .color = tick }) else zigui.col(.{}, &.{}),
    });
}

// A ghost trash button (a row, not zigui.button, so it can carry its own ctx).
// What a screen reader calls a row's control: the verb and the row's key ("Delete userId"),
// or the verb alone on a row not named yet.
fn named(f: *Frame, comptime verb: []const u8, row: *const Editors.KvRow) []const u8 {
    const key = row.key.slice();
    if (key.len == 0) return verb ++ " row";
    return std.fmt.allocPrint(f.arena, verb ++ " {s}", .{key}) catch verb;
}

fn trash(f: *Frame, set: *Editors.KvSet, i: usize) *Node {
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
        .on_click = zigui.on(RowRef, remove_row),
        .click_ctx = r,
        .semantics = &.{ .label = named(f, "Delete", &set.rows[i]) },
    }, &.{zigui.icon(.trash, .{ .size = 14, .color = t.muted_foreground })});
}

fn add_button(f: *Frame, set: *Editors.KvSet, opts: Opts) *Node {
    const t = f.theme;
    const on_click = if (opts.files_only) zigui.on(Editors.KvSet, Editors.add_file_kv) else zigui.on(Editors.KvSet, Editors.add_kv);
    // Mobile: a borderless t.primary "+ Add Param" affordance; desktop: a bordered chip.
    if (opts.mobile) {
        return zigui.row(.{
            .height = 48,
            .cross = .center,
            .gap = .{ .px = 9 },
            .pad = .{ .px = 20 },
            .on_click = on_click,
            .click_ctx = set,
        }, &.{
            zigui.icon(.plus, .{ .size = 18, .color = t.primary }),
            zigui.text(opts.add_label, .{ .size = 14, .weight = .semi_bold, .color = t.primary }),
        });
    }
    return zigui.row(.{ .pad = .{ .px = 12 } }, &.{
        zigui.row(.{
            .height = 32,
            .cross = .center,
            .gap = .{ .px = 6 },
            .pad = .{ .px = 12 },
            .radius = 6,
            .border = t.input,
            .border_width = 1,
            .hover_bg = zigui.mix(t.background, t.muted, 0.5),
            .on_click = on_click,
            .click_ctx = set,
        }, &.{
            zigui.icon(.plus, .{ .size = 13, .color = t.foreground }),
            zigui.text(if (opts.files_only) "Add File" else "Add", .{ .size = 13 }),
        }),
    });
}

fn fixed_cell(width: f32, center: bool, child: *Node) *Node {
    return zigui.row(.{
        .width = width,
        .cross = .center,
        .justify = if (center) .center else .flex_start,
    }, &.{child});
}

fn grow_cell(child: *Node) *Node {
    return zigui.row(.{ .grow = 1, .basis = 0, .cross = .center }, &.{child});
}

// Wrap a row over a 1px bottom border (the grid's row separators).
fn bordered(f: *Frame, r: *Node) *Node {
    return zigui.col(.{}, &.{ r, zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{}) });
}

// Touch layout: one grouped card, each entry a stacked key over value at full width (two
// side-by-side boxes left ~140dp each on a phone), the toggle leading and delete trailing.
fn mobile_view(f: *Frame, app: *App, set: *Editors.KvSet, opts: Opts) *Node {
    const t = f.theme;
    var on: usize = 0;
    for (set.rows[0..set.count]) |*r| { // by pointer: a row is 8 KB
        if (r.enabled) on += 1;
    }
    const tally = if (set.count > 0) std.fmt.allocPrint(f.arena, "{d} of {d} on", .{ on, set.count }) catch "" else "";

    var kids: std.ArrayList(*Node) = .empty;
    for (set.rows[0..set.count], 0..) |*row, i| {
        kids.append(f.arena, mobile_row(f, app, set, row, i, opts)) catch {};
        // A fixed list has no Add row under its last entry, so no line after it either.
        if (!opts.fixed_keys or i + 1 < set.count) kids.append(f.arena, divider(f)) catch {};
    }
    if (!opts.fixed_keys) kids.append(f.arena, mobile_add(f, set, opts)) catch {};
    if (kept_note(f, set)) |note| kids.append(f.arena, note) catch {};

    const card = zigui.col(.{
        .radius = CARD_RADIUS,
        .bg = if (color_maps.is_light(t)) t.card else zigui.mix(t.background, t.foreground, 0.035),
        .border = zigui.mix(t.background, t.foreground, 0.09),
        .border_width = 1,
    }, kids.toOwnedSlice(f.arena) catch &.{});

    const body = zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .cross = .center }, &.{
            zigui.text(opts.title, .{
                .size = TITLE_SIZE,
                .weight = if (is_cupertino) .semi_bold else .medium,
                .color = if (is_cupertino) t.muted_foreground else t.primary,
            }),
            zigui.spacer(),
            zigui.text(tally, .{ .size = TALLY_SIZE, .color = t.muted_foreground }),
        }),
        card,
    });
    return if (opts.scroll) zigui.scroll(&app.kv_scroll, .{ .grow = 1 }, body) else body;
}

const LINE_H: f32 = 24;
// A phone row's leading toggle and trailing delete: a 44dp touch target each.
const SLOT: zigui.Config = .{
    .width = 44,
    .height = 44,
    .shrink = 0,
    .cross = .center,
    .justify = .center,
};

fn mobile_row(f: *Frame, app: *App, set: *Editors.KvSet, row: *Editors.KvRow, i: usize, opts: Opts) *Node {
    const t = f.theme;
    const key_id = KV_BASE + opts.set_index * 100 + @as(u32, @intCast(i)) * 2;
    const key_color = if (!row.enabled) t.muted_foreground else t.foreground;
    const key = if (opts.fixed_keys)
        fixed_key(f, row, true)
    else if (row.key_overflow)
        too_long(f, row.key_len, true)
    else
        line(f, app, &row.key, key_id, opts.key_placeholder, key_color);
    const del = if (opts.fixed_keys) zigui.col(.{}, &.{}) else trash(f, set, i);
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 2 }, .pad = .{ .px = 8 } }, &.{
        zigui.row(SLOT, &.{checkbox(f, row, true)}),
        zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{
            key,
            if (opts.multipart)
                mobile_part(f, app, row, key_id + 1, opts)
            else if (row.value_overflow)
                too_long(f, row.value_len, true)
            else
                line(f, app, &row.value, key_id + 1, opts.value_placeholder, t.muted_foreground),
        }),
        zigui.row(SLOT, &.{del}),
    });
}

// A multipart row's second line: its text value or the file it sends, then the Text/File
// switch at the end, so a part changes what it carries in place.
fn mobile_part(f: *Frame, app: *App, row: *Editors.KvRow, id: u32, opts: Opts) *Node {
    const t = f.theme;
    std.debug.assert(opts.multipart);
    std.debug.assert(id > KV_BASE);
    const value = if (row.file)
        mobile_file(f, app, row)
    else if (row.value_overflow)
        too_long(f, row.value_len, true)
    else
        line(f, app, &row.value, id, opts.value_placeholder, t.muted_foreground);
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{value}),
        zigui.row(.{
            .height = CHIP_H,
            .cross = .center,
            .pad = .{ .px = CHIP_PAD },
            .radius = CHIP_RADIUS,
            .shrink = 0,
            .bg = zigui.mix(t.background, t.muted, 0.6),
            .hover_bg = zigui.mix(t.background, t.muted, 0.9),
            .on_click = zigui.on(Editors.KvRow, Editors.toggle_file),
            .click_ctx = row,
        }, &.{zigui.text(if (row.file) "File" else "Text", .{ .size = CHIP_TEXT, .weight = .medium, .color = t.foreground })}),
    });
}

// The file a part sends, or a prompt to pick one: the system picker opens on tap.
fn mobile_file(f: *Frame, app: *App, row: *Editors.KvRow) *Node {
    const t = f.theme;
    const pick = upload_pick(f, app, row);
    const path = row.value.slice();
    const label = if (path.len > 0) std.fs.path.basename(path) else "Choose File";
    return zigui.row(.{
        .height = LINE_H,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 12 }, // the text lines' inset, so the name sits under the key
        .on_click = if (pick != null) zigui.on(UploadPick, choose_file) else null,
        .click_ctx = pick,
    }, &.{
        zigui.icon(.file_up, .{ .size = 14, .color = t.primary }),
        zigui.text(label, .{ .size = 13, .color = if (path.len > 0) t.foreground else t.primary, .truncate = true }),
    });
}

// Idle: tokens highlighted as plain text; tapped: a boxed field in the same spot, so the
// edit target is obvious without every line wearing a border.
// A key or value too long for its field: said in its place, read-only. It is saved and sent
// whole, as stored, so an edit here could only cut it.
fn too_long(f: *Frame, len: usize, mobile: bool) *Node {
    const text = zigui.text(Editors.too_long_text(f.arena, len), .{ .size = 12, .muted = true, .truncate = true });
    // On a phone the note starts where a field's text does, past its inset.
    if (mobile) return zigui.row(.{ .height = LINE_H, .shrink = 0, .cross = .center }, &.{
        zigui.col(.{ .width = 12, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{text}),
    });
    return zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0, .pad = .{ .px = 8 } }, &.{text});
}

fn line(f: *Frame, app: *App, field: *zigui.TextField, id: u32, placeholder: []const u8, color: zigui.Rgba) *Node {
    const ed = app.editors;
    const cf = f.arena.create(CellFocus) catch return zigui.col(.{}, &.{});
    cf.* = .{ .app = app, .id = id };
    ed.ring_note(id);
    if (ed.focused_input == id) return zigui.col(.{ .height = 32, .shrink = 0 }, &.{zigui.text_input(field, .{
        .keyboard = .plain, // code-like text: no suggestions or corrections
        .id = id,
        .size = .sm,
        .placeholder = placeholder,
        .focused = true,
        .on_focus = zigui.on(CellFocus, focus_cell),
        .ctx = cf,
        .spans = variable_input.token_spans(f, field.slice(), &ed.kv_spans, var_hint.make(f, app)),
        .font_family = MONO,
        .caret_out = &app.var_complete.caret,
    })});
    return variable_input.view(f, field.slice(), .{
        .grow = 0,
        .height = LINE_H,
        .pad = 12, // the input's own text inset, so the text holds still when tapped
        .bare = true,
        .truncate = true,
        .color = color,
        .on_click = zigui.on(CellFocus, focus_cell),
        .ctx = cf,
        .placeholder = placeholder,
        .hint = var_hint.make(f, app),
    });
}

fn mobile_add(f: *Frame, set: *Editors.KvSet, opts: Opts) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = 52,
        .cross = .center,
        .gap = .{ .px = 2 },
        .pad = .{ .px = 6 },
        .on_click = zigui.on(Editors.KvSet, Editors.add_kv),
        .click_ctx = set,
    }, &.{
        zigui.row(.{ .width = 44, .shrink = 0, .justify = .center }, &.{zigui.icon(.plus, .{ .size = 18, .color = t.primary })}),
        zigui.text(opts.add_label, .{ .size = 14, .weight = .semi_bold, .color = t.primary }),
    });
}

fn divider(f: *Frame) *Node {
    return zigui.row(.{ .height = 1, .shrink = 0 }, &.{
        zigui.col(.{ .width = 66, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .height = 1, .bg = zigui.mix(f.theme.background, f.theme.foreground, 0.08) }, &.{}),
    });
}
