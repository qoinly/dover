const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const color_maps = @import("../../core/theme/color_maps.zig");
const fonts = @import("../../core/theme/fonts.zig");
const format = @import("../response/format.zig");
const tabs = @import("../tabs/tabs.zig");
const history = @import("../../history.zig");
const history_store = @import("../../store/history_store.zig");
const stats = @import("../../history_stats.zig");
const filter = @import("filter.zig");

// The desktop History view, in the phone History's shape: a summary card (how many, how many
// succeeded, the median time, a strip of recent response times), the All/Failed filter and a
// search, then the sends grouped by day. A row opens in place to reopen that send.

const Entry = history.Entry;
const MONO = fonts.mono;
const SEARCH_ID: u32 = 8200;
const EDGE: f32 = 24; // the dialog's inner edge
const ROW_H: f32 = 52;
const ROW_PAD: f32 = 16;
const BADGE_W: f32 = 58;
const STATUS_W: f32 = 84;
const TOOK_W: f32 = 64;
const CLOCK_W: f32 = 44;
const STRIP_H: f32 = 36;
// Where a row's text starts inside its card's 4pt inset: the row pad, the badge, the gap.
const TEXT_X: f32 = ROW_PAD - 4 + BADGE_W + 14;
const CLEAR_ARM_S: f64 = 4;

const Pick = struct { app: *App = undefined, seq: u64 = 0 };

pub const State = struct {
    open: bool = false,
    query: zigui.TextField = .{},
    // The search field holds the caret; the editors' register is cleared under any overlay.
    focused: bool = false,
    filter: filter.Filter = .all,
    sel_seq: ?u64 = null, // the send opened in place, if any
    scroll: zigui.ScrollState = .{},
    clear_armed_at: f64 = -1,
    picks: [history.CAP]Pick = undefined,
};

pub fn open(app: *App) void {
    const s = &app.history_view;
    s.open = true;
    s.sel_seq = null;
    s.clear_armed_at = -1;
    s.scroll = .{};
    s.focused = false;
}

fn close(app: *App) void {
    app.history_view.open = false;
    app.history_view.focused = false;
}

fn focus_search(app: *App) void {
    app.history_view.focused = true;
}

fn show_all(app: *App) void {
    app.history_view.filter = .all;
}
fn show_failed(app: *App) void {
    app.history_view.filter = .failed;
}

fn pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    const s = &p.app.history_view;
    s.sel_seq = if (s.sel_seq == p.seq) null else p.seq;
    s.focused = false;
}

fn now_ms(app: *App) i64 {
    const ns = std.Io.Timestamp.now(app.sys.io, .real).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

fn keys(app: *App, shown: []const *const Entry) void {
    for (zigui.key_presses()) |ev| switch (ev.code) {
        .escape => return close(app),
        .up, .down => {
            if (shown.len == 0) return;
            var at: ?usize = null;
            for (shown, 0..) |e, i| if (app.history_view.sel_seq == e.seq) {
                at = i;
            };
            const next = if (at) |i|
                (if (ev.code == .up) i -| 1 else @min(i + 1, shown.len - 1))
            else
                0;
            app.history_view.sel_seq = shown[next].seq;
        },
        else => {},
    };
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.history_view.open) return null;
    const s = &app.history_view;
    const t = f.theme;
    var buf: [history.CAP]*const Entry = undefined;
    const all = app.history.of_workspace(app.workspace_id(), &buf);
    var names: [history.CAP][]const u8 = undefined;
    for (all, 0..) |e, i| names[i] = if (filter.find_request(app.workspace, e.rid())) |r| r.name else "";
    const sum = stats.summarize(all);
    if (s.filter == .failed and sum.fails == 0) s.filter = .all;
    var out: [history.CAP]*const Entry = undefined;
    const shown = filter.select(all, names[0..all.len], s.query.slice(), s.filter, &out);
    if (!s.focused) keys(app, shown);
    if (!s.open) return null;

    const modal = @import("../../core/widget/modal.zig");
    const opts: modal.Opts = .{
        .width = @min(@as(f32, 820), f.size.width - 64),
        .height = @min(@as(f32, 760), f.size.height - 72),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
        .escape = false, // keys() reads it
    };
    if (all.len == 0) return modal.centered(f, opts, &.{
        header(f, app),
        hairline(t),
        zigui.col(.{ .grow = 1, .justify = .center }, &.{
            empty(f, "No requests sent yet", "Requests you send show up here."),
        }),
        hairline(t),
        footer(f, app),
    });

    // Only the list scrolls: the summary and the filter row stay put above it.
    var list: std.ArrayList(*Node) = .empty;
    if (shown.len == 0)
        list.append(f.arena, empty(f, "Nothing matches", "Try another word, or show every send.")) catch {}
    else
        groups(f, app, shown, &list);
    return modal.centered(f, opts, &.{
        header(f, app),
        hairline(t),
        zigui.col(.{ .shrink = 0, .pad = .{ .px = EDGE }, .gap = .{ .px = 20 } }, &.{
            summary(f, all, sum),
            toolbar(f, app, sum),
        }),
        hairline(t),
        zigui.scroll(&s.scroll, .{ .grow = 1 }, zigui.col(.{
            .pad = .{ .px = EDGE },
            .gap = .{ .px = 20 },
        }, list.toOwnedSlice(f.arena) catch &.{})),
        hairline(t),
        footer(f, app),
    });
}

