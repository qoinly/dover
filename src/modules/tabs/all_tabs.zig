const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const field_focus = @import("../../core/widget/field_focus.zig");
const tabs = @import("tabs.zig");

// The all-tabs overflow popover: a capped, scrollable list of every open tab over a pinned
// "Close All" footer. Built on a transparent full-body backdrop because the menu kit can't
// pin a footer and zigui has no anchored popover.

const CARD_W: f32 = 300;
const ROW_H: f32 = 30;
const LIST_CAP: f32 = 360; // ~12 rows before it scrolls
const STRIP_H: f32 = 36; // tab_strip BAR_H
const LEAD_W: f32 = 42; // method/icon column

const Row = struct { app: *App, index: usize };

// Like the command palette's, the query is app-owned (not a native text_input) so an
// overlay field can't swallow keys; view() feeds it.
pub const State = struct {
    scroll: zigui.ScrollState = .{},
    query: [64]u8 = undefined,
    query_len: usize = 0,

    pub fn slice(self: *const State) []const u8 {
        return self.query[0..self.query_len];
    }
    pub fn reset(self: *State) void {
        self.query_len = 0;
        self.scroll = .{};
    }
    fn push(self: *State, ch: u21) void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(ch, &buf) catch return;
        if (self.query_len + n > self.query.len) return;
        @memcpy(self.query[self.query_len..][0..n], buf[0..n]);
        self.query_len += n;
    }
    fn pop(self: *State) void {
        if (self.query_len == 0) return;
        var i = self.query_len - 1;
        while (i > 0 and (self.query[i] & 0xC0) == 0x80) i -= 1;
        self.query_len = i;
    }
};

pub fn view(f: *Frame, app: *App) ?*Node {
    handle_keys(app);
    if (!app.menu_open()) return null; // Esc may have closed it this frame
    const list = tabs.resolve_all(f, app); // fresh against the current tree
    if (list.len == 0) return null;
    const t = f.theme;
    const q = app.all_tabs.slice();

    var rows: std.ArrayList(*Node) = .empty;
    var matched: usize = 0;
    for (list, 0..) |tb, i| {
        if (!matches(tb, q)) continue;
        rows.append(f.arena, row(f, app, tb, i)) catch {};
        matched += 1;
    }
    if (matched == 0) rows.append(f.arena, no_match()) catch {};
    const shown: f32 = @floatFromInt(@max(matched, 1));
    const list_h = @min(shown * ROW_H + 8, LIST_CAP);
    const scroll_area = zigui.col(.{ .height = list_h }, &.{
        zigui.scroll(&app.all_tabs.scroll, .{ .grow = 1, .bar = .auto }, zigui.col(.{ .pad = .{ .px = 4 }, .gap = .{ .px = 1 } }, rows.toOwnedSlice(f.arena) catch &.{})),
    });

    const card = zigui.col(.{ .width = CARD_W, .bg = t.popover, .radius = 10, .border = t.border, .backdrop_mask = true, .on_click = absorb }, &.{
        search_row(f, app),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        scroll_area,
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        footer(f, list.len),
    });

    // A click on the backdrop dismisses; the card sits top-right, just under the strip.
    return zigui.col(.{ .grow = 1, .on_click = zigui.on(App, dismiss) }, &.{
        // The overlay lays out in window coords, so clear the titlebar + tab strip.
        zigui.col(.{ .height = f.body.origin.y + STRIP_H + 2 }, &.{}),
        zigui.row(.{}, &.{
            zigui.col(.{ .grow = 1 }, &.{}),
            card,
            zigui.col(.{ .width = 6 }, &.{}),
        }),
    });
}

fn row(f: *Frame, app: *App, tb: model.Tab, i: usize) *Node {
    const t = f.theme;
    const active = i == app.active_tab;
    const c = f.arena.create(Row) catch unreachable;
    c.* = .{ .app = app, .index = i };
    const lead = switch (tb.kind) {
        .request => zigui.col(.{ .width = LEAD_W }, &.{
            zigui.text(tb.method.label(), .{ .size = 10, .weight = .bold, .color = color_maps.method_color(tb.method, t) }),
        }),
        .variables => zigui.col(.{ .width = LEAD_W }, &.{
            zigui.icon(.copy, .{ .size = 14, .color = t.muted_foreground }),
        }),
        .addon => zigui.col(.{ .width = LEAD_W }, &.{
            zigui.icon(.git_branch, .{ .size = 14, .color = t.muted_foreground }),
        }),
        .runner => zigui.col(.{ .width = LEAD_W }, &.{
            zigui.icon(.square_terminal, .{ .size = 14, .color = t.muted_foreground }),
        }),
    };
    return zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 6 },
        .radius = 6,
        .bg = if (active) t.accent else null,
        .hover_bg = if (active) null else zigui.mix(t.popover, t.accent, 0.5),
        .on_click = activate,
        .click_ctx = c,
    }, &.{
        lead,
        zigui.col(.{ .grow = 1 }, &.{
            zigui.text(tb.title, .{ .size = 13, .truncate = true, .color = if (active) t.accent_foreground else t.foreground }),
        }),
        dirty_dot(t, tb.dirty),
        close_x(f, tb.title, c),
    });
}

