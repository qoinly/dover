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
        list_view(f.arena, f.theme, s, app);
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
pub fn list_view(a: std.mem.Allocator, t: *const Theme, s: *const Set, app: ?*App) *Node {
    std.debug.assert(s.count > 0);
    var rows: std.ArrayList(*Node) = .empty;
    for (s.active(), 0..) |*w, i| rows.append(a, value_row(a, t, w, i, app)) catch {};
    const foot = if (s.persist) FOOTER else watch.UNSAVED;
    return zigui.col(.{ .gap = .{ .px = 8 }, .name = "watch-sheet-list" }, &.{
        list.list_section(.{ .first = true }, rows.items),
        zigui.col(.{ .pad = .{ .px = 20 } }, &.{
            zigui.text(foot, .{ .size = 13, .color = t.muted_foreground }),
        }),
        zigui.col(.{ .height = 12 }, &.{}),
    });
}

fn value_row(a: std.mem.Allocator, t: *const Theme, w: *const Watch, i: usize, app: ?*App) *Node {
    std.debug.assert(i < watch_set.MAX_WATCHES);
    const st: ?watch_set.Step = if (watch_set.summary(w)) |su| su.last else null;
    const none = zigui.text("No value yet", .{ .size = 15, .muted = true });
    const value = if (st) |x| watch_ui.value_text(a, x.entry, 19) else none;
    var right: std.ArrayList(*Node) = .empty;
    right.append(a, watch_ui.badge(a, t, st, 12)) catch {};
    if (watch_ui.sparkline(a, t, w, 64, 18, false)) |sp| right.append(a, sp) catch {};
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
    const su = watch_set.summary(w);
    var kids: std.ArrayList(*Node) = .empty;
    if (su) |x| {
        const shown_v = watch_text.shown_value(a, x.last.entry);
        const size = watch_ui.fit_size(shown_v.len, width - 40, 30);
        kids.append(a, pad(zigui.col(.{ .gap = .{ .px = 6 } }, &.{
            watch_ui.value_text(a, x.last.entry, size),
            zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
                watch_ui.badge(a, t, x.last, 13),
                zigui.text(first_line(a, w), .{ .size = 13, .color = t.muted_foreground }),
            }),
        }))) catch {};
    }
    if (watch_ui.sparkline(a, t, w, null, 120, true)) |c| {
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
        zigui.col(.{ .width = 16, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{n}),
        zigui.col(.{ .width = 16, .shrink = 0 }, &.{}),
    });
}

fn first_line(a: std.mem.Allocator, w: *const Watch) []const u8 {
    const lines = watch_text.detail_lines(a, w);
    return if (lines.len > 0) lines[0] else "";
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
        const size = watch_ui.fit_size(r.value.len, @max(room, 80), 15);
        rows.append(a, zigui.row(.{
            .cross = .center,
            .gap = .{ .px = 10 },
            .pad = .{ .px = 14 },
            .name = "watch-sheet-history",
        }, &.{
            zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{
                zigui.text(r.value, .{
                    .size = if (r.value_muted) 14 else size,
                    .color = if (r.value_muted) t.muted_foreground else t.foreground,
                    .font_family = if (r.value_muted) "" else MONO,
                }),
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
        zigui.row(.{ .grow = 1, .basis = 0 }, &.{list.button(.{
            .label = "Clear History",
            .style = .destructive,
            .fill = true,
            .on_click = zigui.on(App, ask_clear),
            .ctx = app,
        })}),
        zigui.row(.{ .grow = 1, .basis = 0 }, &.{list.button(.{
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
    _ = s.add("data.limit");
    s.watches[1].record(watch_set.Entry.none(0, .missing));
    var l = zigui.testing.Layout.init(testing.allocator, 393, 800);
    defer l.deinit();
    l.begin(null);
    try l.layout(list_view(l.fc.arena, l.fc.theme, s, null));
    var rows: usize = 0;
    for (l.rects.items) |r| {
        if (std.mem.eql(u8, r.name, "watch-sheet-row")) {
            rows += 1;
            try testing.expect(r.x + r.w <= 393);
        }
        if (std.mem.eql(u8, r.name, "watch-badge")) try testing.expect(r.x + r.w <= 393);
    }
    try testing.expectEqual(@as(usize, 2), rows);
}
