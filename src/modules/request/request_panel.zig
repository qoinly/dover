const std = @import("std");
const focus_mode = @import("../../mobile/focus_mode.zig");
const Editors = @import("Editors.zig");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const Section = @import("section.zig").Section;
const breadcrumb = @import("breadcrumb.zig");
const url_bar = @import("url_bar.zig");
const grpc_pane = @import("grpc_pane.zig");
const ws_pane = @import("ws_pane.zig");
const graphql_pane = @import("graphql_pane.zig");
const sub_tabs = @import("../../core/widget/sub_tabs.zig");
const params = @import("params.zig");
const headers = @import("headers.zig");
const kv_editor = @import("../../core/widget/kv_editor.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const body = @import("body.zig");
const auth = @import("auth.zig");
const scripts = @import("scripts.zig");

const sections = [_]Section{ .params, .headers, .body, .auth, .scripts };

const Pick = struct { app: *App, section: Section };

fn select_section(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    p.app.request_section = p.section;
    p.app.request_addon_tab = false;
}

const addon = @import("addon");

fn select_addon_tab(app: *App) void {
    app.request_addon_tab = true;
}

// The request pane: breadcrumb over the URL bar over the sub-tab header over the
// active section's content (KV grid / body / auth / scripts).
pub fn view(f: *Frame, app: *App, tab: model.Tab) *Node {
    const req = tab.request orelse return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{});
    // gRPC has its own pane (proto loader + service/method + message), not the HTTP sub-tabs.
    if (app.editors.protocol == .grpc) {
        return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{
            breadcrumb.view(f, app, tab),
            url_bar.view(f, app, tab),
            zigui.col(.{ .grow = 1 }, &.{grpc_pane.view(f, app, req)}),
        });
    }
    // WebSocket: Message composer + Headers/Auth for the handshake (no HTTP verb/params/body tabs).
    if (app.editors.protocol == .websocket) {
        return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{
            breadcrumb.view(f, app, tab),
            url_bar.view(f, app, tab),
            zigui.col(.{ .grow = 1 }, &.{ws_pane.view(f, app, req)}),
        });
    }
    // GraphQL: query + variables editors (GraphiQL-style), plus Headers/Auth/Scripts.
    if (app.editors.protocol == .graphql) {
        return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{
            breadcrumb.view(f, app, tab),
            url_bar.view(f, app, tab),
            zigui.col(.{ .grow = 1 }, &.{graphql_pane.view(f, app, req)}),
        });
    }
    return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{
        breadcrumb.view(f, app, tab),
        url_bar.view(f, app, tab),
        sub_tabs.view(f, section_items(f, app)),
        zigui.col(.{ .grow = 1 }, &.{content(f, app, req)}),
    });
}

// The section header + active section editor for the mobile request screen (the mobile
// shell supplies the breadcrumb/URL header + Send bar around this). Reuses the same
// sub-tabs + section content as the desktop pane, minus the desktop URL bar/breadcrumb.
pub fn mobile_sections(f: *Frame, app: *App, tab: model.Tab) *Node {
    const req = tab.request orelse return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{});
    if (app.editors.protocol == .grpc) return zigui.col(.{ .grow = 1 }, &.{grpc_pane.view(f, app, req)});
    if (app.editors.protocol == .websocket) return zigui.col(.{ .grow = 1 }, &.{ws_pane.view(f, app, req)});
    if (app.editors.protocol == .graphql) return zigui.col(.{ .grow = 1 }, &.{graphql_pane.view(f, app, req)});
    return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{
        focus_mode.collapse(.sections, mobile_segmented(f, app)),
        zigui.col(.{ .grow = 1, .basis = 0 }, &.{mobile_content(f, app, req)}),
    });
}

