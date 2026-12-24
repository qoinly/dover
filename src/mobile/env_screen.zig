// The phone's Environments tab: the environments as a choice list (the active one checked),
// then the active one's variables as rows that open a form (key, value, secret, enabled,
// delete). Edits persist through the real store when a field is left, so the store stays
// the one source of truth.
const dvex_dialog = @import("../modules/environments/dvex_dialog.zig");
const std = @import("std");
const var_rows = @import("../modules/variables/var_rows.zig");
const zigui = @import("zigui");
const platform = @import("platform.zig");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const model = @import("../model/root.zig");
const tabs = @import("../modules/tabs/tabs.zig");
const recovery = @import("../modules/variables/recovery.zig");
const environments = @import("../modules/environments/environments.zig");
const undo_toast = @import("../modules/environments/undo_toast.zig");
const color = @import("../modules/environments/color.zig");
const fonts = @import("../core/theme/fonts.zig");
const variable_input = @import("../core/widget/variable_input.zig");
const haptic = @import("haptic.zig");
const ta = zigui.kit.textarea;

const builtin = @import("builtin");

const EnvPick = struct { app: *App, id: []const u8 };
const VarRef = struct { app: *App, id: []const u8 };
const EnvFieldFocus = struct { app: *App, id: []const u8, is_key: bool };

// Inline editing: one shared editor buffer, the id of the variable it holds, and whether
// the key or the value is being edited. Key and value use distinct field ids (clear of
// the URL/KV ids) so switching between them reseeds the native editor; the edit persists
// through update_var when focus leaves.
const ENV_VAL_ID: u32 = 7000;
const ENV_KEY_ID: u32 = 7001;
var edit_field: zigui.TextField = .{};
var edit_id_buf: [64]u8 = undefined;
var edit_id_len: usize = 0;
var edit_is_key: bool = false;
var edit_seed: u64 = 0; // the text the field opened with, hashed: only a change is written
var edit_spans: [64]ta.TextSpan = undefined;

fn active_edit_id() u32 {
    return if (edit_is_key) ENV_KEY_ID else ENV_VAL_ID;
}

