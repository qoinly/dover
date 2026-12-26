const std = @import("std");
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
const watch_modal = @import("watch_modal.zig");
const Set = watch_set.Set;
const Watch = watch_set.Watch;
const MONO = watch_ui.MONO;

// The desktop's watched values: a popover under the response bar's Watch chip, a row per value
// (its path, value, change and line). A row, or Expand, grows it into the full panel on that
// value (watch_modal.zig).

pub const WIDTH: f32 = 460;
const ROW_H: f32 = 62; // a row, fixed so the scrolled list ends on a row
const ROWS_SHOWN: f32 = 6; // past these the list scrolls
const SPARK_W: f32 = 72;

// The chip in the bar, which the popover hangs from.
pub var chip_rect: [4]f32 = .{ 0, 0, 0, 0 };

var scroll: zigui.ScrollState = .{};

pub fn reset() void {
    scroll = .{};
}

fn expand(app: *App) void {
    watch_modal.open(app, 0);
}

fn open_row(app: *App, i: usize) void {
    watch_modal.open(app, i);
}

fn hide(app: *App) void {
    app.close_menu();
    watch.hide(app);
}

fn absorb(_: ?*anyopaque) void {}

pub fn view(f: *Frame, app: *App) ?*Node {
    const s = watch.active(app) orelse return null;
    if (s.count == 0) return null;
    const r = chip_rect;
    const top = r[1] + r[3] + 6;
    const left = std.math.clamp(r[0] + r[2] - WIDTH, 8, @max(8, f.size.width - WIDTH - 8));
    const room = @max(160, f.size.height - top - 16);
    const c = card(f.arena, f.theme, s, room, watch_history.today(app));
    // A click on the backdrop closes it, as a menu's does.
    return zigui.col(.{ .grow = 1, .on_click = zigui.on(App, App.close_menu) }, &.{
        zigui.col(.{ .height = top, .shrink = 0 }, &.{}),
        zigui.row(.{}, &.{ zigui.col(.{ .width = left, .shrink = 0 }, &.{}), c }),
    });
}

// The popover's card, `room` tall at most. Builders take the arena and theme so a layout test
// can draw them.
pub fn card(a: std.mem.Allocator, t: *const Theme, s: *const Set, room: f32, day: i64) *Node {
    std.debug.assert(s.count > 0);
    var rows: std.ArrayList(*Node) = .empty;
    for (s.active(), 0..) |*w, i| {
        if (i > 0) rows.append(a, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
        rows.append(a, value_row(a, t, w, i, day)) catch {};
    }
    const list = zigui.scroll(&scroll, .{ .bar = .auto }, zigui.col(.{}, rows.items));
    list.style.max_height = .{ .px = list_height(s.count, room - 60) };
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(a, header(a, t, s)) catch {};
    kids.append(a, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
    kids.append(a, list) catch {};
    if (!s.persist) kids.append(a, zigui.col(.{ .pad = .{ .px = 12 } }, &.{
        zigui.text(watch.UNSAVED, .{ .size = 12, .muted = true }),
    })) catch {};
    return zigui.col(.{
        .width = WIDTH,
        .bg = t.popover,
        .radius = 10,
        .border = t.border,
        .backdrop_mask = true,
        .on_click = absorb,
        .name = "watch-pop",
    }, kids.items);
}

// The list's height: every row, or as many whole rows as `room` holds (it scrolls for the rest),
// so the last one shown is never cut through.
pub fn list_height(rows: usize, room: f32) f32 {
    std.debug.assert(rows > 0);
    const row = ROW_H + 1; // a row and the rule under it
    const shown_max = @min(ROWS_SHOWN, @max(1, @floor((room + 1) / row)));
    const shown = @min(@as(f32, @floatFromInt(rows)), shown_max);
    return shown * row - 1;
}

fn header(a: std.mem.Allocator, t: *const Theme, s: *const Set) *Node {
    _ = a;
    std.debug.assert(s.count > 0);
    return zigui.row(.{
        .height = 44,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 12 },
    }, &.{
        zigui.text("Watched values", .{ .size = 13, .weight = .semi_bold, .color = t.foreground }),
        zigui.spacer(),
        zigui.button("Hide", .{
            .variant = .ghost,
            .size = .sm,
            .icon = .eye_slash,
            .on_click = zigui.on(App, hide),
        }),
        zigui.button("", .{
            .variant = .ghost,
            .size = .icon_sm,
            .icon = .layout_grid,
            .a11y_label = "Expand",
            .on_click = zigui.on(App, expand),
        }),
        zigui.text("Watch", .{ .size = 12, .muted = true }),
        zigui.toggle(!s.off, "", .{
            .a11y_label = "Watch values for this request",
            .on_change = zigui.on(App, watch.toggle_request),
        }),
    });
}

fn value_row(a: std.mem.Allocator, t: *const Theme, w: *const Watch, i: usize, day: i64) *Node {
    std.debug.assert(i < watch_set.MAX_WATCHES);
    const su = watch_set.summary(w);
    const st: ?watch_set.Step = if (su) |x| x.last else null;
    var value_kids: std.ArrayList(*Node) = .empty;
    if (st) |x| {
        value_kids.append(a, watch_ui.value_with_unit(a, x.entry, 15, watch_ui.unit_for(w, x))) catch {};
    } else {
        const none = zigui.text("Not in a response yet", .{ .size = 12, .muted = true });
        value_kids.append(a, none) catch {};
    }
    const path = if (w.path.n == 0) "body" else w.path.slice();
    var right: std.ArrayList(*Node) = .empty;
    right.append(a, watch_ui.badge(a, t, st, 12)) catch {};
    if (watch_ui.sparkline(a, t, w, SPARK_W, 24, false, day)) |sp| right.append(a, sp) catch {};
    const head = zigui.row(.{ .cross = .center, .gap = .{ .px = 10 } }, &.{
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 3 } }, &.{
            zigui.text(path, .{
                .size = 11,
                .muted = true,
                .font_family = MONO,
                .truncate = true,
            }),
            zigui.row(.{ .cross = .center, .gap = .{ .px = 6 } }, value_kids.items),
        }),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 10 }, .shrink = 0 }, right.items),
    });
    return zigui.col(.{
        .height = ROW_H,
        .justify = .center,
        .pad = .{ .px = 12 },
        .hover_bg = zigui.mix(t.popover, t.muted, 0.35),
        .on_click = row_openers[i],
        .name = "watch-pop-row",
    }, &.{head});
}

