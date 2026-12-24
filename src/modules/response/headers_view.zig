const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");

const touch_list = @import("touch_list.zig");
const overlay = @import("../../core/shell/overlay.zig");
const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;
const KEY_W: f32 = 220;

// 2-column headers table (key muted, value mono), scrollable.
pub fn view(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    if (touch_list.is_touch) return touch_view(f, app, resp);
    var rows: std.ArrayList(*Node) = .empty;
    for (resp.headers) |h| rows.append(f.arena, row(f, h)) catch {};
    // grow = 1 so the scroll fills (and bounds) the response content region and scrolls internally,
    // instead of sizing to its rows; a tall header list would otherwise stretch the pane taller.
    const list = grouped(f.arena, rows.items) catch zigui.col(.{}, &.{});
    return zigui.scroll(&app.response_scroll, .{ .grow = 1 }, list);
}

// A flex column lays out at most 128 children, so a response with more headers (a run of
// Set-Cookie) goes in columns of GROUP rows, nested as deep as needed.
const GROUP = 100;

fn grouped(a: std.mem.Allocator, rows: []const *Node) std.mem.Allocator.Error!*Node {
    comptime std.debug.assert(GROUP > 1 and GROUP <= 128); // each pass shrinks, under the cap
    if (rows.len <= GROUP) return zigui.col(.{}, rows);
    const outer = try a.alloc(*Node, (rows.len + GROUP - 1) / GROUP);
    for (outer, 0..) |*g, i| {
        const from = i * GROUP;
        g.* = zigui.col(.{}, rows[from..@min(from + GROUP, rows.len)]);
    }
    std.debug.assert(outer.len < rows.len);
    return grouped(a, outer);
}

fn row(f: *Frame, h: model.ResponseRecord.Header) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        zigui.row(.{ .cross = .flex_start, .pad = .{ .px = 12 }, .gap = .{ .px = 12 } }, &.{
            // shrink = 0: the key column never narrows, so every value lines up at the same x even
            // when a huge value on one row would otherwise squeeze this cell.
            zigui.row(.{ .width = KEY_W, .shrink = 0 }, &.{
                zigui.text(h.key, .{ .size = 12, .muted = true }),
            }),
            // min_width = 0 lets the value shrink below its content, so a long value wraps to more
            // lines instead of forcing the whole pane wider and the meta bar off-screen.
            zigui.row(.{ .grow = 1, .min_width = 0 }, &.{
                zigui.text(h.value, .{ .size = 12, .font_family = MONO }),
            }),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

// Each phone row's frame, where its menu anchors. Rows past the last slot share it (a
// response with more headers than this anchors those rows' menu on the last one drawn).
var row_rects: [256][4]f32 = undefined;

pub fn row_rect(i: usize) [4]f32 {
    return row_rects[@min(i, row_rects.len - 1)];
}

const Pick = struct { app: *App, index: usize };

fn touch_view(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    if (resp.headers.len == 0) return touch_list.note(f, "No headers", "The server sent none with this response.");
    var rows: std.ArrayList(*Node) = .empty;
    for (resp.headers, 0..) |h, i| {
        const p = f.arena.create(Pick) catch continue;
        p.* = .{ .app = app, .index = i };
        const rect = &row_rects[@min(i, row_rects.len - 1)];
        rows.append(f.arena, touch_list.row(f, h.key, h.value, "", open_menu, p, rect)) catch {};
    }
    const head = std.fmt.allocPrint(f.arena, "{d} Headers", .{resp.headers.len}) catch "Headers";
    return touch_list.card(f, &app.response_scroll, head, rows.items);
}

fn open_menu(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    overlay.open_resp_header(p.app, p.index);
}

test "300 headers lay out under the layout's 128-child cap, every row in its place" {
    var l = zigui.testing.Layout.init(std.testing.allocator, 600, 4000);
    defer l.deinit();
    l.begin(null);
    var rows: [300]*Node = undefined;
    for (&rows, 0..) |*r, i| {
        r.* = zigui.col(.{ .height = 10, .shrink = 0, .name = if (i == 299) "last" else "" }, &.{});
    }
    const top = try grouped(l.arena.allocator(), &rows);
    try std.testing.expectEqual(@as(usize, 3), top.children.len);
    for (top.children) |g| try std.testing.expect(g.children.len <= GROUP);
    try l.layout(top); // a flat column of 300 would trip the layout's child-count assert
    try std.testing.expectEqual(@as(f32, 2990), (try l.get("last")).y); // in order, none dropped
}
