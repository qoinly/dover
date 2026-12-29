const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const VarStore = @import("../../store/VarStore.zig");
const variable_input = @import("variable_input.zig");

const Ctx = struct { map: *const VarStore.Map };

// Resolution scope for the request editors: workspace + active environment
// underneath, then the active request's own collection/folder chain on top.
// Drafts and variables tabs have no place, so they see workspace + env only.
fn place(f: *Frame, app: *App) []const VarStore.ScopeRef {
    if (!app.store_ok or app.active_tab >= app.open_count) return &.{};
    const t = &app.open_tabs[app.active_tab];
    if (t.kind != .request) return &.{};
    return app.store.place_of(f.arena, t.request_id()) catch &.{};
}

pub fn make(f: *Frame, app: *App) ?variable_input.Hint {
    if (!app.vars_ok) return null;
    const m = f.arena.create(VarStore.Map) catch return null;
    m.* = app.var_store.resolve(f.arena, place(f, app)) catch return null;
    const c = f.arena.create(Ctx) catch return null;
    c.* = .{ .map = m };
    return .{
        .resolve = resolve,
        .ctx = c,
        .rects = &app.var_hint_rects,
        .rect_count = &app.var_hint_rect_n,
        .name = &app.var_hint_name,
        .name_len = &app.var_hint_name_len,
    };
}

fn resolve(ctx: *anyopaque, name: []const u8) ?variable_input.Resolved {
    if (name.len > 0 and name[0] == '$') return .{ .value = "generated at send", .secret = false }; // {{$fn}} always resolves
    const c: *Ctx = @ptrCast(@alignCast(ctx));
    const r = c.map.get(name) orelse return null;
    return .{ .value = r.value, .secret = r.secret };
}

// Drawn in the hud: when a {{var}} chip is hovered it publishes its name (into an
// app buffer, so nothing dangles) and its rect; float its resolved value there.
pub fn tooltips(f: *Frame, app: *App, layers: *std.ArrayList(*Node)) void {
    if (app.var_hint_name_len == 0) return;
    const name = app.var_hint_name[0..app.var_hint_name_len];
    const text = tooltip_text(f, app, name);
    // Each draws only when the pointer is on its own chip.
    for (app.var_hint_rects[0..app.var_hint_rect_n]) |*r| {
        layers.append(f.arena, zigui.tooltip_overlay(.{ .text = text, .trigger = r })) catch {};
    }
}

fn tooltip_text(f: *Frame, app: *App, name: []const u8) []const u8 {
    if (name.len > 0 and name[0] == '$') return "Dynamic value, generated at send";
    if (app.vars_ok) {
        var map = app.var_store.resolve(f.arena, place(f, app)) catch return "Not defined";
        if (map.get(name)) |r| {
            if (r.secret) return "•••••••• secret";
            return clamp(f, r.value);
        }
    }
    return "Not defined";
}

fn clamp(f: *Frame, s: []const u8) []const u8 {
    const MAX = 80;
    if (s.len <= MAX) return s;
    return std.fmt.allocPrint(f.arena, "{s}…", .{s[0..MAX]}) catch s[0..MAX];
}
