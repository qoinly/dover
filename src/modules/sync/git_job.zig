const std = @import("std");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const Sys = @import("../../platform/sys.zig").Sys;
const git = @import("git.zig");
const git_lock = @import("git_lock.zig");
const remote_url = @import("remote_url.zig");
const sync_mod = @import("sync.zig");
const git_probe = @import("../request/git_probe.zig");

// Git work an add-on asks for, run on a worker: one job at a time, its arguments copied in, its
// outcome and output handed back once on a frame. Every argument is checked by the git.zig
// function that runs it; argv only, never a shell.

pub const Op = enum(u8) { remote_list, remote_add, remote_remove, fetch, push, pull, stash_list, stash_show, stash_push, stash_apply, stash_pop, stash_drop, commit, push_upstream, file_log, show_at, range_log, remote_status, stash_files, show_two };

pub const Outcome = enum(u8) { ok, auth, rejected, not_found, conflict, stashed, timed_out, exists, invalid, nothing, dirty, no_identity, old_git, busy, failed };

pub const ARG_MAX = 4;

// Why a job didn't start. `busy` only when other git work holds it up, never for anything else.
pub const Start = enum(u8) { started, busy, not_git, failed };
const OUT_MAX = 64 << 10;

const Phase = enum(u8) { idle, running, done };

const Mailbox = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    op: Op = .remote_list,
    sys: Sys = undefined,
    dir: [512]u8 = undefined,
    dir_len: usize = 0,
    // Copies of the job's arguments, any length, freed when the job lands.
    args: [ARG_MAX][]u8 = @splat(&.{}),
    outcome: Outcome = .failed,
    out: [OUT_MAX]u8 = undefined,
    out_len: usize = 0,
    status: ?git.Status = null,
    // This job holds the git lock (every op but the read-only listing), until the frame lands it.
    locked: bool = false,

    fn arg(self: *const Mailbox, i: usize) []const u8 {
        return self.args[i];
    }

    fn free_args(self: *Mailbox) void {
        for (&self.args) |*a| {
            if (a.len > 0) self.sys.gpa.free(a.*);
            a.* = &.{};
        }
    }
};

var mail: Mailbox = .{};

// The last finished job, for the add-on to take on a frame.
pub const Result = struct {
    op: Op,
    outcome: Outcome,
    // The job's output (remote_list), valid until the next job starts.
    text: []const u8,
    // The workspace folder it ran in, and whether that is still the active workspace: a result
    // from one left meanwhile is not about what is on screen.
    dir: []const u8 = "",
    here: bool = true,
};
var landed: ?Result = null;

pub fn busy() bool {
    return mail.phase.load(.acquire) == @backingInt(Phase.running);
}

pub fn pending() bool {
    return mail.phase.load(.acquire) != @backingInt(Phase.idle);
}

// Every op but the read-only listing holds the git lock, so a listing never blocks a save.
fn takes_lock(op: Op) bool {
    return switch (op) {
        .remote_list, .stash_list, .stash_show, .file_log, .show_at, .range_log, .remote_status, .stash_files, .show_two => false,
        else => true,
    };
}

// Whether an op changes the working tree, so the workspace is read again after it.
fn touches_tree(op: Op) bool {
    return switch (op) {
        .pull, .stash_push, .stash_apply, .stash_pop => true,
        else => false,
    };
}

