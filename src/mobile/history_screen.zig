// The mobile History tab: this workspace's sent requests. A summary card on top (how many,
// how many succeeded, the typical time, and a strip of recent response times), filter
// chips, then the sends grouped by day. Tapping a row reopens that request.
const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const color_maps = @import("../core/theme/color_maps.zig");
const fonts = @import("../core/theme/fonts.zig");
const format = @import("../modules/response/format.zig");
const tabs = @import("../modules/tabs/tabs.zig");
const model = @import("../model/root.zig");
const history = @import("../history.zig");
const history_store = @import("../store/history_store.zig");
const stats = @import("../history_stats.zig");
const haptic = @import("haptic.zig");
const collections_list = @import("collections_list.zig");

const Entry = history.Entry;
const is_cupertino = builtin.os.tag == .ios;
// A two-line row: UIKit's subtitle cell (69.33pt, a 17pt title) or Material's two-line list
// item (72dp, a 16sp title); the mono second line 13 on iOS, 14 on Android.
const ROW_H: f32 = if (is_cupertino) 208.0 / 3.0 else 72;
const TITLE_SIZE: f32 = if (is_cupertino) 17 else 16;
const LINE2_SIZE: f32 = if (is_cupertino) 13 else 14;
// The row's edge and badge-to-text gap are the collections list's, so the text, and the
// divider under it, start where they do there (iOS 20/14, Material 16/16).
const ROW_PAD: f32 = collections_list.EDGE;
const ROW_GAP: f32 = collections_list.LEAD_GAP;
const STRIP_MAX = stats.STRIP_MAX;
const STRIP_H: f32 = 40;
const CLEAR_ARM_S: f64 = 4;

const Filter = enum { all, failed };
var filter: Filter = .all;
// Clear asks twice: the first tap arms it for a few seconds, the second clears.
var clear_armed_at: f64 = -1;

const failed = stats.failed;

pub fn view(f: *Frame, app: *App) *Node {
    var buf: [history.CAP]*const Entry = undefined;
    const all = app.history.of_workspace(app.workspace_id(), &buf);
    if (all.len == 0) return empty(f, "No requests sent yet", "Requests you send show up here.");

    var fails: usize = 0;
    for (all) |e| fails += @intFromBool(failed(e));
    if (filter == .failed and fails == 0) filter = .all;

    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 12 } }, &.{
        summary(f, all),
        toolbar(f, app, all.len, fails),
    })) catch {};

    const now = format.local(now_ms(app));
    // One grouped section per day, headed by the day, as a phone's lists are.
    var group: std.ArrayList(*Node) = .empty;
    var group_label: []const u8 = "";
    var group_day: ?i64 = null;
    for (all) |e| {
        if (filter == .failed and !failed(e)) continue;
        const day = format.local(e.sent_at).day;
        if (group_day == null or group_day.? != day) {
            if (group.items.len > 0) kids.append(f.arena, section(f, group_label, group.items)) catch {};
            group = .empty;
            group_label = day_label(f, e.sent_at, now.day);
            group_day = day;
        }
        group.append(f.arena, row(f, app, e)) catch {};
    }
    if (group.items.len > 0) kids.append(f.arena, section(f, group_label, group.items)) catch {};
    kids.append(f.arena, zigui.col(.{ .height = 24, .shrink = 0 }, &.{})) catch {};
    return zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{});
}

fn section(f: *Frame, label: []const u8, rows: []const *Node) *Node {
    std.debug.assert(rows.len > 0);
    std.debug.assert(label.len > 0);
    return zigui.adaptive.list_section(.{
        .header = label,
        .raised = true,
        .divider_inset = ROW_PAD + collections_list.BADGE_LEAD,
    }, f.arena.dupe(*Node, rows) catch rows);
}

fn now_ms(app: *App) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(app.sys.io, .real).nanoseconds, std.time.ns_per_ms));
}