// `panes`: the tab sits in a pane beside the detail, with no page stack to push the form
// onto, so the form takes the pane's place and the list has its own Add row. `form` false
// builds the list even then (the page under the form, while Back's gesture shrinks it).
pub fn view(f: *Frame, app: *App, panes: bool, form: bool) *Node {
    const t = f.theme;
    // A form whose variable is gone (or whose store went away) is dropped first, so the
    // shell picks the list's scroll for whatever shows instead.
    if (pane_len > 0 and !var_exists(app, pane_req[0..pane_len])) pane_len = 0;
    const off = "The variable store could not be opened.";
    if (!app.vars_present) return note(f, "Variables unavailable", off);
    if (!app.vars_ok) return recovery.mobile_view(f, app);
    if (panes and form and pane_len > 0 and !scope_owns_pane) return pane_form(f, app);

    // A pending edit persists once its field loses focus (tapped away / tab switch).
    if (edit_id_len > 0 and app.editors.focused_input != active_edit_id()) commit_edit(app);

    const vs = app.var_store;
    const active = vs.active_environment;

    var envs: std.ArrayList(*Node) = .empty;
    envs.append(f.arena, env_tile(f, app, "", "No Environment", t.muted_foreground, null, active.len == 0)) catch {};
    for (vs.environments.items) |e| {
        envs.append(f.arena, env_tile(f, app, e.id, e.name, color.resolve(e.color), count_vars(app, e.id), std.mem.eql(u8, e.id, active))) catch {};
    }
    envs.append(f.arena, new_env_tile(f, app)) catch {};
    var kids: std.ArrayList(*Node) = .empty;
    // Values every request in the workspace gets, under any environment.
    kids.append(f.arena, zigui.adaptive.list_section(.{ .first = true, .divider_inset = ROW_EDGE }, f.arena.dupe(*Node, &.{zigui.adaptive.list_tile(.{
        .title = "Workspace Variables",
        .navigates = true,
        .on_click = zigui.on(App, open_workspace_vars),
        .ctx = app,
    })}) catch &.{})) catch {};
    sections(f, &kids, "Environment", envs.items, false, DOT_LEAD);
    // Variables to and from a passphrase-sealed .dvex file, as the desktop's manager offers.
    kids.append(f.arena, zigui.adaptive.list_section(.{ .header = "Transfer", .divider_inset = ROW_EDGE }, f.arena.dupe(*Node, &.{
        zigui.adaptive.list_tile(.{ .title = "Export Variables", .icon = .arrow_down_to_line, .on_click = zigui.on(App, export_vars), .ctx = app }),
        zigui.adaptive.list_tile(.{ .title = "Import Variables", .icon = .file_up, .on_click = zigui.on(App, import_vars), .ctx = app }),
    }) catch &.{})) catch {};

    if (active.len > 0) {
        var vars: std.ArrayList(*Node) = .empty;
        for (vs.variables.items) |v| {
            if (v.scope_type != .environment or !std.mem.eql(u8, v.scope_id, active)) continue;
            vars.append(f.arena, var_tile(f, app, v.id, v.key, v.value, v.enabled, v.secret)) catch {};
        }
        if (panes) vars.append(f.arena, add_tile(f, app)) catch {};
        if (vars.items.len == 0) {
            kids.append(f.arena, note(f, "No variables", "Tap + to add one to this environment.")) catch {};
        } else {
            sections(f, &kids, label_for_active(f, app), vars.items, false, ROW_EDGE);
        }
        if (active_env(app)) |e| env_settings(f, app, &kids, e);
    }
    kids.append(f.arena, zigui.col(.{ .height = 24, .shrink = 0 }, &.{})) catch {};
    return zigui.col(.{
        .grow = 1,
        .on_click = zigui.on(App, blur_edit), // a tap off any field commits + closes the editor
        .click_ctx = app,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn export_vars(app: *App) void {
    if (edit_id_len > 0) commit_edit(app); // the export sees the value being typed
    dvex_dialog.open_export(app);
}
fn import_vars(app: *App) void {
    dvex_dialog.open_import(app);
}

// A section holds at most SECTION_MAX rows (zigui's list cap): a longer list continues in
// headerless sections under the first.
const SECTION_MAX = 128;

pub fn sections(f: *Frame, out: *std.ArrayList(*Node), header: []const u8, rows: []const *Node, first: bool, inset: f32) void {
    std.debug.assert(rows.len > 0);
    std.debug.assert(header.len > 0);
    var at: usize = 0;
    while (at < rows.len) {
        const end = @min(rows.len, at + SECTION_MAX);
        const h: ?[]const u8 = if (at == 0) header else null;
        const sec = zigui.adaptive.list_section(.{ .header = h, .first = first and at == 0, .divider_inset = inset }, rows[at..end]);
        out.append(f.arena, sec) catch {};
        at = end;
    }
}

// Two panes: the Add row (a phone puts + in the bar) and the form in the pane's place.
// The Environment list's last row: a named environment, made active so the bar's + adds
// variables to it.
fn new_env_tile(f: *Frame, app: *App) *Node {
    return zigui.adaptive.list_tile(.{
        .title = "New Environment",
        .icon = .plus,
        .icon_color = f.theme.primary,
        .on_click = zigui.on(App, ask_new_env),
        .ctx = app,
    });
}

const NEW_ENV_ALERT_ID: u32 = 7010; // and 7011: the iOS alert's clear swaps its editor to it
var new_env_open = false;
var new_env_commit = false;
var new_env_field: zigui.TextField = .{};
var new_env_alert: zigui.cupertino.PullDownState = .{};
// The environment the name alert renames; none: it names a new one.
var rename_env: [64]u8 = undefined;
var rename_env_len: usize = 0;

fn ask_new_env(app: *App) void {
    rename_env_len = 0;
    ask_name(app, "");
}

fn ask_rename(app: *App) void {
    const e = active_env(app) orelse return;
    if (e.id.len > rename_env.len) return;
    @memcpy(rename_env[0..e.id.len], e.id);
    rename_env_len = e.id.len;
    if (e.name.len > new_env_field.buf.len) return app.toast("This name is too long to rename here.", .default);
    ask_name(app, e.name);
}

fn ask_name(app: *App, seed: []const u8) void {
    flush(app);
    haptic.tap();
    new_env_field.set(seed);
    new_env_alert = .{};
    new_env_commit = false;
    new_env_open = true;
}

// The platform's alert with a name field, Create off while the name is empty. Shown from the
// overlay chain, over the screen.
// What an alert confirmed last frame lands at the start of the next one, wherever the app is
// by then. Not in the list: it is not built behind a variable's form or on another tab, and a
// delete that waited for it would run unseen, later.
pub fn land(app: *App) void {
    land_new_env(app);
    land_delete(app);
}

// The name alert or the delete question is up: Back closes it, as it does any dialog.
pub fn alert_open() bool {
    return new_env_open or del_open;
}

// Back's answer to either alert: Cancel.
pub fn close_alert() void {
    new_env_open = false;
    new_env_commit = false;
    del_open = false;
    del_commit = false;
}

pub fn alert_view(f: *Frame, app: *App) ?*Node {
    if (delete_view(f, app)) |n| return n;
    if (!new_env_open) return null;
    const empty = std.mem.trim(u8, new_env_field.slice(), " ").len == 0;
    const renames = rename_env_len > 0;
    return zigui.adaptive.alert(f, .{
        .state = &new_env_alert,
        .title = if (renames) "Rename Environment" else "New Environment",
        .message = if (renames) null else "Name it for where requests go, like Staging.",
        .actions = &.{
            .{ .label = "Cancel", .style = .cancel },
            .{ .label = if (renames) "Rename" else "Create", .preferred = true, .disabled = empty },
        },
        .field = .{ .text = &new_env_field, .id = NEW_ENV_ALERT_ID, .placeholder = "Name" },
        .on_pick = new_env_picked,
        .on_close = new_env_closed,
        .ctx = app,
    });
}

fn new_env_picked(ctx: ?*anyopaque, index: usize) void {
    _ = ctx;
    if (index == 1) new_env_commit = true;
}

fn new_env_closed(ctx: ?*anyopaque, picked: ?usize) void {
    _ = ctx;
    _ = picked;
    new_env_open = false;
}

fn land_new_env(app: *App) void {
    if (!new_env_commit) return;
    new_env_commit = false;
    const name = std.mem.trim(u8, new_env_field.slice(), " ");
    if (name.len == 0 or !app.vars_ok) return;
    std.debug.assert(name.len <= new_env_field.slice().len);
    if (rename_env_len > 0) {
        const id = rename_env[0..rename_env_len];
        rename_env_len = 0;
        app.var_store.rename_environment(id, name) catch
            return app.toast("Couldn't rename the environment", .destructive);
        return environments.sync_name(app); // the bar shows the active one's name
    }
    const key = color.nth_key(app.var_store.environments.items.len);
    const id = app.var_store.add_environment(name, key) catch
        return app.toast("Couldn't create the environment", .destructive);
    std.debug.assert(id.len > 0);
    environments.set_active(app, id); // toasts if it can't
}

fn active_env(app: *App) ?*const @TypeOf(app.var_store.environments.items[0]) {
    const active = app.var_store.active_environment;
    if (active.len == 0) return null;
    for (app.var_store.environments.items) |*e| if (std.mem.eql(u8, e.id, active)) return e;
    return null;
}

// The active environment's own rows under its variables: its name (an alert renames it), its
// color (the row opens the choices under it), and Delete.
// The environment whose color choices are open; none: closed. Kept by id, so another
// environment made active (a tap, a workspace switch, a sync) shows its rows closed.
var colors_env: [64]u8 = undefined;
var colors_env_len: usize = 0;

fn colors_open(id: []const u8) bool {
    return colors_env_len > 0 and std.mem.eql(u8, colors_env[0..colors_env_len], id);
}

fn env_settings(f: *Frame, app: *App, out: *std.ArrayList(*Node), e: anytype) void {
    var name_buf: [16]u8 = undefined;
    const shade = f.arena.dupe(u8, color.title(&name_buf, e.color)) catch "";
    const rename = zigui.on(App, ask_rename);
    const colors = zigui.on(App, toggle_colors);
    const tile = zigui.adaptive.list_tile;
    const rows = [_]*Node{
        tile(.{ .title = "Name", .value = e.name, .on_click = rename, .ctx = app }),
        tile(.{ .title = "Color", .value = shade, .on_click = colors, .ctx = app }),
    };
    sections(f, out, "This Environment", &rows, false, ROW_EDGE);
    if (colors_open(e.id)) {
        const now = color.known(e.color);
        var picks: std.ArrayList(*Node) = .empty;
        for (color.swatches) |sw| {
            const chosen = std.mem.eql(u8, sw.key, now);
            picks.append(f.arena, color_tile(f, app, sw, chosen)) catch {};
        }
        const opts: zigui.adaptive.ListSection = .{ .divider_inset = DOT_LEAD };
        const section = zigui.adaptive.list_section;
        if (picks.items.len > 0) out.append(f.arena, section(opts, picks.items)) catch {};
    }
    out.append(f.arena, zigui.adaptive.list_section(.{ .divider_inset = ROW_EDGE }, &.{
        delete_row(f, "Delete Environment", zigui.on(App, ask_delete), app),
    })) catch {};
}

fn toggle_colors(app: *App) void {
    const e = active_env(app) orelse return;
    flush(app);
    haptic.tap();
    if (colors_open(e.id) or e.id.len > colors_env.len) {
        colors_env_len = 0;
        return;
    }
    @memcpy(colors_env[0..e.id.len], e.id);
    colors_env_len = e.id.len;
}

const ColorPick = struct { app: *App, key: []const u8 };

// A color as a choice row, like an environment above: its dot, its name, the platform's mark.
fn color_tile(f: *Frame, app: *App, sw: color.Swatch, chosen: bool) *Node {
    const p = f.arena.create(ColorPick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .key = sw.key };
    var buf: [16]u8 = undefined;
    const dot = zigui.Rgba.from_hex(sw.hex);
    return zigui.adaptive.list_tile(.{
        .title = f.arena.dupe(u8, color.title(&buf, sw.key)) catch sw.key,
        .leading = zigui.col(.{ .width = DOT_SLOT, .shrink = 0, .cross = .center }, &.{
            zigui.col(.{ .width = DOT, .height = DOT, .radius = DOT / 2, .bg = dot }, &.{}),
        }),
        .trailing = platform.choice_mark(f, chosen),
        .on_click = pick_color,
        .ctx = p,
    });
}

fn pick_color(ctx: ?*anyopaque) void {
    const p: *ColorPick = @ptrCast(@alignCast(ctx.?));
    const e = active_env(p.app) orelse return;
    haptic.select();
    colors_env_len = 0;
    p.app.var_store.recolor_environment(e.id, p.key) catch
        p.app.toast("Couldn't set the color", .destructive);
}

// A destructive row that fills its section, as Settings ends a form.
pub fn delete_row(f: *Frame, label: []const u8, on_click: zigui.ClickFn, ctx: ?*anyopaque) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = FORM_ROW_H,
        .cross = .center,
        .pad = .{ .px = FORM_PAD },
        .on_click = on_click,
        .click_ctx = ctx,
        .hover_bg = zigui.mix(zigui.adaptive.list_background(), t.foreground, 0.06),
    }, &.{zigui.text(label, .{ .size = FORM_TEXT, .color = t.destructive })});
}

