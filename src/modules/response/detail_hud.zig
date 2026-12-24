const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const format = @import("format.zig");
const timeline_view = @import("timeline_view.zig");

// Hover HUDs for the response meta bar: the latency chip reveals the timeline waterfall, the size
// chip reveals a header/body byte breakdown. Both float in the hud layer, anchored to the chip's
// rect (recorded last frame). Read-only, so no interaction with the panel is needed.

const GAP: f32 = 6;
const ICON_COL: f32 = 22; // the section's leading icon chip
const INDENT: f32 = ICON_COL + 8; // sub-rows + bar align under the section label, not the icon

pub fn view(f: *Frame, app: *App) ?*Node {
    const resp = active_resp(app) orelse return null;
    if (zigui.rect_hovered(app.resp_latency_rect))
        return anchored(f, app.resp_latency_rect, 380, 300, panel(f, 380, timeline_view.content(f, resp)));
    if (zigui.rect_hovered(app.resp_size_rect))
        return anchored(f, app.resp_size_rect, 244, 210, panel(f, 244, size_content(f, resp)));
    return null;
}

fn active_resp(app: *App) ?*const model.ResponseRecord {
    if (app.tabs.len == 0 or app.active_tab >= app.tabs.len) return null;
    return app.tabs[app.active_tab].response;
}

fn panel(f: *Frame, width: f32, child: *Node) *Node {
    const t = f.theme;
    return zigui.col(.{
        .width = width,
        .bg = t.popover,
        .border = t.border,
        .border_width = 1,
        .radius = 8,
        .pad = .{ .px = 12 },
        .backdrop_mask = true, // mask the response body drawn behind it (GPU draws quads then sprites)
    }, &.{child});
}

// Two directional sections (Response received / Request sent), each a total with a Headers|Body
// proportion bar and the byte rows. Accent colours come from theme tokens so the panel tracks the
// active theme (success = received, primary = sent).
fn size_content(f: *Frame, resp: *const model.ResponseRecord) *Node {
    const t = f.theme;
    var resp_hdr: u64 = 0;
    for (resp.headers) |h| resp_hdr += h.key.len + h.value.len + 4; // ": " + CRLF
    return zigui.col(.{ .gap = .{ .px = 12 } }, &.{
        section(f, .arrow_down_to_line, "Response", resp_hdr, resp.body_text.len, t.success),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        section(f, .arrow_up_to_line, "Request", resp.req_header_bytes, resp.req_body_bytes, t.primary),
    });
}

fn section(f: *Frame, ic: zigui.Icon, label: []const u8, hdr: u64, body: u64, accent: zigui.Rgba) *Node {
    const t = f.theme;
    return zigui.col(.{ .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
            icon_chip(f, ic, accent),
            zigui.text(label, .{ .size = 13, .weight = .semi_bold, .color = t.foreground }),
            zigui.spacer(),
            zigui.text(format.size(f.arena, hdr + body), .{ .size = 13, .weight = .semi_bold, .color = t.foreground }),
        }),
        zigui.row(.{}, &.{
            zigui.col(.{ .width = INDENT }, &.{}),
            zigui.col(.{ .grow = 1, .gap = .{ .px = 7 } }, &.{
                prop_bar(f, hdr, body, accent),
                sub_row(f, "Headers", hdr),
                sub_row(f, "Body", body),
            }),
        }),
    });
}

fn icon_chip(f: *Frame, ic: zigui.Icon, accent: zigui.Rgba) *Node {
    const t = f.theme;
    return zigui.col(.{
        .width = ICON_COL,
        .height = ICON_COL,
        .radius = 6,
        .bg = zigui.mix(accent, t.popover, 0.82), // a faint accent wash, readable in any theme
        .cross = .center,
        .justify = .center,
    }, &.{
        zigui.icon(ic, .{ .size = 13, .color = accent }),
    });
}

// Headers vs Body as two grow-weighted pills; the body pill is a faded accent so the split reads at
// a glance. An empty payload shows a flat muted track.
fn prop_bar(f: *Frame, hdr: u64, body: u64, accent: zigui.Rgba) *Node {
    const t = f.theme;
    if (hdr + body == 0) return zigui.col(.{ .height = 5, .radius = 3, .bg = t.muted }, &.{});
    const faded = zigui.mix(accent, t.popover, 0.5);
    var segs: std.ArrayList(*Node) = .empty;
    if (hdr > 0) segs.append(f.arena, zigui.col(.{ .grow = @floatFromInt(hdr), .height = 5, .radius = 3, .bg = accent }, &.{})) catch {};
    if (body > 0) segs.append(f.arena, zigui.col(.{ .grow = @floatFromInt(body), .height = 5, .radius = 3, .bg = faded }, &.{})) catch {};
    return zigui.row(.{ .height = 5, .gap = .{ .px = 3 } }, segs.toOwnedSlice(f.arena) catch &.{});
}

fn sub_row(f: *Frame, label: []const u8, bytes: u64) *Node {
    const t = f.theme;
    return zigui.row(.{ .cross = .center }, &.{
        zigui.text(label, .{ .size = 12, .color = t.muted_foreground }),
        zigui.spacer(),
        zigui.text(format.size(f.arena, bytes), .{ .size = 12, .color = t.foreground }),
    });
}

// Float `p` near `rect`: below by default, flipped above when it would spill past the window
// bottom. The chips sit on the right, so right-align the panel to the trigger, clamped on-screen.
fn anchored(f: *Frame, rect: [4]f32, width: f32, est_h: f32, p: *Node) *Node {
    const margin: f32 = 8;
    var py = rect[1] + rect[3] + GAP;
    if (py + est_h > f.size.height and rect[1] - est_h - GAP >= 0) py = rect[1] - est_h - GAP;
    const px = std.math.clamp(rect[0] + rect[2] - width, margin, @max(margin, f.size.width - width - margin));
    return zigui.col(.{ .cross = .flex_start }, &.{
        zigui.col(.{ .height = py }, &.{}),
        zigui.row(.{}, &.{ zigui.col(.{ .width = px }, &.{}), p }),
    });
}
