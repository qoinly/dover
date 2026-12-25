const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Theme = zigui.Theme;
const App = @import("../../app.zig").App;
const fonts = @import("../../core/theme/fonts.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const overlay = @import("../../core/shell/overlay.zig");
const decimal = @import("decimal.zig");
const watch = @import("watch.zig");
const watch_set = @import("watch_set.zig");
const Set = watch_set.Set;
const Watch = watch_set.Watch;
const Decimal = decimal.Decimal;

// The watched values above the response body: one slim line of chips (the default), or a
// card per value. Builders take the arena and theme, not the frame, so a layout test can
// draw them.

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const MONO = fonts.mono;
pub const LINE_H: f32 = if (is_touch) 44 else 32;
const CARD_W: f32 = 440;
const SPARK_H: f32 = 36;

// Each card's ... button, which anchors its menu.
pub var card_rects: [watch_set.MAX_WATCHES][4]f32 = @splat(.{ 0, 0, 0, 0 });

// What the Body section shows over the body, or null: watching off (in Settings or for
// this request), nothing watched, or the line hidden.
pub fn view(f: *Frame, app: *App) ?*Node {
    const s = watch.active(app) orelse return null;
    if (s.off or s.hidden or s.count == 0) return null;
    if (s.cards) return cards(f.arena, f.theme, s, card_width(f.size.width));
    return line(f.arena, f.theme, s);
}

// A phone shows one card at a time with the next one peeking in; a wider pane a row of them.
pub fn card_width(pane: f32) f32 {
    std.debug.assert(pane >= 0);
    if (pane < 600) return @max(200, pane - 56);
    return CARD_W;
}

// The cards scroll across, so they never take the body's height from it.
var cards_scroll: zigui.ScrollState = .{};

// The response bar's Watch switch, and the eye that brings a hidden line back. The eye takes
// the label's place while the line is hidden, so the bar keeps its width.
pub fn bar_controls(f: *Frame, app: *App) ?*Node {
    const s = watch.active(app) orelse return null;
    if (s.count == 0) return null;
    var kids: std.ArrayList(*Node) = .empty;
    const lead = if (s.hidden and !s.off) zigui.button("", .{
        .variant = .ghost,
        .size = .icon_sm,
        .icon = .eye,
        .a11y_label = "Show watched values",
        .on_click = zigui.on(App, watch.show),
    }) else zigui.text("Watch", .{ .size = 12, .muted = true });
    kids.append(f.arena, lead) catch {};
    kids.append(f.arena, zigui.toggle(!s.off, "", .{
        .a11y_label = "Watch values for this request",
        .on_change = zigui.on(App, watch.toggle_request),
    })) catch {};
    std.debug.assert(kids.items.len > 0);
    const out = kids.toOwnedSlice(f.arena) catch &.{};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 6 }, .shrink = 0 }, out);
}

const toggle_cards = zigui.on(App, watch.toggle_cards);

fn rule(t: *const Theme) *Node {
    return zigui.col(.{ .height = 1, .shrink = 0, .bg = t.border }, &.{});
}

// Fixed: the chips give way to the buttons, never the other way.
fn button(label: []const u8, icon: zigui.Icon, click: zigui.ClickFn) *Node {
    return zigui.row(.{ .shrink = 0 }, &.{plain_button(label, icon, click)});
}

fn plain_button(label: []const u8, icon: zigui.Icon, click: zigui.ClickFn) *Node {
    if (comptime is_touch) {
        return zigui.adaptive.button(.{ .label = label, .style = .plain, .on_click = click });
    }
    return zigui.button(label, .{
        .variant = .ghost,
        .size = .sm,
        .icon = icon,
        .on_click = click,
    });
}

