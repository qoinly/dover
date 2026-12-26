const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;

pub const Opts = struct {
    width: f32 = 176,
    height: f32 = 36,
    color: ?zigui.Rgba = null,
    bold: bool = false,
    icon: ?zigui.Icon = null, // optional leading glyph before the value
    rect_out: ?*[4]f32 = null,
    on_click: ?zigui.ClickFn = null,
    click_ctx: ?*anyopaque = null,
};

// A closed dropdown trigger: the current value + a chevron in a bordered box. The
// rect anchors the popup list.
pub fn view(f: *Frame, text: []const u8, o: Opts) *Node {
    return view_in(f.theme, text, o);
}

// The same, from a theme alone (a builder that takes no frame).
pub fn view_in(t: *const zigui.Theme, text: []const u8, o: Opts) *Node {
    const value = zigui.text(text, .{ .size = 13, .color = o.color, .weight = if (o.bold) .semi_bold else .normal });
    // Value, optionally behind a leading icon (e.g. the response body-type glyph).
    const lead = if (o.icon) |ic| zigui.row(.{ .cross = .center, .gap = .{ .px = 7 } }, &.{
        zigui.icon(ic, .{ .size = 14, .color = o.color orelse t.foreground }),
        value,
    }) else value;
    return zigui.row(.{
        .width = o.width,
        .height = o.height,
        .cross = .center,
        .justify = .space_between,
        .pad = .{ .px = 10 },
        .border = t.input,
        .border_width = 1,
        .radius = 6,
        .rect_out = o.rect_out,
        .on_click = o.on_click,
        .click_ctx = o.click_ctx,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
    }, &.{
        lead,
        zigui.icon(.chevron_down, .{ .size = 14, .color = t.muted_foreground }),
    });
}