fn hairline(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .shrink = 0, .bg = t.border }, &.{});
}

fn header(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const sub = std.fmt.allocPrint(f.arena, "Sends in {s}, newest first.", .{app.workspace_name}) catch "";
    return zigui.row(.{ .height = 72, .shrink = 0, .cross = .center }, &.{
        zigui.col(.{ .width = EDGE, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .gap = .{ .px = 4 } }, &.{
            zigui.text("History", .{ .size = 17, .weight = .semi_bold, .color = t.foreground, .heading = true }),
            zigui.text(sub, .{ .size = 12.5, .color = t.muted_foreground }),
        }),
        zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Close history", .on_click = zigui.on(App, close) }),
        zigui.col(.{ .width = EDGE - 8, .shrink = 0 }, &.{}),
    });
}

fn empty(f: *Frame, title: []const u8, body: []const u8) *Node {
    const t = f.theme;
    return zigui.col(.{ .cross = .center, .gap = .{ .px = 10 }, .pad = .{ .px = 48 } }, &.{
        zigui.col(.{ .width = 56, .height = 56, .radius = 28, .bg = color_maps.sunken(t), .cross = .center, .justify = .center }, &.{
            zigui.icon(.clock, .{ .size = 24, .color = t.muted_foreground }),
        }),
        zigui.col(.{ .height = 2, .shrink = 0 }, &.{}),
        zigui.text(title, .{ .size = 15, .weight = .semi_bold, .color = t.foreground }),
        zigui.text(body, .{ .size = 13, .color = t.muted_foreground }),
    });
}

fn card(f: *Frame, cfg_pad: f32, gap: f32, kids: []const *Node) *Node {
    const t = f.theme;
    return zigui.col(.{
        .pad = .{ .px = cfg_pad },
        .gap = .{ .px = gap },
        .radius = 12,
        .bg = color_maps.raised(t),
        .border = t.border,
        .border_width = 1,
    }, kids);
}

fn summary(f: *Frame, all: []const *const Entry, sum: stats.Summary) *Node {
    const t = f.theme;
    const ok_color = if (sum.pct == 100)
        color_maps.status_color(200, t)
    else if (sum.pct >= 90) t.foreground else color_maps.status_color(400, t);
    const median = std.mem.replaceOwned(u8, f.arena, format.duration(f.arena, sum.median_ms), " ", "") catch "";
    return card(f, 18, 14, &.{
        zigui.row(.{}, &.{
            stat(f, std.fmt.allocPrint(f.arena, "{d}", .{sum.total}) catch "", "Requests", t.foreground),
            rule(f),
            stat(f, std.fmt.allocPrint(f.arena, "{d}%", .{sum.pct}) catch "", "Succeeded", ok_color),
            rule(f),
            stat(f, std.fmt.allocPrint(f.arena, "{d}", .{sum.fails}) catch "", "Failed", if (sum.fails > 0) t.destructive else t.foreground),
            rule(f),
            stat(f, median, "Median time", t.foreground),
        }),
        strip(f, all),
        zigui.row(.{ .justify = .space_between }, &.{
            zigui.text("Older", .{ .size = 11, .color = t.muted_foreground }),
            zigui.text("Last 30 sends by response time", .{ .size = 11, .color = t.muted_foreground }),
            zigui.text("Newest", .{ .size = 11, .color = t.muted_foreground }),
        }),
    });
}