// One line: "Watching 2", a chip per value (cut at the end, never wrapped), and the buttons.
pub fn line(a: std.mem.Allocator, t: *const Theme, s: *const Set) *Node {
    std.debug.assert(s.count > 0);
    std.debug.assert(!s.cards);
    var chips: std.ArrayList(*Node) = .empty;
    for (s.active()) |*w| chips.append(a, chip(a, t, w)) catch {};
    const count = std.fmt.allocPrint(a, "Watching {d}", .{s.count}) catch "Watching";
    const strip = zigui.row(.{
        .grow = 1,
        .min_width = 0,
        .clip = true,
        .gap = .{ .px = 6 },
        .cross = .center,
        .name = "watch-chips",
    }, chips.toOwnedSlice(a) catch &.{});
    const head: []const *Node = if (is_touch) &.{} else &.{zigui.row(.{ .shrink = 0 }, &.{
        zigui.text(count, .{ .size = 12, .muted = true }),
    })};
    const kids = std.mem.concat(a, *Node, &.{ head, &.{
        strip,
        button(if (is_touch) "Cards" else "Show Cards", .chevron_down, toggle_cards),
        button("Hide", .close, zigui.on(App, watch.hide)),
    } }) catch &.{};
    return zigui.col(.{ .shrink = 0 }, &.{
        zigui.row(.{
            .height = LINE_H,
            .cross = .center,
            .gap = .{ .px = 8 },
            .pad = .{ .px = 12 },
            .name = "watch-line",
        }, kids),
        rule(t),
    });
}

fn chip(a: std.mem.Allocator, t: *const Theme, w: *const Watch) *Node {
    std.debug.assert(w.count <= watch_set.MAX_ENTRIES);
    const sum = watch_set.summary(w);
    const value = if (sum) |su| shown_value(a, su.last) else "no value yet";
    const short = short_path(w.path.slice());
    return zigui.row(.{
        .height = 24,
        .radius = 12,
        .border = t.border,
        .border_width = 1,
        .pad = .{ .px = 10 },
        .gap = .{ .px = 6 },
        .cross = .center,
        .name = "watch-chip",
    }, &.{
        zigui.row(.{ .min_width = path_floor(short), .shrink = 1, .name = "watch-chip-path" }, &.{
            zigui.text(short, .{
                .size = 12,
                .font_family = MONO,
                .truncate = true,
            }),
        }),
        // A phone's line has room for the path and the change; the value is in the body.
        if (is_touch) zigui.row(.{}, &.{}) else zigui.row(.{ .shrink = 0 }, &.{
            zigui.text(value, .{ .size = 12, .weight = .semi_bold, .font_family = MONO }),
        }),
        change_mark(a, t, if (sum) |su| su.last else null, 12),
    });
}

// A squeezed chip keeps about a dozen characters of its path before the line cuts it; a
// shorter path keeps all of it.
fn path_floor(path: []const u8) f32 {
    const mono_char: f32 = 7.3; // the 12 px mono face's advance, near enough
    const chars: f32 = @floatFromInt(@min(path.len, 12));
    std.debug.assert(chars >= 0);
    return chars * mono_char;
}

// The last two parts of a path: "data.items[0].amount.value" reads "amount.value".
pub fn short_path(path: []const u8) []const u8 {
    if (path.len == 0) return "body";
    var dots: u8 = 0;
    var i = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] != '.') continue;
        dots += 1;
        if (dots == 2) return path[i..];
    }
    return path;
}

fn shown_value(a: std.mem.Allocator, st: watch_set.Step) []const u8 {
    const n = st.number orelse return st.entry.value();
    const buf = a.alloc(u8, 96) catch return st.entry.value();
    return decimal.format(buf, n, false);
}

fn magnitude(d: Decimal) Decimal {
    return .{ .units = if (d.units < 0) -d.units else d.units, .scale = d.scale };
}

const Mark = struct { text: []const u8, color: zigui.Rgba, icon: ?zigui.Icon };

