// The workspace switcher on a touch screen: an avatar button (the workspace's initials on its
// own colour) opens a sheet with the current workspace on top, the others in a list of their
// own that scrolls (with a search field once there are many), and the create, import and export
// actions pinned underneath, so they stay in reach however long the list grows.
const std = @import("std");
const zigui = @import("zigui");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const color_maps = @import("../core/theme/color_maps.zig");
const overlay = @import("../core/shell/overlay.zig");
const switcher = @import("../modules/workspaces/switcher.zig");
const crud = @import("../modules/collections/crud.zig");
const import_dialog = @import("../modules/collections/import_dialog.zig");
const export_dialog = @import("../modules/collections/export/dialog.zig");
const removal = @import("../modules/workspaces/removal.zig");
const haptic = @import("haptic.zig");
const platform = @import("platform.zig");

const ROW_H: f32 = 56;
const ACTION_H: f32 = 52;
const LIST_MAX_ROWS: f32 = 5.5; // a half row peeks out, so the list reads as scrollable
// The search field comes up as soon as the list scrolls: past the rows it shows whole.
const SEARCH_AFTER: usize = @intFromFloat(@floor(LIST_MAX_ROWS));
const SEARCH_ID: u32 = 7300;

var search: zigui.TextField = .{};
// The sheet is an overlay, and the app clears the body's field focus while one is open, so the
// search field keeps its own.
var search_focused = false;
var list_scroll: zigui.ScrollState = .{};

const hues = [_]color_maps.Hue{ .blue, .green, .peach, .mauve, .sky, .red };

// A workspace's colour, stable for its id.
fn hue_of(t: *const zigui.Theme, id: []const u8) zigui.Rgba {
    var h: u32 = 2166136261;
    for (id) |c| h = (h ^ c) *% 16777619;
    return color_maps.hue(t, hues[h % hues.len]);
}

// Up to two initials: the first letters of the first two words.
fn initials(f: *Frame, name: []const u8) []const u8 {
    var out: [2]u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, name, ' ');
    while (it.next()) |word| {
        if (n == out.len) break;
        out[n] = std.ascii.toUpper(word[0]);
        n += 1;
    }
    if (n == 0) return "?";
    return f.arena.dupe(u8, out[0..n]) catch "?";
}

pub fn avatar(f: *Frame, id: []const u8, name: []const u8, size: f32) *Node {
    return shaped_avatar(f, id, name, size, size * 0.28);
}

fn shaped_avatar(f: *Frame, id: []const u8, name: []const u8, size: f32, radius: f32) *Node {
    const t = f.theme;
    const c = hue_of(t, id);
    return zigui.col(.{
        .width = size,
        .height = size,
        .shrink = 0,
        .radius = radius,
        .bg = zigui.mix(t.background, c, 0.22),
        .cross = .center,
        .justify = .center,
        // The initials repeat the name beside them: decoration to a screen reader.
        .semantics = &.{ .hidden = true },
    }, &.{zigui.text(initials(f, name), .{ .size = size * 0.4, .weight = .semi_bold, .color = c, .ink_center = true })});
}

fn active_entry(app: *App) ?*const @TypeOf(app.registry.entries[0]) {
    const i = app.registry.find(app.registry.active_id.slice()) orelse return null;
    return &app.registry.entries[i];
}

// The phone app-bar control: a 32dp avatar in a 48dp tap target.
pub fn button(f: *Frame, app: *App) *Node {
    return sized_button(f, app, 48, 32);
}

// The bar's control: a 44pt round avatar on iOS, the size and shape of the native glass
// buttons; Android's 32dp avatar in a 48dp touch box.
pub const bar_button = if (platform.is_cupertino) nav_button else button;
pub const NAV_BUTTON: f32 = 44; // the iOS avatar: as big as the bar's glass buttons

fn nav_button(f: *Frame, app: *App) *Node {
    const e = active_entry(app) orelse return zigui.col(.{}, &.{});
    return zigui.col(.{
        .shrink = 0,
        .on_click = zigui.on(App, open),
        .click_ctx = app,
        .semantics = &.{ .label = "Workspace", .value = e.name.slice() },
    }, &.{shaped_avatar(f, e.id.slice(), e.name.slice(), NAV_BUTTON, NAV_BUTTON / 2)});
}

