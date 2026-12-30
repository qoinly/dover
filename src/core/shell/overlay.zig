const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const color_maps = @import("../theme/color_maps.zig");
const fonts = @import("../theme/fonts.zig");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const menu_kind = @import("menu_kind.zig");
const confirm_dialog = @import("../widget/confirm_dialog.zig");
const modal = @import("../widget/modal.zig");
const file_prompt = @import("../../modules/request/file_prompt.zig");
const alert_dialog = @import("../widget/alert_dialog.zig");
const command_palette = @import("../../modules/command_palette/palette.zig");
const save_request_dialog = @import("../../modules/request/save_request_dialog.zig");
const save_example_dialog = @import("../../modules/response/save_example_dialog.zig");
const share_image = @import("../../modules/response/share_image.zig");
const kept = @import("../../modules/response/kept.zig");
const code_snippet = @import("../../modules/request/code_snippet.zig");
const fragments_editor = @import("../../modules/request/fragments_editor.zig");
const codegen = @import("../../modules/codegen/codegen.zig");
const assert_eval = @import("../../net/assert_eval.zig");
const body_type = @import("../../modules/response/body_type.zig");
const body_view = @import("../../modules/response/body_view.zig");
const watch = @import("../../modules/response/watch.zig");
const watch_pop = @import("../../modules/response/watch_pop.zig");
const watch_modal = @import("../../modules/response/watch_modal.zig");
const watch_sheet = @import("../../modules/response/watch_sheet.zig");
const watch_set = @import("../../modules/response/watch_set.zig");
const meta_bar = @import("../../modules/response/meta_bar.zig");
const ResponseSection = @import("../../modules/response/response_section.zig").ResponseSection;
const headers_view = @import("../../modules/response/headers_view.zig");
const import_dialog = @import("../../modules/collections/import_dialog.zig");
const import_values = @import("../../modules/collections/import_values.zig");
const export_dialog = @import("../../modules/collections/export/dialog.zig");
const settings_dialog = @import("../../modules/settings/dialog.zig");
const cookies_manager = @import("../../modules/settings/cookies_manager.zig");
const history_view = @import("../../modules/history/history_view.zig");
const client_certs_manager = @import("../../modules/settings/client_certs_manager.zig");
const crud = @import("../../modules/collections/crud.zig");
const scope_auth = @import("../../modules/variables/scope_auth.zig");
const workspace_sheet = @import("../../mobile/workspace_sheet.zig");
const env_screen = @import("../../mobile/env_screen.zig");
const scope_screen = @import("../../mobile/scope_screen.zig");
const removal = @import("../../modules/workspaces/removal.zig");
const haptic = @import("../../mobile/haptic.zig"); // the touch sheets only (touch-gated callers)
const switcher = @import("../../modules/workspaces/switcher.zig");
const workspace_wait = @import("../../modules/workspaces/wait_dialog.zig");
const environments = @import("../../modules/environments/environments.zig");
const env_manager = @import("../../modules/environments/manager.zig");
const dvex_dialog = @import("../../modules/environments/dvex_dialog.zig");
const variants = @import("../../modules/variables/variants.zig");
const sync_mod = @import("../../modules/sync/sync.zig");
const branch_picker = @import("../../modules/sync/branch_picker.zig");
const branch_flow = @import("../../modules/sync/branch_flow.zig");
const remote_add = @import("../../modules/sync/remote_add.zig");
const legacy = @import("../../modules/legacy/legacy.zig");
const grpc_pane = @import("../../modules/request/grpc_pane.zig");
const reflect_job = @import("../../net/grpc/reflect_job.zig");
const variant_dialog = @import("../../modules/variables/variant_dialog.zig");
const variant_picker = @import("../../modules/variables/variant_picker.zig");
const clone_dialog = @import("../../modules/workspaces/clone_dialog.zig");
const addon = @import("addon");
const tabs = @import("../../modules/tabs/tabs.zig");
const all_tabs = @import("../../modules/tabs/all_tabs.zig");
const field_focus = @import("../widget/field_focus.zig");
const workspace_dropdown = @import("../../modules/workspaces/dropdown.zig");
const workspace_registry = @import("../../store/workspace_registry.zig");
const tab_close_confirm = @import("../../modules/tabs/tab_close_confirm.zig");
const theme = @import("../theme/theme.zig");
const keymap = @import("../keymap.zig");
const MenuEntry = zigui.MenuEntry;
// Phones show their menus as bottom sheets; the desktop anchors them to their trigger.
const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;
// iOS grows a button's menu out of the button as a pull-down instead.
const is_cupertino = builtin.os.tag == .ios;

// The overlay layer: a priority chain, most-modal first. A modal dialog wins over
// an anchored menu; returns null when nothing is open (the body stays interactive).
pub fn view(f: *Frame, app: *App) ?*Node {
    // Escape is the frame's dialog's to take unless a menu is open over it (the menu takes
    // it) or a shortcut is being recorded (Escape cancels that).
    modal.begin(app.menu == .none and app.shortcut_capture == null);
    workspace_wait.on_top = false;
    if (comptime !is_touch) field_focus.note_caret(app);
    const reading = app.palette.open or app.menu != .none;
    const shown = chain(f, app);
    if (modal.escape_took) app.escape_spent = true;
    if (comptime is_touch) return shown;
    if (shown != null or !reading) return shown;
    // A menu whose last row went away draws nothing: it is closed, not open and out of sight.
    if (app.menu != .none) app.close_menu();
    if (app.palette.open) return null;
    // Closed in this frame, mostly by a key. Neither the app's shortcuts nor an editor below,
    // focused all along, may take that key too. An editor reads none under an overlay: this one is
    // empty, and gone in the next frame.
    app.escape_spent = true;
    zigui.request_redraw_after(0);
    return zigui.col(.{}, &.{});
}

fn chain(f: *Frame, app: *App) ?*Node {
    app.begin_frame(f); // the frame's first build: app.tabs must point into this frame
    // The add-on's per-frame hook runs here, in the first view built, so a sheet its results
    // open shows in this frame. Mobile only; this is its one call.
    if (is_touch and comptime @hasDecl(addon, "tick")) addon.tick(app);
    if (is_touch) env_screen.land(app); // before any dialog of the chain can return first
    if (is_touch) scope_screen.land(app);
    if (!is_touch) command_palette.warm(f, app);
    // A phone's watch sheet stays up under the confirm its rows ask (Clear History, Stop).
    if (is_touch and watch_sheet.is_open() and app.confirm.open) {
        if (watch_sheet.view(f, app)) |sheet| if (confirm_dialog.view(f, app)) |c| {
            return zigui.layers(&.{ sheet, c });
        };
    }
    if (confirm_dialog.view(f, app)) |n| return n;
    if (file_prompt.view(f, app)) |n| return n;
    if (alert_dialog.view(f, app)) |n| return n;
    if (tab_close_confirm.view(f, app)) |n| return n;
    if (variant_picker.view(f, app)) |n| return n;
    if (crud.rename_view(f, app)) |n| return n;
    if (is_touch) if (env_screen.alert_view(f, app)) |n| return n;
    if (is_touch) if (scope_screen.alert_view(f, app)) |n| return n;
    if (save_request_dialog.view(f, app)) |n| return n;
    if (save_example_dialog.view(f, app)) |n| return n;
    if (share_image.view(f, app)) |n| return n;
    if (watch_modal.view(f, app)) |n| return n;
    if (is_touch) if (watch_sheet.view(f, app)) |n| return n;
    if (import_values.view(f, app)) |n| return n; // above the import dialog that led to it
    if (import_dialog.view(f, app)) |n| return n;
    if (export_dialog.view(f, app)) |n| return n;
    if (variant_dialog.view(f, app)) |n| return n;
    if (clone_dialog.view(f, app)) |n| return n;
    if (branch_flow.view(f, app)) |n| return n;
    if (remote_add.view(f, app)) |n| return n;
    if (legacy.view(f, app)) |n| return n;
    if (addon.view(f, app)) |n| return n;
    if (dvex_dialog.view(f, app)) |n| return n; // layers above the manager (its launch point)
    if (env_manager.view(f, app)) |n| return n;
    if (cookies_manager.view(f, app)) |n| return n; // layers above Settings (its launch point)
    if (!is_touch) if (history_view.view(f, app)) |n| return n;
    if (client_certs_manager.view(f, app)) |n| return n;
    if (code_snippet.view(f, app)) |modal_node| {
        // The language picker layers ABOVE the modal.
        if (app.menu == .code_lang) if (menu_view(f, app)) |m| return zigui.layers(&.{ modal_node, m });
        return modal_node;
    }
    if (fragments_editor.view(f, app)) |n| return n;
    if (settings_dialog.view(f, app)) |modal_node| {
        // A settings sub-menu (the theme picker) layers ABOVE the modal.
        if (menu_view(f, app)) |m| return zigui.layers(&.{ modal_node, m });
        return modal_node;
    }
    if (workspace_wait.view(f, app)) |n| return n;
    if (command_palette.view(f, app)) |n| return n;
    if (comptime !is_touch) if (app.menu == .none) workspace_dropdown.shortcut(app);
    return menu_view(f, app);
}