// How the newest send moved: down in red, up in green, or a word for the rest.
fn mark_of(a: std.mem.Allocator, t: *const Theme, st: ?watch_set.Step) Mark {
    const muted = t.muted_foreground;
    const s = st orelse return .{ .text = "", .color = muted, .icon = null };
    if (s.first) return .{ .text = "first", .color = muted, .icon = null };
    if (s.change) |c| {
        if (c.sign() == 0) return .{ .text = "same", .color = muted, .icon = null };
        const buf = a.alloc(u8, 96) catch return .{ .text = "", .color = muted, .icon = null };
        const text = decimal.format(buf, magnitude(c), false);
        if (c.sign() < 0) return .{ .text = text, .color = t.destructive, .icon = .chevron_down };
        return .{ .text = text, .color = t.success, .icon = .chevron_up };
    }
    if (s.same) return .{ .text = "same", .color = muted, .icon = null };
    return .{ .text = "changed", .color = color_maps.warn(t), .icon = null };
}

fn change_mark(a: std.mem.Allocator, t: *const Theme, st: ?watch_set.Step, size: f32) *Node {
    const m = mark_of(a, t, st);
    std.debug.assert(size > 0);
    var kids: [2]*Node = undefined;
    var n: usize = 0;
    if (m.icon) |ic| {
        kids[n] = zigui.icon(ic, .{ .size = size, .color = m.color });
        n += 1;
    }
    kids[n] = zigui.text(m.text, .{ .size = size, .color = m.color, .font_family = MONO });
    n += 1;
    const out = a.dupe(*Node, kids[0..n]) catch &.{};
    return zigui.row(.{ .shrink = 0, .gap = .{ .px = 2 }, .cross = .center }, out);
}

// The cards: a header line, then a card per value and one that says how to add another.
pub fn cards(a: std.mem.Allocator, t: *const Theme, s: *const Set, card_w: f32) *Node {
    std.debug.assert(s.count > 0);
    std.debug.assert(s.cards);
    var kids: std.ArrayList(*Node) = .empty;
    for (s.active(), 0..) |*w, i| kids.append(a, card(a, t, w, i, card_w)) catch {};
    if (s.count < watch_set.MAX_WATCHES) kids.append(a, hint_card(t, card_w)) catch {};
    const count = std.fmt.allocPrint(a, "Watching {d}", .{s.count}) catch "Watching";
    const head = zigui.row(.{
        .height = LINE_H,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 12 },
    }, &.{
        zigui.text(count, .{ .size = 12, .muted = true }),
        zigui.spacer(),
        button(if (is_touch) "Less" else "Hide Cards", .chevron_up, toggle_cards),
        button("Hide", .close, zigui.on(App, watch.hide)),
    });
    const strip = zigui.row(.{
        .gap = .{ .px = 12 },
        .pad = .{ .px = 12 },
        .cross = .stretch,
        .name = "watch-card-row",
    }, kids.items);
    const body = zigui.scroll(&cards_scroll, .{ .axis = .horizontal, .bar = .auto }, strip);
    return zigui.col(.{ .shrink = 0, .name = "watch-cards" }, &.{ head, body, rule(t) });
}

fn card_box(t: *const Theme, card_w: f32, kids: []const *Node) *Node {
    return zigui.col(.{
        .width = card_w,
        .pad = .{ .px = 12 },
        .gap = .{ .px = 6 },
        .radius = 8,
        .bg = t.card,
        .border = t.border,
        .border_width = 1,
        .clip = true,
        .name = "watch-card",
    }, kids);
}

fn card(a: std.mem.Allocator, t: *const Theme, w: *const Watch, i: usize, card_w: f32) *Node {
    std.debug.assert(i < watch_set.MAX_WATCHES);
    const sum = watch_set.summary(w);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(a, card_head(a, w, i)) catch {};
    const su = sum orelse {
        const none = zigui.text("Not in a response yet.", .{ .size = 12, .muted = true });
        kids.append(a, none) catch {};
        return card_box(t, card_w, kids.items);
    };
    kids.append(a, card_value(a, t, w, su)) catch {};
    for (detail_lines(a, su)) |d| {
        kids.append(a, zigui.text(d, .{ .size = 11, .muted = true, .truncate = true })) catch {};
    }
    if (!su.never_changed) if (sparkline(a, t, w)) |sp| kids.append(a, sp) catch {};
    return card_box(t, card_w, kids.items);
}

