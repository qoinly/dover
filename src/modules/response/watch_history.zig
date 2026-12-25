const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Theme = zigui.Theme;
const App = @import("../../app.zig").App;
const modal = @import("../../core/widget/modal.zig");
const fonts = @import("../../core/theme/fonts.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const format = @import("format.zig");
const decimal = @import("decimal.zig");
const watch = @import("watch.zig");
const watch_set = @import("watch_set.zig");
const watch_view = @import("watch_view.zig");
const Watch = watch_set.Watch;

// One watched value's history, newest first: when each send was, what it said, the change
// from the send before, the gap and the change per minute. A dialog on the desktop, the
// platform's sheet on a phone.

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const MONO = fonts.mono;

var shown = false;
// The watch is found again by its path each frame: the set under it can change (a send, a
// Stop Watching), and an index would then point at another value.
var path_buf: [watch_set.PATH_MAX]u8 = undefined;
var path_len: usize = 0;
var scroll: zigui.ScrollState = .{};
var sheet: zigui.adaptive.SheetState = .{};

pub fn is_open() bool {
    return shown;
}

pub fn open(app: *App, i: usize) void {
    const s = watch.active(app) orelse return;
    if (i >= s.count) return;
    const p = s.watches[i].path.slice();
    @memcpy(path_buf[0..p.len], p);
    path_len = p.len;
    scroll = .{};
    sheet = .{};
    shown = true;
}

pub fn close(_: *App) void {
    if (is_touch and shown) return zigui.adaptive.sheet_dismiss(&sheet);
    shown = false;
}

fn sheet_gone(_: ?*anyopaque) void {
    shown = false;
}

fn watched(app: *App) ?*const Watch {
    const s = watch.active(app) orelse return null;
    const i = s.find(path_buf[0..path_len]) orelse return null;
    return &s.watches[i];
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!shown) return null;
    const w = watched(app) orelse {
        shown = false;
        return null;
    };
    const now = std.Io.Timestamp.now(app.sys.io, .real).nanoseconds;
    const today = format.local(@intCast(@divTrunc(now, std.time.ns_per_ms))).day;
    if (comptime is_touch) return phone(f, app, w, today);
    const t = f.theme;
    const path = if (w.path.n == 0) "body" else w.path.slice();
    return modal.centered(f, .{
        .width = @min(860, f.size.width - 48),
        .height = @min(560, f.size.height - 80),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
        .title = "History",
    }, &.{
        zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 3 } }, &.{
            zigui.text("History", .{ .size = 16, .weight = .semi_bold }),
            zigui.text(path, .{
                .size = 12,
                .muted = true,
                .font_family = MONO,
                .truncate = true,
            }),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        table_head(t),
        zigui.scroll(&scroll, .{ .grow = 1 }, zigui.col(.{}, rows(f.arena, t, w, today))),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{
            .height = 52,
            .cross = .center,
            .pad = .{ .px = 16 },
            .justify = .flex_end,
        }, &.{
            zigui.button("Close", .{
                .variant = .outline,
                .size = .sm,
                .on_click = zigui.on(App, close),
            }),
        }),
    });
}

const COLS = [_]f32{ 130, 0, 190, 80, 170 }; // 0: takes the rest

fn cell(text: []const u8, i: usize, color: ?zigui.Rgba, mono: bool) *Node {
    std.debug.assert(i < COLS.len);
    std.debug.assert(text.len < 256);
    const o: zigui.TextOpts = .{
        .size = 12,
        .color = color,
        .font_family = if (mono) MONO else "",
        .truncate = true,
    };
    if (COLS[i] == 0) return zigui.row(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(text, o)});
    return zigui.row(.{ .width = COLS[i], .shrink = 0 }, &.{zigui.text(text, o)});
}

fn table_head(t: *const Theme) *Node {
    const m = t.muted_foreground;
    return zigui.row(.{ .height = 32, .cross = .center, .pad = .{ .px = 16 }, .shrink = 0 }, &.{
        cell("Sent", 0, m, false),
        cell("Value", 1, m, false),
        cell("Change", 2, m, false),
        cell("Gap", 3, m, false),
        cell("Per minute", 4, m, false),
    });
}

const Row = struct {
    sent: []const u8,
    value: []const u8,
    change: []const u8,
    color: zigui.Rgba,
    gap: []const u8,
    per_minute: []const u8,
};

