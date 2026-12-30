// Removing a workspace from this device. Nothing is deleted on the spot: the folder and its
// sealed variables move to <data>/trash/<id>, the registry forgets the id, and a toast offers
// Undo. The next launch purges the trash, together with what other stores kept for the id
// (session tabs and drafts, history, variant picks, the addon's own state).
//
// The registry is the record of what exists. A trash entry whose id is still registered means
// a removal stopped part way (or an Undo did), so it is moved back instead of purged, unless
// the workspace was added again since: then both copies stay. One whose Undo was pressed carries
// a note saying so, and is moved back and listed again.
//
// Only this device is touched. A synced copy on the server, or a git remote, keeps its data.
const std = @import("std");
const builtin = @import("builtin");
const App = @import("../../app.zig").App;
const collection_run = @import("../../net/collection_run.zig");
const Sys = @import("../../platform/sys.zig").Sys;
const paths = @import("../../platform/paths.zig");
const workspace_registry = @import("../../store/workspace_registry.zig");
const store_ids = @import("../../store/ids.zig");
const fs_name = @import("../../store/fs_name.zig");
const VarStore = @import("../../store/VarStore.zig");
const session_store = @import("../../store/session_store.zig");
const draft_store = @import("../../store/draft_store.zig");
const history_store = @import("../../store/history_store.zig");
const variant_locks = @import("../../store/variant_lock_store.zig");
const parked = @import("../tabs/parked.zig");
const kept = @import("../response/kept.zig");
const watch = @import("../response/watch.zig");
const git = @import("../sync/git.zig");
const switcher = @import("switcher.zig");
const undo_toast = @import("../environments/undo_toast.zig");
const confirm_dialog = @import("../../core/widget/confirm_dialog.zig");
const addon = @import("addon");
const layout = @import("../../store/layout.zig");

const TRASH = "trash";
const FOLDER = "workspace"; // the workspace folder, inside trash/<id>
const VARS = "vars.enc"; // its sealed variables, inside trash/<id>
const WANTED = "wanted"; // inside trash/<id> once Undo was pressed: the name, NUL, the path

// What Undo needs, one per toast slot so two quick removals each keep their own Undo.
const Removed = struct {
    used: bool = false,
    id: [64]u8 = undefined,
    id_len: usize = 0,
    name: [96]u8 = undefined,
    name_len: usize = 0,
    path: [512]u8 = undefined,
    path_len: usize = 0,
    was_active: bool = false,
    app: ?*App = null,

    fn id_s(self: *const Removed) []const u8 {
        return self.id[0..self.id_len];
    }
    fn name_s(self: *const Removed) []const u8 {
        return self.name[0..self.name_len];
    }
    fn path_s(self: *const Removed) []const u8 {
        return self.path[0..self.path_len];
    }
};
var undo_slots: [3]Removed = @splat(.{});
var next_slot: usize = 0;

// The confirm dialog borrows its text across frames.
var ask_title: [160]u8 = undefined;
var ask_id: [64]u8 = undefined;
var ask_id_len: usize = 0;

// Why the workspace can't be removed right now, or null when it can.
fn blocked(app: *App, id: []const u8) ?[]const u8 {
    const i = app.registry.find(id) orelse return "That workspace is already gone.";
    if (app.registry.len < 2) return "This is your only workspace.";
    if (git.inside_larger_repo(app.sys, app.registry.entries[i].path.slice()))
        return "It's inside a larger Git repo.";
    return null;
}

// Ask first (from a menu or the workspace sheet), naming the workspace and what goes with it.
pub fn ask(app: *App, id: []const u8) void {
    if (blocked(app, id)) |why| return app.toast(why, .destructive);
    const i = app.registry.find(id).?;
    const name = app.registry.entries[i].name.slice();
    const n = @min(id.len, ask_id.len);
    @memcpy(ask_id[0..n], id[0..n]);
    ask_id_len = n;
    const title = std.fmt.bufPrint(&ask_title, "Remove \"{s}\" from this device?", .{name}) catch "Remove this workspace?";
    confirm_dialog.ask(app, title, "Its collections and variables leave this device. A synced copy elsewhere is not touched. You can undo for a few seconds.", confirmed);
    app.confirm.confirm_label = "Remove";
}