fn card_head(a: std.mem.Allocator, w: *const Watch, i: usize) *Node {
    const path = if (w.path.n == 0) "body" else w.path.slice();
    const many = std.fmt.allocPrint(a, "{d} sends", .{w.count}) catch "";
    const sends = if (w.count == 1) "1 send" else many;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(path, .{
                .size = 12,
                .font_family = MONO,
                .muted = true,
                .truncate = true,
            }),
        }),
        zigui.row(.{ .shrink = 0 }, &.{zigui.text(sends, .{ .size = 11, .muted = true })}),
        zigui.button("", .{
            .variant = .ghost,
            .size = .icon_sm,
            .icon = .ellipsis,
            .a11y_label = "Watch options",
            .rect_out = &card_rects[i],
            .on_click = card_openers[i],
        }),
    });
}

fn card_value(
    a: std.mem.Allocator,
    t: *const Theme,
    w: *const Watch,
    su: watch_set.Summary,
) *Node {
    const value = shown_value(a, su.last);
    var big: std.ArrayList(*Node) = .empty;
    big.append(a, zigui.text(value, .{
        .size = 22,
        .weight = .semi_bold,
        .font_family = MONO,
        .truncate = true,
    })) catch {};
    if (w.unit.n > 0 and su.last.number != null) {
        big.append(a, zigui.text(w.unit.slice(), .{ .size = 11, .muted = true })) catch {};
    }
    const m = mark_of(a, t, su.last);
    const tint = zigui.mix(t.card, m.color, 0.16);
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{
            .grow = 1,
            .min_width = 0,
            .gap = .{ .px = 6 },
            .cross = .center,
        }, big.items),
        zigui.row(.{
            .shrink = 0,
            .radius = 12,
            .bg = tint,
            .pad = .{ .px = 8 },
            .height = 24,
            .cross = .center,
        }, &.{
            change_mark(a, t, su.last, 12),
        }),
    });
}

// The lines under the value: how long after the send before it came and what that makes per
// minute, then the change since the first kept send. A value that isn't a number says
// whether it changed.
fn detail_lines(a: std.mem.Allocator, su: watch_set.Summary) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const st = su.last;
    if (st.first) {
        out.append(a, "First send") catch {};
        return out.items;
    }
    const gap = gap_text(a, st.gap_ms orelse 0);
    const moved = if (st.change) |c| c.sign() != 0 else false;
    if (!moved) {
        if (st.number != null) if (su.since_first) |d| if (d.sign() != 0) {
            out.append(a, unmoved_line(a, su, gap)) catch {};
            out.append(a, since_line(a, d)) catch {};
            return out.items;
        };
        const words = if (su.never_changed)
            std.fmt.allocPrint(a, "Unchanged across {d} sends", .{su.sends})
        else if (st.same)
            std.fmt.allocPrint(a, "Same as the send before, {s} earlier", .{gap})
        else
            std.fmt.allocPrint(a, "Changed since the send before, {s} earlier", .{gap});
        out.append(a, words catch "") catch {};
        return out.items;
    }
    const pm = if (st.per_minute) |p| signed(a, p) else "";
    const first = if (pm.len > 0)
        std.fmt.allocPrint(a, "{s} after the send before, {s} / min", .{ gap, pm })
    else
        std.fmt.allocPrint(a, "{s} after the send before", .{gap});
    out.append(a, first catch "") catch {};
    if (su.since_first) |d| out.append(a, since_line(a, d)) catch {};
    return out.items;
}

fn unmoved_line(a: std.mem.Allocator, su: watch_set.Summary, gap: []const u8) []const u8 {
    std.debug.assert(!su.last.first);
    const words = "Same as the send before, {s} earlier";
    return std.fmt.allocPrint(a, words, .{gap}) catch "";
}

fn since_line(a: std.mem.Allocator, d: Decimal) []const u8 {
    std.debug.assert(d.scale <= decimal.MAX_SCALE);
    return std.fmt.allocPrint(a, "{s} since the first send", .{signed(a, d)}) catch "";
}

