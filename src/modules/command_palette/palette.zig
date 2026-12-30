const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const modal = @import("../../core/widget/modal.zig");
const settings_dialog = @import("../settings/dialog.zig");
const tabs = @import("../tabs/tabs.zig");
const switcher = @import("../workspaces/switcher.zig");
const workspace_menu = @import("../workspaces/dropdown.zig");
const overlay = @import("../../core/shell/overlay.zig");
const keymap = @import("../../core/keymap.zig");
const update_ui = @import("../update/ui.zig");
const history_view = @import("../history/history_view.zig");
const runner = @import("../runner/runner.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const fonts = @import("../../core/theme/fonts.zig");
const pins_store = @import("../../store/pins_store.zig");
const State = @import("State.zig");
const search = @import("search.zig");
const url_tail = @import("url_tail.zig");

// The Cmd+K command palette, searching the active workspace or, via the footer scope chip,
// every workspace. The query is app-owned and driven through key_presses (typing, arrows,
// Enter, Esc) so a focused native field can't swallow the arrow keys.

const Item = struct {
    icon: zigui.Icon,
    label: []const u8,
    shortcut: ?keymap.Action = null,
    action: ?*const fn (*App) void = null,
    // A command the add-on offers, run through its palette_select hook.
    addon_id: []const u8 = "",
};

const legacy = @import("../legacy/legacy.zig");
const addon = @import("addon");

// The add-on's own commands (optional hook palette_commands, filling zigui.MenuEntry values).
fn addon_items(f: *Frame, app: *App) []const Item {
    if (comptime !@hasDecl(addon, "palette_commands")) return &.{};
    var entries: std.ArrayList(zigui.MenuEntry) = .empty;
    addon.palette_commands(f, app, &entries);
    const out = f.arena.alloc(Item, entries.items.len) catch return &.{};
    for (entries.items, out) |e, *it| it.* = .{ .icon = e.icon orelse .bolt, .label = e.label, .addon_id = e.id };
    return out;
}

fn fire(app: *App, it: Item) void {
    if (it.action) |act| return act(app);
    if (comptime @hasDecl(addon, "palette_select")) {
        if (it.addon_id.len > 0) _ = addon.palette_select(app, it.addon_id);
    }
}

const legacy_item: Item = .{ .icon = .download, .label = "Migrate from Dover Legacy", .action = legacy.open };

// The fixed commands, then Dover Legacy's only when its data is on this computer.
fn suggested(f: *Frame, app: *App) []const Item {
    if (comptime !legacy.available) return &base_commands;
    if (!app.legacy.present) return &base_commands;
    const out = f.arena.alloc(Item, base_commands.len + 1) catch return &base_commands;
    @memcpy(out[0..base_commands.len], &base_commands);
    out[base_commands.len] = legacy_item;
    return out;
}

const base_commands = [_]Item{
    .{ .icon = .plus, .label = "New request tab", .shortcut = .new_tab, .action = tabs.new_draft },
    .{ .icon = .clock, .label = "History", .action = history_view.open },
    .{ .icon = .folder, .label = "Switch workspace", .shortcut = .switch_workspace, .action = if (is_touch) overlay.open_workspace else workspace_menu.open_keyboard },
    .{ .icon = .folder_plus, .label = "Create workspace", .action = switcher.create },
    .{ .icon = .square_terminal, .label = "Run Collection", .action = runner.open_active },
    .{ .icon = .sun, .label = "Switch theme", .action = App.toggle_theme },
    .{ .icon = .bolt, .label = "Toggle idle polling", .action = App.toggle_idle_poll },
    .{ .icon = .gear, .label = "Open settings", .action = settings_dialog.open },
};

const MAX_RESULTS = 50;

const Group = enum { pinned, results, commands };
const Row = struct {
    group: Group,
    entry: ?*const State.Entry = null,
    cmd: ?Item = null,
    pinned: bool = false,
    match: ?search.Match = null,
};

// The flat, ordered list of selectable rows (pure function of query + index + pins). Drives
// rendering, keyboard nav, and run, so they always agree.
fn build_rows(f: *Frame, app: *App) []Row {
    var qbuf: [128]u8 = undefined;
    const q = search.lower(app.palette.query_slice(), &qbuf);
    var rows: std.ArrayList(Row) = .empty;

    if (q.len == 0) {
        for (app.palette.entries) |*e| if (search.is_pinned(app, e)) {
            rows.append(f.arena, .{ .group = .pinned, .entry = e, .pinned = true }) catch {};
        };
        for (suggested(f, app)) |it| rows.append(f.arena, .{ .group = .commands, .cmd = it }) catch {};
        for (update_items(f, app)) |it| rows.append(f.arena, .{ .group = .commands, .cmd = it }) catch {};
        for (addon_items(f, app)) |it| rows.append(f.arena, .{ .group = .commands, .cmd = it }) catch {};
        return rows.toOwnedSlice(f.arena) catch &.{};
    }

    for (search.rank(f.arena, app, q, MAX_RESULTS)) |h| {
        rows.append(f.arena, .{ .group = .results, .entry = h.e, .match = h.m, .pinned = search.is_pinned(app, h.e) }) catch {};
    }
    for (suggested(f, app)) |it| if (search.matches(it.label, q)) {
        rows.append(f.arena, .{ .group = .commands, .cmd = it }) catch {};
    };
    for (update_items(f, app)) |it| if (search.matches(it.label, q)) {
        rows.append(f.arena, .{ .group = .commands, .cmd = it }) catch {};
    };
    for (addon_items(f, app)) |it| if (search.matches(it.label, q)) {
        rows.append(f.arena, .{ .group = .commands, .cmd = it }) catch {};
    };
    return rows.toOwnedSlice(f.arena) catch &.{};
}

// The update pill's actions as commands, so they can be reached from the keyboard.
fn update_items(f: *Frame, app: *App) []const Item {
    const cmds = update_ui.commands(f, app);
    const out = f.arena.alloc(Item, cmds.len) catch return &.{};
    for (cmds, out) |c, *it| it.* = .{ .icon = c.icon, .label = c.label, .action = c.action };
    return out;
}

const PLACEHOLDER = "Search requests, commands…";

pub fn view(f: *Frame, app: *App) ?*Node {
    // While closed, note where the focused field's caret is, for dismiss() to give back.
    if (!app.palette.open and app.editors.focused_input != 0) {
        app.palette.resume_caret = zigui.text_field_caret();
    }
    if (app.palette.open) handle_keys(f, app) else if (app.shortcut_capture == null) open_shortcut(app);
    if (!app.palette.open) return null;
    const rows = build_rows(f, app);
    if (rows.len == 0) app.palette.selected = 0 else if (app.palette.selected >= rows.len) app.palette.selected = rows.len - 1;
    const tip = url_tip(app, rows);
    const card = modal.centered(f, .{
        .width = 720,
        .height = 460,
        .on_dismiss = zigui.on(App, dismiss),
        .escape = false, // handle_keys reads it
        .ctx = app,
    }, &.{
        input_row(f, app),
        list(f, app, rows),
        footer(f, app),
    });
    const t = tip orelse return card;
    return zigui.layers(&.{ card, zigui.tooltip_overlay(.{ .text = t.url, .trigger = t.rect }) });
}

// The hovered row's whole URL, when its column shows it cut. Read from where last frame drew.
const Tip = struct { url: []const u8, rect: *const [4]f32 };
fn url_tip(app: *App, rows: []const Row) ?Tip {
    if (is_touch) return null;
    if (!zigui.rect_hovered(app.palette.list_rect)) return null;
    for (rows[0..@min(rows.len, State.TIP_ROWS)], 0..) |row, i| {
        const e = row.entry orelse continue;
        const r = &app.palette.url_rects[i];
        if (r[2] <= 0 or !zigui.rect_hovered(r.*)) continue;
        return .{ .url = e.url, .rect = r };
    }
    return null;
}

fn input_row(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const q = app.palette.query_slice();
    const empty = q.len == 0;
    const caret = zigui.col(.{ .width = 2, .height = 18, .bg = t.foreground }, &.{});
    const content = if (empty)
        zigui.text(PLACEHOLDER, .{ .size = 14, .muted = true })
    else if (app.palette.all_selected)
        zigui.row(.{ .bg = zigui.mix(t.popover, t.primary, 0.35), .radius = 2 }, &.{zigui.text(q, .{ .size = 14 })})
    else
        zigui.row(.{ .cross = .center, .gap = .{ .px = 1 } }, &.{ zigui.text(q, .{ .size = 14 }), caret });
    return zigui.col(.{}, &.{
        zigui.row(.{ .height = 48, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 10 } }, &.{
            zigui.icon(.search, .{ .size = 16, .color = t.muted_foreground }),
            content,
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn list(f: *Frame, app: *App, rows: []Row) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    var prev: ?Group = null;
    var qbuf: [128]u8 = undefined;
    const q = search.lower(app.palette.query_slice(), &qbuf);
    const cols = url_cols(f);
    app.palette.url_rects = @splat(@splat(0));
    for (rows, 0..) |row, i| {
        if (prev == null or prev.? != row.group) {
            kids.append(f.arena, heading(f, row.group)) catch {};
            prev = row.group;
        }
        if (row.entry) |e| {
            kids.append(f.arena, request_row(f, app, e, row.match, q, row.pinned, i, cols)) catch {};
        } else if (row.cmd) |it| {
            kids.append(f.arena, command_row(f, app, it, i)) catch {};
        }
    }
    if (rows.len == 0) kids.append(f.arena, zigui.col(.{ .height = 64, .cross = .center, .justify = .center }, &.{
        zigui.text("No matches", .{ .size = 13, .muted = true }),
    })) catch {};
    const body = zigui.col(.{ .pad = .{ .px = 6 }, .gap = .{ .px = 1 } }, kids.toOwnedSlice(f.arena) catch &.{});
    return zigui.col(.{ .grow = 1, .rect_out = &app.palette.list_rect }, &.{
        zigui.scroll(&app.palette.scroll, .{ .grow = 1, .bar = .auto }, body),
    });
}

// How many characters of the mono URL font fit the URL column, less a little for a hit's box.
fn url_cols(f: *Frame) usize {
    const adv = f.text_width("0", .{ .size = 11, .font_family = fonts.mono });
    if (adv <= 0) return 0;
    return @intFromFloat(@floor((URL_W - 6) / adv));
}

fn heading(f: *Frame, g: Group) *Node {
    const t = f.theme;
    const label = switch (g) {
        .pinned => "Pinned",
        .results => "Top results",
        .commands => "Commands",
    };
    const icon: zigui.Icon = switch (g) {
        .pinned => .pin,
        .results => .search,
        .commands => .bolt,
    };
    return zigui.row(.{ .height = 26, .cross = .center, .gap = .{ .px = 6 }, .pad = .{ .px = 8 } }, &.{
        zigui.icon(icon, .{ .size = 12, .color = t.muted_foreground }),
        zigui.text(label, .{ .size = 11, .weight = .medium, .color = t.muted_foreground }),
    });
}

const Open = struct { app: *App, entry: *const State.Entry };
fn on_open(ctx: ?*anyopaque) void {
    const o: *Open = @ptrCast(@alignCast(ctx.?));
    run_entry(o.app, o.entry);
}

const PinClick = struct { app: *App, ws: []const u8, rid: []const u8 };
fn on_pin(ctx: ?*anyopaque) void {
    const p: *PinClick = @ptrCast(@alignCast(ctx.?));
    _ = p.app.pins.toggle(p.ws, p.rid);
    pins_store.save(p.app.sys, &p.app.pins);
}

fn request_row(f: *Frame, app: *App, e: *const State.Entry, match: ?search.Match, q: []const u8, pinned: bool, index: usize, cols: usize) *Node {
    const t = f.theme;
    const sel = index == app.palette.selected;
    const fg = if (sel) t.accent_foreground else t.foreground;
    const o = f.arena.create(Open) catch unreachable;
    o.* = .{ .app = app, .entry = e };
    const pc = f.arena.create(PinClick) catch unreachable;
    pc.* = .{ .app = app, .ws = e.ws, .rid = e.rid };

    const has_ctx = if (match) |m| m.where == .content else false;
    return zigui.row(.{
        .height = if (has_ctx) null else if (e.collection.len > 0) 48 else 40,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 8 },
        .radius = 6,
        .bg = if (sel) t.accent else null,
        .hover_bg = if (sel) null else zigui.mix(t.popover, t.accent, 0.5),
        .on_click = on_open,
        .click_ctx = o,
        .semantics = &.{ .label = row_label(f.arena, e), .flags = .{ .selected = sel } },
    }, request_cells(f.arena, t, e, match, q.len, .{
        .fg = fg,
        .show_ws = app.palette.scope == .all_workspaces,
        .pinned = pinned,
        .pc = pc,
        .url_cols = cols,
        .url_rect = if (index < State.TIP_ROWS) &app.palette.url_rects[index] else null,
    }));
}

// What a screen reader says for a request row: the badge, name, where it sits, and the URL.
fn row_label(a: std.mem.Allocator, e: *const State.Entry) []const u8 {
    const badge = if (e.protocol == .http) e.method.label() else e.protocol.short_label();
    var out: std.ArrayList(u8) = .empty;
    out.print(a, "{s} {s}", .{ badge, e.name }) catch return e.name;
    if (e.collection.len > 0) {
        out.print(a, ", {s}", .{e.collection}) catch {};
        if (e.deep) out.appendSlice(a, " \u{203a} \u{2026}") catch {};
        if (e.folder.len > 0) out.print(a, " \u{203a} {s}", .{e.folder}) catch {};
    }
    if (e.url.len > 0) out.print(a, ", {s}", .{e.url}) catch {};
    return out.items;
}

test "a request row reads its badge, name, place and URL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const e: State.Entry = .{ .rid = "r", .ws = "w", .ws_name = "", .method = .POST, .name = "Inquiry - W", .url = "https://example.com/inquiry/3", .collection = "Bank Gateway", .folder = "Inquiry" };
    try std.testing.expectEqualStrings("POST Inquiry - W, Bank Gateway \u{203a} Inquiry, https://example.com/inquiry/3", row_label(arena.allocator(), &e));
}

// The URL column's width: a long URL truncates in it. A fixed width that never shrinks, not a
// cap: the layout does not hand a clamped cell's leftover space back to the name, and a shrinking
// column would start further right on a row whose name or path runs long.
const URL_W: f32 = 240;

const CellOpts = struct {
    fg: zigui.Rgba,
    show_ws: bool = false,
    pinned: bool = false,
    pc: ?*PinClick = null,
    url_cols: usize, // the URL column's width in characters of its mono font
    url_rect: ?*[4]f32 = null, // where a cut URL is drawn, for its tooltip
};

// A request row's cells: the method, URL column and pin keep their width, and the name, its
// path and the workspace tag share what is left, truncating.
fn request_cells(a: std.mem.Allocator, t: *const zigui.Theme, e: *const State.Entry, match: ?search.Match, qlen: usize, o: CellOpts) []const *Node {
    const fg = o.fg;
    const pinned = o.pinned;
    const name_pos: ?usize = if (match) |m| (if (m.where == .name) m.pos else null) else null;
    const url_pos: ?usize = if (match) |m| (if (m.where == .url) m.pos else null) else null;

    // The badge matches the sidebar/tab: HTTP shows its verb; gRPC/WS/SSE show the protocol label.
    const badge_text = if (e.protocol == .http) e.method.label() else e.protocol.short_label();
    const badge_color = switch (e.protocol) {
        .http => color_maps.method_color(e.method, t),
        .grpc => color_maps.grpc(t),
        .sse, .websocket, .graphql => t.primary,
    };
    const method = zigui.row(.{ .width = 52, .shrink = 0, .cross = .center, .name = "palette-method" }, &.{
        zigui.text(badge_text, .{ .size = 11, .weight = .bold, .color = badge_color }),
    });

    var name_kids: std.ArrayList(*Node) = .empty;
    name_kids.append(a, hl(t, e.name, name_pos, qlen, 13, fg, false, false)) catch {};
    if (e.collection.len > 0) name_kids.append(a, path_line(a, t, e, match, qlen)) catch {};
    if (match) |m| if (m.where == .content) name_kids.append(a, context_line(a, t, m, qlen)) catch {};
    const name_col = zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 }, .name = "palette-name" }, name_kids.toOwnedSlice(a) catch &.{});

    const pin_btn = zigui.row(.{
        .width = 24,
        .shrink = 0,
        .height = 24,
        .radius = 4,
        .cross = .center,
        .justify = .center,
        .hover_bg = zigui.mix(t.popover, t.accent, 0.7),
        .on_click = on_pin,
        .click_ctx = o.pc,
        .semantics = &.{ .label = if (pinned) "Unpin" else "Pin" },
        .name = "palette-pin",
    }, &.{zigui.icon(.pin, .{ .size = 13, .color = if (pinned) t.primary else t.muted_foreground })});

    const url = url_cell(a, t, e.url, url_pos, qlen, o);
    if (!o.show_ws or e.ws_name.len == 0) return a.dupe(*Node, &.{ method, name_col, url, pin_btn }) catch &.{};
    return a.dupe(*Node, &.{ method, name_col, ws_badge(t, e), url, pin_btn }) catch &.{};
}