fn empty(f: *Frame, title: []const u8, body: []const u8) *Node {
    const t = f.theme;
    // The list scrolls, so `grow` cannot center this; a fixed lead puts it near the middle.
    return zigui.col(.{ .cross = .center, .pad = .{ .px = 32 }, .gap = .{ .px = 10 } }, &.{
        zigui.col(.{ .height = 140, .shrink = 0 }, &.{}),
        zigui.col(.{ .width = 64, .height = 64, .shrink = 0, .radius = 32, .bg = color_maps.sunken(t), .cross = .center, .justify = .center }, &.{
            zigui.icon(.clock, .{ .size = 28, .color = t.muted_foreground }),
        }),
        zigui.col(.{ .height = 4, .shrink = 0 }, &.{}),
        zigui.text(title, .{ .size = 16, .weight = .semi_bold, .color = t.foreground }),
        zigui.text(body, .{ .size = 13, .color = t.muted_foreground }),
    });
}

fn summary(f: *Frame, all: []const *const Entry) *Node {
    const t = f.theme;
    const sum = stats.summarize(all);
    const median = sum.median_ms;
    const pct = sum.pct;
    return zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 14 }, .radius = 16, .bg = color_maps.raised(t) }, &.{
        // Three equal cells split by hairlines with equal room on both sides, each right-aligned
        // so the numbers line up on the cell edges like a table's figure column.
        zigui.row(.{ .name = "stats" }, &.{
            stat(f, "stat0", std.fmt.allocPrint(f.arena, "{d}", .{all.len}) catch "", "Requests", t.foreground),
            stat_rule(f),
            stat(f, "stat1", std.fmt.allocPrint(f.arena, "{d}%", .{pct}) catch "", "Succeeded", if (pct == 100) color_maps.status_color(200, t) else if (pct >= 90) t.foreground else color_maps.status_color(400, t)),
            stat_rule(f),
            stat(f, "stat2", tight(f, format.duration(f.arena, median)), "Median", t.foreground),
        }),
        strip(f, all),
    });
}

const STAT_GAP: f32 = 14;

fn stat_rule(f: *Frame) *Node {
    return zigui.row(.{ .shrink = 0 }, &.{
        zigui.col(.{ .width = STAT_GAP, .shrink = 0 }, &.{}),
        zigui.col(.{ .width = 1, .shrink = 0, .bg = f.theme.border }, &.{}),
        zigui.col(.{ .width = STAT_GAP, .shrink = 0 }, &.{}),
    });
}

fn stat(f: *Frame, name: []const u8, value: []const u8, label: []const u8, color: zigui.Rgba) *Node {
    const t = f.theme;
    return zigui.col(.{ .name = name, .grow = 1, .basis = 0, .min_width = 0, .cross = .flex_end, .gap = .{ .px = 2 } }, &.{
        zigui.text(value, .{ .size = 20, .weight = .semi_bold, .color = color, .font_family = fonts.mono }),
        zigui.text(label, .{ .size = 12, .color = t.muted_foreground, .truncate = true }),
    });
}

// "1.35 s" as "1.35s": a stat reads cleaner with the unit attached.
fn tight(f: *Frame, s: []const u8) []const u8 {
    return std.mem.replaceOwned(u8, f.arena, s, " ", "") catch s;
}

// The last sends as bars across the full card, oldest left: height is the response time,
// color the outcome, so a slow or failing stretch shows before reading a single row. The
// strip always has STRIP_MAX slots; unused ones stay as faint stubs on the left, which is
// what makes the right edge read as "now".
fn strip(f: *Frame, all: []const *const Entry) *Node {
    const t = f.theme;
    var slots: [STRIP_MAX]stats.Bar = undefined;
    const shown = stats.strip(all, &slots);
    const n = shown.len;
    var bars: std.ArrayList(*Node) = .empty;
    var stub = t.muted_foreground;
    stub.a = 0.18;
    for (0..STRIP_MAX - n) |_| bars.append(f.arena, bar(f, 3, stub)) catch {};
    for (shown) |b| {
        const c = if (b.bad) t.destructive else color_maps.status_color(b.status, t);
        bars.append(f.arena, bar(f, 4 + (STRIP_H - 4) * b.share, c)) catch {};
    }
    return zigui.row(.{ .height = STRIP_H, .shrink = 0, .cross = .flex_end, .gap = .{ .px = 3 } }, bars.toOwnedSlice(f.arena) catch &.{});
}

