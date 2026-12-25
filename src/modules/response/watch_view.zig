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
const watch_text = @import("watch_text.zig");
const watch_phone = @import("watch_phone.zig");
const Set = watch_set.Set;
const Watch = watch_set.Watch;
const Decimal = decimal.Decimal;

// The watched values above the response body on the desktop: one slim line of whole chips
// (the default), or a grid of cards. A phone draws its own list (watch_phone.zig). Builders
// take the arena and theme, not the frame, so a layout test can draw them.

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const MONO = fonts.mono;
pub const LINE_H: f32 = 32;
const CHIP_H: f32 = 24;
const CHIP_PAD: f32 = 10;
const CHIP_GAP: f32 = 8;
const CHIP_INNER_GAP: f32 = 6;
const CARD_MIN: f32 = 280;
const GRID_GAP: f32 = 10;
const SPARK_H: f32 = 22;
const TEXT_SIZE: f32 = 12;

// Each card's ... button, which anchors its menu.
pub var card_rects: [watch_set.MAX_WATCHES][4]f32 = @splat(.{ 0, 0, 0, 0 });

// What the Body section shows over the body, or null: watching off (in Settings or for
// this request), nothing watched, or the line hidden.
pub fn view(f: *Frame, app: *App) ?*Node {
    const s = watch.active(app) orelse return null;
    if (s.off or s.hidden or s.count == 0) return null;
    if (comptime is_touch) return watch_phone.view(f, app, s);
    const pane = pane_width(f, app);
    if (s.cards) return cards(f.arena, f.theme, s, pane, @max(150, f.size.height * 0.3));
    return line(f.arena, f.theme, s, chips_fitting(f, s, pane));
}

fn pane_width(f: *Frame, app: *App) f32 {
    const side: f32 = if (app.sidebar_collapsed) 0 else app.sidebar_w;
    return @max(0, f.size.width - side);
}

// The room the bar's Watch controls take, for the bar to shed its other items first.
pub fn bar_width(app: *App) f32 {
    const s = watch.active(app) orelse return 0;
    if (s.count == 0) return 0;
    return if (s.hidden and !s.off) 270 else 60;
}

// The response bar's Watch switch, and while the line is hidden a button that brings it back.
// On a narrow pane (`roomy` false) the label goes and the button says less.
pub fn bar_controls(f: *Frame, app: *App, roomy: bool) ?*Node {
    const s = watch.active(app) orelse return null;
    if (s.count == 0) return null;
    var kids: std.ArrayList(*Node) = .empty;
    if (s.hidden and !s.off) {
        const label = if (roomy)
            std.fmt.allocPrint(f.arena, "Show Watched ({d})", .{s.count}) catch ""
        else
            std.fmt.allocPrint(f.arena, "Show ({d})", .{s.count}) catch "";
        kids.append(f.arena, zigui.button(label, .{
            .variant = .ghost,
            .size = .sm,
            .icon = .eye,
            .on_click = zigui.on(App, watch.show),
        })) catch {};
    } else if (roomy) {
        kids.append(f.arena, zigui.text("Watch", .{ .size = 12, .muted = true })) catch {};
    }
    kids.append(f.arena, zigui.toggle(!s.off, "", .{
        .a11y_label = "Watch values for this request",
        .on_change = zigui.on(App, watch.toggle_request),
    })) catch {};
    std.debug.assert(kids.items.len <= 2);
    const out = kids.toOwnedSlice(f.arena) catch &.{};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 6 }, .shrink = 0 }, out);
}

const toggle_cards = zigui.on(App, watch.toggle_cards);
const show_cards = zigui.on(App, watch.toggle_cards);

fn rule(t: *const Theme) *Node {
    return zigui.col(.{ .height = 1, .shrink = 0, .bg = t.border }, &.{});
}

// Fixed: the chips give way to the buttons, never the other way.
fn button(label: []const u8, icon: zigui.Icon, click: zigui.ClickFn) *Node {
    return zigui.row(.{ .shrink = 0 }, &.{zigui.button(label, .{
        .variant = .ghost,
        .size = .sm,
        .icon = icon,
        .on_click = click,
    })});
}

const LINE_BUTTONS = [_][]const u8{ "Show Cards", "Hide" };

