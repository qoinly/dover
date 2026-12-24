// Which platform idiom the mobile UI renders in. Screens branch on this so a surface can
// follow the host OS conventions (grouped-list styling, control shapes) instead of one
// look everywhere. Resolved at build time from the compilation target.
const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");

pub const Idiom = enum { material, cupertino };

pub const idiom: Idiom = switch (builtin.os.tag) {
    .ios, .tvos, .watchos => .cupertino,
    else => .material,
};

pub const is_cupertino = idiom == .cupertino;
pub const is_material = idiom == .material;

// The mark at the end of a single-choice row: iOS checks the picked row and leaves the rest
// bare; M3 gives every row a radio button (a 20dp ring, 2dp, with a 10dp dot when picked, in
// primary; unpicked, the ring alone in the muted color), so the rows read as one choice.
pub fn choice_mark(f: *zigui.Frame, on: bool) ?*zigui.Node {
    const t = f.theme;
    std.debug.assert(t.primary.a >= 0);
    std.debug.assert(t.muted_foreground.a >= 0);
    if (is_cupertino) {
        if (!on) return null;
        // The mark lends its row the state a screen reader says: "Production, selected".
        return zigui.col(.{ .semantics = &.{ .role = .radio, .flags = .{ .selected = true } } }, &.{
            zigui.icon(.check, .{ .size = 18, .color = t.primary }),
        });
    }
    const c = if (on) t.primary else t.muted_foreground;
    const dot = zigui.col(.{ .width = 10, .height = 10, .radius = 5, .bg = c }, &.{});
    return zigui.col(.{
        .width = 20,
        .height = 20,
        .shrink = 0,
        .radius = 10,
        .border = c,
        .border_width = 2,
        .cross = .center,
        .justify = .center,
        .semantics = &.{ .role = .radio, .flags = .{ .selected = on } },
    }, if (on) &.{dot} else &.{});
}
