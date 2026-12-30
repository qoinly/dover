const std = @import("std");
const App = @import("../../app.zig").App;
const collection_run = @import("../../net/collection_run.zig");
const workspace_registry = @import("../../store/workspace_registry.zig");
const ids = @import("../../store/ids.zig");
const git = @import("../../modules/sync/git.zig");
const git_probe = @import("../request/git_probe.zig");
const seed = @import("../../seed.zig");
const tabs = @import("../tabs/tabs.zig");
const kept = @import("../response/kept.zig");
const cookies = @import("../../net/http/cookies.zig");
const addon = @import("addon");
const zigui = @import("zigui");
const removal = @import("removal.zig");
const undo_toast = @import("../environments/undo_toast.zig");
const fragment_store = @import("../../store/fragment_store.zig");
const vars_recovery = @import("../../store/vars_recovery.zig");

// Workspace switching and creation: reopen the Store on a different workspace
// folder and re-point the app at the new tree. The workspace dropdown routes
// here from overlay.on_select.

// What a switch came to: the workspace is open now, it opens once a sync lands (later), or it
// was refused (an unknown id, a running collection run, a failed open), which was said.
pub const Switch = enum { switched, deferred, refused };

pub fn switch_to(app: *App, id: []const u8) Switch {
    const idx = app.registry.find(id) orelse return .refused;
    // The open workspace again, unless it is the one that failed to open: that is tried again.
    if (app.store_ok and app.registry.active_id.eql(id)) return .switched;
    if (run_blocks(app)) return .refused;
    if (must_wait(app)) {
        later(app, .switch_to, id);
        return .deferred;
    }
    reopen_active(app, idx);
    return if (app.store_ok and app.registry.active_id.eql(id)) .switched else .refused;
}

// A collection run's worker reads and writes the open workspace's variables until it exits, so
// nothing opens another workspace under it. Says so when it refuses.
pub fn run_blocks(app: *App) bool {
    if (app.run_alive()) {
        app.toast("Stop the collection run before switching workspaces.", .destructive);
        return true;
    }
    // A run that just ended may have queued writes this frame has not landed: they belong to
    // the workspace open now, so land them before another one opens.
    collection_run.land_env(app);
    return false;
}

// A sync for the active workspace is running, or has finished and not landed its result yet.
// Its result is written into whichever workspace is open when it lands, so switching,
// creating and removing wait for it.
pub fn busy(app: *App) bool {
    return app.sync_busy() or addon.busy(app);
}

// Busy, and not with work a switch may leave behind: a cloud sync that has written nothing yet
// ends on its own, and that workspace syncs again when it is next opened. A removal waits on busy
// instead, as that sync may still write the workspace's files.
fn must_wait(app: *App) bool {
    if (app.sync_busy()) return true;
    return !addon.leave_workspace(app);
}

// One workspace action waiting for a sync to land (usually under a second, since any edit
// starts an auto-sync). A newer request replaces an older one.
pub const Later = enum { none, switch_to, create, remove };
var later_kind: Later = .none;
var later_id: [64]u8 = undefined;
var later_id_len: usize = 0;
var later_since: f64 = -1;
const LATER_MAX_S: f64 = 15;

// The wait gets a dialog (wait_dialog.zig) once it is long enough to notice: one that ends
// before this would only flash it.
const SHOWN_AFTER_S: f64 = 0.12;
var shown = false;

// What the wait is for, while there is one.
pub fn waiting() Later {
    return later_kind;
}

// Whether the wait's dialog is up.
pub fn wait_shown() bool {
    std.debug.assert(!shown or later_kind != .none);
    return shown;
}

// The name of the workspace about to open, from the click on.
pub fn opening(app: *App) ?[]const u8 {
    return if (later_kind == .switch_to) waiting_name(app) else null;
}

pub fn opens(id: []const u8) bool {
    return later_kind == .switch_to and std.mem.eql(u8, later_id[0..later_id_len], id);
}

pub fn waiting_name(app: *App) ?[]const u8 {
    const idx = app.registry.find(later_id[0..later_id_len]) orelse return null;
    std.debug.assert(idx < app.registry.len);
    return app.registry.entries[idx].name.slice();
}

// Leave the workspaces as they are.
pub fn cancel_wait(_: *App) void {
    end_wait();
}

fn end_wait() void {
    later_kind = .none;
    after_len = 0;
    shown = false;
}

