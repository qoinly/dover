const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const touch_list = @import("touch_list.zig");
const cv = @import("console_view.zig");
const fonts = @import("../../core/theme/fonts.zig");

// The phone's Console: the script output as one card of rows, each a level glyph, the stage it
// came from and when, and its arguments under them. A JSON argument shows folded to one line
// (`{…} 3 keys`) and opens to its tree on a tap; warnings and errors are tinted.

pub const is_touch = touch_list.is_touch;
const is_cupertino = builtin.os.tag == .ios;
const ConsoleEntry = model.ResponseRecord.ConsoleEntry;

// Per response (keyed on the editors' resp_rev, which moves whenever the response does): which
// JSON arguments are open, how many entries show, and each argument's parsed value, so a frame
// neither re-parses nor rebuilds a long log.
const ARGS_PER_ENTRY = 4;
const OPEN_MAX = 256;
const SHOW_STEP = 200; // entries per "Show More"
var open: std.StaticBitSet(OPEN_MAX) = .empty;
var refs: [OPEN_MAX]u16 = blk: {
    var r: [OPEN_MAX]u16 = undefined;
    for (&r, 0..) |*x, i| x.* = i;
    break :blk r;
};

const Arg = union(enum) { unread, plain, json: std.json.Value };
var cache_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var cache_rev: ?u64 = null;
var cache_ptr: usize = 0;
var cache_len: usize = 0;
// The arena keeps at most this much between responses, so one huge log doesn't pin memory.
const CACHE_KEEP = 1 << 20;
var args_at: []usize = &.{}; // where entry i's arguments start in `args`
var args: []Arg = &.{};
var shown: usize = SHOW_STEP;
var more_ctx: u8 = 0;

// The open-state slot of entry `entry`'s argument `k`: only the first ARGS_PER_ENTRY of the
// first entries have one (the rest stay folded), and no two arguments share a slot.
pub fn slot_of(entry: usize, k: usize) ?usize {
    if (k >= ARGS_PER_ENTRY or entry >= OPEN_MAX / ARGS_PER_ENTRY) return null;
    const slot = entry * ARGS_PER_ENTRY + k;
    std.debug.assert(slot < OPEN_MAX);
    return slot;
}

fn refresh(console: []const ConsoleEntry, rev: u64) void {
    if (cache_rev == rev and cache_ptr == @intFromPtr(console.ptr) and cache_len == console.len) return;
    cache_rev = rev;
    cache_ptr = @intFromPtr(console.ptr);
    cache_len = console.len;
    open = .empty;
    shown = SHOW_STEP;
    _ = cache_arena.reset(.{ .retain_with_limit = CACHE_KEEP });
    const a = cache_arena.allocator();
    var total: usize = 0;
    for (console) |e| total += e.args.len;
    args_at = a.alloc(usize, console.len) catch &.{};
    args = a.alloc(Arg, total) catch &.{};
    if (args_at.len != console.len or args.len != total) {
        args_at = &.{};
        args = &.{}; // no room for a cache: parse each frame
        return;
    }
    var at: usize = 0;
    for (console, 0..) |e, i| {
        args_at[i] = at;
        at += e.args.len;
    }
    @memset(args, .unread);
    std.debug.assert(at == total);
}

// An argument's parsed JSON value, or null for plain text; parsed once per response.
fn value_of(f: *Frame, entry: usize, k: usize, s: []const u8) ?std.json.Value {
    const at = if (entry < args_at.len) args_at[entry] + k else args.len;
    if (at >= args.len) return parse(f.arena, s);
    switch (args[at]) {
        .plain => return null,
        .json => |v| return v,
        .unread => {
            const v = parse(cache_arena.allocator(), s);
            args[at] = if (v) |x| .{ .json = x } else .plain;
            std.debug.assert(args[at] != .unread);
            return v;
        },
    }
}

fn parse(a: std.mem.Allocator, s: []const u8) ?std.json.Value {
    if (!is_json(s)) return null;
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    std.debug.assert(trimmed.len >= 2);
    return std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{}) catch null;
}

pub fn view(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    if (resp.console.len == 0) {
        return touch_list.note(f, "No console output", "console.log() in a script shows here.");
    }
    refresh(resp.console, app.editors.resp_rev);
    const n = resp.console.len;
    const count = @min(n, shown);
    var rows: std.ArrayList(*Node) = .empty;
    for (resp.console[0..count], 0..) |e, i| rows.append(f.arena, row(f, e, i)) catch {};
    if (count < n) rows.append(f.arena, show_more(f, n - count)) catch {};
    const word = if (n == 1) "message" else "messages";
    const head = std.fmt.allocPrint(f.arena, "{d} {s}", .{ n, word }) catch "Console";
    std.debug.assert(rows.items.len <= count + 1);
    return touch_list.card(f, &app.response_scroll, head, rows.items);
}

