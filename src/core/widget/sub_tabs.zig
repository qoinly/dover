const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;

pub const Item = struct {
    label: []const u8,
    count: ?usize = null,
    filled: bool = false,
    active: bool = false,
    on_click: ?zigui.ClickFn = null,
    ctx: ?*anyopaque = null,
    rect_out: ?*[4]f32 = null,
};

// The request pane's sub-tab header (Params/Headers/Body/Auth/Scripts): a row of pills, the
// active one muted, each with an optional dot (the section has content) and a count.
pub fn view(f: *Frame, items: []const Item) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    for (items) |it| kids.append(f.arena, pill(f, it)) catch {};
    return zigui.col(.{}, &.{
        zigui.row(.{
            .height = 39,
            .cross = .center,
            .pad = .{ .px = 12 },
            .gap = .{ .px = 2 },
        }, kids.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn pill(f: *Frame, it: Item) *Node {
    const t = f.theme;
    var inner: std.ArrayList(*Node) = .empty;
    if (it.filled)
        inner.append(f.arena, zigui.col(.{ .width = 6, .height = 6, .radius = 3, .bg = t.primary }, &.{})) catch {};
    inner.append(f.arena, zigui.text(it.label, .{
        .size = 13,
        .color = if (it.active) t.foreground else t.muted_foreground,
    })) catch {};
    if (it.count) |n| {
        const s = std.fmt.allocPrint(f.arena, "{d}", .{n}) catch "";
        inner.append(f.arena, zigui.text(s, .{ .size = 10, .muted = true })) catch {};
    }
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 10 },
        .radius = 6,
        .bg = if (it.active) t.muted else null,
        .hover_bg = if (it.active) null else zigui.mix(t.background, t.muted, 0.5),
        .on_click = it.on_click,
        .click_ctx = it.ctx,
        .rect_out = it.rect_out,
    }, inner.toOwnedSlice(f.arena) catch &.{});
}