// The URL cut to its column by url_tail: its head gives way to the path's tail, and a hit stays
// in view. The whole URL is the row's label and, on hover, its tooltip.
fn url_cell(a: std.mem.Allocator, t: *const zigui.Theme, url: []const u8, pos: ?usize, qlen: usize, o: CellOpts) *Node {
    const c = url_tail.cut(url, o.url_cols, pos, qlen);
    std.debug.assert(c.start <= c.end and c.end <= url.len);
    const hit: ?usize = if (pos) |p| (if (p >= c.start and p < c.end) p - c.start else null) else null;
    var kids: std.ArrayList(*Node) = .empty;
    if (c.start > 0) kids.append(a, ellipsis(true)) catch {};
    kids.append(a, hl(t, url[c.start..c.end], hit, qlen, 11, null, true, true)) catch {};
    if (c.end < url.len) kids.append(a, ellipsis(true)) catch {};
    const cut_shown = c.start > 0 or c.end < url.len;
    return zigui.row(.{
        .width = URL_W,
        .shrink = 0,
        .cross = .center,
        .clip = true,
        .rect_out = if (cut_shown) o.url_rect else null,
        .name = "palette-url",
    }, kids.toOwnedSlice(a) catch &.{});
}

// The request's collection and folder, muted under its name. When the line runs short the
// collection gives way first, then the folder; folders between the two show as one ellipsis.
fn path_line(a: std.mem.Allocator, t: *const zigui.Theme, e: *const State.Entry, match: ?search.Match, qlen: usize) *Node {
    std.debug.assert(e.collection.len > 0);
    const col_pos: ?usize = if (match) |m| (if (m.where == .collection) m.pos else null) else null;
    const fld_pos: ?usize = if (match) |m| (if (m.where == .folder) m.pos else null) else null;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(a, zigui.row(.{ .min_width = 0 }, &.{hl(t, e.collection, col_pos, qlen, 11, null, true, false)})) catch {};
    if (e.folder.len > 0) {
        kids.append(a, path_chevron(t)) catch {};
        if (e.deep) {
            kids.append(a, zigui.row(.{ .shrink = 0 }, &.{zigui.text("\u{2026}", .{ .size = 11, .muted = true })})) catch {};
            kids.append(a, path_chevron(t)) catch {};
        }
        kids.append(a, zigui.row(.{ .min_width = 0, .shrink = 0.25 }, &.{hl(t, e.folder, fld_pos, qlen, 11, null, true, false)})) catch {};
    }
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 3 }, .min_width = 0, .clip = true, .name = "palette-path" }, kids.toOwnedSlice(a) catch &.{});
}

