const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Theme = zigui.Theme;
const App = @import("../../app.zig").App;
const modal = @import("../../core/widget/modal.zig");
const fonts = @import("../../core/theme/fonts.zig");
const format = @import("format.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const watch = @import("watch.zig");
const watch_set = @import("watch_set.zig");
const watch_text = @import("watch_text.zig");
const watch_view = @import("watch_view.zig");
const Watch = watch_set.Watch;

// One watched value's history, newest first: when each send ran, what it returned, the change
// from the send before, the time between them and the change per minute. A dialog on the
// desktop; on a phone the platform's sheet, with the value's figures over the list.

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const MONO = fonts.mono;
const DASH = "\u{2014}";
const SUBTITLE = "Every send of this request: when it ran, the value it returned, and how it " ++
    "changed from the last send.";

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

// A phone's sheet holds the card menu's actions for the value it shows.
fn shown_index(app: *App) ?usize {
    const s = watch.active(app) orelse return null;
    return s.find(path_buf[0..path_len]);
}

fn stop_shown(app: *App) void {
    const i = shown_index(app) orelse return;
    close(app);
    watch.stop(app, i);
}

fn clear_shown(app: *App) void {
    const i = shown_index(app) orelse return;
    watch.ask_clear(app, i);
}

fn sheet_gone(_: ?*anyopaque) void {
    shown = false;
}

fn watched(app: *App) ?*const Watch {
    const s = watch.active(app) orelse return null;
    const i = s.find(path_buf[0..path_len]) orelse return null;
    return &s.watches[i];
}

// "amount.value in Balance Check".
fn title(f: *Frame, app: *App, w: *const Watch) []const u8 {
    const short = watch_text.short_path(w.path.slice());
    if (app.active_tab >= app.tabs.len) return short;
    const r = app.tabs[app.active_tab].request orelse return short;
    if (r.name.len == 0) return short;
    return std.fmt.allocPrint(f.arena, "{s} in {s}", .{ short, r.name }) catch short;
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
    const name = title(f, app, w);
    return modal.centered(f, .{
        .width = @min(900, f.size.width - 48),
        .height = @min(580, f.size.height - 80),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
        .title = name,
    }, &.{
        zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 4 } }, &.{
            zigui.text(name, .{ .size = 16, .weight = .semi_bold, .truncate = true }),
            zigui.text(SUBTITLE, .{ .size = 12, .muted = true }),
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

const Col = struct { width: f32, right: bool }; // width 0: takes the rest
const COLS = [_]Col{
    .{ .width = 130, .right = false },
    .{ .width = 0, .right = true },
    .{ .width = 200, .right = true },
    .{ .width = 150, .right = false },
    .{ .width = 160, .right = true },
};
const COL_GAP: f32 = 24;

fn cell(text: []const u8, i: usize, color: ?zigui.Rgba, mono: bool) *Node {
    std.debug.assert(i < COLS.len);
    std.debug.assert(text.len < 256);
    const c = COLS[i];
    const o: zigui.TextOpts = .{
        .size = 12,
        .color = color,
        .font_family = if (mono) MONO else "",
        .truncate = true,
    };
    const kid = &.{zigui.text(text, o)};
    if (c.width == 0) return zigui.row(.{
        .grow = 1,
        .min_width = 0,
        .justify = if (c.right) .flex_end else .flex_start,
    }, kid);
    return zigui.row(.{
        .width = c.width,
        .shrink = 0,
        .justify = if (c.right) .flex_end else .flex_start,
    }, kid);
}

fn table_head(t: *const Theme) *Node {
    const m = t.muted_foreground;
    return zigui.row(.{
        .height = 32,
        .cross = .center,
        .pad = .{ .px = 16 },
        .gap = .{ .px = COL_GAP },
        .shrink = 0,
    }, &.{
        cell("Sent", 0, m, false),
        cell("Value", 1, m, false),
        cell("Change from previous", 2, m, false),
        cell("Time since previous", 3, m, false),
        cell("Per minute", 4, m, false),
    });
}

pub const Row = struct {
    sent: []const u8,
    value: []const u8,
    value_muted: bool,
    change: []const u8,
    color: zigui.Rgba,
    gap: []const u8,
    per_minute: []const u8,
};

// One send as the table shows it. A send with no value says why in the Value column and has a
// dash for the figures: there is nothing to work them out from.
pub fn row_of(a: std.mem.Allocator, t: *const Theme, w: *const Watch, i: usize, today: i64) Row {
    const st = watch_set.step(w, i);
    var r: Row = .{
        .sent = sent_text(a, st.entry.at_ms, today),
        .value = watch_text.shown_value(a, st.entry),
        .value_muted = st.entry.state != .value,
        .change = if (w.trimmed) "" else "first",
        .color = t.muted_foreground,
        .gap = "",
        .per_minute = "",
    };
    if (st.first) return r;
    r.gap = watch_text.gap_text(a, st.gap_ms orelse 0);
    r.per_minute = DASH;
    if (st.entry.state != .value) {
        r.change = DASH;
        return r;
    }
    if (st.change) |c| {
        r.change = if (c.sign() == 0) "same" else watch_text.signed(a, c);
        const tone: watch_text.Tone = switch (c.sign()) {
            -1 => .down,
            1 => .up,
            else => .muted,
        };
        r.color = watch_view.tone_color(t, tone);
        if (st.per_minute) |p| r.per_minute = watch_text.signed(a, p);
        return r;
    }
    const m = watch_text.mark_of(a, st);
    r.change = m.text;
    r.color = watch_view.tone_color(t, m.tone);
    return r;
}

fn rows(a: std.mem.Allocator, t: *const Theme, w: *const Watch, today: i64) []const *Node {
    var out: std.ArrayList(*Node) = .empty;
    var i: usize = w.count;
    while (i > 0) {
        i -= 1;
        const r = row_of(a, t, w, i, today);
        const value_color = if (r.value_muted) t.muted_foreground else null;
        out.append(a, zigui.col(.{}, &.{
            zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
            zigui.row(.{
                .height = 34,
                .cross = .center,
                .pad = .{ .px = 16 },
                .gap = .{ .px = COL_GAP },
            }, &.{
                cell(r.sent, 0, null, true),
                cell(r.value, 1, value_color, !r.value_muted),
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

// A phone: the value and how it moved over the list of sends.
fn phone(f: *Frame, app: *App, w: *const Watch, today: i64) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    var i: usize = w.count;
    while (i > 0) {
        i -= 1;
        kids.append(f.arena, phone_row(f.arena, t, row_of(f.arena, t, w, i, today))) catch {};
    }
    const list = zigui.scroll(&scroll, .{}, zigui.col(.{}, kids.items));
    list.style.max_height = .{ .px = @max(160, zigui.adaptive.sheet_room(f) - 380) };
    return zigui.adaptive.sheet(f, .{
        .state = &sheet,
        .content = zigui.col(.{}, &.{
            sheet_head(f, app, w),
            figures(f, w),
            list,
            actions(app, t),
        }),
        .on_dismiss = sheet_gone,
        .ctx = app,
    });
}

// The title and the line under it; on iOS, Done in the sheet's top bar. A Material sheet goes
// by a swipe down or Back.
fn sheet_head(f: *Frame, app: *App, w: *const Watch) *Node {
    const t = f.theme;
    const words = zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 4 } }, &.{
        zigui.text(title(f, app, w), .{
            .size = 17,
            .weight = .semi_bold,
            .color = t.foreground,
            .truncate = true,
        }),
        zigui.text(SUBTITLE, .{ .size = 13, .muted = true }),
    });
    if (comptime builtin.os.tag != .ios) return zigui.col(.{ .pad = .{ .px = 20 } }, &.{words});
    return zigui.row(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 12 }, .cross = .flex_start }, &.{
        words,
        zigui.adaptive.button(.{
            .label = "Done",
            .style = .plain,
            .on_click = zigui.on(App, close),
            .ctx = app,
        }),
    });
}

// The value's actions as the platform's own rows, in a section of their own at the end.
fn actions(app: *App, t: *const Theme) *Node {
    const red = color_maps.hue(t, .red);
    return zigui.adaptive.list_section(.{}, &.{
        zigui.adaptive.list_tile(.{
            .title = "Clear History",
            .icon = .trash,
            .icon_color = red,
            .on_click = zigui.on(App, clear_shown),
            .ctx = app,
        }),
        zigui.adaptive.list_tile(.{
            .title = "Stop Watching",
            .icon = .eye_slash,
            .icon_color = red,
            .on_click = zigui.on(App, stop_shown),
            .ctx = app,
        }),
    });
}

// The newest value large, its change, and the card's lines.
fn figures(f: *Frame, w: *const Watch) *Node {
    const su = watch_set.summary(w) orelse return zigui.col(.{}, &.{});
    const a = f.arena;
    var kids: std.ArrayList(*Node) = .empty;
    const has_value = su.last.entry.state == .value;
    kids.append(a, zigui.text(watch_text.shown_value(a, su.last.entry), .{
        .size = if (has_value) 24 else 15,
        .weight = .semi_bold,
        .muted = !has_value,
        .font_family = if (has_value) MONO else "",
    })) catch {};
    kids.append(a, watch_view.change_mark(a, f.theme, su.last, 15)) catch {};
    for (watch_text.detail_lines(a, w)) |d| {
        kids.append(a, zigui.text(d, .{ .size = 13, .muted = true })) catch {};
    }
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, kids.items);
}

fn phone_row(a: std.mem.Allocator, t: *const Theme, r: Row) *Node {
    const parts = [_][]const u8{ r.sent, r.gap, r.per_minute };
    var meta: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        if (p.len == 0) continue;
        if (std.mem.eql(u8, p, DASH)) continue;
        if (meta.items.len > 0) meta.appendSlice(a, ", ") catch {};
        meta.appendSlice(a, p) catch {};
        if (p.ptr == r.per_minute.ptr) meta.appendSlice(a, " / min") catch {};
    }
    std.debug.assert(meta.items.len < 512);
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 2 } }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
            zigui.row(.{ .grow = 1, .min_width = 0 }, &.{
                zigui.text(r.value, .{
                    .size = 15,
                    .font_family = if (r.value_muted) "" else MONO,
                    .color = if (r.value_muted) t.muted_foreground else null,
                    .truncate = true,
                }),
            }),
            zigui.text(r.change, .{ .size = 13, .color = r.color, .font_family = MONO }),
        }),
        zigui.text(meta.items, .{ .size = 12, .muted = true }),
    });
}

const testing = std.testing;

test "a send with no value shows why, with a dash for the figures" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.record(watch_set.Entry.of(0, "10"));
    w.record(watch_set.Entry.none(60_000, .missing));
    w.record(watch_set.Entry.of(120_000, "12"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = zigui.Theme.default_dark();
    const gone = row_of(arena.allocator(), &t, w, 1, 0);
    try testing.expectEqualStrings("Not in this response", gone.value);
    try testing.expect(gone.value_muted);
    try testing.expectEqualStrings(DASH, gone.change);
    try testing.expectEqualStrings(DASH, gone.per_minute);
    const back = row_of(arena.allocator(), &t, w, 2, 0);
    try testing.expectEqualStrings(DASH, back.per_minute); // nothing to compare against
    try testing.expectEqualStrings("changed", back.change);
}
