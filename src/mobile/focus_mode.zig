// Focus mode: while a code editor (a script, a raw or JSON body, a GraphQL query or its
// variables, a socket message) types with the soft keyboard up and little room is left above
// the keyboard, the page chrome around it (the bar, the URL, the section tabs) slides away and
// the editor takes the room, under one compact bar naming where it is with a Done that puts the
// keyboard away. The keyboard going down brings the chrome back the same way. The room alone
// decides, in any orientation.

const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const color_maps = @import("../core/theme/color_maps.zig");
const App = @import("../app.zig").App;

const Frame = zigui.Frame;
const Node = zigui.Node;

// Below this much room over the keyboard the chrome gives its share to the editor.
const ROOM_MAX: f32 = 420;
const SLIDE_S: f64 = 0.2;
pub const BAR_H: f32 = 44;

var on = false;
var from: f32 = 0; // where the slide began
var t0: f64 = 0;
var shown: f32 = 0; // 0 chrome, 1 focus; eased

// The pieces that slide away, each measured while it shows in full.
pub const Part = enum { page_bar, url, stale, sections, stages, pane_bar, gql_tabs };
var heights = std.enums.EnumArray(Part, [4]f32).initFill(.{ 0, 0, 0, 0 });

// Once a frame, before the body: where the slide stands.
pub fn update(f: *Frame, app: *App) void {
    const kbd = zigui.keyboard_inset();
    const room = f.size.height - kbd - f.body.origin.y;
    // Android for now: iOS keeps its bar and puts Done in the keyboard's own toolbar.
    const android = comptime builtin.abi.isAndroid();
    const typing = zigui.code_editor_focused() and editor_name(app) != null;
    const want = android and typing and kbd > 0 and room < ROOM_MAX;
    if (want != on) {
        on = want;
        from = shown;
        t0 = f.time;
    }
    const k: f32 = @floatCast(std.math.clamp((f.time - t0) / SLIDE_S, 0, 1));
    // Emphasized decelerate in, emphasized accelerate out, both at the panel's top rate.
    shown = if (on)
        from + (1 - from) * zigui.kit.motion.cubic_bezier(.{ 0.1, 0.7, 0.1, 1 }, k)
    else
        from * (1 - zigui.kit.motion.cubic_bezier(.{ 0.3, 0, 0.8, 0.2 }, k));
    if (k < 1) zigui.animate_motion();
    std.debug.assert(shown >= 0 and shown <= 1);
}

// How far focus mode is in, 0..1.
pub fn amount() f32 {
    return shown;
}

// `child`, sliding up out of its own band as focus mode comes in. Its height is taken while it
// shows in full, so the band closes from there.
pub fn collapse(part: Part, child: *Node) *Node {
    const rect = heights.getPtr(part);
    if (shown <= 0) return zigui.col(.{ .shrink = 0, .rect_out = rect }, &.{child});
    const h = rect[3];
    return zigui.col(.{ .height = h * (1 - shown), .shrink = 0, .clip = true, .justify = .flex_end }, &.{
        zigui.col(.{ .height = h, .shrink = 0 }, &.{child}),
    });
}

// The compact bar over the editor, coming in as the chrome goes: where you are, and Done.
// `top` is the corner radius (left, right) of the card it tops, so it reads as the card's own
// top; zero on a page that fills the screen.
pub fn bar(f: *Frame, app: *App, top: [2]f32) ?*Node {
    std.debug.assert(top[0] >= 0 and top[1] >= 0);
    if (shown <= 0) return null;
    const t = f.theme;
    const name = editor_name(app) orelse last_name; // the slide out after Done still names it
    const req = request_name(app);
    const label = if (req.len > 0)
        std.fmt.allocPrint(f.arena, "{s} \u{00b7} {s}", .{ name, req }) catch name
    else
        name;
    const row = zigui.row(.{
        .height = BAR_H,
        .shrink = 0,
        .cross = .center,
        .pad = .{ .px = 16 },
        .gap = .{ .px = 12 },
        .bg = zigui.mix(t.background, t.foreground, 0.05),
        .radii = .{ top[0], top[1], 0, 0 }, // the editor carries on square under it
    }, &.{
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(label, .{
            .size = 14,
            .weight = .semi_bold,
            .color = t.foreground,
            .truncate = true,
        })}),
        stale_tag(f, app),
        done_button(f, app),
    });
    return zigui.col(.{ .height = BAR_H * shown, .shrink = 0, .clip = true, .justify = .flex_end }, &.{row});
}

// The draft's warning the hidden card gives, kept in sight while focus mode hides the card.
fn stale_tag(f: *Frame, app: *App) *Node {
    if (!app.editors.loaded_stale) return zigui.col(.{}, &.{});
    const warn = color_maps.warn(f.theme);
    return zigui.row(.{ .gap = .{ .px = 4 }, .cross = .center, .shrink = 0 }, &.{
        zigui.icon(.warning, .{ .size = 14, .color = warn }),
        zigui.text("Changed on disk", .{ .size = 13, .weight = .semi_bold, .color = warn }),
    });
}

// Done, while an editor holds the focus (the bar sliding out after it has none keeps its place).
fn done_button(f: *Frame, app: *App) *Node {
    const t = f.theme;
    // The editor's own state: a press that carries it keeps the editor's focus.
    const editor = focused_editor(app) orelse return zigui.col(.{}, &.{});
    return zigui.row(.{
        .height = 36,
        .pad = .{ .px = 12 },
        .radius = 18,
        .cross = .center,
        .hover_bg = zigui.mix(t.background, t.primary, 0.16),
        .on_click = done,
        .click_ctx = @ptrCast(editor),
        .semantics = &.{ .role = .button, .label = "Done" },
    }, &.{zigui.text("Done", .{ .size = 14, .weight = .semi_bold, .color = t.primary })});
}

fn done(ctx: ?*anyopaque) void {
    _ = ctx;
    zigui.hide_keyboard(); // the editor keeps its focus and caret; a tap raises the keyboard
}

var last_name: []const u8 = "Editor";

// The focused code editor's name, or null when none holds the focus.
fn editor_name(app: *App) ?[]const u8 {
    const ed = app.editors;
    const name: []const u8 = if (ed.pre.focused)
        "Pre-request"
    else if (ed.post.focused)
        "Post-response"
    else if (ed.gqlvars.focused)
        "Variables"
    else if (ed.msg.focused)
        "Message"
    else if (ed.body.focused)
        (if (ed.protocol == .graphql) "Query" else "Body")
    else
        return null;
    last_name = name;
    return name;
}

fn focused_editor(app: *App) ?*zigui.kit.textarea.TextAreaState {
    const ed = app.editors;
    inline for (.{ &ed.pre, &ed.post, &ed.gqlvars, &ed.msg, &ed.body }) |st| {
        if (st.focused) return st;
    }
    return null;
}

fn request_name(app: *App) []const u8 {
    if (app.tabs.len == 0 or app.active_tab >= app.tabs.len) return "";
    return app.tabs[app.active_tab].title;
}
