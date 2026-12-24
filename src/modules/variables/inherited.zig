const std = @import("std");
const model = @import("../../model/root.zig");
const App = @import("../../app.zig").App;

// Keys a scope resolves from its parents, for the panel's "Inherited" section: the
// scope's own defaults (when viewing a variant), then ancestor folders, the owning
// collection, the active environment, and the workspace, highest precedence first. Each
// key is kept once, minus the keys the current (scope, variant) tuple declares.

pub const Row = struct {
    name: []const u8,
    value: []const u8, // the real value (display masks secrets); used verbatim by Override
    is_secret: bool,
    source: []const u8,
};

const Acc = struct {
    a: std.mem.Allocator,
    app: *App,
    local: std.StringHashMapUnmanaged(void) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    out: std.ArrayListUnmanaged(Row) = .empty,

    fn layer(self: *Acc, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8, source: []const u8) void {
        for (self.app.var_store.variables.items) |v| {
            if (v.scope_type != scope_type or !std.mem.eql(u8, v.scope_id, scope_id) or !std.mem.eql(u8, v.variant_id, variant_id)) continue;
            if (!v.enabled or v.key.len == 0) continue;
            if (self.local.contains(v.key) or self.seen.contains(v.key)) continue;
            self.seen.put(self.a, v.key, {}) catch {};
            self.out.append(self.a, .{
                .name = v.key,
                .value = v.value,
                .is_secret = v.secret,
                .source = source,
            }) catch {};
        }
    }
};

pub fn compute(a: std.mem.Allocator, app: *App, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8) []const Row {
    var acc = Acc{ .a = a, .app = app };
    // Local keys (the tuple being edited) are never "inherited".
    for (app.var_store.variables.items) |v| {
        if (v.scope_type == scope_type and std.mem.eql(u8, v.scope_id, scope_id) and std.mem.eql(u8, v.variant_id, variant_id))
            acc.local.put(a, v.key, {}) catch {};
    }

    // A variant falls through to its scope's own defaults first.
    if (variant_id.len > 0) acc.layer(scope_type, scope_id, "", scope_default_label(scope_type));

    if (scope_type == .folder) {
        if (find_folder_path(a, app.workspace, scope_id)) |path| {
            for (path.ancestors) |anc| acc.layer(.folder, anc.id, "", src(a, "Folder", anc.name));
            acc.layer(.collection, path.collection.id, "", src(a, "Collection", path.collection.name));
        }
    }
    if (app.var_store.active_environment.len > 0) {
        const en = env_name(app, app.var_store.active_environment);
        acc.layer(.environment, app.var_store.active_environment, "", src(a, "Environment", en));
    }
    if (scope_type != .workspace) acc.layer(.workspace, "", "", src(a, "Workspace", app.workspace.name));

    return acc.out.toOwnedSlice(a) catch &.{};
}

fn scope_default_label(s: model.Scope) []const u8 {
    return switch (s) {
        .collection => "Collection · Default",
        .folder => "Folder · Default",
        else => "Default",
    };
}
fn src(a: std.mem.Allocator, kind: []const u8, name: []const u8) []const u8 {
    return std.fmt.allocPrint(a, "{s} · {s}", .{ kind, name }) catch kind;
}
fn env_name(app: *App, id: []const u8) []const u8 {
    for (app.var_store.environments.items) |e| if (std.mem.eql(u8, e.id, id)) return e.name;
    return "Environment";
}

// A folder's owning collection + its ancestor folders (nearest first).
const FolderPath = struct { collection: model.Collection, ancestors: []const model.Folder };

fn find_folder_path(a: std.mem.Allocator, ws: *const model.Workspace, folder_id: []const u8) ?FolderPath {
    for (ws.collections) |c| {
        var buf: std.ArrayListUnmanaged(model.Folder) = .empty;
        if (walk(a, c.folders, folder_id, &buf)) {
            // buf holds root..target; drop the target, reverse to nearest-first.
            if (buf.items.len == 0) return null;
            _ = buf.pop(); // remove the target folder itself
            std.mem.reverse(model.Folder, buf.items);
            return .{ .collection = c, .ancestors = buf.items };
        }
    }
    return null;
}

// Depth-first: pushes each folder on the path to `id`; true once found.
fn walk(a: std.mem.Allocator, folders: []const model.Folder, id: []const u8, path: *std.ArrayListUnmanaged(model.Folder)) bool {
    for (folders) |fo| {
        path.append(a, fo) catch return false;
        if (std.mem.eql(u8, fo.id, id)) return true;
        if (walk(a, fo.folders, id, path)) return true;
        _ = path.pop();
    }
    return false;
}
