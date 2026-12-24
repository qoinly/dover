const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const MenuEntry = zigui.MenuEntry;
const App = @import("../../app.zig").App;
const workspace_registry = @import("../../store/workspace_registry.zig");
const ids = @import("../../store/ids.zig");

// The desktop workspace dropdown, built here because the menu kit holds at most 64 rows and
// does not scroll in an overlay.

const CARD_W: f32 = 260;
const ROW_H: f32 = 30;
const SEP_H: f32 = 9;
const PAD: f32 = 4;
const LEAD_W: f32 = 22;
const TEXT_SIZE: f32 = 13;
const TRIGGER_GAP: f32 = 6;
const EDGE: f32 = 8;
const LIST_ROWS: f32 = 10.5; // a half row peeks out, so the list reads as scrollable
const SEARCH_AFTER: usize = 10; // the list scrolls past this many, so it gets a filter
const SEARCH_H: f32 = 34;
const QUERY_MAX = 64;

var list_scroll: zigui.ScrollState = .{};
var query_buf: [QUERY_MAX]u8 = undefined;
var query_len: u32 = 0;

// Leads every action's id: no workspace id holds it (ids.safe), so the two never collide.
pub const ACTION_MARK = "\x00";

pub fn action_of(id: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, id, ACTION_MARK)) return null;
    std.debug.assert(!ids.safe(id));
    return id[ACTION_MARK.len..];
}

const OnSelect = *const fn (*App, []const u8) void;
const Pick = struct { app: *App, id: []const u8, on_select: OnSelect };

pub fn reset() void {
    list_scroll = .{};
    query_len = 0;
    std.debug.assert(list_scroll.y == 0);
}

// `actions` are the rows pinned under the list; a picked row's id goes to `on_select`.
pub fn view(f: *Frame, app: *App, actions: []const MenuEntry, on_select: OnSelect) ?*Node {
    std.debug.assert(app.registry.len <= workspace_registry.MAX);
    std.debug.assert(actions.len > 0);
    const searchable = app.registry.len > SEARCH_AFTER;
    handle_keys(app, searchable);
    if (!app.menu_open()) return null; // Esc closed it this frame
    const t = f.theme;
    const q = if (searchable) query_buf[0..query_len] else "";

    var rows: std.ArrayList(*Node) = .empty;
    for (app.registry.entries[0..app.registry.len]) |*e| {
        if (q.len > 0 and std.ascii.findIgnoreCase(e.name.slice(), q) == null) continue;
        rows.append(f.arena, workspace_row(f, app, e, on_select)) catch {};
    }
    const shown = rows.items.len;
    if (shown == 0) rows.append(f.arena, no_match(t)) catch {};

    var fixed: f32 = PAD * 2 + ROW_H + SEP_H;
    if (searchable) fixed += SEARCH_H;
    var action_rows: std.ArrayList(*Node) = .empty;
    for (actions) |it| {
        fixed += if (it.kind == .separator) SEP_H else ROW_H;
        action_rows.append(f.arena, action_row(f, app, it, on_select)) catch {};
    }

    const trigger = app.workspace_rect;
    const top = trigger[1] + trigger[3] + TRIGGER_GAP;
    const bottom = f.body.origin.y + f.body.size.height - EDGE;
    const room = @max(bottom - top - fixed, ROW_H * 2);
    const content_h = @as(f32, @floatFromInt(@max(shown, 1))) * ROW_H;
    const list_h = @min(content_h, @min(LIST_ROWS * ROW_H, room));
    std.debug.assert(list_h > 0);

    const list = rows.toOwnedSlice(f.arena) catch &.{};
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, header(t)) catch {};
    if (searchable) kids.append(f.arena, search_row(t)) catch {};
    kids.append(f.arena, zigui.col(.{ .height = list_h, .shrink = 0 }, &.{
        zigui.scroll(&list_scroll, .{ .grow = 1, .bar = .auto }, zigui.col(.{}, list)),
    })) catch {};
    kids.append(f.arena, separator(t)) catch {};
    kids.appendSlice(f.arena, action_rows.items) catch {};

    const card = zigui.col(.{
        .width = CARD_W,
        .pad = .{ .px = PAD },
        .bg = t.popover,
        .radius = t.radius,
        .border = t.border,
        .backdrop_mask = true,
        .on_click = absorb,
    }, kids.toOwnedSlice(f.arena) catch &.{});

    const right = f.body.origin.x + f.body.size.width - EDGE;
    const x = @max(EDGE, @min(trigger[0], right - CARD_W));
    return zigui.col(.{ .grow = 1, .on_click = zigui.on(App, App.close_menu) }, &.{
        zigui.col(.{ .height = top, .shrink = 0 }, &.{}),
        zigui.row(.{}, &.{ zigui.col(.{ .width = x, .shrink = 0 }, &.{}), card }),
    });
}