fn ellipsis(mono: bool) *Node {
    const fam: []const u8 = if (mono) fonts.mono else "";
    return zigui.row(.{ .shrink = 0 }, &.{zigui.text("\u{2026}", .{ .size = 11, .muted = true, .font_family = fam })});
}

fn path_chevron(t: *const zigui.Theme) *Node {
    return zigui.row(.{ .shrink = 0 }, &.{zigui.icon(.chevron_right, .{ .size = 10, .color = t.muted_foreground })});
}

// Text with the matched span boxed, always one line. `pos` null renders plain. A null color +
// muted defers to the theme's muted foreground. Past the width the text after the match is cut
// first, then the text before it, so the match stays in view.
fn hl(t: *const zigui.Theme, text: []const u8, pos: ?usize, qlen: usize, size: f32, color: ?zigui.Rgba, muted: bool, mono: bool) *Node {
    const fam: []const u8 = if (mono) fonts.mono else "";
    if (pos == null) return zigui.text(text, .{ .size = size, .color = color, .muted = muted, .font_family = fam, .truncate = true });
    const p = pos.?;
    const end = @min(p + qlen, text.len);
    return zigui.row(.{ .cross = .center, .min_width = 0, .clip = true }, &.{
        zigui.row(.{ .cross = .center, .shrink = 0.01, .min_width = 0 }, &.{
            zigui.text(text[0..p], .{ .size = size, .color = color, .muted = muted, .font_family = fam, .truncate = true }),
        }),
        zigui.row(.{ .bg = t.primary, .radius = 3, .pad = .{ .px = 2 }, .shrink = 0 }, &.{
            zigui.text(text[p..end], .{ .size = size, .color = t.primary_foreground, .weight = .semi_bold, .font_family = fam, .truncate = true }),
        }),
        zigui.row(.{ .cross = .center, .min_width = 0 }, &.{
            zigui.text(text[end..], .{ .size = size, .color = color, .muted = muted, .font_family = fam, .truncate = true }),
        }),
    });
}

