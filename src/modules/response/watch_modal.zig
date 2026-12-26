const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Theme = zigui.Theme;
const App = @import("../../app.zig").App;
const watch = @import("watch.zig");
const watch_set = @import("watch_set.zig");
const watch_text = @import("watch_text.zig");
const watch_ui = @import("watch_ui.zig");
const watch_history = @import("watch_history.zig");
const watch_pop = @import("watch_pop.zig");
const Set = watch_set.Set;
const Watch = watch_set.Watch;
const MONO = watch_ui.MONO;

// The desktop's watched values at full size: the popover grows out of the bar's chip into a
// large centered panel over a fading scrim, and shrinks back into the chip when it closes. A
// list of the values on the left; the chosen value's chart, figures and whole history on the
// right. The growth is the panel's own box eased from the chip's rect to its place, frame by
// frame; nothing in it is drawn by hand.

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const DURATION: f64 = 0.24; // seconds, each way
const EASE = [4]f32{ 0.2, 0, 0, 1 }; // a standard decelerate
const DETAIL_PAD: f32 = 20;

// The list beside the detail: a share of the panel, so a narrow window leaves the table room.
fn list_w(w: f32) f32 {
    return std.math.clamp(@round(w * 0.27), 220, 300);
}
const SPARK_W: f32 = 84;
const SPARK_MIN: f32 = 40; // narrower than this, the list row leaves its line out
const ROW_PAD: f32 = 12;
const SCRIM_ALPHA: f32 = 0.3;

const Phase = enum { closed, opening, open, closing };

var phase: Phase = .closed;
var started: f64 = 0; // the frame time the current move began, or a negative "next frame"
var from: [4]f32 = .{ 0, 0, 0, 0 }; // where the panel grows from: the chip
var chosen: watch_set.Text(watch_set.PATH_MAX) = .{};
var list_scroll: zigui.ScrollState = .{};
var detail_scroll: zigui.ScrollState = .{};

pub fn is_open() bool {
    return phase != .closed;
}

// Open on the `i`th value, growing from the chip.
pub fn open(app: *App, i: usize) void {
    const s = watch.active(app) orelse return;
    if (i >= s.count) return;
    chosen = s.watches[i].path;
    from = watch_pop.chip_rect;
    list_scroll = .{};
    detail_scroll = .{};
    phase = .opening;
    started = -1; // the first frame stamps it
    app.close_menu();
}

pub fn close(_: *App) void {
    if (phase == .closed or phase == .closing) return;
    from = watch_pop.chip_rect;
    phase = .closing;
    started = -1;
}

fn choose(app: *App, i: usize) void {
    const s = watch.active(app) orelse return;
    if (i >= s.count) return;
    chosen = s.watches[i].path;
    detail_scroll = .{};
}

fn hide(app: *App) void {
    close(app);
    watch.hide(app);
}

// How far open the panel is, 0 to 1, at frame time `now`; it settles the phase at the ends.
fn progress(now: f64) f32 {
    if (started < 0) started = now;
    const raw: f32 = @floatCast(std.math.clamp((now - started) / DURATION, 0, 1));
    const e = zigui.kit.motion.cubic_bezier(EASE, raw);
    switch (phase) {
        .opening => {
            if (raw >= 1) phase = .open;
            return e;
        },
        .closing => {
            if (raw >= 1) phase = .closed;
            return 1 - e;
        },
        .open => return 1,
        .closed => return 0,
    }
}

// The panel's rect between the chip's (t = 0) and its centered place (t = 1).
pub fn rect_at(chip: [4]f32, target: [4]f32, t: f32) [4]f32 {
    std.debug.assert(t >= 0);
    std.debug.assert(t <= 1);
    var out: [4]f32 = undefined;
    for (0..4) |k| out[k] = chip[k] + (target[k] - chip[k]) * t;
    return out;
}

