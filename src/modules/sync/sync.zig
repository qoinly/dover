const std = @import("std");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const Sys = @import("../../platform/sys.zig").Sys;
const git = @import("git.zig");
const kept = @import("../response/kept.zig");
const git_probe = @import("../request/git_probe.zig");
const addon = @import("addon");
const alert = @import("../../core/widget/alert_dialog.zig");
const git_lock = @import("git_lock.zig");
const branch_picker = @import("branch_picker.zig");
const remote_add = @import("remote_add.zig");

const is_touch = @import("builtin").abi.isAndroid() or @import("builtin").os.tag == .ios;

const MenuEntry = zigui.MenuEntry;

// The sync surface behind the titlebar chip: a menu on the chip's rect, git work on its own
// worker thread (pull/push hit the network; a frame never blocks), and the outcome landed at
// the top of a frame by poll(). The mailbox is module-static, not App state: the worker
// publishes with a release store into memory that outlives any teardown order and the frame
// reads it with an acquire load, so nothing mutates App off a frame.

pub const State = struct {
    status: ?git.Status = null, // for the menu header; refreshed on open + after a sync
    last_sync_s: i64 = 0, // unix seconds of the last successful round trip; 0 = never
};

const Phase = enum(u8) { idle, running, done };

const Mailbox = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    outcome: git.Outcome = .failed, // written by the worker before it publishes done
    quiet: bool = false, // an unattended run: success passes silently, errors still alert
    resolving: bool = false, // this run merged conflicting edits rather than aborting
    first: bool = false, // the first commit of a repository Initialize just made
    report: git.ConflictReport = .{}, // clashes a merge could not settle (resolving runs)
    resolutions: [4 << 10]u8 = undefined, // the user's keep-mine/keep-theirs picks
    res_len: usize = 0,
    sys: Sys = undefined,
    dir: [512]u8 = undefined,
    dir_len: usize = 0,

    fn path(self: *const Mailbox) []const u8 {
        return self.dir[0..self.dir_len];
    }
};

var mail: Mailbox = .{};
var next_first = false; // the next run is the one Initialize starts

pub fn busy() bool {
    return mail.phase.load(.acquire) == @backingInt(Phase.running);
}

// Running, or finished and not yet landed: the frames that must keep coming, since a loop
// that idles without input (Android, macOS) would otherwise never run poll().
pub fn pending() bool {
    const p = mail.phase.load(.acquire);
    std.debug.assert(p <= @backingInt(Phase.done));
    std.debug.assert(@backingInt(Phase.idle) == 0);
    return p != @backingInt(Phase.idle);
}

fn worker(m: *Mailbox) void {
    m.outcome = git.sync(m.sys, m.path());
    m.phase.store(@backingInt(Phase.done), .release);
    zigui.background.nudge(); // poll() lands it on a frame; a hidden window draws none unasked
}

fn resolving_worker(m: *Mailbox) void {
    m.outcome = git.sync_resolving(m.sys, m.path(), &m.report, m.resolutions[0..m.res_len]);
    m.phase.store(@backingInt(Phase.done), .release);
    zigui.background.nudge(); // poll() lands it on a frame; a hidden window draws none unasked
}

pub fn start(app: *App) void {
    spawn_with(app, false, false, "", worker);
}

// An unattended sync (a background checkpoint): outcomes that would only confirm
// success stay silent; anything that needs the user still alerts.
pub fn start_quiet(app: *App) void {
    spawn_with(app, true, false, "", worker);
}

// The auto-merging sync: a conflicting rebase reconciles non-overlapping TOML edits
// instead of aborting outright. `resolving_worker` (and the merge engine it reaches)
// is referenced only from here, so a build with no addon never links it in.
pub fn start_resolving(app: *App) void {
    spawn_with(app, false, true, "", resolving_worker);
}

pub fn start_resolving_quiet(app: *App) void {
    spawn_with(app, true, true, "", resolving_worker);
}