// A small primary-colored "unsaved" dot, in a fixed slot so the row layout doesn't
// shift when it toggles. Empty slot when the tab is clean.
fn dirty_dot(t: *const zigui.Theme, dirty: bool) *Node {
    return zigui.col(.{ .width = 10, .cross = .center, .justify = .center }, if (dirty) &.{
        zigui.col(.{ .width = 6, .height = 6, .radius = 3, .bg = t.primary }, &.{}),
    } else &.{});
}

fn close_x(f: *Frame, title: []const u8, c: *Row) *Node {
    const t = f.theme;
    return zigui.col(.{
        .width = 18,
        .height = 18,
        .radius = 4,
        .cross = .center,
        .justify = .center,
        .hover_bg = zigui.mix(t.popover, t.muted, 0.6),
        .on_click = close_one,
        .click_ctx = c,
        .semantics = &.{ .label = std.fmt.allocPrint(f.arena, "Close {s}", .{title}) catch "Close tab" },
    }, &.{
        zigui.icon(.close, .{ .size = 12, .color = t.muted_foreground }),
    });
}

// Typing filters, Esc closes. Cmd combos are left for the app shortcuts (Cmd+T and so on).
fn handle_keys(app: *App) void {
    for (zigui.key_presses()) |ev| {
        switch (ev.code) {
            .escape => return dismiss(app),
            .backspace => app.all_tabs.pop(),
            .char => if (!ev.mods.cmd) app.all_tabs.push(ev.ch),
            else => {},
        }
    }
}

// Case-insensitive substring over the tab title and its method label (so "po" finds
// "List Posts" and "GET" filters by method). An empty query matches everything.
fn matches(tb: model.Tab, q: []const u8) bool {
    if (q.len == 0) return true;
    return sub(tb.title, q) or (tb.kind == .request and sub(tb.method.label(), q));
}

fn sub(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn search_row(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const q = app.all_tabs.slice();
    const caret = zigui.col(.{ .width = 2, .height = 15, .bg = t.foreground }, &.{});
    const content = if (q.len == 0)
        zigui.text("Search tabs", .{ .size = 13, .muted = true })
    else
        zigui.row(.{ .cross = .center, .gap = .{ .px = 1 } }, &.{ zigui.text(q, .{ .size = 13 }), caret });
    return zigui.row(.{ .height = 40, .cross = .center, .pad = .{ .px = 10 }, .gap = .{ .px = 8 } }, &.{
        zigui.icon(.search, .{ .size = 14, .color = t.muted_foreground }),
        content,
    });
}

fn no_match() *Node {
    return zigui.col(.{ .height = 56, .cross = .center, .justify = .center }, &.{
        zigui.text("No matching tabs", .{ .size = 13, .muted = true }),
    });
}

fn footer(f: *Frame, n: usize) *Node {
    const count = std.fmt.allocPrint(f.arena, "{d} tab{s}", .{ n, if (n == 1) "" else "s" }) catch "";
    return zigui.row(.{ .height = 44, .cross = .center, .justify = .space_between, .pad = .{ .px = 10 } }, &.{
        zigui.text(count, .{ .size = 12, .muted = true }),
        zigui.button("Close All", .{ .variant = .ghost, .size = .sm, .icon = .trash, .on_click = zigui.on(App, close_all) }),
    });
}

// Clicking the card must not fall through to the backdrop's dismiss.
fn absorb(_: ?*anyopaque) void {}

// Without choosing anything (Escape, a press outside).
fn dismiss(app: *App) void {
    app.close_menu();
    field_focus.give_back(app);
}

fn activate(ctx: ?*anyopaque) void {
    const c: *Row = @ptrCast(@alignCast(ctx.?));
    if (c.index < c.app.open_count) c.app.active_tab = c.index;
    c.app.close_menu();
}

fn close_one(ctx: ?*anyopaque) void {
    const c: *Row = @ptrCast(@alignCast(ctx.?));
    tabs.close(c.app, c.index); // keep the popover open; it rebuilds next frame
}

fn close_all(app: *App) void {
    tabs.close_all(app);
    app.close_menu();
}