pub fn target_rect(w: f32, h: f32) [4]f32 {
    const pw = @min(1240, @max(360, w - 80));
    const ph = @min(760, @max(300, h - 80));
    return .{ @round((w - pw) / 2), @round((h - ph) / 2), pw, ph };
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (comptime is_touch) return null;
    if (phase == .closed) return null;
    const s = watch.active(app) orelse {
        phase = .closed;
        return null;
    };
    if (s.count == 0 or s.off or s.hidden) {
        phase = .closed;
        return null;
    }
    for (zigui.key_presses()) |ev| if (ev.code == .escape) close(app);
    const t = progress(f.time);
    if (phase == .closed) return null;
    if (phase != .open) zigui.animate_motion();
    const target = target_rect(f.size.width, f.size.height);
    // With the system's Reduce Motion on, the panel doesn't grow: it fades in at its place.
    const still = zigui.reduce_motion();
    const r = if (still) target else rect_at(from, target, t);
    const faded = still and t < 1;
    const i = s.find(chosen.slice()) orelse 0;
    const inner = panel(f.arena, f.theme, s, i, target[2], target[3], watch_history.today(app));
    const veiled = zigui.layers(&.{ inner, zigui.fade_veil(f.theme.popover, 1 - t) });
    // Mid-growth the panel's box clips its full-size content, which settles in as it opens.
    const card = zigui.col(.{
        .width = r[2],
        .height = r[3],
        .bg = f.theme.popover,
        .radius = 12,
        .border = f.theme.border,
        .clip = true,
        .backdrop_mask = true,
        .on_click = absorb,
        .name = "watch-modal",
    }, if (faded) &.{veiled} else &.{inner});
    // A dialog to a screen reader, as the app's other modals are: what is behind it is
    // neither read nor pressed while it is up.
    const sem = f.arena.create(zigui.Semantics) catch return null;
    sem.* = .{
        .role = .dialog,
        .label = "Watched values",
        .merge = false,
        .flags = .{ .modal = true },
        .actions = .{ .dismiss = zigui.on(App, close), .ctx = app },
    };
    // The scrim darkens as the panel grows; the backdrop lifts the panel over the body.
    return zigui.col(.{
        .grow = 1,
        .bg = zigui.Rgba.init(0, 0, 0, SCRIM_ALPHA * t),
        .on_click = zigui.on(App, close),
    }, &.{
        zigui.modal_backdrop(),
        zigui.col(.{ .height = r[1], .shrink = 0 }, &.{}),
        zigui.row(.{}, &.{
            zigui.col(.{ .width = r[0], .shrink = 0 }, &.{}),
            zigui.col(.{ .semantics = sem }, &.{card}),
        }),
    });
}

fn absorb(_: ?*anyopaque) void {}

// The full-size panel, `w` by `h`: the header, then the list and the chosen value's detail.
pub fn panel(
    a: std.mem.Allocator,
    t: *const Theme,
    s: *const Set,
    chosen_i: usize,
    w: f32,
    h: f32,
    day: i64,
) *Node {
    std.debug.assert(chosen_i < s.count);
    const lw = list_w(w);
    var rows: std.ArrayList(*Node) = .empty;
    for (s.active(), 0..) |*wt, i| {
        if (i > 0) rows.append(a, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
        rows.append(a, list_row(a, t, wt, i, i == chosen_i, day, lw)) catch {};
    }
    const left = zigui.col(.{ .width = lw, .shrink = 0 }, &.{
        zigui.scroll(&list_scroll, .{ .grow = 1, .bar = .auto }, zigui.col(.{}, rows.items)),
    });
    const right = zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
        zigui.scroll(&detail_scroll, .{ .grow = 1, .bar = .auto }, detail(
            a,
            t,
            &s.watches[chosen_i],
            chosen_i,
            w - lw - 1,
            day,
        )),
    });
    return zigui.col(.{ .width = w, .height = h, .name = "watch-modal-panel" }, &.{
        header(t, s),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .grow = 1 }, &.{
            left,
            zigui.col(.{ .width = 1, .bg = t.border }, &.{}),
            right,
        }),
    });
}

fn header(t: *const Theme, s: *const Set) *Node {
    return zigui.row(.{
        .height = 52,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 16 },
        .shrink = 0,
    }, &.{
        zigui.text("Watched values", .{ .size = 15, .weight = .semi_bold, .color = t.foreground }),
        zigui.spacer(),
        zigui.text("Watch", .{ .size = 12, .muted = true }),
        zigui.toggle(!s.off, "", .{
            .a11y_label = "Watch values for this request",
            .on_change = zigui.on(App, watch.toggle_request),
        }),
        zigui.button("Hide", .{
            .variant = .ghost,
            .size = .sm,
            .icon = .eye_slash,
            .on_click = zigui.on(App, hide),
        }),
        zigui.button("Close", .{
            .variant = .outline,
            .size = .sm,
            .on_click = zigui.on(App, close),
        }),
    });
}

