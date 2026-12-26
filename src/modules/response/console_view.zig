const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Rgba = zigui.Rgba;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const empty = @import("empty.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const console_touch = @import("console_touch.zig");

// A browser-console-style log: one row per console.* call (timestamp, level icon, stage, args),
// with warn/error rows tinted. JSON args render as an inline colored tree (strings green, numbers
// blue, booleans purple); plain args flow inline, space-separated.

const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;
const SIZE = 12;
const INDENT = 14;
const TIME_W = 88;
const STAGE_W = 34; // "Post" at 11 px, with room to spare
const LINE_H = 16; // one 12 px message line: the fixed columns centre on it
const MAX_DEPTH = 8;
pub const CHILD_MAX = 100; // an opened object or array shows this many, then "…N more"
pub const MAX_JSON = 32 * 1024; // don't build a node tree for a huge logged blob
const ConsoleEntry = model.ResponseRecord.ConsoleEntry;
const ConsoleLevel = model.ResponseRecord.ConsoleLevel;

pub fn view(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    if (console_touch.is_touch) return console_touch.view(f, app, resp);
    if (resp.console.len == 0) return empty.view(f, .square_terminal, "No console output.");
    var rows: std.ArrayList(*Node) = .empty;
    for (resp.console) |e| rows.append(f.arena, row(f, e)) catch {};
    return zigui.scroll(&app.response_scroll, .{ .grow = 1 }, zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{}));
}

fn row(f: *Frame, e: ConsoleEntry) *Node {
    var argn: std.ArrayList(*Node) = .empty;
    for (e.args) |a| argn.append(f.arena, arg_node(f, a)) catch {};
    return line(f.theme.border, tint(f, e.level), .{
        .time = zigui.text(fmt_time(f, e.timestamp_ms), .{ .size = 11, .muted = true, .font_family = MONO }),
        .icon = zigui.icon(level_icon(e.level), .{ .size = 14, .color = level_color(f, e.level) }),
        .stage = zigui.text(e.stage, .{ .size = 11, .muted = true }),
        .args = argn.toOwnedSlice(f.arena) catch &.{},
    });
}

const Parts = struct { time: *Node, icon: *Node, stage: *Node, args: []const *Node };

// One row's layout. Time, level and stage keep fixed widths and sit centred on the first line, so
// every row's message starts at the same x whatever its stage or length.
fn line(border: Rgba, bg: ?Rgba, p: Parts) *Node {
    return zigui.col(.{}, &.{
        zigui.row(.{ .cross = .flex_start, .pad = .{ .px = 10 }, .gap = .{ .px = 10 }, .bg = bg }, &.{
            zigui.row(.{ .width = TIME_W, .shrink = 0, .height = LINE_H, .cross = .center }, &.{p.time}),
            zigui.row(.{ .width = 14, .shrink = 0, .height = LINE_H, .cross = .center }, &.{p.icon}),
            zigui.row(.{ .width = STAGE_W, .shrink = 0, .height = LINE_H, .cross = .center }, &.{p.stage}),
            zigui.row(.{ .grow = 1, .min_width = 0, .wrap = true, .gap = .{ .px = 6 }, .cross = .flex_start, .name = "console-args" }, p.args),
        }),
        zigui.col(.{ .height = 1, .bg = border }, &.{}),
    });
}

// One console argument: a JSON object/array becomes a colored tree, anything else inline text
// colored by primitive type (number/bool/null), plain strings in the foreground.
fn arg_node(f: *Frame, s: []const u8) *Node {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    if (trimmed.len <= MAX_JSON and looks_structured(trimmed)) {
        if (std.json.parseFromSliceLeaky(std.json.Value, f.arena, trimmed, .{})) |v| return tree(f, v, 0) else |_| {}
    }
    return leaf(s, primitive_color(f, trimmed));
}

pub fn looks_structured(s: []const u8) bool {
    return s.len >= 2 and ((s[0] == '{' and s[s.len - 1] == '}') or (s[0] == '[' and s[s.len - 1] == ']'));
}

