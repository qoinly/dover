const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const empty = @import("empty.zig");
const touch_list = @import("touch_list.zig");

const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;
const TR = model.ResponseRecord.TestResult;

pub const Counts = struct {
    pass: usize = 0,
    fail: usize = 0,
    skip: usize = 0,

    fn add(self: *Counts, t: TR) void {
        if (t.skipped) self.skip += 1 else if (t.passed) self.pass += 1 else self.fail += 1;
    }
    pub fn total(self: Counts) usize {
        return self.pass + self.fail + self.skip;
    }
};

fn is_assert(t: TR) bool {
    return std.mem.eql(u8, t.stage, "Assert");
}

pub fn count(results: []const TR) Counts {
    var c: Counts = .{};
    for (results) |r| c.add(r);
    std.debug.assert(c.total() == results.len);
    return c;
}

pub fn view(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    if (touch_list.is_touch) return touch_view(f, app, resp);
    if (resp.tests.len == 0) return empty.view(f, .check_circle, "No tests yet. Add checks in Scripts > Assert, or write test() in a post-response script.");

    var all: Counts = .{};
    var tests: Counts = .{};
    var asserts: Counts = .{};
    for (resp.tests) |t| {
        all.add(t);
        if (is_assert(t)) asserts.add(t) else tests.add(t);
    }

    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, summary(f, all, tests, asserts)) catch {};
    for (resp.tests) |t| rows.append(f.arena, row(f, t)) catch {};
    return zigui.scroll(&app.response_scroll, .{ .grow = 1 }, zigui.col(.{ .grow = 1 }, rows.toOwnedSlice(f.arena) catch &.{}));
}

// The header: headline count chips, a proportion bar, and a per-group (Tests / Assertions) breakdown.
fn summary(f: *Frame, all: Counts, tests: Counts, asserts: Counts) *Node {
    const t = f.theme;
    var chips: std.ArrayList(*Node) = .empty;
    chips.append(f.arena, chip(f, .check_circle, t.success, all.pass, "passed")) catch {};
    if (all.fail > 0) chips.append(f.arena, chip(f, .close_circle, t.destructive, all.fail, "failed")) catch {};
    if (all.skip > 0) chips.append(f.arena, chip(f, .minus, t.muted_foreground, all.skip, "skipped")) catch {};

    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, chips.toOwnedSlice(f.arena) catch &.{})) catch {};
    kids.append(f.arena, bar(f, all)) catch {};
    if (group_line(f, tests, asserts)) |g| kids.append(f.arena, g) catch {};

    return zigui.col(.{}, &.{
        zigui.col(.{ .pad = .{ .px = 12 }, .gap = .{ .px = 10 } }, kids.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn chip(f: *Frame, icon: zigui.Icon, color: zigui.Rgba, n: usize, word: []const u8) *Node {
    const t = f.theme;
    const label = std.fmt.allocPrint(f.arena, "{d} {s}", .{ n, word }) catch word;
    return zigui.row(.{
        .height = 28,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 10 },
        .radius = 8,
        .bg = zigui.mix(t.background, color, 0.14),
    }, &.{
        zigui.icon(icon, .{ .size = 14, .color = color }),
        zigui.text(label, .{ .size = 13, .weight = .medium }),
    });
}

// A thin proportion bar: green/red/grey segments sized by count.
fn bar(f: *Frame, c: Counts) *Node {
    const t = f.theme;
    if (c.total() == 0) return zigui.col(.{}, &.{});
    var segs: std.ArrayList(*Node) = .empty;
    if (c.pass > 0) segs.append(f.arena, seg(t.success, c.pass)) catch {};
    if (c.fail > 0) segs.append(f.arena, seg(t.destructive, c.fail)) catch {};
    if (c.skip > 0) segs.append(f.arena, seg(zigui.mix(t.background, t.muted_foreground, 0.6), c.skip)) catch {};
    return zigui.row(.{ .height = 6, .gap = .{ .px = 2 } }, segs.toOwnedSlice(f.arena) catch &.{});
}

fn seg(color: zigui.Rgba, n: usize) *Node {
    return zigui.col(.{ .grow = @floatFromInt(n), .basis = 0, .height = 6, .radius = 3, .bg = color }, &.{});
}

fn group_line(f: *Frame, tests: Counts, asserts: Counts) ?*Node {
    var parts: std.ArrayList(*Node) = .empty;
    if (tests.total() > 0) parts.append(f.arena, group_stat(f, "Tests", tests)) catch {};
    if (asserts.total() > 0) parts.append(f.arena, group_stat(f, "Assertions", asserts)) catch {};
    if (parts.items.len == 0) return null;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 18 } }, parts.toOwnedSlice(f.arena) catch &.{});
}