// How many whole chips fit beside the label and the buttons, with room kept for "+N" when
// some don't. Measured with the frame's own text metrics.
fn chips_fitting(f: *Frame, s: *const Set, pane: f32) usize {
    var widths: [watch_set.MAX_WATCHES]f32 = undefined;
    var arena_buf: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
    for (s.active(), 0..) |*w, i| {
        fba.reset();
        widths[i] = chip_width(f, fba.allocator(), w);
    }
    const mono: zigui.TextOpts = .{ .size = TEXT_SIZE, .font_family = MONO };
    var fixed: f32 = 2 * 12 + f.text_width("Watching 8", .{ .size = 12 });
    for (LINE_BUTTONS) |b| fixed += f.text_width(b, .{ .size = 13 }) + 32 + CHIP_GAP;
    const plus = f.text_width("+8", mono) + 2 * CHIP_PAD + 2;
    return fit_count(widths[0..s.count], pane - fixed - CHIP_GAP, plus);
}

fn chip_width(f: *Frame, a: std.mem.Allocator, w: *const Watch) f32 {
    const mono: zigui.TextOpts = .{ .size = TEXT_SIZE, .font_family = MONO };
    var strong = mono;
    strong.weight = .semi_bold;
    const sum = watch_set.summary(w);
    var width = 2 * CHIP_PAD + 2 + f.text_width(watch_text.short_path(w.path.slice()), mono);
    const value = if (sum) |su| watch_text.shown_value(a, su.last.entry) else "no value yet";
    width += CHIP_INNER_GAP + f.text_width(value, strong);
    const m = watch_text.mark_of(a, if (sum) |su| su.last else null);
    if (m.text.len > 0) width += CHIP_INNER_GAP + 14 + f.text_width(m.text, mono);
    return width;
}

// The first chips whose widths fit in `room`, all of them when they do; otherwise as many as
// fit beside a "+N" chip `plus` wide. Never fewer than one: a lone chip too wide gives up its
// path's tail.
pub fn fit_count(widths: []const f32, room: f32, plus: f32) usize {
    var total: f32 = 0;
    for (widths, 0..) |w, i| total += w + if (i > 0) CHIP_GAP else 0;
    if (total <= room) return widths.len;
    var used: f32 = plus;
    var n: usize = 0;
    for (widths) |w| {
        if (used + CHIP_GAP + w > room) break;
        used += CHIP_GAP + w;
        n += 1;
    }
    std.debug.assert(n < widths.len);
    return @max(n, 1);
}

// One line: "Watching 3", the chips that fit whole and a "+N" for the rest, and the buttons.
pub fn line(a: std.mem.Allocator, t: *const Theme, s: *const Set, fit: usize) *Node {
    std.debug.assert(s.count > 0);
    std.debug.assert(fit >= 1);
    const shown = @min(fit, s.count);
    var chips: std.ArrayList(*Node) = .empty;
    for (s.active()[0..shown]) |*w| chips.append(a, chip(a, t, w, shown == 1)) catch {};
    if (shown < s.count) chips.append(a, more_chip(a, t, s.count - shown)) catch {};
    const count = std.fmt.allocPrint(a, "Watching {d}", .{s.count}) catch "Watching";
    return zigui.col(.{ .shrink = 0 }, &.{
        zigui.row(.{
            .height = LINE_H,
            .cross = .center,
            .gap = .{ .px = CHIP_GAP },
            .pad = .{ .px = 12 },
            .name = "watch-line",
        }, &.{
            zigui.row(.{ .shrink = 0 }, &.{zigui.text(count, .{ .size = 12, .muted = true })}),
            zigui.row(.{
                .grow = 1,
                .min_width = 0,
                .clip = true,
                .gap = .{ .px = CHIP_GAP },
                .cross = .center,
                .name = "watch-chips",
            }, chips.toOwnedSlice(a) catch &.{}),
            button("Show Cards", .chevron_down, show_cards),
            button("Hide", .close, zigui.on(App, watch.hide)),
        }),
        rule(t),
    });
}

fn chip_box(t: *const Theme, shrinks: bool, kids: []const *Node) *Node {
    return zigui.row(.{
        .height = CHIP_H,
        .radius = CHIP_H / 2,
        .border = t.border,
        .border_width = 1,
        .pad = .{ .px = CHIP_PAD },
        .gap = .{ .px = CHIP_INNER_GAP },
        .cross = .center,
        .shrink = if (shrinks) 1 else 0,
        .min_width = if (shrinks) 0 else null,
        .name = "watch-chip",
    }, kids);
}

