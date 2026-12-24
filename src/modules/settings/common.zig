const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;

// Shared building blocks for the settings panels and shell. Each panel module
// composes its rows from these so the sections stay visually consistent.
pub fn section_head(title: []const u8, sub: []const u8) *Node {
    return zigui.col(.{ .gap = .{ .px = 3 } }, &.{
        zigui.text(title, .{ .size = 14, .weight = .semi_bold }),
        zigui.text(sub, .{ .size = 12, .muted = true }),
    });
}

fn setting_row(title: []const u8, desc: []const u8, control: *Node) *Node {
    return zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 20 } }, &.{
        zigui.col(.{ .grow = 1, .gap = .{ .px = 3 } }, &.{
            zigui.text(title, .{ .size = 13, .weight = .medium }),
            zigui.text(desc, .{ .size = 12, .muted = true }),
        }),
        control,
    });
}

// A labelled setting row with vertical breathing room and a trailing divider
// (unless it is the last row in a panel).
pub fn setting_block(f: *Frame, title: []const u8, desc: []const u8, control: *Node, last: bool) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        gap(14),
        setting_row(title, desc, control),
        gap(14),
        if (last) gap(0) else divider(t),
    });
}

fn gap(px: f32) *Node {
    return zigui.col(.{ .height = px }, &.{});
}

pub fn divider(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .bg = t.border }, &.{});
}

pub fn divider_v(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .width = 1, .bg = t.border }, &.{});
}
