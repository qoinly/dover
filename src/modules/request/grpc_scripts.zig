const std = @import("std");
const zigui = @import("zigui");
const code_editor = @import("../../core/widget/code_editor.zig");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Editors = @import("Editors.zig");
const App = @import("../../app.zig").App;
const sub_tabs = @import("../../core/widget/sub_tabs.zig");
const GrpcScriptStage = @import("grpc_section.zig").GrpcScriptStage;
const find = @import("../../core/widget/find.zig");
const fonts = @import("../../core/theme/fonts.zig");

const MONO = fonts.mono;

// The gRPC Scripts tab: three JavaScript hooks. Before Invoke reuses the pre editor, On Message the
// msg editor, After Response the post editor (a stage bar swaps which one shows).
const Pick = struct { app: *App, stage: GrpcScriptStage };

fn select_stage(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    p.app.grpc_script_stage = p.stage;
}

fn focus_before(app: *App) void {
    app.editors.focus(.pre);
}
fn focus_message(app: *App) void {
    app.editors.focus(.msg);
}
fn focus_after(app: *App) void {
    app.editors.focus(.post);
}

const stages = [_]GrpcScriptStage{ .before, .message, .after };

pub fn view(f: *Frame, app: *App) *Node {
    return zigui.col(.{ .grow = 1 }, &.{ stage_bar(f, app), editor(f, app) });
}

fn stage_bar(f: *Frame, app: *App) *Node {
    var items: [stages.len]sub_tabs.Item = undefined;
    for (stages, 0..) |s, i| {
        const p = f.arena.create(Pick) catch unreachable;
        p.* = .{ .app = app, .stage = s };
        items[i] = .{ .label = s.label(), .active = app.grpc_script_stage == s, .on_click = select_stage, .ctx = p };
    }
    return sub_tabs.view(f, f.arena.dupe(sub_tabs.Item, &items) catch &.{});
}

fn editor(f: *Frame, app: *App) *Node {
    const stage = app.grpc_script_stage;
    const state = switch (stage) {
        .before => &app.editors.pre,
        .message => &app.editors.msg,
        .after => &app.editors.post,
    };
    const target: find.Target = switch (stage) {
        .before => .pre,
        .message => .msg,
        .after => .post,
    };
    const which: Editors.Which = switch (stage) {
        .before => .pre,
        .message => .msg,
        .after => .post,
    };
    const on_focus = switch (stage) {
        .before => zigui.on(App, focus_before),
        .message => zigui.on(App, focus_message),
        .after => zigui.on(App, focus_after),
    };
    const ed = zigui.textarea(state, .{
        .label = switch (stage) {
            .before => "Before Invoke script",
            .message => "On Message script",
            .after => "After Response script",
        },
        .span_fn = app.editors.highlight(which, .js, f.theme),
        .grow = 1,
        .bordered = false,
        .wrap = app.settings.word_wrap,
        .font_family = MONO,
        .line_numbers = true,
        .code_edits = true,
        .comments = code_editor.C_COMMENTS,
        .folding = true,
        .match_ranges = find.ranges_for(app, target),
        .active_match = find.active_for(app, target),
        .on_focus = on_focus,
        .caret_out = &app.completion.caret,
        .completion = &app.completion.nav,
        .snippet = &app.completion.snip,
    });
    if (find.editor_bar(f, app, target)) |b| return zigui.col(.{ .grow = 1 }, &.{ b, ed });
    return ed;
}
