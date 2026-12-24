// A phone's settings page for a collection, a folder or the workspace: which variant is shown
// (collections and folders), the environments a variant belongs to, the variables of that
// choice as rows that open the variable form, the values inherited from above, and a row to the
// Auth page. The variable rows and form are the Environments tab's, so editing works the same.

const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../app.zig").App;
const model = @import("../model/root.zig");
const ids = @import("../store/ids.zig");
const env_screen = @import("env_screen.zig");
const inherited = @import("../modules/variables/inherited.zig");
const recovery = @import("../modules/variables/recovery.zig");
const haptic = @import("haptic.zig");

pub const ROUTE = "scope";

const is_cupertino = builtin.os.tag == .ios;
const NAME_ALERT_ID: u32 = 7020; // and 7021: the iOS alert's clear swaps its editor to it
const ENV_MAX = 32;

// The variant shown, kept per scope: another scope opens at its defaults.
var shown_scope: [ids.SAFE_MAX]u8 = undefined;
var shown_scope_len: usize = 0;
var shown_variant: [ids.SAFE_MAX]u8 = undefined;
var shown_variant_len: usize = 0;

// Kept by row position, so they start over whenever the variant shown changes.
var env_switches: [ENV_MAX]zigui.adaptive.SwitchState = @splat(.{});

fn show_variant(id: []const u8) void {
    shown_variant_len = @min(id.len, shown_variant.len);
    @memcpy(shown_variant[0..shown_variant_len], id[0..shown_variant_len]);
    env_switches = @splat(.{});
}

fn variant_id() []const u8 {
    return shown_variant[0..shown_variant_len];
}

fn follow_scope(scope_id: []const u8) void {
    if (std.mem.eql(u8, shown_scope[0..shown_scope_len], scope_id)) return;
    shown_scope_len = @min(scope_id.len, shown_scope.len);
    @memcpy(shown_scope[0..shown_scope_len], scope_id[0..shown_scope_len]);
    show_variant("");
}

fn find_variant(app: *App, id: []const u8) ?model.Variant {
    for (app.var_store.variants.items) |v| if (std.mem.eql(u8, v.id, id)) return v;
    return null;
}

fn has_auth(scope_type: model.Scope) bool {
    return scope_type == .collection or scope_type == .folder;
}

pub fn view(f: *Frame, app: *App, scope_type: model.Scope, scope_id: []const u8) *Node {
    if (!app.vars_ok) {
        // The auth is in the scope's file, not the variable store, so it stays reachable.
        var kids: std.ArrayList(*Node) = .empty;
        kids.append(f.arena, recovery.mobile_view(f, app)) catch {};
        if (has_auth(scope_type)) kids.append(f.arena, auth_section(f, app)) catch {};
        return zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{});
    }
    follow_scope(scope_id);
    // A variant deleted elsewhere (a sync, the desktop) falls back to the defaults.
    if (shown_variant_len > 0 and find_variant(app, variant_id()) == null) shown_variant_len = 0;

    var kids: std.ArrayList(*Node) = .empty;
    if (has_auth(scope_type)) variant_section(f, app, &kids, scope_type, scope_id);
    if (shown_variant_len > 0) variant_settings(f, app, &kids);
    variables_section(f, app, &kids, scope_type, scope_id);
    inherited_section(f, app, &kids, scope_type, scope_id);
    if (has_auth(scope_type)) kids.append(f.arena, auth_section(f, app)) catch {};
    kids.append(f.arena, zigui.col(.{ .height = 24, .shrink = 0 }, &.{})) catch {};
    return zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{});
}

const Pick = struct { app: *App, id: [ids.SAFE_MAX]u8 = undefined, len: usize = 0 };

fn pick_variant(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    env_screen.flush(p.app);
    haptic.tap();
    show_variant(p.id[0..p.len]);
}

fn choice_tile(f: *Frame, app: *App, id: []const u8, title: []const u8, chosen: bool) *Node {
    const p = f.arena.create(Pick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app };
    p.len = @min(id.len, p.id.len);
    @memcpy(p.id[0..p.len], id[0..p.len]);
    return zigui.adaptive.list_tile(.{
        .title = title,
        .leading = zigui.adaptive.choice(.{ .selected = chosen }),
        .on_click = pick_variant,
        .ctx = p,
    });
}