fn list_row(
    a: std.mem.Allocator,
    t: *const Theme,
    w: *const Watch,
    i: usize,
    on: bool,
    day: i64,
    row_w: f32,
) *Node {
    std.debug.assert(i < watch_set.MAX_WATCHES);
    const st: ?watch_set.Step = if (watch_set.summary(w)) |su| su.last else null;
    const inner = @max(0, row_w - 2 * ROW_PAD);
    // The value never truncates: it takes its row's width, a size smaller if it must, and the
    // little line beside it shows only where there is room left for it.
    var value: *Node = zigui.text("No value yet", .{ .size = 12, .muted = true });
    var value_w: f32 = inner;
    if (st) |x| {
        const v = watch_text.shown_value(a, x.entry);
        const unit = watch_ui.unit_for(w, x);
        const size = watch_ui.fit_with_unit(v.len, unit, inner, 14);
        value = watch_ui.value_with_unit(a, x.entry, size, unit);
        value_w = watch_ui.text_width(v.len, size) + watch_ui.unit_room(unit);
    }
    const room = inner - value_w - 8;
    var second: std.ArrayList(*Node) = .empty;
    second.append(a, zigui.row(.{ .grow = 1, .min_width = 0 }, &.{value})) catch {};
    if (room >= SPARK_MIN) {
        const sw = @min(SPARK_W, room);
        if (watch_ui.sparkline(a, t, w, sw, 18, false, day)) |sp| second.append(a, sp) catch {};
    }
    return zigui.col(.{
        .gap = .{ .px = 4 },
        .pad = .{ .px = ROW_PAD },
        .bg = if (on) zigui.mix(t.popover, t.muted, 0.6) else null,
        .hover_bg = if (on) null else zigui.mix(t.popover, t.muted, 0.3),
        .on_click = choosers[i],
        .name = "watch-modal-row",
    }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
            zigui.row(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(watch_text.short_path(w.path.slice()), .{
                .size = 12,
                .color = t.foreground,
                .truncate = true,
            })}),
            zigui.row(.{ .shrink = 0 }, &.{watch_ui.badge(a, t, st, 11)}),
        }),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, second.items),
    });
}

// The chosen value: its path, the value big, a chart, the figures, the whole history, and its
// actions.
fn detail(
    a: std.mem.Allocator,
    t: *const Theme,
    w: *const Watch,
    i: usize,
    width: f32,
    day: i64,
) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    const path = if (w.path.n == 0) "body" else w.path.slice();
    kids.append(a, zigui.text(path, .{ .size = 12, .muted = true, .font_family = MONO })) catch {};
    if (watch_set.summary(w)) |su| {
        const v = watch_text.shown_value(a, su.last.entry);
        const unit = watch_ui.unit_for(w, su.last);
        const size = watch_ui.fit_with_unit(v.len, unit, width - 200, 26);
        var line: std.ArrayList(*Node) = .empty;
        line.append(a, watch_ui.value_with_unit(a, su.last.entry, size, unit)) catch {};
        line.append(a, watch_ui.badge(a, t, su.last, 13)) catch {};
        const big = zigui.row(.{ .cross = .center, .gap = .{ .px = 10 } }, line.items);
        kids.append(a, big) catch {};
        const lines = watch_text.detail_lines(a, w);
        for (lines) |l| kids.append(a, zigui.text(l, .{ .size = 12, .muted = true })) catch {};
    }
    if (watch_ui.sparkline(a, t, w, null, 150, true, day)) |c| kids.append(a, c) catch {};
    const fig = watch_ui.figures_of(a, w);
    // The figures share the table's inner edges: the same padding left and right.
    const pad = watch_history.TABLE_PAD;
    kids.append(a, zigui.row(.{}, &.{
        zigui.col(.{ .width = pad, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            watch_ui.figures_row(a, t, fig, width - DETAIL_PAD * 2 - 2 * pad),
        }),
        zigui.col(.{ .width = pad, .shrink = 0 }, &.{}),
    })) catch {};
    // As many columns as the detail holds: all five, Per minute included, in a wide window; fewer
    // as it narrows, and the figures above still carry the rate.
    const fit = watch_history.fit_for(width - DETAIL_PAD * 2 - 2); // the box's 1 pt border each side
    var table: std.ArrayList(*Node) = .empty;
    table.append(a, watch_history.table_head(a, t, fit, w)) catch {};
    table.appendSlice(a, watch_history.rows(a, t, w, day, null, fit)) catch {};
    const boxed = zigui.col(.{ .radius = 6, .border = t.border, .clip = true }, table.items);
    kids.append(a, boxed) catch {};
    kids.append(a, zigui.row(.{ .gap = .{ .px = 8 } }, &.{
        zigui.button("Clear History", .{
            .variant = .outline,
            .size = .sm,
            .icon = .trash,
            .on_click = clearers[i],
        }),
        zigui.button("Stop Watching", .{
            .variant = .outline,
            .size = .sm,
            .icon = .eye_slash,
            .on_click = stoppers[i],
        }),
    })) catch {};
    return zigui.col(.{
        .pad = .{ .px = DETAIL_PAD },
        .gap = .{ .px = 14 },
        .name = "watch-modal-detail",
    }, kids.items);
}