// Delete asks first, naming the environment; its variables go with it, and the toast undoes it.
var del_open = false;
var del_commit = false;
var del_alert: zigui.cupertino.PullDownState = .{};
var del_env: [64]u8 = undefined;
var del_env_len: usize = 0;
var del_name: [64]u8 = undefined;
var del_name_len: usize = 0;

fn ask_delete(app: *App) void {
    const e = active_env(app) orelse return;
    if (e.id.len > del_env.len) return;
    flush(app);
    haptic.tap();
    @memcpy(del_env[0..e.id.len], e.id);
    del_env_len = e.id.len;
    const shown = environments.clipped(e.name, del_name.len);
    del_name_len = shown.len;
    @memcpy(del_name[0..del_name_len], shown);
    del_alert = .{};
    del_commit = false;
    del_open = true;
}

fn delete_view(f: *Frame, app: *App) ?*Node {
    if (!del_open) return null;
    const name = del_name[0..del_name_len];
    const title = std.fmt.allocPrint(f.arena, "Delete \"{s}\"?", .{name}) catch
        "Delete this environment?";
    return zigui.adaptive.alert(f, .{
        .state = &del_alert,
        .title = title,
        .message = "Its variables go with it. You can undo for a few seconds.",
        .actions = &.{
            .{ .label = "Cancel", .style = .cancel },
            .{ .label = "Delete", .style = .destructive },
        },
        .on_pick = delete_picked,
        .on_close = delete_closed,
        .ctx = app,
    });
}

