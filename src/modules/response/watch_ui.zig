const std = @import("std");
const zigui = @import("zigui");
const Node = zigui.Node;
const Theme = zigui.Theme;
const fonts = @import("../../core/theme/fonts.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const decimal = @import("decimal.zig");
const watch_set = @import("watch_set.zig");
const watch_text = @import("watch_text.zig");
const Watch = watch_set.Watch;
const Decimal = decimal.Decimal;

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

// The chart's left gutter: line_chart keeps it for axis labels even with no grid. It sits
// before the line as space.
pub const CHART_GUTTER: f32 = 36;

// The last sends as a line, `width` wide past the gutter: each the amount above the lowest of
// them (the chart's floor is zero, so the raw values would draw flat). Null with fewer than two
// numbers, or when they never moved.
pub fn sparkline(
    a: std.mem.Allocator,
    t: *const Theme,
    w: *const Watch,
    width: ?f32,
    height: f32,
    filled: bool,
) ?*Node {
    const ch = zigui.kit.chart;
    const hist = w.history();
    const from = hist.len -| ch.MAX_POINTS;
    var vals: std.ArrayList(f64) = .empty;
    for (hist[from..]) |*e| {
        if (e.state != .value) continue;
        const d = decimal.parse(e.value()) orelse continue;
        vals.append(a, as_f64(d)) catch return null;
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
    const rising = pts[pts.len - 1] >= pts[0];
    const series = a.dupe(ch.Series, &.{.{
        .name = "Above the lowest",
        .color = if (rising) t.success else t.destructive,
        .values = pts,
    }}) catch return null;
    return zigui.col(.{
        .width = if (width) |x| x + CHART_GUTTER else null,
        .height = height,
        .shrink = 0,
        .name = "watch-spark",
    }, &.{zigui.line_chart(.{
        .theme = t,
        .series = series,
        .grid = false,
        .fill = filled,
        .gradient = filled,
    }, height)});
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

// "Per minute", "Since first", "Sends": the figures one row shows under the chart.
pub const Figures = struct { per_minute: []const u8, since: []const u8, sends: []const u8 };

pub fn figures_of(a: std.mem.Allocator, w: *const Watch) Figures {
    const su = watch_set.summary(w) orelse return .{ .per_minute = "", .since = "", .sends = "0" };
    const dash = "\u{2014}";
    return .{
        .per_minute = if (su.last.per_minute) |p| watch_text.signed(a, p) else dash,
        .since = if (su.since_first) |d| watch_text.signed(a, d) else dash,
        .sends = std.fmt.allocPrint(a, "{d}", .{w.count}) catch "",
    };
}

pub fn figure(t: *const Theme, label: []const u8, value: []const u8, color: ?zigui.Rgba) *Node {
    std.debug.assert(label.len > 0);
    return zigui.col(.{ .grow = 1, .basis = 0, .gap = .{ .px = 2 }, .min_width = 0 }, &.{
        zigui.text(label, .{ .size = 11, .color = t.muted_foreground }),
        zigui.text(value, .{
            .size = 14,
            .weight = .semi_bold,
            .color = color,
            .font_family = MONO,
        }),
    });
}

pub fn sign_color(t: *const Theme, text: []const u8) ?zigui.Rgba {
    if (text.len == 0) return null;
    if (text[0] == '+') return t.success;
    if (text[0] == '-') return t.destructive;
    return null;
}
