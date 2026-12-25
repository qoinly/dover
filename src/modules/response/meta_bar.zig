const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const rs = @import("response_section.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const select_field = @import("../../core/widget/select_field.zig");
const format = @import("format.zig");
const body_type = @import("body_type.zig");
const overlay = @import("../../core/shell/overlay.zig");
const cookies = @import("../../net/http/cookies.zig");
const watch_view = @import("watch_view.zig");

const ResponseSection = rs.ResponseSection;
const ResponseView = rs.ResponseView;

const SecPick = struct { app: *App, section: ResponseSection };
const ViewPick = struct { app: *App, view: ResponseView };

fn select_section(ctx: ?*anyopaque) void {
    const p: *SecPick = @ptrCast(@alignCast(ctx.?));
    p.app.response_section = p.section;
}
fn select_view(ctx: ?*anyopaque) void {
    const p: *ViewPick = @ptrCast(@alignCast(ctx.?));
    p.app.response_view = p.view;
}

// The response meta row: sub-tab pills (left) + Preview/Raw + type + colored
// status/time/size + actions (right), over a bottom border.
pub fn view(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        zigui.row(.{ .height = 39, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, &.{
            pills(f, app, resp),
            zigui.spacer(),
            right_cluster(f, app, resp),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn pills(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    var passed: usize = 0;
    for (resp.tests) |tr| {
        if (tr.passed) passed += 1;
    }
    const failed = resp.tests.len - passed;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, pill(f, app, .body, null, false, false)) catch {};
    kids.append(f.arena, pill(f, app, .headers, num(f, resp.headers.len), false, false)) catch {};
    const nck = cookies.count_in(resp.headers);
    kids.append(f.arena, pill(f, app, .cookies, if (nck > 0) num(f, nck) else num(f, 0), false, false)) catch {};
    kids.append(f.arena, pill(f, app, .console, if (resp.console.len > 0) num(f, resp.console.len) else null, resp.console.len > 0, false)) catch {};
    const tests_label: ?[]const u8 = if (resp.tests.len > 0)
        std.fmt.allocPrint(f.arena, "{d}/{d}", .{ passed, resp.tests.len }) catch null
    else
        null;
    kids.append(f.arena, pill(f, app, .tests, tests_label, resp.tests.len > 0, failed > 0)) catch {};
    // min_width 0 + clip: on a narrow pane the last pills are cut, never the status or the
    // actions on the right.
    const out = kids.toOwnedSlice(f.arena) catch &.{};
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 2 },
        .min_width = 0,
        .clip = true,
    }, out);
}

fn num(f: *Frame, n: usize) []const u8 {
    return std.fmt.allocPrint(f.arena, "{d}", .{n}) catch "";
}

fn pill(f: *Frame, app: *App, section: ResponseSection, badge_label: ?[]const u8, dot: bool, dot_red: bool) *Node {
    const t = f.theme;
    const active = app.response_section == section;
    const p = f.arena.create(SecPick) catch unreachable;
    p.* = .{ .app = app, .section = section };
    var inner: std.ArrayList(*Node) = .empty;
    // A fixed centering box holds the dot; a bare fixed-size col with no children collapses under
    // the row's flex, so wrap it (same shape as the tab strip's dirty dot).
    if (dot) inner.append(f.arena, zigui.col(.{ .width = 6, .shrink = 0, .cross = .center, .justify = .center }, &.{
        zigui.col(.{ .width = 6, .height = 6, .radius = 3, .bg = if (dot_red) t.destructive else t.primary }, &.{}),
    })) catch {};
    inner.append(f.arena, zigui.text(section.label(), .{ .size = 13, .color = if (active) t.foreground else t.muted_foreground })) catch {};
    if (badge_label) |bl| inner.append(f.arena, badge(f, bl)) catch {};
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 10 },
        .radius = 6,
        .bg = if (active) t.muted else null,
        .hover_bg = if (active) null else zigui.mix(t.background, t.muted, 0.5),
        .on_click = select_section,
        .click_ctx = p,
    }, inner.toOwnedSlice(f.arena) catch &.{});
}

// Fully-rounded count pill. A fixed height with radius = height/2 gives round ends;
// `min_width` keeps a single digit near-circular; the flanking spacers are the horizontal
// padding (Cfg.pad is uniform-only, which would also inflate the height).
fn badge(f: *Frame, label: []const u8) *Node {
    const t = f.theme;
    return zigui.row(.{ .bg = t.muted, .height = 20, .min_width = 20, .radius = 10, .cross = .center, .justify = .center }, &.{
        zigui.col(.{ .width = 8 }, &.{}),
        zigui.text(label, .{ .size = 10, .muted = true }),
        zigui.col(.{ .width = 8 }, &.{}),
    });
}