fn menu_view(f: *Frame, app: *App) ?*Node {
    // Escape closes an open menu. The workspace and branch pickers
    // read their own keys (they also filter as you type).
    if (app.menu != .none and app.menu != .workspace and app.menu != .branches) {
        for (zigui.key_presses()) |ev| {
            if (ev.code != .escape) continue;
            app.close_menu();
            field_focus.give_back(app);
            app.escape_spent = true; // the body is built after this: its shortcuts skip the key
            return null;
        }
    }
    return switch (app.menu) {
        .none => null,
        .workspace => if (is_touch) workspace_sheet.view(f, app) else workspace_dropdown.view(f, app, workspace_actions(f, app), on_select),
        .env => env_menu(f, app, environments.dropdown_items(f, app)),
        .sync => menu(f, app, &app.sync_rect, sync_mod.items(f, app)),
        .branches => branch_picker.view(f, app),
        // iOS: a pull-down from the method pill, as a pop-up button's menu; Android: the sheet.
        .method => if (is_cupertino)
            pull_down(f, app, app.method_rect, method_items(f, app))
        else if (is_touch)
            method_sheet(f, app)
        else
            menu(f, app, &app.method_rect, method_items(f, app)),
        .gql_transport => menu(f, app, &app.gql_transport_rect, gql_transport_items(f, app)),
        // Touch: the kind row's own menu, each kind with the glyph its row shows.
        .req_body => if (is_cupertino)
            pull_down(f, app, app.req_body_rect, body_items(f, req_body_kind(app), true))
        else if (is_touch)
            action_sheet(f, app, "Body", null, body_items(f, req_body_kind(app), true))
        else
            menu(f, app, &app.req_body_rect, body_items(f, req_body_kind(app), false)),
        .req_auth => menu(f, app, &app.auth_rect, auth_items(f, req_auth_kind(app))),
        .scope_auth => menu(f, app, &app.vars_panel.auth.kind_rect, scope_auth_items(f, app)),
        .resp_body => menu(f, app, &app.resp_body_rect, resp_body_items(f, app)),
        .resp_actions => if (is_cupertino)
            pull_down(f, app, app.resp_actions_rect, resp_actions_items(f, app))
        else if (is_touch)
            action_sheet(f, app, "Response", null, resp_actions_items(f, app))
        else
            menu(f, app, &app.resp_actions_rect, resp_actions_items(f, app)),
        // Touch only: a tapped response header, from its row.
        .resp_header => |i| if (is_cupertino)
            pull_down(f, app, headers_view.row_rect(i), resp_header_items())
        else
            action_sheet(f, app, "Header", null, resp_header_items()),
        // A clicked or tapped response value. The rect is where the editor put its caret.
        .resp_pick => |off| if (is_cupertino)
            pull_down(f, app, app.resp_pick_rect, resp_pick_items(f, app, off))
        else if (is_touch)
            action_sheet(f, app, "Value", null, resp_pick_items(f, app, off))
        else
            menu(f, app, &app.resp_pick_rect, resp_pick_items(f, app, off)),
        .resp_pick_unit => |off| if (is_cupertino)
            pull_down(f, app, app.resp_pick_rect, unit_target_items(f, app, off))
        else if (is_touch)
            action_sheet(f, app, "Use as Unit For", null, unit_target_items(f, app, off))
        else
            menu(f, app, &app.resp_pick_rect, unit_target_items(f, app, off)),
        // The response tabs that didn't fit the bar, under its "More" tab.
        .resp_sections => menu(f, app, &meta_bar.more_rect, resp_section_items(f, app)),
        // A watched value's card: its ... button.
        // The bar's Watch chip: the popover of watched values (the desktop's).
        .watch_pop => watch_pop.view(f, app),
        // Touch: the Code page's language row, as the method pill's picker.
        .code_lang => if (is_cupertino)
            pull_down(f, app, app.code_snippet.lang_rect, code_lang_items(f, app))
        else if (is_touch)
            action_sheet(f, app, "Language", null, code_lang_items(f, app))
        else
            card_menu(f, app, app.code_snippet.lang_rect, code_snippet.card_rect(f), code_lang_items(f, app), 240),
        // iOS only: a held control opens a context menu, the button lifting into its preview.
        .last_response => if (is_cupertino) last_response_menu(f, app) else null,
        .collections_add => if (is_cupertino) pull_down(f, app, app.collections_add_rect, collections_add_items(f, app)) else if (is_touch) action_sheet(f, app, "New", null, collections_add_items(f, app)) else menu(f, app, &app.collections_add_rect, collections_add_items(f, app)),
        .vars_variant => menu(f, app, &app.vars_variant_rect, variants.items(f, app)),
        .settings_theme => card_menu(f, app, app.settings.theme_rect, settings_dialog.card_rect(f), theme_items(f, app), 220),
        .poll_interval => card_menu(f, app, app.settings.poll_rect, settings_dialog.card_rect(f), poll_items(f, app), 160),
        // Context menus anchor to the cursor/ellipsis rect captured in menu_anchor.
        .sidebar => |s| if (is_cupertino) row_menu(f, app, touch_items(s)) else if (is_touch) action_sheet(f, app, crud.find_name(app, s.id) orelse "Item", sidebar_kind_label(s.kind), touch_items(s)) else menu(f, app, &app.menu_anchor, sidebar_items(s.kind)),
        .tab => |i| menu(f, app, &app.menu_anchor, tab_items(f, app, i)),
        .tabs => all_tabs.view(f, app),
        .assert_op => |row| if (row >= app.editors.assert_set.count)
            null
        else if (is_cupertino)
            pull_down(f, app, app.editors.assert_set.rows[row].op_rect, assert_op_items(f, app, row))
        else if (is_touch)
            action_sheet(f, app, "Operator", null, assert_op_items(f, app, row))
        else
            assert_op_select(f, app, row),
        .grpc_call => grpc_call_select(f, app),
    };
}

// The tab context menu (Postman-shaped): close the clicked tab, everything else,
// or one side of it. Inapplicable edges render disabled instead of vanishing so
// the menu keeps a stable shape.
fn tab_items(f: *Frame, app: *App, index: usize) []const MenuEntry {
    const n = app.tabs.len;
    var items: std.ArrayList(MenuEntry) = .empty;
    items.append(f.arena, .{ .kind = .item, .id = "tab-close", .label = "Close", .icon = .close }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "tab-close-others", .label = "Close Others", .disabled = n <= 1 }) catch {};
    items.append(f.arena, .{ .kind = .separator }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "tab-close-left", .label = "Close to the Left", .disabled = index == 0 }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "tab-close-right", .label = "Close to the Right", .disabled = index + 1 >= n }) catch {};
    return items.toOwnedSlice(f.arena) catch &.{};
}

// Touch: a tapped response header's actions.
fn resp_header_items() []const MenuEntry {
    const items = comptime [_]MenuEntry{
        .{ .kind = .item, .id = "header-copy-value", .label = "Copy Value", .icon = .copy },
        .{ .kind = .item, .id = "header-copy", .label = "Copy Header", .icon = .doc },
    };
    return &items;
}

// A picked value's actions. The desktop shows the path beside Copy Path, cut to fit.
fn resp_pick_items(f: *Frame, app: *App, off: usize) []const MenuEntry {
    const pick = body_view.picked(f.arena, app, off) orelse body_view.Picked{ .path = "", .unit = null };
    const path = pick.path;
    const hint = if (is_touch) "" else path_hint(f.arena, watch.body_path(path) orelse path);
    const watched = watch.is_watched(app, path);
    var items: std.ArrayList(MenuEntry) = .empty;
    items.appendSlice(f.arena, &.{
        .{ .id = "pick-copy-value", .label = "Copy Value", .icon = .copy },
        .{ .id = "pick-copy-path", .label = "Copy Path", .icon = .braces, .shortcut = hint },
        .{ .id = "pick-assert", .label = "Add Assertion", .icon = .check_circle },
        .{
            .id = "pick-watch",
            .label = if (watched) "Stop Watching" else "Watch Value",
            .icon = if (watched) .eye_slash else .eye,
        },
    }) catch return &.{};
    unit_entries(f, app, pick, &items);
    return items.items;
}

// Ids are static: a touch menu's pick lands after the frame that built it.
fn unit_ids(comptime prefix: []const u8) [watch_set.MAX_WATCHES][]const u8 {
    var out: [watch_set.MAX_WATCHES][]const u8 = undefined;
    for (&out, 0..) |*id, i| id.* = prefix ++ std.fmt.comptimePrint("{d}", .{i});
    return out;
}
const UNIT_USE_IDS = unit_ids("pick-unit-use:");
const UNIT_CLEAR_IDS = unit_ids("pick-unit-clear:");
const PICK_UNIT_MORE = "pick-unit-more";

// Use as Unit and Clear Unit on a picked value. With more than one watch to choose from, Use
// is one row: a submenu on the desktop, a second menu on a phone (its rows unit_target_items).
fn unit_entries(f: *Frame, app: *App, pick: body_view.Picked, items: *std.ArrayList(MenuEntry)) void {
    var buf: [2 * watch_set.MAX_WATCHES]watch.UnitItem = undefined;
    const all = watch.menu_unit_items(app, pick.path, pick.unit, &buf);
    var uses: usize = 0;
    var first: usize = 0;
    for (all) |u| if (u.kind == .use) {
        if (uses == 0) first = u.watch;
        uses += 1;
    };
    if (uses == 1) {
        const name = path_hint(f.arena, watch.short_name(app, first));
        const label = std.fmt.allocPrint(f.arena, "Use as Unit for {s}", .{name}) catch "";
        if (label.len > 0) items.append(f.arena, .{
            .id = UNIT_USE_IDS[first],
            .label = label,
            .icon = .pin,
        }) catch {};
    } else if (uses > 1) {
        if (is_touch) {
            items.append(f.arena, .{ .id = PICK_UNIT_MORE, .label = "Use as Unit\u{2026}", .icon = .pin }) catch {};
        } else {
            items.append(f.arena, unit_submenu(unit_targets(f, app, all))) catch {};
        }
    }
    for (all) |u| if (u.kind == .clear) {
        const name = path_hint(f.arena, watch.short_name(app, u.watch));
        const label = std.fmt.allocPrint(f.arena, "Clear Unit for {s}", .{name}) catch continue;
        items.append(f.arena, .{
            .id = UNIT_CLEAR_IDS[u.watch],
            .label = label,
            .icon = .close_circle,
        }) catch {};
    };
}

// A submenu opens when its id is the menu's open path, which starts as "": an empty id would
// fly out as the menu opens.
const PICK_UNIT_FOR = "pick-unit-for";

fn unit_submenu(children: []const MenuEntry) MenuEntry {
    return .{
        .kind = .submenu,
        .id = PICK_UNIT_FOR,
        .label = "Use as Unit For",
        .icon = .pin,
        .children = children,
    };
}