// The pane-bar control: matches the 34dp icon buttons beside it.
pub fn pane_button(f: *Frame, app: *App) *Node {
    return sized_button(f, app, 34, 28);
}

fn sized_button(f: *Frame, app: *App, box: f32, size: f32) *Node {
    const e = active_entry(app) orelse return zigui.col(.{}, &.{});
    return zigui.col(.{
        .width = box,
        .height = box,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .on_click = zigui.on(App, open),
        .click_ctx = app,
        .semantics = &.{ .label = "Workspace", .value = e.name.slice() },
    }, &.{avatar(f, e.id.slice(), e.name.slice(), size)});
}

pub fn open(app: *App) void {
    search.len = 0;
    search_focused = false;
    list_scroll = .{};
    overlay.open_workspace(app); // resets the sheet

}

const Pick = struct { app: *App, id: []const u8 };
// A pick lands once the sheet has gone (overlay.finish_sheet runs it).
fn pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    haptic.select();
    overlay.pending = .{ .workspace = p.id };
    zigui.adaptive.sheet_dismiss(&overlay.sheet_state);
}

fn later(comptime fun: fn (*App) void) fn (*App) void {
    return struct {
        fn run(app: *App) void {
            _ = app;
            overlay.pending = .{ .call = fun };
            zigui.adaptive.sheet_dismiss(&overlay.sheet_state);
        }
    }.run;
}

fn rename_now(app: *App) void {
    crud.rename_workspace(app);
}
fn remove_now(app: *App) void {
    removal.ask(app, app.registry.active_id.slice());
}
const do_rename = later(rename_now);
const do_remove = later(remove_now);
const do_create = later(switcher.create);
const do_import = later(import_dialog.open);
const do_export = later(export_dialog.open_workspace);
fn focus_search(app: *App) void {
    _ = app;
    search_focused = true;
}

pub fn view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    if (active_entry(app)) |e| rows.append(f.arena, current_card(f, app, e.id.slice(), e.name.slice())) catch {};
    rows.append(f.arena, divider(f)) catch {};

    const others = app.registry.len -| 1;
    if (others > 0) {
        rows.append(f.arena, inset_row(f, 20, 20, 8, zigui.text("Switch workspace", .{ .size = 12, .weight = .semi_bold, .color = t.muted_foreground }))) catch {};
        if (others > SEARCH_AFTER) rows.append(f.arena, search_field(f, app)) catch {};
        rows.append(f.arena, other_list(f, app)) catch {};
        rows.append(f.arena, divider(f)) catch {};
    }

    rows.append(f.arena, action(f, app, .plus, "Create workspace", do_create)) catch {};
    rows.append(f.arena, action(f, app, .doc, "Import collection", do_import)) catch {};
    rows.append(f.arena, action(f, app, .arrow_down_to_line, "Export this workspace", do_export)) catch {};
    return overlay.sheet_layer(f, app, zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{}));
}

fn divider(f: *Frame) *Node {
    return zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{});
}

fn current_card(f: *Frame, app: *App, id: []const u8, name: []const u8) *Node {
    const t = f.theme;
    // One that couldn't be opened is tried again from its card.
    const again: ?*Pick = if (app.store_ok) null else f.arena.create(Pick) catch null;
    if (again) |p| p.* = .{ .app = app, .id = id };
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 14 },
        .pad = .{ .px = 20 },
        .on_click = if (again != null) pick else null,
        .click_ctx = again,
    }, &.{
        avatar(f, id, name, 44),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{
            zigui.text(name, .{ .size = 16, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
            zigui.text(if (app.store_ok) "Current workspace" else "Couldn't be opened. Tap to try again.", .{ .size = 12, .color = t.muted_foreground }),
        }),
        card_btn(f, app, .pencil, "Rename workspace", t.muted_foreground, do_rename),
        if (app.registry.len > 1) card_btn(f, app, .trash, "Delete workspace", t.destructive, do_remove) else zigui.col(.{}, &.{}),
    });
}

