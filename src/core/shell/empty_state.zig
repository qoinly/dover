const zigui = @import("zigui");
const btn = @import("../widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const logo = @import("../logo.zig");
const crud = @import("../../modules/collections/crud.zig");

// The first-run main panel: the Dover lockup (mark and wordmark), a prompt, and a primary
// action to create the first request.
pub fn view(f: *Frame, app: *App) *Node {
    _ = app;
    const t = f.theme;
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .gap = .lg }, &.{
        logo.lockup(t, logo.LOCKUP_HEIGHT),
        zigui.text(
            "No request open. Create a new request or open one from the sidebar.",
            .{ .size = 13, .muted = true },
        ),
        btn.button("New Request", .{ .variant = .default, .icon = .plus, .on_click = zigui.on(App, crud.quick_http) }),
    });
}