fn delete_picked(ctx: ?*anyopaque, index: usize) void {
    _ = ctx;
    if (index == 1) del_commit = true;
}

fn delete_closed(ctx: ?*anyopaque, picked: ?usize) void {
    _ = ctx;
    _ = picked;
    del_open = false;
}

fn land_delete(app: *App) void {
    if (!del_commit) return;
    del_commit = false;
    if (del_env_len == 0 or !app.vars_ok) return;
    const id = del_env[0..del_env_len];
    const u = app.var_store.remove_environment_undoable(id) catch
        return app.toast("Couldn't delete the environment", .destructive);
    colors_env_len = 0;
    environments.sync_name(app); // it was the active one: the bar says No Environment now
    var buf: [96]u8 = undefined;
    const said = std.fmt.bufPrint(&buf, "\"{s}\" deleted", .{del_name[0..del_name_len]}) catch
        "Environment deleted";
    undo_toast.offer(app, said, u, id, undeleted);
}

fn undeleted(app: *App, id: []const u8) void {
    _ = id;
    environments.sync_name(app);
}

fn add_tile(f: *Frame, app: *App) *Node {
    return zigui.adaptive.list_tile(.{
        .title = "Add Variable",
        .icon = .plus,
        .icon_color = f.theme.primary,
        .on_click = zigui.on(App, add_variable),
        .ctx = app,
    });
}

var pane_req: [64]u8 = undefined;
var pane_len: usize = 0;
// The form's own scroll in the pane, back at the top each time a form opens, so it never
// opens at the list's offset nor leaves its own on the list after Back.
pub var form_scroll: zigui.ScrollState = .{};

// Set by the shell each frame: the detail pane shows a settings page, which holds the variable
// form itself, so this tab's list stays a list beside it.
pub var scope_owns_pane = false;

// Whether the pane shows a form (view drops a form whose variable is gone).
pub fn pane_form_shown() bool {
    std.debug.assert(pane_len <= pane_req.len);
    std.debug.assert(open_len <= open_req.len);
    return pane_len > 0;
}

fn pane_form(f: *Frame, app: *App) *Node {
    return zigui.col(.{ .grow = 1 }, &.{ pane_back(f, "Environments", "Variable", zigui.on(App, close_pane_form), app), var_form(f, app, pane_req[0..pane_len]) });
}

// A variable's form in a settings pane, its bar held above the form's own scroll. Pass
// form_scroll: opening a form starts it at the top (request_open).
pub fn pane_form_with(f: *Frame, app: *App, back_label: []const u8, scroll: *zigui.ScrollState) *Node {
    return zigui.col(.{ .grow = 1 }, &.{ pane_back(f, back_label, "Variable", zigui.on(App, close_pane_form), app), zigui.scroll(scroll, .{ .grow = 1 }, var_form(f, app, pane_req[0..pane_len])) });
}

// A pane's way back, as each platform draws it: iOS, the previous page's name after a chevron;
// Material, a small top app bar with the back arrow and this page's title.
pub fn pane_back(f: *Frame, back_label: []const u8, title: []const u8, on_back: zigui.ClickFn, ctx: ?*anyopaque) *Node {
    const t = f.theme;
    if (!is_cupertino) return pane_bar(f, title, on_back, ctx);
    return zigui.row(.{
        .height = 44,
        .cross = .center,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 12 },
        .on_click = on_back,
        .click_ctx = ctx,
        .semantics = &.{ .role = .button, .label = back_label },
    }, &.{
        zigui.icon(.chevron_left, .{ .size = 18, .color = t.primary }),
        zigui.text(back_label, .{ .size = FORM_TEXT, .color = t.primary }),
    });
}