fn Each(comptime act: fn (*App, usize) void) type {
    return struct {
        fn one(comptime i: usize) zigui.ClickFn {
            return zigui.on(App, struct {
                fn run(app: *App) void {
                    act(app, i);
                }
            }.run);
        }
        const all = blk: {
            var out: [watch_set.MAX_WATCHES]zigui.ClickFn = undefined;
            for (&out, 0..) |*o, i| o.* = one(i);
            break :blk out;
        };
    };
}

const choosers = Each(choose).all;
const clearers = Each(watch.ask_clear).all;
const stoppers = Each(watch.ask_stop).all;

const testing = std.testing;

test "the panel grows from the chip to its place, and back" {
    const chip = [4]f32{ 900, 80, 220, 26 };
    const target = target_rect(1440, 900);
    try testing.expectEqual(chip, rect_at(chip, target, 0));
    try testing.expectEqual(target, rect_at(chip, target, 1));
    const mid = rect_at(chip, target, 0.5);
    try testing.expect(mid[2] > chip[2]);
    try testing.expect(mid[2] < target[2]);
    try testing.expectEqual(@as(f32, 1240), target[2]);
    try testing.expectEqual(@as(f32, 100), target[0]); // centered
}

test "the full panel lays out the list and the chosen value inside its size" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    var pb: [24]u8 = undefined;
    var vb: [24]u8 = undefined;
    for (0..5) |i| {
        _ = s.add(std.fmt.bufPrint(&pb, "data.accounts[{d}].balance", .{i}) catch "p");
        for (0..4) |k| {
            const v = std.fmt.bufPrint(&vb, "{d}.50", .{1000 + i * 10 + k * 3}) catch "1";
            s.watches[i].record(watch_set.Entry.of(@intCast(k * 60_000), v));
        }
    }
    const tr = target_rect(1100, 800);
    var l = zigui.testing.Layout.init(testing.allocator, tr[2], tr[3]);
    defer l.deinit();
    l.begin(null);
    try l.layout(panel(l.fc.arena, l.fc.theme, s, 2, tr[2], tr[3], 0));
    var rows: usize = 0;
    var sparks: usize = 0;
    for (l.rects.items) |r| {
        if (std.mem.eql(u8, r.name, "watch-modal-row")) rows += 1;
        if (std.mem.eql(u8, r.name, "watch-spark")) sparks += 1;
        if (std.mem.eql(u8, r.name, "watch-badge")) try testing.expect(r.x + r.w <= tr[2]);
    }
    try testing.expectEqual(@as(usize, 5), rows);
    try testing.expectEqual(@as(usize, 6), sparks); // a line per row and the chosen one's chart
}

test "a list row's value and unit stay inside the narrowest row" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.unit.set("IDR");
    var e = watch_set.Entry.of(0, "139968742401.00");
    e.number = true;
    w.record(e);
    const inner: f32 = 150;
    const row_w = inner + 2 * ROW_PAD;
    var l = zigui.testing.Layout.init(testing.allocator, row_w, 200);
    defer l.deinit();
    l.begin(null);
    try l.layout(zigui.col(.{ .width = row_w }, &.{list_row(l.fc.arena, l.fc.theme, w, 0, false, 0, row_w)}));
    var unit_shown = false;
    for (l.rects.items) |r| {
        if (r.text.len == 0) continue;
        unit_shown = unit_shown or std.mem.eql(u8, r.text, "IDR");
        try testing.expect(r.x + r.w <= row_w - ROW_PAD + 0.5);
    }
    try testing.expect(unit_shown);
}