// The active section's editor for the mobile screen. Params/Headers use the touch
// kv-editor under an uppercase section label; Body/Auth/Scripts reuse the
// desktop editors (already single-column).
fn mobile_content(f: *Frame, app: *App, req: *const model.Request) *Node {
    return switch (app.request_section) {
        .params => if (app.editors.path_vars.set.count == 0)
            kv_screen(f, app, &app.editors.params_set, 0, "Query Params", "Add Param")
        else
            zigui.scroll(&app.kv_scroll, .{ .grow = 1 }, mobile_params(f, app)),
        .headers => headers.with_note(app, kv_screen(f, app, &app.editors.header_set, 1, "Headers", "Add Header"), 16),
        .body => body.view(f, app, req),
        .auth => auth.view(f, app, req),
        .scripts => scripts.view(f, app, req),
    };
}

fn kv_screen(f: *Frame, app: *App, set: anytype, set_index: u32, head: []const u8, add_label: []const u8) *Node {
    return kv_editor.view(f, app, set, .{ .set_index = set_index, .mobile = true, .add_label = add_label, .title = head });
}

// The phone's Params section: the query params card, then the path variables card while the
// URL's path has `:name`s.
fn mobile_params(f: *Frame, app: *App) *Node {
    const ed = app.editors;
    std.debug.assert(ed.path_vars.set.count <= ed.path_vars.set.rows.len);
    std.debug.assert(app.request_section == .params);
    const query = kv_editor.view(f, app, &ed.params_set, .{
        .set_index = 0,
        .mobile = true,
        .add_label = "Add Param",
        .title = "Query Params",
        .scroll = false,
    });
    if (ed.path_vars.set.count == 0) return query;
    return zigui.col(.{}, &.{ query, kv_editor.view(f, app, &ed.path_vars.set, .{
        .set_index = params.PATH_SET,
        .mobile = true,
        .fixed_keys = true,
        .title = "Path Variables",
        .scroll = false,
    }) });
}

// Params and Headers are plain lists, so a short pane can scroll them together with the
// URL and section tabs instead of squeezing the list under fixed chrome.
pub fn mobile_flows(app: *App) bool {
    const p = app.editors.protocol;
    return (p == .http or p == .sse) and (app.request_section == .params or app.request_section == .headers);
}

pub fn mobile_sections_flow(f: *Frame, app: *App, tab: model.Tab) *Node {
    if (tab.request == null) return zigui.col(.{}, &.{});
    const kv = if (app.request_section == .params)
        mobile_params(f, app)
    else
        kv_editor.view(f, app, &app.editors.header_set, .{ .set_index = 1, .mobile = true, .add_label = "Add Header", .title = "Headers", .scroll = false });
    return zigui.col(.{}, &.{ mobile_segmented(f, app), kv });
}

// The section tabs as a contained pill segmented control: an outlined track holding
// equal-width pills, the active one raised. Same data as the desktop sub-tabs.
fn mobile_segmented(f: *Frame, app: *App) *Node {
    if (builtin.os.tag == .ios) return ios_segmented(f, app);
    if (builtin.abi.isAndroid()) return m3_tabs(f, app);
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    for (section_items(f, app)) |it| kids.append(f.arena, mobile_pill(f, it)) catch {};
    const track = zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 2 },
        .pad = .{ .px = 4 },
        .radius = 10,
        .bg = color_maps.sunken(t),
        .semantics = &.{ .role = .tab_bar },
        // No border: the sunken fill reads as the track, and an outline would clash with the
        // raised active pill. A grow child of a row: stretched in a col, the pills would lay out
        // past the track.
        .grow = 1,
    }, kids.toOwnedSlice(f.arena) catch &.{});
    return zigui.col(.{ .pad = .{ .px = 16 } }, &.{zigui.row(.{}, &.{track})});
}

// Android: M3's primary tabs: each as wide as its label plus TAB_PAD a side with the rest of
// the row shared evenly, 48dp, a 14sp medium label over a 3dp indicator as wide as it (top
// corners round), a 1dp divider under the row. A row count rides as a large badge after the
// label, a section that holds something as a 6dp small badge. The editors below keep their
// 16dp from the tabs.
const TAB_H: f32 = 48;
const TAB_INDICATOR: f32 = 3;
const TAB_PAD: f32 = 8;
const TAB_PAD_MIN: f32 = 4;