fn bar(f: *Frame, h: f32, c: zigui.Rgba) *Node {
    _ = f;
    return zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0, .height = h, .radius = 2, .bg = c }, &.{});
}

fn show_all(_: *App) void {
    if (filter != .all) haptic.select();
    filter = .all;
}
fn show_failed(_: *App) void {
    if (filter != .failed) haptic.select();
    filter = .failed;
}

fn clear(app: *App) void {
    if (clear_armed_at < 0) {
        clear_armed_at = 0; // the view stamps the clock; a handler has none
        return;
    }
    haptic.hold();
    app.history.clear_workspace(app.workspace_id());
    history_store.save(app.sys, &app.history);
    clear_armed_at = -1;
    filter = .all;
    app.toast("History cleared", .default);
}

fn toolbar(f: *Frame, app: *App, total: usize, fails: usize) *Node {
    const t = f.theme;
    if (clear_armed_at == 0) clear_armed_at = f.time;
    const armed = clear_armed_at > 0 and f.time - clear_armed_at < CLEAR_ARM_S;
    if (clear_armed_at > 0 and !armed) clear_armed_at = -1;
    if (armed) zigui.request_redraw_after(CLEAR_ARM_S - (f.time - clear_armed_at) + 0.05);
    const pick = if (builtin.os.tag == .ios) zigui.col(.{ .grow = 1 }, &.{
        filter_segmented(f, app, total, fails),
    }) else zigui.row(.{ .grow = 1, .cross = .center, .gap = .{ .px = 8 } }, &.{
        chip(f, app, "All", total, filter == .all, show_all),
        chip(f, app, "Failed", fails, filter == .failed, show_failed),
        zigui.col(.{ .grow = 1 }, &.{}),
    });
    if (!is_cupertino) return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{ pick, clear_button(f, app, armed) });
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        pick,
        zigui.row(.{
            .height = 34,
            .shrink = 0,
            .cross = .center,
            .gap = .{ .px = 6 },
            .pad = .{ .px = 10 },
            .radius = 17,
            .bg = if (armed) zigui.mix(t.background, t.destructive, 0.22) else null,
            .hover_bg = zigui.mix(t.background, t.foreground, 0.08),
            .on_click = zigui.on(App, clear),
            .click_ctx = app,
        }, &.{
            zigui.icon(.trash, .{ .size = 15, .color = if (armed) t.destructive else t.muted_foreground }),
            zigui.text(if (armed) "Tap Again to Clear" else "Clear", .{ .size = 13, .weight = .medium, .color = if (armed) t.destructive else t.muted_foreground }),
        }),
    });
}

// iOS: All / Failed as the native segmented control, each with its count.
var filter_state: zigui.cupertino.SegmentedState = .{};

fn filter_segmented(f: *Frame, app: *App, total: usize, fails: usize) *Node {
    const n = struct {
        fn str(fr: *Frame, v: usize) []const u8 {
            return std.fmt.allocPrint(fr.arena, "{d}", .{v}) catch "";
        }
    };
    return zigui.cupertino.segmented(f, .{
        .state = &filter_state,
        .items = &.{
            .{ .label = "All", .detail = n.str(f, total) },
            .{ .label = "Failed", .detail = n.str(f, fails) },
        },
        .selected = @backingInt(filter),
        .on_select = pick_filter,
        .ctx = app,
    });
}

fn pick_filter(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (index == 0) show_all(app) else show_failed(app);
}

// M3's filter chip: 32dp, 8dp corners, Label Large (14 medium). Selected, it fills with the
// secondary container (here a primary tint) and leads with an 18dp check, 8 in; unselected, a
// 1dp outline and 16 in. The count follows the label in the same style. A filter with nothing to
// show is disabled, at M3's 38%, as picking it would fall back to All at once.
const CHIP_H: f32 = 32;
const CHIP_CHECK: f32 = 18;