test "the Use as Unit For submenu starts closed" {
    const kids = [_]MenuEntry{.{ .id = "pick-unit-use:0", .label = "humidity" }};
    const e = unit_submenu(&kids);
    const fresh: zigui.MenuState = .{};
    for (fresh.open_path) |p| try std.testing.expect(!std.mem.eql(u8, p, e.id));
    try std.testing.expect(e.id.len > 0);
}

// The watches a picked value can be the unit of, by the names their chips show.
fn unit_targets(f: *Frame, app: *App, all: []const watch.UnitItem) []const MenuEntry {
    var out: std.ArrayList(MenuEntry) = .empty;
    for (all) |u| if (u.kind == .use) {
        out.append(f.arena, .{
            .id = UNIT_USE_IDS[u.watch],
            .label = path_hint(f.arena, watch.short_name(app, u.watch)),
        }) catch {};
    };
    return out.items;
}

// A phone's second menu, from Use as Unit...: the watches to choose from.
fn unit_target_items(f: *Frame, app: *App, off: usize) []const MenuEntry {
    const pick = body_view.picked(f.arena, app, off) orelse return &.{};
    var buf: [2 * watch_set.MAX_WATCHES]watch.UnitItem = undefined;
    return unit_targets(f, app, watch.menu_unit_items(app, pick.path, pick.unit, &buf));
}

fn path_hint(a: std.mem.Allocator, path: []const u8) []const u8 {
    const max = 22;
    if (path.len <= max) return path;
    const cut = watch_set.utf8_cut(path, max);
    return std.fmt.allocPrint(a, "{s}\u{2026}", .{cut}) catch "";
}

// The response ... menu: save as example / copy / share as image /
// (divider) / clear. Save is disabled unless there's a live response on a saved request.
fn resp_actions_items(f: *Frame, app: *App) []const MenuEntry {
    const on_tab = app.active_tab < app.open_count;
    const can_save = on_tab and app.open_tabs[app.active_tab].response != null and
        !app.open_tabs[app.active_tab].draft and app.open_tabs[app.active_tab].viewing_example == null;
    var items: std.ArrayList(MenuEntry) = .empty;
    items.append(f.arena, .{ .kind = .item, .id = "resp-save-example", .label = "Save response as example", .icon = .save, .disabled = !can_save }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "resp-copy", .label = "Copy response", .icon = .copy }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "resp-share", .label = "Share as image", .icon = .image }) catch {};
    items.append(f.arena, .{ .kind = .separator }) catch {};
    if (!is_touch) shed_view_items(f, app, &items);
    if (!is_touch) shed_type_items(f, app, &items);
    watch_actions(f, app, &items);
    items.append(f.arena, .{ .kind = .item, .id = "resp-clear", .label = "Clear response", .icon = .trash }) catch {};
    return items.toOwnedSlice(f.arena) catch &.{};
}

// The response tabs the bar had no room for.
fn resp_section_items(f: *Frame, app: *App) []const MenuEntry {
    const all = std.enums.values(ResponseSection);
    var items: std.ArrayList(MenuEntry) = .empty;
    for (all, 0..) |sec, i| {
        if (meta_bar.shown.tab[i]) continue;
        items.append(f.arena, .{
            .kind = .radio,
            .id = @tagName(sec),
            .label = sec.label(),
            .checked = app.response_section == sec,
        }) catch {};
    }
    return items.toOwnedSlice(f.arena) catch &.{};
}

// Preview and Raw, when a narrow bar gave up its toggle for them.
fn shed_view_items(f: *Frame, app: *App, items: *std.ArrayList(MenuEntry)) void {
    if (meta_bar.shown.view_toggle) return;
    const raw = app.response_view == .raw;
    const views = [_]MenuEntry{
        .{ .kind = .radio, .id = "resp-view-preview", .label = "Preview", .checked = !raw },
        .{ .kind = .radio, .id = "resp-view-raw", .label = "Raw", .checked = raw },
    };
    items.appendSlice(f.arena, &views) catch {};
    items.append(f.arena, .{ .kind = .separator }) catch {};
}

// The body type, when a narrow bar gave up its select: the select's own choices, as a
// submenu. Ids are static: the menu's frame is gone by the time one is picked.
const TYPE_PREFIX = "resp-type:";
const type_ids = blk: {
    var out: [body_type.labels.len][]const u8 = undefined;
    for (body_type.labels, 0..) |l, i| out[i] = TYPE_PREFIX ++ l;
    break :blk out;
};

fn shed_type_items(f: *Frame, app: *App, items: *std.ArrayList(MenuEntry)) void {
    if (meta_bar.shown.type_select) return;
    const r = active_response(app) orelse return;
    const cur = app.response_body_type orelse body_type.current(r);
    var kids: [body_type.labels.len]MenuEntry = undefined;
    for (body_type.labels, 0..) |l, i| kids[i] = .{
        .kind = .radio,
        .id = type_ids[i],
        .label = l,
        .icon = body_type.icon(l),
        .checked = std.mem.eql(u8, l, cur),
    };
    const children = f.arena.dupe(MenuEntry, &kids) catch return;
    items.append(f.arena, .{
        .kind = .submenu,
        .id = "resp-body-type", // an empty id would count as the open submenu from the first frame
        .label = "Body Type",
        .icon = body_type.icon(cur),
        .children = children,
    }) catch {};
    items.append(f.arena, .{ .kind = .separator }) catch {};
}

// A phone has no response bar for the Watch controls, and a narrow desktop bar gives them up:
// they sit in this menu.
fn watch_actions(f: *Frame, app: *App, items: *std.ArrayList(MenuEntry)) void {
    const s = watch.active(app) orelse return;
    if (s.count == 0) return;
    if (!s.off) items.append(f.arena, if (s.hidden) .{
        .id = "resp-watch-show",
        .label = "Show Watched Values",
        .icon = .eye,
    } else .{
        .id = "resp-watch-hide",
        .label = "Hide Watched Values",
        .icon = .eye_slash,
    }) catch {};
    items.append(f.arena, .{
        .id = "resp-watch-toggle",
        .label = if (s.off) "Turn Watching On" else "Turn Watching Off",
        .icon = if (s.off) .eye else .eye_slash,
    }) catch {};
    items.append(f.arena, .{ .kind = .separator }) catch {};
}

fn menu(f: *Frame, app: *App, rect: *[4]f32, items: []const MenuEntry) *Node {
    return zigui.menu_overlay(.{
        .items = items,
        .state = &app.menu_state,
        .trigger = rect,
        .view_y = f.body.origin.y,
        .view_h = f.body.size.height,
        .on_select = zigui.on_id(App, on_select),
        .on_dismiss = zigui.on(App, App.close_menu),
    });
}

// A picker's list in a dialog stays inside the dialog's card (`box`): it opens below its trigger,
// aligned to the trigger's right edge when it would cross the card's, above the trigger when it
// would cross the card's bottom, and pushed in from an edge otherwise. `width` is the list's
// width, wider than any of its rows.
fn card_menu(f: *Frame, app: *App, trigger: [4]f32, box: [4]f32, items: []const MenuEntry, width: f32) *Node {
    const h = zigui.kit.menu.max_scroll_y(items, 1) + 1;
    card_menu_at = place_in(trigger, box, width, h);
    return zigui.menu_overlay(.{
        .items = items,
        .state = &app.menu_state,
        .trigger = &card_menu_at,
        .view_y = f.body.origin.y,
        .view_h = f.body.size.height,
        .min_width = width,
        .on_select = zigui.on_id(App, on_select),
        .on_dismiss = zigui.on(App, App.close_menu),
    });
}

// Where the open card menu goes, read by zigui when it draws: one menu is open at a time.
var card_menu_at: [4]f32 = .{ 0, 0, 0, 0 };

// zigui's menu sits this far below its trigger.
const MENU_GAP: f32 = 6;
const CARD_EDGE: f32 = 8;

// A trigger rect for zigui's menu that puts a w x h list inside `box`.
fn place_in(trigger: [4]f32, box: [4]f32, w: f32, h: f32) [4]f32 {
    std.debug.assert(w > 0 and h > 0);
    const left = box[0] + CARD_EDGE;
    const right = box[0] + box[2] - CARD_EDGE;
    const top = box[1] + CARD_EDGE;
    const bottom = box[1] + box[3] - CARD_EDGE;
    var x = trigger[0];
    if (x + w > right) x = trigger[0] + trigger[2] - w;
    x = @max(left, @min(x, right - w));
    var y = trigger[1] + trigger[3] + MENU_GAP;
    if (y + h > bottom) {
        const above = trigger[1] - MENU_GAP - h;
        y = if (above >= top) above else @max(top, bottom - h);
    }
    return .{ x, y - MENU_GAP, trigger[2], 0 };
}

test "the code snippet's language list stays inside its card on a short window" {
    // A 1000x500 window: the card is 720 x 410 at (140, 45); the language trigger sits under its
    // title. Ten languages make a 310 high list, which fits only above the bottom edge pushed up.
    const box = [4]f32{ 140, 45, 720, 410 };
    const trigger = [4]f32{ 160, 120, 200, 36 };
    const h: f32 = 310;
    const at = place_in(trigger, box, 240, h);
    const y = at[1] + at[3] + MENU_GAP;
    try std.testing.expect(y >= box[1] + CARD_EDGE);
    try std.testing.expect(y + h <= box[1] + box[3] - CARD_EDGE);
    try std.testing.expectEqual(@as(f32, 160), at[0]);
}

