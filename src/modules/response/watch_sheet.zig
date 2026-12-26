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
const Set = watch_set.Set;
const Watch = watch_set.Watch;
const list = zigui.adaptive;
const MONO = watch_ui.MONO;

// The phone's watched values: the platform's sheet from the response's Watch chip. First the
// list (a row per value: its name, the value large, its change and line); a row pushes its
// detail inside the sheet: the value, a chart, three figures, the history and the actions.
// iOS: an inset grouped list with Done in the top bar; Android: a Material bottom sheet.

const is_ios = builtin.os.tag == .ios;
const is_touch = builtin.abi.isAndroid() or is_ios;
const FOOTER = "Recorded on each send, on this device only.";
const HISTORY_ROWS = 100; // the newest a phone lists; the rest stay kept

var shown = false;
var sheet: list.SheetState = .{};
var scroll: zigui.ScrollState = .{};
var detail: ?watch_set.Text(watch_set.PATH_MAX) = null;

pub fn is_open() bool {
    return shown;
}

pub fn open(app: *App) void {
    _ = app;
    sheet = .{};
    scroll = .{};
    detail = null;
    shown = true;
}

pub fn close(_: *App) void {
    if (shown) list.sheet_dismiss(&sheet);
}

// Back (Android's, or a swipe): from a value's detail to the list, else the sheet closes.
pub fn back(app: *App) void {
    if (detail != null) {
        detail = null;
        scroll = .{};
        return;
    }
    close(app);
}

fn back_to_list(app: *App) void {
    _ = app;
    detail = null;
    scroll = .{};
}

fn gone(_: ?*anyopaque) void {
    shown = false;
    detail = null;
}

fn show_detail(app: *App, i: usize) void {
    const s = watch.active(app) orelse return;
    if (i >= s.count) return;
    detail = s.watches[i].path;
    scroll = .{};
}

fn detail_index(app: *App) ?usize {
    const s = watch.active(app) orelse return null;
    const d = detail orelse return null;
    return s.find(d.slice());
}

fn ask_clear(app: *App) void {
    watch.ask_clear(app, detail_index(app) orelse return);
}

fn ask_stop(app: *App) void {
    watch.ask_stop(app, detail_index(app) orelse return);
}

// Whether the sheet is to be built: never on the desktop, which has its popover and panel.
pub fn wanted() bool {
    if (comptime !is_touch) return false;
    return shown;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!wanted()) return null;
    const s = watch.active(app) orelse {
        shown = false;
        return null;
    };
    if (s.count == 0 or s.off or s.hidden) {
        shown = false;
        return null;
    }
    // A value stopped from its own detail: back to the list.
    if (detail != null and detail_index(app) == null) detail = null;
    const width = list.sheet_width(f);
    const body = if (detail_index(app)) |i|
        detail_view(f, app, &s.watches[i], width)
    else
        list_view(f.arena, f.theme, s, app, watch_history.today(app), width);
    const room = list.sheet_room(f) - 64;
    const content = zigui.scroll(&scroll, .{}, body);
    content.style.max_height = .{ .px = @max(200, room) };
    return list.sheet(f, .{
        .state = &sheet,
        .content = zigui.col(.{}, &.{ top_bar(f, app, s), content }),
        .on_dismiss = gone,
        .ctx = app,
    });
}

// "Watched values" and Done; in a detail, Back to the list ("‹ Watched" on iOS, an arrow on
// Android) and the value's name.
fn top_bar(f: *Frame, app: *App, s: *const Set) *Node {
    const t = f.theme;
    const i = detail_index(app);
    const name = if (i) |x| watch_text.short_path(s.watches[x].path.slice()) else "Watched values";
    const title = zigui.text(name, .{ .size = 17, .weight = .semi_bold, .color = t.foreground });
    var kids: std.ArrayList(*Node) = .empty;
    if (i != null) {
        if (comptime is_ios) {
            kids.append(f.arena, list.button(.{
                .label = "\u{2039} Watched",
                .style = .plain,
                .on_click = zigui.on(App, back_to_list),
                .ctx = app,
            })) catch {};
        } else {
            kids.append(f.arena, zigui.button("", .{
                .variant = .ghost,
                .size = .icon,
                .icon = .arrow_left,
                .a11y_label = "Back",
                .on_click = zigui.on(App, back_to_list),
            })) catch {};
        }
    }
    const centered = is_ios and i != null; // iOS centers a pushed page's title
    kids.append(f.arena, zigui.row(.{
        .grow = 1,
        .min_width = 0,
        .justify = if (centered) .center else .flex_start,
    }, &.{title})) catch {};
    if (comptime is_ios) kids.append(f.arena, list.button(.{
        .label = "Done",
        .style = .plain,
        .on_click = zigui.on(App, close),
        .ctx = app,
    })) catch {};
    return zigui.row(.{
        .height = 56,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 16 },
        .shrink = 0,
    }, kids.items);
}

