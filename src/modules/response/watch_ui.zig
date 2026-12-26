const std = @import("std");
const zigui = @import("zigui");
const Node = zigui.Node;
const Theme = zigui.Theme;
const fonts = @import("../../core/theme/fonts.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const decimal = @import("decimal.zig");
const watch_set = @import("watch_set.zig");
const watch_text = @import("watch_text.zig");
const watch_history = @import("watch_history.zig");
const Watch = watch_set.Watch;
const Decimal = decimal.Decimal;
const Tip = zigui.kit.chart.Tip;
const TipRow = zigui.kit.chart.TipRow;

// The pieces the desktop popover and the phone sheet both draw a watched value with: its
// change as a tinted badge, and its last sends as a line.

pub const MONO = fonts.mono;

pub fn tone_color(t: *const Theme, tone: watch_text.Tone) zigui.Rgba {
    return switch (tone) {
        .muted => t.muted_foreground,
        .down => t.destructive,
        .up, .moved => t.success,
        .warn => color_maps.warn(t),
    };
}

pub fn tone_icon(tone: watch_text.Tone) ?zigui.Icon {
    return switch (tone) {
        .down => .chevron_down,
        .up => .chevron_up,
        .muted, .warn, .moved => null,
    };
}

// The change, signed and in its color, with an arrow for a number that moved.
pub fn mark(a: std.mem.Allocator, t: *const Theme, m: watch_text.Mark, size: f32) *Node {
    std.debug.assert(size > 0);
    const color = tone_color(t, m.tone);
    var kids: [2]*Node = undefined;
    var n: usize = 0;
    if (tone_icon(m.tone)) |ic| {
        kids[n] = zigui.icon(ic, .{ .size = size, .color = color });
        n += 1;
    }
    // Figures in the mono face, as the values are; words ("same", "2 changed") in the UI's.
    const figure_tone = m.tone == .up or m.tone == .down;
    kids[n] = zigui.text(m.text, .{
        .size = size,
        .color = color,
        .font_family = if (figure_tone) MONO else "",
    });
    n += 1;
    const out = a.dupe(*Node, kids[0..n]) catch &.{};
    return zigui.row(.{ .shrink = 0, .gap = .{ .px = 2 }, .cross = .center }, out);
}

// The change on a tinted pill; a send with no value gets a muted dash.
pub fn badge(a: std.mem.Allocator, t: *const Theme, st: ?watch_set.Step, size: f32) *Node {
    var m = watch_text.mark_of(a, st);
    if (m.text.len == 0) m = .{ .text = "\u{2013}", .tone = .muted };
    return zigui.row(.{
        .shrink = 0,
        .radius = 6,
        .bg = zigui.mix(t.card, tone_color(t, m.tone), 0.16),
        .pad = .{ .px = 7 },
        .height = size + 10,
        .cross = .center,
        .name = "watch-badge",
    }, &.{mark(a, t, m, size)});
}

// The last sends as a line, `width` wide, edge to edge: each the amount above the lowest of
// them (the chart's floor is zero, so the raw values would draw flat). Null with fewer than two
// numbers, or when they never moved.
pub fn sparkline(
    a: std.mem.Allocator,
    t: *const Theme,
    w: *const Watch,
    width: ?f32,
    height: f32,
    filled: bool,
    day: i64,
) ?*Node {
    const ch = zigui.kit.chart;
    const hist = w.history();
    const from = hist.len -| ch.MAX_POINTS;
    var vals: std.ArrayList(f64) = .empty;
    var tips: std.ArrayList(ch.Tip) = .empty;
    for (hist[from..], from..) |*e, i| {
        if (e.state != .value) continue;
        const d = decimal.parse(e.value()) orelse continue;
        vals.append(a, as_f64(d)) catch return null;
        tips.append(a, tip_of(a, t, w, i, day)) catch return null;
    }
    if (vals.items.len < 2) return null;
    var lo = vals.items[0];
    var hi = vals.items[0];
    for (vals.items) |v| {
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    if (hi == lo) return null; // a value that never moved has no line to draw
    const pts = a.alloc(f32, vals.items.len) catch return null;
    for (vals.items, 0..) |v, i| {
        const up = v - lo;
        pts[i] = if (std.math.isFinite(up)) @floatCast(@min(up, 3.0e38)) else 0;
    }
    std.debug.assert(pts.len <= ch.MAX_POINTS);
    // Neutral: the badge beside it says which way the last send went, and a red line next to a
    // green badge would say two things at once.
    const series = a.dupe(ch.Series, &.{.{
        .name = watch_text.short_path(w.path.slice()),
        .color = color_maps.warn(t),
        .values = pts,
    }}) catch return null;
    return zigui.col(.{
        .width = width,
        .height = height,
        .shrink = 0,
        .name = "watch-spark",
    }, &.{zigui.line_chart(.{
        .theme = t,
        .series = series,
        .grid = false,
        .gutter = 0, // no labels: the line starts at the chart's left edge
        .edge = true,
        .fill = filled,
        .gradient = filled,
        .tips = tips.items, // the plotted offsets are never shown
        .hover = filled, // a row's small line has no room for a tooltip; the big chart does
    }, height)});
}

// A point's tooltip: when it was sent over its value and the change it made, as the
// history table words and colors them.
fn tip_of(a: std.mem.Allocator, t: *const Theme, w: *const Watch, i: usize, day: i64) Tip {
    std.debug.assert(i < w.count);
    const r = watch_history.row_of(a, t, w, i, day);
    const has_unit = w.unit.n > 0 and watch_set.step(w, i).number != null;
    const value = if (has_unit)
        std.fmt.allocPrint(a, "{s} {s}", .{ r.value, w.unit.slice() }) catch r.value
    else
        r.value;
    const name = watch_text.short_path(w.path.slice());
    const rows = a.dupe(TipRow, &.{
        .{ .color = r.color, .name = name, .value = value, .swatch = false },
        .{
            .color = r.color,
            .name = "Change",
            .value = r.change,
            .swatch = false,
            .value_color = r.color,
        },
    }) catch &.{};
    return .{ .title = r.sent, .rows = rows };
}

// For drawing only: the numbers on screen are the exact ones.
fn as_f64(d: Decimal) f64 {
    const units: f64 = @floatFromInt(d.units);
    return units / std.math.pow(f64, 10, @floatFromInt(d.scale));
}

// The value as it is shown large: mono and bold for a value, muted plain words for a send
// that had none.
pub fn value_text(a: std.mem.Allocator, e: *const watch_set.Entry, size: f32) *Node {
    const has = e.state == .value;
    return zigui.text(watch_text.shown_value(a, e), .{
        .size = if (has) size else size * 0.75,
        .weight = if (has) .semi_bold else .normal,
        .muted = !has,
        .font_family = if (has) MONO else "",
    });
}

pub const UNIT_SIZE: f32 = 12;
const UNIT_GAP: f32 = 4;

// The unit shown beside a send's value: a number's only.
pub fn unit_for(w: *const Watch, st: ?watch_set.Step) ?[]const u8 {
    const x = st orelse return null;
    if (w.unit.n == 0 or x.number == null) return null;
    return w.unit.slice();
}

// The width a unit takes beside its value, the space before it included; 0 without one.
pub fn unit_room(unit: ?[]const u8) f32 {
    const u = unit orelse return 0;
    const n = std.unicode.utf8CountCodepoints(u) catch u.len;
    return text_width(n, UNIT_SIZE) + UNIT_GAP;
}

// The size a value of `chars` is drawn at with its unit after it, both inside `room`.
pub fn fit_with_unit(chars: usize, unit: ?[]const u8, room: f32, size: f32) f32 {
    return fit_size(chars, @max(0, room - unit_room(unit)), size);
}

// The value as value_text draws it, and its unit after a space, smaller and muted.
pub fn value_with_unit(a: std.mem.Allocator, e: *const watch_set.Entry, size: f32, unit: ?[]const u8) *Node {
    const v = value_text(a, e, size);
    const u = unit orelse return v;
    std.debug.assert(u.len > 0);
    const spoken = std.fmt.allocPrint(a, "{s} {s}", .{ watch_text.shown_value(a, e), u }) catch "";
    const sem = a.create(zigui.Semantics) catch return v;
    sem.* = .{ .label = spoken };
    return zigui.row(.{ .cross = .center, .gap = .{ .px = UNIT_GAP }, .shrink = 0, .semantics = sem }, &.{
        v,
        zigui.text(u, .{ .size = @min(UNIT_SIZE, size - 2), .muted = true }),
    });
}

// Text measured with the frame's metrics (or a test's stand-in), for sizing that must not cut.
pub const Measure = struct {
    ctx: ?*const anyopaque,
    width: *const fn (ctx: ?*const anyopaque, s: []const u8, size: f32) f32,
};

// A value's width in the mono face, semi-bold, as value_text draws it.
pub fn frame_measure(f: *const zigui.Frame) Measure {
    return .{ .ctx = f, .width = frame_value_width };
}

fn frame_value_width(ctx: ?*const anyopaque, s: []const u8, size: f32) f32 {
    const f: *const zigui.Frame = @ptrCast(@alignCast(ctx.?));
    return f.text_width(s, .{ .size = size, .font_family = MONO, .weight = .semi_bold });
}

// The largest size up to `max` at which `text`, measured, fits `room`; 10 at the least. Widths
// scale with the size, so one measure at `max` gives the rest; a point off keeps rounding in.
pub fn fit_measured(m: Measure, text: []const u8, room: f32, max: f32) f32 {
    std.debug.assert(room > 0);
    std.debug.assert(max >= 10);
    const w = m.width(m.ctx, text, max);
    if (w <= room) return max;
    return @max(10, @floor(max * room / w) - 1);
}

const VALUE_FLOOR: f32 = 12;
const MONO_ADVANCE: f32 = 0.62; // the mono face's advance per em, a touch over, to be safe

// The size a value is drawn at so it is never cut: `size`, smaller down to a floor when the
// room is short.
pub fn fit_size(chars: usize, room: f32, size: f32) f32 {
    std.debug.assert(room >= 0);
    std.debug.assert(size >= VALUE_FLOOR);
    const n: f32 = @floatFromInt(@max(chars, 1));
    return std.math.clamp(@floor(room / (n * MONO_ADVANCE)), VALUE_FLOOR, size);
}

// About how wide `chars` mono characters draw at `size`: the measure fit_size fits to.
pub fn text_width(chars: usize, size: f32) f32 {
    const n: f32 = @floatFromInt(@max(chars, 1));
    return n * MONO_ADVANCE * size;
}

// "Per minute", "Since first", "Sends": the figures one row shows under the chart. The first
// two labels name the unit, "Per minute (\u{b0}C)", when the watch has one.
pub const Figures = struct {
    per_minute: []const u8,
    since: []const u8,
    sends: []const u8,
    per_minute_label: []const u8 = "Per minute",
    since_label: []const u8 = "Since first",
};

pub fn figures_of(a: std.mem.Allocator, w: *const Watch) Figures {
    var fig: Figures = .{ .per_minute = "", .since = "", .sends = "0" };
    if (w.unit.n > 0) {
        const u = w.unit.slice();
        fig.per_minute_label = std.fmt.allocPrint(a, "Per minute ({s})", .{u}) catch fig.per_minute_label;
        fig.since_label = std.fmt.allocPrint(a, "Since first ({s})", .{u}) catch fig.since_label;
    }
    const su = watch_set.summary(w) orelse return fig;
    const dash = "\u{2014}";
    return .{
        .per_minute_label = fig.per_minute_label,
        .since_label = fig.since_label,
        .per_minute = if (su.last.per_minute) |p| watch_text.signed(a, p) else dash,
        .since = if (su.since_first) |d| watch_text.signed(a, d) else dash,
        .sends = std.fmt.allocPrint(a, "{d}", .{w.count}) catch "",
    };
}

// The three figures: the first against the left edge, the second in the middle, the last against
// the right edge, each block only as wide as it needs, its value under its label's right edge.
// When the widest value can't fit a third of the width even at the floor size, they stack: one
// full-width row each, label on the left and value on the right.
pub fn figures_row(a: std.mem.Allocator, t: *const Theme, fig: Figures, width: f32) *Node {
    std.debug.assert(width > 0);
    const gap: f32 = 16;
    const col = @max(40, (width - 2 * gap) / 3);
    const pm = sign_color(t, fig.per_minute);
    if (figures_need(fig) > col) {
        // Room for the longest label, and a gap.
        const label_room = @max(label_width(fig.per_minute_label), label_width(fig.since_label)) + 8;
        return zigui.col(.{ .gap = .{ .px = 6 }, .width = width, .name = "watch-figures" }, &.{
            figure_line(t, fig.per_minute_label, fig.per_minute, pm, width, label_room),
            figure_line(t, fig.since_label, fig.since, sign_color(t, fig.since), width, label_room),
            figure_line(t, "Sends", fig.sends, null, width, label_room),
        });
    }
    return zigui.row(.{ .gap = .{ .px = gap }, .name = "watch-figures" }, &.{
        zigui.row(.{ .grow = 1, .basis = 0, .min_width = 0, .justify = .flex_start }, &.{
            figure(a, t, fig.per_minute_label, fig.per_minute, pm, col),
        }),
        zigui.row(.{ .grow = 1, .basis = 0, .min_width = 0, .justify = .center }, &.{
            figure(a, t, fig.since_label, fig.since, sign_color(t, fig.since), col),
        }),
        zigui.row(.{ .grow = 1, .basis = 0, .min_width = 0, .justify = .flex_end }, &.{
            figure(a, t, "Sends", fig.sends, null, col),
        }),
    });
}

const LABEL_SIZE: f32 = 11;

// About how wide a figure's label draws.
// Labels are in the UI face, narrower than the mono figures: measured with the mono advance,
// "Since first (°C)" looks too wide for a phone's third and the figures would always stack.
const LABEL_ADVANCE: f32 = 0.56;

fn label_width(label: []const u8) f32 {
    const n: f32 = @floatFromInt(std.unicode.utf8CountCodepoints(label) catch label.len);
    return n * LABEL_ADVANCE * LABEL_SIZE;
}

// The widest a figure's block gets: its label, or its value at the floor size.
fn figures_need(fig: Figures) f32 {
    const value = @max(fig.per_minute.len, fig.since.len, fig.sends.len);
    const label = @max(label_width(fig.per_minute_label), label_width(fig.since_label));
    return @max(text_width(value, VALUE_FLOOR), label);
}

fn figure(
    a: std.mem.Allocator,
    t: *const Theme,
    label: []const u8,
    value: []const u8,
    color: ?zigui.Rgba,
    col: f32,
) *Node {
    _ = a;
    std.debug.assert(label.len > 0);
    return zigui.col(.{
        .gap = .{ .px = 2 },
        .min_width = 0,
        .cross = .flex_end,
        .name = "watch-figure",
    }, &.{
        zigui.text(label, .{ .size = LABEL_SIZE, .color = t.muted_foreground }),
        zigui.text(value, .{
            .size = fit_size(value.len, col, 14),
            .weight = .semi_bold,
            .color = color,
            .font_family = MONO,
        }),
    });
}

// One stacked figure: its label on the left, its value right-aligned, across the whole width.
fn figure_line(
    t: *const Theme,
    label: []const u8,
    value: []const u8,
    color: ?zigui.Rgba,
    width: f32,
    label_room: f32,
) *Node {
    std.debug.assert(label.len > 0);
    return zigui.row(.{ .width = width, .cross = .center, .gap = .{ .px = 8 }, .name = "watch-figure" }, &.{
        zigui.text(label, .{ .size = LABEL_SIZE, .color = t.muted_foreground }),
        zigui.row(.{ .grow = 1, .min_width = 0, .justify = .flex_end }, &.{zigui.text(value, .{
            .size = fit_size(value.len, @max(width - label_room, 1), 14),
            .weight = .semi_bold,
            .color = color,
            .font_family = MONO,
        })}),
    });
}

pub fn sign_color(t: *const Theme, text: []const u8) ?zigui.Rgba {
    if (text.len == 0) return null;
    if (text[0] == '+') return t.success;
    if (text[0] == '-') return t.destructive;
    return null;
}

const testing = std.testing;

test "a long figure never reaches the next one" {
    var l = zigui.testing.Layout.init(testing.allocator, 330, 100);
    defer l.deinit();
    l.begin(null);
    const fig: Figures = .{ .per_minute = "-82,336.12", .since = "-1,650,000.00", .sends = "6" };
    try l.layout(figures_row(l.fc.arena, l.fc.theme, fig, 330));
    var bx: [3][2]f32 = undefined;
    var n: usize = 0;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "watch-figure")) continue;
        bx[n] = .{ r.x, r.w };
        n += 1;
    }
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expect(bx[0][0] + bx[0][1] <= bx[1][0]);
    try testing.expect(bx[1][0] + bx[1][1] <= bx[2][0]);
}