fn work(m: *Mailbox) void {
    m.out_len = 0;
    m.outcome = switch (m.op) {
        .remote_list => list: {
            m.out_len = git.remotes_text(m.sys, m.dir[0..m.dir_len], &m.out).len;
            break :list .ok;
        },
        .remote_add => from_remote(git.remote_add(m.sys, m.dir[0..m.dir_len], m.arg(0), m.arg(1))),
        .remote_remove => from_remote(git.remote_remove(m.sys, m.dir[0..m.dir_len], m.arg(0))),
        .fetch => from_net(git.fetch_remote(m.sys, m.dir[0..m.dir_len], m.arg(0))),
        .push => from_net(git.push_branch(m.sys, m.dir[0..m.dir_len], m.arg(0), m.arg(1), m.arg(2).len > 0)),
        .pull => from_net(git.pull_branch(m.sys, m.dir[0..m.dir_len], m.arg(0), m.arg(1))),
        .stash_list => list: {
            m.out_len = git.stash_list(m.sys, m.dir[0..m.dir_len], &m.out).len;
            break :list .ok;
        },
        .stash_show => show: {
            m.out_len = git.stash_show(m.sys, m.dir[0..m.dir_len], m.arg(0), &m.out).len;
            break :show if (git.valid_stash_ref(m.arg(0))) .ok else .invalid;
        },
        .stash_push => from_stash(git.stash_push(m.sys, m.dir[0..m.dir_len], m.arg(0))),
        .stash_apply => from_stash(git.stash_apply(m.sys, m.dir[0..m.dir_len], m.arg(0), m.arg(1), false)),
        .stash_pop => from_stash(git.stash_apply(m.sys, m.dir[0..m.dir_len], m.arg(0), m.arg(1), true)),
        .stash_drop => from_stash(git.stash_drop(m.sys, m.dir[0..m.dir_len], m.arg(0), m.arg(1))),
        .commit => switch (git.commit_paths(m.sys, m.dir[0..m.dir_len], m.arg(1), m.arg(0))) {
            .done => .ok,
            .nothing => .nothing,
            .no_identity => .no_identity,
            .invalid => .invalid,
            .old_git => .old_git,
            .failed => .failed,
        },
        .push_upstream => from_net(git.push_upstream(m.sys, m.dir[0..m.dir_len])),
        .file_log => log: {
            m.out_len = git.file_log(m.sys, m.dir[0..m.dir_len], m.arg(0), &m.out).len;
            break :log .ok;
        },
        // Two versions at once, before and after a commit: "<rev>^" and "<rev>", split by a
        // NUL line no TOML file holds.
        .show_at => show: {
            var parent_buf: [48]u8 = undefined;
            const parent = std.fmt.bufPrint(&parent_buf, "{s}^", .{m.arg(0)}) catch break :show .invalid;
            const before = git.show_at(m.sys, m.dir[0..m.dir_len], parent, m.arg(1), &m.out).len;
            if (before + 2 > m.out.len) break :show .failed;
            m.out[before] = 0;
            m.out[before + 1] = '\n';
            const after = git.show_at(m.sys, m.dir[0..m.dir_len], m.arg(0), m.arg(1), m.out[before + 2 ..]).len;
            m.out_len = before + 2 + after;
            break :show if (git.valid_rev(m.arg(0))) .ok else .invalid;
        },
        .stash_files => files: {
            m.out_len = git.stash_files(m.sys, m.dir[0..m.dir_len], &m.out).len;
            break :files .ok;
        },
        // A file at two revisions, split like show_at's.
        .show_two => show: {
            if (!git.valid_rev(m.arg(0)) or !git.valid_rev(m.arg(1))) break :show .invalid;
            const before = git.show_at(m.sys, m.dir[0..m.dir_len], m.arg(0), m.arg(2), &m.out).len;
            if (before + 2 > m.out.len) break :show .failed;
            m.out[before] = 0;
            m.out[before + 1] = '\n';
            // A fourth argument is the file's path at the second revision, when it moved.
            const path_b = if (m.arg(3).len > 0) m.arg(3) else m.arg(2);
            const after = git.show_at(m.sys, m.dir[0..m.dir_len], m.arg(1), path_b, m.out[before + 2 ..]).len;
            m.out_len = before + 2 + after;
            break :show .ok;
        },
        .remote_status => status: {
            m.out_len = git.remote_status(m.sys, m.dir[0..m.dir_len], &m.out).len;
            break :status .ok;
        },
        .range_log => log: {
            m.out_len = git.range_log(m.sys, m.dir[0..m.dir_len], m.arg(0), m.arg(1), m.arg(2), &m.out).len;
            break :log .ok;
        },
    };
    m.status = git.status(m.sys, m.dir[0..m.dir_len]);
}

fn from_remote(o: git.RemoteOutcome) Outcome {
    return switch (o) {
        .done => .ok,
        .exists => .exists,
        .invalid => .invalid,
        .failed => .failed,
    };
}

fn from_stash(o: git.StashOutcome) Outcome {
    return switch (o) {
        .done => .ok,
        .nothing => .nothing,
        .dirty => .dirty,
        .conflict => .conflict,
        .invalid => .invalid,
        .failed => .failed,
    };
}

pub fn from_net(o: remote_url.NetOutcome) Outcome {
    return switch (o) {
        .ok => .ok,
        .auth => .auth,
        .rejected => .rejected,
        .not_found => .not_found,
        .conflict => .conflict,
        .stashed => .stashed,
        .timed_out => .timed_out,
        .failed => .failed,
    };
}

fn worker(m: *Mailbox) void {
    work(m);
    m.phase.store(@backingInt(Phase.done), .release);
    zigui.background.nudge();
}

// Start `op` in the active git workspace with up to ARG_MAX arguments of any length.
pub fn start(app: *App, op: Op, args: []const []const u8) Start {
    std.debug.assert(args.len <= ARG_MAX);
    if (app.sync_method != .git) return .not_git;
    const e = app.registry.active_entry() orelse return .not_git;
    const dir = e.path.slice();
    if (dir.len == 0) return .not_git;
    return begin(app.sys, dir, op, args);
}

