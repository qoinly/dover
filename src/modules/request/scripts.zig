const std = @import("std");
const focus_mode = @import("../../mobile/focus_mode.zig");
const builtin = @import("builtin");
const zigui = @import("zigui");
const code_editor = @import("../../core/widget/code_editor.zig");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const sub_tabs = @import("../../core/widget/sub_tabs.zig");
const ScriptStage = @import("script_stage.zig").ScriptStage;
const assert_editor = @import("assert_editor.zig");
const find = @import("../../core/widget/find.zig");

const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;

// A phone shows the three stages as rows that each open their editor full screen (`page`),
// not as tabs under the section tabs: the editor gets the whole height, the keyboard included.
const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

const Pick = struct { app: *App, stage: ScriptStage };

fn select_stage(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    p.app.script_stage = p.stage;
}

fn focus_pre(app: *App) void {
    app.editors.focus(.pre);
}
fn focus_post(app: *App) void {
    app.editors.focus(.post);
}

pub fn view(f: *Frame, app: *App, req: *const model.Request) *Node {
    _ = req;
    if (is_touch and app.single_pane) return stage_list(f, app);
    return zigui.col(.{ .grow = 1 }, &.{
        focus_mode.collapse(.stages, stage_bar(f, app)),
        if (app.script_stage == .assert) assert_editor.view(f, app) else editor(f, app),
    });
}

// The label a stage's page and row carry.
pub fn stage_label(stage: ScriptStage) []const u8 {
    return switch (stage) {
        .pre => "Pre-request",
        .post => "Post-response",
        .assert => "Assert",
    };
}

fn open_stage(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    p.app.script_stage = p.stage;
    p.app.script_page = true;
}

// Touch: one card of the three stages, each with what it holds, opening its editor.
fn stage_list(f: *Frame, app: *App) *Node {
    const stages = [_]ScriptStage{ .pre, .post, .assert };
    var tiles: [stages.len]*Node = undefined;
    for (stages, 0..) |s, i| {
        const p = f.arena.create(Pick) catch unreachable;
        p.* = .{ .app = app, .stage = s };
        tiles[i] = zigui.adaptive.list_tile(.{
            .title = stage_label(s),
            .subtitle = stage_summary(f, app, s),
            .navigates = true,
            .on_click = open_stage,
            .ctx = p,
        });
    }
    const list = zigui.adaptive.list_section(.{ .first = true, .flush = true, .divider_inset = 20 }, f.arena.dupe(*Node, &tiles) catch &.{});
    // The cards need the grouped page under them to read as cards.
    return zigui.col(.{ .grow = 1, .bg = zigui.adaptive.list_background() }, &.{
        zigui.col(.{ .height = assert_editor.PAGE_TOP, .shrink = 0 }, &.{}),
        list,
    });
}

// "12 lines" for a script, "3 assertions" for Assert; "Empty" / "None" when there is nothing.
fn stage_summary(f: *Frame, app: *App, s: ScriptStage) []const u8 {
    if (s == .assert) {
        const n = app.editors.assert_set.count;
        if (n == 0) return "None";
        return std.fmt.allocPrint(f.arena, "{d} {s}", .{ n, if (n == 1) "assertion" else "assertions" }) catch "";
    }
    const text = if (s == .pre) app.editors.pre.buf.slice() else app.editors.post.buf.slice();
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return "Empty";
    const lines = std.mem.count(u8, std.mem.trimEnd(u8, text, "\n"), "\n") + 1;
    return std.fmt.allocPrint(f.arena, "{d} {s}", .{ lines, if (lines == 1) "line" else "lines" }) catch "";
}

// Touch: the tapped stage's editor, the page's whole height.
pub fn page(f: *Frame, app: *App) *Node {
    return if (app.script_stage == .assert) assert_editor.touch_list(f, app) else editor(f, app);
}

fn stage_bar(f: *Frame, app: *App) *Node {
    const stages = [_]struct { label: []const u8, stage: ScriptStage }{
        .{ .label = "Pre-request", .stage = .pre },
        .{ .label = "Post-response", .stage = .post },
        .{ .label = "Assert", .stage = .assert },
    };
    var items: [stages.len]sub_tabs.Item = undefined;
    for (stages, 0..) |s, i| {
        const p = f.arena.create(Pick) catch unreachable;
        p.* = .{ .app = app, .stage = s.stage };
        items[i] = .{ .label = s.label, .active = app.script_stage == s.stage, .on_click = select_stage, .ctx = p };
    }
    return sub_tabs.view(f, f.arena.dupe(sub_tabs.Item, &items) catch &.{});
}

fn editor(f: *Frame, app: *App) *Node {
    const pre = app.script_stage == .pre;
    const state = if (pre) &app.editors.pre else &app.editors.post;
    const t: find.Target = if (pre) .pre else .post;
    const ed = zigui.textarea(state, .{
        .label = if (pre) "Pre-request script" else "Post-response script",
        .span_fn = app.editors.highlight(if (pre) .pre else .post, .js, f.theme),
        .grow = 1, // fill under the stage bar (no stale-rect one-frame lag)
        .bordered = false,
        .wrap = app.settings.word_wrap,
        .font_family = MONO,
        .line_numbers = true,
        .code_edits = true,
        .comments = code_editor.C_COMMENTS,
        .folding = true,
        .match_ranges = find.ranges_for(app, t),
        .active_match = find.active_for(app, t),
        .on_focus = if (pre) zigui.on(App, focus_pre) else zigui.on(App, focus_post),
        .caret_out = &app.completion.caret,
        .completion = &app.completion.nav,
        .snippet = &app.completion.snip,
    });
    if (find.editor_bar(f, app, t)) |b| return zigui.col(.{ .grow = 1 }, &.{ b, ed });
    return ed;
}
