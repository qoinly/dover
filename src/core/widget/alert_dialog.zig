const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const modal = @import("modal.zig");

// An error alert: title + a full explanation + optional next steps, with one OK.
// For failures that need calming down and a way forward (a sync conflict, missing
// git identity); a toast truncates and vanishes, exactly wrong for those. All
// slices are static literals, so the state is three pointers and a flag.
pub const State = struct {
    open: bool = false,
    title: []const u8 = "",
    body: []const u8 = "",
    hint: []const u8 = "", // optional; newline-separated lines render as steps
    sheet: zigui.cupertino.PullDownState = .{}, // the iOS alert's animation
};

pub fn show(app: *App, title: []const u8, body: []const u8, hint: []const u8) void {
    app.alert = .{ .open = true, .title = title, .body = body, .hint = hint };
}

fn close(app: *App) void {
    app.alert.open = false;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    const s = &app.alert;
    if (!s.open) return null;
    if (comptime is_touch) return phone_alert(f, app);
    var col: std.ArrayList(*Node) = .empty;
    col.append(f.arena, zigui.text(s.title, .{ .size = 16, .weight = .semi_bold })) catch {};
    col.append(f.arena, zigui.text(s.body, .{ .size = 13, .muted = true })) catch {};
    if (s.hint.len > 0) col.append(f.arena, hint_box(f, s.hint)) catch {};
    col.append(f.arena, zigui.row(.{ .justify = .flex_end }, &.{
        zigui.button("OK", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, close) }),
    })) catch {};
    return modal.centered(f, .{ .width = 480, .on_dismiss = zigui.on(App, close), .ctx = app }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 12 } }, col.toOwnedSlice(f.arena) catch &.{}),
    });
}

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// A phone: the platform's alert (iOS's, Android's dialog), the steps as their own lines under the
// explanation.
fn phone_alert(f: *Frame, app: *App) *Node {
    const s = &app.alert;
    const message = if (s.hint.len == 0) s.body else std.mem.concat(f.arena, u8, &.{
        s.body,
        "\n\n",
        s.hint,
    }) catch s.body;
    return zigui.adaptive.alert(f, .{
        .state = &s.sheet,
        .title = s.title,
        .message = message,
        .actions = &.{.{ .label = "OK" }},
        .on_close = ios_closed,
        .ctx = app,
    });
}

fn ios_closed(ctx: ?*anyopaque, picked: ?usize) void {
    _ = picked;
    close(@ptrCast(@alignCast(ctx.?)));
}

// The next-steps box: each line its own row, in a quiet panel so commands read as
// something to act on rather than more prose.
fn hint_box(f: *Frame, hint: []const u8) *Node {
    const t = f.theme;
    var lines: std.ArrayList(*Node) = .empty;
    var it = std.mem.splitScalar(u8, hint, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        lines.append(f.arena, zigui.text(line, .{ .size = 12.5, .color = t.foreground })) catch {};
    }
    return zigui.col(.{
        .bg = t.muted,
        .radius = 6,
        .pad = .{ .px = 12 },
        .gap = .{ .px = 6 },
    }, lines.toOwnedSlice(f.arena) catch &.{});
}