// The list: one native row per value, and the footer.
pub fn list_view(
    a: std.mem.Allocator,
    t: *const Theme,
    s: *const Set,
    app: ?*App,
    day: i64,
    width: f32,
) *Node {
    std.debug.assert(s.count > 0);
    var rows: std.ArrayList(*Node) = .empty;
    for (s.active(), 0..) |*w, i| rows.append(a, value_row(a, t, w, i, app, day, width)) catch {};
    const foot = if (s.persist) FOOTER else watch.UNSAVED;
    return zigui.col(.{ .gap = .{ .px = 8 }, .name = "watch-sheet-list" }, &.{
        list.list_section(.{ .first = true }, rows.items),
        zigui.col(.{ .pad = .{ .px = 20 } }, &.{
            zigui.text(foot, .{ .size = 13, .color = t.muted_foreground }),
        }),
        zigui.col(.{ .height = 12 }, &.{}),
    });
}

fn value_row(
    a: std.mem.Allocator,
    t: *const Theme,
    w: *const Watch,
    i: usize,
    app: ?*App,
    day: i64,
    width: f32,
) *Node {
    std.debug.assert(i < watch_set.MAX_WATCHES);
    const st: ?watch_set.Step = if (watch_set.summary(w)) |su| su.last else null;
    const none = zigui.text("No value yet", .{ .size = 15, .muted = true });
    var value = none;
    if (st) |x| {
        // The row less its padding and the badge and line on the right: the value and its unit
        // are sized to fit it, never cut.
        const unit = watch_ui.unit_for(w, x);
        const badge_w = @as(f32, @floatFromInt(watch_text.mark_of(a, x).text.len)) * 7.5 + 40;
        const room = width - 2 * SIDE - 28 - 10 - @max(ROW_RIGHT, badge_w);
        const v = watch_text.shown_value(a, x.entry);
        const size = watch_ui.fit_with_unit(v.len, unit, @max(room, 40), 19);
        value = watch_ui.value_with_unit(a, x.entry, size, unit);
    }
    var right: std.ArrayList(*Node) = .empty;
    right.append(a, watch_ui.badge(a, t, st, 12)) catch {};
    if (watch_ui.sparkline(a, t, w, ROW_RIGHT, 18, false, day)) |sp| right.append(a, sp) catch {};
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 10 },
        .pad = .{ .px = 14 },
        .on_click = if (app != null) detail_openers[i] else null,
        .click_ctx = app,
        .name = "watch-sheet-row",
    }, &.{
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 3 } }, &.{
            zigui.text(watch_text.short_path(w.path.slice()), .{
                .size = 15,
                .color = t.foreground,
                .truncate = true,
            }),
            zigui.row(.{ .min_width = 0 }, &.{value}),
        }),
        zigui.col(.{ .shrink = 0, .cross = .flex_end, .gap = .{ .px = 6 } }, right.items),
    });
}

// One value: big, its change, a chart, three figures, the history, and the actions.
fn detail_view(f: *Frame, app: *App, w: *const Watch, width: f32) *Node {
    const a = f.arena;
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    if (head(a, t, w, width, watch_ui.frame_measure(f))) |h| kids.append(a, h) catch {};
    if (watch_ui.sparkline(a, t, w, null, 120, true, watch_history.today(app))) |c| {
        kids.append(a, pad(zigui.col(.{
            .bg = list.raised_surface(),
            .radius = 12,
            .pad = .{ .px = 8 },
        }, &.{c}))) catch {};
    }
    const fig = watch_ui.figures_of(a, w);
    kids.append(a, pad(zigui.col(.{
        .bg = list.raised_surface(),
        .radius = 12,
        .pad = .{ .px = 12 },
    }, &.{watch_ui.figures_row(a, t, fig, width - 32 - 24)}))) catch {};
    if (w.count > 0) kids.append(a, history(a, t, w, watch_history.today(app), width)) catch {};
    kids.append(a, actions(a, t, app)) catch {};
    kids.append(a, zigui.col(.{ .height = 16 }, &.{})) catch {};
    return zigui.col(.{ .gap = .{ .px = 12 }, .name = "watch-sheet-detail" }, kids.items);
}