fn confirmed(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    remove(app, ask_id[0..ask_id_len]);
}

// Both join the id into a path under <data> that is moved or deleted whole: an id like ".."
// would make the trash <data> itself. The registry already holds only safe ids; this holds
// whatever reaches here.
fn trash_dir(sys: Sys, a: std.mem.Allocator, id: []const u8) ![]const u8 {
    if (!store_ids.safe(id)) return error.BadId;
    const data = try paths.dir(sys, .data);
    defer sys.gpa.free(data);
    const name = try fs_name.file_name_alloc(a, id, "");
    const dir = try std.fs.path.join(a, &.{ data, TRASH, name });
    std.debug.assert(std.mem.endsWith(u8, dir, name));
    std.debug.assert(dir.len > data.len + name.len); // under <data>/trash, never <data> itself
    return dir;
}

fn vars_file(sys: Sys, a: std.mem.Allocator, id: []const u8) ![]const u8 {
    if (!store_ids.safe(id)) return error.BadId;
    const data = try paths.dir(sys, .data);
    defer sys.gpa.free(data);
    const vars_dir = try std.fs.path.join(a, &.{ data, "vars" });
    const file = try VarStore.file_path(a, vars_dir, id);
    std.debug.assert(std.mem.eql(u8, std.fs.path.dirname(file) orelse "", vars_dir)); // under vars/
    return file;
}

// A folder's entries are those of a workspace nobody put anything in: its manifest, a file,
// and nothing else. A hidden or temporary file beside it counts as something.
pub const Entry = struct { name: []const u8, file: bool };

pub fn only_manifest(entries: []const Entry) bool {
    if (entries.len != 1) return false;
    return entries[0].file and std.mem.eql(u8, entries[0].name, layout.workspace_file);
}

test "only a folder holding its manifest and nothing else is an untouched workspace" {
    const m: Entry = .{ .name = layout.workspace_file, .file = true };
    try std.testing.expect(only_manifest(&.{m}));
    try std.testing.expect(!only_manifest(&.{}));
    try std.testing.expect(!only_manifest(&.{ m, .{ .name = "collections", .file = false } }));
    try std.testing.expect(!only_manifest(&.{ m, .{ .name = ".DS_Store", .file = true } }));
    try std.testing.expect(!only_manifest(&.{ m, .{ .name = "workspace.toml.tmp", .file = true } }));
    try std.testing.expect(!only_manifest(&.{.{ .name = layout.workspace_file, .file = false }}));
    try std.testing.expect(!only_manifest(&.{.{ .name = "notes.txt", .file = true }}));
}

// What `pristine` weighs, gathered from the registry, the disk and the stores.
pub const Facts = struct {
    removable: bool, // Remove would take it (it exists, it is not the only one, no larger repo)
    open: bool,
    first_name: bool, // it still has the name every install starts with
    bare_on_disk: bool, // see bare_on_disk
    in_history: bool,
    has_draft: bool, // a tab of it holds unsaved text
};

// Every fact has to hold: one doubt keeps the workspace.
pub fn untouched(f: Facts) bool {
    if (!f.removable or f.open or !f.first_name) return false;
    return f.bare_on_disk and !f.in_history and !f.has_draft;
}

test "a workspace is untouched only when every fact says so" {
    const yes: Facts = .{
        .removable = true,
        .open = false,
        .first_name = true,
        .bare_on_disk = true,
        .in_history = false,
        .has_draft = false,
    };
    try std.testing.expect(untouched(yes));
    var one = yes;
    one.removable = false;
    try std.testing.expect(!untouched(one));
    one = yes;
    one.open = true;
    try std.testing.expect(!untouched(one));
    one = yes;
    one.first_name = false;
    try std.testing.expect(!untouched(one));
    one = yes;
    one.bare_on_disk = false;
    try std.testing.expect(!untouched(one));
    one = yes;
    one.in_history = true;
    try std.testing.expect(!untouched(one));
    one = yes;
    one.has_draft = true;
    try std.testing.expect(!untouched(one));
}