// A JSON value as a node: object/array = a col of key/value rows (nested containers indented under
// their key), scalars = a single colored leaf.
pub fn tree(f: *Frame, v: std.json.Value, depth: usize) *Node {
    const t = f.theme;
    switch (v) {
        .object => |o| {
            if (o.count() == 0) return leaf("{}", t.muted_foreground);
            if (depth >= MAX_DEPTH) return leaf("{…}", t.muted_foreground);
            var rows: std.ArrayList(*Node) = .empty;
            var it = o.iterator();
            var n: usize = 0;
            while (it.next()) |kv| : (n += 1) {
                if (n == CHILD_MAX) break;
                const r = kv_row(f, kv.key_ptr.*, kv.value_ptr.*, depth, t.foreground);
                rows.append(f.arena, r) catch {};
            }
            if (rest(o.count())) |more| rows.append(f.arena, more_leaf(f, more)) catch {};
            return zigui.col(.{ .gap = .{ .px = 2 } }, rows.toOwnedSlice(f.arena) catch &.{});
        },
        .array => |arr| {
            if (arr.items.len == 0) return leaf("[]", t.muted_foreground);
            if (depth >= MAX_DEPTH) return leaf("[…]", t.muted_foreground);
            var rows: std.ArrayList(*Node) = .empty;
            for (arr.items[0..@min(arr.items.len, CHILD_MAX)], 0..) |item, i| {
                const idx = std.fmt.allocPrint(f.arena, "{d}", .{i}) catch "";
                rows.append(f.arena, kv_row(f, idx, item, depth, t.muted_foreground)) catch {};
            }
            if (rest(arr.items.len)) |more| rows.append(f.arena, more_leaf(f, more)) catch {};
            return zigui.col(.{ .gap = .{ .px = 2 } }, rows.toOwnedSlice(f.arena) catch &.{});
        },
        else => return scalar(f, v),
    }
}

// How many children of `n` an opened container leaves out, or null when it shows them all.
pub fn rest(n: usize) ?usize {
    return if (n > CHILD_MAX) n - CHILD_MAX else null;
}

fn more_leaf(f: *Frame, n: usize) *Node {
    std.debug.assert(n > 0);
    const label = std.fmt.allocPrint(f.arena, "\u{2026}{d} more", .{n}) catch "\u{2026}";
    return leaf(label, f.theme.muted_foreground);
}

fn kv_row(f: *Frame, key: []const u8, val: std.json.Value, depth: usize, key_color: Rgba) *Node {
    switch (val) {
        .object, .array => return zigui.col(.{ .gap = .{ .px = 2 } }, &.{
            key_label(f, key, key_color),
            zigui.row(.{}, &.{
                zigui.col(.{ .width = INDENT }, &.{}),
                zigui.col(.{ .grow = 1 }, &.{tree(f, val, depth + 1)}),
            }),
        }),
        else => return zigui.row(.{ .gap = .{ .px = 6 }, .cross = .flex_start, .wrap = true }, &.{
            key_label(f, key, key_color),
            scalar(f, val),
        }),
    }
}

fn key_label(f: *Frame, key: []const u8, color: Rgba) *Node {
    return leaf(std.fmt.allocPrint(f.arena, "{s}:", .{key}) catch key, color);
}

fn scalar(f: *Frame, v: std.json.Value) *Node {
    const t = f.theme;
    return switch (v) {
        .null => leaf("null", t.muted_foreground),
        .bool => |b| leaf(if (b) "true" else "false", color_maps.json_boolean(t)),
        .integer => |n| leaf(std.fmt.allocPrint(f.arena, "{d}", .{n}) catch "0", color_maps.json_number(t)),
        .float => |x| leaf(std.fmt.allocPrint(f.arena, "{d}", .{x}) catch "0", color_maps.json_number(t)),
        .number_string => |s| leaf(s, color_maps.json_number(t)),
        .string => |s| leaf(std.fmt.allocPrint(f.arena, "\"{s}\"", .{s}) catch s, color_maps.json_string(t)),
        else => leaf("…", t.muted_foreground),
    };
}

