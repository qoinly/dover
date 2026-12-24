const std = @import("std");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const tabs = @import("../tabs/tabs.zig");
const variant_dialog = @import("variant_dialog.zig");

const MenuEntry = zigui.MenuEntry;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// The active variables tab, or null.
fn active(app: *App) ?model.Tab {
    if (app.active_tab >= app.tabs.len) return null;
    const t = app.tabs[app.active_tab];
    return if (t.kind == .variables) t else null;
}

fn find_variant(app: *App, id: []const u8) ?model.Variant {
    for (app.var_store.variants.items) |v| if (eql(v.id, id)) return v;
    return null;
}

// The switcher's display label: the active variant name, or "Defaults".
pub fn active_label(app: *App) []const u8 {
    const tab = active(app) orelse return "Defaults";
    if (tab.variant_id.len == 0) return "Defaults";
    return if (find_variant(app, tab.variant_id)) |v| v.name else "Defaults";
}

pub fn items(f: *zigui.Frame, app: *App) []const MenuEntry {
    var out: std.ArrayList(MenuEntry) = .empty;
    const tab = active(app) orelse return &.{};
    out.append(f.arena, .{ .kind = .label, .label = "Variants" }) catch {};
    out.append(f.arena, .{ .kind = .separator }) catch {};
    out.append(f.arena, .{ .kind = .checkbox, .id = "vdef", .label = "Defaults", .checked = tab.variant_id.len == 0 }) catch {};
    if (app.vars_ok) for (app.var_store.variants.items) |v| {
        if (v.scope_type != tab.scope_type or !eql(v.scope_id, tab.scope_id)) continue;
        out.append(f.arena, .{
            .kind = .checkbox,
            .id = std.fmt.allocPrint(f.arena, "v:{s}", .{v.id}) catch continue,
            .label = v.name,
            .checked = eql(v.id, tab.variant_id),
            // Inert = no environment bound, so it never resolves.
            .shortcut = if (v.environment_ids.len == 0) "inert · no environment" else "",
        }) catch {};
    };
    out.append(f.arena, .{ .kind = .separator }) catch {};
    out.append(f.arena, .{ .kind = .item, .id = "vadd", .label = "Add variant", .icon = .plus }) catch {};
    if (tab.variant_id.len > 0) if (find_variant(app, tab.variant_id)) |v| {
        out.append(f.arena, .{ .kind = .item, .id = "vren", .label = std.fmt.allocPrint(f.arena, "Rename \"{s}\"", .{v.name}) catch "Rename variant", .icon = .pencil }) catch {};
        out.append(f.arena, .{ .kind = .item, .id = "vdel", .label = std.fmt.allocPrint(f.arena, "Delete \"{s}\"", .{v.name}) catch "Delete variant", .icon = .trash, .destructive = true }) catch {};
    };
    return out.toOwnedSlice(f.arena) catch &.{};
}

// Route a variant-menu selection; returns true when handled.
pub fn on_select(app: *App, id: []const u8) bool {
    if (eql(id, "vdef")) {
        tabs.set_active_variant(app, "");
        return true;
    }
    if (std.mem.startsWith(u8, id, "v:")) {
        tabs.set_active_variant(app, id[2..]);
        return true;
    }
    if (eql(id, "vadd")) {
        variant_dialog.open_add(app);
        return true;
    }
    if (eql(id, "vren")) {
        variant_dialog.open_rename(app);
        return true;
    }
    if (eql(id, "vdel")) {
        del(app);
        return true;
    }
    return false;
}

fn del(app: *App) void {
    const tab = active(app) orelse return;
    if (tab.variant_id.len == 0 or !app.vars_ok) return;
    app.var_store.remove_variant(tab.variant_id) catch {
        app.toast("Couldn't delete variant", .destructive);
        return;
    };
    tabs.set_active_variant(app, "");
}

// Toggle one environment binding for the active variant.
pub fn toggle_env(app: *App, env_id: []const u8) void {
    const tab = active(app) orelse return;
    if (tab.variant_id.len == 0 or !app.vars_ok) return;
    const v = find_variant(app, tab.variant_id) orelse return;
    var list: std.ArrayList([]const u8) = .empty;
    var removed = false;
    for (v.environment_ids) |e| {
        if (eql(e, env_id)) {
            removed = true;
        } else list.append(app.sys.gpa, e) catch {};
    }
    if (!removed) list.append(app.sys.gpa, env_id) catch {};
    defer list.deinit(app.sys.gpa);
    app.var_store.set_variant_envs(tab.variant_id, list.items) catch {};
}
