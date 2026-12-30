const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const MenuEntry = zigui.MenuEntry;
const App = @import("../../app.zig").App;
const workspace_registry = @import("../../store/workspace_registry.zig");
const ids = @import("../../store/ids.zig");
const keymap = @import("../../core/keymap.zig");
const switcher = @import("switcher.zig");
const field_focus = @import("../../core/widget/field_focus.zig");

// The desktop workspace menu: the list to switch from, with a filter, and a second page for what
// is done to the open workspace, so removing it never sits beside the names to switch to. Arrows,
// Enter and typing work it without a mouse. Built here because the menu kit holds at most 64 rows
// and does not scroll in an overlay.

const CARD_W: f32 = 280;
const ROW_H: f32 = 30;
const SEP_H: f32 = 9;
const PAD: f32 = 4;
const LEAD_W: f32 = 22;
const TEXT_SIZE: f32 = 13;
const TRIGGER_GAP: f32 = 6;
const EDGE: f32 = 8;
const LIST_ROWS: f32 = 10.5; // a half row peeks out, so the list reads as scrollable
const SEARCH_H: f32 = 34;
const QUERY_MAX = 64;

const Page = enum { list, manage };

var page: Page = .list;
var selected: usize = 0; // among the rows of `pick_rows`
var list_scroll: zigui.ScrollState = .{};
var query_buf: [QUERY_MAX]u8 = undefined;
var query_len: u32 = 0;
// The field that had the keyboard: leaving without a choice gives it back.
var resume_field: field_focus.Held = .{};
// The key that opened the menu is still among this frame's presses: they are not for its rows.
var fresh = false;

// Leads every action's id: no workspace id holds it (ids.safe), so the two never collide.
pub const ACTION_MARK = "\x00";

pub fn action_of(id: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, id, ACTION_MARK)) return null;
    std.debug.assert(!ids.safe(id));
    return id[ACTION_MARK.len..];
}

const OnSelect = *const fn (*App, []const u8) void;

// `add` sits under the list; `manage` fills the second page.
pub const Actions = struct { add: []const MenuEntry, manage: []const MenuEntry };

// What a row does, by keyboard or by a press.
const Row = union(enum) {
    workspace: *const workspace_registry.Entry,
    action: MenuEntry,
    manage, // to the second page
    back,
};

const Pick = struct { app: *App, row: Row, on_select: OnSelect };

// Opened by a press on the title bar: the open workspace is the selected row.
pub fn reset() void {
    page = .list;
    list_scroll = .{};
    query_len = 0;
    selected = 0;
    resume_field = .{};
    fresh = false;
    std.debug.assert(list_scroll.y == 0);
}

pub fn select_active(app: *App) void {
    resume_field = field_focus.held(app);
    select_id(app, app.registry.active_id.slice());
}

fn select_id(app: *App, id: []const u8) void {
    std.debug.assert(query_len == 0);
    selected = app.registry.find(id) orelse 0;
    show_selected(app.registry.len);
}

// Opens the menu when its shortcut was pressed, with the workspace open before this one selected,
// so the shortcut and Enter go back and forth between two.
pub fn shortcut(app: *App) void {
    std.debug.assert(app.menu == .none);
    if (app.crud.inline_open or app.shortcut_capture != null) return;
    for (zigui.key_presses()) |ev| {
        if (!app.keymap.match(.switch_workspace, ev)) continue;
        return open_keyboard(app);
    }
}

// The palette has had the keyboard: the field to give it back to is the one it took it from.
pub fn open_from_palette(app: *App) void {
    open_keyboard(app);
    resume_field = app.palette.resume_field;
}

pub fn open_keyboard(app: *App) void {
    const field = field_focus.held(app);
    reset();
    app.menu = .workspace;
    app.menu_state.reset();
    resume_field = field;
    fresh = true;
    select_id(app, switcher.previous(app) orelse app.registry.active_id.slice());
}

// The rows Enter and the arrows reach, top to bottom. A filter leaves the workspaces alone: Enter
// on a name nobody has must not create one.
fn pick_rows(app: *App, acts: Actions, out: []Row) []Row {
    std.debug.assert(out.len >= ROWS_MAX);
    var n: usize = 0;
    if (page == .manage) {
        out[0] = .back;
        n = 1;
        for (acts.manage) |it| if (it.kind == .item and !it.disabled and n < out.len) {
            out[n] = .{ .action = it };
            n += 1;
        };
        return out[0..n];
    }
    const q = query_buf[0..query_len];
    for (app.registry.entries[0..app.registry.len]) |*e| {
        if (q.len > 0 and std.ascii.findIgnoreCase(e.name.slice(), q) == null) continue;
        out[n] = .{ .workspace = e };
        n += 1;
    }
    if (q.len > 0) return out[0..n];
    for (acts.add) |it| if (n + 1 < out.len) {
        out[n] = .{ .action = it };
        n += 1;
    };
    out[n] = .manage;
    return out[0 .. n + 1];
}