// The folder holds the manifest alone and there is no variables file. Any read error says no.
pub fn bare_on_disk(sys: Sys, a: std.mem.Allocator, folder: []const u8, vars: []const u8) bool {
    std.debug.assert(folder.len > 0);
    std.debug.assert(vars.len > 0);
    const io = sys.io;
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var seen: [2]Entry = undefined;
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch return false) |entry| {
        if (n == seen.len) return false;
        const name = a.dupe(u8, entry.name) catch return false;
        seen[n] = .{ .name = name, .file = entry.kind == .file };
        n += 1;
    }
    if (!only_manifest(seen[0..n])) return false;
    if (std.Io.Dir.cwd().access(io, vars, .{})) |_| return false else |err| switch (err) {
        error.FileNotFound => return true,
        else => return false,
    }
}

test "a folder with its manifest alone and no variables file is bare, anything more is not" {
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = sys.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ws = try std.fs.path.join(a, &.{ root, "ws" });
    const vars = try std.fs.path.join(a, &.{ root, "vars.enc" });
    const manifest = try std.fs.path.join(a, &.{ ws, layout.workspace_file });

    try std.testing.expect(!bare_on_disk(sys, a, ws, vars)); // no folder at all
    try tmp.dir.createDirPath(io, "ws");
    try std.testing.expect(!bare_on_disk(sys, a, ws, vars)); // an empty folder is no workspace
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest, .data = "id = \"w\"\n" });
    try std.testing.expect(bare_on_disk(sys, a, ws, vars));

    try tmp.dir.createDirPath(io, "ws/collections"); // even empty: someone was here
    try std.testing.expect(!bare_on_disk(sys, a, ws, vars));
    try tmp.dir.deleteDir(io, "ws/collections");
    try std.testing.expect(bare_on_disk(sys, a, ws, vars));

    const hidden = try std.fs.path.join(a, &.{ ws, ".DS_Store" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hidden, .data = "x" });
    try std.testing.expect(!bare_on_disk(sys, a, ws, vars));
    try std.Io.Dir.cwd().deleteFile(io, hidden);
    try std.testing.expect(bare_on_disk(sys, a, ws, vars));

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = vars, .data = "sealed" });
    try std.testing.expect(!bare_on_disk(sys, a, ws, vars)); // it has variables
}

// Whether `id` is the workspace this install started with and nobody ever used: it still has
// its first name, its folder holds the manifest alone, and it has no variables file, no
// history and no tab with unsaved text. Read from the disk and the stores each time; any
// doubt or read error says no. Never the workspace that is open.
pub fn pristine(app: *App, id: []const u8) bool {
    if (!app.store_ok) return false;
    if (blocked(app, id) != null) return false;
    const e = app.registry.entries[app.registry.find(id).?];
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const vars = vars_file(app.sys, a, id) catch return false;
    var draft = false;
    if (session_store.bucket(app.sys, a, id)) |b| {
        for (b.tabs) |t| draft = draft or t.draft;
    }
    return untouched(.{
        .removable = true,
        .open = app.registry.active_id.eql(id),
        .first_name = std.mem.eql(u8, e.name.slice(), workspace_registry.first_name),
        .bare_on_disk = bare_on_disk(app.sys, a, e.path.slice(), vars),
        .in_history = app.history.has_workspace(id),
        .has_draft = draft,
    });
}

// Removes `id` when it is the untouched workspace this install started with, the way Remove
// does (to the trash, with Undo), and says so. False when it was kept.
pub fn drop_pristine(app: *App, id: []const u8) bool {
    if (switcher.busy(app)) return false; // asked again once the sync has landed
    if (!pristine(app, id)) return false;
    remove_said(app, id, "The empty workspace this device started with was removed");
    return app.registry.find(id) == null;
}