// A child inset `x` from both sides with its own top and bottom space (pad is all four sides).
fn inset_row(f: *Frame, x: f32, top: f32, bottom: f32, child: *Node) *Node {
    _ = f;
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = top, .shrink = 0 }, &.{}),
        zigui.row(.{}, &.{
            zigui.col(.{ .width = x, .shrink = 0 }, &.{}),
            zigui.col(.{ .grow = 1, .min_width = 0 }, &.{child}),
            zigui.col(.{ .width = x, .shrink = 0 }, &.{}),
        }),
        zigui.col(.{ .height = bottom, .shrink = 0 }, &.{}),
    });
}

// A 40dp round icon button on the current-workspace card.
fn card_btn(f: *Frame, app: *App, ico: zigui.Icon, words: []const u8, color: zigui.Rgba, comptime handler: fn (*App) void) *Node {
    return zigui.col(.{
        .semantics = &.{ .label = words },
        .width = 40,
        .height = 40,
        .shrink = 0,
        .radius = 20,
        .cross = .center,
        .justify = .center,
        .hover_bg = overlay.sheet_press(f.theme),
        .on_click = zigui.on(App, handler),
        .click_ctx = app,
    }, &.{zigui.icon(ico, .{ .size = 18, .color = color })});
}

fn search_field(f: *Frame, app: *App) *Node {
    _ = app;
    return inset_row(f, 16, 0, 8, zigui.text_input(&search, .{
        .placeholder = "Find a workspace",
        .size = .lg,
        .id = SEARCH_ID,
        .focused = search_focused,
        .on_focus = zigui.on(App, focus_search),
    }));
}

fn other_list(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const q = std.mem.trim(u8, search.slice(), " ");
    var list: std.ArrayList(*Node) = .empty;
    var shown: usize = 0;
    for (app.registry.entries[0..app.registry.len]) |*e| {
        if (app.registry.active_id.eql(e.id.slice())) continue;
        if (q.len > 0 and std.ascii.findIgnoreCase(e.name.slice(), q) == null) continue;
        const p = f.arena.create(Pick) catch continue;
        p.* = .{ .app = app, .id = e.id.slice() };
        list.append(f.arena, zigui.row(.{
            .height = ROW_H,
            .cross = .center,
            .gap = .{ .px = 14 },
            .pad = .{ .px = 20 },
            .hover_bg = overlay.sheet_press(t),
            .on_click = pick,
            .click_ctx = p,
            .semantics = &.{ .key = zigui.semantics.key_of(e.id.slice()) },
        }, &.{
            avatar(f, e.id.slice(), e.name.slice(), 32),
            zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(e.name.slice(), .{ .size = 15, .color = t.foreground, .truncate = true })}),
        })) catch {};
        shown += 1;
    }
    if (shown == 0) {
        return zigui.col(.{ .height = ROW_H, .cross = .center, .justify = .center }, &.{
            zigui.text("No workspace matches", .{ .size = 13, .color = t.muted_foreground }),
        });
    }
    const h = @min(@as(f32, @floatFromInt(shown)) * ROW_H, LIST_MAX_ROWS * ROW_H);
    return zigui.scroll(&list_scroll, .{ .height = h }, zigui.col(.{}, list.toOwnedSlice(f.arena) catch &.{}));
}

fn action(f: *Frame, app: *App, ico: zigui.Icon, label: []const u8, comptime handler: fn (*App) void) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = ACTION_H,
        .cross = .center,
        .gap = .{ .px = 14 },
        .pad = .{ .px = 20 },
        .hover_bg = overlay.sheet_press(t),
        .on_click = zigui.on(App, handler),
        .click_ctx = app,
    }, &.{
        // The avatar column's width, so action labels start where workspace names do.
        zigui.col(.{ .width = 32, .shrink = 0, .cross = .center }, &.{zigui.icon(ico, .{ .size = 19, .color = t.foreground })}),
        zigui.text(label, .{ .size = 15, .color = t.foreground }),
    });
}