// Defaults, then each variant of the scope, then New Variant.
fn variant_section(f: *Frame, app: *App, out: *std.ArrayList(*Node), scope_type: model.Scope, scope_id: []const u8) void {
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, choice_tile(f, app, "", "Defaults", shown_variant_len == 0)) catch {};
    for (app.var_store.variants.items) |v| {
        if (v.scope_type != scope_type or !std.mem.eql(u8, v.scope_id, scope_id)) continue;
        rows.append(f.arena, choice_tile(f, app, v.id, v.name, std.mem.eql(u8, v.id, variant_id()))) catch {};
    }
    rows.append(f.arena, zigui.adaptive.list_tile(.{
        .title = "New Variant",
        .icon = .plus,
        .on_click = zigui.on(App, ask_new_variant),
        .ctx = app,
    })) catch {};
    env_screen.sections(f, out, "Variant", rows.items, true, env_screen.ROW_EDGE);
    out.append(f.arena, zigui.adaptive.section_note("A variant is another set of values for this scope, picked when you send.")) catch {};
}

const EnvRef = struct { app: *App, id: [ids.SAFE_MAX]u8 = undefined, len: usize = 0 };

fn toggle_env(ctx: ?*anyopaque) void {
    const r: *EnvRef = @ptrCast(@alignCast(ctx.?));
    const v = find_variant(r.app, variant_id()) orelse return;
    const env_id = r.id[0..r.len];
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(r.app.sys.gpa);
    var had = false;
    for (v.environment_ids) |e| {
        if (std.mem.eql(u8, e, env_id)) {
            had = true;
            continue;
        }
        list.append(r.app.sys.gpa, e) catch return;
    }
    if (!had) list.append(r.app.sys.gpa, env_id) catch return;
    r.app.var_store.set_variant_envs(v.id, list.items) catch
        r.app.toast("Couldn't change the environments", .destructive);
}

// The shown variant's environments (it is used only under one of them), Rename and Delete.
fn variant_settings(f: *Frame, app: *App, out: *std.ArrayList(*Node)) void {
    const v = find_variant(app, variant_id()) orelse return;
    var rows: std.ArrayList(*Node) = .empty;
    for (app.var_store.environments.items, 0..) |e, i| {
        if (i == ENV_MAX) break;
        const r = f.arena.create(EnvRef) catch continue;
        r.* = .{ .app = app };
        r.len = @min(e.id.len, r.id.len);
        @memcpy(r.id[0..r.len], e.id[0..r.len]);
        var on = false;
        for (v.environment_ids) |b| on = on or std.mem.eql(u8, b, e.id);
        rows.append(f.arena, zigui.adaptive.list_tile(.{
            .title = e.name,
            .switch_state = &env_switches[i],
            .switch_on = on,
            .on_click = toggle_env,
            .ctx = r,
        })) catch {};
    }
    if (rows.items.len == 0) {
        out.append(f.arena, env_screen.note(f, "No environments", "Make one in the Envs tab, then turn it on here.")) catch {};
    } else {
        env_screen.sections(f, out, "Used in", rows.items, false, env_screen.ROW_EDGE);
        const bound = v.environment_ids.len > 0;
        out.append(f.arena, zigui.adaptive.section_note(if (bound)
            "This variant is offered when one of these environments is active."
        else
            "Turn on an environment, or this variant is never used.")) catch {};
    }
    var acts: std.ArrayList(*Node) = .empty;
    acts.append(f.arena, zigui.adaptive.list_tile(.{
        .title = "Rename Variant",
        .on_click = zigui.on(App, ask_rename_variant),
        .ctx = app,
    })) catch {};
    acts.append(f.arena, env_screen.delete_row(f, "Delete Variant", zigui.on(App, ask_delete_variant), app)) catch {};
    out.append(f.arena, zigui.adaptive.list_section(.{ .divider_inset = env_screen.ROW_EDGE }, acts.items)) catch {};
}

const AddRef = struct { app: *App, scope_type: model.Scope, scope_id: [ids.SAFE_MAX]u8 = undefined, len: usize = 0 };

fn add_variable(ctx: ?*anyopaque) void {
    const r: *AddRef = @ptrCast(@alignCast(ctx.?));
    env_screen.add_scope_variable(r.app, r.scope_type, r.scope_id[0..r.len], variant_id());
}