// The sheet's side margins only: the column's gap is the space between blocks.
fn pad(n: *Node) *Node {
    return zigui.row(.{}, &.{
        zigui.col(.{ .width = SIDE, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{n}),
        zigui.col(.{ .width = SIDE, .shrink = 0 }, &.{}),
    });
}

const SIDE: f32 = 16; // the detail's margin on each side
const ROW_RIGHT: f32 = 64; // a list row's line, as wide as its badge at the most

// The value big, measured and sized to fit between the margins (never cut), and under it the
// change and one line of when, cut short before it wraps.
pub fn head(
    a: std.mem.Allocator,
    t: *const Theme,
    w: *const Watch,
    width: f32,
    m: watch_ui.Measure,
) ?*Node {
    const su = watch_set.summary(w) orelse return null;
    const room = @max(40, width - 2 * SIDE);
    const shown_v = watch_text.shown_value(a, su.last.entry);
    const unit = watch_ui.unit_for(w, su.last);
    const size = watch_ui.fit_measured(m, shown_v, @max(1, room - watch_ui.unit_room(unit)), 30);
    return pad(zigui.col(.{ .gap = .{ .px = 6 }, .name = "watch-sheet-head" }, &.{
        zigui.row(.{ .name = "watch-sheet-value" }, &.{
            watch_ui.value_with_unit(a, su.last.entry, size, unit),
        }),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
            watch_ui.badge(a, t, su.last, 13),
            zigui.row(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(watch_text.caption(a, w), .{
                .size = 13,
                .color = t.muted_foreground,
                .truncate = true,
            })}),
        }),
    }));
}

// The sends newest first as native rows: when, the value (sized to fit), and the change.
fn history(a: std.mem.Allocator, t: *const Theme, w: *const Watch, day: i64, width: f32) *Node {
    var rows: std.ArrayList(*Node) = .empty;
    var i: usize = w.count;
    const stop = w.count -| HISTORY_ROWS;
    while (i > stop) {
        i -= 1;
        const r = watch_history.row_of(a, t, w, i, day);
        const st = watch_set.step(w, i);
        // The value on its own line over when it was sent, the change beside them: the value
        // gets the row's width less the badge, and is sized to fit it, never cut.
        const badge_w = @as(f32, @floatFromInt(watch_text.mark_of(a, st).text.len)) * 7.5 + 40;
        const room = width - 32 - 28 - 10 - badge_w;
        const unit = watch_ui.unit_for(w, st);
        const size = watch_ui.fit_with_unit(r.value.len, unit, @max(room, 80), 15);
        const value = if (r.value_muted) zigui.text(r.value, .{
            .size = 14,
            .color = t.muted_foreground,
        }) else watch_ui.value_with_unit(a, st.entry, size, unit);
        rows.append(a, zigui.row(.{
            .cross = .center,
            .gap = .{ .px = 10 },
            .pad = .{ .px = 14 },
            .name = "watch-sheet-history",
        }, &.{
            zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{
                value,
                zigui.text(r.sent, .{ .size = 12, .color = t.muted_foreground }),
            }),
            watch_ui.badge(a, t, if (st.first) null else st, 11),
        })) catch {};
    }
    // first: the detail's own gap spaces it, the same as every block above.
    return list.list_section(.{ .header = "History", .first = true }, rows.items);
}

fn actions(a: std.mem.Allocator, t: *const Theme, app: *App) *Node {
    if (comptime is_ios) {
        return list.list_section(.{ .first = true }, &.{
            destructive_row(a, t, "Clear History", zigui.on(App, ask_clear), app),
            destructive_row(a, t, "Stop Watching", zigui.on(App, ask_stop), app),
        });
    }
    return zigui.row(.{ .gap = .{ .px = 12 }, .pad = .{ .px = 16 } }, &.{
        zigui.row(.{ .grow = 1, .basis = 0, .justify = .center }, &.{list.button(.{
            .label = "Clear History",
            .style = .destructive,
            .fill = true,
            .on_click = zigui.on(App, ask_clear),
            .ctx = app,
        })}),
        zigui.row(.{ .grow = 1, .basis = 0, .justify = .center }, &.{list.button(.{
            .label = "Stop Watching",
            .style = .destructive,
            .fill = true,
            .on_click = zigui.on(App, ask_stop),
            .ctx = app,
        })}),
    });
}

// An iOS destructive row: its label centered in red, the row the button.
fn destructive_row(
    a: std.mem.Allocator,
    t: *const Theme,
    label: []const u8,
    click: zigui.ClickFn,
    app: *App,
) *Node {
    _ = a;
    return zigui.row(.{
        .height = 44,
        .justify = .center,
        .cross = .center,
        .on_click = click,
        .click_ctx = app,
    }, &.{zigui.text(label, .{ .size = 17, .color = t.destructive })});
}

