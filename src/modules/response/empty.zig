const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;

// Centered icon + label for an empty sub-tab (no cookies / console / tests).
pub fn view(f: *Frame, icon: zigui.Icon, text: []const u8) *Node {
    const t = f.theme;
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .gap = .{ .px = 10 } }, &.{
        zigui.icon(icon, .{ .size = 36, .color = t.muted_foreground }),
        zigui.text(text, .{ .size = 13, .muted = true }),
    });
}