const ROWS_MAX = workspace_registry.MAX + 16;

pub fn view(f: *Frame, app: *App, acts: Actions, on_select: OnSelect) ?*Node {
    std.debug.assert(app.registry.len <= workspace_registry.MAX);
    std.debug.assert(acts.add.len > 0 and acts.manage.len > 0);
    if (!fresh) handle_keys(app, acts, on_select);
    fresh = false;
    if (app.menu != .workspace) return null; // a key closed it or chose a row
    var buf: [ROWS_MAX]Row = undefined;
    const rows = pick_rows(app, acts, &buf);
    if (selected >= rows.len) selected = rows.len -| 1;

    const trigger = app.workspace_rect;
    const top = trigger[1] + trigger[3] + TRIGGER_GAP;
    const bottom = f.body.origin.y + f.body.size.height - EDGE;
    const kids = switch (page) {
        .list => list_page(f, app, acts, rows, on_select, bottom - top),
        .manage => manage_page(f, app, acts, on_select),
    };
    const t = f.theme;
    const card = zigui.col(.{
        .width = CARD_W,
        .pad = .{ .px = PAD },
        .bg = t.popover,
        .radius = t.radius,
        .border = t.border,
        .backdrop_mask = true,
        .on_click = absorb,
        .name = "workspace_menu",
    }, kids);

    const right = f.body.origin.x + f.body.size.width - EDGE;
    const x = @max(EDGE, @min(trigger[0], right - CARD_W));
    return zigui.col(.{ .grow = 1, .on_click = zigui.on(App, dismiss), .click_ctx = app }, &.{
        zigui.col(.{ .height = top, .shrink = 0 }, &.{}),
        zigui.row(.{}, &.{ zigui.col(.{ .width = x, .shrink = 0 }, &.{}), card }),
    });
}

fn list_page(f: *Frame, app: *App, acts: Actions, rows: []const Row, on_select: OnSelect, space: f32) []const *Node {
    const t = f.theme;
    var list: std.ArrayList(*Node) = .empty;
    for (rows, 0..) |r, i| {
        if (r != .workspace) break;
        list.append(f.arena, workspace_row(f, app, r.workspace, on_select, i == selected)) catch {};
    }
    const shown = list.items.len;
    if (shown == 0) list.append(f.arena, no_match(t)) catch {};

    const fixed: f32 = PAD * 2 + SEARCH_H + SEP_H * 3 + ROW_H * @as(f32, @floatFromInt(acts.add.len + 1));
    const room = @max(space - fixed, ROW_H * 2);
    const content_h = @as(f32, @floatFromInt(@max(shown, 1))) * ROW_H;
    const list_h = @min(content_h, @min(LIST_ROWS * ROW_H, room));
    std.debug.assert(list_h > 0);
    if (list_scroll.viewport_h <= 0) {
        list_scroll.viewport_h = list_h;
        show_selected(shown);
    }

    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, search_row(f, app)) catch {};
    kids.append(f.arena, separator(t)) catch {};
    kids.append(f.arena, zigui.col(.{ .height = list_h, .shrink = 0 }, &.{
        zigui.scroll(&list_scroll, .{ .grow = 1, .bar = .auto }, zigui.col(.{}, list.items)),
    })) catch {};
    kids.append(f.arena, separator(t)) catch {};
    const picks = query_len == 0; // while filtering, Enter and the arrows stay in the list
    for (acts.add, shown..) |it, i| {
        kids.append(f.arena, action_row(f, app, it, on_select, picks and i == selected)) catch {};
    }
    kids.append(f.arena, separator(t)) catch {};
    kids.append(f.arena, manage_row(f, app, on_select, picks and shown + acts.add.len == selected)) catch {};
    return kids.items;
}