pub fn leaf(s: []const u8, color: ?Rgba) *Node {
    return zigui.text(s, .{ .size = SIZE, .font_family = MONO, .color = color });
}

// Top-level (unquoted) primitives keep the console feel: numbers blue, booleans purple, null muted,
// plain strings the default foreground (null = inherit).
pub fn primitive_color(f: *Frame, s: []const u8) ?Rgba {
    if (s.len == 0) return null;
    if (std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "undefined")) return f.theme.muted_foreground;
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false")) return color_maps.json_boolean(f.theme);
    if (is_number(s)) return color_maps.json_number(f.theme);
    return null;
}

fn is_number(s: []const u8) bool {
    _ = std.fmt.parseFloat(f64, s) catch return false;
    return true;
}

pub fn level_color(f: *Frame, lvl: ConsoleLevel) Rgba {
    return switch (lvl) {
        .log => f.theme.muted_foreground,
        .info => color_maps.info(f.theme),
        .warn => color_maps.warn(f.theme),
        .err => f.theme.destructive,
    };
}

pub fn level_icon(lvl: ConsoleLevel) zigui.Icon {
    return switch (lvl) {
        .log => .square_terminal,
        .info => .info,
        .warn => .warning,
        .err => .close_circle,
    };
}

pub fn tint(f: *Frame, lvl: ConsoleLevel) ?Rgba {
    return switch (lvl) {
        .warn => fade(color_maps.warn(f.theme), 0.10),
        .err => fade(f.theme.destructive, 0.10),
        else => null,
    };
}

fn fade(c: Rgba, a: f32) Rgba {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
}

pub fn fmt_time(f: *Frame, ms: i64) []const u8 {
    if (ms <= 0) return "";
    return clock(f.arena, zigui.napi.time.local(@divFloor(ms, 1000)), @intCast(@mod(ms, 1000)));
}

// "HH:MM:SS.mmm" on the local clock.
fn clock(a: std.mem.Allocator, l: zigui.napi.time.Local, ms: u16) []const u8 {
    std.debug.assert(l.hour < 24 and l.min < 60);
    std.debug.assert(ms < 1000);
    return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}", .{ l.hour, l.min, l.sec, ms }) catch "";
}

test "a console line's time is on the local clock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // 18:50:05.250 UTC is 01:50:05.250 in UTC+7.
    const at = zigui.napi.time.at_offset(1796842205, 7 * 3600);
    try std.testing.expectEqualStrings("01:50:05.250", clock(arena.allocator(), at, 250));
}

test "an opened container shows its first children and counts the rest" {
    try std.testing.expectEqual(@as(?usize, null), rest(CHILD_MAX));
    try std.testing.expectEqual(@as(?usize, 1), rest(CHILD_MAX + 1));
    try std.testing.expectEqual(@as(?usize, 900), rest(1000));
}

test "every console row starts its message at the same x, whatever its stage or length" {
    var l = zigui.testing.Layout.init(std.testing.allocator, 520, 200);
    defer l.deinit();
    var xs: [2]f32 = undefined;
    const entries = [_]ConsoleEntry{
        .{ .stage = "Pre", .args = &.{"Do balance inquiry"} },
        .{ .stage = "Post", .args = &.{ "Response from vendor:", "OK", "and a long tail that has to wrap onto a second line here" } },
    };
    for (entries, 0..) |e, i| {
        l.begin(null);
        var args: [3]*Node = undefined;
        for (e.args, 0..) |a, j| args[j] = leaf(a, null);
        try l.layout(line(l.theme.border, null, .{
            .time = zigui.text("15:44:04.081", .{ .size = 11, .font_family = MONO }),
            .icon = zigui.icon(.square_terminal, .{ .size = 14 }),
            .stage = zigui.text(e.stage, .{ .size = 11 }),
            .args = args[0..e.args.len],
        }));
        xs[i] = (try l.get("console-args")).x;
    }
    try std.testing.expectEqual(xs[0], xs[1]);
}