test "a Settings picker's list stays inside the card" {
    const box = [4]f32{ 100, 50, 880, 620 };
    // Room below and to the right: under the trigger, left edges lined up.
    const mid = place_in(.{ 300, 200, 176, 34 }, box, 220, 100);
    try std.testing.expectEqual(@as(f32, 300), mid[0]);
    try std.testing.expectEqual(@as(f32, 240), mid[1] + mid[3] + MENU_GAP);
    // At the card's right edge: right edges lined up.
    const edge = place_in(.{ 836, 200, 120, 34 }, box, 160, 100);
    try std.testing.expectEqual(@as(f32, 836 + 120 - 160), edge[0]);
    // Near the bottom: above the trigger.
    const low = place_in(.{ 300, 600, 176, 34 }, box, 220, 100);
    try std.testing.expectEqual(@as(f32, 600 - MENU_GAP - 100), low[1] + low[3] + MENU_GAP);
    // No room either way: as low as fits.
    const tall = place_in(.{ 300, 300, 176, 34 }, box, 220, 600);
    try std.testing.expectEqual(@as(f32, 50 + 620 - CARD_EDGE - 600), tall[1] + tall[3] + MENU_GAP);
}

// The environment picker: color-dotted rows with a variable count, and icon-led
// New/Manage actions in the footer. Sized to hug its content with a small floor.
fn env_menu(f: *Frame, app: *App, items: []const MenuEntry) *Node {
    return zigui.menu_overlay(.{
        .items = items,
        .state = &app.menu_state,
        .trigger = &app.env_rect,
        .view_y = f.body.origin.y,
        .view_h = f.body.size.height,
        .min_width = 224, // w-56: room for the "N vars" accessory to sit clear of the names
        .on_select = zigui.on_id(App, on_select),
        .on_dismiss = zigui.on(App, App.close_menu),
    });
}

// The menu action sink. A context menu's target row lives in app.menu.sidebar, so it is taken
// before the menu closes; tree actions go through the collections CRUD module.
fn on_select(app: *App, id: []const u8) void {
    const which = app.menu;
    const ctx: ?menu_kind.Sidebar = switch (which) {
        .sidebar => |s| s,
        else => null,
    };
    app.menu = .none;

    // Touch: a collection's sheet offers Reorder (the card shows drag handles until Done).
    if (ctx) |c| if (std.mem.eql(u8, id, "reorder")) return app.set_reorder(c.id);
    // The workspace id as the reorder target: the collections themselves get the handles.
    if (std.mem.eql(u8, id, "reorder-collections")) return app.set_reorder(app.workspace.id);

    // Tab context actions carry their target index in the menu variant.
    if (which == .tab) {
        const ti = which.tab;
        if (std.mem.eql(u8, id, "tab-close")) return tabs.request_close(app, ti);
        if (std.mem.eql(u8, id, "tab-close-others")) return tabs.close_others(app, ti);
        if (std.mem.eql(u8, id, "tab-close-left")) return tabs.close_left(app, ti);
        if (std.mem.eql(u8, id, "tab-close-right")) return tabs.close_right(app, ti);
        return;
    }

    if (which == .resp_header) {
        const r = active_response(app) orelse return;
        const i = which.resp_header;
        if (i >= r.headers.len) return;
        const h = r.headers[i];
        if (std.mem.eql(u8, id, "header-copy-value")) {
            zigui.set_clipboard(h.value);
            return app.toast("Value copied", .success);
        }
        if (std.mem.eql(u8, id, "header-copy")) {
            var buf: [8192]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "{s}: {s}", .{ h.key, h.value }) catch return app.toast("Header too long to copy", .destructive);
            zigui.set_clipboard(line);
            return app.toast("Header copied", .success);
        }
        return;
    }

    if (which == .resp_pick_unit) {
        const off = which.resp_pick_unit;
        for (UNIT_USE_IDS, 0..) |u, i| if (std.mem.eql(u8, id, u)) return body_view.pick_unit(app, off, i);
        return;
    }

    if (which == .resp_pick) {
        const off = which.resp_pick;
        if (std.mem.eql(u8, id, "pick-assert")) return body_view.pick_action(app, off, .assert);
        if (std.mem.eql(u8, id, "pick-copy-value")) return body_view.pick_action(app, off, .copy_value);
        if (std.mem.eql(u8, id, "pick-copy-path")) return body_view.pick_action(app, off, .copy_path);
        if (std.mem.eql(u8, id, "pick-watch")) return body_view.pick_action(app, off, .watch);
        if (std.mem.eql(u8, id, PICK_UNIT_MORE)) return open(app, .{ .resp_pick_unit = off });
        for (UNIT_USE_IDS, 0..) |u, i| if (std.mem.eql(u8, id, u)) return body_view.pick_unit(app, off, i);
        for (UNIT_CLEAR_IDS, 0..) |u, i| if (std.mem.eql(u8, id, u)) return watch.clear_unit(app, i);
        return;
    }

    if (which == .resp_sections) {
        const all = std.enums.values(ResponseSection);
        for (all) |sec| if (std.mem.eql(u8, id, @tagName(sec))) {
            app.response_section = sec;
        };
        return;
    }

    if (which == .last_response) {
        if (last_response_pick) |pick| pick(app, id);
        return;
    }

    // The response ... actions menu.
    if (which == .resp_actions) {
        if (std.mem.eql(u8, id, "resp-save-example")) return save_example_dialog.open(app);
        if (std.mem.eql(u8, id, "resp-copy")) {
            if (app.active_tab < app.open_count) if (app.open_tabs[app.active_tab].response) |r| {
                zigui.set_clipboard(r.body_text);
                return app.toast("Response copied", .success);
            };
            return;
        }
        if (std.mem.eql(u8, id, "resp-share")) return share_image.open(app);
        if (std.mem.eql(u8, id, "resp-watch-show")) return watch.show(app);
        if (std.mem.startsWith(u8, id, TYPE_PREFIX)) {
            for (body_type.labels) |l| if (std.mem.eql(u8, id[TYPE_PREFIX.len..], l)) {
                app.response_body_type = l; // the static label, as the select sets it
            };
            return;
        }
        if (std.mem.eql(u8, id, "resp-view-preview")) app.response_view = .preview;
        if (std.mem.eql(u8, id, "resp-view-raw")) app.response_view = .raw;
        if (std.mem.eql(u8, id, "resp-watch-hide")) return watch.hide(app);
        if (std.mem.eql(u8, id, "resp-watch-toggle")) return watch.toggle_request(app);
        if (std.mem.eql(u8, id, "resp-clear")) {
            return kept.clear_active(app);
        }
        return;
    }

    // The titlebar sync chip: init the repo or run a sync.
    if (which == .sync) {
        sync_mod.on_select(app, id);
        return;
    }

    // The Variables panel variant switcher: Defaults / a variant / Add / Delete.
    if (which == .vars_variant) {
        _ = variants.on_select(app, id);
        return;
    }

    // The environment picker: No Environment, an env id, or Manage.
    if (which == .env) {
        // Variables live in the encrypted store, which needs the OS keychain. When
        // that is unavailable the whole feature is off; say so instead of no-op'ing.
        if (!app.vars_ok) return app.toast("Variables need the OS keychain, which is unavailable here.", .destructive);
        if (std.mem.eql(u8, id, "env-none")) return environments.set_active(app, "");
        if (std.mem.eql(u8, id, "env-manage")) return env_manager.open(app);
        return environments.set_active(app, id);
    }

    // The Settings idle poll-interval picker: an id like "250" sets the interval.
    if (which == .poll_interval) {
        if (std.fmt.parseInt(u32, id, 10)) |ms| {
            app.idle_poll_ms = ms;
            app.apply_idle_poll();
            app.save_settings();
        } else |_| {}
        return;
    }

    // Request field edits: the method and body-type pickers change the draft.
    switch (which) {
        .method => {
            if (std.meta.stringToEnum(model.Method, id)) |m| app.editors.method = m;
            return;
        },
        .gql_transport => {
            if (std.meta.stringToEnum(model.GraphQL.SubTransport, id)) |tr| app.editors.gql_sub_transport = tr;
            return;
        },
        .req_body => {
            if (std.meta.stringToEnum(model.Body.Kind, id)) |k| app.editors.body_kind = k;
            return;
        },
        .req_auth => {
            if (std.meta.stringToEnum(model.Auth.Kind, id)) |k| app.editors.auth_kind = k;
            return;
        },
        .scope_auth => {
            if (std.meta.stringToEnum(model.Auth.Kind, id)) |k| scope_auth.set_kind(app, k);
            return;
        },
        .grpc_call => {
            if (std.mem.eql(u8, id, GRPC_LOAD_PROTO)) {
                grpc_pane.pick_proto(app);
                return;
            }
            if (std.mem.eql(u8, id, GRPC_REFLECT)) {
                reflect_job.start(app);
                return;
            }
            grpc_pane.select_call(app, id); // id = "Service/Method"; sets service+method+streaming flags
            return;
        },
        .resp_body => {
            app.response_body_type = id; // a static label from body_type.labels
            return;
        },
        .code_lang => {
            if (std.meta.stringToEnum(codegen.Lang, id)) |l| app.code_snippet.lang = l;
            return;
        },
        .assert_op => |row| {
            if (row < app.editors.assert_set.count) app.editors.assert_set.rows[row].set_op(id);
            return;
        },
        else => {},
    }

    if (which == .workspace) return workspace_select(app, id);
    if (crud.dispatch(app, ctx, id)) return;
    if (ctx) |c| if (std.mem.eql(u8, id, "export")) return export_dialog.open_collection(app, c);
    if (std.mem.eql(u8, id, "import")) {
        import_dialog.open(app);
        return;
    }
    if (addon.workspace_select(app, id)) return;
    // Theme picker: an id matching a built-in theme applies it live.
    for (theme.available()) |spec| {
        if (std.mem.eql(u8, id, spec.id)) {
            app.set_theme_id(id);
            return;
        }
    }
}