test "the figures sit left, middle and right, each value under its label's right edge" {
    var l = zigui.testing.Layout.init(testing.allocator, 330, 100);
    defer l.deinit();
    l.begin(null);
    const fig: Figures = .{ .per_minute = "-4.2", .since = "+1.5", .sends = "10" };
    try l.layout(figures_row(l.fc.arena, l.fc.theme, fig, 330));
    var bx: [3][2]f32 = undefined;
    var n: usize = 0;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "watch-figure")) continue;
        bx[n] = .{ r.x, r.w };
        n += 1;
    }
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectApproxEqAbs(@as(f32, 0), bx[0][0], 0.5); // against the left edge
    try testing.expectApproxEqAbs(@as(f32, 330), bx[2][0] + bx[2][1], 0.5); // against the right
    try testing.expectApproxEqAbs(@as(f32, 165), bx[1][0] + bx[1][1] / 2, 0.5); // centered
    // Each block is only as wide as its label or value, so the value's right edge is the label's.
    for (bx) |b| try testing.expect(b[1] < 110);
}

test "on a narrow phone, long figures stack and nothing overlaps or runs past the width" {
    const width: f32 = 320;
    var l = zigui.testing.Layout.init(testing.allocator, width, 200);
    defer l.deinit();
    l.begin(null);
    const fig: Figures = .{ .per_minute = "-82,336.12", .since = "+1,400,000,000.00", .sends = "6" };
    try l.layout(figures_row(l.fc.arena, l.fc.theme, fig, width));
    var bx: [3][4]f32 = undefined;
    var n: usize = 0;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "watch-figure")) continue;
        bx[n] = .{ r.x, r.y, r.w, r.h };
        n += 1;
    }
    try testing.expectEqual(@as(usize, 3), n);
    for (bx, 0..) |b, i| {
        try testing.expect(b[0] >= 0 and b[0] + b[2] <= width + 0.5);
        // The value at its fitted size fits beside the label.
        const v = switch (i) {
            0 => fig.per_minute,
            1 => fig.since,
            else => fig.sends,
        };
        const size = fit_size(v.len, width - 80, 14);
        try testing.expect(text_width(v.len, size) <= b[2] - 80 + 0.5);
        for (bx[i + 1 ..]) |o| {
            const apart_x = b[0] + b[2] <= o[0] + 0.5 or o[0] + o[2] <= b[0] + 0.5;
            const apart_y = b[1] + b[3] <= o[1] + 0.5 or o[1] + o[3] <= b[1] + 0.5;
            try testing.expect(apart_x or apart_y);
        }
    }
}