fn variables_section(f: *Frame, app: *App, out: *std.ArrayList(*Node), scope_type: model.Scope, scope_id: []const u8) void {
    var rows: std.ArrayList(*Node) = .empty;
    for (app.var_store.variables.items) |v| {
        if (v.scope_type != scope_type or !std.mem.eql(u8, v.scope_id, scope_id)) continue;
        if (!std.mem.eql(u8, v.variant_id, variant_id())) continue;
        rows.append(f.arena, env_screen.var_tile(f, app, v.id, v.key, v.value, v.enabled, v.secret)) catch {};
    }
    const r = f.arena.create(AddRef) catch return;
    r.* = .{ .app = app, .scope_type = scope_type };
    r.len = @min(scope_id.len, r.scope_id.len);
    @memcpy(r.scope_id[0..r.len], scope_id[0..r.len]);
    rows.append(f.arena, zigui.adaptive.list_tile(.{
        .title = "Add Variable",
        .icon = .plus,
        .on_click = add_variable,
        .ctx = r,
    })) catch {};
    const header = if (shown_variant_len > 0)
        (if (find_variant(app, variant_id())) |v| std.fmt.allocPrint(f.arena, "Variables in {s}", .{v.name}) catch "Variables" else "Variables")
    else
        "Variables";
    env_screen.sections(f, out, header, rows.items, scope_type == .workspace, env_screen.ROW_EDGE);
    if (shown_variant_len > 0)
        out.append(f.arena, zigui.adaptive.section_note("Names this variant leaves out keep their default values.")) catch {};
}

// What this scope gets from above, read-only, each with where it comes from.
fn inherited_section(f: *Frame, app: *App, out: *std.ArrayList(*Node), scope_type: model.Scope, scope_id: []const u8) void {
    // The workspace is the bottom layer: the environment overrides it rather than passing down.
    if (scope_type == .workspace) return;
    const list = inherited.compute(f.arena, app, scope_type, scope_id, variant_id());
    if (list.len == 0) return;
    var rows: std.ArrayList(*Node) = .empty;
    for (list) |row| {
        rows.append(f.arena, zigui.adaptive.list_tile(.{
            .title = row.name,
            .subtitle = std.fmt.allocPrint(f.arena, "{s} \u{00b7} {s}", .{ if (row.is_secret) "Secret" else row.value, row.source }) catch row.source,
        })) catch {};
    }
    env_screen.sections(f, out, "Inherited", rows.items, false, env_screen.ROW_EDGE);
}

fn auth_section(f: *Frame, app: *App) *Node {
    return zigui.adaptive.list_section(.{ .raised = true, .divider_inset = 20 }, f.arena.dupe(*Node, &.{zigui.adaptive.list_tile(.{
        .title = "Auth",
        .value = auth_value(app),
        .navigates = true,
        .on_click = zigui.on(App, open_auth),
        .ctx = app,
    })}) catch &.{});
}

fn auth_value(app: *App) []const u8 {
    const i = app.active_tab;
    if (i >= app.tabs.len) return "";
    const a = app.store.container_auth(app.tabs[i].scope_id) orelse return "";
    return switch (a.kind) {
        .inherit => if (app.tabs[i].scope_type == .collection) model.Auth.kind_label(.none) else model.Auth.kind_label(.inherit),
        else => model.Auth.kind_label(a.kind),
    };
}

// The shell pushes the Auth page when this is set.
pub var auth_req = false;

fn open_auth(app: *App) void {
    env_screen.flush(app);
    app.vars_panel.section = .auth;
    auth_req = true;
}

// The name alert (New Variant, Rename Variant) and the delete question, over the screen from the
// overlay chain, landing at the start of the next frame as the Environments tab's do.
var name_open = false;
var name_commit = false;
var name_field: zigui.TextField = .{};
var name_alert: zigui.cupertino.PullDownState = .{};
var renaming = false;
var del_open = false;
var del_commit = false;
var del_alert: zigui.cupertino.PullDownState = .{};

fn ask_new_variant(app: *App) void {
    env_screen.flush(app);
    haptic.tap();
    renaming = false;
    name_field.set("");
    name_alert = .{};
    name_commit = false;
    name_open = true;
}