pub fn plain(a: std.mem.Allocator, d: Decimal) []const u8 {
    const buf = a.alloc(u8, 96) catch return "";
    return decimal.format(buf, d, false);
}

pub fn signed(a: std.mem.Allocator, d: Decimal) []const u8 {
    const buf = a.alloc(u8, 96) catch return "";
    return decimal.format(buf, d, true);
}

// "45s", "2m 0s", "3h 5m", "2d 4h".
pub fn gap_text(a: std.mem.Allocator, ms: i64) []const u8 {
    const s: u64 = @intCast(@divTrunc(@max(ms, 0), 1000));
    if (ms < 1000) return "<1s";
    if (s < 60) return std.fmt.allocPrint(a, "{d}s", .{s}) catch "";
    if (s < 3600) return std.fmt.allocPrint(a, "{d}m {d}s", .{ s / 60, s % 60 }) catch "";
    const h = s / 3600;
    if (s < 86400) return std.fmt.allocPrint(a, "{d}h {d}m", .{ h, s % 3600 / 60 }) catch "";
    return std.fmt.allocPrint(a, "{d}d {d}h", .{ s / 86400, s % 86400 / 3600 }) catch "";
}

// The last sends as a line, each the amount above the lowest of them (the chart's floor is
// zero, so the raw values would draw flat).
fn sparkline(a: std.mem.Allocator, t: *const Theme, w: *const Watch) ?*Node {
    const ch = zigui.kit.chart;
    const hist = w.history();
    const from = hist.len -| ch.MAX_POINTS;
    var vals: std.ArrayList(f64) = .empty;
    for (hist[from..]) |*e| {
        const d = decimal.parse(e.value()) orelse continue;
        vals.append(a, as_f64(d)) catch return null;
    }
    if (vals.items.len < 2) return null;
    var lo = vals.items[0];
    for (vals.items) |v| lo = @min(lo, v);
    const pts = a.alloc(f32, vals.items.len) catch return null;
    for (vals.items, 0..) |v, i| pts[i] = @floatCast(v - lo);
    std.debug.assert(pts.len <= ch.MAX_POINTS);
    const series = a.dupe(ch.Series, &.{.{
        .name = "Above the lowest",
        .color = color_maps.hue(t, .peach),
        .values = pts,
    }}) catch return null;
    return zigui.col(.{ .height = SPARK_H, .shrink = 0, .name = "watch-spark" }, &.{
        zigui.line_chart(.{ .theme = t, .series = series, .grid = false }, SPARK_H),
    });
}

// For drawing only: the numbers on screen are the exact ones.
fn as_f64(d: Decimal) f64 {
    const units: f64 = @floatFromInt(d.units);
    return units / std.math.pow(f64, 10, @floatFromInt(d.scale));
}

fn hint_card(t: *const Theme, card_w: f32) *Node {
    const words = if (is_touch)
        "Tap a value in the body, then Watch Value."
    else
        "Click a value in the body, then Watch Value.";
    return zigui.col(.{
        .width = @round(card_w * 0.6),
        .shrink = 0,
        .pad = .{ .px = 16 },
        .radius = 8,
        .border = t.border,
        .border_width = 1,
        .border_dash = .{ 4, 4 },
        .cross = .center,
        .justify = .center,
    }, &.{zigui.text(words, .{ .size = 12, .muted = true })});
}

fn opener(comptime i: usize) zigui.ClickFn {
    return zigui.on(App, struct {
        fn open(app: *App) void {
            overlay.open_watch_card(app, i);
        }
    }.open);
}

const card_openers = blk: {
    var out: [watch_set.MAX_WATCHES]zigui.ClickFn = undefined;
    for (&out, 0..) |*o, i| o.* = opener(i);
    break :blk out;
};

const testing = std.testing;