// The desktop workspace dropdown: an action's id carries the dropdown's mark, so a workspace
// whose id equals an action's still switches.
fn workspace_select(app: *App, id: []const u8) void {
    std.debug.assert(id.len > 0);
    const action = workspace_dropdown.action_of(id) orelse {
        if (app.registry.find(id) != null) _ = switcher.switch_to(app, id);
        return;
    };
    std.debug.assert(action.len > 0);
    if (std.mem.eql(u8, action, "ws-create")) return switcher.create(app);
    if (std.mem.eql(u8, action, "ws-rename")) return crud.rename_workspace(app);
    if (std.mem.eql(u8, action, "ws-remove")) return removal.ask(app, app.registry.active_id.slice());
    if (std.mem.eql(u8, action, "ws-clone")) return clone_dialog.open(app);
    if (std.mem.eql(u8, action, "ws-export")) return export_dialog.open_workspace(app);
    if (std.mem.eql(u8, action, "ws-vars")) return tabs.open_variables(app, .workspace, "");
    if (std.mem.eql(u8, action, "ws-import")) return import_dialog.open(app);
    _ = addon.workspace_select(app, action);
}

test "a workspace whose id is an action's switches; only the marked id runs the action" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    var reg: workspace_registry.Registry = .{};
    app.registry = &reg;
    app.store_ok = true;
    reg.add("ws-create", "Named like an action", "/tmp/x");
    reg.set_active("ws-create");
    var b: [16]u8 = undefined;
    for (1..workspace_registry.MAX) |i| reg.add(try std.fmt.bufPrint(&b, "ws_{d}", .{i}), "W", "/tmp/w");
    try std.testing.expectEqual(workspace_registry.MAX, reg.len);

    app.menu = .workspace;
    on_select(app, "ws-create"); // the workspace, already open: no create, so no full-list toast
    try std.testing.expect(!app.toasts[0].active);
    app.menu = .workspace;
    on_select(app, workspace_dropdown.ACTION_MARK ++ "ws-create");
    try std.testing.expect(app.toasts[0].active);
    try std.testing.expectEqualStrings(switcher.FULL_MSG, app.toasts[0].text);
}

pub fn open_workspace(app: *App) void {
    workspace_dropdown.reset();
    workspace_dropdown.select_active(app);
    open(app, .workspace);
}
pub fn open_env(app: *App) void {
    open(app, .env);
}
pub fn open_sync(app: *App) void {
    sync_mod.refresh(app);
    open(app, .sync);
}
pub fn open_vars_variant(app: *App) void {
    open(app, .vars_variant);
}
pub fn open_method(app: *App) void {
    open(app, .method);
}
pub fn open_gql_transport(app: *App) void {
    open(app, .gql_transport);
}
pub fn open_req_body(app: *App) void {
    open(app, .req_body);
}
pub fn open_req_auth(app: *App) void {
    open(app, .req_auth);
}
pub fn open_scope_auth(app: *App) void {
    open(app, .scope_auth);
}
pub fn open_resp_header(app: *App, index: usize) void {
    open(app, .{ .resp_header = index });
}

pub fn open_resp_pick(app: *App, offset: usize) void {
    open(app, .{ .resp_pick = offset });
}

pub fn open_resp_sections(app: *App) void {
    open(app, .resp_sections);
}

pub fn open_watch_pop(app: *App) void {
    watch_pop.reset();
    open(app, .watch_pop);
}

pub fn open_resp_actions(app: *App) void {
    open(app, .resp_actions);
}

// The phone shell owns the response page, so it acts on this menu's picks (open it, at its
// Tests, or copy the body); overlay only lists them.
pub var last_response_pick: ?*const fn (app: *App, id: []const u8) void = null;

// `preview`: the outcome card the held button lifts into.
pub fn open_last_response(app: *App, preview: *const fn (f: *Frame, app: *App) ?*Node) void {
    std.debug.assert(is_cupertino);
    std.debug.assert(app.menu_anchor[2] > 0);
    open(app, .last_response);
    held_preview = preview;
}

// The response gone while the menu is up (a sync dropped the request): the menu closes
// rather than show an empty one, which the context menu does not take.
fn last_response_menu(f: *Frame, app: *App) ?*Node {
    const r = active_response(app) orelse {
        app.close_menu();
        return null;
    };
    const items = last_response_items(f, r);
    std.debug.assert(items.len >= 1);
    std.debug.assert(items.len <= 3);
    return row_menu(f, app, items);
}

const LAST_OPEN: MenuEntry = .{ .kind = .item, .id = "last-open", .label = "Open Response", .icon = .braces };
const LAST_TESTS: MenuEntry = .{ .kind = .item, .id = "last-tests", .label = "Show Checks", .icon = .check_circle };
const LAST_COPY: MenuEntry = .{ .kind = .item, .id = "last-copy", .label = "Copy Response", .icon = .copy };

// Open always; its checks when any ran; Copy when a body came back (a failed send has none).
fn last_response_items(f: *Frame, r: *const model.ResponseRecord) []const MenuEntry {
    var buf: [3]MenuEntry = undefined;
    var n: usize = 0;
    buf[n] = LAST_OPEN;
    n += 1;
    if (r.tests.len > 0) {
        buf[n] = LAST_TESTS;
        n += 1;
    }
    if (r.status_code != 0) {
        buf[n] = LAST_COPY;
        n += 1;
    }
    return f.arena.dupe(MenuEntry, buf[0..n]) catch &.{LAST_OPEN};
}

pub fn open_resp_body(app: *App) void {
    open(app, .resp_body);
}
pub fn open_code_lang(app: *App) void {
    open(app, .code_lang);
}
pub fn open_collections_add(app: *App) void {
    open(app, .collections_add);
}

fn open(app: *App, m: @TypeOf(app.menu)) void {
    app.menu = m;
    app.menu_state.reset();
    reset_sheet();
}

// The workspace menu's actions: ways to get another workspace under the list, and on its second
// page what is done to the open one, removing it last and apart.
fn workspace_actions(f: *Frame, app: *App) workspace_dropdown.Actions {
    var items: std.ArrayList(MenuEntry) = .empty;
    items.append(f.arena, .{ .kind = .item, .id = "ws-rename", .label = "Rename Workspace", .icon = .pencil }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "ws-vars", .label = "Workspace Variables", .icon = .layers }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "ws-import", .label = "Import Collection", .icon = .doc }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "ws-export", .label = "Export Workspace", .icon = .arrow_down_to_line }) catch {};
    addon.workspace_menu(f, app, &items);
    items.append(f.arena, .{ .kind = .separator }) catch {};
    // The only workspace can't go, so it isn't offered.
    items.append(f.arena, .{ .kind = .item, .id = "ws-remove", .label = "Remove Workspace", .icon = .trash, .destructive = true, .disabled = app.registry.len < 2 }) catch {};
    return .{ .add = &workspace_add, .manage = items.items };
}

const workspace_add = [_]MenuEntry{
    .{ .kind = .item, .id = "ws-create", .label = "Create Workspace", .icon = .plus },
    .{ .kind = .item, .id = "ws-clone", .label = "Clone from Git", .icon = .git_branch },
};

fn active_request(app: *App) ?*const model.Request {
    if (app.tabs.len == 0) return null;
    return app.tabs[app.active_tab].request;
}

fn req_body_kind(app: *App) model.Body.Kind {
    return app.editors.body_kind; // the draft kind, so the checkmark follows edits
}
fn req_auth_kind(app: *App) model.Auth.Kind {
    return app.editors.auth_kind; // the draft kind, so the checkmark follows edits
}

fn poll_items(f: *Frame, app: *App) []const MenuEntry {
    const all = [_]u32{ 100, 250, 500 };
    var items: [all.len]MenuEntry = undefined;
    for (all, 0..) |ms, i| {
        const label = std.fmt.allocPrint(f.arena, "{d} ms", .{ms}) catch "";
        const id = std.fmt.allocPrint(f.arena, "{d}", .{ms}) catch "";
        items[i] = .{ .kind = .radio, .id = id, .label = label, .checked = ms == app.idle_poll_ms };
    }
    return f.arena.dupe(MenuEntry, &items) catch &.{};
}

// The ids used by the picker's actions (vs a real "Service/Method" call id).
pub const GRPC_LOAD_PROTO = "\x00load-proto";
pub const GRPC_REFLECT = "\x00reflect";

pub fn open_grpc_call(app: *App) void {
    app.grpc_call_query.set("");
    app.grpc_call_scroll = 0;
    app.grpc_call_state = .{};
    open(app, .grpc_call);
}

// The gRPC method picker: a scrollable, searchable select so a service with many rpcs doesn't get
// clipped. Methods are grouped under their service; a footer group carries the schema-source actions.
fn grpc_call_select(f: *Frame, app: *App) *Node {
    return zigui.select_overlay(.{
        .groups = grpc_call_groups(f, app),
        .selected_id = grpc_call_selected(f, app),
        .state = &app.grpc_call_state,
        .trigger = &app.grpc_call_rect,
        .scroll = &app.grpc_call_scroll,
        .width = 320,
        .max_height = 360,
        .search = true,
        .search_field = &app.grpc_call_query,
        .on_select = zigui.on_id(App, on_select),
        .on_dismiss = zigui.on(App, App.close_menu),
    });
}

// The "Service/Method" id of the current selection, so the picker highlights it.
fn grpc_call_selected(f: *Frame, app: *App) []const u8 {
    const svc = app.editors.grpc_service_str();
    const method = app.editors.grpc_method_str();
    if (svc.len == 0 or method.len == 0) return "";
    return std.fmt.allocPrint(f.arena, "{s}/{s}", .{ svc, method }) catch "";
}

fn grpc_method_match(svc: []const u8, method: []const u8, q: []const u8) bool {
    if (q.len == 0) return true;
    return std.ascii.findIgnoreCasePos(svc, 0, q) != null or std.ascii.findIgnoreCasePos(method, 0, q) != null;
}