fn m3_tabs(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    for (section_items(f, app)) |it| kids.append(f.arena, m3_tab(f, it)) catch {};
    std.debug.assert(kids.items.len == sections.len);
    std.debug.assert(TAB_H >= 48); // M3's tab height, and a touch target
    return zigui.col(.{ .shrink = 0 }, &.{
        zigui.row(.{ .semantics = &.{ .role = .tab_bar } }, kids.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.col(.{ .height = 16, .shrink = 0 }, &.{}),
    });
}

fn m3_tab(f: *Frame, it: sub_tabs.Item) *Node {
    const t = f.theme;
    const fg = if (it.active) t.primary else t.muted_foreground;
    var line: std.ArrayList(*Node) = .empty;
    const name = zigui.text(it.label, .{
        .size = 14,
        .weight = .medium,
        .color = fg,
        .truncate = true, // a narrow window ellipsizes the label rather than push tabs off
    });
    line.append(f.arena, name) catch {};
    if (it.count) |n| {
        const s = std.fmt.allocPrint(f.arena, "{d}", .{n}) catch "";
        line.append(f.arena, zigui.row(.{
            .height = 16,
            // A fixed 16 keeps a single digit's badge a circle; a min_width would not reach the
            // tab's measure and leave the gap after it short.
            .width = if (n < 10) 16 else null,
            .shrink = 0,
            .cross = .center,
            .justify = .center,
            .radius = 8,
            .bg = t.primary,
        }, &.{
            zigui.col(.{ .width = 4, .shrink = 0 }, &.{}),
            zigui.text(s, .{ .size = 11, .weight = .medium, .color = t.primary_foreground }),
            zigui.col(.{ .width = 4, .shrink = 0 }, &.{}),
        })) catch {};
    } else if (it.filled) {
        const dot = zigui.col(
            .{ .width = 6, .height = 6, .shrink = 0, .radius = 3, .bg = t.primary },
            &.{},
        );
        line.append(f.arena, dot) catch {};
    }
    // The label (and its badge) over its indicator, the pair as wide as the label.
    const label = zigui.col(.{ .height = TAB_H, .min_width = 0 }, &.{
        zigui.row(
            .{ .grow = 1, .min_width = 0, .cross = .center, .gap = .{ .px = 4 } },
            line.toOwnedSlice(f.arena) catch &.{},
        ),
        zigui.col(.{
            .height = TAB_INDICATOR,
            .radii = .{ TAB_INDICATOR, TAB_INDICATOR, 0, 0 },
            .bg = if (it.active) t.primary else t.background,
        }, &.{}),
    });
    std.debug.assert(TAB_INDICATOR < TAB_H);
    std.debug.assert(it.label.len > 0);
    // Each tab starts at its label's width plus TAB_PAD a side and takes an equal share of
    // what is left: equal widths put "Headers" and its badge over the next tab on a fold
    // pane. When the row is tight the padding and then the label give way (the label
    // ellipsizes, the badge keeps its size), so every tab stays on screen and tappable.
    // Shrink weighs by basis, so a far heavier weight makes the pads give way before the
    // label starts to ellipsize; they stop at TAB_PAD_MIN so labels never touch.
    const pad: zigui.Config = .{ .basis = TAB_PAD, .min_width = TAB_PAD_MIN, .shrink = 100 };
    return zigui.row(.{
        .grow = 1,
        .min_width = 0,
        .height = TAB_H,
        .justify = .center,
        .clip = true,
        .on_click = it.on_click,
        .click_ctx = it.ctx,
        .semantics = &tab_semantics(f.arena, it),
    }, &.{ zigui.col(pad, &.{}), label, zigui.col(pad, &.{}) });
}

// A section reads as a tab, selected when shown, its row count as the value.
fn tab_semantics(a: std.mem.Allocator, it: sub_tabs.Item) zigui.semantics.Semantics {
    std.debug.assert(it.label.len > 0);
    const n = if (it.count) |c| std.fmt.allocPrint(a, "{d}", .{c}) catch "" else "";
    const sem: zigui.semantics.Semantics = .{
        .role = .tab,
        .label = it.label,
        .value = n,
        .flags = .{ .selected = it.active },
    };
    std.debug.assert(sem.flags.selected == it.active);
    return sem;
}

test "a section tab reads as a tab with its row count, selected while shown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const shown = tab_semantics(arena.allocator(), .{ .label = "Headers", .count = 3, .active = true });
    try std.testing.expectEqual(zigui.semantics.Role.tab, shown.role);
    try std.testing.expectEqualStrings("Headers", shown.label);
    try std.testing.expectEqualStrings("3", shown.value);
    try std.testing.expect(shown.flags.selected);
    const other = tab_semantics(arena.allocator(), .{ .label = "Body" });
    try std.testing.expectEqualStrings("", other.value);
    try std.testing.expect(!other.flags.selected);
}

