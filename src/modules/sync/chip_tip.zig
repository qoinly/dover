const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const sync_mod = @import("sync.zig");

// Hover hints for the git chip's two halves, hung below them (the chip sits on the window's top
// edge, so a hint above it would be cut off).

const GAP: f32 = 6;
const EDGE: f32 = 8;
const TIP_W: f32 = 420; // an upper bound for the hint's width, for keeping it inside the window

pub fn view(f: *Frame, app: *App) ?*Node {
    if (app.sync_method != .git or app.menu_open()) return null;
    if (zigui.rect_hovered(app.branches.rect)) return tip(f, app.branches.rect, "Switch branch");
    if (zigui.rect_hovered(app.sync_rect)) {
        const buf = f.arena.alloc(u8, 160) catch return null;
        const st = app.sync.status;
        const text = if (sync_mod.busy())
            "Syncing"
        else if (st) |s|
            hint(s.ahead, s.behind, s.dirty, s.has_remote, s.has_upstream, buf)
        else
            "Click to sync now.";
        return tip(f, app.sync_rect, text);
    }
    return null;
}

// What the sync half says about the branch: commits to push and to pull, uncommitted changes,
// or that it's up to date, then what a click does.
pub fn hint(ahead: u32, behind: u32, dirty: bool, has_remote: bool, has_upstream: bool, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var parts: u8 = 0;
    if (ahead > 0) {
        w.print("{d} commit{s} to push", .{ ahead, if (ahead == 1) "" else "s" }) catch return "";
        parts += 1;
    }
    if (behind > 0) {
        if (parts > 0) w.writeAll(", ") catch return "";
        w.print("{d} to pull", .{behind}) catch return "";
        parts += 1;
    }
    if (dirty) {
        if (parts > 0) w.writeAll(", ") catch return "";
        w.writeAll(if (parts > 0) "uncommitted changes" else "Uncommitted changes") catch return "";
        parts += 1;
    }
    if (parts == 0) {
        const state = if (!has_remote) "No remote yet" else if (!has_upstream) "Not pushed yet" else "Up to date";
        w.writeAll(state) catch return "";
    }
    w.writeAll(". Click to sync now.") catch return "";
    return w.buffered();
}

fn tip(f: *Frame, rect: [4]f32, text: []const u8) ?*Node {
    if (rect[2] <= 0) return null;
    const t = f.theme;
    const pill = zigui.row(.{
        .bg = t.popover,
        .border = t.border,
        .border_width = 1,
        .radius = 6,
        .pad = .{ .px = 8 },
        .backdrop_mask = true,
    }, &.{zigui.text(text, .{ .size = 12, .weight = .medium })});
    const y = rect[1] + rect[3] + GAP;
    const x = std.math.clamp(rect[0] + rect[2] - TIP_W, EDGE, @max(EDGE, f.size.width - TIP_W - EDGE));
    // Right-aligned to the trigger: a box TIP_W wide ending at the trigger's right edge.
    return zigui.col(.{ .cross = .flex_start }, &.{
        zigui.col(.{ .height = y }, &.{}),
        zigui.row(.{}, &.{
            zigui.col(.{ .width = x }, &.{}),
            zigui.row(.{ .width = @min(TIP_W, rect[0] + rect[2] - x), .justify = .flex_end }, &.{pill}),
        }),
    });
}

const testing = std.testing;

test "hint names each pending piece of work, or the branch's state" {
    var buf: [160]u8 = undefined;
    try testing.expectEqualStrings("1 commit to push, uncommitted changes. Click to sync now.", hint(1, 0, true, true, true, &buf));
    try testing.expectEqualStrings("3 commits to push, 2 to pull. Click to sync now.", hint(3, 2, false, true, true, &buf));
    try testing.expectEqualStrings("2 to pull. Click to sync now.", hint(0, 2, false, true, true, &buf));
    try testing.expectEqualStrings("Uncommitted changes. Click to sync now.", hint(0, 0, true, true, true, &buf));
    try testing.expectEqualStrings("Up to date. Click to sync now.", hint(0, 0, false, true, true, &buf));
    try testing.expectEqualStrings("Not pushed yet. Click to sync now.", hint(0, 0, false, true, false, &buf));
    try testing.expectEqualStrings("No remote yet. Click to sync now.", hint(0, 0, false, false, false, &buf));
}