fn chip(f: *Frame, app: *App, label: []const u8, count: usize, on: bool, comptime pick: fn (*App) void) *Node {
    const t = f.theme;
    const off = count == 0 and !on;
    const fg = if (on) t.foreground else if (off) zigui.mix(t.background, t.foreground, 0.38) else t.muted_foreground;
    const text = std.fmt.allocPrint(f.arena, "{s} {d}", .{ label, count }) catch label;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .width = if (on) 8 else 16, .shrink = 0 }, &.{})) catch {};
    if (on) {
        kids.append(f.arena, zigui.icon(.check, .{ .size = CHIP_CHECK, .color = t.foreground })) catch {};
        kids.append(f.arena, zigui.col(.{ .width = 8, .shrink = 0 }, &.{})) catch {};
    }
    kids.append(f.arena, zigui.text(text, .{ .size = 14, .weight = .medium, .color = fg })) catch {};
    kids.append(f.arena, zigui.col(.{ .width = 16, .shrink = 0 }, &.{})) catch {};
    return zigui.row(.{
        .height = CHIP_H,
        .shrink = 0,
        .cross = .center,
        .radius = 8,
        .bg = if (on) zigui.mix(t.background, t.primary, 0.16) else null,
        .border = if (on) null else if (off) zigui.mix(t.background, t.border, 0.5) else t.border,
        .hover_bg = if (on or off) null else zigui.mix(t.background, t.foreground, 0.06),
        .on_click = if (off) null else zigui.on(App, pick),
        .click_ctx = app,
        .semantics = &.{ .flags = .{ .selected = on, .disabled = off } },
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// M3's text button with a leading icon: 40dp, full round, an 18dp glyph 12 in, Label Large, 16
// trailing, in primary. Armed for the second tap, it turns destructive on a light tint.
fn clear_button(f: *Frame, app: *App, armed: bool) *Node {
    const t = f.theme;
    const fg = if (armed) t.destructive else t.primary;
    return zigui.row(.{
        .height = 40,
        .shrink = 0,
        .cross = .center,
        .radius = 20,
        .bg = if (armed) zigui.mix(t.background, t.destructive, 0.12) else null,
        .hover_bg = zigui.mix(t.background, t.primary, 0.08),
        .on_click = zigui.on(App, clear),
        .click_ctx = app,
    }, &.{
        zigui.col(.{ .width = 12, .shrink = 0 }, &.{}),
        zigui.icon(.trash, .{ .size = 18, .color = fg }),
        zigui.col(.{ .width = 8, .shrink = 0 }, &.{}),
        zigui.text(if (armed) "Tap Again to Clear" else "Clear", .{ .size = 14, .weight = .medium, .color = fg }),
        zigui.col(.{ .width = 16, .shrink = 0 }, &.{}),
    });
}

const wdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

fn day_label(f: *Frame, ms: i64, today: i64) []const u8 {
    const l = format.local(ms);
    if (l.day == today) return "Today";
    if (l.day == today - 1) return "Yesterday";
    return std.fmt.allocPrint(f.arena, "{s}, {d} {s}", .{ wdays[l.wday], l.mday, format.month_names[l.mon] }) catch "";
}

const Tap = struct { app: *App, rid: [64]u8 = undefined, len: usize = 0, gone: bool = false };

fn tap(ctx: ?*anyopaque) void {
    const p: *Tap = @ptrCast(@alignCast(ctx.?));
    if (p.gone or p.len == 0) {
        p.app.toast("That request was deleted", .default);
        return;
    }
    tabs.open(p.app, p.rid[0..p.len]);
}

fn row(f: *Frame, app: *App, e: *const Entry) *Node {
    const t = f.theme;
    const req = find(app.workspace, e.rid());
    const p = f.arena.create(Tap) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .gone = req == null };
    p.len = @min(e.rid().len, p.rid.len);
    @memcpy(p.rid[0..p.len], e.rid()[0..p.len]);

    const l = format.local(e.sent_at);
    const clock = std.fmt.allocPrint(f.arena, "{d:0>2}:{d:0>2}", .{ @as(u32, l.hour), @as(u32, l.min) }) catch "";
    const name = if (req) |r| (if (r.name.len > 0) r.name else "Untitled request") else "Deleted request";

    return zigui.row(.{
        .height = ROW_H,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = ROW_GAP },
        .pad = .{ .px = ROW_PAD },
        .hover_bg = zigui.mix(zigui.adaptive.raised_surface(), t.foreground, 0.06),
        .on_click = tap,
        .click_ctx = p,
        // One send of one request, by its place in the log: never shared, even by two sends of
        // a request in the same millisecond.
        .semantics = &.{ .key = e.seq + 1 },
    }, &.{
        collections_list.badge(f, e.method.label(), color_maps.method_color(e.method, t)),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 4 } }, &.{
            zigui.text(name, .{ .size = TITLE_SIZE, .color = if (req == null) t.muted_foreground else t.foreground, .truncate = true }),
            zigui.row(.{ .cross = .center, .gap = .{ .px = 8 }, .min_width = 0 }, &.{
                zigui.text(clock, .{ .size = LINE2_SIZE, .color = t.muted_foreground, .font_family = fonts.mono }),
                zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
                    zigui.text(path_of(e.url()), .{ .size = LINE2_SIZE, .color = t.muted_foreground, .font_family = fonts.mono, .truncate = true }),
                }),
            }),
        }),
        zigui.col(.{ .shrink = 0, .cross = .flex_end, .gap = .{ .px = 5 } }, &.{
            status_pill(f, e),
            zigui.text(tight(f, format.duration(f.arena, e.duration_ms)), .{ .size = 12, .color = t.muted_foreground, .font_family = fonts.mono }),
        }),
    });
}

