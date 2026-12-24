const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const footer = @import("footer.zig");
const var_hint = @import("../widget/var_hint.zig");
const completion = @import("../../modules/request/completion.zig");
const var_complete = @import("../../modules/request/var_complete.zig");
const gql_complete = @import("../../modules/request/gql_complete.zig");
const assert_complete = @import("../../modules/request/assert_complete.zig");
const detail_hud = @import("../../modules/response/detail_hud.zig");
const grpc_legend = @import("../../modules/request/grpc_legend.zig");
const chip_tip = @import("../../modules/sync/chip_tip.zig");
const update_ui = @import("../../modules/update/ui.zig");

// The non-modal top layer (popups, tooltips, toasts, the update pill); it never blocks body hover.
// It fills the whole window, so toasts reserve the footer height to float above the status bar.
const TOAST_MARGIN: f32 = 24; // zigui's own gap under a toast
const FLOOR_GAP: f32 = 8;

// Above the status bar, or above a bar pinned to the body's foot so its buttons stay clear.
fn toast_inset(win_h: f32, floor_y: f32) f32 {
    std.debug.assert(win_h >= 0);
    std.debug.assert(floor_y >= 0);
    if (floor_y <= 0 or floor_y >= win_h) return footer.HEIGHT;
    return @max(footer.HEIGHT, win_h - floor_y + FLOOR_GAP - TOAST_MARGIN);
}

test "a toast clears a bar at the body's foot, else sits above the status bar" {
    try std.testing.expectEqual(footer.HEIGHT, toast_inset(880, 0));
    // the commit bar's top at y 700: the toast's foot lands 8 above it
    const inset = toast_inset(880, 700);
    try std.testing.expectEqual(@as(f32, 700 - FLOOR_GAP), 880 - inset - TOAST_MARGIN);
    try std.testing.expectEqual(footer.HEIGHT, toast_inset(880, 870)); // a sliver: never below the status bar
}

pub fn view(f: *Frame, app: *App) ?*Node {
    var layers: std.ArrayList(*Node) = .empty;
    const toast: ?*Node = for (app.toasts) |s| {
        if (s.active) break zigui.toasts(.{ .slots = &app.toasts, .bottom_inset = toast_inset(f.size.height, app.toast_floor) });
    } else null;
    if (toast) |n| layers.append(f.arena, n) catch {};
    if (update_ui.view(f, app)) |n| layers.append(f.arena, n) catch {}; // the update pill, above the toasts
    if (detail_hud.view(f, app)) |n| layers.append(f.arena, n) catch {}; // latency/size hover panels
    if (grpc_legend.view(f, app)) |n| layers.append(f.arena, n) catch {}; // gRPC call-type badge legend
    if (var_hint.tooltip(f, app)) |n| layers.append(f.arena, n) catch {};
    if (chip_tip.view(f, app)) |n| layers.append(f.arena, n) catch {}; // the git chip's hover hints
    if (completion.hud(f, app)) |n| layers.append(f.arena, n) catch {}; // topmost: over the editor
    if (var_complete.hud(f, app)) |n| layers.append(f.arena, n) catch {}; // {{var}} popup over single-line fields
    if (gql_complete.hud(f, app)) |n| layers.append(f.arena, n) catch {}; // schema popup over the GraphQL query editor
    if (assert_complete.hud(f, app)) |n| layers.append(f.arena, n) catch {}; // res.* popup over the Assert expr cells
    return switch (layers.items.len) {
        0 => null,
        1 => layers.items[0],
        else => zigui.layers(layers.toOwnedSlice(f.arena) catch &.{}),
    };
}