fn workspace_row(
    f: *Frame,
    app: *App,
    e: *const workspace_registry.Entry,
    on_select: OnSelect,
) *Node {
    std.debug.assert(e.id.slice().len > 0);
    const t = f.theme;
    const active = app.registry.active_id.eql(e.id.slice());
    const fg = t.popover_foreground;
    const check: []const *Node = &.{zigui.icon(.check, .{ .size = 13, .color = fg })};
    const name = zigui.text(e.name.slice(), .{
        .size = TEXT_SIZE,
        .color = t.popover_foreground,
        .truncate = true,
    });
    return selectable(f, app, e.id.slice(), on_select, false, &.{
        lead_slot(if (active) check else &.{}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{name}),
    });
}

fn lead_slot(kids: []const *Node) *Node {
    std.debug.assert(kids.len <= 1);
    return zigui.col(.{ .width = LEAD_W, .shrink = 0, .cross = .center, .justify = .center }, kids);
}

fn action_row(f: *Frame, app: *App, it: MenuEntry, on_select: OnSelect) *Node {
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
    }, kids);
    const marked = std.mem.concat(f.arena, u8, &.{ ACTION_MARK, it.id }) catch
        return zigui.row(.{ .height = ROW_H }, kids);
    return selectable(f, app, marked, on_select, it.destructive, kids);
}

fn selectable(
    f: *Frame,
    app: *App,
    id: []const u8,
    on_select: OnSelect,
    destructive: bool,
    kids: []const *Node,
) *Node {
    std.debug.assert(id.len > 0);
    std.debug.assert(kids.len > 0);
    const t = f.theme;
    const p = f.arena.create(Pick) catch return zigui.row(.{ .height = ROW_H }, kids);
    p.* = .{ .app = app, .id = id, .on_select = on_select };
    const tint = if (destructive) t.destructive else t.accent;
    return zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 4 },
        .radius = @max(t.radius - 3, 0),
        .hover_bg = zigui.mix(t.popover, tint, if (destructive) 0.18 else 0.5),
        .on_click = pick,
        .click_ctx = p,
    }, kids);
}

fn pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(p.id.len > 0);
    p.on_select(p.app, p.id);
}

fn header(t: *const zigui.Theme) *Node {
    return zigui.row(.{ .height = ROW_H, .cross = .center, .pad = .{ .px = 4 } }, &.{
        zigui.text("Workspaces", .{
            .size = TEXT_SIZE - 1,
            .weight = .semi_bold,
            .color = t.muted_foreground,
        }),
    });
}

fn separator(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = SEP_H, .shrink = 0, .justify = .center }, &.{
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn search_row(t: *const zigui.Theme) *Node {
    const q = query_buf[0..query_len];
    const caret = zigui.col(.{ .width = 2, .height = 15, .bg = t.foreground }, &.{});
    std.debug.assert(query_len <= QUERY_MAX);
    const typed = zigui.row(.{ .cross = .center, .gap = .{ .px = 1 } }, &.{
        zigui.text(q, .{ .size = TEXT_SIZE }),
        caret,
    });
    const hint = zigui.text("Find a workspace", .{ .size = TEXT_SIZE, .muted = true });
    const content = if (q.len == 0) hint else typed;
    return zigui.row(.{
        .height = SEARCH_H,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 4 },
    }, &.{
        lead_slot(&.{zigui.icon(.search, .{ .size = 14, .color = t.muted_foreground })}),
        content,
    });
}

fn no_match(t: *const zigui.Theme) *Node {
    return zigui.row(.{ .height = ROW_H, .cross = .center, .pad = .{ .px = 4 } }, &.{
        zigui.col(.{ .width = LEAD_W, .shrink = 0 }, &.{}),
        zigui.text("No workspace matches", .{ .size = TEXT_SIZE, .color = t.muted_foreground }),
    });
}

// Esc closes; once the list scrolls, typing filters it. Cmd combos stay with the app shortcuts.
fn handle_keys(app: *App, searchable: bool) void {
    std.debug.assert(app.menu == .workspace);
    std.debug.assert(query_len <= QUERY_MAX);
    for (zigui.key_presses()) |ev| {
        switch (ev.code) {
            .escape => return app.close_menu(),
            .backspace => if (searchable) pop(),
            .char => if (searchable and !ev.mods.cmd) push(ev.ch),
            else => {},
        }
    }
}

fn push(ch: u21) void {
    std.debug.assert(query_len <= QUERY_MAX);
    var buf: [4]u8 = undefined;
    const n: u32 = std.unicode.utf8Encode(ch, &buf) catch return;
    if (query_len + n > QUERY_MAX) return;
    @memcpy(query_buf[query_len..][0..n], buf[0..n]);
    query_len += n;
    list_scroll = .{}; // a narrowed list starts from its top
    std.debug.assert(query_len <= QUERY_MAX);
}

fn pop() void {
    std.debug.assert(query_len <= QUERY_MAX);
    if (query_len == 0) return;
    var i = query_len - 1;
    while (i > 0 and (query_buf[i] & 0xC0) == 0x80) i -= 1;
    query_len = i;
    list_scroll = .{};
    std.debug.assert(query_len < QUERY_MAX);
}

// A click on the card must not fall through to the backdrop's dismiss.
fn absorb(_: ?*anyopaque) void {}