fn sample(s: *Set, long: bool) void {
    s.reset("ws", "r1");
    const path = if (long)
        "data.accountInfos[0].balances.available.amount.inTheAccountCurrencyOfTheHolder.value"
    else
        "data.accountInfos[0].amount.value";
    _ = s.add(path);
    s.watches[0].record(watch_set.Entry.of(0, "139968742901.00"));
    s.watches[0].record(watch_set.Entry.of(120_000, "139968742401.00"));
    _ = s.add("data.responseCode");
    s.watches[1].record(watch_set.Entry.of(0, "2006100"));
    s.watches[1].record(watch_set.Entry.of(120_000, "2006100"));
}

test "the compact line is one 32 px row that never wraps, and a long path gives way" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    for ([_]bool{ false, true }) |long| {
        sample(s, long);
        var l = zigui.testing.Layout.init(testing.allocator, 520, 200);
        defer l.deinit();
        l.begin(null);
        try l.layout(line(l.fc.arena, l.fc.theme, s));
        const row = try l.get("watch-line");
        try testing.expectEqual(LINE_H, row.h);
        const chips = try l.get("watch-chips");
        var first_y: ?f32 = null;
        for (l.rects.items) |r| {
            if (!std.mem.eql(u8, r.name, "watch-chip")) continue;
            if (first_y == null) first_y = r.y;
            try testing.expectEqual(first_y.?, r.y); // one row
            try testing.expect(r.h <= LINE_H);
        }
        try testing.expect(chips.x + chips.w <= row.x + row.w);
        const path = try l.get("watch-chip-path");
        try testing.expect(path.w > 0);
        if (long) try testing.expect(path.w < 300); // cut, not its natural width
    }
}

test "the cards show a card per value side by side, and never take the body's height" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    sample(s, false);
    s.cards = true;
    var l = zigui.testing.Layout.init(testing.allocator, 1200, 600);
    defer l.deinit();
    l.begin(null);
    try l.layout(cards(l.fc.arena, l.fc.theme, s, card_width(1200)));
    var n: usize = 0;
    var ys: [2]f32 = undefined;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "watch-card")) continue;
        try testing.expectEqual(CARD_W, r.w);
        ys[n] = r.y;
        n += 1;
    }
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqual(ys[0], ys[1]);
    _ = try l.get("watch-spark"); // the balance moved: a line; the code didn't: none
    var sparks: usize = 0;
    for (l.rects.items) |r| sparks += @intFromBool(std.mem.eql(u8, r.name, "watch-spark"));
    try testing.expectEqual(@as(usize, 1), sparks);
}

test "on a phone the cards scroll across, one in view and the next peeking in" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    sample(s, false);
    s.cards = true;
    var l = zigui.testing.Layout.init(testing.allocator, 390, 900);
    defer l.deinit();
    l.begin(null);
    try l.layout(cards(l.fc.arena, l.fc.theme, s, card_width(390)));
    var xs: [2]f32 = undefined;
    var n: usize = 0;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "watch-card")) continue;
        try testing.expectEqual(@as(f32, 390 - 56), r.w);
        xs[n] = r.x;
        n += 1;
    }
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expect(xs[0] < 390);
    try testing.expect(xs[1] < 390); // the second peeks in
    try testing.expect(xs[1] + 390 - 56 > 390); // and runs past the edge
}

test "the card's words: change per minute, since the first, and gaps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    sample(s, false);
    const lines = detail_lines(a, watch_set.summary(&s.watches[0]).?);
    try testing.expectEqualStrings("2m 0s after the send before, -250.00 / min", lines[0]);
    try testing.expectEqualStrings("-500.00 since the first send", lines[1]);
    const same = detail_lines(a, watch_set.summary(&s.watches[1]).?);
    try testing.expectEqualStrings("Unchanged across 2 sends", same[0]);
    try testing.expectEqualStrings("45s", gap_text(a, 45_400));
    try testing.expectEqualStrings("3h 5m", gap_text(a, (3 * 3600 + 5 * 60) * 1000));
    const short = short_path("data.accountInfos[0].amount.value");
    try testing.expectEqualStrings("amount.value", short);
    try testing.expectEqualStrings("responseCode", short_path("responseCode"));
}