// The second line under a content hit: a field-name pill (body / header / param) and a snippet
// of the field around the match, so the user sees why the request surfaced.
fn context_line(a: std.mem.Allocator, t: *const zigui.Theme, m: search.Match, qlen: usize) *Node {
    const start = search.char_ceil(m.text, m.pos -| 24);
    const end = search.char_floor(m.text, @min(m.pos + qlen + 48, m.text.len));
    const src = m.text[start..end];
    const clean = a.alloc(u8, src.len) catch return label_pill(t, m.label);
    for (src, 0..) |ch, i| clean[i] = if (ch == '\n' or ch == '\r' or ch == '\t') ' ' else ch;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(a, label_pill(t, m.label)) catch {};
    if (start > 0) kids.append(a, zigui.text("\u{2026}", .{ .size = 11, .muted = true })) catch {};
    kids.append(a, hl(t, clean, m.pos - start, qlen, 11, null, true, false)) catch {};
    if (end < m.text.len) kids.append(a, zigui.text("\u{2026}", .{ .size = 11, .muted = true })) catch {};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 5 } }, kids.toOwnedSlice(a) catch &.{});
}

fn label_pill(t: *const zigui.Theme, label: []const u8) *Node {
    return zigui.row(.{ .bg = zigui.mix(t.background, t.muted, 0.6), .radius = 3, .pad = .{ .px = 4 } }, &.{
        zigui.text(label, .{ .size = 10, .weight = .medium, .color = t.muted_foreground }),
    });
}