fn opener(comptime i: usize) zigui.ClickFn {
    return zigui.on(App, struct {
        fn run(app: *App) void {
            show_detail(app, i);
        }
    }.run);
}

const detail_openers = blk: {
    var out: [watch_set.MAX_WATCHES]zigui.ClickFn = undefined;
    for (&out, 0..) |*o, i| o.* = opener(i);
    break :blk out;
};

const testing = std.testing;

// A test's stand-in for the frame's metrics: the layout test's own advance, so the two agree.
fn approx(_: ?*const anyopaque, s: []const u8, size: f32) f32 {
    return @as(f32, @floatFromInt(s.len)) * size * 0.55;
}

test "the big value stays inside the margins at every phone width" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    var e = watch_set.Entry.of(0, "139972592401.50");
    e.number = true;
    w.record(e);
    w.record(watch_set.Entry.of(4_000, "139972592401.51"));
    const m: watch_ui.Measure = .{ .ctx = null, .width = approx };
    for ([_]f32{ 360, 393, 430 }) |width| {
        var l = zigui.testing.Layout.init(testing.allocator, width, 200);
        defer l.deinit();
        l.begin(null);
        try l.layout(head(l.fc.arena, l.fc.theme, w, width, m).?);
        const v = try l.get("watch-sheet-value");
        for (l.rects.items) |r| {
            if (r.depth <= v.depth or r.text.len == 0) continue;
            try testing.expect(r.x >= SIDE - 0.5);
            try testing.expect(r.x + r.w <= width - SIDE + 0.5);
        }
        const head_r = try l.get("watch-sheet-head");
        try testing.expect(head_r.h < 80); // the caption is one line
    }
}

test "the phone caption leaves the rate to the figures" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.record(watch_set.Entry.of(0, "10.00"));
    w.record(watch_set.Entry.of(4_000, "12.00"));
    const words = watch_text.caption(arena.allocator(), w);
    try testing.expectEqualStrings("4s after the last send", words);
}

test "the desktop never builds the sheet, even asked to open it" {
    if (comptime is_touch) return error.SkipZigTest;
    const app: *App = undefined;
    open(app);
    defer shown = false;
    try testing.expect(!wanted());
}

test "the sheet's list has a row per value, each inside the sheet's width" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    s.persist = true;
    _ = s.add("data.accountInfos[0].amount.value");
    s.watches[0].record(watch_set.Entry.of(0, "139972517401.50"));
    s.watches[0].record(watch_set.Entry.of(31_000, "139972737401.50"));
    s.watches[0].unit.set("IDR");
    _ = s.add("data.limit");
    s.watches[1].record(watch_set.Entry.none(0, .missing));
    var l = zigui.testing.Layout.init(testing.allocator, 393, 800);
    defer l.deinit();
    l.begin(null);
    try l.layout(list_view(l.fc.arena, l.fc.theme, s, null, 0, 393));
    var rows: usize = 0;
    for (l.rects.items) |r| {
        if (std.mem.eql(u8, r.name, "watch-sheet-row")) {
            rows += 1;
            try testing.expect(r.x + r.w <= 393);
        }
        if (std.mem.eql(u8, r.name, "watch-badge")) try testing.expect(r.x + r.w <= 393);
        if (r.text.len > 0) try testing.expect(r.x + r.w <= 393);
    }
    try testing.expectEqual(@as(usize, 2), rows);
    var unit_shown = false;
    for (l.rects.items) |r| unit_shown = unit_shown or std.mem.eql(u8, r.text, "IDR");
    try testing.expect(unit_shown);
}

test "the phone History rows carry the unit after each value; the header stays History" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.unit.set("IDR");
    var e = watch_set.Entry.of(0, "139968742401.00");
    e.number = true;
    w.record(e);
    w.record(watch_set.Entry.none(30_000, .missing));
    e.at_ms = 60_000;
    w.record(e);
    const width: f32 = 360;
    var l = zigui.testing.Layout.init(testing.allocator, width, 600);
    defer l.deinit();
    l.begin(null);
    try l.layout(history(l.fc.arena, l.fc.theme, w, 0, width));
    var units: usize = 0;
    var header = false;
    for (l.rects.items) |r| {
        if (std.mem.eql(u8, r.text, "IDR")) units += 1;
        if (std.mem.eql(u8, r.text, "History")) header = true;
        if (r.text.len > 0) try testing.expect(r.x + r.w <= width + 0.5);
    }
    try testing.expectEqual(@as(usize, 2), units); // the two values, not the send without one
    try testing.expect(header);
}