pub fn remove(app: *App, id: []const u8) void {
    remove_said(app, id, "Workspace removed");
}

fn remove_said(app: *App, id: []const u8, said: []const u8) void {
    if (blocked(app, id)) |why| return app.toast(why, .destructive);
    collection_run.land_env(app); // a finished run's writes, before any variables file moves
    if (app.registry.active_id.eql(id) and switcher.run_blocks(app)) return; // it would switch away
    if (switcher.busy(app)) return switcher.later(app, .remove, id);
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const slot = &undo_slots[next_slot];
    next_slot = (next_slot + 1) % undo_slots.len;
    undo_toast.retire(&app.toasts, slot);
    const e = app.registry.entries[app.registry.find(id).?];
    slot.* = .{ .used = true, .app = app, .was_active = app.registry.active_id.eql(id) };
    slot.id_len = copy(&slot.id, e.id.slice());
    slot.name_len = copy(&slot.name, e.name.slice());
    slot.path_len = copy(&slot.path, e.path.slice());

    // Step off it first, so its store and variables are closed before the files move.
    if (slot.was_active) {
        slot.was_active = app.store_ok; // Undo has nothing to go back to when it never opened
        if (!switcher.step_off(app, id)) {
            slot.used = false;
            return app.toast("Couldn't switch away from it.", .destructive);
        }
    }

    const cwd = std.Io.Dir.cwd();
    const io = app.sys.io;
    const dir = trash_dir(app.sys, a, id) catch return fail(app, slot);
    // With its folder gone, what the trash holds may be the only copy.
    if (there(app.sys, slot.path_s()) != true) return fail(app, slot);
    cwd.deleteTree(io, dir) catch {}; // a leftover from an earlier removal of the same id
    cwd.createDirPath(io, dir) catch return fail(app, slot);
    const folder = std.fs.path.join(a, &.{ dir, FOLDER }) catch return fail(app, slot);
    cwd.rename(slot.path_s(), cwd, folder, io) catch return fail(app, slot);
    if (vars_file(app.sys, a, id)) |v| {
        const to = std.fs.path.join(a, &.{ dir, VARS }) catch "";
        if (to.len > 0) cwd.rename(v, cwd, to, io) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                cwd.rename(folder, cwd, slot.path_s(), io) catch {};
                return fail(app, slot);
            },
        };
    } else |_| {}

    app.registry.remove(id);
    // The entries after it moved up, and the name points into one.
    if (app.registry.active_entry()) |now| app.workspace_name = now.name.slice();
    workspace_registry.save(app.sys, app.registry);
    app.toast_action(said, .default, "Undo", undo, slot);
}

fn fail(app: *App, slot: *Removed) void {
    slot.used = false;
    app.toast("Couldn't remove that workspace.", .destructive);
}

