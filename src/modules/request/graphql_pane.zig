const std = @import("std");
const focus_mode = @import("../../mobile/focus_mode.zig");
const request_panel = @import("request_panel.zig");
const Editors = @import("Editors.zig");
const builtin = @import("builtin");
const zigui = @import("zigui");
const code_editor = @import("../../core/widget/code_editor.zig");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const fonts = @import("../../core/theme/fonts.zig");
const find = @import("../../core/widget/find.zig");
const sub_tabs = @import("../../core/widget/sub_tabs.zig");
const kv_editor = @import("../../core/widget/kv_editor.zig");
const headers = @import("headers.zig");
const auth = @import("auth.zig");
const scripts = @import("scripts.zig");
const graphql_docs = @import("graphql_docs.zig");
const fragments_editor = @import("fragments_editor.zig");
const gql = @import("../../net/graphql.zig");
const GraphQLSection = @import("graphql_section.zig").GraphQLSection;

// The request pane for a GraphQL operation. The endpoint lives in the URL bar; the Query tab stacks
// the query editor over a shorter variables editor (GraphiQL-style). Headers/Auth/Scripts reuse the
// HTTP editors: the operation is sent as an HTTP POST of the {query, variables, operationName}
// envelope (assembled in net/http/builder).

const MONO = fonts.mono;

pub fn view(f: *Frame, app: *App, req: *const model.Request) *Node {
    return zigui.col(.{ .grow = 1 }, &.{
        focus_mode.collapse(.gql_tabs, sub_tabs.view(f, section_items(f, app))),
        zigui.col(.{ .grow = 1 }, &.{content(f, app, req)}),
    });
}

const graphql_sections = [_]GraphQLSection{ .query, .docs, .files, .headers, .auth, .scripts };

const Pick = struct { app: *App, section: GraphQLSection };

fn select_section(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    p.app.graphql_section = p.section;
}

fn content(f: *Frame, app: *App, req: *const model.Request) *Node {
    return switch (app.graphql_section) {
        .query => query_editor(f, app),
        .docs => graphql_docs.view(f, app),
        .files => files_view(f, app),
        .headers => headers.view(f, app, req),
        .auth => auth.view(f, app, req),
        .scripts => scripts.view(f, app, req),
    };
}

// The Files tab: file uploads for a mutation (GraphQL multipart request spec). Each row names a
// variable and picks a file; at send the request switches to multipart with those files attached.
fn files_view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const note = zigui.row(.{ .height = 34, .cross = .center, .gap = .{ .px = 6 }, .pad = .{ .px = 12 } }, &.{
        zigui.icon(.info, .{ .size = 13, .color = t.muted_foreground }),
        zigui.text("Attach a file to an Upload variable. The variable is sent as null and the file rides alongside.", .{ .size = 12, .muted = true }),
    });
    return zigui.col(.{ .grow = 1 }, &.{
        note,
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        kv_editor.view(f, app, &app.editors.uploads_set, .{ .set_index = 3, .files_only = true, .key_placeholder = "variable" }),
    });
}

fn section_items(f: *Frame, app: *App) []const sub_tabs.Item {
    var items: [graphql_sections.len]sub_tabs.Item = undefined;
    const header_n = request_panel.filled_count(&app.editors.header_set);
    std.debug.assert(header_n == null or header_n.? <= app.editors.header_set.count);
    std.debug.assert(items.len > 0);
    for (graphql_sections, 0..) |s, i| {
        const p = f.arena.create(Pick) catch unreachable;
        p.* = .{ .app = app, .section = s };
        items[i] = .{
            .label = s.label(),
            .count = if (s == .headers) header_n else null,
            .filled = section_filled(s, app.editors),
            .active = app.graphql_section == s,
            .on_click = select_section,
            .ctx = p,
        };
    }
    return f.arena.dupe(sub_tabs.Item, &items) catch &.{};
}

// What the editors hold now, not the saved request, so an edit marks its tab as it is made.
fn section_filled(s: GraphQLSection, ed: *const Editors) bool {
    const on = switch (s) {
        .query => ed.body.buf.slice().len > 0,
        .docs => false,
        .files => request_panel.filled_rows(&ed.uploads_set) > 0,
        .headers => request_panel.filled_rows(&ed.header_set) > 0,
        .auth => ed.auth_kind.sets_own() or ed.gqlinit.slice().len > 0,
        .scripts => ed.pre.buf.slice().len > 0 or ed.post.buf.slice().len > 0,
    };
    std.debug.assert(!on or s != .docs);
    std.debug.assert(!on or s != .auth or ed.auth_kind.sets_own() or ed.gqlinit.slice().len > 0);
    return on;
}