// A resolving sync carrying the user's keep-mine/keep-theirs picks, so a re-run
// settles the fields they chose and completes.
pub fn start_resolving_with(app: *App, resolutions: []const u8) void {
    spawn_with(app, false, true, resolutions, resolving_worker);
}

fn spawn_with(app: *App, quiet: bool, resolving: bool, resolutions: []const u8, comptime wfn: fn (*Mailbox) void) void {
    if (mail.phase.load(.acquire) != @backingInt(Phase.idle)) return;
    const dir = active_dir(app) orelse return;
    if (dir.len > mail.dir.len) return;
    if (resolutions.len > mail.resolutions.len) return;
    // A switch that stopped half-way left a tree nobody has checked: nothing commits it unasked.
    if (quiet and app.branch_flow.unclean) return;
    if (!git_lock.try_lock()) return; // a branch switch or another git job is at work
    mail.quiet = quiet;
    mail.resolving = resolving;
    mail.first = next_first;
    next_first = false;
    @memcpy(mail.resolutions[0..resolutions.len], resolutions);
    mail.res_len = resolutions.len;
    mail.sys = app.sys;
    @memcpy(mail.dir[0..dir.len], dir);
    mail.dir_len = dir.len;
    mail.phase.store(@backingInt(Phase.running), .release);
    // Detached: the worker touches only the static mailbox and shells out, so there
    // is nothing to join; an exit mid-sync abandons the child git, whose push
    // is atomic on the remote side either way.
    const t = std.Thread.spawn(.{}, wfn, .{&mail}) catch {
        wfn(&mail); // no thread to be had: run inline, correct if briefly frozen
        return;
    };
    t.detach();
}

// Top of frame: land a finished sync exactly once. Runs before tabs resolve, so the
// store reload below and the frame's tab/tree slices stay one snapshot.
pub fn poll(app: *App) void {
    if (mail.phase.load(.acquire) != @backingInt(Phase.done)) return;
    const outcome = mail.outcome;
    mail.phase.store(@backingInt(Phase.idle), .release);
    // The lock comes back after the reload below, on this thread, so no save lands between.
    defer git_lock.unlock();
    switch (outcome) {
        .synced => {
            reload_workspace(app);
            if (!mail.quiet) app.toast("Synced", .success);
        },
        // git.sync only stops at a local commit when there is no remote to push to.
        .committed => if (!mail.quiet) {
            if (can_add_remote(app)) {
                app.toast_action("Committed locally. Add a remote to push.", .success, "Add Remote", open_remote_add, app);
            } else {
                app.toast("Committed locally. Add a remote to push.", .success);
            }
        },
        .clean => if (!mail.quiet) app.toast("Everything up to date", .success),
        .conflict => {
            // A resolving run reconciled everything it could; the addon surfaces the
            // remaining clashes in its own view. Otherwise, plain terminal steps.
            if (!(mail.resolving and addon.sync_conflicts(app, mail.report.text()))) alert.show(
                app,
                "Sync stopped: conflicting changes",
                "You and someone else changed the same part of this workspace. Dover stopped the sync and restored everything exactly as you had it. Nothing was lost: your changes are safe in a local commit, and the shared copy is untouched.",
                "To finish, resolve the conflict with Git and sync again:\ngit pull --rebase\nfix the files it marks, then: git rebase --continue",
            );
        },
        .no_identity => {
            const say = identity_text(mail.first);
            alert.show(app, "Git needs your identity", say.what, say.next);
        },
        .auth => alert.show(
            app,
            "Git couldn't authenticate",
            "The remote refused this machine's credentials, so nothing was synced.",
            "Check your access in a terminal (for example, run git pull inside the workspace folder), then sync again.",
        ),
        .failed => alert.show(
            app,
            "Sync didn't finish",
            "Git reported a problem partway through. Your workspace files were not changed.",
            "Details are in the log.",
        ),
    }
    switch (outcome) {
        .synced, .committed, .clean => addon.after_sync(app), // let the addon refresh its own view
        else => {},
    }
    if (app.sync_method == .git) {
        if (active_dir(app)) |dir| app.sync.status = git.status(app.sys, dir);
        // Only a round trip with a remote counts as synced: a commit that stayed on this
        // computer is not "Synced just now".
        const remote = if (app.sync.status) |st| st.has_remote else false;
        if (outcome == .synced or (outcome == .clean and remote))
            app.sync.last_sync_s = now_s(app);
        // Pulled commits may name local files: kept even if the remote goes later.
        // The tree may have changed on disk and a remote come or gone: the probe asks again
        // off this thread, and keeps a gated answer as a mark.
        git_probe.invalidate(app);
    }
}