fn rule(f: *Frame) *Node {
    return zigui.row(.{ .shrink = 0 }, &.{
        zigui.col(.{ .width = 20, .shrink = 0 }, &.{}),
        zigui.col(.{ .width = 1, .shrink = 0, .bg = f.theme.border }, &.{}),
        zigui.col(.{ .width = 20, .shrink = 0 }, &.{}),
    });
}

fn stat(f: *Frame, value: []const u8, label: []const u8, color: zigui.Rgba) *Node {
    return zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0, .gap = .{ .px = 4 } }, &.{
        zigui.text(value, .{ .size = 22, .weight = .semi_bold, .color = color, .font_family = MONO }),
        zigui.text(label, .{ .size = 12, .color = f.theme.muted_foreground, .truncate = true }),
    });
}

// The phone's strip: every slot drawn, the unused ones as faint stubs on the left, so the
// right edge reads as now.
fn strip(f: *Frame, all: []const *const Entry) *Node {
    const t = f.theme;
    var slots: [stats.STRIP_MAX]stats.Bar = undefined;
    const shown = stats.strip(all, &slots);
    var bars: std.ArrayList(*Node) = .empty;
    var stub = t.muted_foreground;
    stub.a = 0.18;
    for (0..stats.STRIP_MAX - shown.len) |_| bars.append(f.arena, bar(3, stub)) catch {};
    for (shown) |b| {
        const c = if (b.bad) t.destructive else color_maps.status_color(b.status, t);
        bars.append(f.arena, bar(4 + (STRIP_H - 4) * b.share, c)) catch {};
    }
    return zigui.row(.{ .height = STRIP_H, .shrink = 0, .cross = .flex_end, .gap = .{ .px = 4 } }, bars.toOwnedSlice(f.arena) catch &.{});
}

fn bar(h: f32, c: zigui.Rgba) *Node {
    return zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0, .height = h, .radius = 2, .bg = c }, &.{});
}

fn clear(app: *App) void {
    const s = &app.history_view;
    if (s.clear_armed_at < 0) {
        s.clear_armed_at = 0; // the view stamps the clock; a handler has none
        return;
    }
    app.history.clear_workspace(app.workspace_id());
    history_store.save(app.sys, &app.history);
    s.clear_armed_at = -1;
    s.sel_seq = null;
    s.filter = .all;
    app.toast("History cleared", .default);
}

fn toolbar(f: *Frame, app: *App, sum: stats.Summary) *Node {
    const t = f.theme;
    const s = &app.history_view;
    return zigui.row(.{ .height = 36, .shrink = 0, .cross = .center, .gap = .{ .px = 10 } }, &.{
        segment(f, app, "All", sum.total, s.filter == .all, false, show_all),
        segment(f, app, "Failed", sum.fails, s.filter == .failed, sum.fails == 0, show_failed),
        zigui.col(.{ .grow = 1 }, &.{}),
        zigui.row(.{
            .width = 280,
            .height = 34,
            .cross = .center,
            .gap = .{ .px = 4 },
            .radius = 8,
            .border = if (s.focused) t.ring else t.border,
            .border_width = 1,
            .bg = t.background,
        }, &.{
            zigui.col(.{ .width = 6, .shrink = 0 }, &.{}),
            zigui.icon(.search, .{ .size = 14, .color = t.muted_foreground }),
            zigui.col(.{ .grow = 1 }, &.{
                zigui.text_input(&s.query, .{
                    .id = SEARCH_ID,
                    .placeholder = "Search sends",
                    .frameless = true,
                    .focused = s.focused,
                    .on_focus = zigui.on(App, focus_search),
                }),
            }),
        }),
    });
}