// A small workspace tag, only when searching across workspaces (so a hit's origin is clear).
fn ws_badge(t: *const zigui.Theme, e: *const State.Entry) *Node {
    std.debug.assert(e.ws_name.len > 0);
    return zigui.row(.{ .min_width = 0, .bg = zigui.mix(t.background, t.muted, 0.5), .radius = 4, .pad = .{ .px = 4 }, .name = "palette-ws" }, &.{
        zigui.text(e.ws_name, .{ .size = 10, .color = t.muted_foreground, .truncate = true }),
    });
}

fn command_row(f: *Frame, app: *App, it: Item, index: usize) *Node {
    const t = f.theme;
    const sel = index == app.palette.selected;
    const c = f.arena.create(CmdClick) catch unreachable;
    c.* = .{ .app = app, .item = it };
    const fg = if (sel) t.accent_foreground else t.foreground;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.icon(it.icon, .{ .size = 16, .color = if (sel) t.accent_foreground else t.muted_foreground })) catch {};
    kids.append(f.arena, zigui.text(it.label, .{ .size = 13, .color = fg })) catch {};
    if (it.shortcut) |sc| {
        kids.append(f.arena, zigui.spacer()) catch {};
        kids.append(f.arena, zigui.kbd(keymap.chips(app.keymap.get(sc), f.arena))) catch {};
    }
    return zigui.row(.{
        .height = 34,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 8 },
        .radius = 6,
        .bg = if (sel) t.accent else null,
        .hover_bg = if (sel) null else zigui.mix(t.popover, t.accent, 0.5),
        .on_click = on_cmd,
        .click_ctx = c,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

const CmdClick = struct { app: *App, item: Item };
fn on_cmd(ctx: ?*anyopaque) void {
    const c: *CmdClick = @ptrCast(@alignCast(ctx.?));
    close(c.app);
    fire(c.app, c.item);
}

fn footer(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .height = 36, .cross = .center, .gap = .{ .px = 14 }, .pad = .{ .px = 12 }, .bg = zigui.mix(t.background, t.muted, 0.3), .radii = .{ 0, 0, 12, 12 } }, &.{
            hint(f, &.{ glyph(f, .chevron_up), glyph(f, .chevron_down) }, "navigate"),
            hint(f, &.{glyph(f, .corner_down_left)}, "select"),
            hint(f, &.{zigui.text("esc", .{ .size = 10, .weight = .medium, .color = t.muted_foreground })}, "close"),
            zigui.spacer(),
            scope_chip(f, app),
        }),
    });
}

