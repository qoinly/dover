const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const ta = zigui.kit.textarea;
const code_editor = @import("../../core/widget/code_editor.zig");
const select_field = @import("../../core/widget/select_field.zig");
const kv_editor = @import("../../core/widget/kv_editor.zig");
const overlay = @import("../../core/shell/overlay.zig");
const find = @import("../../core/widget/find.zig");

const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;

fn focus_body(app: *App) void {
    app.editors.focus(.body);
}

pub fn view(f: *Frame, app: *App, req: *const model.Request) *Node {
    _ = req; // body kind, content and form rows live on app.editors
    if (is_touch) return touch_view(f, app);
    return zigui.col(.{ .grow = 1 }, &.{
        type_row(f, app, app.editors.body_kind), // draft kind (from the type menu)
        area(f, app),
    });
}

fn type_row(f: *Frame, app: *App, kind: model.Body.Kind) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        zigui.row(.{ .height = 44, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, &.{
            zigui.text("Type", .{ .size = 12, .muted = true }),
            select_field.view(f, model.Body.kind_label(kind), .{
                .width = 176,
                .rect_out = &app.req_body_rect,
                .on_click = zigui.on(App, overlay.open_req_body),
                .click_ctx = app,
            }),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn area(f: *Frame, app: *App) *Node {
    switch (app.editors.body_kind) {
        .none => return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center }, &.{
            zigui.text("This request has no body.", .{ .size = 13, .muted = true }),
        }),
        .form => return kv_editor.view(f, app, &app.editors.form_set, .{ .set_index = 2 }),
        .multipart => return kv_editor.view(f, app, &app.editors.form_set, .{ .set_index = 2, .multipart = true, .value_placeholder = "Value" }),
        .json, .raw => return code(f, app),
    }
}

fn code(f: *Frame, app: *App) *Node {
    std.debug.assert(app.editors.body_kind == .json or app.editors.body_kind == .raw);
    const notes = app.editors.body_kind == .json and app.settings.json_comments;
    const span_fn: ?ta.SpanFn = if (app.editors.body_kind == .json)
        app.editors.highlight(.body, if (notes) .jsonc else .json, f.theme)
    else
        null;
    const ed = zigui.textarea(&app.editors.body, .{
        .label = "Request body",
        .span_fn = span_fn,
        .grow = 1, // fill under the type row (no stale-rect one-frame lag)
        .bordered = false,
        .wrap = app.settings.word_wrap,
        .line_numbers = true,
        .code_edits = true,
        // Only where notes are taken out before sending; otherwise they would go out as typed.
        .comments = if (notes) code_editor.C_COMMENTS else .{},
        .folding = true,
        .match_ranges = find.ranges_for(app, .body),
        .active_match = find.active_for(app, .body),
        .font_family = MONO,
        .on_focus = zigui.on(App, focus_body),
        // {{var}} / {{$fn}} completion: the textarea reports its caret + routes the popup
        // nav keys; var_complete fills the list from the resolved variables.
        .caret_out = &app.var_complete.caret,
        .completion = &app.var_complete.nav,
    });
    if (find.editor_bar(f, app, .body)) |b| return zigui.col(.{ .grow = 1 }, &.{ b, ed });
    return ed;
}

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const is_cupertino = builtin.os.tag == .ios;
const EDGE: f32 = 16;
// The section tabs pad 16 under them; iOS adds 20 more as its forms do, Android none (the
// card is a flush section, so material adds nothing of its own above it).
const PAGE_TOP: f32 = if (is_cupertino) 20 else 0;
// The code panel: iOS's 16pt card corner, or M3's 12dp. The layout clips square and the
// editor fills square, so the editor sits inside a panel of its own color, far enough in
// that its corners clear the curve (a radius r needs about r * (1 - 1/sqrt 2): 5 for 16, 4
// for 12). Its foot ends 12 above the floating buttons (App.fab_room, from the shell), where
// the last lines and the panel's corner would sit under them, and 16 above the edge where
// none float (two panes).
const PANEL_RADIUS: f32 = if (is_cupertino) 16 else 12;
const PANEL_INSET: f32 = if (is_cupertino) 5 else 4;
const PANEL_FOOT: f32 = 16; // under the panel where nothing floats; clear of the FAB, 12 above it
// The kind row's trailing glyph: iOS's pop-up chevron, or the dropdown arrow Material puts
// on a menu field.
const KIND_GLYPH: zigui.Icon = if (is_cupertino) .chevron_up_down else .chevron_down;
const KIND_GLYPH_SIZE: f32 = if (is_cupertino) 16 else 20;
const NOTE_TITLE: f32 = if (is_cupertino) 17 else 16;
const NOTE_TEXT: f32 = if (is_cupertino) 15 else 14;

// Touch: the kind as a row that says what goes on the wire (its Content-Type) and opens the
// platform menu, then the body itself: a code panel, the form's fields, or a note.
fn touch_view(f: *Frame, app: *App) *Node {
    const kind = app.editors.body_kind;
    const below: *Node = switch (kind) {
        .none => none_note(f),
        // The editor paints its own fill over a border, so the hairline is a 1pt ring of
        // border color around a clipped panel.
        .json, .raw => inset(EDGE, 16, EDGE, panel_foot(app), true, zigui.col(.{
            .grow = 1,
            .radius = PANEL_RADIUS,
            .pad = .{ .px = 1 },
            .bg = f.theme.border,
        }, &.{zigui.col(.{
            .grow = 1,
            .radius = PANEL_RADIUS - 1,
            .pad = .{ .px = PANEL_INSET },
            .bg = f.theme.background,
            .clip = true,
        }, &.{code(f, app)})})),
        .form => kv_editor.view(f, app, &app.editors.form_set, .{
            .set_index = 2,
            .mobile = true,
            .add_label = "Add Field",
            .title = "Fields",
        }),
        .multipart => kv_editor.view(f, app, &app.editors.form_set, .{
            .set_index = 2,
            .multipart = true,
            .mobile = true,
            .value_placeholder = "Value",
            .add_label = "Add Part",
            .title = "Parts",
        }),
    };
    const grows = kind != .none;
    return zigui.col(.{ .grow = 1 }, &.{
        inset(0, PAGE_TOP, 0, 0, false, kind_card(f, app)),
        zigui.col(.{ .grow = if (grows) 1 else 0, .basis = if (grows) 0 else null }, &.{below}),
    });
}

fn panel_foot(app: *App) f32 {
    std.debug.assert(app.fab_room >= 0);
    std.debug.assert(PANEL_FOOT > 0);
    return if (app.fab_room > 0) app.fab_room + 12 else PANEL_FOOT;
}

const KindLook = struct { color: zigui.Rgba, wire: []const u8 };

// Each kind's tile color (iOS system orange, blue, purple; gray for none and raw) and the
// Content-Type it puts on the wire.
fn look(k: model.Body.Kind) KindLook {
    return switch (k) {
        .none => .{ .color = gray, .wire = "Nothing is sent" },
        .json => .{ .color = rgb(1.0, 0.58, 0.0), .wire = "application/json" },
        .form => .{ .color = rgb(0.0, 0.48, 1.0), .wire = "application/x-www-form-urlencoded" },
        .multipart => .{ .color = rgb(0.69, 0.32, 0.87), .wire = "multipart/form-data" },
        .raw => .{ .color = gray, .wire = "text/plain" },
    };
}

const gray = rgb(0.56, 0.56, 0.58);
fn rgb(r: f32, g: f32, b: f32) zigui.Rgba {
    return .{ .r = r, .g = g, .b = b, .a = 1 };
}

// One raised row: the kind's colored glyph, its name, the Content-Type it sends, and the
// pop-up chevron. Its frame anchors the menu.
fn kind_card(f: *Frame, app: *App) *Node {
    const k = app.editors.body_kind;
    const l = look(k);
    const row = zigui.adaptive.list_tile(.{
        .title = model.Body.kind_label(k),
        .subtitle = l.wire,
        .icon = overlay.body_icon(k),
        .icon_color = l.color,
        .trailing = zigui.icon(KIND_GLYPH, .{ .size = KIND_GLYPH_SIZE, .color = f.theme.muted_foreground }),
        .on_click = zigui.on(App, overlay.open_req_body),
        .ctx = app,
        .rect_out = &app.req_body_rect,
    });
    return zigui.adaptive.list_section(.{ .first = true, .flush = true, .raised = true }, &.{row});
}

fn none_note(f: *Frame) *Node {
    const t = f.theme;
    return inset(24, 36, 24, 12, false, zigui.col(.{ .cross = .center, .gap = .{ .px = 6 } }, &.{
        zigui.text("No body", .{ .size = NOTE_TITLE, .weight = .semi_bold, .color = t.foreground }),
        zigui.text("Pick JSON, a form or raw text to send one.", .{ .size = NOTE_TEXT, .color = t.muted_foreground }),
    }));
}

// Margins around one child, from spacers: the layout's padding is one value for every side.
// `grow`: the child fills the height left (the code panel); the card and the note keep theirs.
fn inset(l: f32, t: f32, r: f32, b: f32, grow: bool, child: *Node) *Node {
    std.debug.assert(l >= 0);
    std.debug.assert(r >= 0);
    std.debug.assert(t >= 0);
    std.debug.assert(b >= 0);
    const g: f32 = if (grow) 1 else 0;
    return zigui.col(.{ .grow = g }, &.{
        zigui.col(.{ .height = t, .shrink = 0 }, &.{}),
        zigui.row(.{ .grow = g }, &.{
            zigui.col(.{ .width = l, .shrink = 0 }, &.{}),
            zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{child}),
            zigui.col(.{ .width = r, .shrink = 0 }, &.{}),
        }),
        zigui.col(.{ .height = b, .shrink = 0 }, &.{}),
    });
}