// The row after the shown entries: how many are left, and a tap shows the next SHOW_STEP.
fn show_more(f: *Frame, left: usize) *Node {
    std.debug.assert(left > 0);
    const next = @min(left, SHOW_STEP);
    const label = std.fmt.allocPrint(f.arena, "Show {d} More", .{next}) catch "Show More";
    return zigui.row(.{
        .height = 48,
        .cross = .center,
        .justify = .center,
        .on_click = zigui.on(u8, more),
        .click_ctx = &more_ctx,
    }, &.{zigui.text(label, .{ .size = 14, .weight = .medium, .color = f.theme.primary })});
}

fn more(_: *u8) void {
    const before = shown;
    shown += SHOW_STEP;
    std.debug.assert(shown > before);
}

fn row(f: *Frame, e: ConsoleEntry, index: usize) *Node {
    const t = f.theme;
    var lines: std.ArrayList(*Node) = .empty;
    lines.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        stage_badge(f, e.stage),
        zigui.spacer(),
        zigui.text(cv.fmt_time(f, e.timestamp_ms), .{
            .size = 12,
            .font_family = fonts.mono,
            .color = t.muted_foreground,
        }),
    })) catch {};
    std.debug.assert(lines.items.len == 1); // the stage and time
    // Plain arguments flow on one wrapping line, as a console prints them; a JSON one takes
    // its own line, so its tree has the width.
    var inline_args: std.ArrayList(*Node) = .empty;
    for (e.args, 0..) |a, k| {
        const node = arg(f, a, index, k);
        if (!is_json(a)) {
            inline_args.append(f.arena, node) catch {};
            continue;
        }
        flush(f, &lines, &inline_args);
        lines.append(f.arena, node) catch {};
    }
    flush(f, &lines, &inline_args);
    const glyph_color = cv.level_color(f, e.level);
    const glyph = zigui.icon(cv.level_icon(e.level), .{ .size = 18, .color = glyph_color });
    std.debug.assert(lines.items.len <= e.args.len + 1);
    return zigui.row(.{
        .cross = .flex_start,
        .gap = .{ .px = 12 },
        .pad = .{ .px = if (is_cupertino) 20 else 16 },
        .bg = cv.tint(f, e.level),
    }, &.{
        zigui.col(.{ .width = 18, .shrink = 0, .pad = .{ .px = 1 } }, &.{glyph}),
        zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0, .gap = .{ .px = 6 } }, lines.items),
    });
}

fn flush(f: *Frame, lines: *std.ArrayList(*Node), pending: *std.ArrayList(*Node)) void {
    if (pending.items.len == 0) return;
    const before = lines.items.len;
    const items = pending.toOwnedSlice(f.arena) catch &.{};
    const line = zigui.row(.{ .wrap = true, .gap = .{ .px = 8 }, .cross = .flex_start }, items);
    lines.append(f.arena, line) catch {};
    std.debug.assert(pending.items.len == 0);
    std.debug.assert(lines.items.len <= before + 1);
}

fn is_json(s: []const u8) bool {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    std.debug.assert(trimmed.len <= s.len);
    const yes = trimmed.len <= cv.MAX_JSON and cv.looks_structured(trimmed);
    std.debug.assert(!yes or trimmed.len >= 2);
    return yes;
}

// Where the line ran: Pre, Post, Message or Response, as a small tinted pill.
fn stage_badge(f: *Frame, stage: []const u8) *Node {
    const t = f.theme;
    std.debug.assert(stage.len <= 16);
    const label = if (stage.len > 0) stage else "Script";
    std.debug.assert(label.len > 0);
    return zigui.row(.{
        .height = 22,
        .cross = .center,
        .pad = .{ .px = 8 },
        .radius = 11,
        .bg = zigui.mix(zigui.adaptive.raised_surface(), t.primary, 0.16),
    }, &.{zigui.text(label, .{ .size = 12, .weight = .medium, .color = t.primary })});
}