// Material: the pane's own small top app bar, 64dp, a back arrow as a 48dp icon button 4 in
// and the title in Title Large, as the phone's pushed form has.
fn pane_bar(f: *Frame, title: []const u8, on_back: zigui.ClickFn, ctx: ?*anyopaque) *Node {
    const t = f.theme;
    std.debug.assert(!is_cupertino);
    return zigui.row(.{ .height = 64, .shrink = 0, .cross = .center }, &.{
        zigui.col(.{ .width = 4, .shrink = 0 }, &.{}),
        zigui.col(.{
            .width = 48,
            .height = 48,
            .shrink = 0,
            .radius = 24,
            .cross = .center,
            .justify = .center,
            .hover_bg = zigui.mix(t.background, t.foreground, 0.08),
            .on_click = on_back,
            .click_ctx = ctx,
            .semantics = &.{ .role = .button, .label = "Back" },
        }, &.{zigui.icon(.arrow_left, .{ .size = 24, .color = t.foreground })}),
        zigui.col(.{ .width = 20, .shrink = 0 }, &.{}), // the title 72 in, as the phone bar's
        zigui.text(title, .{ .size = 22, .color = t.foreground }),
    });
}

pub fn close_pane_form(app: *App) void {
    std.debug.assert(pane_len <= pane_req.len);
    leave_form(app, pane_req[0..pane_len]);
    pane_len = 0;
    std.debug.assert(!pane_form_open(app));
}

// Whether the panes show a variable's form in place of the list (see view).
pub fn pane_form_open(app: *App) bool {
    std.debug.assert(pane_len <= pane_req.len);
    std.debug.assert(draft_len <= draft_id.len);
    return pane_len > 0 and var_exists(app, pane_req[0..pane_len]);
}

// Leaving a variable's form saves what its field holds, and drops a variable that was added
// and left with neither a key nor a value (a + then Back).
pub fn leave_form(app: *App, id: []const u8) void {
    flush(app);
    // Left on a phone: an unfold later shows the list, not this form in the pane.
    if (pane_len > 0 and std.mem.eql(u8, pane_req[0..pane_len], id)) pane_len = 0;
    if (draft_len == 0 or !std.mem.eql(u8, draft_id[0..draft_len], id)) return;
    draft_len = 0;
    const v = find_var(app, id) orelse return;
    if (v.key.len == 0 and v.value.len == 0) app.var_store.remove_var(id) catch {};
}

// The variable + created, until its form is left.
var draft_id: [64]u8 = undefined;
var draft_len: usize = 0;

const is_cupertino = builtin.os.tag == .ios;
const DOT: f32 = 12;
// The dot centered where a row's icon sits: UIKit's 28pt tile 20 in and 12 to the text, or
// Material's 24dp leading slot 16 in and 16 to the text.
const DOT_SLOT: f32 = if (is_cupertino) 28 else 24;
const DOT_LEAD: f32 = if (is_cupertino) 20 + DOT_SLOT + 12 else 16 + DOT_SLOT + 16; // to the name
// Where the variable rows' dividers start: UIKit's 20pt edge. Material lists draw none.
pub const ROW_EDGE: f32 = if (is_cupertino) 20 else 16;

fn blur_edit(app: *App) void {
    flush(app);
}

// Commit any pending value edit and drop focus, on every way out of editing: a tap off the
// field, switching env, toggling a var, leaving the tab (the shell calls it).
pub fn flush(app: *App) void {
    if (edit_id_len == 0) return;
    commit_edit(app);
    const fi = app.editors.focused_input;
    if (fi == ENV_VAL_ID or fi == ENV_KEY_ID) app.editors.blur();
}

fn label_for_active(f: *Frame, app: *App) []const u8 {
    for (app.var_store.environments.items) |e| {
        if (std.mem.eql(u8, e.id, app.var_store.active_environment))
            return std.fmt.allocPrint(f.arena, "{s} Variables", .{e.name}) catch "Variables";
    }
    return "Variables";
}

fn count_vars(app: *App, env_id: []const u8) usize {
    var n: usize = 0;
    for (app.var_store.variables.items) |v| {
        if (v.scope_type == .environment and std.mem.eql(u8, v.scope_id, env_id)) n += 1;
    }
    return n;
}

// An environment as a choice row: its color dot, its name over how many variables it holds,
// and the platform's choice mark on the active one (a Settings choice list).
fn env_tile(f: *Frame, app: *App, id: []const u8, name: []const u8, dot: zigui.Rgba, vars: ?usize, active: bool) *Node {
    const p = f.arena.create(EnvPick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .id = id };
    const count_text = if (vars) |n| std.fmt.allocPrint(f.arena, "{d} variable{s}", .{ n, if (n == 1) "" else "s" }) catch "" else "";
    return zigui.adaptive.list_tile(.{
        .title = name,
        .subtitle = count_text,
        .leading = zigui.col(.{ .width = DOT_SLOT, .shrink = 0, .cross = .center }, &.{
            zigui.col(.{ .width = DOT, .height = DOT, .radius = DOT / 2, .bg = dot }, &.{}),
        }),
        .trailing = platform.choice_mark(f, active),
        .key = zigui.semantics.key_of(id),
        .on_click = pick_env,
        .ctx = p,
    });
}

// A row tap switches the active environment (persists). Mirrors the desktop env menu's
// on_select; set_active toasts on failure and refreshes app.env_name.
fn pick_env(ctx: ?*anyopaque) void {
    const p: *EnvPick = @ptrCast(@alignCast(ctx.?));
    flush(p.app);
    haptic.select();
    environments.set_active(p.app, p.id);
}