fn manage_page(f: *Frame, app: *App, acts: Actions, on_select: OnSelect) []const *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, selectable(f, app, .back, on_select, .{
        .selected = selected == 0,
        .label = "Back to the workspaces",
    }, &.{
        lead_slot(&.{zigui.icon(.chevron_left, .{ .size = 13, .color = t.muted_foreground })}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(app.workspace_name, .{ .size = TEXT_SIZE, .weight = .semi_bold, .color = t.popover_foreground, .truncate = true }),
        }),
    })) catch {};
    kids.append(f.arena, separator(t)) catch {};
    var i: usize = 1;
    for (acts.manage) |it| {
        const reachable = it.kind == .item and !it.disabled;
        kids.append(f.arena, action_row(f, app, it, on_select, reachable and i == selected)) catch {};
        if (reachable) i += 1;
    }
    return kids.items;
}

fn manage_row(f: *Frame, app: *App, on_select: OnSelect, sel: bool) *Node {
    const t = f.theme;
    const label = std.fmt.allocPrint(f.arena, "Manage {s}", .{app.workspace_name}) catch "Manage Workspace";
    return selectable(f, app, .manage, on_select, .{ .selected = sel, .label = label }, &.{
        lead_slot(&.{zigui.icon(.folder, .{ .size = 14, .color = t.popover_foreground })}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(label, .{ .size = TEXT_SIZE, .color = t.popover_foreground, .truncate = true }),
        }),
        zigui.icon(.chevron_right, .{ .size = 12, .color = t.muted_foreground }),
    });
}

fn workspace_row(
    f: *Frame,
    app: *App,
    e: *const workspace_registry.Entry,
    on_select: OnSelect,
    sel: bool,
) *Node {
    std.debug.assert(e.id.slice().len > 0);
    const fg = f.theme.popover_foreground;
    const active = app.registry.active_id.eql(e.id.slice());
    const check: []const *Node = &.{zigui.icon(.check, .{ .size = 13, .color = fg })};
    const name = zigui.text(e.name.slice(), .{ .size = TEXT_SIZE, .color = fg, .truncate = true });
    return selectable(f, app, .{ .workspace = e }, on_select, .{
        .selected = sel,
        .label = if (e.name.slice().len > 0) e.name.slice() else e.id.slice(),
    }, &.{
        lead_slot(if (active) check else &.{}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{name}),
    });
}

fn lead_slot(kids: []const *Node) *Node {
    std.debug.assert(kids.len <= 1);
    return zigui.col(.{ .width = LEAD_W, .shrink = 0, .cross = .center, .justify = .center }, kids);
}

fn action_row(f: *Frame, app: *App, it: MenuEntry, on_select: OnSelect, sel: bool) *Node {
    const t = f.theme;
    std.debug.assert(it.kind != .label and it.kind != .submenu);
    if (it.kind == .separator) return separator(t);
    std.debug.assert(it.id.len > 0);
    var fg = if (it.destructive) t.destructive else t.popover_foreground;
    if (it.disabled) fg.a *= 0.45;
    const glyph = zigui.icon(it.icon orelse .plus, .{ .size = 14, .color = fg });
    const ico: []const *Node = if (it.icon != null) &.{glyph} else &.{};
    const kids: []const *Node = &.{
        lead_slot(ico),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(it.label, .{ .size = TEXT_SIZE, .color = fg, .truncate = true }),
        }),
    };
    if (it.disabled) return zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 4 },
        .semantics = &.{ .label = it.label, .flags = .{ .disabled = true } },
    }, kids);
    return selectable(f, app, .{ .action = it }, on_select, .{
        .selected = sel,
        .destructive = it.destructive,
        .label = it.label,
    }, kids);
}

const Look = struct { selected: bool, destructive: bool = false, label: []const u8 };

fn selectable(
    f: *Frame,
    app: *App,
    row: Row,
    on_select: OnSelect,
    look: Look,
    kids: []const *Node,
) *Node {
    std.debug.assert(look.label.len > 0);
    std.debug.assert(kids.len > 0);
    const t = f.theme;
    const p = f.arena.create(Pick) catch return zigui.row(.{ .height = ROW_H }, kids);
    p.* = .{ .app = app, .row = row, .on_select = on_select };
    const tint = if (look.destructive) t.destructive else t.accent;
    const chosen = if (look.destructive) zigui.mix(t.popover, tint, 0.26) else t.accent;
    return zigui.row(.{
        .height = ROW_H,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 4 },
        .radius = @max(t.radius - 3, 0),
        .bg = if (look.selected) chosen else null,
        .hover_bg = if (look.selected) null else zigui.mix(t.popover, tint, if (look.destructive) 0.18 else 0.5),
        .on_click = pick,
        .click_ctx = p,
        .semantics = &.{ .label = look.label, .flags = .{ .selected = look.selected } },
    }, kids);
}