// `alone`: the only chip shown, which may cut its path to fit; others are whole or not shown.
fn chip(a: std.mem.Allocator, t: *const Theme, w: *const Watch, alone: bool) *Node {
    std.debug.assert(w.count <= watch_set.MAX_ENTRIES);
    const sum = watch_set.summary(w);
    const st: ?watch_set.Step = if (sum) |su| su.last else null;
    const value = if (st) |x| watch_text.shown_value(a, x.entry) else "no value yet";
    const has_value = if (st) |x| x.entry.state == .value else false;
    return chip_box(t, alone, &.{
        zigui.row(.{ .min_width = 0, .shrink = 1 }, &.{
            zigui.text(watch_text.short_path(w.path.slice()), .{
                .size = TEXT_SIZE,
                .font_family = MONO,
                .truncate = true,
            }),
        }),
        zigui.row(.{ .shrink = 0 }, &.{zigui.text(value, .{
            .size = TEXT_SIZE,
            .weight = if (has_value) .semi_bold else .normal,
            .muted = !has_value,
            .font_family = if (has_value) MONO else "",
        })}),
        change_mark(a, t, st, TEXT_SIZE),
    });
}

fn more_chip(a: std.mem.Allocator, t: *const Theme, n: usize) *Node {
    std.debug.assert(n > 0);
    const label = std.fmt.allocPrint(a, "+{d}", .{n}) catch "+";
    return zigui.row(.{
        .height = CHIP_H,
        .radius = CHIP_H / 2,
        .border = t.border,
        .border_width = 1,
        .pad = .{ .px = CHIP_PAD },
        .cross = .center,
        .shrink = 0,
        .on_click = show_cards,
        .name = "watch-more",
    }, &.{zigui.text(label, .{ .size = TEXT_SIZE, .font_family = MONO, .muted = true })});
}

pub fn tone_color(t: *const Theme, tone: watch_text.Tone) zigui.Rgba {
    return switch (tone) {
        .muted => t.muted_foreground,
        .down => t.destructive,
        .up => t.success,
        .warn => color_maps.warn(t),
    };
}

pub fn change_mark(a: std.mem.Allocator, t: *const Theme, st: ?watch_set.Step, size: f32) *Node {
    const m = watch_text.mark_of(a, st);
    std.debug.assert(size > 0);
    const color = tone_color(t, m.tone);
    var kids: [2]*Node = undefined;
    var n: usize = 0;
    const icon: ?zigui.Icon = switch (m.tone) {
        .down => .chevron_down,
        .up => .chevron_up,
        .muted, .warn => null,
    };
    if (icon) |ic| {
        kids[n] = zigui.icon(ic, .{ .size = size, .color = color });
        n += 1;
    }
    kids[n] = zigui.text(m.text, .{ .size = size, .color = color, .font_family = MONO });
    n += 1;
    const out = a.dupe(*Node, kids[0..n]) catch &.{};
    return zigui.row(.{ .shrink = 0, .gap = .{ .px = 2 }, .cross = .center }, out);
}

// How many cards a row holds: as many as fit at CARD_MIN or wider.
pub fn grid_columns(pane: f32) usize {
    const room = @max(0, pane - 24 + GRID_GAP);
    const cols: usize = @intFromFloat(@floor(room / (CARD_MIN + GRID_GAP)));
    return std.math.clamp(cols, 1, watch_set.MAX_WATCHES);
}

// The cards: a short header line, then the cards in rows (wrapping as the pane narrows), and
// one that says how to add another.
// The grid scrolls down past `max_h`, so the body under it always keeps room.
var cards_scroll: zigui.ScrollState = .{};

pub fn cards(a: std.mem.Allocator, t: *const Theme, s: *const Set, pane: f32, max_h: f32) *Node {
    std.debug.assert(s.count > 0);
    std.debug.assert(s.cards);
    const cols = grid_columns(pane);
    const card_w = (pane - 24 - GRID_GAP * @as(f32, @floatFromInt(cols - 1))) /
        @as(f32, @floatFromInt(cols));
    var cells: std.ArrayList(*Node) = .empty;
    for (s.active(), 0..) |*w, i| cells.append(a, card(a, t, w, i, card_w)) catch {};
    if (s.count < watch_set.MAX_WATCHES) cells.append(a, hint_card(t)) catch {};
    const count = std.fmt.allocPrint(a, "Watching {d}", .{s.count}) catch "Watching";
    const head = zigui.row(.{
        .height = 28,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 12 },
        .shrink = 0,
    }, &.{
        zigui.text(count, .{ .size = 12, .muted = true }),
        zigui.spacer(),
        button("Hide Cards", .chevron_up, toggle_cards),
        button("Hide", .close, zigui.on(App, watch.hide)),
    });
    const body = zigui.scroll(&cards_scroll, .{ .bar = .auto }, grid(a, cells.items, cols));
    body.style.max_height = .{ .px = max_h };
    return zigui.col(.{ .shrink = 0, .name = "watch-cards" }, &.{ head, body, rule(t) });
}