fn right_cluster(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    const t = f.theme;
    const status = std.fmt.allocPrint(f.arena, "{d} {s}", .{ resp.status_code, resp.status_text }) catch "";
    // Low-priority items hide as the main panel (window minus sidebar) narrows. Always kept:
    // Preview/Raw, status, actions; dropped first: duration and size, then the body-type select.
    const avail = f.size.width - (if (app.sidebar_collapsed) @as(f32, 0) else app.sidebar_w);
    // The Watch controls take room of their own, more while "Show Watched (N)" is up.
    const watch_w = watch_view.bar_width(app);
    const show_meta = avail >= 800 + watch_w;
    const show_type = avail >= 680 + watch_w;

    const cur = app.response_body_type orelse body_type.current(resp);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, view_toggle(f, app, body_type.has_preview(cur))) catch {};
    if (show_type) {
        kids.append(f.arena, select_field.view(f, cur, .{
            .width = 104,
            .height = 28,
            .icon = body_type.icon(cur),
            .rect_out = &app.resp_body_rect,
            .on_click = zigui.on(App, overlay.open_resp_body),
            .click_ctx = app,
        })) catch {};
    }
    if (watch_view.bar_controls(f, app, avail >= 760)) |w| kids.append(f.arena, w) catch {};
    kids.append(f.arena, zigui.text(status, .{ .size = 12, .weight = .semi_bold, .truncate = true, .color = color_maps.status_color(resp.status_code, t) })) catch {};
    // Latency + size stay put (hover reveals the timeline / size breakdown HUDs); they shed their
    // text and collapse to a bare icon when the pane is narrow.
    kids.append(f.arena, meta_chip(f, .clock, format.duration(f.arena, resp.duration_ms), show_meta, &app.resp_latency_rect)) catch {};
    kids.append(f.arena, meta_chip(f, .hard_drive, format.size(f.arena, resp.size_bytes), show_meta, &app.resp_size_rect)) catch {};
    // The ... actions menu (Save as example / Copy / Share as image / Clear). A row wraps
    // the button so its bounds anchor the menu (rect_out is not a button option).
    kids.append(f.arena, zigui.row(.{ .rect_out = &app.resp_actions_rect }, &.{
        zigui.button("", .{
            .variant = .ghost,
            .size = .icon_sm,
            .icon = .ellipsis,
            .a11y_label = "More actions",
            .on_click = zigui.on(App, overlay.open_resp_actions),
        }),
    })) catch {};
    // shrink=0: keep the cluster at natural width so its labels never get
    // mis-measured/clipped under flex pressure; the sub-tab pills (shrink=1)
    // absorb any residual overflow instead.
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 10 }, .shrink = 0 }, kids.toOwnedSlice(f.arena) catch &.{});
}

// A latency/size readout that anchors a hover HUD. Wide: leading icon + value. Narrow: just the
// icon. `rect` records the bounds so the hud layer can hover-test it.
fn meta_chip(f: *Frame, icon: zigui.Icon, value: []const u8, wide: bool, rect: *[4]f32) *Node {
    const t = f.theme;
    var inner: std.ArrayList(*Node) = .empty;
    inner.append(f.arena, zigui.icon(icon, .{ .size = 13, .color = t.muted_foreground })) catch {};
    if (wide) inner.append(f.arena, zigui.text(value, .{ .size = 12, .muted = true, .truncate = true })) catch {};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 5 }, .rect_out = rect }, inner.toOwnedSlice(f.arena) catch &.{});
}

fn view_toggle(f: *Frame, app: *App, preview_ok: bool) *Node {
    const t = f.theme;
    // Without a preview renderer for this format, Preview is disabled and Raw reads as active.
    return zigui.row(.{ .bg = zigui.mix(t.background, t.muted, 0.5), .radius = 6, .pad = .{ .px = 2 }, .gap = .{ .px = 2 }, .cross = .center }, &.{
        seg(f, app, .preview, "Preview", preview_ok and app.response_view == .preview, !preview_ok),
        seg(f, app, .raw, "Raw", !preview_ok or app.response_view == .raw, false),
    });
}

fn seg(f: *Frame, app: *App, v: ResponseView, label: []const u8, active: bool, disabled: bool) *Node {
    const t = f.theme;
    const p = f.arena.create(ViewPick) catch unreachable;
    p.* = .{ .app = app, .view = v };
    const color = if (disabled) zigui.mix(t.muted_foreground, t.background, 0.5) else if (active) t.foreground else t.muted_foreground;
    return zigui.row(.{
        .pad = .{ .px = 8 },
        .radius = 4,
        .cross = .center,
        .bg = if (active) t.background else null,
        .on_click = if (disabled) null else select_view,
        .click_ctx = if (disabled) null else p,
    }, &.{
        zigui.text(label, .{ .size = 12, .color = color }),
    });
}
