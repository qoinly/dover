const std = @import("std");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const color = @import("color.zig");
const MenuEntry = zigui.MenuEntry;

// The top-bar environment picker: only the active-environment selection. Creating and
// editing environments is the manager's (manager.zig).

// Set the active environment (an id, or "" for none), persist it, and refresh the
// top-bar label.
pub fn set_active(app: *App, id: []const u8) void {
    if (!app.vars_ok) return;
    app.var_store.set_active_environment(id) catch {
        app.toast("Couldn't switch environment", .destructive);
        return;
    };
    sync_name(app);
}

// Point app.env_name at the active environment's name (a stable VarStore-arena slice) or
// "No Environment". Call at boot, after a workspace switch, and after set_active.
pub fn sync_name(app: *App) void {
    app.env_name = "No Environment";
    if (!app.vars_ok) return;
    const active = app.var_store.active_environment;
    if (active.len == 0) return;
    for (app.var_store.environments.items) |env| {
        if (std.mem.eql(u8, env.id, active)) {
            app.env_name = env.name;
            return;
        }
    }
}

// Row ids are the environment ids (stable VarStore-arena slices); "No Environment" and
// Manage use literal ids.
pub fn dropdown_items(f: *zigui.Frame, app: *App) []const MenuEntry {
    const t = f.theme;
    var items: std.ArrayList(MenuEntry) = .empty;
    items.append(f.arena, .{ .kind = .label, .label = "Environments" }) catch {};
    items.append(f.arena, .{ .kind = .separator }) catch {};

    const active = if (app.vars_ok) app.var_store.active_environment else "";
    items.append(f.arena, .{
        .kind = .checkbox,
        .id = "env-none",
        .label = "No Environment",
        .checked = active.len == 0,
        .dot = t.muted_foreground,
        .dot_ring = true, // a hollow ring reads as "no colour / none"
    }) catch {};
    if (app.vars_ok) for (app.var_store.environments.items) |env| {
        items.append(f.arena, .{
            .kind = .checkbox,
            .id = env.id,
            .label = env.name,
            .checked = std.mem.eql(u8, env.id, active),
            .dot = color.resolve(env.color),
            .shortcut = count_label(f, env_var_count(app, env.id)),
        }) catch {};
    };

    items.append(f.arena, .{ .kind = .separator }) catch {};
    // One action: creating a new environment lives inside the manager (its own "+"),
    // so a separate "New" entry here would open the same modal.
    items.append(f.arena, .{ .kind = .item, .id = "env-manage", .label = "Manage environments", .icon = .gear }) catch {};
    return items.toOwnedSlice(f.arena) catch &.{};
}

fn env_var_count(app: *App, env_id: []const u8) usize {
    var n: usize = 0;
    for (app.var_store.variables.items) |v| {
        if (v.scope_type == .environment and std.mem.eql(u8, v.scope_id, env_id)) n += 1;
    }
    return n;
}

// "4 vars" / "1 var", or empty for an environment with none (keeps new envs clean).
fn count_label(f: *zigui.Frame, n: usize) []const u8 {
    if (n == 0) return "";
    return std.fmt.allocPrint(f.arena, "{d} {s}", .{ n, if (n == 1) "var" else "vars" }) catch "";
}

// The active environment's color (for the top-bar trigger dot), or null when no
// environment is active or it has no color.
pub fn active_color(app: *App) ?zigui.Rgba {
    if (!app.vars_ok) return null;
    const active = app.var_store.active_environment;
    if (active.len == 0) return null;
    for (app.var_store.environments.items) |env| {
        if (std.mem.eql(u8, env.id, active)) return color.resolve(env.color);
    }
    return null;
}

// The start of `text` that fits `max` bytes, ending on a character boundary.
pub fn clipped(text: []const u8, max: usize) []const u8 {
    std.debug.assert(max > 0);
    var n = @min(text.len, max);
    while (n < text.len and n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
    std.debug.assert(n <= max);
    return text[0..n];
}

test "a long name is cut between characters, never inside one" {
    try std.testing.expectEqualStrings("Staging", clipped("Staging", 64));
    try std.testing.expectEqualStrings("ab", clipped("ab\u{00e9}", 3));
    try std.testing.expectEqualStrings("ab\u{00e9}", clipped("ab\u{00e9}", 4));
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped("\u{1F600}\u{1F600}", 6)));
}

test "a color's name is its key with a capital, and an unknown key reads as the default" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("Green", color.title(&buf, "green"));
    try std.testing.expectEqualStrings("Slate", color.title(&buf, "no-such-color"));
    try std.testing.expectEqualStrings("Slate", color.title(&buf, ""));
    for (color.swatches) |s| try std.testing.expectEqualStrings(s.key, color.known(s.key));
}
