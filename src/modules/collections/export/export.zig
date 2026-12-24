const std = @import("std");
const save_guard = @import("../../../core/save_guard.zig");
const builtin = @import("builtin");
const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const zigui = @import("zigui");
const App = @import("../../../app.zig").App;
const file_pick = @import("../../../core/file_pick.zig");
const model = @import("../../../model/root.zig");
const dover = @import("dover.zig");
const postman = @import("postman.zig");
const insomnia = @import("insomnia.zig");
const bruno = @import("bruno.zig");
const openapi = @import("openapi.zig");
const importer = @import("../import/import.zig");

// Writes a collection subtree or a whole workspace to a file via a native save dialog, in
// the format picked in dialog.zig. Any outcome ends in a toast, never a crash.
// A Dover bundle carries the variables by name with empty values, or, given a passphrase,
// with their values sealed (see dover.zig). The other formats carry no variables.

// A collection/folder export in the chosen format (driven by the dialog's card pick).
// `passphrase` (Dover format only) includes the variable values, sealed with it.
pub fn run(app: *App, id: []const u8, format: Format, passphrase: ?[]const u8) void {
    if (!app.store_ok) return;
    run_collection(app, id, format, passphrase) catch |e| app.toast(err_msg(e), .destructive);
}

// A whole-workspace export. Dover-native only: no other client has a workspace concept.
pub fn workspace(app: *App, passphrase: ?[]const u8) void {
    if (!app.store_ok) return;
    run_workspace(app, passphrase) catch |e| app.toast(err_msg(e), .destructive);
}

fn dover_options(app: *App, passphrase: ?[]const u8) dover.Options {
    const vars: dover.Vars = if (app.vars_ok) .{
        .environments = app.var_store.environments.items,
        .variables = app.var_store.variables.items,
        .variants = app.var_store.variants.items,
    } else .{};
    const seal: ?dover.Seal = if (passphrase) |p| .{ .io = app.sys.io, .passphrase = p } else null;
    return .{ .vars = vars, .seal = seal };
}

// An export Dover could not import again is refused, not written.
fn check_size(bytes: []const u8) !void {
    if (!importer.importable(bytes.len)) return error.TooLarge;
}

// The display name of a collection/folder subtree, for the dialog title.
pub fn node_name(ws: *const model.Workspace, id: []const u8) ?[]const u8 {
    return if (find_node(ws, id)) |n| n.name else null;
}

pub const Format = enum {
    dover,
    postman,
    insomnia_v5,
    insomnia_v4,
    bruno,
    openapi,
    fn suffix(f: Format) []const u8 {
        return switch (f) {
            .dover => ".dover.json",
            .postman => ".postman_collection.json",
            .insomnia_v5 => ".insomnia.yaml",
            .insomnia_v4 => ".insomnia.json",
            .bruno => ".bruno_collection.json",
            .openapi => ".openapi.json",
        };
    }
};

fn run_collection(app: *App, id: []const u8, format: Format, passphrase: ?[]const u8) !void {
    const node = find_node(app.workspace, id) orelse return error.NotFound;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const json = switch (format) {
        .dover => try dover.subtree_bundle(a, id, node.name, node.auth, node.folders, node.requests, dover_options(app, passphrase)),
        .postman => try postman.collection_bundle(a, node.name, node.auth, node.folders, node.requests),
        .insomnia_v5 => try insomnia.collection_bundle_v5(a, node.name, node.auth, node.folders, node.requests),
        .insomnia_v4 => try insomnia.collection_bundle_v4(a, node.name, node.auth, node.folders, node.requests),
        .bruno => try bruno.collection_bundle(a, node.name, node.auth, node.folders, node.requests),
        .openapi => try openapi.collection_bundle(a, node.name, node.folders, node.requests),
    };
    try check_size(json);
    if (try save(app, a, node.name, json, format.suffix())) app.toast("Collection exported", .success);
}

fn run_workspace(app: *App, passphrase: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try dover.workspace_bundle(a, app.workspace, dover_options(app, passphrase));
    try check_size(json);
    if (try save(app, a, app.workspace.name, json, ".dover.json")) app.toast("Workspace exported", .success);
}

// A save in flight on mobile (the system save picker is async); poll() lands
// its outcome and toasts. One export at a time, so a single module-level flag is enough.
var g_pending = false;

// Whether a phone save is waiting on the system picker (one save goes at a time).
pub fn saving() bool {
    return g_pending;
}