pub fn later(app: *App, kind: Later, id: []const u8) void {
    _ = app;
    later_kind = kind;
    later_id_len = @min(id.len, later_id.len);
    @memcpy(later_id[0..later_id_len], id[0..later_id_len]);
    later_since = -1; // stamped by the next tick, which has the clock
    after_len = 0;
    shown = false;
}

// The request to open once the waiting switch lands: a search hit in another workspace.
var after_id: [ids.SAFE_MAX]u8 = undefined;
var after_len: usize = 0;

pub fn open_after(rid: []const u8) void {
    std.debug.assert(later_kind == .switch_to);
    std.debug.assert(rid.len > 0);
    if (rid.len > after_id.len) return;
    @memcpy(after_id[0..rid.len], rid);
    after_len = rid.len;
}

// Run the waiting action once nothing holds the workspace. Called every frame.
pub fn tick(app: *App, now_s: f64) void {
    if (later_kind == .none) return;
    if (later_since < 0) later_since = now_s;
    // Asked again each time: a sync may turn out to be one a switch can leave.
    const waits = switch (later_kind) {
        .none => false,
        .switch_to, .create => must_wait(app),
        .remove => busy(app),
    };
    if (waits) {
        if (now_s - later_since > LATER_MAX_S) {
            end_wait();
            return app.toast("This is taking long. Try again.", .destructive);
        }
        const left = SHOWN_AFTER_S - (now_s - later_since);
        shown = left <= 0;
        if (shown) app.close_menu(); // one opened since the click would hide under the dialog
        zigui.request_redraw_after(if (left > 0) @min(left, 0.1) else 0.1);
        return;
    }
    const kind = later_kind;
    const after = after_id[0..after_len];
    end_wait();
    const id = later_id[0..later_id_len];
    switch (kind) {
        .none => {},
        .switch_to => if (switch_to(app, id) == .switched and after.len > 0 and app.store.index.lookup(after) != null) {
            app.collections.select(after);
            tabs.open(app, after);
        },
        .create => create(app),
        .remove => removal.remove(app, id),
    }
}

// Said before anything waits on a sync, so a full list never queues a create that can't land.
pub const FULL_MSG = std.fmt.comptimePrint(
    "You have {d} workspaces, the most Dover keeps. Remove one to add another.",
    .{workspace_registry.MAX},
);

pub fn create(app: *App) void {
    std.debug.assert(app.registry.len <= workspace_registry.MAX);
    if (app.registry.len >= workspace_registry.MAX) return app.toast(FULL_MSG, .destructive);
    if (run_blocks(app)) return; // before the folder exists, so none is left unopened
    if (must_wait(app)) return later(app, .create, "");
    var buf: [ids.MAX]u8 = undefined;
    var name_buf: [32]u8 = undefined;
    const name = fresh_name(app, &name_buf);
    const repo = app.registry.repo.slice();
    if (repo.len == 0) return app.toast("Couldn't create workspace", .destructive); // no data folder
    // create() marks the new one active, but the switch below still has the open one's tabs
    // and responses to put away under its own id.
    var was_buf: [ids.SAFE_MAX]u8 = undefined;
    const was_id = app.registry.active_id.slice();
    const was_len = @min(was_id.len, was_buf.len);
    @memcpy(was_buf[0..was_len], was_id[0..was_len]);
    const new_id = workspace_registry.create(app.sys, app.registry, repo, name, &buf) catch |err| {
        // A sync that landed a workspace while this one waited can fill the last place.
        const msg = if (err == error.RegistryFull) FULL_MSG else "Couldn't create workspace";
        app.toast(msg, .destructive);
        return;
    };
    const idx = app.registry.find(new_id) orelse return;
    std.debug.assert(idx < app.registry.len);
    app.registry.set_active(was_buf[0..was_len]);
    reopen_active(app, idx);
}

// "New Workspace", or the first "New Workspace N" not taken, so new ones are told apart.
fn fresh_name(app: *App, buf: []u8) []const u8 {
    const base = "New Workspace";
    var n: usize = 1;
    while (n < 1000) : (n += 1) {
        const name = if (n == 1) base else std.fmt.bufPrint(buf, base ++ " {d}", .{n}) catch return base;
        var taken = false;
        for (app.registry.entries[0..app.registry.len]) |*e| {
            if (std.mem.eql(u8, e.name.slice(), name)) taken = true;
        }
        if (!taken) return name;
    }
    return base;
}

