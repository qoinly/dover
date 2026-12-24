// The phone's response lists (headers, cookies): one raised card of rows under the section
// tabs, each row a name over its value, and a note when there is nothing to list.
const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const fonts = @import("../../core/theme/fonts.zig");

pub const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const is_cupertino = builtin.os.tag == .ios;
const NAME_SIZE: f32 = if (is_cupertino) 15 else 14;
const VALUE_SIZE: f32 = 13;
const ROW_PAD_X: f32 = if (is_cupertino) 20 else 16;
// Material: a two-line list item stands about 72dp (16dp above and below its lines), its name
// in Title Small (14sp medium), and the list 16dp under the tabs.
const ROW_PAD_Y: f32 = if (is_cupertino) 11 else 16;
const NAME_WEIGHT = if (is_cupertino) .semi_bold else .medium;
const LIST_TOP: f32 = if (is_cupertino) 14 else 16;

// The card under its header (what is listed and how many), with room around it, scrolling.
// A section holds at most SECTION_MAX rows (zigui's list cap); a longer list (a script's
// hundreds of test() calls) runs on in headerless sections under the first.
const SECTION_MAX = 128;

pub fn card(f: *Frame, scroll: *zigui.ScrollState, header: []const u8, rows: []const *Node) *Node {
    std.debug.assert(rows.len > 0);
    std.debug.assert(header.len > 0);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .height = LIST_TOP, .shrink = 0 }, &.{})) catch {};
    var at: usize = 0;
    while (at < rows.len) {
        const end = @min(rows.len, at + SECTION_MAX);
        kids.append(f.arena, zigui.adaptive.list_section(.{
            .header = if (at == 0) header else null,
            .first = at == 0,
            .flush = at == 0,
            .raised = true,
            .divider_inset = ROW_PAD_X,
        }, f.arena.dupe(*Node, rows[at..end]) catch rows[at..end])) catch {};
        at = end;
    }
    kids.append(f.arena, zigui.col(.{ .height = 32, .shrink = 0 }, &.{})) catch {};
    return zigui.scroll(scroll, .{ .grow = 1 }, zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{}));
}

// A row: the name over its value (mono, wrapping, so a long value reads whole), and an
// optional third line of detail. A tap runs `on_click`; `rect_out` is where its menu anchors.
pub fn row(
    f: *Frame,
    name: []const u8,
    value: []const u8,
    detail: []const u8,
    on_click: ?zigui.ClickFn,
    ctx: ?*anyopaque,
    rect_out: ?*[4]f32,
) *Node {
    const t = f.theme;
    std.debug.assert(on_click == null or ctx != null);
    std.debug.assert(rect_out == null or on_click != null);
    var lines: std.ArrayList(*Node) = .empty;
    // A header saved with no name still gets a row to tap.
    const shown = if (name.len > 0) name else "(no name)";
    lines.append(f.arena, zigui.text(shown, .{ .size = NAME_SIZE, .weight = NAME_WEIGHT, .color = t.foreground })) catch {};
    lines.append(f.arena, zigui.text(value, .{ .size = VALUE_SIZE, .font_family = fonts.mono, .color = t.muted_foreground })) catch {};
    if (detail.len > 0) lines.append(f.arena, zigui.text(detail, .{ .size = 12, .color = t.muted_foreground })) catch {};
    const text = zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0, .gap = .{ .px = 3 } }, lines.toOwnedSlice(f.arena) catch &.{});
    return zigui.col(.{
        .on_click = on_click,
        .click_ctx = ctx,
        .rect_out = rect_out,
        .hover_bg = if (on_click != null) zigui.mix(zigui.adaptive.raised_surface(), t.foreground, 0.06) else null,
    }, &.{
        zigui.col(.{ .height = ROW_PAD_Y, .shrink = 0 }, &.{}),
        zigui.row(.{}, &.{
            zigui.col(.{ .width = ROW_PAD_X, .shrink = 0 }, &.{}),
            text,
            zigui.col(.{ .width = ROW_PAD_X, .shrink = 0 }, &.{}),
        }),
        zigui.col(.{ .height = ROW_PAD_Y, .shrink = 0 }, &.{}),
    });
}

// Nothing to list: a title and a line under it, near the top as the other phone notes sit.
pub fn note(f: *Frame, title: []const u8, line: []const u8) *Node {
    const t = f.theme;
    std.debug.assert(title.len > 0);
    std.debug.assert(line.len > 0);
    return zigui.col(.{ .cross = .center, .gap = .{ .px = 6 }, .pad = .{ .px = 24 } }, &.{
        zigui.col(.{ .height = 12, .shrink = 0 }, &.{}),
        zigui.text(title, .{ .size = if (is_cupertino) 17 else 16, .weight = .semi_bold, .color = t.foreground }),
        zigui.text(line, .{ .size = if (is_cupertino) 15 else 14, .color = t.muted_foreground }),
    });
}