// A variable as a row: its key over its value (a secret masked, an off one marked), opening
// its form.
pub fn var_tile(f: *Frame, app: *App, id: []const u8, key: []const u8, value: []const u8, enabled: bool, secret: bool) *Node {
    const r = f.arena.create(VarRef) catch return zigui.col(.{}, &.{});
    r.* = .{ .app = app, .id = id };
    const shown = masked(value, secret);
    const sub = if (enabled) shown else std.fmt.allocPrint(f.arena, "Off \u{00b7} {s}", .{shown}) catch "Off";
    return zigui.adaptive.list_tile(.{
        .title = if (key.len > 0) key else "New variable",
        .subtitle = if (sub.len > 0) sub else "Empty",
        .navigates = true,
        .key = zigui.semantics.key_of(id),
        .on_click = open_var,
        .ctx = r,
    });
}

fn masked(value: []const u8, secret: bool) []const u8 {
    return if (secret) "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}" else value;
}

// Which variable's form the shell should push (its id), set by a row or the bar's +; and a
// request to pop it once its variable is gone (deleted from the form).
pub var open_req: [64]u8 = undefined;
pub var open_len: usize = 0;
pub var close_req: bool = false;

fn request_open(id: []const u8) void {
    if (id.len == 0) return; // ids come from store files
    std.debug.assert(pane_len <= pane_req.len);
    std.debug.assert(open_len <= open_req.len);
    const n = @min(id.len, open_req.len);
    @memcpy(open_req[0..n], id[0..n]);
    open_len = n;
    // Two panes take it from here (the shell has no page to push there).
    @memcpy(pane_req[0..n], id[0..n]);
    pane_len = n;
    form_scroll = .{};
}

fn open_var(ctx: ?*anyopaque) void {
    const r: *VarRef = @ptrCast(@alignCast(ctx.?));
    flush(r.app);
    request_open(r.id);
}

// The bar's +: a new, empty variable in the active environment, opened in its form with
// the keyboard on its key.
pub fn add_variable(app: *App) void {
    flush(app);
    haptic.tap();
    const active = app.var_store.active_environment;
    if (active.len == 0) return app.toast("Pick an environment first", .default);
    const new_id = app.var_store.add_var(.environment, active, "", "", "", false) catch
        return app.toast("Couldn't add a variable", .destructive);
    const n = @min(new_id.len, draft_id.len);
    @memcpy(draft_id[0..n], new_id[0..n]);
    draft_len = n;
    request_open(new_id);
    begin_edit(app, new_id, true);
}

// A new, empty variable in a collection's, folder's or the workspace's scope (a variant's when
// `variant_id` is set), opened in its form with the keyboard on its key.
pub fn add_scope_variable(app: *App, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8) void {
    flush(app);
    haptic.tap();
    const new_id = app.var_store.add_var(scope_type, scope_id, variant_id, "", "", false) catch
        return app.toast("Couldn't add a variable", .destructive);
    const n = @min(new_id.len, draft_id.len);
    @memcpy(draft_id[0..n], new_id[0..n]);
    draft_len = n;
    request_open(new_id);
    begin_edit(app, new_id, true);
}

fn open_workspace_vars(app: *App) void {
    flush(app);
    tabs.open_variables(app, .workspace, "");
    app.vars_panel.section = .variables;
    app.nav_open_request = true; // the shell pushes the scope page
}

pub fn has_active(app: *App) bool {
    return app.vars_ok and app.var_store.active_environment.len > 0;
}

fn find_var(app: *App, id: []const u8) ?*const @TypeOf(app.var_store.variables.items[0]) {
    for (app.var_store.variables.items) |*v| {
        if (std.mem.eql(u8, v.id, id)) return v;
    }
    return null;
}

pub fn var_exists(app: *App, id: []const u8) bool {
    return app.vars_ok and find_var(app, id) != null;
}

var secret_switch: zigui.adaptive.SwitchState = .{};
var enabled_switch: zigui.adaptive.SwitchState = .{};

// One variable as a form: its key and value as fields (the keyboard edits them in place,
// saved when the field is left), whether it is a secret and whether it is on, and Delete.
pub fn var_form(f: *Frame, app: *App, id: []const u8) *Node {
    if (!app.vars_ok) return note(f, "Variables unavailable", "The variable store could not be opened.");
    if (edit_id_len > 0 and app.editors.focused_input != active_edit_id()) commit_edit(app);
    // Gone: a form sliding out after its delete or a dropped draft shows only its background.
    const v = find_var(app, id) orelse return zigui.col(.{ .grow = 1, .bg = zigui.adaptive.list_background() }, &.{});
    const r = f.arena.create(VarRef) catch return note(f, "Variables unavailable", "");
    r.* = .{ .app = app, .id = v.id };
    const fields = zigui.adaptive.list_section(.{ .first = true, .divider_inset = FORM_PAD }, &.{
        form_row(f, app, v.id, true, "Key", key_cell(f, app, v.id, v.key, v.enabled)),
        form_row(f, app, v.id, false, "Value", value_cell(f, app, v.id, v.value, v.secret)),
    });
    const flags = zigui.adaptive.list_section(.{ .divider_inset = FORM_PAD }, &.{
        zigui.adaptive.list_tile(.{ .title = "Secret", .switch_state = &secret_switch, .switch_on = v.secret, .on_click = toggle_secret, .ctx = r }),
        zigui.adaptive.list_tile(.{ .title = "Enabled", .switch_state = &enabled_switch, .switch_on = v.enabled, .on_click = toggle_enabled, .ctx = r }),
    });
    const del = zigui.adaptive.list_section(.{ .divider_inset = FORM_PAD }, &.{
        delete_row(f, "Delete Variable", delete_var, r),
    });
    // A key or value longer than a field holds is shown, never edited: the field would cut it.
    const under = if (too_long(v.key)) long_note(f, v.key.len, true) else if (too_long(v.value)) long_note(f, v.value.len, false) else sync_note(f, v);
    return zigui.col(.{ .grow = 1, .bg = zigui.adaptive.list_background(), .on_click = zigui.on(App, blur_edit), .click_ctx = app }, &.{
        zigui.col(.{ .height = 16, .shrink = 0 }, &.{}),
        fields,
        under,
        flags,
        del,
    });
}