fn scope_chip(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const all = app.palette.scope == .all_workspaces;
    return zigui.row(.{
        .height = 24,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 8 },
        .radius = 6,
        .border = t.border,
        .border_width = 1,
        .hover_bg = zigui.mix(t.background, t.muted, 0.5),
        .on_click = zigui.on(App, toggle_scope),
        .click_ctx = app,
    }, &.{
        zigui.icon(if (all) .database else .folder, .{ .size = 12, .color = t.muted_foreground }),
        zigui.text(if (all) "All Workspaces" else "This Workspace", .{ .size = 11, .weight = .medium, .color = t.foreground }),
    });
}

fn glyph(f: *Frame, ic: zigui.Icon) *Node {
    return zigui.icon(ic, .{ .size = 12, .color = f.theme.muted_foreground });
}

fn hint(f: *Frame, chip_children: []const *Node, label: []const u8) *Node {
    const t = f.theme;
    const chip = zigui.row(.{
        .height = 20,
        .min_width = 20,
        .bg = t.muted,
        .border = t.border,
        .radius = 4,
        .pad = .{ .px = 4 },
        .cross = .center,
        .justify = .center,
        .gap = .{ .px = 1 },
    }, chip_children);
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 6 } }, &.{
        chip,
        zigui.text(label, .{ .size = 11, .muted = true }),
    });
}