// iOS: the native segmented control, a row count as the segment's note and a dot on a
// section that holds something.
var ios_sections: zigui.cupertino.SegmentedState = .{};

fn ios_segmented(f: *Frame, app: *App) *Node {
    var segs: [sections.len]zigui.cupertino.Segment = undefined;
    var selected: usize = 0;
    for (sections, 0..) |s, i| {
        const n = count_of(s, app.editors);
        segs[i] = .{
            .label = s.label(),
            .detail = if (n) |c| std.fmt.allocPrint(f.arena, "{d}", .{c}) catch "" else "",
            .dot = n == null and filled(s, app.editors),
        };
        if (app.request_section == s) selected = i;
    }
    return zigui.col(.{ .pad = .{ .px = 16 } }, &.{zigui.cupertino.segmented(f, .{
        .state = &ios_sections,
        .items = &segs,
        .selected = selected,
        .on_select = ios_select,
        .ctx = app,
    })});
}

fn ios_select(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.request_section = sections[index];
}

fn mobile_pill(f: *Frame, it: sub_tabs.Item) *Node {
    const t = f.theme;
    var inner: std.ArrayList(*Node) = .empty;
    inner.append(f.arena, zigui.text(it.label, .{
        .size = 12,
        .weight = .semi_bold,
        .color = if (it.active) t.foreground else t.muted_foreground,
    })) catch {};
    if (it.count) |n| {
        const s = std.fmt.allocPrint(f.arena, "{d}", .{n}) catch "";
        inner.append(f.arena, zigui.text(s, .{ .size = 11, .color = t.primary })) catch {};
    } else if (it.filled) {
        inner.append(f.arena, zigui.col(.{ .width = 5, .height = 5, .radius = 3, .bg = t.primary }, &.{})) catch {};
    }
    return zigui.row(.{
        .grow = 1,
        .height = 30,
        .cross = .center,
        .justify = .center,
        .gap = .{ .px = 5 },
        .radius = 6, // concentric with the track (radius 10, pad 4)
        .bg = if (it.active) zigui.mix(t.background, t.foreground, 0.1) else null,
        .on_click = it.on_click,
        .click_ctx = it.ctx,
        .semantics = &tab_semantics(f.arena, it),
    }, inner.toOwnedSlice(f.arena) catch &.{});
}

fn content(f: *Frame, app: *App, req: *const model.Request) *Node {
    if (comptime @hasDecl(addon, "request_tab_view")) {
        if (app.request_addon_tab) if (addon.request_tab_view(f, app, req)) |n| return n;
    }
    return switch (app.request_section) {
        .params => params.view(f, app, req),
        .headers => headers.view(f, app, req),
        .body => body.view(f, app, req),
        .auth => auth.view(f, app, req),
        .scripts => scripts.view(f, app, req),
    };
}