// The workspace open before this one, while it is still listed and not the open one.
var previous_id: [ids.SAFE_MAX]u8 = undefined;
var previous_len: usize = 0;

pub fn previous(app: *App) ?[]const u8 {
    const id = previous_id[0..previous_len];
    if (id.len == 0 or app.registry.active_id.eql(id)) return null;
    return if (app.registry.find(id) != null) id else null;
}

fn note_previous(app: *App) void {
    const id = app.registry.active_id.slice();
    std.debug.assert(id.len <= previous_id.len);
    @memcpy(previous_id[0..id.len], id);
    previous_len = id.len;
}

// Remove is in the menu of the active workspace only, which one that fails to open doesn't become,
// so the toast that says so offers it.
const Unopened = struct { app: *App, id: [ids.SAFE_MAX]u8, len: usize };
var unopened: [3]Unopened = undefined;
var unopened_next: usize = 0;

fn say_unopened(app: *App, e: *const workspace_registry.Entry) void {
    const u = &unopened[unopened_next];
    unopened_next = (unopened_next + 1) % unopened.len;
    undo_toast.retire(&app.toasts, u);
    const id = e.id.slice();
    std.debug.assert(id.len <= u.id.len);
    u.* = .{ .app = app, .id = undefined, .len = id.len };
    @memcpy(u.id[0..id.len], id);
    var buf: [160]u8 = undefined;
    const said = std.fmt.bufPrint(&buf, "Couldn't open {s}", .{e.name.slice()}) catch "Couldn't open that workspace";
    app.toast_action(said, .destructive, "Remove", remove_unopened, u);
}

fn remove_unopened(ctx: ?*anyopaque) void {
    const u: *const Unopened = @ptrCast(@alignCast(ctx.?));
    removal.ask(u.app, u.id[0..u.len]);
}

// Opens the first other workspace that can be, for one about to be removed. Those that can't are
// passed in silence: their toasts would push out the one with Undo.
pub fn step_off(app: *App, id: []const u8) bool {
    std.debug.assert(!busy(app)); // the removal waited for it
    if (run_blocks(app)) return false;
    for (app.registry.entries[0..app.registry.len], 0..) |*o, i| {
        if (!o.id.eql(id) and reopen(app, i)) return true;
    }
    return false;
}

fn reopen_active(app: *App, idx: usize) void {
    // A run's worker reads and writes this workspace's variables until it exits; switching
    // under it would hand it freed ones, or let its writes land in the next workspace.
    if (run_blocks(app)) return;
    if (!reopen(app, idx)) say_unopened(app, &app.registry.entries[idx]);
}

fn reopen(app: *App, idx: usize) bool {
    const e = &app.registry.entries[idx];
    // The outgoing workspace's tabs are saved first: both calls read the active workspace,
    // so they must run before set_active below.
    tabs.flush_editors(app);
    tabs.session_save(app);

    app.store.reopen(e.path.slice()) catch return false;
    var drafts: tabs.Drafts = .{};
    if (!app.store_ok) {
        drafts.take(app); // the workspace at startup failed to open
        app.store_ok = true;
    } else if (app.registry.active_entry()) |out| tabs.park_responses(app, out.id.slice());
    // As at startup: temp files a crash left beside this workspace's fragments libraries.
    fragment_store.sweep_temps(app.sys, app.store.root);
    // Fail closed: a failed VarStore.reopen keeps the old workspace's store alive, and serving
    // it to the new workspace would leak secrets across workspaces, so variables switch off
    // until a later switch opens them.
    if (app.vars_present) app.reopen_vars(e.id.slice(), .{ .system = {} }) catch |err| {
        std.log.err("varstore: reopen '{s}': {s}", .{ e.id.slice(), @errorName(err) });
        const why = vars_recovery.warning(app.vars_problem);
        if (vars_recovery.can_start_over(app.vars_problem, false)) {
            app.toast(why, .destructive);
        } else if (why.len > 0) {
            const off = "Couldn't load this workspace's variables; variables are off here.";
            app.toast(off, .destructive);
        }
    };
    app.variant_locks.load(e.id.slice()); // remembered variant picks follow the workspace
    if (!app.registry.active_id.eql(e.id.slice())) note_previous(app);
    app.registry.set_active(e.id.slice());
    app.workspace = app.store.workspace;
    app.workspace_name = e.name.slice(); // points into the app-resident registry
    app.sync_method = git.detect(app.sys, e.path.slice());
    app.sync.status = if (app.sync_method == .git) git.status(app.sys, e.path.slice()) else null;
    git_probe.warm(app); // whether its history came from elsewhere, answered before a send asks
    cookies.jar().clear(app.sys.gpa); // cookies are per-workspace: don't leak a session across
    // These name a tab by its place in the strip, which is another workspace's from here on.
    app.close_menu();
    app.tab_close.open = false;
    app.save_dialog.reset();
    app.collections = .{}; // the new tree has different ids; reset expand + select
    // A request id can repeat across trees, so drop the editor's loaded-tab memo:
    // the next ensure() must reseed from the new workspace, not skip on a false
    // id match. (flush_editors above already persisted the outgoing edits.)
    app.editors.invalidate();
    // Open tabs belong to the workspace they were opened in: restore its own bucket, or
    // seed or blank it on a first visit.
    if (!tabs.restore_session(app)) {
        if (seed.is_demo(app.workspace)) tabs.seed_demo(app) else tabs.reset(app);
    }
    drafts.put(app);
    // Restoring the tabs reopens them, which would drill a phone into one; a switch lands
    // on the new workspace's list instead.
    app.nav_open_request = false;
    kept.sweep(app); // requests a sync deleted while this workspace was away
    workspace_registry.save(app.sys, app.registry);
    return true;
}