// Rows of `cols` equal cells; the last row keeps the cells' width with empty ones.
fn grid(a: std.mem.Allocator, cells: []const *Node, cols: usize) *Node {
    std.debug.assert(cols >= 1);
    var rows: std.ArrayList(*Node) = .empty;
    var i: usize = 0;
    while (i < cells.len) : (i += cols) {
        var row: std.ArrayList(*Node) = .empty;
        for (0..cols) |c| {
            const kid: []const *Node = if (i + c < cells.len) &.{cells[i + c]} else &.{};
            row.append(a, zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, kid)) catch {};
        }
        rows.append(a, zigui.row(.{
            .gap = .{ .px = GRID_GAP },
            .cross = .stretch,
        }, row.items)) catch {};
    }
    return zigui.col(.{
        .gap = .{ .px = GRID_GAP },
        .pad = .{ .px = 12 },
        .name = "watch-grid",
    }, rows.items);
}

fn card_box(t: *const Theme, kids: []const *Node) *Node {
    return zigui.col(.{
        .grow = 1,
        .pad = .{ .px = 9 },
        .gap = .{ .px = 3 },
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
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(a, card_head(a, w, i)) catch {};
    const su = watch_set.summary(w) orelse {
        const none = zigui.text("Not in a response yet.", .{ .size = 12, .muted = true });
        kids.append(a, none) catch {};
        return card_box(t, kids.items);
    };
    for (card_value(a, t, w, su, card_w - 20)) |n| kids.append(a, n) catch {};
    for (watch_text.detail_lines(a, w)) |d| {
        kids.append(a, zigui.text(d, .{ .size = 11, .muted = true, .truncate = true })) catch {};
    }
    if (!su.never_changed) if (sparkline(a, t, w)) |sp| kids.append(a, sp) catch {};
    return card_box(t, kids.items);
}

fn card_head(a: std.mem.Allocator, w: *const Watch, i: usize) *Node {
    const path = if (w.path.n == 0) "body" else w.path.slice();
    const many = std.fmt.allocPrint(a, "{d} sends", .{w.count}) catch "";
    const sends = if (w.count == 1) "1 send" else many;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(path, .{
                .size = 11,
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

const VALUE_SIZE: f32 = 17;
const VALUE_FLOOR: f32 = 12;
const MONO_ADVANCE: f32 = 0.62; // the mono face's advance per em, a touch over, to be safe

// The size the value is drawn at so it is never cut: 18 px, smaller down to a floor when the
// card is narrow, and at the floor a long value wraps rather than ending in an ellipsis.
pub fn value_size(chars: usize, room: f32) f32 {
    std.debug.assert(room >= 0);
    const n: f32 = @floatFromInt(@max(chars, 1));
    return std.math.clamp(@floor(room / (n * MONO_ADVANCE)), VALUE_FLOOR, VALUE_SIZE);
}

// The value, its unit and the change badge: on one line when they fit, else the value on its
// own line and the unit and badge under it.
fn card_value(
    a: std.mem.Allocator,
    t: *const Theme,
    w: *const Watch,
    su: watch_set.Summary,
    room: f32,
) []const *Node {
    const value = watch_text.shown_value(a, su.last.entry);
    const has_value = su.last.entry.state == .value;
    const size = value_size(value.len, room);
    const big = zigui.text(value, .{
        .size = if (has_value) size else 13,
        .weight = if (has_value) .semi_bold else .normal,
        .muted = !has_value,
        .font_family = if (has_value) MONO else "",
    });
    const unit: ?*Node = if (w.unit.n > 0 and su.last.number != null)
        zigui.text(w.unit.slice(), .{ .size = 11, .muted = true })
    else
        null;
    const m = watch_text.mark_of(a, su.last);
    const badge: ?*Node = if (m.text.len == 0) null else zigui.row(.{
        .shrink = 0,
        .radius = 12,
        .bg = zigui.mix(t.card, tone_color(t, m.tone), 0.16),
        .pad = .{ .px = 8 },
        .height = 22,
        .cross = .center,
    }, &.{change_mark(a, t, su.last, 12)});
    const value_w = @as(f32, @floatFromInt(value.len)) * size * MONO_ADVANCE;
    const unit_w: f32 = if (unit != null) @as(f32, @floatFromInt(w.unit.n)) * 7 + 6 else 0;
    const badge_w: f32 = if (badge != null) @as(f32, @floatFromInt(m.text.len)) * 7.5 + 34 else 0;
    const one_line = value_w + unit_w + badge_w + 12 <= room;
    var out: std.ArrayList(*Node) = .empty;
    var second: std.ArrayList(*Node) = .empty;
    if (unit) |u| second.append(a, u) catch {};
    second.append(a, zigui.spacer()) catch {};
    if (badge) |b| second.append(a, b) catch {};
    if (one_line) {
        var first: std.ArrayList(*Node) = .empty;
        first.append(a, zigui.row(.{ .shrink = 0 }, &.{big})) catch {};
        first.appendSlice(a, second.items) catch {};
        out.append(a, val_row(first.items)) catch {};
        return out.items;
    }
    out.append(a, zigui.row(.{ .min_width = 0, .name = "watch-card-value" }, &.{big})) catch {};
    if (unit != null or badge != null) out.append(a, val_row(second.items)) catch {};
    return out.items;
}

fn val_row(kids: []const *Node) *Node {
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 6 }, .name = "watch-card-value" }, kids);
}

// The last sends as a line, each the amount above the lowest of them (the chart's floor is
// zero, so the raw values would draw flat).
fn sparkline(a: std.mem.Allocator, t: *const Theme, w: *const Watch) ?*Node {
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
    for (vals.items) |v| lo = @min(lo, v);
    const pts = a.alloc(f32, vals.items.len) catch return null;
    for (vals.items, 0..) |v, i| {
        const up = v - lo;
        pts[i] = if (std.math.isFinite(up)) @floatCast(@min(up, 3.0e38)) else 0;
    }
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

fn hint_card(t: *const Theme) *Node {
    return zigui.col(.{
        .grow = 1,
        .pad = .{ .px = 14 },
        .radius = 8,
        .border = t.border,
        .border_width = 1,
        .border_dash = .{ 4, 4 },
        .cross = .center,
        .justify = .center,
    }, &.{zigui.text("Click a value in the body, then Watch Value.", .{
        .size = 12,
        .muted = true,
    })});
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

pub fn sample(s: *Set, long: bool) void {
    s.reset("ws", "r1");
    const path = if (long)
        "data.accountInfos[0].balances.available.amount.inTheAccountCurrencyOfTheHolderValue"
    else
        "data.accountInfos[0].amount.value";
    _ = s.add(path);
    s.watches[0].record(watch_set.Entry.of(0, "139968742901.00"));
    s.watches[0].record(watch_set.Entry.of(120_000, "139968742401.00"));
    _ = s.add("data.responseCode");
    s.watches[1].record(watch_set.Entry.of(0, "2006100"));
    s.watches[1].record(watch_set.Entry.of(120_000, "2006100"));
}

test "whole chips only: all when they fit, else as many as fit beside +N" {
    const w = [_]f32{ 200, 150, 150 };
    try testing.expectEqual(@as(usize, 3), fit_count(&w, 600, 40));
    try testing.expectEqual(@as(usize, 2), fit_count(&w, 500, 40)); // 40 + 8 + 200 + 8 + 150
    try testing.expectEqual(@as(usize, 1), fit_count(&w, 300, 40));
    try testing.expectEqual(@as(usize, 1), fit_count(&w, 50, 40)); // one, its path cut
}

fn lay_line(l: *zigui.testing.Layout, s: *const Set, fit: usize) !void {
    l.begin(null);
    try l.layout(line(l.fc.arena, l.fc.theme, s, fit));
}

test "the compact line is one 32 px row of whole, spaced chips and a +N" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    sample(s, false);
    _ = s.add("data.status");
    s.watches[2].record(watch_set.Entry.of(0, "active"));
    var l = zigui.testing.Layout.init(testing.allocator, 900, 200);
    defer l.deinit();
    try lay_line(&l, s, 2);
    const row = try l.get("watch-line");
    try testing.expectEqual(LINE_H, row.h);
    var xs: [2][2]f32 = undefined;
    var n: usize = 0;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "watch-chip")) continue;
        try testing.expectEqual(CHIP_H, r.h);
        xs[n] = .{ r.x, r.x + r.w };
        n += 1;
    }
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expect(xs[1][0] - xs[0][1] >= CHIP_GAP); // chips don't touch
    const more = try l.get("watch-more");
    try testing.expect(more.x - xs[1][1] >= CHIP_GAP);
    const chips = try l.get("watch-chips");
    try testing.expect(more.x + more.w <= chips.x + chips.w); // nothing cut at the buttons
}

