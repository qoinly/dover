const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;

// Renders an image response: the decoded texture, letterboxed (contain) on a muted backdrop.
pub fn view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    app.editors.keep_image();
    if (app.editors.resp_image) |*img| {
        return zigui.col(.{ .grow = 1, .bg = zigui.mix(t.background, t.muted, 0.5), .pad = .{ .px = 16 } }, &.{
            zigui.image(img, .{ .fit = .contain }),
        });
    }
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center }, &.{
        zigui.text("Couldn't decode this image.", .{ .size = 13, .muted = true }),
    });
}
