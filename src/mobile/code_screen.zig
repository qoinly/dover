// The phone's Code page, pushed from the request screen's bar: the request as client code in
// a language picked from the same list as the desktop's Code Snippet modal. The language row
// opens the platform's menu (a pull-down on iOS, a sheet on Android); the snippet sits in a
// read-only, scrolling mono editor, with Copy and Share under it.
const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const code_snippet = @import("../modules/request/code_snippet.zig");
const overlay = @import("../core/shell/overlay.zig");
const workbench = @import("../modules/request/workbench.zig");
const model = @import("../model/root.zig");
const fonts = @import("../core/theme/fonts.zig");
const haptic = @import("haptic.zig");

pub const ROUTE = "code";
pub const TITLE = "Code";

const is_cupertino = builtin.os.tag == .ios;
// The page's side edge, the list section's on either platform.
const EDGE: f32 = 16;
const CODE_SIZE: f32 = if (is_cupertino) 13 else 14;

// The request screen's bar button that opens this page.
pub fn bar_action(app: *App, comptime open: fn (*App) void) zigui.adaptive.BarAction {
    return .{ .icon = .code, .label = "Code", .on_click = zigui.on(App, open), .ctx = app };
}

pub fn opened(app: *App) void {
    code_snippet.prepare(app);
}

pub fn view(f: *Frame, app: *App, tab: model.Tab) *Node {
    const t = f.theme;
    workbench.prepare(f, app, tab); // the editors hold this request, as on its own screen
    code_snippet.refresh(f, app);
    const s = &app.code_snippet;
    return zigui.col(.{ .grow = 1, .bg = zigui.adaptive.list_background() }, &.{
        zigui.adaptive.list_section(.{ .first = true, .divider_inset = EDGE }, &.{
            zigui.adaptive.list_tile(.{
                .title = "Language",
                .value = code_snippet.lang_label(app),
                .navigates = true,
                .on_click = zigui.on(App, pick_lang),
                .rect_out = &s.lang_rect,
                .ctx = app,
            }),
        }),
        zigui.col(.{ .height = 12, .shrink = 0 }, &.{}),
        zigui.row(.{ .grow = 1, .basis = 0 }, &.{
            zigui.col(.{ .width = EDGE, .shrink = 0 }, &.{}),
            zigui.col(.{
                .grow = 1,
                .min_width = 0,
                // The editor paints the page's background: the card takes that fill too, so
                // only its outline marks the code off.
                .radius = if (is_cupertino) 12 else 16,
                .bg = t.background,
                .border = t.border,
                .border_width = 1,
                .pad = .{ .px = 4 },
            }, &.{
                zigui.textarea(&s.editor, .{
                    .label = "Code snippet",
                    .span_fn = code_snippet.spans_in_view,
                    .ctx = app,
                    .grow = 1,
                    .bordered = false,
                    .read_only = true,
                    .wrap = true,
                    .font_family = fonts.mono,
                    .font_size = CODE_SIZE,
                }),
            }),
            zigui.col(.{ .width = EDGE, .shrink = 0 }, &.{}),
        }),
        zigui.row(.{ .shrink = 0, .gap = .{ .px = 12 }, .pad = .{ .px = EDGE } }, &.{
            zigui.col(.{ .grow = 1, .basis = 0 }, &.{
                action("Copy", .prominent, zigui.on(App, copy), app),
            }),
            zigui.col(.{ .grow = 1, .basis = 0 }, &.{
                action("Share", .gray, zigui.on(App, share), app),
            }),
        }),
        zigui.col(.{ .height = if (is_cupertino) 0 else 8, .shrink = 0 }, &.{}),
    });
}

fn action(label: []const u8, style: zigui.adaptive.ButtonStyle, click: anytype, app: *App) *Node {
    return zigui.adaptive.button(.{
        .label = label,
        .style = style,
        .fill = true,
        .size = .large,
        .on_click = click,
        .ctx = app,
    });
}

fn pick_lang(app: *App) void {
    haptic.select();
    overlay.open_code_lang(app);
}

fn copy(app: *App) void {
    haptic.select();
    code_snippet.copy_code(app);
}

fn share(app: *App) void {
    const code = code_snippet.snippet(app);
    if (code.len == 0) return;
    zigui.napi.links.share_text(code);
}