pub fn set_saving_for_test(on: bool) void {
    if (!@import("builtin").is_test) return;
    g_pending = on;
}

// Returns false if the user cancelled or, on mobile, while the save is still in flight
// (poll() reports the outcome there).
fn save(app: *App, a: std.mem.Allocator, name: []const u8, json: []const u8, suffix: []const u8) !bool {
    const suggested = try std.fmt.allocPrint(a, "{s}{s}", .{ slug(a, name), suffix });
    if (is_mobile) {
        // Write to an app-private temp file, then hand its path to the system save picker
        // (Android's create-document, iOS's document picker in export mode), which copies it
        // to the chosen location. poll() toasts on the outcome.
        if (save_guard.busy(app)) {
            app.toast(save_guard.BUSY_TEXT, .default);
            return false;
        }
        try std.Io.Dir.cwd().writeFile(app.sys.io, .{ .sub_path = tmp_path(app), .data = json });
        zigui.napi.picker.save_file(suggested, tmp_path(app));
        g_pending = true;
        return false; // async; no synchronous success toast
    }
    const ext = suffix[(std.mem.lastIndexOfScalar(u8, suffix, '.') orelse 0) + 1 ..];
    const exts = [_][]const u8{ext};
    var buf: [1024]u8 = undefined;
    const picked = file_pick.save_path(.{
        .title = "Export",
        .default_filename = suggested,
        .allowed_extensions = &exts,
        .filter_name = "Collections",
    }, &buf);
    if (picked.len == 0) return false; // cancelled
    try std.Io.Dir.cwd().writeFile(app.sys.io, .{ .sub_path = picked, .data = json });
    return true;
}

// The app-private temp file the bundle is staged in before the system picker copies it.
var g_tmp_buf: [600]u8 = undefined;
fn tmp_path(app: *App) []const u8 {
    return std.fmt.bufPrint(&g_tmp_buf, "{s}/.export.tmp", .{app.data_dir()}) catch ".export.tmp";
}

// Mobile: land the async save outcome once it arrives, clean up the temp file, and toast.
pub fn poll(app: *App) void {
    if (!is_mobile) return;
    if (!g_pending) return;
    if (zigui.napi.picker.save_outcome()) |out| {
        g_pending = false;
        std.Io.Dir.cwd().deleteFile(app.sys.io, tmp_path(app)) catch {};
        switch (out) {
            .saved => app.toast("Exported", .success),
            .cancelled => {}, // the user backed out: nothing went wrong, nothing to say
            .failed => app.toast("Couldn't export", .destructive),
        }
    }
}

// A collection or folder subtree, resolved by id anywhere in the workspace tree.
// `auth` is what the node's inheriting requests send: its own, or for a folder that inherits,
// the nearest one above it, so an exported folder keeps the credential it runs with.
const Node = struct { name: []const u8, auth: model.Auth, folders: []const model.Folder, requests: []const model.Request };

fn find_node(ws: *const model.Workspace, id: []const u8) ?Node {
    for (ws.collections) |c| {
        if (std.mem.eql(u8, c.id, id)) return .{ .name = c.name, .auth = c.auth, .folders = c.folders, .requests = c.requests };
        if (find_in_folders(c.folders, id, c.auth)) |n| return n;
    }
    return null;
}

fn find_in_folders(folders: []const model.Folder, id: []const u8, above: model.Auth) ?Node {
    for (folders) |f| {
        const auth = if (f.auth.kind == .inherit) above else f.auth;
        if (std.mem.eql(u8, f.id, id)) return .{ .name = f.name, .auth = auth, .folders = f.folders, .requests = f.requests };
        if (find_in_folders(f.folders, id, auth)) |n| return n;
    }
    return null;
}

// Lowercase, with non-alphanumeric runs as '-', for the default filename.
fn slug(a: std.mem.Allocator, name: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var dash = false;
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            out.append(a, std.ascii.toLower(c)) catch return "collection";
            dash = false;
        } else if (!dash) {
            out.append(a, '-') catch return "collection";
            dash = true;
        }
    }
    const s = std.mem.trim(u8, out.items, "-");
    return if (s.len == 0) "collection" else s;
}

fn err_msg(e: anyerror) []const u8 {
    return switch (e) {
        error.NotFound => "Couldn't find that collection to export.",
        error.TooLarge => "This export is over 16 MB, more than Dover can import. Export a smaller collection or folder.",
        else => "Couldn't export.",
    };
}
