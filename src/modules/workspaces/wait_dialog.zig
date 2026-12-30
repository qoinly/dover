const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const btn = @import("../../core/widget/button.zig");
const modal = @import("../../core/widget/modal.zig");
const switcher = @import("switcher.zig");

// Up while a workspace action waits for a sync to land: without it a click on another workspace
// looks like it did nothing, and an edit made meanwhile goes to the workspace being left.

const WIDTH: f32 = 340;
// Below this the name would keep only a few letters beside the button, so it goes underneath.
const NARROW: f32 = 480;

// Whether this frame drew it, with no other dialog in its place: Android's Back then cancels.
pub var on_top = false;

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!switcher.wait_shown()) return null;
    on_top = true;
    const kind = switcher.waiting();
    const title = title_of(f.arena, kind, switcher.waiting_name(app) orelse "workspace");
    const cancel = zigui.on(App, switcher.cancel_wait);
    const narrow = f.size.width < NARROW;

    var row: std.ArrayList(*Node) = .empty;
    row.appendSlice(f.arena, &.{
        zigui.spinner(9, f.theme.primary),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 3 } }, &.{
            zigui.text(title, .{ .size = 14, .weight = .semi_bold, .truncate = true }),
            zigui.text(if (app.sync_busy()) "Finishing a Git task first." else "Finishing a sync first.", .{ .size = 13, .muted = true }),
        }),
    }) catch {};
    if (!narrow) row.append(f.arena, cancel_button(app, cancel)) catch {};

    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 14 } }, row.items)) catch {};
    if (narrow) rows.append(f.arena, zigui.row(.{ .justify = .flex_end }, &.{cancel_button(app, cancel)})) catch {};
    // Sticky: the second half of a double click on the workspace's row would cancel the switch.
    return modal.centered(f, .{ .width = WIDTH, .title = title, .on_dismiss = cancel, .ctx = app, .sticky = true, .border = true }, &.{
        zigui.col(.{ .gap = .{ .px = 14 }, .pad = .{ .px = 18 } }, rows.items),
    });
}

fn cancel_button(app: *App, cancel: zigui.ClickFn) *Node {
    return btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = cancel, .ctx = app });
}

fn title_of(a: std.mem.Allocator, kind: switcher.Later, name: []const u8) []const u8 {
    std.debug.assert(kind != .none);
    const verb = switch (kind) {
        .none => unreachable,
        .create => return "Creating a workspace\u{2026}",
        .switch_to => "Opening ",
        .remove => "Removing ",
    };
    return std.mem.concat(a, u8, &.{ verb, name, "\u{2026}" }) catch "One moment\u{2026}";
}

test "the wait says what it is for" {
    const a = std.testing.allocator;
    const opening = title_of(a, .switch_to, "Payments");
    defer a.free(opening);
    try std.testing.expectEqualStrings("Opening Payments\u{2026}", opening);
    try std.testing.expectEqualStrings("Creating a workspace\u{2026}", title_of(a, .create, "workspace"));
}
