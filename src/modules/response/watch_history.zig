const std = @import("std");
const zigui = @import("zigui");
const Node = zigui.Node;
const Theme = zigui.Theme;
const App = @import("../../app.zig").App;
const fonts = @import("../../core/theme/fonts.zig");
const format = @import("format.zig");
const watch_set = @import("watch_set.zig");
const watch_text = @import("watch_text.zig");
const watch_ui = @import("watch_ui.zig");
const Watch = watch_set.Watch;

// A watched value's history as table rows, newest first: when each send ran, what it returned,
// the change from the send before, the time between them and the change per minute. The
// expanded modal (watch_modal.zig) shows it on the desktop; a phone's sheet (watch_sheet.zig)
// lists the same rows.

const MONO = fonts.mono;
const DASH = "\u{2014}";

const Col = struct { width: f32, right: bool }; // width 0: takes the rest
// A fixed time, the value taking the rest, a change as wide as the widest one, the time since
// the send before and the change per minute. A narrower table keeps the first columns.
const COLS = [_]Col{
    .{ .width = 150, .right = false }, // room for "25 Dec 23:52:18.418"
    .{ .width = 0, .right = true },
    .{ .width = 140, .right = true }, // "-1,200,000,000.00"
    .{ .width = 120, .right = true }, // "Time since previous"
    .{ .width = 140, .right = true },
};

// How many of the columns the table shows: as many as its width holds.
pub const Fit = enum(u8) {
    three = 3,
    four = 4,
    five = 5,

    fn n(fit: Fit) usize {
        return @backingInt(fit);
    }
};

const COL_GAP: f32 = 16;
pub const TABLE_PAD: f32 = 12; // each side, the figures above it share it
const VALUE_MIN: f32 = 150; // "139,967,342,401.00" at the table's size

// The width a table of `fit` columns needs, the value column at its least.
fn need(fit: Fit) f32 {
    var w: f32 = 2 * TABLE_PAD + VALUE_MIN;
    for (COLS[0..fit.n()], 0..) |c, i| {
        w += c.width;
        if (i > 0) w += COL_GAP;
    }
    return w;
}

// The most columns `width` holds; three at the least, so the value never gives way.
pub fn fit_for(width: f32) Fit {
    if (width >= need(.five)) return .five;
    if (width >= need(.four)) return .four;
    return .three;
}

fn cell(text: []const u8, i: usize, color: ?zigui.Rgba, mono: bool, fit: Fit) ?*Node {
    std.debug.assert(text.len < 256);
    if (i >= fit.n()) return null;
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
        .min_width = VALUE_MIN,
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

// "Value", or "Value (\u{b0}C)" for a watch with a unit: the rows then show the bare value.
pub fn value_header(a: std.mem.Allocator, w: *const Watch) []const u8 {
    if (w.unit.n == 0) return "Value";
    return std.fmt.allocPrint(a, "Value ({s})", .{w.unit.slice()}) catch "Value";
}

// "Per minute", or "Per minute (°C)": the rate is in the value's unit too, as the figures say.
fn rate_header(a: std.mem.Allocator, w: *const Watch) []const u8 {
    if (w.unit.n == 0) return "Per minute";
    return std.fmt.allocPrint(a, "Per minute ({s})", .{w.unit.slice()}) catch "Per minute";
}

pub fn table_head(a: std.mem.Allocator, t: *const Theme, fit: Fit, w: *const Watch) *Node {
    const m = t.muted_foreground;
    return table_row(a, 32, .{
        cell("Sent", 0, m, false, fit),
        cell(value_header(a, w), 1, m, false, fit),
        cell(if (fit == .five) "Change from previous" else "Change", 2, m, false, fit),
        cell(if (fit == .five) "Time since previous" else "Since previous", 3, m, false, fit),
        cell(rate_header(a, w), 4, m, false, fit),
    });
}

fn table_row(a: std.mem.Allocator, h: f32, cells: [5]?*Node) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    for (cells) |c| if (c) |n| kids.append(a, n) catch {};
    return zigui.row(.{
        .height = h,
        .cross = .center,
        .pad = .{ .px = TABLE_PAD },
        .gap = .{ .px = COL_GAP },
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
            table_row(a, 34, .{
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

test "the table keeps as many columns as its width holds, never fewer than three" {
    try testing.expectEqual(Fit.five, fit_for(need(.five)));
    try testing.expectEqual(Fit.four, fit_for(need(.five) - 1));
    try testing.expectEqual(Fit.four, fit_for(need(.four)));
    try testing.expectEqual(Fit.three, fit_for(need(.four) - 1));
    try testing.expectEqual(Fit.three, fit_for(10));
    try testing.expect(need(.three) < need(.four));
}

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

test "the Value column names the unit once, in its header" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("Value", value_header(arena.allocator(), w));
    try testing.expectEqualStrings("Per minute", rate_header(arena.allocator(), w));
    w.unit.set("°C");
    try testing.expectEqualStrings("Value (°C)", value_header(arena.allocator(), w));
    try testing.expectEqualStrings("Per minute (°C)", rate_header(arena.allocator(), w));
}