test "a chart point's tooltip: its send time, its real value, and its change in color" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.path.set("data.accountInfos[0].amount.value");
    w.unit.set("IDR");
    w.record(watch_set.Entry.of(0, "139972592301.50"));
    w.record(watch_set.Entry.of(60_000, "139972592401.50"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = zigui.Theme.default_dark();
    const tip = tip_of(arena.allocator(), &t, w, 1, 0);
    try testing.expectEqual(@as(usize, 8), tip.title.len); // 07:01:00, in local time
    try testing.expectEqual(@as(usize, 2), tip.rows.len);
    try testing.expectEqualStrings("amount.value", tip.rows[0].name);
    try testing.expectEqualStrings("139,972,592,401.50 IDR", tip.rows[0].value);
    try testing.expect(!tip.rows[0].swatch);
    try testing.expectEqualStrings("+100.00", tip.rows[1].value);
    try testing.expectEqual(t.success, tip.rows[1].value_color.?);
}

test "a value and its unit fit their room together, down to the floor size" {
    for ([_]?[]const u8{ null, "IDR", "\u{b0}C", "kilowatthour" }) |unit| {
        for (1..40) |chars| {
            const room: f32 = 220;
            const size = fit_with_unit(chars, unit, room, 19);
            if (size == VALUE_FLOOR) continue; // as small as it goes
            try testing.expect(text_width(chars, size) + unit_room(unit) <= room);
        }
    }
    try testing.expectEqual(@as(f32, 0), unit_room(null));
    try testing.expect(unit_room("\u{b0}C") < unit_room("kWh")); // characters, not bytes
}

test "short figures with unit labels stay on one row on a phone" {
    var l = zigui.testing.Layout.init(testing.allocator, 355, 200);
    defer l.deinit();
    l.begin(null);
    var fig: Figures = .{ .per_minute = "-4.2", .since = "+1.5", .sends = "10" };
    fig.per_minute_label = "Per minute (°C)";
    fig.since_label = "Since first (°C)";
    try l.layout(figures_row(l.fc.arena, l.fc.theme, fig, 355));
    var ys: [3]f32 = undefined;
    var n: usize = 0;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "watch-figure")) continue;
        ys[n] = r.y;
        n += 1;
    }
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectApproxEqAbs(ys[0], ys[1], 0.5); // one row, not stacked
    try testing.expectApproxEqAbs(ys[1], ys[2], 0.5);
}

test "the rate and since-first labels name the unit, and long labels stack the figures" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.record(watch_set.Entry.of(0, "21.5"));
    w.record(watch_set.Entry.of(60_000, "21.1"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("Per minute", figures_of(a, w).per_minute_label);
    w.unit.set("kilowatthour");
    const fig = figures_of(a, w);
    try testing.expectEqualStrings("Per minute (kilowatthour)", fig.per_minute_label);
    try testing.expectEqualStrings("Since first (kilowatthour)", fig.since_label);
    // Short values, but labels too long for a third of a phone's row: they stack.
    const width: f32 = 320;
    var l = zigui.testing.Layout.init(testing.allocator, width, 200);
    defer l.deinit();
    l.begin(null);
    try l.layout(figures_row(l.fc.arena, l.fc.theme, fig, width));
    for (l.rects.items) |r| {
        if (r.text.len == 0) continue;
        try testing.expect(r.x >= -0.5 and r.x + r.w <= width + 0.5);
    }
    var lines: usize = 0;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "watch-figure")) continue;
        lines += 1;
        try testing.expectApproxEqAbs(width, r.w, 0.5); // a full-width line each, not a third
    }
    try testing.expectEqual(@as(usize, 3), lines);
}