test "a lone chip with a long path cuts the path, not the chip" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    sample(s, true);
    var l = zigui.testing.Layout.init(testing.allocator, 520, 200);
    defer l.deinit();
    try lay_line(&l, s, 1);
    const chip_r = try l.get("watch-chip");
    const chips = try l.get("watch-chips");
    try testing.expect(chip_r.x + chip_r.w <= chips.x + chips.w + 0.5);
    try testing.expectEqual(CHIP_H, chip_r.h);
}

test "the cards flow into rows of at least 280 px, never past the pane" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    sample(s, false);
    s.cards = true;
    try testing.expectEqual(@as(usize, 4), grid_columns(1200));
    try testing.expectEqual(@as(usize, 2), grid_columns(700));
    try testing.expectEqual(@as(usize, 1), grid_columns(300));
    for ([_]f32{ 640, 940, 1440 }) |pane| {
        var l = zigui.testing.Layout.init(testing.allocator, pane, 800);
        defer l.deinit();
        l.begin(null);
        try l.layout(cards(l.fc.arena, l.fc.theme, s, pane, 2000));
        var n: usize = 0;
        for (l.rects.items) |r| {
            if (!std.mem.eql(u8, r.name, "watch-card")) continue;
            try testing.expect(r.w >= CARD_MIN - 1);
            try testing.expect(r.x + r.w <= pane);
            n += 1;
        }
        try testing.expectEqual(@as(usize, 2), n);
    }
}