// The label plus a compact colored count per state: passed, failed, skipped.
fn group_stat(f: *Frame, label: []const u8, c: Counts) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.text(label, .{ .size = 12, .weight = .medium })) catch {};
    kids.append(f.arena, mini(f, t.success, c.pass, "\u{2713}")) catch {};
    if (c.fail > 0) kids.append(f.arena, mini(f, t.destructive, c.fail, "\u{2717}")) catch {};
    if (c.skip > 0) kids.append(f.arena, mini(f, t.muted_foreground, c.skip, "\u{2013}")) catch {};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 7 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn mini(f: *Frame, color: zigui.Rgba, n: usize, glyph: []const u8) *Node {
    const s = std.fmt.allocPrint(f.arena, "{d}{s}", .{ n, glyph }) catch "";
    return zigui.text(s, .{ .size = 12, .color = color });
}

fn row(f: *Frame, tr: TR) *Node {
    const t = f.theme;
    const color = if (tr.skipped) t.muted_foreground else if (tr.passed) t.success else t.destructive;
    const icon: zigui.Icon = if (tr.skipped) .minus else if (tr.passed) .check_circle else .close_circle;
    const name_color = if (tr.skipped) t.muted_foreground else t.foreground;

    var mid: std.ArrayList(*Node) = .empty;
    mid.append(f.arena, zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 8 } }, &.{
        zigui.text(tr.name, .{ .size = 13, .font_family = MONO, .color = name_color, .truncate = true }),
        zigui.text(tr.stage, .{ .size = 11, .muted = true }),
    })) catch {};
    if (!tr.passed and !tr.skipped and tr.err.len > 0) {
        mid.append(f.arena, zigui.text(tr.err, .{ .size = 12, .font_family = MONO, .color = t.destructive })) catch {};
    }
    return zigui.col(.{}, &.{
        zigui.row(.{ .cross = .stretch }, &.{
            zigui.col(.{ .width = 3, .bg = color }, &.{}),
            zigui.row(.{ .grow = 1, .cross = .flex_start, .pad = .{ .px = 12 }, .gap = .{ .px = 10 } }, &.{
                zigui.icon(icon, .{ .size = 15, .color = color }),
                zigui.col(.{ .grow = 1, .gap = .{ .px = 3 } }, mid.toOwnedSlice(f.arena) catch &.{}),
            }),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

// Phone: one grouped list under "N of M passed", each check with its outcome's glyph, its
// name, and why it failed (or where it ran) under it.
fn touch_view(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    const t = f.theme;
    if (resp.tests.len == 0) return touch_list.note(f, "No checks ran", "Add them in Scripts > Assert, or test() in a script.");
    const c = count(resp.tests);
    var rows: std.ArrayList(*Node) = .empty;
    for (resp.tests) |r| {
        const color = if (r.skipped) t.muted_foreground else if (r.passed) t.success else t.destructive;
        const ic: zigui.Icon = if (r.skipped) .minus else if (r.passed) .check else .close;
        const why = if (!r.passed and !r.skipped and r.err.len > 0) r.err else r.stage;
        rows.append(f.arena, zigui.adaptive.list_tile(.{
            .title = if (r.name.len > 0) r.name else "Unnamed check",
            .subtitle = why,
            .icon = ic,
            .icon_color = color,
        })) catch {};
    }
    const head = std.fmt.allocPrint(f.arena, "{d} of {d} passed", .{ c.pass, c.total() }) catch "Checks";
    return touch_list.card(f, &app.response_scroll, head, rows.items);
}