fn Openers(comptime act: fn (*App, usize) void) type {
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

const row_openers = Openers(open_row).all;

const testing = std.testing;

fn five(s: *Set) void {
    s.reset("ws", "r1");
    s.persist = true;
    var pb: [24]u8 = undefined;
    var vb: [24]u8 = undefined;
    for (0..5) |i| {
        _ = s.add(std.fmt.bufPrint(&pb, "data.accounts[{d}].balance", .{i}) catch "p");
        for (0..4) |k| {
            const v = std.fmt.bufPrint(&vb, "{d}.50", .{1000 + i * 10 + k * 3}) catch "1";
            s.watches[i].record(watch_set.Entry.of(@intCast(k * 60_000), v));
        }
    }
}

test "the list ends on a whole row" {
    try testing.expectEqual(@as(f32, 3 * 63 - 1), list_height(3, 900));
    try testing.expectEqual(@as(f32, 6 * 63 - 1), list_height(8, 900)); // six, then it scrolls
    try testing.expectEqual(@as(f32, 4 * 63 - 1), list_height(8, 4 * 63 + 30)); // no part row
    try testing.expectEqual(@as(f32, 62), list_height(8, 10)); // one, at the least
}

test "the popover has a row and a line for each of five balances, inside its width" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    five(s);
    reset();
    var l = zigui.testing.Layout.init(testing.allocator, 1200, 900);
    defer l.deinit();
    l.begin(null);
    try l.layout(card(l.fc.arena, l.fc.theme, s, 800, 0));
    const c = try l.get("watch-pop");
    var rows: usize = 0;
    var sparks: usize = 0;
    for (l.rects.items) |r| {
        if (std.mem.eql(u8, r.name, "watch-pop-row")) rows += 1;
        if (std.mem.eql(u8, r.name, "watch-spark")) sparks += 1;
        if (std.mem.eql(u8, r.name, "watch-badge")) try testing.expect(r.x + r.w <= c.x + c.w);
    }
    try testing.expectEqual(@as(usize, 5), rows);
    try testing.expectEqual(@as(usize, 5), sparks);
}

test "a row is read with its value's unit: name, value and unit, change" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    _ = s.add("temperature");
    s.watches[0].unit.set("\u{b0}C");
    var e = watch_set.Entry.of(0, "23.3");
    e.number = true;
    s.watches[0].record(e);
    e = watch_set.Entry.of(60_000, "22.9");
    e.number = true;
    s.watches[0].record(e);
    reset();
    var l = zigui.testing.Layout.init(testing.allocator, 1200, 900);
    defer l.deinit();
    l.begin(null);
    try l.layout(card(l.fc.arena, l.fc.theme, s, 800, 0));
    _ = try l.collect_semantics();
    const snap = l.semantics_state.snapshot().?;
    var found = false;
    for (snap.elements[0..snap.count]) |el| {
        const said = snap.string(el.label);
        if (std.mem.indexOf(u8, said, "temperature, 22.9 \u{b0}C, -0.4") != null) found = true;
    }
    try testing.expect(found);
}