fn copy(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

// The files and the list entry come back at once, whatever a sync is doing, as Dover may be
// closed at any time. Only going back to it can wait, as any switch does.
fn undo(ctx: ?*anyopaque) void {
    const slot: *Removed = @ptrCast(@alignCast(ctx.?));
    if (!slot.used) return;
    const app = slot.app orelse return;
    // Cloned or synced again since: the one here now is in use, and newer.
    if (app.registry.find(slot.id_s()) != null) {
        slot.used = false;
        return app.toast("That workspace is already back.", .default);
    }
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    want(app.sys, a, slot.id_s(), slot.name_s(), slot.path_s());
    // Offered again, so it is not lost with this toast.
    if (app.registry.len >= workspace_registry.MAX)
        return app.toast_action(switcher.FULL_MSG, .destructive, "Undo", undo, slot);
    if (!restore(app.sys, a, slot.id_s(), slot.path_s()))
        return app.toast_action("Couldn't bring it back.", .destructive, "Try Again", undo, slot);
    slot.used = false;
    app.registry.add(slot.id_s(), slot.name_s(), slot.path_s());
    std.debug.assert(app.registry.find(slot.id_s()) != null);
    if (workspace_registry.saved(app.sys, app.registry)) empty_trash(app.sys, a, slot.id_s());
    if (slot.was_active) _ = switcher.switch_to(app, slot.id_s());
}

// Move a trashed workspace back to `path`, and its variables. All or nothing: when either can't
// be moved, the trash keeps both. The caller lists it, then drops the trash entry, so stopping
// at any point leaves a workspace that is listed or one the next launch picks up again.
fn restore(sys: Sys, a: std.mem.Allocator, id: []const u8, path: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    const dir = trash_dir(sys, a, id) catch return false;
    const folder = std.fs.path.join(a, &.{ dir, FOLDER }) catch return false;
    const from = std.fs.path.join(a, &.{ dir, VARS }) catch return false;
    const vars = vars_file(sys, a, id) catch return false;
    const trashed = there(sys, from) orelse return false;
    const live = there(sys, vars) orelse return false;
    // A rename replaces what it lands on: those are the variables of the same workspace added
    // again since, and newer.
    if (trashed and live) return false;
    if (std.fs.path.dirname(vars)) |parent| cwd.createDirPath(sys.io, parent) catch return false;
    if (trashed) cwd.rename(from, cwd, vars, sys.io) catch return false;
    cwd.rename(folder, cwd, path, sys.io) catch {
        // An earlier try may have stopped right after this move.
        if (there(sys, folder) == false and there(sys, path) == true) return true;
        if (trashed) cwd.rename(vars, cwd, from, sys.io) catch {};
        return false;
    };
    return true;
}

// Null when it can't be told.
fn there(sys: Sys, path: []const u8) ?bool {
    std.Io.Dir.cwd().access(sys.io, path, .{}) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => null,
    };
    return true;
}

fn empty_trash(sys: Sys, a: std.mem.Allocator, id: []const u8) void {
    const dir = trash_dir(sys, a, id) catch return;
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
}

// Undo was pressed: until it is back, a launch tries again instead of deleting it.
fn want(sys: Sys, a: std.mem.Allocator, id: []const u8, name: []const u8, path: []const u8) void {
    if (wanted(sys, a, id) == .yes) return; // writing it again could cut it short
    const dir = trash_dir(sys, a, id) catch return;
    const file = std.fs.path.join(a, &.{ dir, WANTED }) catch return;
    const text = std.mem.concat(a, u8, &.{ name, "\x00", path }) catch return;
    std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = file, .data = text }) catch {};
}

// `unclear`: there is a note, but it can't be read. Its workspace stays in the trash.
const Wanted = union(enum) { no, unclear, yes: struct { name: []const u8, path: []const u8 } };

fn wanted(sys: Sys, a: std.mem.Allocator, id: []const u8) Wanted {
    const dir = trash_dir(sys, a, id) catch return .unclear;
    const file = std.fs.path.join(a, &.{ dir, WANTED }) catch return .unclear;
    const text = std.Io.Dir.cwd().readFileAlloc(sys.io, file, a, .limited(4096)) catch |err| return switch (err) {
        error.FileNotFound => .no,
        else => .unclear,
    };
    const cut = std.mem.indexOfScalar(u8, text, 0) orelse return .unclear;
    const path = text[cut + 1 ..];
    if (!std.fs.path.isAbsolute(path)) return .unclear;
    return .{ .yes = .{ .name = text[0..cut], .path = path } };
}