fn ask_rename_variant(app: *App) void {
    const v = find_variant(app, variant_id()) orelse return;
    env_screen.flush(app);
    haptic.tap();
    renaming = true;
    name_field.set(v.name[0..@min(v.name.len, name_field.buf.len)]);
    name_alert = .{};
    name_commit = false;
    name_open = true;
}

fn ask_delete_variant(app: *App) void {
    if (find_variant(app, variant_id()) == null) return;
    env_screen.flush(app);
    haptic.tap();
    del_alert = .{};
    del_commit = false;
    del_open = true;
}

pub fn alert_open() bool {
    return name_open or del_open;
}

pub fn close_alert() void {
    name_open = false;
    name_commit = false;
    del_open = false;
    del_commit = false;
}

pub fn alert_view(f: *Frame, app: *App) ?*Node {
    if (del_open) {
        const v = find_variant(app, variant_id());
        const title = if (v) |x| std.fmt.allocPrint(f.arena, "Delete \"{s}\"?", .{x.name}) catch "Delete this variant?" else "Delete this variant?";
        return zigui.adaptive.alert(f, .{
            .state = &del_alert,
            .title = title,
            .message = "Its values go with it.",
            .actions = &.{
                .{ .label = "Cancel", .style = .cancel },
                .{ .label = "Delete", .style = .destructive },
            },
            .on_pick = del_picked,
            .on_close = del_closed,
            .ctx = app,
        });
    }
    if (!name_open) return null;
    const empty = std.mem.trim(u8, name_field.slice(), " ").len == 0;
    return zigui.adaptive.alert(f, .{
        .state = &name_alert,
        .title = if (renaming) "Rename Variant" else "New Variant",
        .message = if (renaming) null else "Name it for what it changes, like EU or a customer.",
        .actions = &.{
            .{ .label = "Cancel", .style = .cancel },
            .{ .label = if (renaming) "Rename" else "Create", .preferred = true, .disabled = empty },
        },
        .field = .{ .text = &name_field, .id = NAME_ALERT_ID, .placeholder = "Name" },
        .on_pick = name_picked,
        .on_close = name_closed,
        .ctx = app,
    });
}

fn name_picked(ctx: ?*anyopaque, index: usize) void {
    _ = ctx;
    if (index == 1) name_commit = true;
}
fn name_closed(ctx: ?*anyopaque, picked: ?usize) void {
    _ = ctx;
    _ = picked;
    name_open = false;
}
fn del_picked(ctx: ?*anyopaque, index: usize) void {
    _ = ctx;
    if (index == 1) del_commit = true;
}
fn del_closed(ctx: ?*anyopaque, picked: ?usize) void {
    _ = ctx;
    _ = picked;
    del_open = false;
}

// What an alert confirmed last frame, applied at the start of this one. The scope is the active
// tab's, the one this page shows.
pub fn land(app: *App) void {
    if (!app.vars_ok) return;
    const i = app.active_tab;
    if (i >= app.tabs.len or app.tabs[i].kind != .variables) {
        name_commit = false;
        del_commit = false;
        return;
    }
    const tab = app.tabs[i];
    if (name_commit) {
        name_commit = false;
        const name = std.mem.trim(u8, name_field.slice(), " ");
        if (name.len == 0) return;
        if (renaming) {
            app.var_store.rename_variant(variant_id(), name) catch
                return app.toast("Couldn't rename the variant", .destructive);
            return;
        }
        // A new variant starts under the active environment, so it is offered right away.
        const active = app.var_store.active_environment;
        const envs: []const []const u8 = if (active.len > 0) &.{active} else &.{};
        const id = app.var_store.add_variant(tab.scope_type, tab.scope_id, name, envs) catch
            return app.toast("Couldn't add the variant", .destructive);
        show_variant(id);
        return;
    }
    if (del_commit) {
        del_commit = false;
        app.var_store.remove_variant(variant_id()) catch
            return app.toast("Couldn't delete the variant", .destructive);
        show_variant("");
    }
}

test "a scope page keeps its variant only for that scope" {
    shown_variant_len = 0;
    follow_scope("col_a");
    @memcpy(shown_variant[0..3], "vnt");
    shown_variant_len = 3;
    follow_scope("col_a");
    try std.testing.expectEqual(@as(usize, 3), shown_variant_len);
    follow_scope("col_b");
    try std.testing.expectEqual(@as(usize, 0), shown_variant_len);
}
