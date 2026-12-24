const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const empty = @import("empty.zig");
const format = @import("format.zig");
const cookies = @import("../../net/http/cookies.zig");

const touch_list = @import("touch_list.zig");
const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;

// Cookies the response set (its Set-Cookie headers), parsed into a columned table. The jar
// (net/http/cookies.zig) captures these for replay; this view only shows what arrived.
pub fn view(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    if (cookies.count_in(resp.headers) == 0) {
        if (touch_list.is_touch) return touch_list.note(f, "No cookies", "This response set none.");
        return empty.view(f, .info, "No cookies in response.");
    }
    const hp = split_url(resp.url);
    // Real clock so a Max-Age cookie shows a real expiry date (~now+age), not epoch-relative.
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(app.sys.io, .real).nanoseconds, std.time.ns_per_ms));
    if (touch_list.is_touch) return touch_view(f, app, resp, hp.host, hp.path, now_ms);
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, header_row(f)) catch {};
    for (resp.headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.key, "set-cookie")) continue;
        const c = cookies.parse_set_cookie(f.arena, h.value, hp.host, hp.path, now_ms) orelse continue;
        rows.append(f.arena, row(f, c)) catch {};
    }
    return zigui.scroll(&app.response_scroll, .{ .grow = 1 }, zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{}));
}

const NAME_W: f32 = 150;
const DOMAIN_W: f32 = 150;
const PATH_W: f32 = 90;
const EXP_W: f32 = 150;

fn header_row(f: *Frame) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        zigui.row(.{ .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 12 }, .height = 30 }, &.{
            head_cell("Name", NAME_W),
            head_cell_grow("Value"),
            head_cell("Domain", DOMAIN_W),
            head_cell("Path", PATH_W),
            head_cell("Expires", EXP_W),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn row(f: *Frame, c: cookies.Cookie) *Node {
    const t = f.theme;
    const exp = if (c.expires_ms == 0) "Session" else format.saved_at(f.arena, c.expires_ms);
    return zigui.col(.{}, &.{
        zigui.row(.{ .cross = .flex_start, .pad = .{ .px = 12 }, .gap = .{ .px = 12 } }, &.{
            cell(c.name, NAME_W, t.foreground, true),
            zigui.row(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(c.value, .{ .size = 12, .font_family = MONO, .truncate = true })}),
            cell(c.domain, DOMAIN_W, t.muted_foreground, false),
            cell(c.path, PATH_W, t.muted_foreground, false),
            cell(exp, EXP_W, t.muted_foreground, false),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

// shrink = 0 on the fixed columns so a long value cell can't squeeze them (keeps the table aligned).
fn head_cell(label: []const u8, w: f32) *Node {
    return zigui.row(.{ .width = w, .shrink = 0 }, &.{zigui.text(label, .{ .size = 11, .weight = .semi_bold, .muted = true })});
}
fn head_cell_grow(label: []const u8) *Node {
    return zigui.row(.{ .grow = 1 }, &.{zigui.text(label, .{ .size = 11, .weight = .semi_bold, .muted = true })});
}
fn cell(txt: []const u8, w: f32, color: zigui.Rgba, mono: bool) *Node {
    return zigui.row(.{ .width = w, .shrink = 0 }, &.{zigui.text(txt, .{ .size = 12, .color = color, .font_family = if (mono) MONO else "", .truncate = true })});
}

// Host + path from a URL, for the cookie parser's domain/path defaults (best-effort).
fn split_url(url: []const u8) struct { host: []const u8, path: []const u8 } {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    var host = if (slash) |s| rest[0..s] else rest;
    const path = if (slash) |s| rest[s..] else "/";
    if (std.mem.indexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];
    if (std.mem.indexOfScalar(u8, host, ':')) |c| host = host[0..c];
    return .{ .host = host, .path = path };
}

// Phone: one row per cookie, its name over its value, then where it applies and until when.
fn touch_view(f: *Frame, app: *App, resp: *const model.ResponseRecord, host: []const u8, path: []const u8, now_ms: i64) *Node {
    var rows: std.ArrayList(*Node) = .empty;
    for (resp.headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.key, "set-cookie")) continue;
        const c = cookies.parse_set_cookie(f.arena, h.value, host, path, now_ms) orelse continue;
        const exp = if (c.expires_ms == 0) "Session" else format.saved_at(f.arena, c.expires_ms);
        const where = std.fmt.allocPrint(f.arena, "{s}{s} \u{00b7} {s}", .{ c.domain, c.path, exp }) catch "";
        rows.append(f.arena, touch_list.row(f, c.name, c.value, where, null, null, null)) catch {};
    }
    if (rows.items.len == 0) return touch_list.note(f, "No cookies", "This response set none.");
    const head = std.fmt.allocPrint(f.arena, "{d} Cookies", .{rows.items.len}) catch "Cookies";
    return touch_list.card(f, &app.response_scroll, head, rows.items);
}