fn begin(sys: Sys, dir: []const u8, op: Op, args: []const []const u8) Start {
    std.debug.assert(args.len <= ARG_MAX);
    std.debug.assert(dir.len > 0);
    if (dir.len > mail.dir.len) return .failed;
    if (mail.phase.load(.acquire) != @backingInt(Phase.idle)) return .busy;
    std.debug.assert(mail.args[0].len == 0);
    mail.sys = sys;
    for (args, 0..) |a, i| {
        mail.args[i] = sys.gpa.dupe(u8, a) catch {
            mail.free_args();
            return .failed;
        };
    }
    const writes = takes_lock(op);
    if (writes and !git_lock.try_lock()) {
        mail.free_args();
        return .busy;
    }
    mail.locked = writes;
    mail.op = op;
    @memcpy(mail.dir[0..dir.len], dir);
    mail.dir_len = dir.len;
    landed = null;
    mail.phase.store(@backingInt(Phase.running), .release);
    const t = std.Thread.spawn(.{}, worker, .{&mail}) catch {
        worker(&mail);
        return .started;
    };
    t.detach();
    return .started;
}

// Top of frame: land a finished job. A pull reloads the workspace before anything reads it.
pub fn poll(app: *App) void {
    if (mail.phase.load(.acquire) != @backingInt(Phase.done)) return;
    mail.free_args();
    mail.phase.store(@backingInt(Phase.idle), .release);
    // The lock comes back after the reload below, on this thread, so no save lands between.
    defer if (mail.locked) {
        mail.locked = false;
        git_lock.unlock();
    };
    // The outcome is the add-on's whatever happens next, so a job that started never leaves it
    // waiting; only the status and the reread belong to the workspace the job ran in.
    const dir = mail.dir[0..mail.dir_len];
    const active = if (app.registry.active_entry()) |e| e.path.slice() else "";
    const here = std.mem.eql(u8, active, dir);
    landed = .{ .op = mail.op, .outcome = mail.outcome, .text = mail.out[0..mail.out_len], .dir = dir, .here = here };
    if (!here) return; // the workspace changed under it
    if (mail.status) |st| app.sync.status = st;
    // Read the tree again after any pull: a failed one is undone, but never trust that blind.
    if (touches_tree(mail.op)) {
        sync_mod.reload_workspace(app);
        git_probe.invalidate(app);
    }
}

// What the running job is doing, for the titlebar chip; null when none runs.
pub fn busy_label() ?[]const u8 {
    if (!busy()) return null;
    return switch (mail.op) {
        .push => "Pushing",
        .pull => "Pulling",
        .fetch => "Fetching",
        .stash_push => "Stashing",
        .stash_apply, .stash_pop => "Applying",
        .commit => "Committing",
        .push_upstream => "Pushing",
        .remote_list, .remote_add, .remote_remove, .stash_list, .stash_show, .stash_drop, .file_log, .show_at, .range_log, .remote_status, .stash_files, .show_two => null,
    };
}

pub fn take() ?Result {
    const r = landed orelse return null;
    landed = null;
    return r;
}

test "only the read-only ops run without the lock, and the ops that rewrite the tree reread it" {
    for (std.enums.values(Op)) |op| {
        const reads = op == .remote_list or op == .stash_list or op == .stash_show or op == .file_log or op == .show_at or op == .range_log or op == .remote_status or op == .stash_files or op == .show_two;
        try std.testing.expectEqual(!reads, takes_lock(op));
        const rewrites = op == .pull or op == .stash_push or op == .stash_apply or op == .stash_pop;
        try std.testing.expectEqual(rewrites, touches_tree(op));
    }
    try std.testing.expectEqual(Outcome.auth, from_net(.auth));
    try std.testing.expectEqual(Outcome.rejected, from_net(.rejected));
    try std.testing.expectEqual(Outcome.timed_out, from_net(.timed_out));
}

test "a job takes arguments of any length, and only other git work makes it busy" {
    const t = std.testing;
    const sys: Sys = .{ .gpa = t.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    const long = try t.allocator.alloc(u8, 200 << 10);
    defer t.allocator.free(long);
    @memset(long, 'a');
    const failing: Sys = .{ .gpa = t.failing_allocator, .io = sys.io, .env = sys.env };
    try t.expectEqual(Start.failed, begin(failing, ".", .file_log, &.{long}));
    try t.expectEqual(Start.failed, begin(sys, &(@as([mail.dir.len + 1]u8, @splat('d'))), .file_log, &.{}));
    try t.expectEqual(Start.started, begin(sys, ".", .file_log, &.{long}));
    try t.expectEqual(Start.busy, begin(sys, ".", .file_log, &.{"x"}));
    while (mail.phase.load(.acquire) != @backingInt(Phase.done)) std.Thread.yield() catch {};
    try t.expectEqual(long.len, mail.arg(0).len);
    try t.expectEqual(Start.busy, begin(sys, ".", .file_log, &.{"x"})); // not landed yet
    mail.free_args();
    mail.phase.store(@backingInt(Phase.idle), .release);
}