test "a workspace comes back whole or stays in the trash, and a failed Undo is remembered" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest; // the environment block differs
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home = try std.fmt.allocPrintSentinel(a, "DOVER_HOME={s}", .{root}, 0);
    const env = [_:null]?[*:0]const u8{home.ptr};
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = io, .env = .{ .block = .{ .slice = &env } } };

    const dir = try trash_dir(sys, a, "ws_a");
    try std.testing.expect(std.mem.startsWith(u8, dir, root));
    const cwd = std.Io.Dir.cwd();
    const folder = try std.fs.path.join(a, &.{ dir, FOLDER });
    const kept_vars = try std.fs.path.join(a, &.{ dir, VARS });
    try cwd.createDirPath(io, folder);
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ folder, "f" }), .data = "x" });
    try cwd.writeFile(io, .{ .sub_path = kept_vars, .data = "sealed" });

    // Something else is in its place: nothing moves.
    const path = try std.fs.path.join(a, &.{ root, "ws" });
    try cwd.createDirPath(io, try std.fs.path.join(a, &.{ path, "other" }));
    try std.testing.expect(!restore(sys, a, "ws_a", path));
    try cwd.access(io, kept_vars, .{});
    try cwd.access(io, folder, .{});
    try std.testing.expect(wanted(sys, a, "ws_a") == .no);
    want(sys, a, "ws_a", "Payments\n", path);
    const w = wanted(sys, a, "ws_a").yes;
    try std.testing.expectEqualStrings("Payments\n", w.name);
    try std.testing.expectEqualStrings(path, w.path);
    want(sys, a, "ws_a", "Other", path);
    try std.testing.expectEqualStrings("Payments\n", wanted(sys, a, "ws_a").yes.name);
    const note = try std.fs.path.join(a, &.{ dir, WANTED });
    try cwd.writeFile(io, .{ .sub_path = note, .data = "" }); // as a full disk may leave it
    try std.testing.expect(wanted(sys, a, "ws_a") == .unclear);

    // Added again since, with variables of its own: those stay as they are.
    const free = try std.fs.path.join(a, &.{ root, "ws2" });
    const live = try vars_file(sys, a, "ws_a");
    try cwd.writeFile(io, .{ .sub_path = live, .data = "newer" });
    try std.testing.expect(!restore(sys, a, "ws_a", path));
    try std.testing.expect(!restore(sys, a, "ws_a", free));
    try std.testing.expectEqualStrings("newer", try cwd.readFileAlloc(io, live, a, .limited(64)));
    try std.testing.expectEqualStrings("sealed", try cwd.readFileAlloc(io, kept_vars, a, .limited(64)));
    try cwd.deleteFile(io, live);

    try std.testing.expect(restore(sys, a, "ws_a", free));
    try cwd.access(io, try std.fs.path.join(a, &.{ free, "f" }), .{});
    try std.testing.expectEqualStrings("sealed", try cwd.readFileAlloc(io, live, a, .limited(64)));
    try std.testing.expect(restore(sys, a, "ws_a", free)); // stopped before the trash was emptied
    empty_trash(sys, a, "ws_a");
    try std.testing.expectError(error.FileNotFound, cwd.access(io, dir, .{}));
}