// Clear on the left, behind a second click, and Done on the right.
fn footer(f: *Frame, app: *App) *Node {
    const s = &app.history_view;
    if (s.clear_armed_at == 0) s.clear_armed_at = f.time;
    const armed = s.clear_armed_at > 0 and f.time - s.clear_armed_at < CLEAR_ARM_S;
    if (s.clear_armed_at > 0 and !armed) s.clear_armed_at = -1;
    if (armed) zigui.request_redraw_after(CLEAR_ARM_S - (f.time - s.clear_armed_at) + 0.05);
    const any = app.history.len() > 0;
    return zigui.row(.{ .height = 60, .shrink = 0, .cross = .center }, &.{
        zigui.col(.{ .width = EDGE, .shrink = 0 }, &.{}),
        zigui.button(if (armed) "Click Again to Clear" else "Clear History", .{
            .variant = .destructive,
            .size = .sm,
            .icon = .trash,
            .disabled = !any,
            .on_click = if (any) zigui.on(App, clear) else null,
        }),
        zigui.col(.{ .grow = 1 }, &.{}),
        zigui.button("Done", .{ .size = .sm, .on_click = zigui.on(App, close) }),
        zigui.col(.{ .width = EDGE, .shrink = 0 }, &.{}),
    });
}

// One half of the All/Failed control: a pill with its count, filled when chosen.
fn segment(f: *Frame, app: *App, label: []const u8, count: usize, on: bool, off: bool, comptime then: fn (*App) void) *Node {
    const t = f.theme;
    const fg = if (on) t.foreground else if (off) zigui.mix(t.background, t.muted_foreground, 0.5) else t.muted_foreground;
    return zigui.row(.{
        .height = 32,
        .cross = .center,
        .gap = .{ .px = 7 },
        .pad = .{ .px = 12 },
        .radius = 8,
        .bg = if (on) t.muted else null,
        .hover_bg = if (on or off) null else zigui.mix(t.background, t.muted, 0.5),
        .on_click = if (off) null else zigui.on(App, then),
        .click_ctx = app,
        .semantics = &.{ .flags = .{ .selected = on, .disabled = off } },
    }, &.{
        zigui.text(label, .{ .size = 13, .weight = .medium, .color = fg }),
        zigui.text(std.fmt.allocPrint(f.arena, "{d}", .{count}) catch "", .{ .size = 12, .color = t.muted_foreground, .font_family = MONO }),
    });
}

fn groups(f: *Frame, app: *App, shown: []const *const Entry, out: *std.ArrayList(*Node)) void {
    const t = f.theme;
    const today = format.local(now_ms(app)).day;
    var rows: std.ArrayList(*Node) = .empty;
    var label: []const u8 = "";
    var day: ?i64 = null;
    for (shown, 0..) |e, i| {
        const l = format.local(e.sent_at);
        if (day == null or day.? != l.day) {
            if (rows.items.len > 0) out.append(f.arena, group(f, label, rows.items)) catch {};
            rows = .empty;
            day = l.day;
            const lb = f.arena.alloc(u8, 24) catch continue;
            label = filter.day_label(lb, l.day, today, l.wday, l.mday, l.mon);
        } else {
            rows.append(f.arena, zigui.row(.{ .height = 1, .shrink = 0 }, &.{
                zigui.col(.{ .width = TEXT_X, .shrink = 0 }, &.{}),
                zigui.col(.{ .grow = 1, .bg = t.border }, &.{}),
                zigui.col(.{ .width = ROW_PAD - 4, .shrink = 0 }, &.{}),
            })) catch {};
        }
        // A send opened in place: its row and detail share one rounded fill.
        const r = row(f, app, e, i);
        const opened = app.history_view.sel_seq == e.seq;
        rows.append(f.arena, if (opened) zigui.col(.{ .radius = 8, .bg = selected_fill(t) }, &.{
            r,
            detail(f, app, e),
        }) else r) catch {};
    }
    if (rows.items.len > 0) out.append(f.arena, group(f, label, rows.items)) catch {};
}

fn group(f: *Frame, label: []const u8, rows: []const *Node) *Node {
    const t = f.theme;
    return zigui.col(.{ .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .pad = .{ .px = 4 } }, &.{
            zigui.text(label, .{ .size = 12, .weight = .semi_bold, .color = t.muted_foreground, .heading = true }),
        }),
        zigui.col(.{
            .pad = .{ .px = 4 },
            .radius = 12,
            .bg = color_maps.raised(t),
            .border = t.border,
            .border_width = 1,
        }, chunked(f, rows)),
    });
}

