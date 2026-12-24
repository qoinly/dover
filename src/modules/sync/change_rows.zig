const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const color_maps = @import("../../core/theme/color_maps.zig");
const Method = @import("../../model/method.zig").Method;

// Compact rows naming what a git action touches: a method pill (or a kind tag), the name, where
// it lives (muted), and an optional status at the end. At most VISIBLE rows show before the list
// scrolls, with "+N more" under it when there is more than that.

pub const VISIBLE = 5;
const ROW_H: f32 = 30;

pub const Item = struct {
    method: ?Method = null,
    tag: []const u8 = "", // "Folder", "File", ... when there is no method
    name: []const u8,
    crumbs: []const u8 = "",
    status: []const u8 = "",
    // A row that needs the person: drawn in the accent, clicked to go to it.
    on_click: ?zigui.ClickFn = null,
    ctx: ?*anyopaque = null,
    attention: bool = false,
};

pub fn list(f: *Frame, scroll: *zigui.ScrollState, items: []const Item, more: usize) *Node {
    var rows: std.ArrayList(*Node) = .empty;
    for (items) |it| rows.append(f.arena, row(f, it)) catch {};
    const shown: f32 = @floatFromInt(@min(items.len, VISIBLE));
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .height = shown * ROW_H + 8, .shrink = 0, .radius = 8, .border = t.border, .border_width = 1 }, &.{
        zigui.scroll(scroll, .{ .grow = 1, .bar = .auto }, zigui.col(.{ .pad = .{ .px = 4 } }, rows.toOwnedSlice(f.arena) catch &.{})),
    })) catch {};
    const hidden = more + (if (items.len > VISIBLE) items.len - VISIBLE else 0);
    if (hidden > 0) kids.append(f.arena, zigui.text(std.fmt.allocPrint(f.arena, "+{d} more", .{hidden}) catch "", .{ .size = 12, .muted = true })) catch {};
    return zigui.col(.{ .gap = .{ .px = 6 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn row(f: *Frame, it: Item) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    const lead: *Node = if (it.method) |m|
        zigui.text(m.label(), .{ .size = 10, .weight = .bold, .color = color_maps.method_color(m, t) })
    else
        zigui.text(it.tag, .{ .size = 10, .weight = .medium, .color = t.muted_foreground });
    kids.append(f.arena, zigui.col(.{ .width = 52, .shrink = 0 }, &.{lead})) catch {};
    kids.append(f.arena, zigui.text(it.name, .{ .size = 13, .truncate = true })) catch {};
    if (it.crumbs.len > 0) kids.append(f.arena, zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(it.crumbs, .{ .size = 12, .muted = true, .truncate = true })})) catch {} else kids.append(f.arena, zigui.spacer()) catch {};
    if (it.status.len > 0) kids.append(f.arena, zigui.text(it.status, .{
        .size = 11,
        .muted = !it.attention,
        .color = if (it.attention) t.primary else null,
        .weight = if (it.attention) .medium else .normal,
    })) catch {};
    if (it.on_click != null) kids.append(f.arena, zigui.icon(.chevron_right, .{ .size = 12, .color = t.muted_foreground })) catch {};
    return zigui.row(.{
        .height = ROW_H,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 8 },
        .radius = 6,
        .hover_bg = if (it.on_click != null) zigui.mix(t.popover, t.accent, 0.5) else null,
        .on_click = it.on_click,
        .click_ctx = it.ctx,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}
