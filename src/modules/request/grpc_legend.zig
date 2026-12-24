const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const color_maps = @import("../../core/theme/color_maps.zig");
const grpc_icon = @import("grpc_icon.zig");

// A hover legend for the gRPC call-type badge in the URL bar: the four call types with their icon +
// meaning, so the icon-only badge teaches itself over time. Same hover-HUD model as the response
// size/latency panels (rect recorded last frame, panel floats in the hud layer). The row matching
// the current request's call type is highlighted.

const Row = struct { client: bool, server: bool, label: []const u8 };
const rows = [_]Row{
    .{ .client = false, .server = false, .label = "Unary" },
    .{ .client = false, .server = true, .label = "Server streaming" },
    .{ .client = true, .server = false, .label = "Client streaming" },
    .{ .client = true, .server = true, .label = "Bidirectional" },
};

const WIDTH: f32 = 184;

pub fn view(f: *Frame, app: *App) ?*Node {
    if (app.editors.protocol != .grpc) return null; // the badge only exists for gRPC
    if (!zigui.rect_hovered(app.grpc_badge_rect)) return null;
    return anchored(f, app.grpc_badge_rect, panel(f, app));
}

fn panel(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const cur_c = app.editors.grpc_client_streaming;
    const cur_s = app.editors.grpc_server_streaming;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.text("gRPC call types", .{ .size = 11, .weight = .semi_bold, .color = t.muted_foreground })) catch {};
    for (rows) |r| kids.append(f.arena, legend_row(f, r, r.client == cur_c and r.server == cur_s)) catch {};
    return zigui.col(.{
        .width = WIDTH,
        .bg = t.popover,
        .border = t.border,
        .border_width = 1,
        .radius = 8,
        .pad = .{ .px = 12 },
        .gap = .{ .px = 10 },
        .backdrop_mask = true, // mask the pane drawn behind it (GPU draws quads then sprites)
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn legend_row(f: *Frame, r: Row, active: bool) *Node {
    const t = f.theme;
    const accent = color_maps.grpc(t);
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 9 } }, &.{
        zigui.col(.{ .width = 18, .cross = .center }, &.{
            zigui.icon(grpc_icon.call_type_icon(r.client, r.server), .{ .size = 14, .color = accent }),
        }),
        zigui.text(r.label, .{ .size = 12, .weight = .medium, .color = if (active) accent else t.foreground }),
    });
}

// Float below the badge, left-aligned to it; flip above if it would spill past the window bottom.
fn anchored(f: *Frame, rect: [4]f32, p: *Node) *Node {
    const margin: f32 = 8;
    const gap: f32 = 6;
    const est_h: f32 = 152;
    var py = rect[1] + rect[3] + gap;
    if (py + est_h > f.size.height and rect[1] - est_h - gap >= 0) py = rect[1] - est_h - gap;
    const px = std.math.clamp(rect[0], margin, @max(margin, f.size.width - WIDTH - margin));
    return zigui.col(.{ .cross = .flex_start }, &.{
        zigui.col(.{ .height = py }, &.{}),
        zigui.row(.{}, &.{ zigui.col(.{ .width = px }, &.{}), p }),
    });
}
