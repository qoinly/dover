const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const tabs = @import("tabs.zig");
const addon = @import("addon");
const grpc_icon = @import("../request/grpc_icon.zig");

const BAR_H: f32 = 36;
const OVERFLOW_AT: usize = 4;
// Min and max tab width are both this, so opening a tab never shrinks the others; the
// strip scrolls once the tabs overflow.
const TAB_W: f32 = 180;

// zigui's mods.cmd is Command on macOS and Ctrl elsewhere. Cmd+Option+Left/Right cycles
// tabs; Cmd+1..8 jump to a tab, Cmd+9 to the last.
pub fn handle_keys(f: *Frame, app: *App) void {
    for (zigui.key_presses()) |ev| {
        // A new tab appends to the pool, so app.tabs is resolved again (the top-of-frame
        // slice is one short) before the body reads app.tabs[active_tab] this frame.
        if (app.keymap.match(.new_tab, ev)) {
            tabs.new_draft(app);
            app.tabs = tabs.resolve_all(f, app);
        }
        // A clean close drops the tab from the pool this frame; resolve again.
        if (app.keymap.match(.close_tab, ev)) {
            tabs.request_close(app, app.active_tab);
            app.tabs = tabs.resolve_all(f, app);
        }
    }
    const n = app.tabs.len;
    if (n == 0) return;
    for (zigui.key_presses()) |ev| {
        if (!ev.mods.cmd) continue;
        if (ev.mods.alt) {
            switch (ev.code) {
                .left => app.active_tab = (app.active_tab + n - 1) % n,
                .right => app.active_tab = (app.active_tab + 1) % n,
                else => {},
            }
        } else if (ev.code == .char) {
            if (ev.ch == '9') {
                app.active_tab = n - 1;
            } else if (ev.ch >= '1' and ev.ch <= '8') {
                const idx: usize = ev.ch - '1';
                if (idx < n) app.active_tab = idx;
            }
        }
    }
}

// zigui's tabbar kit: the wheel pans it, a drag reorders, a right-click opens the tab
// context menu. The trailing cluster holds the + and overflow buttons.
pub fn view(f: *Frame, app: *App) *Node {
    return zigui.row(.{ .height = BAR_H, .shrink = 0, .cross = .stretch }, &.{
        zigui.col(.{ .grow = 1 }, &.{strip(f, app)}),
        right_cluster(f, app),
    });
}

fn strip(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var items: [tabs.MAX]zigui.TabItem = undefined;
    for (app.tabs, 0..) |tb, i| {
        items[i] = switch (tb.kind) {
            .request => .{
                .id = tb.id,
                .title = tb.title,
                // gRPC: the "gRPC" word mark + a call-type icon (no trademarked logo); HTTP: the verb.
                .icon = if (tb.protocol == .grpc) grpc_icon.call_type_icon(tb.grpc_client_streaming, tb.grpc_server_streaming) else null,
                .icon_color = if (tb.protocol == .grpc) color_maps.grpc(t) else null,
                .prefix = if (tb.protocol == .grpc) "gRPC" else if (tb.protocol.streaming() or tb.protocol == .graphql) tb.protocol.short_label() else tb.method.label(),
                .prefix_color = if (tb.protocol == .grpc) color_maps.grpc(t) else if (tb.protocol.streaming() or tb.protocol == .graphql) t.primary else color_maps.method_color(tb.method, t),
                .dirty = tb.dirty or (i == app.active_tab and app.active_dirty),
            },
            // zigui's icon set has no "layers"; copy reads closest to stacked layers.
            .variables => .{
                .id = tb.id,
                .title = tb.title,
                .icon = .copy,
                .dirty = tb.dirty,
            },
            .addon => .{
                .id = tb.id,
                .title = tb.title,
                .icon = addon.pane_icon(app, app.open_tabs[i].addon_surface),
            },
            .runner => .{
                .id = tb.id,
                .title = tb.title,
                .icon = .square_terminal,
            },
        };
    }
    return zigui.tabbar(.{
        .tabs = items[0..app.tabs.len],
        .state = &app.tab_strip_state,
        .scroll_x = &app.tab_scroll_x,
        .active = app.active_tab,
        .height = BAR_H,
        .on_select = on_select,
        .on_close = on_close,
        .on_move = on_move,
        .on_context = on_context,
        // Match the sidebar's type scale: 12pt names, 10pt bold method chips.
        .label_size = 12,
        .min_tab_w = TAB_W,
        .max_tab_w = TAB_W,
    });
}

fn on_select(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx orelse return));
    app.active_tab = index;
}

fn on_close(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx orelse return));
    if (app.dialog_covers()) return;
    tabs.request_close(app, index);
}

fn on_move(ctx: ?*anyopaque, from: usize, to: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx orelse return));
    tabs.move(app, from, to);
}

// Right-click: open the tab context menu (close left/right/others) at the cursor.
fn on_context(ctx: ?*anyopaque, index: usize, x: f32, y: f32) void {
    const app: *App = @ptrCast(@alignCast(ctx orelse return));
    if (app.dialog_covers()) return;
    app.menu = .{ .tab = index };
    app.menu_state.reset();
    app.menu_anchor = .{ x, y, 0, 0 };
}

fn open_all_tabs(app: *App) void {
    app.menu = .tabs;
    app.menu_state.reset();
    app.all_tabs.reset(); // each open starts with an empty search
}

fn right_cluster(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .plus, .a11y_label = "New request", .on_click = zigui.on(App, tabs.new_draft) })) catch {};
    // Once tabs overflow, a chevron opens the all-tabs popover (jump to any tab).
    if (app.tabs.len >= OVERFLOW_AT) {
        kids.append(f.arena, zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .chevron_down, .a11y_label = "All tabs", .rect_out = &app.tabs_rect, .on_click = zigui.on(App, open_all_tabs) })) catch {};
    }
    // Match the kit's track + bottom border so the cluster reads as the strip's tail.
    return zigui.col(.{ .bg = t.card }, &.{
        zigui.row(.{ .grow = 1, .cross = .center, .gap = .{ .px = 2 }, .pad = .{ .px = 4 } }, kids.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}