// Whether a stored key or value is longer than the editing field holds.
fn too_long(text: []const u8) bool {
    return text.len > edit_field.buf.len;
}

// Under the card when the key or value is too long to edit here, with its size.
fn long_note(f: *Frame, len: usize, is_key: bool) *Node {
    var buf: [128]u8 = undefined;
    const kb = @as(f64, @floatFromInt(len)) / 1024.0;
    const what = if (is_key) "This key" else "This value";
    const line = std.fmt.bufPrint(&buf, "{s} is {d:.1} KB, too long to edit here. Dover keeps it as it is.", .{ what, kb }) catch "Too long to edit here. Dover keeps it as it is.";
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 18, .shrink = 0 }, &.{}),
        zigui.row(.{}, &.{
            zigui.col(.{ .width = NOTE_INSET, .shrink = 0 }, &.{}),
            zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(f.arena.dupe(u8, line) catch "Too long to edit here.", .{ .size = 13, .color = f.theme.muted_foreground })}),
            zigui.col(.{ .width = NOTE_INSET, .shrink = 0 }, &.{}),
        }),
    });
}

// The form opens with its switches where its variable is, not sliding from the last form's.
pub fn reset_form() void {
    secret_switch = .{};
    enabled_switch = .{};
}

const FORM_TEXT: f32 = if (is_cupertino) 17 else 16;
const FORM_ROW_H: f32 = if (is_cupertino) 52 else 56;
// Material: the 16dp edge of the switch rows below, and the label column of the auth form.
const FORM_PAD: f32 = if (is_cupertino) 20 else 16;
const FORM_LABEL_W: f32 = if (is_cupertino) 64 else 80;
const NOTE_INSET: f32 = 16 + FORM_PAD; // the card's margin, then its labels' inset
const FIELD_INSET: f32 = 12; // a frameless field's text inset; idle text sits where typing starts

// The whole row (its label too) starts editing its field, not just the text inside it.
fn form_row(f: *Frame, app: *App, id: []const u8, is_key: bool, label: []const u8, field: *Node) *Node {
    const p = f.arena.create(EnvFieldFocus) catch return field;
    p.* = .{ .app = app, .id = id, .is_key = is_key };
    return zigui.row(.{
        .height = FORM_ROW_H,
        .cross = .center,
        .pad = .{ .px = FORM_PAD },
        .gap = .{ .px = 12 },
        .on_click = start_edit,
        .click_ctx = p,
    }, &.{
        zigui.col(.{ .width = FORM_LABEL_W, .shrink = 0 }, &.{zigui.text(label, .{ .size = FORM_TEXT, .color = f.theme.foreground })}),
        zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{field}),
    });
}

// The key field: an input while focused, else its text as the tap target that starts editing.
fn key_cell(f: *Frame, app: *App, id: []const u8, key: []const u8, enabled: bool) *Node {
    const t = f.theme;
    const editing = app.editors.focused_input == ENV_KEY_ID and edit_is_key and edit_id_len > 0 and std.mem.eql(u8, edit_id_buf[0..edit_id_len], id);
    if (editing) return zigui.text_input(&edit_field, .{
        .keyboard = .plain, // code-like text: no suggestions or corrections
        .id = ENV_KEY_ID,
        .focused = true,
        .frameless = true,
        .placeholder = "NAME",
        .on_focus = zigui.on(App, refocus),
        .font_family = fonts.mono,
        .font_size = FORM_TEXT,
    });
    const p = f.arena.create(EnvFieldFocus) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .id = id, .is_key = true };
    const shown = if (key.len > 0) key else "NAME";
    return idle_text(shown, if (key.len == 0) t.muted_foreground else if (enabled) t.foreground else t.muted_foreground, p);
}

// The value field: a {{var}}-colored input while focused, else its text (a secret masked).
fn value_cell(f: *Frame, app: *App, id: []const u8, value: []const u8, secret: bool) *Node {
    const t = f.theme;
    const editing = app.editors.focused_input == ENV_VAL_ID and !edit_is_key and edit_id_len > 0 and std.mem.eql(u8, edit_id_buf[0..edit_id_len], id);
    if (editing) return zigui.text_input(&edit_field, .{
        .keyboard = .plain, // code-like text: no suggestions or corrections
        .id = ENV_VAL_ID,
        .focused = true,
        .frameless = true,
        .placeholder = "value",
        .kind = if (secret) .password else .text,
        .on_focus = zigui.on(App, refocus),
        .spans = if (secret) &.{} else variable_input.token_spans(f, edit_field.slice(), &edit_spans, null),
        .font_family = fonts.mono,
        .font_size = FORM_TEXT,
    });
    const p = f.arena.create(EnvFieldFocus) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .id = id, .is_key = false };
    const shown = if (value.len > 0) masked(value, secret) else "value";
    return idle_text(shown, t.muted_foreground, p);
}