// One group per service (methods filtered by the search box) plus an always-shown source-actions group.
fn grpc_call_groups(f: *Frame, app: *App) []const zigui.kit.select.SelectGroup {
    const S = zigui.kit.select;
    const q = std.mem.trim(u8, app.grpc_call_query.slice(), " ");
    var out: std.ArrayList(S.SelectGroup) = .empty;
    if (grpc_pane.load_schema(app)) |sch| {
        for (sch.services) |svc| {
            var items: std.ArrayList(S.SelectItem) = .empty;
            for (svc.methods) |m| {
                if (!grpc_method_match(svc.name, m.name, q)) continue;
                const id = std.fmt.allocPrint(f.arena, "{s}/{s}", .{ svc.name, m.name }) catch continue;
                items.append(f.arena, .{ .id = id, .label = m.name }) catch {};
            }
            if (items.items.len > 0) out.append(f.arena, .{ .label = svc.name, .items = items.toOwnedSlice(f.arena) catch &.{} }) catch {};
        }
    }
    const has_methods = out.items.len > 0;
    const reflect_label = if (reflect_job.busy()) "Reflecting…" else "Use server reflection";
    const actions = [_]S.SelectItem{
        .{ .id = GRPC_REFLECT, .label = reflect_label },
        .{ .id = GRPC_LOAD_PROTO, .label = "Load .proto…" },
    };
    out.append(f.arena, .{ .label = if (has_methods) "Schema source" else "", .items = f.arena.dupe(S.SelectItem, &actions) catch &.{} }) catch {};
    return out.toOwnedSlice(f.arena) catch &.{};
}

// The GraphQL subscription transports offered in the picker.
const gql_transports = [_]model.GraphQL.SubTransport{ .graphql_transport_ws, .graphql_ws_legacy, .graphql_sse, .multipart };

// A glyph hinting each transport's shape: the WebSocket protocols share the bolt (bidirectional live
// socket); Server-Sent Events reads as a one-way downstream push.
pub fn transport_icon(tr: model.GraphQL.SubTransport) zigui.Icon {
    return switch (tr) {
        .graphql_transport_ws, .graphql_ws_legacy => .bolt,
        .graphql_sse => .arrow_down_to_line,
        .multipart => .layers,
    };
}

fn gql_transport_items(f: *Frame, app: *App) []const MenuEntry {
    const cur = app.editors.gql_sub_transport;
    var items: std.ArrayList(MenuEntry) = .empty;
    for (gql_transports) |tr| items.append(f.arena, .{ .kind = .radio, .id = @tagName(tr), .label = tr.label(), .shortcut = tr.spec_name(), .icon = transport_icon(tr), .checked = tr == cur }) catch {};
    return items.toOwnedSlice(f.arena) catch &.{};
}

fn method_items(f: *Frame, app: *App) []const MenuEntry {
    const cur: model.Method = app.editors.method; // the draft method
    // SSE is only GET or POST (an EventSource is GET; some APIs POST a body then stream); the other
    // verbs don't apply. HTTP offers all. (WebSocket has no verb picker at all.)
    const sse_methods = [_]model.Method{ .GET, .POST };
    const http_methods = [_]model.Method{ .GET, .POST, .PUT, .PATCH, .DELETE, .HEAD, .OPTIONS };
    const methods: []const model.Method = if (app.editors.protocol == .sse) &sse_methods else &http_methods;
    var items: std.ArrayList(MenuEntry) = .empty;
    for (methods) |m| items.append(f.arena, .{ .kind = .radio, .id = m.label(), .label = m.label(), .checked = m == cur }) catch {};
    return items.toOwnedSlice(f.arena) catch &.{};
}

// The mobile method picker: a bottom sheet of colored-mono methods instead
// of the desktop anchored menu. A pick lands once the sheet has gone.
const MethodPick = struct { app: *App, method: model.Method };
fn pick_method(ctx: ?*anyopaque) void {
    const p: *MethodPick = @ptrCast(@alignCast(ctx.?));
    haptic.select();
    pending = .{ .method = p.method };
    zigui.adaptive.sheet_dismiss(&sheet_state);
}

fn method_sheet(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const cur = app.editors.method;
    const sse_methods = [_]model.Method{ .GET, .POST };
    const http_methods = [_]model.Method{ .GET, .POST, .PUT, .PATCH, .DELETE, .HEAD, .OPTIONS };
    const methods: []const model.Method = if (app.editors.protocol == .sse) &sse_methods else &http_methods;

    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, zigui.row(.{ .pad = .{ .px = 20 } }, &.{
        zigui.text("Method", .{ .size = 13, .weight = .semi_bold, .color = t.muted_foreground }),
    })) catch {};
    for (methods) |m| rows.append(f.arena, method_row(f, app, m, m == cur)) catch {};
    return sheet_layer(f, app, zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{}));
}

fn method_row(f: *Frame, app: *App, m: model.Method, active: bool) *Node {
    const t = f.theme;
    const p = f.arena.create(MethodPick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .method = m };
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.text(m.label(), .{ .size = 15, .weight = .semi_bold, .font_family = fonts.mono, .color = color_maps.method_color(m, t) })) catch {};
    kids.append(f.arena, zigui.col(.{ .grow = 1 }, &.{})) catch {};
    if (active) kids.append(f.arena, zigui.icon(.check, .{ .size = 18, .color = t.foreground })) catch {};
    return zigui.row(.{
        .height = 52,
        .cross = .center,
        .pad = .{ .px = 22 },
        .gap = .{ .px = 10 },
        .hover_bg = sheet_press(t),
        .on_click = pick_method,
        .click_ctx = p,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// A touch sheet's panel sits a step lighter than the background (mix .05 toward fg); its
// pressed row goes a clear step further, or the press reads as nothing on the panel.
pub fn sheet_press(t: *const zigui.Theme) zigui.Rgba {
    return zigui.mix(t.background, t.foreground, 0.12);
}

fn sidebar_kind_label(kind: menu_kind.SidebarKind) []const u8 {
    return switch (kind) {
        .collection => "Collection",
        .folder => "Folder",
        .request => "Request",
        .example => "Example",
    };
}

// Render a MenuEntry list as a bottom sheet: a title (+ optional subtitle), then touch rows.
// Each row routes through on_select, the same sink the desktop anchored menu uses, so all
// the CRUD wiring is reused. Separators become a thin divider.
fn action_sheet(f: *Frame, app: *App, title: []const u8, subtitle: ?[]const u8, items: []const MenuEntry) *Node {
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, sheet_head(f.arena, t, title, subtitle)) catch {};
    rows.append(f.arena, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};

    var actions: std.ArrayList(*Node) = .empty;
    var natural: f32 = 0;
    for (items) |e| {
        if (e.kind == .separator) {
            actions.append(f.arena, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
            natural += 1;
            continue;
        }
        if (e.kind != .item and e.kind != .checkbox and e.kind != .radio) continue;
        actions.append(f.arena, action_row(f, app, e)) catch {};
        natural += ACTION_ROW_H;
    }
    // A long action list scrolls inside the sheet instead of pushing it up under the status
    // bar. An explicit height: a max_height alone still lets the panel measure the list at
    // its full natural height, leaving a gap under the clipped list.
    const cap = zigui.adaptive.sheet_room(f) - SHEET_HEAD_H;
    rows.append(f.arena, zigui.scroll(&sheet_scroll, .{ .height = @min(natural, @max(cap, 120)) }, zigui.col(.{}, actions.toOwnedSlice(f.arena) catch &.{}))) catch {};
    return sheet_layer(f, app, zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{}));
}

// The sheet's title, a heading a screen reader lands on as the sheet opens, over its subtitle.
fn sheet_head(
    arena: std.mem.Allocator,
    t: *const zigui.Theme,
    title: []const u8,
    subtitle: ?[]const u8,
) *Node {
    var lines: [2]*Node = undefined;
    var n: usize = 1;
    lines[0] = zigui.text(title, .{
        .size = 16,
        .weight = .semi_bold,
        .color = t.foreground,
        .heading = true,
    });
    if (subtitle) |s| {
        lines[1] = zigui.text(s, .{ .size = 12, .color = t.muted_foreground });
        n = 2;
    }
    std.debug.assert(lines[0].kind == .text);
    std.debug.assert(n == 1 or subtitle != null);
    const kids = arena.dupe(*Node, lines[0..n]) catch &.{};
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 3 } }, kids);
}

test "an action sheet's title is a heading, its subtitle plain text" {
    var l = zigui.testing.Layout.init(std.testing.allocator, 400, 100);
    defer l.deinit();
    l.begin(null);
    try l.layout(sheet_head(l.fc.arena, l.fc.theme, "Response", "Collection"));
    _ = try l.collect_semantics();
    const s = l.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 2), s.count);
    try std.testing.expect(s.elements[0].role == .heading);
    try std.testing.expectEqualStrings("Response", s.string(s.elements[0].label));
    try std.testing.expect(s.elements[1].role == .text);
}

pub var sheet_scroll: zigui.ScrollState = .{};
pub var sheet_state: zigui.adaptive.SheetState = .{};
const SHEET_HEAD_H: f32 = 72; // the title block above the action list
const ACTION_ROW_H: f32 = 54;

// What a tapped sheet row does, held by value until the sheet has gone: the frame that built
// the row (and its arena) is over by then.
pub const Pending = union(enum) {
    none,
    action: []const u8, // a MenuEntry id, through on_select
    method: model.Method,
    workspace: []const u8, // a registry id to switch to
    call: *const fn (*App) void,
};
pub var pending: Pending = .none;

// Whether the open menu shows as a bottom sheet.
pub fn sheet_shown(app: *App) bool {
    if (comptime !is_touch) return false;
    return switch (app.menu) {
        .workspace => true,
        .method => !is_cupertino,
        .collections_add, .sidebar => !is_cupertino,
        else => false,
    };
}

// Every sheet opener calls this: the sheet rises from its first frame, scrolled to the top.
pub fn reset_sheet() void {
    sheet_scroll = .{};
    sheet_state = .{};
    pull_state = .{};
    pending = .none;
}

pub fn sheet_layer(f: *Frame, app: *App, content: *Node) *Node {
    return zigui.adaptive.sheet(f, .{
        .state = &sheet_state,
        .content = content,
        .on_dismiss = finish_sheet,
        .ctx = app,
    });
}

// A touch menu's outcome, held until App.tick lands it. The sheet and the pull-down report
// while the overlay builds, and a store mutation there would free the workspace the frame's
// nodes point into; the overlay builds first, so tick runs it before the body. null = none.
var landed: ?Pending = null;