// A flex container lays out at most 128 children.
fn chunked(f: *Frame, items: []const *Node) []const *Node {
    if (items.len <= 100) return f.arena.dupe(*Node, items) catch &.{};
    var parts: std.ArrayList(*Node) = .empty;
    var i: usize = 0;
    while (i < items.len) : (i += 100) {
        parts.append(f.arena, zigui.col(.{}, items[i..@min(i + 100, items.len)])) catch {};
    }
    return parts.toOwnedSlice(f.arena) catch &.{};
}

fn open_draft(app: *App, rid: []const u8) bool {
    for (app.open_tabs[0..app.open_count]) |*ot| {
        if (ot.kind == .request and ot.draft and std.mem.eql(u8, ot.request_id(), rid)) return true;
    }
    return false;
}

fn row(f: *Frame, app: *App, e: *const Entry, i: usize) *Node {
    const t = f.theme;
    const s = &app.history_view;
    const p = &s.picks[i];
    p.* = .{ .app = app, .seq = e.seq };
    const on = s.sel_seq == e.seq;
    const req = filter.find_request(app.workspace, e.rid());
    const draft = req == null and open_draft(app, e.rid());
    const name = if (req) |r|
        (if (r.name.len > 0) r.name else "Untitled request")
    else if (draft) "Unsaved draft" else "Deleted request";
    const l = format.local(e.sent_at);
    const clock = std.fmt.allocPrint(f.arena, "{d:0>2}:{d:0>2}", .{ @as(u32, l.hour), @as(u32, l.min) }) catch "";
    const took = std.mem.replaceOwned(u8, f.arena, format.duration(f.arena, e.duration_ms), " ", "") catch "";
    const gone = req == null and !draft;
    return zigui.row(.{
        .height = ROW_H,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 14 },
        .pad = .{ .px = ROW_PAD - 4 },
        .radius = 8,

        .hover_bg = if (on) null else zigui.mix(color_maps.raised(t), t.foreground, 0.04),
        .on_click = pick,
        .click_ctx = p,
        .semantics = &.{ .key = e.seq + 1, .flags = .{ .selected = on } },
    }, &.{
        badge(f, e.method),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 3 } }, &.{
            zigui.text(name, .{ .size = 13.5, .weight = .medium, .color = if (gone) t.muted_foreground else t.foreground, .truncate = true }),
            zigui.text(filter.short_url(e.url()), .{ .size = 12, .color = t.muted_foreground, .font_family = MONO, .truncate = true }),
        }),
        zigui.row(.{ .width = STATUS_W, .shrink = 0, .justify = .flex_end }, &.{status_pill(f, e)}),
        zigui.row(.{ .width = TOOK_W, .shrink = 0, .justify = .flex_end }, &.{
            zigui.text(took, .{ .size = 12, .color = t.muted_foreground, .font_family = MONO }),
        }),
        zigui.row(.{ .width = CLOCK_W, .shrink = 0, .justify = .flex_end }, &.{
            zigui.text(clock, .{ .size = 12, .color = t.muted_foreground, .font_family = MONO }),
        }),
    });
}

fn selected_fill(t: *const zigui.Theme) zigui.Rgba {
    return zigui.mix(color_maps.raised(t), t.foreground, 0.06);
}

fn badge(f: *Frame, m: @import("../../model/root.zig").Method) *Node {
    const c = color_maps.method_color(m, f.theme);
    return zigui.row(.{
        .width = BADGE_W,
        .height = 22,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .radius = 6,
        .bg = zigui.mix(color_maps.raised(f.theme), c, 0.14),
    }, &.{zigui.text(m.label(), .{ .size = 10.5, .weight = .semi_bold, .color = c, .font_family = MONO })});
}

fn status_color(t: *const zigui.Theme, e: *const Entry) zigui.Rgba {
    return if (e.status == 0 or e.checks_failed > 0) t.destructive else color_maps.status_color(e.status, t);
}

