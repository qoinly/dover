const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const tree_node = @import("../../modules/collections/tree_node.zig");
const overlay = @import("overlay.zig");
const history_view = @import("../../modules/history/history_view.zig");

// The sidebar region frame: a "Collections" header over the scrollable tree.
pub fn view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    // shrink = 0 so a wide main panel (e.g. long response header values) can't squeeze the sidebar
    // below its set width; only the drag handle (clamped to min/max) or collapse changes it.
    return zigui.col(.{ .width = app.sidebar_w, .shrink = 0, .bg = t.background }, &.{
        header(f, app),
        zigui.scroll(&app.tree_scroll, .{ .grow = 1 }, tree_node.view(f, app)),
    });
}

fn header(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = 36,
        .pad = .{ .px = 12 },
        .cross = .center,
        .justify = .space_between,
    }, &.{
        zigui.text("Collections", .{ .size = 11, .weight = .semi_bold, .color = t.muted_foreground }),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 2 } }, &.{ history_button(f, app), add_button(f, app) }),
    });
}

fn history_button(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{
        .width = 24,
        .height = 24,
        .radius = 6,
        .cross = .center,
        .justify = .center,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
        .on_click = zigui.on(App, history_view.open),
        .click_ctx = app,
        .semantics = &.{ .label = "History" },
    }, &.{
        zigui.icon(.clock, .{ .size = 14, .color = t.muted_foreground }),
    });
}

// The "+" add menu trigger; its rect anchors the dropdown.
fn add_button(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{
        .width = 24,
        .height = 24,
        .radius = 6,
        .cross = .center,
        .justify = .center,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
        .rect_out = &app.collections_add_rect,
        .on_click = zigui.on(App, overlay.open_collections_add),
        .click_ctx = app,
        .semantics = &.{ .label = "Add" },
    }, &.{
        zigui.icon(.plus, .{ .size = 14, .color = t.muted_foreground }),
    });
}