fn pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx orelse return));
    if (p.app.menu != .workspace) return; // a double click: the first press closed the menu
    activate(p.app, p.row, p.on_select);
}

fn activate(app: *App, row: Row, on_select: OnSelect) void {
    std.debug.assert(app.menu == .workspace);
    switch (row) {
        .workspace => |e| {
            // Its own copy: opening one may move the entries.
            var buf: [ids.SAFE_MAX]u8 = undefined;
            const id = e.id.slice();
            @memcpy(buf[0..id.len], id);
            on_select(app, buf[0..id.len]);
        },
        .action => |it| {
            var buf: [ACTION_MARK.len + 64]u8 = undefined;
            const marked = std.fmt.bufPrint(&buf, ACTION_MARK ++ "{s}", .{it.id}) catch return;
            on_select(app, marked);
        },
        .manage => turn_to(.manage),
        .back => turn_to(.list),
    }
}

// Page two opens on its first action, not on Back; the list comes back with Manage selected.
fn turn_to(to: Page) void {
    page = to;
    query_len = 0;
    selected = if (to == .manage) 1 else ROWS_MAX; // the view brings it to the last row
    list_scroll = .{};
}

fn separator(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = SEP_H, .shrink = 0, .justify = .center }, &.{
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn search_row(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const q = query_buf[0..query_len];
    std.debug.assert(query_len <= QUERY_MAX);
    const caret = zigui.col(.{ .width = 2, .height = 15, .shrink = 0, .bg = t.foreground }, &.{});
    const typed: []const *Node = &.{ zigui.text(q, .{ .size = TEXT_SIZE, .truncate = true }), caret };
    const hint: []const *Node = &.{ caret, zigui.text("Find a workspace", .{ .size = TEXT_SIZE, .muted = true }) };
    return zigui.row(.{
        .height = SEARCH_H,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 4 },
        .semantics = &.{ .label = "Find a workspace", .value = q },
    }, &.{
        lead_slot(&.{zigui.icon(.search, .{ .size = 14, .color = t.muted_foreground })}),
        zigui.row(.{ .grow = 1, .min_width = 0, .cross = .center, .gap = .{ .px = 1 } }, if (q.len == 0) hint else typed),
        zigui.kbd(keymap.chips(app.keymap.get(.switch_workspace), f.arena)),
    });
}

fn no_match(t: *const zigui.Theme) *Node {
    return zigui.row(.{ .height = ROW_H, .cross = .center, .gap = .{ .px = 4 }, .pad = .{ .px = 4 } }, &.{
        zigui.col(.{ .width = LEAD_W, .shrink = 0 }, &.{}),
        zigui.text("No workspace matches", .{ .size = TEXT_SIZE, .color = t.muted_foreground }),
    });
}

// Without choosing anything (Escape, a press outside).
fn dismiss(app: *App) void {
    app.close_menu();
    field_focus.give_back(app, resume_field);
    resume_field = .{};
}

fn handle_keys(app: *App, acts: Actions, on_select: OnSelect) void {
    std.debug.assert(app.menu == .workspace);
    std.debug.assert(query_len <= QUERY_MAX);
    var buf: [ROWS_MAX]Row = undefined;
    for (zigui.key_presses()) |ev| {
        if (app.menu != .workspace) return;
        const rows = pick_rows(app, acts, &buf);
        if (selected >= rows.len) selected = rows.len -| 1;
        if (app.keymap.match(.switch_workspace, ev)) {
            next_workspace(count_workspaces(rows));
            continue;
        }
        switch (ev.code) {
            .escape => if (page == .manage) turn_to(.list) else return leave(app),
            .left => if (page == .manage) turn_to(.list),
            .right => if (selected < rows.len and rows[selected] == .manage) turn_to(.manage),
            .up, .down => {
                if (ev.code == .up) selected -|= 1 else if (selected + 1 < rows.len) selected += 1;
                if (page == .list) show_selected(count_workspaces(rows));
            },
            .enter => if (selected < rows.len) {
                activate(app, rows[selected], on_select);
                app.escape_spent = true; // nor may what it opened take this Enter
                zigui.request_redraw_after(0); // that is drawn by the next frame
            },
            .backspace => if (page == .list) pop(),
            .char => if (page == .list and !ev.mods.cmd and !ev.mods.ctrl) push(ev.ch),
            else => {},
        }
    }
}

// The shortcut again: on to the next workspace, round to the first after the last.
fn next_workspace(n: usize) void {
    if (page == .manage) turn_to(.list);
    if (n == 0) return;
    selected = if (selected + 1 < n) selected + 1 else 0;
    show_selected(n);
}