test "a card's value is never cut: it shrinks to a floor and the badge moves under it" {
    try testing.expectEqual(VALUE_SIZE, value_size(18, 400));
    try testing.expect(value_size(18, 180) < VALUE_SIZE);
    try testing.expectEqual(VALUE_FLOOR, value_size(64, 100));
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    sample(s, false);
    s.cards = true;
    var l = zigui.testing.Layout.init(testing.allocator, 300, 800);
    defer l.deinit();
    l.begin(null);
    try l.layout(cards(l.fc.arena, l.fc.theme, s, 300, 2000));
    var rows: usize = 0;
    for (l.rects.items) |r| rows += @intFromBool(std.mem.eql(u8, r.name, "watch-card-value"));
    try testing.expect(rows >= 3); // the balance's value and its badge on two lines
}

test "random sets of odd values lay out without a crash" {
    var prng = std.Random.DefaultPrng.init(0x5741_5443_4801);
    const r = prng.random();
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    var buf: [80]u8 = undefined;
    for (0..60) |_| {
        s.reset("ws", "r1");
        s.cards = r.boolean();
        const n = r.uintLessThan(usize, watch_set.MAX_WATCHES) + 1;
        for (0..n) |i| {
            var pb: [12]u8 = undefined;
            _ = s.add(std.fmt.bufPrint(&pb, "p{d}.value", .{i}) catch "p");
            for (0..r.uintLessThan(usize, 6)) |k| {
                const len = r.uintLessThan(usize, buf.len);
                r.bytes(buf[0..len]);
                var e = if (r.uintLessThan(u8, 5) == 0)
                    watch_set.Entry.none(@intCast(k), .missing)
                else
                    watch_set.Entry.of(@intCast(k * 700), buf[0..len]);
                e.number = r.boolean();
                s.watches[i].record(e);
            }
        }
        var l = zigui.testing.Layout.init(testing.allocator, 200 + r.float(f32) * 1400, 600);
        defer l.deinit();
        l.begin(null);
        const pane = l.size.width;
        const root = if (s.cards) cards(l.fc.arena, l.fc.theme, s, pane, 2000) else line(
            l.fc.arena,
            l.fc.theme,
            s,
            r.uintLessThan(usize, s.count) + 1,
        );
        try l.layout(root);
    }
}