fn finish_sheet(ctx: ?*anyopaque) void {
    _ = ctx;
    landed = pending;
    pending = .none;
    zigui.animate(); // a frame without the menu follows even if tick ran first
}

// Runs a touch menu's outcome before the body builds on the store.
pub fn land(app: *App) void {
    const p = landed orelse return;
    landed = null;
    switch (p) {
        .none => app.close_menu(),
        .action => |id| on_select(app, id), // closes the menu itself
        .method => |m| {
            app.close_menu();
            app.editors.method = m;
        },
        .workspace => |id| {
            app.close_menu();
            _ = switcher.switch_to(app, id);
        },
        .call => |fun| {
            app.close_menu();
            fun(app);
        },
    }
}

pub var pull_state: zigui.cupertino.PullDownState = .{};
// The ids of the rows the pull-down shows this frame (MenuEntry ids are static strings).
var pull_ids: [zigui.cupertino.pull_down_max][]const u8 = undefined;
var pull_n: usize = 0;

// The content of the row a long press lifted, built again each frame for the iOS context
// menu's preview; null when the menu came from a button (it is then a pull-down).
pub var held_preview: ?*const fn (f: *Frame, app: *App) ?*Node = null;

// A row's iOS menu: held, the row lifts into a context menu; from its "..." a pull-down.
fn row_menu(f: *Frame, app: *App, entries: []const MenuEntry) *Node {
    const build = held_preview orelse return pull_down(f, app, app.menu_anchor, entries);
    // The held row gone (a sync removed it): the menu closes over an empty preview.
    const preview = build(f, app) orelse blk: {
        zigui.cupertino.pull_down_dismiss(&pull_state);
        break :blk zigui.col(.{}, &.{});
    };
    return zigui.cupertino.context_menu(f, .{
        .state = &pull_state,
        .source = app.menu_anchor,
        .preview = preview,
        .items = pull_items(f, entries),
        .on_close = finish_pull_down,
        .ctx = app,
    });
}

// The iOS menu of a button at `anchor`: the same entries and the same on_select sink as the
// sheet and the desktop menu, shown the way iOS shows a button's menu.
fn pull_down(f: *Frame, app: *App, anchor: [4]f32, entries: []const MenuEntry) *Node {
    return zigui.cupertino.pull_down(f, .{
        .state = &pull_state,
        .anchor = anchor,
        .items = pull_items(f, entries),
        .on_close = finish_pull_down,
        .ctx = app,
    });
}

// The rows an iOS menu shows for the entries; their ids land in pull_ids for the pick.
fn pull_items(f: *Frame, entries: []const MenuEntry) []const zigui.cupertino.PullDownItem {
    const C = zigui.cupertino;
    var items: std.ArrayList(C.PullDownItem) = .empty;
    pull_n = 0;
    var group = false;
    for (entries) |e| {
        if (e.kind == .separator) {
            group = true;
            continue;
        }
        if (e.kind != .item and e.kind != .checkbox and e.kind != .radio) continue;
        if (pull_n == pull_ids.len) break;
        items.append(f.arena, .{
            .label = e.label,
            .icon = e.icon,
            .checked = e.checked and e.kind != .item,
            .destructive = e.destructive,
            .disabled = e.disabled,
            .group_start = group,
        }) catch break;
        pull_ids[pull_n] = e.id;
        pull_n += 1;
        group = false;
    }
    return items.items;
}

fn finish_pull_down(ctx: ?*anyopaque, picked: ?usize) void {
    _ = ctx;
    const i = picked orelse pull_n;
    landed = if (i < pull_n) .{ .action = pull_ids[i] } else .none;
    zigui.animate(); // a frame without the menu follows even if tick ran first
}

const ActionPick = struct { app: *App, id: []const u8 };
fn do_action(ctx: ?*anyopaque) void {
    const p: *ActionPick = @ptrCast(@alignCast(ctx.?));
    pending = .{ .action = p.id }; // the desktop menu's sink, once the sheet has gone
    zigui.adaptive.sheet_dismiss(&sheet_state);
}

fn action_row(f: *Frame, app: *App, e: MenuEntry) *Node {
    const t = f.theme;
    const p = f.arena.create(ActionPick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .id = e.id };
    const fg = if (e.destructive) t.destructive else t.foreground;
    const choice = e.kind == .checkbox or e.kind == .radio;
    var kids: std.ArrayList(*Node) = .empty;
    if (e.icon) |i| kids.append(f.arena, zigui.icon(i, .{ .size = 19, .color = fg })) catch {};
    kids.append(f.arena, zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(e.label, .{ .size = 15, .color = fg, .truncate = true })})) catch {};
    if (choice and e.checked) kids.append(f.arena, zigui.icon(.check, .{ .size = 19, .color = t.primary })) catch {};
    return zigui.row(.{
        .height = ACTION_ROW_H,
        .cross = .center,
        .gap = .{ .px = 16 },
        .pad = .{ .px = 22 },
        .hover_bg = sheet_press(t),
        .on_click = do_action,
        .click_ctx = p,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// The glyph a body kind is shown with on a phone (its row and its menu). Here, by the UI:
// the model is shared with the headless runner, which builds without zigui.
pub fn body_icon(k: model.Body.Kind) zigui.Icon {
    return switch (k) {
        .none => .close_circle,
        .json => .braces,
        .form => .layout_grid,
        .multipart => .file_up,
        .raw => .doc,
    };
}

fn body_items(f: *Frame, cur: model.Body.Kind, icons: bool) []const MenuEntry {
    const all = [_]model.Body.Kind{ .none, .json, .form, .multipart, .raw };
    var items: [all.len]MenuEntry = undefined;
    for (all, 0..) |k, i| items[i] = .{
        .kind = .radio,
        .id = @tagName(k),
        .label = model.Body.kind_label(k),
        .icon = if (icons) body_icon(k) else null,
        .checked = k == cur,
    };
    return f.arena.dupe(MenuEntry, &items) catch &.{};
}

fn auth_items(f: *Frame, cur: model.Auth.Kind) []const MenuEntry {
    const all = [_]model.Auth.Kind{ .inherit, .none, .bearer, .basic };
    var items: [all.len]MenuEntry = undefined;
    for (all, 0..) |k, i| items[i] = .{ .kind = .radio, .id = @tagName(k), .label = model.Auth.kind_label(k), .checked = k == cur };
    return f.arena.dupe(MenuEntry, &items) catch &.{};
}

fn scope_auth_items(f: *Frame, app: *App) []const MenuEntry {
    const s = &app.vars_panel.auth;
    const all = scope_auth.kinds(s.level);
    const items = f.arena.alloc(MenuEntry, all.len) catch return &.{};
    for (all, 0..) |k, i| {
        const label = if (s.level == .collection and k == .none) model.Auth.kind_label(.none) else model.Auth.kind_label(k);
        items[i] = .{ .kind = .radio, .id = @tagName(k), .label = label, .checked = k == s.kind };
    }
    return items;
}

// The Assert tab's operator picker: a searchable select of bounded height, grouped by category
// (Comparison / Text / Type), each operator by its label (==, !=, >, ...). Search matches id or label.
fn assert_op_select(f: *Frame, app: *App, row: usize) *Node {
    return zigui.select_overlay(.{
        .groups = op_groups(f, app.assert_op_query.slice()),
        .selected_id = app.editors.assert_set.rows[row].op_slice(),
        .state = &app.assert_op_state,
        .trigger = &app.editors.assert_set.rows[row].op_rect,
        .scroll = &app.assert_op_scroll,
        .width = 200,
        .max_height = 300,
        .search = true,
        .search_field = &app.assert_op_query,
        .on_select = zigui.on_id(App, on_select),
        .on_dismiss = zigui.on(App, App.close_menu),
    });
}

// Touch: the operators as a menu, a separator between the groups, the current one checked.
fn assert_op_items(f: *Frame, app: *App, row: usize) []const MenuEntry {
    const current = app.editors.assert_set.rows[row].op_slice();
    var items: std.ArrayList(MenuEntry) = .empty;
    for (op_cats, 0..) |g, gi| {
        if (gi > 0) items.append(f.arena, .{ .kind = .separator }) catch {};
        for (g.ops) |id| items.append(f.arena, .{
            .kind = .radio, // one choice among them: the menu checks the current one
            .id = id,
            .label = assert_eval.label_of(id),
            .checked = std.mem.eql(u8, id, current),
        }) catch {};
    }
    return items.toOwnedSlice(f.arena) catch &.{};
}

const OpGroup = struct { title: []const u8, ops: []const []const u8 };
const op_cats = [_]OpGroup{
    .{ .title = "Comparison", .ops = &.{ "eq", "neq", "gt", "gte", "lt", "lte" } },
    .{ .title = "Text", .ops = &.{ "contains", "notContains", "startsWith", "endsWith", "length" } },
    .{ .title = "Type & presence", .ops = &.{ "isEmpty", "isNotEmpty", "isNull", "isDefined", "isUndefined", "isNumber", "isString", "isBoolean", "isArray" } },
};

fn op_groups(f: *Frame, query: []const u8) []const zigui.kit.select.SelectGroup {
    const S = zigui.kit.select;
    const cats = op_cats;
    var out: std.ArrayList(S.SelectGroup) = .empty;
    for (cats) |g| {
        var items: std.ArrayList(S.SelectItem) = .empty;
        for (g.ops) |id| {
            const label = assert_eval.label_of(id);
            if (op_match(id, label, query)) items.append(f.arena, .{ .id = id, .label = label }) catch {};
        }
        if (items.items.len > 0) out.append(f.arena, .{ .label = g.title, .items = items.toOwnedSlice(f.arena) catch &.{} }) catch {};
    }
    return out.toOwnedSlice(f.arena) catch &.{};
}

fn op_match(id: []const u8, label: []const u8, query: []const u8) bool {
    const q = std.mem.trim(u8, query, " ");
    if (q.len == 0) return true;
    return std.ascii.findIgnoreCasePos(id, 0, q) != null or std.ascii.findIgnoreCasePos(label, 0, q) != null;
}

// Open the operator picker for a given Assert row (called from the row's op trigger).
pub fn open_assert_op(app: *App, row: usize) void {
    app.assert_op_query.set("");
    app.assert_op_scroll = 0;
    app.assert_op_state = .{};
    open(app, .{ .assert_op = row });
}

fn active_response(app: *App) ?*const model.ResponseRecord {
    if (app.tabs.len == 0) return null;
    return app.tabs[app.active_tab].response;
}

fn resp_body_items(f: *Frame, app: *App) []const MenuEntry {
    // The current format (from the response Content-Type) is the checked one; each
    // option carries its icon, so a checked radio renders icon-lead + trailing check.
    const cur = if (active_response(app)) |r| body_type.current(r) else body_type.labels[0];
    var items: [body_type.labels.len]MenuEntry = undefined;
    for (body_type.labels, 0..) |l, i| items[i] = .{
        .kind = .radio,
        .id = l,
        .label = l,
        .icon = body_type.icon(l),
        .checked = std.mem.eql(u8, l, cur),
    };
    return f.arena.dupe(MenuEntry, &items) catch &.{};
}

// The code-snippet language picker: one radio per target, the current one checked.
fn code_lang_items(f: *Frame, app: *App) []const MenuEntry {
    const entries = codegen.langs(app.editors.protocol); // languages relevant to this protocol
    var items: std.ArrayList(MenuEntry) = .empty;
    for (entries) |e| items.append(f.arena, .{
        .kind = .radio,
        .id = @tagName(e.lang),
        .label = e.label,
        .checked = e.lang == app.code_snippet.lang,
    }) catch {};
    return items.toOwnedSlice(f.arena) catch &.{};
}

// The Settings theme picker: one radio per installed theme, a sun/moon glyph by
// its declared appearance, the active one checked.
fn theme_items(f: *Frame, app: *App) []const MenuEntry {
    const specs = theme.available();
    const items = f.arena.alloc(MenuEntry, specs.len) catch return &.{};
    for (specs, 0..) |spec, i| items[i] = .{
        .kind = .radio,
        .id = spec.id,
        .label = spec.name,
        .icon = if (spec.appearance == .light) .sun else .moon,
        .checked = std.mem.eql(u8, spec.id, app.theme_id),
    };
    return items;
}

fn collections_add_items(f: *Frame, app: *App) []const MenuEntry {
    var items: std.ArrayList(MenuEntry) = .empty;
    items.append(f.arena, .{ .kind = .item, .id = "new-collection", .label = "New Collection", .icon = .database, .keys = keymap.chips(app.keymap.get(.new_collection), f.arena) }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "new-folder", .label = "New Folder", .icon = .folder_plus, .keys = keymap.chips(app.keymap.get(.new_folder), f.arena) }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "new-request", .label = "HTTP Request", .icon = .file_plus, .keys = keymap.chips(app.keymap.get(.new_request), f.arena) }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "new-request-sse", .label = "SSE Stream", .icon = .wifi }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "new-request-grpc", .label = "gRPC Call", .icon = .code }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "new-request-graphql", .label = "GraphQL Query", .icon = .network }) catch {};
    items.append(f.arena, .{ .kind = .separator }) catch {};
    items.append(f.arena, .{ .kind = .item, .id = "import", .label = "Import Collection", .icon = .file_up, .keys = keymap.chips(app.keymap.get(.import_collection), f.arena) }) catch {};
    return items.toOwnedSlice(f.arena) catch &.{};
}