// The status, or with checks that failed, the status in red with a cross and their count.
fn status_pill(f: *Frame, e: *const Entry) *Node {
    const t = f.theme;
    const bad = e.status == 0 or e.checks_failed > 0;
    const c = if (bad) t.destructive else color_maps.status_color(e.status, t);
    const label = if (e.status == 0) "Failed" else std.fmt.allocPrint(f.arena, "{d}", .{e.status}) catch "";
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .width = 7, .shrink = 0 }, &.{})) catch {};
    kids.append(f.arena, zigui.text(label, .{ .size = 12, .weight = .semi_bold, .color = c, .font_family = fonts.mono })) catch {};
    if (e.status != 0 and e.checks_failed > 0) {
        const n = std.fmt.allocPrint(f.arena, "{d}", .{e.checks_failed}) catch "";
        kids.append(f.arena, zigui.col(.{ .width = 5, .shrink = 0 }, &.{})) catch {};
        kids.append(f.arena, zigui.icon(.close_circle, .{ .size = 11, .color = c })) catch {};
        kids.append(f.arena, zigui.col(.{ .width = 2, .shrink = 0 }, &.{})) catch {};
        kids.append(f.arena, zigui.text(n, .{ .size = 12, .weight = .semi_bold, .color = c, .font_family = fonts.mono })) catch {};
    }
    kids.append(f.arena, zigui.col(.{ .width = 7, .shrink = 0 }, &.{})) catch {};
    return zigui.row(.{
        .height = 22,
        .shrink = 0,
        .cross = .center,
        .radius = 6,
        .bg = zigui.mix(color_maps.raised(t), c, 0.18),
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// The path and query of a URL, without the scheme and host.
fn path_of(u: []const u8) []const u8 {
    const after = if (std.mem.indexOf(u8, u, "://")) |s| u[s + 3 ..] else u;
    if (std.mem.indexOfScalar(u8, after, '/')) |slash| return after[slash..];
    return u;
}

fn find(ws: *const model.Workspace, rid: []const u8) ?*const model.Request {
    for (ws.collections) |*c| if (find_in(c.requests, c.folders, rid)) |r| return r;
    return null;
}

fn find_in(requests: []const model.Request, folders: []const model.Folder, rid: []const u8) ?*const model.Request {
    for (requests) |*r| if (std.mem.eql(u8, r.id, rid)) return r;
    for (folders) |*fl| if (find_in(fl.requests, fl.folders, rid)) |r| return r;
    return null;
}