// One argument: plain text as written (mono, wrapping), or a JSON value folded to a line that
// opens to its tree. `slot` keys its open state; one past what the bits hold stays folded.
fn arg(f: *Frame, s: []const u8, entry: usize, k: usize) *Node {
    const value = value_of(f, entry, k, s) orelse return zigui.text(s, .{
        .size = 13,
        .font_family = fonts.mono,
        .color = cv.primitive_color(f, std.mem.trim(u8, s, " \t\r\n")) orelse f.theme.foreground,
    });
    const slot = slot_of(entry, k);
    const is_open = if (slot) |i| open.isSet(i) else false;
    std.debug.assert(!is_open or slot != null);
    std.debug.assert(value == .object or value == .array);
    const fold = zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 6 },
        .on_click = if (slot != null) zigui.on(u16, toggle) else null,
        .click_ctx = if (slot) |i| &refs[i] else null,
    }, &.{
        zigui.icon(if (is_open) .chevron_down else .chevron_right, .{
            .size = 14,
            .color = f.theme.muted_foreground,
        }),
        zigui.text(summary(f.arena, value), .{
            .size = 13,
            .font_family = fonts.mono,
            .color = f.theme.foreground,
        }),
    });
    if (!is_open) return fold;
    return zigui.col(.{ .gap = .{ .px = 4 } }, &.{ fold, zigui.row(.{}, &.{
        zigui.col(.{ .width = 20, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{cv.tree(f, value, 0)}),
    }) });
}

fn toggle(slot: *u16) void {
    std.debug.assert(slot.* < OPEN_MAX);
    const was = open.isSet(slot.*);
    open.toggle(slot.*);
    std.debug.assert(open.isSet(slot.*) != was);
}

// A folded JSON value's line: `{…} 3 keys`, `[…] 2 items`.
pub fn summary(a: std.mem.Allocator, v: std.json.Value) []const u8 {
    std.debug.assert(v == .object or v == .array);
    const out = switch (v) {
        .object => |o| std.fmt.allocPrint(a, "{{…}} {d} {s}", .{
            o.count(),
            plural(o.count(), "key"),
        }) catch "{…}",
        .array => |l| std.fmt.allocPrint(a, "[…] {d} {s}", .{
            l.items.len,
            plural(l.items.len, "item"),
        }) catch "[…]",
        else => "…",
    };
    std.debug.assert(out.len > 0);
    return out;
}

fn plural(n: usize, word: []const u8) []const u8 {
    std.debug.assert(std.mem.eql(u8, word, "key") or std.mem.eql(u8, word, "item"));
    if (n == 1) return word;
    return if (std.mem.eql(u8, word, "key")) "keys" else "items";
}

test "a folded JSON argument says what it holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "{\"a\":1,\"b\":[1],\"c\":null}";
    const obj = try std.json.parseFromSliceLeaky(std.json.Value, a, src, .{});
    try std.testing.expectEqualStrings("{…} 3 keys", summary(a, obj));
    const one = try std.json.parseFromSliceLeaky(std.json.Value, a, "[{\"x\":true}]", .{});
    try std.testing.expectEqualStrings("[…] 1 item", summary(a, one));
}

test "each argument has its own open slot, and one past the slots stays folded" {
    try std.testing.expectEqual(@as(?usize, 0), slot_of(0, 0));
    try std.testing.expectEqual(@as(?usize, 3), slot_of(0, 3));
    try std.testing.expectEqual(@as(?usize, null), slot_of(0, 4)); // a 5th arg: never entry 1's
    try std.testing.expectEqual(@as(?usize, 4), slot_of(1, 0));
    try std.testing.expectEqual(@as(?usize, null), slot_of(OPEN_MAX / ARGS_PER_ENTRY, 0));
    var seen: std.StaticBitSet(OPEN_MAX) = .empty;
    for (0..OPEN_MAX / ARGS_PER_ENTRY + 1) |e| for (0..ARGS_PER_ENTRY + 2) |k| {
        const s = slot_of(e, k) orelse continue;
        try std.testing.expect(!seen.isSet(s)); // no two share one
        seen.set(s);
    };
}

test "a response's arguments are parsed once and the open state resets with it" {
    const entries = [_]ConsoleEntry{
        .{ .args = &.{ "a", "{\"x\":1}" } },
        .{ .args = &.{"[1,2]"} },
    };
    refresh(&entries, 41);
    try std.testing.expectEqual(@as(usize, 3), args.len);
    try std.testing.expectEqual(@as(usize, 2), args_at[1]);
    open.set(1);
    refresh(&entries, 41); // same response: kept
    try std.testing.expect(open.isSet(1));
    refresh(&entries, 42); // a new one: cleared
    try std.testing.expect(!open.isSet(1));
    try std.testing.expectEqual(@as(usize, SHOW_STEP), shown);
}