// A touch row's menu: a collection's carries Reorder; a screen's bar splits a group's actions
// into + (add into it) and "..." (the rest).
fn touch_items(s: menu_kind.Sidebar) []const MenuEntry {
    if (s.kind == .collection or s.kind == .folder) switch (s.part) {
        .add => return group_ctx[0..GROUP_ADDS],
        .actions => return group_ctx[GROUP_ADDS..],
        .all => {},
    };
    return if (s.kind == .collection) &collection_ctx_touch else sidebar_items(s.kind);
}

fn sidebar_items(kind: menu_kind.SidebarKind) []const MenuEntry {
    return switch (kind) {
        .collection, .folder => &group_ctx,
        .request => &request_ctx,
        .example => &example_ctx,
    };
}

const GROUP_ADDS = 6; // group_ctx's add-request kinds and Add Folder lead it
const GROUP_EDITS = 10; // the separator before Rename and Delete, where the touch sheet adds Reorder
comptime {
    std.debug.assert(std.mem.eql(u8, group_ctx[GROUP_ADDS - 1].id, "add-folder"));
    std.debug.assert(std.mem.eql(u8, group_ctx[GROUP_ADDS].id, "run"));
    std.debug.assert(group_ctx[GROUP_EDITS].kind == .separator);
    std.debug.assert(std.mem.eql(u8, group_ctx[GROUP_EDITS + 1].id, "rename"));
}
const group_ctx = [_]MenuEntry{
    .{ .kind = .item, .id = "add-request", .label = "Add HTTP Request", .icon = .doc },
    .{ .kind = .item, .id = "add-request-sse", .label = "Add SSE Stream", .icon = .wifi },
    .{ .kind = .item, .id = "add-request-grpc", .label = "Add gRPC Call", .icon = .code },
    .{ .kind = .item, .id = "add-request-ws", .label = "Add WebSocket", .icon = .bolt },
    .{ .kind = .item, .id = "add-request-graphql", .label = "Add GraphQL", .icon = .network },
    .{ .kind = .item, .id = "add-folder", .label = "Add Folder", .icon = .folder },
    .{ .kind = .item, .id = "run", .label = "Run", .icon = .square_terminal },
    .{ .kind = .item, .id = "open-vars", .label = "Settings", .icon = .gear },
    .{ .kind = .item, .id = "duplicate", .label = "Duplicate", .icon = .copy },
    .{ .kind = .item, .id = "export", .label = "Export", .icon = .arrow_down_to_line },
    .{ .kind = .separator },
    .{ .kind = .item, .id = "rename", .label = "Rename", .icon = .pencil },
    .{ .kind = .item, .id = "delete", .label = "Delete", .icon = .trash, .destructive = true },
};

// The touch collection sheet: group_ctx plus Reorder (touch has no drag-to-reorder on the
// rows themselves; long-press opens this sheet).
const collection_ctx_touch = group_ctx[0..GROUP_EDITS].* ++ [_]MenuEntry{
    .{ .kind = .item, .id = "reorder", .label = "Reorder items", .icon = .grip_vertical },
    .{ .kind = .item, .id = "reorder-collections", .label = "Reorder collections", .icon = .chevron_up_down },
} ++ group_ctx[GROUP_EDITS..].*;

fn count_id(items: []const MenuEntry, id: []const u8) usize {
    var n: usize = 0;
    for (items) |e| {
        if (e.kind == .item and std.mem.eql(u8, e.id, id)) n += 1;
    }
    return n;
}

test "Run is on every collection and folder menu, desktop and touch, and never on the + menu" {
    for ([_]menu_kind.SidebarKind{ .collection, .folder }) |kind| {
        try std.testing.expectEqual(@as(usize, 1), count_id(sidebar_items(kind), "run"));
        try std.testing.expectEqual(@as(usize, 1), count_id(touch_items(.{ .kind = kind, .id = "x", .part = .all }), "run"));
        const actions = touch_items(.{ .kind = kind, .id = "x", .part = .actions });
        try std.testing.expectEqualStrings("run", actions[0].id);
        try std.testing.expectEqual(@as(usize, 0), count_id(touch_items(.{ .kind = kind, .id = "x", .part = .add }), "run"));
    }
    try std.testing.expectEqual(@as(usize, 0), count_id(sidebar_items(.request), "run"));
    // The touch sheet is the desktop menu with Reorder before Rename and Delete.
    try std.testing.expectEqual(group_ctx.len + 2, collection_ctx_touch.len);
    try std.testing.expectEqualStrings("reorder", collection_ctx_touch[GROUP_EDITS].id);
    try std.testing.expect(collection_ctx_touch[GROUP_EDITS + 2].kind == .separator);
    try std.testing.expectEqualStrings("delete", collection_ctx_touch[collection_ctx_touch.len - 1].id);
}

const request_ctx = [_]MenuEntry{
    .{ .kind = .item, .id = "open", .label = "Open", .icon = .arrow_right },
    .{ .kind = .item, .id = "duplicate", .label = "Duplicate", .icon = .copy },
    .{ .kind = .item, .id = "rename", .label = "Rename", .icon = .pencil },
    .{ .kind = .separator },
    .{ .kind = .item, .id = "delete", .label = "Delete", .icon = .trash, .destructive = true },
};

const example_ctx = [_]MenuEntry{
    .{ .kind = .item, .id = "set-default", .label = "Set as default example", .icon = .star },
    .{ .kind = .item, .id = "duplicate", .label = "Duplicate", .icon = .copy },
    .{ .kind = .item, .id = "rename", .label = "Rename", .icon = .pencil },
    .{ .kind = .separator },
    .{ .kind = .item, .id = "delete", .label = "Delete", .icon = .trash, .destructive = true },
};

// The sidebar ellipsis wires this: open the context menu for a row + kind.
// The row's id, copied: a caller's slice can live in a per-frame pool the page rewrites
// while the menu is up, and the action runs frames later.
var sidebar_id: [96]u8 = undefined;

pub fn open_sidebar(app: *App, kind: menu_kind.SidebarKind, id: []const u8) void {
    open_sidebar_part(app, kind, id, .all);
}

pub fn open_sidebar_part(app: *App, kind: menu_kind.SidebarKind, id: []const u8, part: menu_kind.SidebarPart) void {
    held_preview = null; // a long press sets it again after this
    const n = @min(id.len, sidebar_id.len);
    @memcpy(sidebar_id[0..n], id[0..n]);
    app.menu = .{ .sidebar = .{ .kind = kind, .id = sidebar_id[0..n], .part = part } };
    app.menu_state.reset();
    reset_sheet();
}