const HEADER_H: f32 = 30;
const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const VARS_MIN: f32 = 60;
const QUERY_MIN: f32 = 80;

fn open_fragments(app: *App) void {
    fragments_editor.open(app);
}

// A quiet button in the Variables header that opens the collection's shared fragments library.
fn fragments_button(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 5 },
        .pad = .{ .px = 8 },
        .radius = 6,
        .on_click = zigui.on(App, open_fragments),
        .click_ctx = app,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
    }, &.{
        zigui.icon(.braces, .{ .size = 13, .color = t.muted_foreground }),
        zigui.text("Fragments", .{ .size = 12, .color = t.muted_foreground }),
    });
}

// The header's room right of Fragments still toggles, so the tap target spans the row.
fn toggle_rest(app: *App) *Node {
    return zigui.row(.{ .grow = 1, .height = HEADER_H, .on_click = zigui.on(App, toggle_vars), .click_ctx = app }, &.{});
}

fn focus_query(app: *App) void {
    app.editors.focus(.body);
}
fn focus_vars(app: *App) void {
    app.editors.focus(.gqlvars);
}
fn toggle_vars(app: *App) void {
    app.graphql_vars_open = !app.graphql_vars_open;
}
// The drawer handle reports window-space y; the variables editor height is the container's bottom
// minus that y (minus the header), clamped so neither the query nor the drawer collapses away.
fn resize_vars(app: *App, _: f32, y: f32) void {
    const top = app.graphql_pane_rect[1];
    const h = app.graphql_pane_rect[3];
    const bottom = top + h;
    app.graphql_vars_h = std.math.clamp(bottom - y - HEADER_H, VARS_MIN, @max(VARS_MIN, h - QUERY_MIN));
}