// The tree on disk changed under the store (a pull, a branch switch): read it again.
pub fn reload_workspace(app: *App) void {
    app.branch_flow.stale_checked = false; // the drafts' versions are judged again
    if (!app.store_ok) return;
    if (app.store.reload()) {
        app.workspace = app.store.workspace;
        app.editors.invalidate();
        kept.sweep(app); // a pulled delete takes its kept response with it
    } else |err| std.log.err("sync: reload: {s}", .{@errorName(err)});
}

fn active_dir(app: *App) ?[]const u8 {
    const e = app.registry.active_entry() orelse return null;
    return e.path.slice();
}

fn now_s(app: *App) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(app.sys.io, .real).nanoseconds, std.time.ns_per_s));
}

// "Synced 2m ago" for the menu, or "" when there has been no successful sync yet.
pub fn synced_ago(app: *App, arena: std.mem.Allocator) []const u8 {
    if (app.sync.last_sync_s == 0) return "";
    const d = now_s(app) - app.sync.last_sync_s;
    if (d < 60) return "Synced just now";
    if (d < 3600) return std.fmt.allocPrint(arena, "Synced {d}m ago", .{@divTrunc(d, 60)}) catch "";
    if (d < 86400) return std.fmt.allocPrint(arena, "Synced {d}h ago", .{@divTrunc(d, 3600)}) catch "";
    return std.fmt.allocPrint(arena, "Synced {d}d ago", .{@divTrunc(d, 86400)}) catch "";
}

// A fresh status for the chip dot and the menu header. Skipped while a sync runs:
// the worker holds the truth and poll() refreshes on completion.
pub fn refresh(app: *App) void {
    if (app.sync_method != .git or busy()) return;
    const dir = active_dir(app) orelse return;
    app.sync.status = git.status(app.sys, dir);
}

pub fn items(f: *zigui.Frame, app: *App) []const MenuEntry {
    var out: std.ArrayList(MenuEntry) = .empty;
    switch (app.sync_method) {
        .local => {
            const head = if (cloud_chip(app)) |c| c.detail else "This workspace is local";
            out.append(f.arena, .{ .kind = .label, .label = head }) catch {};
            out.append(f.arena, .{ .kind = .separator }) catch {};
            out.append(f.arena, .{ .kind = .item, .id = "sync-init", .label = "Initialize Git repository", .icon = .git_branch }) catch {};
        },
        .git => {
            const on = if (app.sync.status) |*s| s.branch() else "";
            out.append(f.arena, .{
                .kind = .item,
                .id = "sync-branch",
                .label = if (on.len > 0) on else "Branches",
                .icon = .git_branch,
                .shortcut = "Switch",
            }) catch {};
            if (app.sync.status) |s| {
                if (s.ahead > 0 or s.behind > 0) {
                    const ab = std.fmt.allocPrint(f.arena, "{d} to push, {d} to pull", .{ s.ahead, s.behind }) catch "";
                    if (ab.len > 0) out.append(f.arena, .{ .kind = .label, .label = ab }) catch {};
                } else if (s.dirty) {
                    out.append(f.arena, .{ .kind = .label, .label = "Uncommitted changes" }) catch {};
                } else {
                    const ago = synced_ago(app, f.arena);
                    if (ago.len > 0) out.append(f.arena, .{ .kind = .label, .label = ago }) catch {};
                }
            }
            out.append(f.arena, .{ .kind = .separator }) catch {};
            if (busy()) {
                out.append(f.arena, .{ .kind = .item, .id = "sync-now", .label = "Syncing", .icon = .loader_pinwheel, .disabled = true }) catch {};
            } else {
                out.append(f.arena, .{ .kind = .item, .id = "sync-now", .label = "Sync now", .icon = .arrow_clockwise }) catch {};
            }
            if (offers_remote_add(app)) {
                out.append(f.arena, .{ .kind = .item, .id = "sync-remote-add", .label = "Add a remote…", .icon = .network }) catch {};
            }
        },
    }
    addon.sync_menu(f, app, &out);
    return out.toOwnedSlice(f.arena) catch &.{};
}