// At launch: purge every trash entry whose id is no longer registered, and move back any
// whose id still is (a removal that stopped part way) or whose Undo was pressed.
pub fn purge(app: *App) void {
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const data = paths.dir(app.sys, .data) catch return;
    defer app.sys.gpa.free(data);
    const root = std.fs.path.join(a, &.{ data, TRASH }) catch return;
    var dir = std.Io.Dir.cwd().openDir(app.sys.io, root, .{ .iterate = true }) catch return;
    defer dir.close(app.sys.io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(app.sys.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        names.append(a, a.dupe(u8, entry.name) catch continue) catch {};
    }
    for (names.items) |name| {
        const id = fs_name.unescape(name); // a Windows device name is trashed escaped
        if (app.registry.find(id)) |i| {
            if (restore(app.sys, a, id, app.registry.entries[i].path.slice())) empty_trash(app.sys, a, id);
            continue;
        }
        switch (wanted(app.sys, a, id)) {
            .no => {},
            .unclear => continue,
            .yes => |w| {
                if (app.registry.len >= workspace_registry.MAX) continue;
                if (!restore(app.sys, a, id, w.path)) continue;
                app.registry.add(id, w.name, w.path);
                if (workspace_registry.saved(app.sys, app.registry)) empty_trash(app.sys, a, id);
                continue;
            },
        }
        forget(app, a, id);
        const path = std.fs.path.join(a, &.{ root, name }) catch continue;
        std.Io.Dir.cwd().deleteTree(app.sys.io, path) catch {};
    }
}

// Drop what the other stores kept for a workspace that is gone for good.
fn forget(app: *App, a: std.mem.Allocator, id: []const u8) void {
    forget_drafts(app.sys, a, id);
    session_store.save(app.sys, id, 0, &.{});
    app.history.clear_workspace(id);
    history_store.save(app.sys, &app.history);
    variant_locks.Locks.drop_workspace(app.sys, id);
    parked.forget_workspace(app.sys.gpa, id);
    kept.forget_workspace(app, id);
    watch.forget_workspace(app, id);
    addon.workspace_removed(app, id);
}

// One another workspace lists too is that one's now.
fn forget_drafts(sys: Sys, a: std.mem.Allocator, id: []const u8) void {
    const buckets = session_store.load(sys, a);
    for (buckets) |b| {
        if (!std.mem.eql(u8, b.workspace, id)) continue;
        for (b.tabs) |t| {
            if (t.draft and !session_store.lists_draft(buckets, t.id, id)) draft_store.delete(sys, t.id);
        }
    }
}

test "a removed workspace takes its drafts along, but not one another workspace holds" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest; // the environment block differs
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home = try std.fmt.allocPrintSentinel(a, "DOVER_HOME={s}", .{root}, 0);
    const env = [_:null]?[*:0]const u8{home.ptr};
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = io, .env = .{ .block = .{ .slice = &env } } };
    draft_store.save(sys, "draft-1", .blank);
    draft_store.save(sys, "draft-2", .blank);
    const moved: session_store.Tab = .{ .kind = .request, .id = "draft-1", .draft = true };
    const own: session_store.Tab = .{ .kind = .request, .id = "draft-2", .draft = true };
    session_store.save(sys, "ws_a", 0, &.{ moved, own });
    session_store.save(sys, "ws_b", 0, &.{moved});
    forget_drafts(sys, a, "ws_a");
    try std.testing.expect(draft_store.exists(sys, "draft-1"));
    try std.testing.expect(!draft_store.exists(sys, "draft-2"));
}

test "the trash and variables paths refuse an id that would climb out of the data dir" {
    const sys: Sys = .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "..", ".", "../../Documents", "a/b", "" }) |bad| {
        try std.testing.expectError(error.BadId, trash_dir(sys, arena.allocator(), bad));
        try std.testing.expectError(error.BadId, vars_file(sys, arena.allocator(), bad));
    }
}

test "a workspace that couldn't be opened can be removed, and nothing is dropped unasked meanwhile" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest; // the environment block differs
    const gpa = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const root = @import("../../store/test_dir.zig").path(io, "dover-unopened", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var line: [256]u8 = undefined;
    const home = try std.fmt.bufPrintSentinel(&line, "DOVER_HOME={s}", .{root}, 0);
    // The folder is inside this repo, and one inside a larger repo is never removed.
    const env = [_:null]?[*:0]const u8{ home.ptr, "GIT_DIR=/nowhere" };
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    app.sys = .{ .gpa = gpa, .io = io, .env = .{ .block = .{ .slice = &env } } };
    var reg: workspace_registry.Registry = .{};
    app.registry = &reg;
    reg.add("ws_a", "Payments", "/nowhere/a");
    reg.set_active("ws_a");
    try std.testing.expectEqualStrings("This is your only workspace.", blocked(app, "ws_a").?);

    var pathbuf: [128]u8 = undefined;
    const folder = try std.fmt.bufPrint(&pathbuf, "{s}/ws_b", .{root});
    try std.Io.Dir.cwd().createDirPath(io, folder);
    var filebuf: [160]u8 = undefined;
    const manifest = try std.fmt.bufPrint(&filebuf, "{s}/{s}", .{ folder, layout.workspace_file });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest, .data = "id = \"ws_b\"\n" });
    reg.add("ws_b", workspace_registry.first_name, folder);
    try std.testing.expectEqual(null, blocked(app, "ws_a"));
    try std.testing.expect(!pristine(app, "ws_b"));
    app.store_ok = true;
    try std.testing.expect(pristine(app, "ws_b")); // the open store alone made the difference
}