test "every Remove on a toast is for the workspace the toast names" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    var reg: workspace_registry.Registry = .{};
    app.toast("Request saved", .success);
    for ([_][]const u8{ "a", "b", "c", "d", "e" }) |id| {
        reg.add(id, id, "/x");
        say_unopened(app, &reg.entries[reg.len - 1]);
    }
    var buttons: usize = 0;
    for (&app.toasts) |*t| {
        const ctx = t.action_ctx orelse continue;
        const slot: *const Unopened = @ptrCast(@alignCast(ctx));
        try std.testing.expect(std.mem.endsWith(u8, t.text, slot.id[0..slot.len]));
        buttons += 1;
    }
    try std.testing.expect(buttons > 0);
}

test "a full workspace list says so instead of a bare failure" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    var reg: workspace_registry.Registry = .{};
    reg.len = workspace_registry.MAX;
    app.registry = &reg;
    app.store_ok = true;
    create(app);
    try std.testing.expectEqual(workspace_registry.MAX, reg.len);
    try std.testing.expect(app.toasts[0].active);
    try std.testing.expectEqualStrings(FULL_MSG, app.toasts[0].text);
    try std.testing.expect(std.mem.indexOf(u8, FULL_MSG, std.fmt.comptimePrint("{d} workspaces", .{workspace_registry.MAX})) != null);
}

test "a waiting switch names its workspace until it is cancelled" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    var reg: workspace_registry.Registry = .{};
    app.registry = &reg;
    reg.add("ws_a", "Payments", "/a");
    defer end_wait();

    try std.testing.expectEqual(null, opening(app));
    later(app, .switch_to, "ws_a");
    try std.testing.expectEqualStrings("Payments", opening(app).?);
    try std.testing.expect(opens("ws_a") and !opens("ws_b"));
    try std.testing.expect(!wait_shown()); // not before it has lasted
    cancel_wait(app);
    try std.testing.expectEqual(Later.none, waiting());
    try std.testing.expectEqual(null, opening(app));

    later(app, .remove, "ws_a");
    try std.testing.expectEqual(null, opening(app)); // it is not about to open

    // A search hit opens after its own switch only.
    later(app, .switch_to, "ws_a");
    open_after("req_1");
    try std.testing.expectEqualStrings("req_1", after_id[0..after_len]);
    later(app, .switch_to, "ws_a");
    try std.testing.expectEqual(@as(usize, 0), after_len);
}

test "the workspace open before this one is offered while it is still there" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    var reg: workspace_registry.Registry = .{};
    app.registry = &reg;
    reg.add("ws_a", "A", "/tmp/a");
    reg.add("ws_b", "B", "/tmp/b");
    reg.set_active("ws_a");
    previous_len = 0;
    defer previous_len = 0;
    try std.testing.expectEqual(null, previous(app));
    note_previous(app);
    try std.testing.expectEqual(null, previous(app)); // still the open one
    reg.set_active("ws_b");
    try std.testing.expectEqualStrings("ws_a", previous(app).?);
    reg.remove("ws_a");
    try std.testing.expectEqual(null, previous(app));
}