// The addon's view of a workspace it keeps in sync, for the chip and its menu; null in builds
// without an addon, and for a workspace the addon doesn't keep. warn: its last sync ran into a
// problem, which the chip marks with a dot and `detail` names.
pub const CloudChip = struct { label: []const u8, detail: []const u8, busy: bool, warn: bool };

pub fn cloud_chip(app: *App) ?CloudChip {
    if (comptime !@hasDecl(addon, "cloud_chip")) return null;
    const c = addon.cloud_chip(app) orelse return null;
    std.debug.assert(c.label.len > 0);
    return .{ .label = c.label, .detail = c.detail, .busy = c.busy, .warn = c.warn };
}

pub fn on_select(app: *App, id: []const u8) void {
    if (addon.sync_select(app, id)) return;
    if (std.mem.eql(u8, id, "sync-init")) return do_init(app);
    if (std.mem.eql(u8, id, "sync-now")) return start(app);
    if (std.mem.eql(u8, id, "sync-branch")) return branch_picker.open(app);
    if (std.mem.eql(u8, id, "sync-remote-add")) return remote_add.open(app);
}

// A Git workspace with nowhere to push gets a way to add one, on the desktop. An add-on that
// manages remotes itself keeps that to its own dialog.
fn offers_remote_add(app: *App) bool {
    const st = app.sync.status orelse return false;
    return !st.has_remote and can_add_remote(app);
}

fn can_add_remote(app: *App) bool {
    if (comptime is_touch) return false;
    if (app.sync_method != .git) return false;
    if (comptime @hasDecl(addon, "owns_remotes")) {
        if (addon.owns_remotes(app)) return false;
    }
    return true;
}

fn open_remote_add(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    remote_add.open(app);
}

const IdentityText = struct { what: []const u8, next: []const u8 };

// After Initialize nothing was being synced: the repository is there, its first commit waits.
fn identity_text(first: bool) IdentityText {
    const config = "git config --global user.name \"Your Name\"\ngit config --global user.email \"you@example.com\"";
    if (first) return .{
        .what = "Commits record who made them, and Git on this machine has no name and email yet. The repository is set up; its first commit waits for them.",
        .next = "Run these once in a terminal, then choose Sync now to make it:\n" ++ config,
    };
    return .{
        .what = "Commits record who made them, and Git on this machine has no name and email yet. The sync stopped before touching anything.",
        .next = "Run these once in a terminal, then sync again:\n" ++ config,
    };
}

test "after Initialize the identity alert speaks of the first commit, not a sync" {
    const after_init = identity_text(true);
    try std.testing.expect(std.mem.indexOf(u8, after_init.what, "sync") == null);
    try std.testing.expect(std.mem.indexOf(u8, after_init.next, "user.email") != null);
    try std.testing.expect(std.mem.indexOf(u8, identity_text(false).what, "The sync stopped") != null);
}

fn do_init(app: *App) void {
    const dir = active_dir(app) orelse return;
    git.init_repo(app.sys, dir) catch {
        app.toast("Couldn't create the repository.", .destructive);
        return;
    };
    app.sync_method = git.detect(app.sys, dir);
    git_probe.invalidate(app);
    next_first = true;
    start(app); // the first checkpoint commit rides the normal sync path
    next_first = false; // a run that didn't start leaves nothing for the next
}
