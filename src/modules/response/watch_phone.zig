const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Theme = zigui.Theme;
const App = @import("../../app.zig").App;
const watch = @import("watch.zig");
const watch_set = @import("watch_set.zig");
const watch_text = @import("watch_text.zig");
const watch_history = @import("watch_history.zig");
const Set = watch_set.Set;
const Watch = watch_set.Watch;
const list = zigui.adaptive;

// The watched values on a phone, in the platform's own list: iOS's inset grouped rows,
// Android's Material list. Collapsed it is one row naming the first value and how it moved;
// expanded, a "Watched values" section with a row per value, each opening its history.

pub fn view(f: *Frame, app: *App, s: *const Set) *Node {
    std.debug.assert(s.count > 0);
    if (!s.cards) return collapsed(f, app, s);
    var rows: std.ArrayList(*Node) = .empty;
    for (s.active(), 0..) |*w, i| rows.append(f.arena, value_row(f, app, w, i)) catch {};
    rows.append(f.arena, list.list_tile(.{
        .title = "Show Less",
        .icon = .chevron_up,
        .on_click = zigui.on(App, watch.toggle_cards),
        .ctx = app,
    })) catch {};
    const section = list.list_section(.{ .header = "Watched values", .first = true }, rows.items);
    if (s.persist) return zigui.col(.{ .shrink = 0, .name = "watch-list" }, &.{section});
    return zigui.col(.{ .shrink = 0, .name = "watch-list" }, &.{
        section,
        zigui.col(.{ .pad = .{ .px = 20 } }, &.{
            zigui.text(watch.UNSAVED, .{ .size = 13, .muted = true }),
        }),
    });
}

// One row: "Watching 3 · amount.value" and the first value's change; a tap opens the list.
fn collapsed(f: *Frame, app: *App, s: *const Set) *Node {
    const w = &s.watches[0];
    const st: ?watch_set.Step = if (watch_set.summary(w)) |su| su.last else null;
    const short = watch_text.short_path(w.path.slice());
    const words = "Watching {d} \u{00b7} {s}";
    const title = std.fmt.allocPrint(f.arena, words, .{ s.count, short }) catch "Watching";
    return zigui.col(.{ .shrink = 0, .name = "watch-list" }, &.{
        list.list_section(.{ .first = true }, &.{list.list_tile(.{
            .title = title,
            .value = change_words(f, st),
            .navigates = true,
            .on_click = zigui.on(App, watch.toggle_cards),
            .ctx = app,
        })}),
    });
}

fn value_row(f: *Frame, app: *App, w: *const Watch, i: usize) *Node {
    std.debug.assert(i < watch_set.MAX_WATCHES);
    const st: ?watch_set.Step = if (watch_set.summary(w)) |su| su.last else null;
    const value = if (st) |x| watch_text.shown_value(f.arena, x.entry) else "No value yet";
    return list.list_tile(.{
        .title = watch_text.short_path(w.path.slice()),
        .subtitle = value,
        .value = change_words(f, st),
        .navigates = true,
        .on_click = openers[i],
        .ctx = app,
    });
}

// The change as the row's value, the platform's own detail text: signed when it is a number
// ("-500,000.00"), else a word ("same", "changed").
fn change_words(f: *Frame, st: ?watch_set.Step) []const u8 {
    const s = st orelse return "";
    if (s.change) |c| if (c.sign() != 0) return watch_text.signed(f.arena, c);
    return watch_text.mark_of(f.arena, st).text;
}

fn opener(comptime i: usize) zigui.ClickFn {
    return zigui.on(App, struct {
        fn open(app: *App) void {
            watch_history.open(app, i);
        }
    }.open);
}

const openers = blk: {
    var out: [watch_set.MAX_WATCHES]zigui.ClickFn = undefined;
    for (&out, 0..) |*o, i| o.* = opener(i);
    break :blk out;
};