// The status, or with checks that failed, the status in red with a cross and their count.
fn status_pill(f: *Frame, e: *const Entry) *Node {
    const t = f.theme;
    const c = status_color(t, e);
    const label = if (e.status == 0) "Failed" else std.fmt.allocPrint(f.arena, "{d}", .{e.status}) catch "";
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.text(label, .{ .size = 12, .weight = .semi_bold, .color = c, .font_family = MONO })) catch {};
    if (e.status != 0 and e.checks_failed > 0) {
        kids.append(f.arena, zigui.icon(.close_circle, .{ .size = 11, .color = c })) catch {};
        kids.append(f.arena, zigui.text(std.fmt.allocPrint(f.arena, "{d}", .{e.checks_failed}) catch "", .{ .size = 12, .weight = .semi_bold, .color = c, .font_family = MONO })) catch {};
    }
    return zigui.row(.{
        .height = 22,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 8 },
        .radius = 6,
        .bg = zigui.mix(color_maps.raised(t), c, 0.16),
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn current(app: *App) ?*const Entry {
    const q = app.history_view.sel_seq orelse return null;
    var buf: [history.CAP]*const Entry = undefined;
    for (app.history.of_workspace(app.workspace_id(), &buf)) |e| if (e.seq == q) return e;
    return null;
}

fn reopen(app: *App) void {
    const e = current(app) orelse return;
    var rid: [64]u8 = undefined;
    const n = @min(e.rid().len, rid.len);
    @memcpy(rid[0..n], e.rid()[0..n]);
    close(app);
    tabs.open(app, rid[0..n]);
}

comptime {
    // An entry holds any URL the field can: a draft opened from one is the URL that was sent.
    std.debug.assert(history.URL_MAX >= @typeInfo(@FieldType(zigui.TextField, "buf")).array.len);
}

fn as_draft(app: *App) void {
    const e = current(app) orelse return;
    const protocol = if (filter.find_request(app.workspace, e.rid())) |r| r.protocol else .http;
    var url: [history.URL_MAX]u8 = undefined;
    const n = e.url().len;
    @memcpy(url[0..n], e.url());
    const method = e.method;
    close(app);
    tabs.new_draft_seeded(app, protocol, .{ .method = method, .url = url[0..n] });
}

fn copy_url(app: *App) void {
    const e = current(app) orelse return;
    zigui.set_clipboard(e.url());
    app.toast("URL copied", .success);
}

fn detail(f: *Frame, app: *App, e: *const Entry) *Node {
    const t = f.theme;
    const can_open = filter.find_request(app.workspace, e.rid()) != null or open_draft(app, e.rid());
    const status = if (e.status == 0) "no response" else std.fmt.allocPrint(f.arena, "status {d}", .{e.status}) catch "";
    const checks = if (e.checks_failed == 0) "" else std.fmt.allocPrint(f.arena, ", {d} checks failed", .{e.checks_failed}) catch "";
    const meta = std.fmt.allocPrint(f.arena, "Sent {s}, {s}, took {s}{s}", .{
        format.saved_at(f.arena, e.sent_at), status, format.duration(f.arena, e.duration_ms), checks,
    }) catch "";
    var actions: std.ArrayList(*Node) = .empty;
    if (can_open) actions.append(f.arena, zigui.button("Open", .{ .size = .sm, .icon = .arrow_right, .on_click = zigui.on(App, reopen) })) catch {};
    actions.append(f.arena, zigui.button("Open as Draft", .{ .variant = if (can_open) .outline else .default, .size = .sm, .icon = .plus, .on_click = zigui.on(App, as_draft) })) catch {};
    actions.append(f.arena, zigui.button("Copy URL", .{ .variant = .ghost, .size = .sm, .icon = .copy, .on_click = zigui.on(App, copy_url) })) catch {};
    return zigui.row(.{}, &.{
        zigui.col(.{ .width = TEXT_X, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 12 } }, &.{
            zigui.text(e.url(), .{ .size = 12.5, .color = t.foreground, .font_family = MONO, .truncate = true }),
            zigui.text(meta, .{ .size = 12, .color = t.muted_foreground }),
            zigui.row(.{ .gap = .{ .px = 8 }, .cross = .center }, actions.toOwnedSlice(f.arena) catch &.{}),
            zigui.col(.{ .height = 12, .shrink = 0 }, &.{}),
        }),
        zigui.col(.{ .width = ROW_PAD - 4, .shrink = 0 }, &.{}),
    });
}