fn leave(app: *App) void {
    dismiss(app);
    app.escape_spent = true; // the body is built after this: its shortcuts skip the key
}

fn count_workspaces(rows: []const Row) usize {
    var n: usize = 0;
    while (n < rows.len and rows[n] == .workspace) n += 1;
    return n;
}

// Scrolls the list just far enough for the selected row, `n` workspaces long.
fn show_selected(n: usize) void {
    const view_h = list_scroll.viewport_h;
    if (selected >= n or view_h <= 0) return; // the list's first build has its height, and asks again
    const y = @as(f32, @floatFromInt(selected)) * ROW_H;
    list_scroll.vel = 0;
    list_scroll.y = std.math.clamp(list_scroll.y, @max(0, y + ROW_H - view_h), y);
}

fn push(ch: u21) void {
    std.debug.assert(query_len <= QUERY_MAX);
    var buf: [4]u8 = undefined;
    const n: u32 = std.unicode.utf8Encode(ch, &buf) catch return;
    if (query_len + n > QUERY_MAX) return;
    @memcpy(query_buf[query_len..][0..n], buf[0..n]);
    query_len += n;
    selected = 0;
    list_scroll = .{}; // a narrowed list starts from its top
    std.debug.assert(query_len <= QUERY_MAX);
}

fn pop() void {
    std.debug.assert(query_len <= QUERY_MAX);
    if (query_len == 0) return;
    var i = query_len - 1;
    while (i > 0 and (query_buf[i] & 0xC0) == 0x80) i -= 1;
    query_len = i;
    selected = 0;
    list_scroll = .{};
    std.debug.assert(query_len < QUERY_MAX);
}

// A click on the card must not fall through to the backdrop's dismiss.
fn absorb(_: ?*anyopaque) void {}

const test_acts: Actions = .{
    .add = &.{.{ .kind = .item, .id = "new", .label = "New" }},
    .manage = &.{
        .{ .kind = .item, .id = "rename", .label = "Rename" },
        .{ .kind = .separator },
        .{ .kind = .item, .id = "remove", .label = "Remove", .disabled = true },
    },
};

test "a filter leaves only workspaces to Enter, and the only workspace can't be removed" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    var reg: workspace_registry.Registry = .{};
    app.registry = &reg;
    reg.add("ws_a", "Payments", "/tmp/a");
    reg.add("ws_b", "Shipping", "/tmp/b");
    defer reset();
    reset();
    var buf: [ROWS_MAX]Row = undefined;
    const all = pick_rows(app, test_acts, &buf);
    try std.testing.expectEqual(@as(usize, 4), all.len);
    try std.testing.expect(all[2] == .action and all[3] == .manage);

    for ("SHIP") |c| push(c);
    const hit = pick_rows(app, test_acts, &buf);
    try std.testing.expectEqual(@as(usize, 1), hit.len);
    try std.testing.expectEqualStrings("ws_b", hit[0].workspace.id.slice());
    push('x');
    try std.testing.expectEqual(@as(usize, 0), pick_rows(app, test_acts, &buf).len);

    turn_to(.manage);
    const rows = pick_rows(app, test_acts, &buf);
    try std.testing.expectEqual(@as(usize, 2), rows.len); // Back and Rename
    try std.testing.expectEqualStrings("rename", rows[selected].action.id);
}

test "the shortcut pressed again walks the workspaces and comes round" {
    defer reset();
    reset();
    next_workspace(3);
    next_workspace(3);
    try std.testing.expectEqual(@as(usize, 2), selected);
    next_workspace(3);
    try std.testing.expectEqual(@as(usize, 0), selected);
    turn_to(.manage);
    next_workspace(3);
    try std.testing.expect(page == .list and selected == 0);
    next_workspace(0);
    try std.testing.expectEqual(@as(usize, 0), selected);
}

test "the list scrolls just far enough for the selected row" {
    defer reset();
    reset();
    list_scroll.viewport_h = ROW_H * 3;
    selected = 5;
    show_selected(10);
    try std.testing.expectEqual(ROW_H * 3, list_scroll.y);
    selected = 4;
    show_selected(10);
    try std.testing.expectEqual(ROW_H * 3, list_scroll.y); // already in view
    selected = 1;
    show_selected(10);
    try std.testing.expectEqual(ROW_H, list_scroll.y);
    selected = 12; // a row under the list
    show_selected(10);
    try std.testing.expectEqual(ROW_H, list_scroll.y);
}