fn row_of(a: std.mem.Allocator, t: *const Theme, w: *const Watch, i: usize, today: i64) Row {
    const st = watch_set.step(w, i);
    var r: Row = .{
        .sent = sent_text(a, st.entry.at_ms, today),
        .value = st.entry.value(),
        .change = "first",
        .color = t.muted_foreground,
        .gap = "",
        .per_minute = "",
    };
    if (st.number) |n| r.value = watch_view.plain(a, n);
    if (st.first) return r;
    r.gap = watch_view.gap_text(a, st.gap_ms orelse 0);
    if (st.change) |c| {
        r.change = if (c.sign() == 0) "same" else watch_view.signed(a, c);
        r.color = if (c.sign() < 0) t.destructive else if (c.sign() > 0) t.success else r.color;
        if (st.per_minute) |p| r.per_minute = watch_view.signed(a, p);
        return r;
    }
    r.change = if (st.same) "same" else "changed";
    if (!st.same) r.color = color_maps.warn(t);
    return r;
}

fn rows(a: std.mem.Allocator, t: *const Theme, w: *const Watch, today: i64) []const *Node {
    var out: std.ArrayList(*Node) = .empty;
    var i: usize = w.count;
    while (i > 0) {
        i -= 1;
        const r = row_of(a, t, w, i, today);
        out.append(a, zigui.col(.{}, &.{
            zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
            zigui.row(.{ .height = 34, .cross = .center, .pad = .{ .px = 16 } }, &.{
                cell(r.sent, 0, null, true),
                cell(r.value, 1, null, true),
                cell(r.change, 2, r.color, true),
                cell(r.gap, 3, null, true),
                cell(r.per_minute, 4, null, true),
            }),
        })) catch {};
    }
    return out.items;
}

// "18:24:02" today, "24 Dec 18:24:02" on another day.
fn sent_text(a: std.mem.Allocator, ms: i64, today: i64) []const u8 {
    const l = zigui.napi.time.local(@divFloor(ms, 1000));
    std.debug.assert(l.month >= 1);
    std.debug.assert(l.month <= 12);
    const clock = .{ l.hour, l.min, l.sec };
    if (format.local(ms).day == today) {
        return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}", clock) catch "";
    }
    const day = format.month_names[l.month - 1];
    const words = "{d} {s} {d:0>2}:{d:0>2}:{d:0>2}";
    return std.fmt.allocPrint(a, words, .{ l.mday, day, l.hour, l.min, l.sec }) catch "";
}

// A phone: the sheet lists the sends, each with its value and change over when it was.
fn phone(f: *Frame, app: *App, w: *const Watch, today: i64) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    var i: usize = w.count;
    while (i > 0) {
        i -= 1;
        kids.append(f.arena, phone_row(f.arena, row_of(f.arena, t, w, i, today))) catch {};
    }
    const list = zigui.scroll(&scroll, .{}, zigui.col(.{}, kids.items));
    list.style.max_height = .{ .px = @max(160, zigui.adaptive.sheet_room(f) - 140) };
    const path = if (w.path.n == 0) "body" else w.path.slice();
    return zigui.adaptive.sheet(f, .{
        .state = &sheet,
        .content = zigui.col(.{}, &.{
            zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 2 } }, &.{
                zigui.text("History", .{
                    .size = 17,
                    .weight = .semi_bold,
                    .color = t.foreground,
                }),
                zigui.text(path, .{
                    .size = 12,
                    .muted = true,
                    .font_family = MONO,
                    .truncate = true,
                }),
            }),
            list,
            zigui.row(.{ .pad = .{ .px = 16 }, .justify = .flex_end }, &.{
                zigui.adaptive.button(.{
                    .label = "Done",
                    .on_click = zigui.on(App, close),
                    .ctx = app,
                }),
            }),
        }),
        .on_dismiss = sheet_gone,
        .ctx = app,
    });
}

fn phone_row(a: std.mem.Allocator, r: Row) *Node {
    const parts = [_][]const u8{ r.sent, r.gap, r.per_minute };
    var meta: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        if (p.len == 0) continue;
        if (meta.items.len > 0) meta.appendSlice(a, ", ") catch {};
        meta.appendSlice(a, p) catch {};
        if (p.ptr == r.per_minute.ptr) meta.appendSlice(a, " / min") catch {};
    }
    std.debug.assert(meta.items.len < 512);
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 2 } }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
            zigui.row(.{ .grow = 1, .min_width = 0 }, &.{
                zigui.text(r.value, .{ .size = 15, .font_family = MONO, .truncate = true }),
            }),
            zigui.text(r.change, .{ .size = 13, .color = r.color, .font_family = MONO }),
        }),
        zigui.text(meta.items, .{ .size = 12, .muted = true }),
    });
}