// The request's sections, then a tab of the add-on's own when it offers one (optional hooks
// request_tab_label(app) []const u8, "" for none, and request_tab_view(f, app, req) ?*Node).
fn section_items(f: *Frame, app: *App) []const sub_tabs.Item {
    var items: [sections.len + 1]sub_tabs.Item = undefined;
    const extra = if (comptime @hasDecl(addon, "request_tab_label")) addon.request_tab_label(app) else "";
    if (extra.len == 0) app.request_addon_tab = false;
    for (sections, 0..) |s, i| {
        const p = f.arena.create(Pick) catch unreachable;
        p.* = .{ .app = app, .section = s };
        items[i] = .{
            .label = s.label(),
            .count = count_of(s, app.editors),
            .filled = filled(s, app.editors),
            .active = !app.request_addon_tab and app.request_section == s,
            .on_click = select_section,
            .ctx = p,
        };
    }
    var n: usize = sections.len;
    if (extra.len > 0) {
        items[n] = .{ .label = extra, .active = app.request_addon_tab, .on_click = zigui.on(App, select_addon_tab), .ctx = app };
        n += 1;
    }
    return f.arena.dupe(sub_tabs.Item, items[0..n]) catch &.{};
}

// Params/Headers show their row count; the others show only a filled dot. Both read the
// editors, what is on screen and being edited, not the saved request: an edit marks its tab
// as it is made.
fn count_of(s: Section, ed: *const Editors) ?usize {
    const set = switch (s) {
        .params => &ed.params_set,
        .headers => &ed.header_set,
        else => return null,
    };
    std.debug.assert(s == .params or s == .headers);
    const n = filled_count(set);
    std.debug.assert(n == null or n.? <= set.count);
    if (s != .params) return n;
    // Path variables with a value count with the query params they share the section with.
    const vars = ed.path_vars.filled();
    if (vars == 0) return n;
    return (n orelse 0) + vars;
}

fn filled(s: Section, ed: *const Editors) bool {
    const on = switch (s) {
        .params => filled_rows(&ed.params_set) > 0 or ed.path_vars.filled() > 0,
        .headers => filled_rows(&ed.header_set) > 0,
        // Only what the chosen kind sends: a JSON body ignores form rows kept from a switch.
        .body => switch (ed.body_kind) {
            .none => false,
            .json, .raw => ed.body.buf.slice().len > 0,
            .form, .multipart => filled_rows(&ed.form_set) > 0,
        },
        .auth => ed.auth_kind.sets_own(),
        // The Scripts section holds the assertions too.
        .scripts => ed.pre.buf.slice().len > 0 or ed.post.buf.slice().len > 0 or
            filled_asserts(&ed.assert_set) > 0,
    };
    std.debug.assert(!on or s != .auth or ed.auth_kind.sets_own());
    std.debug.assert(!on or s != .body or ed.body_kind != .none);
    return on;
}

// A tab's badge: the filled rows, or none when there are none. The other protocols' panes
// count their headers with it too.
pub fn filled_count(set: *const Editors.KvSet) ?usize {
    std.debug.assert(set.count <= set.rows.len);
    const n = filled_rows(set);
    std.debug.assert(n <= set.count);
    return if (n > 0) n else null;
}

// Assertions with an expression; a blank row waiting to be typed in is not counted.
fn filled_asserts(set: *const Editors.AssertSet) usize {
    std.debug.assert(set.count <= set.rows.len);
    var n: usize = 0;
    for (set.rows[0..set.count]) |*r| {
        if (r.expr.slice().len > 0) n += 1;
    }
    std.debug.assert(n <= set.count);
    return n;
}

// Rows with a key or a value; a blank row waiting to be typed in is not counted.
pub fn filled_rows(set: *const Editors.KvSet) usize {
    std.debug.assert(set.count <= set.rows.len);
    var n: usize = 0;
    for (set.rows[0..set.count]) |*r| {
        if (r.key.slice().len > 0 or r.value.slice().len > 0) n += 1;
    }
    std.debug.assert(n <= set.count);
    return n;
}
