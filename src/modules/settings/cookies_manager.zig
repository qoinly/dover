const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const modal = @import("../../core/widget/modal.zig");
const cookies = @import("../../net/http/cookies.zig");
const format = @import("../response/format.zig");

// The cookie jar manager: inspect every cookie stored for this workspace, delete one, or clear
// them all. The jar is the send worker's, so rows read a frame-local snapshot; delete/clear
// mutate under the jar lock. Per-row delete keeps its identity in State (stable across the
// press and release the click needs), mirroring the sidebar's ctx pool.

const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;
const MAX_ROWS = 64;
const IDBUF = 96;

pub const State = struct {
    open: bool = false,
    scroll: zigui.ScrollState = .{},
    slots: [MAX_ROWS]Del = undefined,
};

const Del = struct {
    app: *App = undefined,
    name: [IDBUF]u8 = undefined,
    name_len: usize = 0,
    dom: [IDBUF]u8 = undefined,
    dom_len: usize = 0,
    path: [IDBUF]u8 = undefined,
    path_len: usize = 0,
};

pub fn open(app: *App) void {
    app.cookies_manager.open = true;
}
fn close(app: *App) void {
    app.cookies_manager.open = false;
}
fn clear_all(app: *App) void {
    cookies.jar().clear(app.sys.gpa);
}
fn del_clicked(ctx: ?*anyopaque) void {
    const d: *Del = @ptrCast(@alignCast(ctx.?));
    cookies.jar().remove(d.app.sys.gpa, d.name[0..d.name_len], d.dom[0..d.dom_len], d.path[0..d.path_len]);
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.cookies_manager.open) return null;
    const t = f.theme;
    const list = cookies.jar().snapshot(f.arena);
    return modal.centered(f, .{
        .width = 720,
        .height = @min(@as(f32, 540), f.size.height * 0.8),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        header(f, list.len),
        divider(t),
        body(f, app, list),
        divider(t),
        footer(f, list.len),
    });
}

fn header(f: *Frame, n: usize) *Node {
    const sub = std.fmt.allocPrint(f.arena, "{d} cookie{s} stored for this workspace.", .{ n, if (n == 1) "" else "s" }) catch "";
    return zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 3 } }, &.{
        zigui.text("Cookies", .{ .size = 16, .weight = .semi_bold }),
        zigui.text(sub, .{ .size = 12, .muted = true }),
    });
}

fn body(f: *Frame, app: *App, list: []const cookies.Cookie) *Node {
    if (list.len == 0) {
        return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center }, &.{
            zigui.text("No cookies stored yet.", .{ .size = 13, .muted = true }),
        });
    }
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, head_row(f)) catch {};
    for (list, 0..) |c, i| {
        if (i >= MAX_ROWS) break; // display cap; the jar itself is unbounded
        rows.append(f.arena, row(f, app, c, i)) catch {};
    }
    return zigui.scroll(&app.cookies_manager.scroll, .{ .grow = 1 }, zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{}));
}

const DOM_W: f32 = 150;
const NAME_W: f32 = 130;
const PATH_W: f32 = 80;
const EXP_W: f32 = 140;

fn head_row(f: *Frame) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        zigui.row(.{ .cross = .center, .pad = .{ .px = 16 }, .gap = .{ .px = 10 }, .height = 28 }, &.{
            hc("Domain", DOM_W), hc("Name", NAME_W), hcg("Value"), hc("Path", PATH_W), hc("Expires", EXP_W), sp(24),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn row(f: *Frame, app: *App, c: cookies.Cookie, i: usize) *Node {
    const t = f.theme;
    const exp = if (c.expires_ms == 0) "Session" else format.saved_at(f.arena, c.expires_ms);
    const d = &app.cookies_manager.slots[i];
    d.app = app;
    copy(&d.name, &d.name_len, c.name);
    copy(&d.dom, &d.dom_len, c.domain);
    copy(&d.path, &d.path_len, c.path);
    return zigui.col(.{}, &.{
        zigui.row(.{ .cross = .center, .pad = .{ .px = 16 }, .gap = .{ .px = 10 } }, &.{
            dc(c.domain, DOM_W, t.muted_foreground, false),
            dc(c.name, NAME_W, t.foreground, true),
            zigui.row(.{ .grow = 1 }, &.{zigui.text(c.value, .{ .size = 12, .font_family = MONO, .truncate = true })}),
            dc(c.path, PATH_W, t.muted_foreground, false),
            dc(exp, EXP_W, t.muted_foreground, false),
            zigui.col(.{ .width = 24, .cross = .center, .justify = .center, .on_click = del_clicked, .click_ctx = d }, &.{
                zigui.icon(.trash, .{ .size = 14, .color = t.muted_foreground }),
            }),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn footer(f: *Frame, n: usize) *Node {
    _ = f;
    return zigui.row(.{ .height = 52, .cross = .center, .pad = .{ .px = 16 }, .justify = .space_between }, &.{
        zigui.button("Clear All", .{ .variant = .outline, .size = .sm, .icon = .trash, .disabled = n == 0, .on_click = if (n == 0) null else zigui.on(App, clear_all) }),
        zigui.button("Done", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, close) }),
    });
}

fn hc(label: []const u8, w: f32) *Node {
    return zigui.row(.{ .width = w }, &.{zigui.text(label, .{ .size = 11, .weight = .semi_bold, .muted = true })});
}
fn hcg(label: []const u8) *Node {
    return zigui.row(.{ .grow = 1 }, &.{zigui.text(label, .{ .size = 11, .weight = .semi_bold, .muted = true })});
}
fn dc(txt: []const u8, w: f32, color: zigui.Rgba, mono: bool) *Node {
    return zigui.row(.{ .width = w }, &.{zigui.text(txt, .{ .size = 12, .color = color, .font_family = if (mono) MONO else "", .truncate = true })});
}
fn sp(w: f32) *Node {
    return zigui.col(.{ .width = w }, &.{});
}
fn divider(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .bg = t.border }, &.{});
}
fn copy(buf: []u8, len: *usize, src: []const u8) void {
    const n = @min(src.len, buf.len);
    @memcpy(buf[0..n], src[0..n]);
    len.* = n;
}
