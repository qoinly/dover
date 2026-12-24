const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const router = @import("../../router.zig");
const tab_strip = @import("../../modules/tabs/tab_strip.zig");

// The right pane: the tab strip over the routed main content.
pub fn view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.col(.{ .grow = 1, .bg = t.background }, &.{
        tab_strip.view(f, app),
        router.view(f, app),
    });
}