// The query editor (reuses the body buffer, GraphQL-highlighted) over a collapsible, resizable
// Variables drawer (GraphiQL-style): collapsed by default so the query gets the full height; the
// header toggles it, the handle above resizes it.
fn query_editor(f: *Frame, app: *App) *Node {
    const t = f.theme;
    // Structural syntax check: underline the offending token with a red wave; hovering it reveals
    // the message (line:col + reason). No always-on strip: the squiggle carries the "where".
    const serr = gql.syntax_error(app.editors.body.buf.slice());
    var err_ranges: []const [2]u32 = &.{};
    var err_messages: []const []const u8 = &.{};
    if (serr) |e| {
        if (f.arena.alloc([2]u32, 1)) |er| {
            er[0] = .{ e.offset, e.offset + e.len };
            err_ranges = er;
        } else |_| {}
        if (f.arena.alloc([]const u8, 1)) |em| {
            em[0] = std.fmt.allocPrint(f.arena, "{s}  (Ln {d}, Col {d})", .{ e.msg, e.line, e.col }) catch e.msg;
            err_messages = em;
        } else |_| {}
    }
    const query_ed = zigui.textarea(&app.editors.body, .{
        .label = "GraphQL query",
        .span_fn = app.editors.highlight(.body, .gql, f.theme),
        .grow = 1,
        .bordered = false,
        .wrap = app.settings.word_wrap,
        .line_numbers = true,
        .code_edits = true,
        .comments = code_editor.GQL_COMMENTS,
        .font_family = MONO,
        .match_ranges = find.ranges_for(app, .body),
        .active_match = find.active_for(app, .body),
        .error_ranges = err_ranges,
        .error_messages = err_messages,
        .caret_out = &app.gql_complete.caret,
        .completion = &app.gql_complete.nav,
        .on_focus = zigui.on(App, focus_query),
    });
    const query_node = if (find.editor_bar(f, app, .body)) |b| zigui.col(.{ .grow = 1 }, &.{ b, query_ed }) else query_ed;

    const open = app.graphql_vars_open;
    const chev: zigui.Icon = if (open) .chevron_down else .chevron_right;
    const toggle = zigui.row(.{
        .grow = if (is_mobile) 0 else 1,
        .cross = .center,
        .gap = .{ .px = 6 },
        .on_click = zigui.on(App, toggle_vars),
        .click_ctx = app,
    }, &.{
        zigui.icon(chev, .{ .size = 14, .color = t.muted_foreground }),
        zigui.text("Variables (JSON)", .{ .size = 12, .muted = true }),
    });
    // A phone's Send button floats over the bottom-right corner: Fragments sits by the label.
    const header = zigui.row(.{
        .height = HEADER_H,
        .cross = .center,
        .pad = .{ .px = 12 },
        .gap = .{ .px = if (is_mobile) 12 else 0 },
    }, if (is_mobile) &.{ toggle, fragments_button(f, app), toggle_rest(app) } else &.{ toggle, fragments_button(f, app) });

    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .grow = 1 }, &.{query_node})) catch {};
    // A draggable handle above the header resizes the drawer; a plain divider when collapsed.
    if (open)
        kids.append(f.arena, zigui.resize_handle(.{ .orientation = .vertical, .on_drag = zigui.on_drag(App, resize_vars) })) catch {}
    else
        kids.append(f.arena, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
    kids.append(f.arena, header) catch {};
    if (open) {
        const vars_ed = zigui.textarea(&app.editors.gqlvars, .{
            .label = "GraphQL variables",
            .span_fn = app.editors.highlight(.gqlvars, .json, f.theme),
            .grow = 1,
            .bordered = false,
            .wrap = app.settings.word_wrap,
            .line_numbers = true,
            .code_edits = true,
            .font_family = MONO,
            .on_focus = zigui.on(App, focus_vars),
        });
        // Cap the drawer so the query always keeps at least QUERY_MIN even when the pane shrinks
        // underneath (e.g. the response pane auto-expands after a send).
        const pane_h = app.graphql_pane_rect[3];
        const max_vars = if (pane_h > 0) @max(VARS_MIN, pane_h - HEADER_H - QUERY_MIN) else app.graphql_vars_h;
        const vars_h = @min(app.graphql_vars_h, max_vars);
        kids.append(f.arena, zigui.col(.{ .height = vars_h, .shrink = 0, .clip = true }, &.{
            zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
            zigui.col(.{ .grow = 1 }, &.{vars_ed}),
        })) catch {};
    }
    const inner = zigui.col(.{ .grow = 1, .rect_out = &app.graphql_pane_rect }, kids.toOwnedSlice(f.arena) catch &.{});
    // A multi-operation document needs an operationName; offer a picker for it above the query. (The
    // subscription transport picker lives compactly in the URL bar row, not here.)
    const names = gql.operation_names(f.arena, app.editors.body.buf.slice()) catch &.{};
    if (names.len >= 2) return zigui.col(.{ .grow = 1 }, &.{ op_bar(f, app, names), inner });
    return inner;
}

const OpPick = struct { app: *App, name: []const u8 };
fn pick_op(p: *OpPick) void {
    p.app.editors.set_gql_operation(p.name);
}

// A chip row to choose which named operation runs; the pick feeds operationName. Active = the user's
// pick, or the first operation by default (which is also what the send envelope defaults to).
fn op_bar(f: *Frame, app: *App, names: []const []const u8) *Node {
    const t = f.theme;
    const cur = app.editors.gql_operation_str();
    var active: []const u8 = names[0];
    for (names) |n| if (std.mem.eql(u8, n, cur)) {
        active = n;
    };
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.text("Operation", .{ .size = 11, .color = t.muted_foreground })) catch {};
    for (names) |n| {
        const on = std.mem.eql(u8, n, active);
        const p = f.arena.create(OpPick) catch continue;
        p.* = .{ .app = app, .name = n };
        kids.append(f.arena, zigui.row(.{
            .height = 24,
            .cross = .center,
            .pad = .{ .px = 10 },
            .radius = 6,
            .bg = if (on) zigui.mix(t.background, t.primary, 0.16) else t.background,
            .on_click = zigui.on(OpPick, pick_op),
            .click_ctx = p,
        }, &.{
            zigui.text(n, .{ .size = 11, .weight = if (on) .semi_bold else .normal, .color = if (on) t.primary else t.muted_foreground }),
        })) catch {};
    }
    return zigui.col(.{}, &.{
        zigui.row(.{ .height = 34, .cross = .center, .gap = .{ .px = 6 }, .pad = .{ .px = 12 } }, kids.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}