// An open field a sync changed under it keeps what it showed (the native editor holds that
// text), so a note under the card says so; leaving the field shows the new value, as an
// untouched field writes nothing.
fn sync_note(f: *Frame, v: anytype) *Node {
    const editing = edit_id_len > 0 and std.mem.eql(u8, edit_id_buf[0..edit_id_len], v.id);
    const now = if (edit_is_key) v.key else v.value;
    if (!editing or !var_rows.synced_under(edit_field.slice(), edit_seed, now)) return zigui.col(.{}, &.{});
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 18, .shrink = 0 }, &.{}), // the text sits midway between the two cards
        zigui.row(.{}, &.{
            zigui.col(.{ .width = NOTE_INSET, .shrink = 0 }, &.{}),
            zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text("Changed by a sync. Leave the field to see it.", .{ .size = 13, .color = f.theme.muted_foreground })}),
            zigui.col(.{ .width = NOTE_INSET, .shrink = 0 }, &.{}),
        }),
    });
}

fn idle_text(s: []const u8, c: zigui.Rgba, p: *EnvFieldFocus) *Node {
    std.debug.assert(s.len > 0);
    return zigui.row(.{ .height = 36, .cross = .center, .on_click = start_edit, .click_ctx = p }, &.{
        zigui.col(.{ .width = FIELD_INSET, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(s, .{ .size = FORM_TEXT, .font_family = fonts.mono, .color = c, .truncate = true })}),
    });
}

fn start_edit(ctx: ?*anyopaque) void {
    const p: *EnvFieldFocus = @ptrCast(@alignCast(ctx.?));
    begin_edit(p.app, p.id, p.is_key);
}

// Begin editing a key or value: commit any other pending edit, seed the buffer from the
// store (re-looked-up by id so no stale slice is held), and focus the matching field.
fn begin_edit(app: *App, id: []const u8, is_key: bool) void {
    const same = edit_id_len > 0 and edit_is_key == is_key and std.mem.eql(u8, edit_id_buf[0..edit_id_len], id);
    // Already editing this field (a tap on its row): keep what is typed, just keep the focus.
    if (same) return app.editors.focus_input(active_edit_id());
    if (edit_id_len > 0) commit_edit(app);
    const stored = find_var(app, id) orelse return;
    if (too_long(if (is_key) stored.key else stored.value)) return; // shown, not edited: see long_note
    edit_is_key = is_key;
    for (app.var_store.variables.items) |*v| {
        if (std.mem.eql(u8, v.id, id)) {
            edit_field.set(if (is_key) v.key else v.value);
            edit_seed = var_rows.seed(edit_field.slice());
            const n = @min(id.len, edit_id_buf.len);
            @memcpy(edit_id_buf[0..n], id[0..n]);
            edit_id_len = n;
            break;
        }
    }
    app.editors.focus_input(active_edit_id());
}

// A tap on the already-focused field keeps focus without reseeding (never clobber edits).
fn refocus(app: *App) void {
    app.editors.focus_input(active_edit_id());
}

fn commit_edit(app: *App) void {
    const id = edit_id_buf[0..edit_id_len];
    if (var_rows.write_field(app.var_store, id, edit_is_key, edit_field.slice(), edit_seed) == .gone)
        app.toast("That variable was removed by a sync; your edit wasn't kept.", .default);
    edit_id_len = 0;
}

fn toggle_secret(ctx: ?*anyopaque) void {
    const r: *VarRef = @ptrCast(@alignCast(ctx.?));
    flip(r, .secret);
}

fn toggle_enabled(ctx: ?*anyopaque) void {
    const r: *VarRef = @ptrCast(@alignCast(ctx.?));
    flip(r, .enabled);
}

fn flip(r: *VarRef, which: enum { secret, enabled }) void {
    flush(r.app);
    haptic.select();
    const v = find_var(r.app, r.id) orelse return;
    const sec = if (which == .secret) !v.secret else v.secret;
    const on = if (which == .enabled) !v.enabled else v.enabled;
    r.app.var_store.update_var(v.id, v.key, v.value, on, sec) catch {};
}

fn delete_var(ctx: ?*anyopaque) void {
    const r: *VarRef = @ptrCast(@alignCast(ctx.?));
    flush(r.app); // commit any in-progress edit before the list shifts
    haptic.tap();
    r.app.var_store.remove_var(r.id) catch return r.app.toast("Couldn't delete the variable", .destructive);
    close_req = true;
    r.app.toast("Variable deleted", .default);
}

pub fn note(f: *Frame, title: []const u8, line: []const u8) *Node {
    const t = f.theme;
    return zigui.col(.{ .cross = .center, .gap = .{ .px = 6 }, .pad = .{ .px = 28 } }, &.{
        zigui.text(title, .{ .size = FORM_TEXT, .weight = .semi_bold, .color = t.foreground }),
        zigui.text(line, .{ .size = if (is_cupertino) 15 else 14, .color = t.muted_foreground }),
    });
}
