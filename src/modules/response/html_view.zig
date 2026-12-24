const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const body_view = @import("body_view.zig");
const ta = zigui.kit.textarea;

// HTML response: the source (highlighted on Preview, plain on Raw) under a slim bar with an
// "Open in Browser" action. Nothing renders inline (no HTML engine); the browser does that.
pub fn view(f: *Frame, app: *App, spans: ?ta.SpanFn) *Node {
    return zigui.col(.{ .grow = 1 }, &.{
        zigui.row(.{ .cross = .center, .justify = .flex_end, .pad = .{ .px = 8 } }, &.{
            btn.button("Open in Browser", .{
                .variant = .outline,
                .size = .sm,
                .icon = .share,
                .on_click = zigui.on(App, App.open_response_in_browser),
            }),
        }),
        zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{}),
        body_view.view(f, app, spans, false),
    });
}
