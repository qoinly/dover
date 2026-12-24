const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("app.zig").App;
const empty_state = @import("core/shell/empty_state.zig");
const workbench = @import("modules/request/workbench.zig");
const vars_panel = @import("modules/variables/panel.zig");
const addon = @import("addon");
const runner_desktop = @import("modules/runner/desktop.zig");

// The main-panel content for the active tab kind; the empty state when no tab is open.
pub fn view(f: *Frame, app: *App) *Node {
    if (app.tabs.len == 0) return empty_state.view(f, app);
    const tab = app.tabs[app.active_tab];
    return switch (tab.kind) {
        .request => workbench.view(f, app, tab),
        .variables => vars_panel.view(f, app, tab),
        .addon => addon.pane(f, app, app.open_tabs[app.active_tab].addon_surface) orelse empty_state.view(f, app),
        .runner => runner_desktop.view(f, app),
    };
}