// The first open and first search would pay for every font, glyph and node the palette uses in
// one frame (20 ms and more on a cold core). Shortly after launch, throwaway passes lay out its
// text styles, its opening list and a search's list, one a frame, so that cost is paid early.
const WARM_AFTER_S: f64 = 0.25;
const WARM_TEXT = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`" ++
    "abcdefghijklmnopqrstuvwxyz{|}~\u{2026}";

const WarmStyle = struct {
    size: f32,
    weight: zigui.text_system.FontWeight = .normal,
    mono: bool = false,
};
const warm_styles = [_]WarmStyle{
    .{ .size = 14 }, // the query
    .{ .size = 13 }, // request names, commands
    .{ .size = 13, .weight = .semi_bold }, // a name's matched span
    .{ .size = 11 }, // content snippets
    .{ .size = 11, .weight = .semi_bold }, // a snippet's matched span
    .{ .size = 11, .weight = .bold }, // method badges
    .{ .size = 11, .weight = .medium }, // group headings
    .{ .size = 11, .mono = true }, // urls
    .{ .size = 11, .weight = .semi_bold, .mono = true }, // a url's matched span
    .{ .size = 10 }, // workspace tags
    .{ .size = 10, .weight = .medium }, // field pills
};
// The styles, then the opening list, then a search's list.
const warm_stages = warm_styles.len + 2;

pub fn warm(f: *Frame, app: *App) void {
    const stage = app.palette.warm_stage;
    if (stage >= warm_stages or app.palette.open) return;
    if (f.time < WARM_AFTER_S) return;
    // A query left from a close waits for the next open's reset.
    if (app.palette.query_len != 0) return;
    app.palette.warm_stage = stage + 1;
    if (stage < warm_styles.len) {
        const s = warm_styles[stage];
        const fam: []const u8 = if (s.mono) fonts.mono else "";
        const style: zigui.TextOpts = .{ .size = s.size, .weight = s.weight, .font_family = fam };
        zigui.warm(zigui.text(WARM_TEXT, style), .{ .width = 1200, .height = 40 });
    } else if (stage == warm_styles.len) {
        search.rebuild_index(app);
        const view_parts = zigui.col(.{ .width = 720 }, &.{
            input_row(f, app),
            list(f, app, build_rows(f, app)),
            footer(f, app),
        });
        zigui.warm(view_parts, .{ .width = 720, .height = 460 });
    } else {
        // Matched rows split their text and add nodes the opening list does not have.
        app.palette.query[0] = 'e';
        app.palette.query_len = 1;
        defer app.palette.query_len = 0;
        zigui.warm(list(f, app, build_rows(f, app)), .{ .width = 720, .height = 460 });
    }
    if (app.palette.warm_stage < warm_stages) zigui.request_redraw_after(0);
}

pub fn open(app: *App) void {
    app.palette.reset();
    // Read before the next frame drops the body's field focus for the overlay. Its caret is
    // the one view() noted last frame: this may run from a click, between frames, where the
    // field cannot be asked.
    app.palette.resume_input = app.editors.focused_input;
    app.palette.open = true;
    search.rebuild_index(app);
}

fn open_shortcut(app: *App) void {
    for (zigui.key_presses()) |ev| {
        if (app.keymap.match(.palette, ev)) open(app);
    }
}

fn toggle_scope(app: *App) void {
    app.palette.scope = if (app.palette.scope == .all_workspaces) .this_workspace else .all_workspaces;
    app.palette.selected = 0;
    search.rebuild_index(app);
}

fn handle_keys(f: *Frame, app: *App) void {
    for (zigui.key_presses()) |ev| {
        switch (ev.code) {
            .escape => dismiss(app),
            .up => if (app.palette.selected > 0) {
                app.palette.selected -= 1;
            },
            .down => {
                const n = build_rows(f, app).len;
                if (app.palette.selected + 1 < n) app.palette.selected += 1;
            },
            .enter => run(f, app),
            .backspace => {
                app.palette.pop();
                app.palette.selected = 0;
            },
            .char => if (!ev.mods.cmd) {
                app.palette.push(ev.ch);
                app.palette.selected = 0;
            } else switch (ev.ch) {
                'a', 'A' => app.palette.all_selected = app.palette.query_len > 0,
                'c', 'C' => if (app.palette.all_selected) zigui.set_clipboard(app.palette.query_slice()),
                'v', 'V' => {
                    paste(app);
                    app.palette.selected = 0;
                },
                else => {},
            },
            .delete_fwd => if (app.palette.all_selected) {
                app.palette.pop();
                app.palette.selected = 0;
            },
            .left, .right, .home, .end => app.palette.all_selected = false,
            else => {},
        }
    }
}

// The clipboard's text typed into the query, replacing a selected one. A line break
// reads as a space, so a pasted multi-line URL or name still searches as one query.
fn paste(app: *App) void {
    var buf: [4096]u8 = undefined; // the query keeps 128 bytes; the rest survives line folding
    const text = zigui.napi.clipboard.read(&buf);
    app.palette.paste(text);
}

fn run(f: *Frame, app: *App) void {
    const rows = build_rows(f, app);
    if (app.palette.selected >= rows.len) return;
    const row = rows[app.palette.selected];
    if (row.entry) |e| {
        run_entry(app, e);
    } else if (row.cmd) |it| {
        close(app);
        fire(app, it);
    }
}

fn run_entry(app: *App, e: *const State.Entry) void {
    _ = search.open_entry(app, e);
    close(app);
}

// Close without choosing anything (Escape, a press outside): the field that was being
// edited takes the keyboard back. A chosen row or command decides the focus itself. Not on
// a phone or tablet, where focusing a field raises the on-screen keyboard.
fn dismiss(app: *App) void {
    const field = app.palette.resume_input;
    close(app);
    if (field == 0 or is_touch) return;
    // Reached again, a field has its whole text selected and the next key would replace it:
    // ask for the caret where it was instead.
    zigui.text_field_reach_caret(field, app.palette.resume_caret);
    app.editors.focus_input(field);
}

const is_touch = @import("builtin").abi.isAndroid() or @import("builtin").os.tag == .ios;

fn close(app: *App) void {
    app.palette.open = false;
    app.palette.free_index(app.sys.gpa);
}

fn expect_one_line(l: *const zigui.testing.Layout, width: f32, match: []const u8) !void {
    const line = 13 * 1.25; // a 13 pt line in a fontless test layout
    var saw_match = false;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.kind, "text")) continue;
        try std.testing.expect(r.h <= line);
        if (std.mem.eql(u8, r.text, match)) {
            saw_match = true;
            try std.testing.expect(r.w > 0);
            try std.testing.expect(r.x + r.w <= width);
        }
    }
    try std.testing.expect(saw_match);
    try std.testing.expect(l.rects.items[0].h <= line + 4);
}

test "a highlighted name too long for its row stays on one line with the match in view" {
    var l = zigui.testing.Layout.init(std.testing.allocator, 200, 100);
    defer l.deinit();
    l.begin(null);
    const name = "V2 - Inquiry Status Transfer Domestic";
    try l.layout(zigui.row(.{ .cross = .center }, &.{
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{hl(&l.theme, name, 5, 3, 13, null, false, false)}),
    }));
    try expect_one_line(&l, 200, "Inq");

    l.begin(null);
    const late = "Inquiry - Disburse Status Callback Retry";
    try l.layout(zigui.row(.{ .cross = .center }, &.{
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{hl(&l.theme, late, 35, 5, 13, null, false, false)}),
    }));
    try expect_one_line(&l, 200, "Retry");
}

test "a long name and path never shift the method, URL or pin columns" {
    const W: f32 = 600;
    var l = zigui.testing.Layout.init(std.testing.allocator, W, 80);
    defer l.deinit();
    const short: State.Entry = .{ .rid = "r1", .ws = "w", .ws_name = "Main", .method = .GET, .name = "Inquiry", .url = "/inquiry", .collection = "Bank" };
    const long: State.Entry = .{
        .rid = "r2",
        .ws = "w",
        .ws_name = "Payments Platform Integration Sandbox Workspace",
        .method = .POST,
        .name = "V2 - Inquiry Status Transfer Domestic With A Long Tail That Overflows",
        .url = "https://sandbox.partner-bank.example.com/v2/transfers/domestic/inquiry/status?include=all&page=1",
        .collection = "Bank Gateway Integration Partners Collection",
        .folder = "Inquiry And Status Checks For Domestic Transfers",
        .deep = true,
    };
    // A hit in the folder, then one deep in the long URL, whose highlight splits the URL.
    const hits = [_]search.Match{ .{ .where = .folder, .pos = 4 }, .{ .where = .url, .pos = 63 } };
    const entries = [_]*const State.Entry{ &short, &long };
    var method_x: [8]f32 = undefined;
    var pin_x: [8]f32 = undefined;
    var url_x: [8]f32 = undefined;
    for (0..8) |i| {
        const e = entries[i % 2];
        var m = hits[(i / 2) % 2];
        const show_ws = i >= 4;
        m.pos = @min(m.pos, e.url.len - 3);
        l.begin(null);
        const cells = request_cells(l.arena.allocator(), &l.theme, e, m, 3, .{ .fg = l.theme.foreground, .show_ws = show_ws, .url_cols = TEST_COLS });
        try l.layout(zigui.row(.{ .width = W, .height = 48, .cross = .center, .gap = .{ .px = 8 }, .pad = .{ .px = 8 } }, cells));
        method_x[i] = (try l.get("palette-method")).x;
        const pin = try l.get("palette-pin");
        pin_x[i] = pin.x;
        try std.testing.expectEqual(@as(f32, 24), pin.w);
        const url = try l.get("palette-url");
        url_x[i] = url.x;
        try std.testing.expectEqual(URL_W, url.w);
        const path = try l.get("palette-path");
        const name = try l.get("palette-name");
        try std.testing.expect(path.x + path.w <= name.x + name.w + 0.5);
        for (l.rects.items) |r| if (std.mem.startsWith(u8, r.name, "palette-")) {
            try std.testing.expect(r.x >= 0 and r.x + r.w <= W);
        };
    }
    for (method_x[1..], pin_x[1..], url_x[1..]) |mx, px, ux| {
        try std.testing.expectEqual(method_x[0], mx);
        try std.testing.expectApproxEqAbs(url_x[0], ux, 0.01);
        try std.testing.expectApproxEqAbs(pin_x[0], px, 0.01); // shrink math may leave float dust
    }
}

// The URL column in characters of a fontless test layout's mono text.
const TEST_COLS: usize = 36;

test "a variable URL keeps its path tail and its hit in view in a fixed column" {
    const W: f32 = 720;
    var l = zigui.testing.Layout.init(std.testing.allocator, W, 80);
    defer l.deinit();
    const host = "{{HOST}}:{{PORT}}/{{GROUP}}/inquiry/domestic-transfer-callback";
    const easy = "{{EASYLINK_TRUSTPAY_URL}}{{EASYLINK_TRUSTPAY_PORT}}/{{EASYLINK_TRUSTPAY_PATH}}/v1/transfer/inquiry";
    const Case = struct { url: []const u8, hit: []const u8, tail: []const u8 };
    const cases = [_]Case{
        .{ .url = host, .hit = "callback", .tail = "/inquiry/domestic-transfer-callback" },
        .{ .url = host, .hit = "PORT", .tail = "" },
        .{ .url = easy, .hit = "transfer", .tail = "/v1/transfer/inquiry" },
        .{ .url = easy, .hit = "TRUSTPAY_PORT", .tail = "" },
    };
    var url_x: [cases.len]f32 = undefined;
    for (cases, 0..) |c, i| {
        const e: State.Entry = .{
            .rid = "r",
            .ws = "w",
            .ws_name = "",
            .method = .POST,
            .name = "Inquiry - Domestic Transfer Callback With A Long Name",
            .url = c.url,
            .collection = "Bank Gateway",
            .folder = "Inquiry",
        };
        const pos = std.mem.lastIndexOf(u8, c.url, c.hit).?;
        const m: search.Match = .{ .where = .url, .pos = pos };
        l.begin(null);
        const cells = request_cells(l.arena.allocator(), &l.theme, &e, m, c.hit.len, .{ .fg = l.theme.foreground, .url_cols = TEST_COLS });
        try l.layout(zigui.row(.{ .width = W, .height = 48, .cross = .center, .gap = .{ .px = 8 }, .pad = .{ .px = 8 } }, cells));
        const url = try l.get("palette-url");
        url_x[i] = url.x;
        try std.testing.expectEqual(URL_W, url.w);
        var shown: std.ArrayList(u8) = .empty;
        defer shown.deinit(std.testing.allocator);
        var saw_hit = false;
        for (l.rects.items) |r| {
            if (!std.mem.eql(u8, r.kind, "text") or r.x < url.x or r.x >= url.x + url.w) continue;
            try shown.appendSlice(std.testing.allocator, r.text);
            if (std.mem.eql(u8, r.text, c.hit)) {
                saw_hit = true;
                try std.testing.expect(r.w > 0 and r.x + r.w <= url.x + url.w);
            }
        }
        try std.testing.expect(saw_hit);
        if (c.tail.len > 0) {
            try std.testing.expect(std.mem.startsWith(u8, shown.items, "\u{2026}"));
            try std.testing.expect(std.mem.endsWith(u8, shown.items, c.tail));
        }
    }
    for (url_x[1..]) |x| try std.testing.expectApproxEqAbs(url_x[0], x, 0.01);
}
