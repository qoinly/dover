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
const watch_ui = @import("watch_ui.zig");
const Watch = watch_set.Watch;

// One watched value's whole history on the desktop, newest first: when each send ran, what it
// returned, the change from the send before, the time between them and the change per minute.
// The popover's History opens it; a phone shows the history in its sheet (watch_sheet.zig).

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
    shown = true;
}

pub fn close(_: *App) void {
    shown = false;
}

fn watched(app: *App) ?*const Watch {
    const s = watch.active(app) orelse return null;
    const i = s.find(path_buf[0..path_len]) orelse return null;
    return &s.watches[i];
}

// "amount.value in Balance Check".
pub fn title(f: *Frame, app: *App, w: *const Watch) []const u8 {
    const short = watch_text.short_path(w.path.slice());
    if (app.active_tab >= app.tabs.len) return short;
    const r = app.tabs[app.active_tab].request orelse return short;
    if (r.name.len == 0) return short;
    return std.fmt.allocPrint(f.arena, "{s} in {s}", .{ short, r.name }) catch short;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (comptime is_touch) return null;
    if (!shown) return null;
    const w = watched(app) orelse {
        shown = false;
        return null;
    };
    const day = today(app);
    const t = f.theme;
    const all_rows = rows(f.arena, t, w, day, null, .wide);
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
        table_head(f.arena, t, .wide),
        zigui.scroll(&scroll, .{ .grow = 1 }, zigui.col(.{}, all_rows)),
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
// The popover's open row has the room for four columns, narrower; Per minute is in its figures.
// The panel's table: a fixed time, the value taking the rest, a change as wide as the widest
// one, and the time since the send before; Per minute is in the figures above it.
const COLS_NARROW = [_]Col{
    .{ .width = 150, .right = false }, // room for "25 Dec 23:52:18.418"
    .{ .width = 0, .right = true },
    .{ .width = 140, .right = true }, // "-1,200,000,000.00"
    .{ .width = 110, .right = true },
};

pub const Fit = enum { wide, narrow };

const COL_GAP: f32 = 24;
pub const TABLE_PAD: f32 = 12; // each side, the figures above it share it

fn gap_of(fit: Fit) f32 {
    _ = fit;
    return COL_GAP;
}

fn pad_of(fit: Fit) f32 {
    return if (fit == .wide) 16 else TABLE_PAD;
}

fn cell(text: []const u8, i: usize, color: ?zigui.Rgba, mono: bool, fit: Fit) ?*Node {
    std.debug.assert(text.len < 256);
    const cols: []const Col = if (fit == .wide) &COLS else &COLS_NARROW;
    if (i >= cols.len) return null;
    const c = cols[i];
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

// The local day now, for telling today's sends from older ones.
pub fn today(app: *App) i64 {
    const now = std.Io.Timestamp.now(app.sys.io, .real).nanoseconds;
    return format.local(@intCast(@divTrunc(now, std.time.ns_per_ms))).day;
}

pub fn table_head(a: std.mem.Allocator, t: *const Theme, fit: Fit) *Node {
    const m = t.muted_foreground;
    const change = if (fit == .wide) "Change from previous" else "Change";
    const since = if (fit == .wide) "Time since previous" else "Since previous";
    return table_row(a, 32, fit, .{
        cell("Sent", 0, m, false, fit),
        cell("Value", 1, m, false, fit),
        cell(change, 2, m, false, fit),
        cell(since, 3, m, false, fit),
        cell("Per minute", 4, m, false, fit),
    });
}

fn table_row(a: std.mem.Allocator, h: f32, fit: Fit, cells: [5]?*Node) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    for (cells) |c| if (c) |n| kids.append(a, n) catch {};
    return zigui.row(.{
        .height = h,
        .cross = .center,
        .pad = .{ .px = pad_of(fit) },
        .gap = .{ .px = gap_of(fit) },
        .shrink = 0,
    }, kids.items);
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
pub fn row_of(a: std.mem.Allocator, t: *const Theme, w: *const Watch, i: usize, day: i64) Row {
    const st = watch_set.step(w, i);
    var r: Row = .{
        .sent = sent_text(a, st.entry.at_ms, day, same_second(w, i)),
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
        r.color = watch_ui.tone_color(t, tone);
        if (st.per_minute) |p| r.per_minute = watch_text.signed(a, p);
        return r;
    }
    const m = watch_text.mark_of(a, st);
    r.change = m.text;
    r.color = watch_ui.tone_color(t, m.tone);
    return r;
}

// The table's rows, newest first; `limit` keeps only the newest that many.
pub fn rows(
    a: std.mem.Allocator,
    t: *const Theme,
    w: *const Watch,
    day: i64,
    limit: ?usize,
    fit: Fit,
) []const *Node {
    var out: std.ArrayList(*Node) = .empty;
    var i: usize = w.count;
    const stop = if (limit) |n| w.count -| n else 0;
    while (i > stop) {
        i -= 1;
        const r = row_of(a, t, w, i, day);
        const value_color = if (r.value_muted) t.muted_foreground else null;
        out.append(a, zigui.col(.{}, &.{
            zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
            table_row(a, 34, fit, .{
                cell(r.sent, 0, null, true, fit),
                cell(r.value, 1, value_color, !r.value_muted, fit),
                cell(r.change, 2, r.color, true, fit),
                cell(r.gap, 3, null, true, fit),
                cell(r.per_minute, 4, null, true, fit),
            }),
        })) catch {};
    }
    return out.items;
}

// Whether send `i` shares its second with the send before or after it: two sends in one second
// each show their milliseconds, so the rows tell apart.
fn same_second(w: *const Watch, i: usize) bool {
    std.debug.assert(i < w.count);
    const sec = @divFloor(w.entries[i].at_ms, 1000);
    if (i > 0 and @divFloor(w.entries[i - 1].at_ms, 1000) == sec) return true;
    return i + 1 < w.count and @divFloor(w.entries[i + 1].at_ms, 1000) == sec;
}

// "18:24:02" today, "24 Dec 18:24:02" on another day; with `ms`, "18:24:02.418".
pub fn sent_text(a: std.mem.Allocator, at: i64, day: i64, ms: bool) []const u8 {
    const l = zigui.napi.time.local(@divFloor(at, 1000));
    std.debug.assert(l.month >= 1);
    std.debug.assert(l.month <= 12);
    const clock = std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ l.hour, l.min, l.sec });
    const time = clock catch "";
    const milli: u64 = @intCast(@mod(at, 1000));
    const tail = if (ms)
        std.fmt.allocPrint(a, "{s}.{d:0>3}", .{ time, milli }) catch time
    else
        time;
    if (format.local(at).day == day) return tail;
    const month = format.month_names[l.month - 1];
    return std.fmt.allocPrint(a, "{d} {s} {s}", .{ l.mday, month, tail }) catch tail;
}

const testing = std.testing;

test "two sends in one second show their milliseconds; others don't" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.record(watch_set.Entry.of(10_000, "1"));
    w.record(watch_set.Entry.of(70_120, "2"));
    w.record(watch_set.Entry.of(70_840, "3"));
    try testing.expect(!same_second(w, 0));
    try testing.expect(same_second(w, 1));
    try testing.expect(same_second(w, 2));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const day = format.local(70_000).day;
    const text = sent_text(arena.allocator(), 70_840, day, true);
    try testing.expect(std.mem.endsWith(u8, text, ".840"));
}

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
    try testing.expectEqualStrings("+2", back.change); // from the last value seen, 10
    try testing.expectEqualStrings("+1", back.per_minute);
}
