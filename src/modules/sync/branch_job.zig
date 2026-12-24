const std = @import("std");
const zigui = @import("zigui");
const Sys = @import("../../platform/sys.zig").Sys;
const git = @import("git.zig");
const refs = @import("refs.zig");
const git_lock = @import("git_lock.zig");
const changes = @import("changes.zig");

// Branch work on its own thread: listing, switching and creating all shell out to git, and none
// of it may hold a frame. One job at a time; the worker writes only this mailbox and publishes
// with a release store, the frame takes the result once with an acquire load, the same shape as
// sync.zig's.

pub const Op = enum(u8) { list, search, switch_to, create };
pub const DIR_MAX = 512;

const Phase = enum(u8) { idle, running, done };

pub const Mailbox = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    op: Op = .list,
    sys: Sys = undefined,
    dir: [DIR_MAX]u8 = undefined,
    dir_len: usize = 0,
    // In: the branch to switch to, the new branch's name, or the search query.
    target: refs.Branch = .{},
    // Out.
    list: refs.List = .{},
    listed: bool = false,
    // The status before a switch or a create (to tell a refusal that changed nothing from one
    // that stopped half-way) and after the job.
    before: ?git.Status = null,
    status: ?git.Status = null,
    outcome: refs.SwitchOutcome = .failed,
    old_git: bool = false,
    // The uncommitted changes after the job, named for the Bring Changes question.
    changes: changes.List = .{ .store = &mail_changes },
    changes_ok: bool = false,
    // This job holds the git lock (a switch or a create), until release().
    locked: bool = false,
    // A listing was asked for while a job was out: its result is already stale (a commit landed
    // meanwhile), so the frame skips its changes and lists again once it lands.
    again: bool = false,

    pub fn path(self: *const Mailbox) []const u8 {
        return self.dir[0..self.dir_len];
    }

    // Claim the mailbox for a job in `dir`; false while another job is out, the path won't fit,
    // or (for a switch or a create, which rewrite the tree) another git job holds the lock. A
    // listing only reads, so it never takes the lock: opening the picker blocks no save or sync.
    pub fn begin(self: *Mailbox, op: Op, sys: Sys, dir: []const u8) bool {
        if (dir.len == 0 or dir.len > self.dir.len) return false;
        const writes = op == .switch_to or op == .create;
        if (writes and !git_lock.try_lock()) return false;
        if (self.phase.cmpxchgStrong(@backingInt(Phase.idle), @backingInt(Phase.running), .acq_rel, .acquire) != null) {
            if (writes) git_lock.unlock();
            return false;
        }
        self.locked = writes;
        self.op = op;
        self.sys = sys;
        @memcpy(self.dir[0..dir.len], dir);
        self.dir_len = dir.len;
        self.listed = false;
        self.before = null;
        self.status = null;
        self.old_git = false;
        self.outcome = .failed;
        return true;
    }

    pub fn finish(self: *Mailbox) void {
        std.debug.assert(self.phase.load(.acquire) == @backingInt(Phase.running));
        self.phase.store(@backingInt(Phase.done), .release);
    }

    // The finished job, exactly once; null while idle or running.
    pub fn take(self: *Mailbox) ?*Mailbox {
        if (self.phase.load(.acquire) != @backingInt(Phase.done)) return null;
        self.phase.store(@backingInt(Phase.idle), .release);
        return self;
    }

    // Give the lock back once the frame has landed the job (reloaded the workspace), so nothing
    // writes between the switch and the reload. On the UI thread only.
    pub fn release(self: *Mailbox) void {
        if (!self.locked) return;
        self.locked = false;
        git_lock.unlock();
    }

    // Ask for a listing; one asked while a job is out goes out once that job has landed.
    pub fn want_list(self: *Mailbox) void {
        self.again = true;
    }

    // The changes a landed job read, unless a listing was asked for while it was out: a commit
    // landed meanwhile, so they are already stale and the listing owed replaces them.
    pub fn fresh_changes(self: *const Mailbox) ?*const changes.List {
        std.debug.assert(!self.running());
        std.debug.assert(self.changes.len <= changes.MAX);
        if (!self.changes_ok or self.again) return null;
        return &self.changes;
    }

    // Whether a listing is owed now that nothing is out; true once per ask.
    pub fn list_due(self: *Mailbox) bool {
        if (!self.again or self.pending()) return false;
        self.again = false;
        return true;
    }

    pub fn running(self: *const Mailbox) bool {
        return self.phase.load(.acquire) == @backingInt(Phase.running);
    }

    pub fn pending(self: *const Mailbox) bool {
        return self.phase.load(.acquire) != @backingInt(Phase.idle);
    }
};

pub var mail: Mailbox = .{};
var mail_changes: changes.Store = undefined;

pub fn busy() bool {
    return mail.running();
}

pub fn pending() bool {
    return mail.pending();
}

fn work(m: *Mailbox) void {
    m.old_git = !git.version_ok(m.sys);
    if (m.op == .switch_to or m.op == .create) {
        m.before = git.status(m.sys, m.path());
        m.outcome = if (m.old_git)
            .old_git
        else if (m.op == .switch_to)
            git.switch_branch(m.sys, m.path(), &m.target)
        else
            git.create_branch(m.sys, m.path(), m.target.name());
    }
    // Every job ends with a fresh list and status, so the picker and the chip show what is true now.
    m.listed = if (m.op == .search)
        git.search_branches(m.sys, m.path(), m.target.name(), &m.list)
    else
        git.branches(m.sys, m.path(), &m.list);
    m.status = git.status(m.sys, m.path());
    // Naming every change can take a while; a switch or a create holds the git lock, so the
    // listing that follows it reads them once the lock is back.
    m.changes_ok = m.op == .list or m.op == .search;
    if (m.changes_ok) m.changes_ok = git.uncommitted(m.sys, m.path(), &m.changes);
}

// Whether a job that didn't switch left HEAD and the branch where they were, so "nothing changed"
// is true. Unknown either side counts as changed.
pub fn unchanged(before: ?git.Status, after: ?git.Status) bool {
    const b = before orelse return false;
    const a = after orelse return false;
    return std.mem.eql(u8, b.oid(), a.oid()) and std.mem.eql(u8, b.branch(), a.branch()) and b.tree_hash == a.tree_hash;
}

fn worker(m: *Mailbox) void {
    work(m);
    m.finish();
    zigui.background.nudge();
}

// Start `op` in `dir` for `target` (ignored by .list). False when a job is already out.
pub fn start(op: Op, sys: Sys, dir: []const u8, target: ?*const refs.Branch) bool {
    if (!mail.begin(op, sys, dir)) return false;
    mail.target = if (target) |t| t.* else .{};
    const t = std.Thread.spawn(.{}, worker, .{&mail}) catch {
        worker(&mail);
        return true;
    };
    t.detach();
    return true;
}

// A target for .create: a local branch carrying just the name.
pub fn named(name: []const u8) ?refs.Branch {
    if (name.len == 0 or name.len > refs.NAME_MAX) return null;
    var b: refs.Branch = .{};
    @memcpy(b.name_buf[0..name.len], name);
    b.name_len = @intCast(name.len);
    return b;
}

const testing = std.testing;

test "the mailbox takes one job at a time and hands each result over once" {
    var m: Mailbox = .{};
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    try testing.expect(!m.pending());
    try testing.expect(m.take() == null);
    try testing.expect(!m.begin(.list, sys, ""));
    var long: [600]u8 = @splat('a');
    try testing.expect(!m.begin(.list, sys, &long));
    try testing.expect(m.begin(.switch_to, sys, "/w"));
    try testing.expect(m.running());
    try testing.expect(git_lock.held());
    try testing.expect(!m.begin(.list, sys, "/w")); // one at a time
    try testing.expect(m.take() == null); // not finished yet
    m.outcome = .switched;
    m.finish();
    try testing.expect(!m.running());
    try testing.expect(m.pending());
    const got = m.take().?;
    try testing.expectEqual(Op.switch_to, got.op);
    try testing.expectEqual(refs.SwitchOutcome.switched, got.outcome);
    try testing.expectEqualStrings("/w", got.path());
    try testing.expect(git_lock.held()); // held until the frame has landed it
    got.release();
    try testing.expect(!git_lock.held());
    try testing.expect(m.take() == null); // exactly once
    try testing.expect(!m.pending());
    try testing.expect(m.begin(.list, sys, "/w")); // free again
    try testing.expectEqual(refs.SwitchOutcome.failed, m.outcome); // a new job starts clean
    try testing.expect(!git_lock.held()); // a listing takes no lock
    try testing.expect(git_lock.try_lock()); // so a save or sync can still start
    git_lock.unlock();
    m.finish();
    m.take().?.release();
    try testing.expect(!git_lock.held());
}

test "a listing asked while a job is out is owed once that job lands, and only once" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var m: Mailbox = .{};
    try testing.expect(!m.list_due());
    try testing.expect(m.begin(.list, sys, "/w"));
    m.want_list();
    try testing.expect(!m.list_due()); // still out
    m.finish();
    try testing.expect(!m.list_due()); // landed but not yet taken
    _ = m.take().?;
    try testing.expect(m.list_due());
    try testing.expect(!m.list_due());
}

fn landed_listing(m: *Mailbox, sys: Sys, status: []const u8, ask_meanwhile: bool) void {
    std.debug.assert(m.begin(.list, sys, "/w"));
    changes.parse(&m.changes, status);
    m.changes_ok = true;
    if (ask_meanwhile) m.want_list();
    m.finish();
    _ = m.take().?;
}

test "changes from a listing asked again while out are skipped, and the listing after it lands them" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    const store = try testing.allocator.create(changes.Store);
    defer testing.allocator.destroy(store);
    const shown_store = try testing.allocator.create(changes.Store);
    defer testing.allocator.destroy(shown_store);
    var m: Mailbox = .{ .changes = .{ .store = store } };
    var shown: changes.List = .{ .store = shown_store };
    landed_listing(&m, sys, " M a.toml\x00", false);
    shown.copy_from(m.fresh_changes().?);
    try testing.expectEqual(@as(u16, 1), shown.len);
    try testing.expect(!m.list_due());
    // A commit lands while the next listing is out: what it read is stale.
    landed_listing(&m, sys, " M a.toml\x00 M b.toml\x00", true);
    try testing.expect(m.fresh_changes() == null);
    try testing.expectEqual(@as(u16, 1), shown.len);
    try testing.expect(m.list_due());
    landed_listing(&m, sys, "", false);
    shown.copy_from(m.fresh_changes().?);
    try testing.expectEqual(@as(u16, 0), shown.len);
    try testing.expect(!m.list_due());
}

test "unchanged compares HEAD and the branch, and doubts a missing side" {
    var a: git.Status = .{};
    @memcpy(a.branch_buf[0..4], "main");
    a.branch_len = 4;
    @memcpy(a.oid_buf[0..3], "abc");
    a.oid_len = 3;
    var b = a;
    try testing.expect(unchanged(a, b));
    b.oid_buf[0] = 'x';
    try testing.expect(!unchanged(a, b));
    b = a;
    b.branch_buf[0] = 'x';
    try testing.expect(!unchanged(a, b));
    b = a;
    b.tree_hash = 7; // the same commit and branch, but the files moved
    try testing.expect(!unchanged(a, b));
    try testing.expect(!unchanged(null, a));
    try testing.expect(!unchanged(a, null));
}

test "named carries a branch name, refusing empty and oversized ones" {
    try testing.expectEqualStrings("topic", named("topic").?.name());
    try testing.expect(!named("topic").?.is_remote());
    try testing.expect(named("") == null);
    const long: [refs.NAME_MAX + 1]u8 = @splat('a');
    try testing.expect(named(&long) == null);
}

const test_dir = @import("../../store/test_dir.zig");

fn test_git(sys: Sys, dir: []const u8, argv: []const []const u8) !void {
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    const r = try std.process.run(sys.gpa, threaded.io(), .{ .argv = argv, .cwd = .{ .path = dir } });
    defer sys.gpa.free(r.stdout);
    defer sys.gpa.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("{s}: {s}\n", .{ argv[1], r.stderr });
        return error.GitFailed;
    }
}

fn test_repo(sys: Sys, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    try test_git(sys, dir, &.{ "git", "init", "-q", "-b", "main" });
    try test_git(sys, dir, &.{ "git", "config", "user.name", "T" });
    try test_git(sys, dir, &.{ "git", "config", "user.email", "t@dover.local" });
    // Git for Windows stops at 260 characters unless told otherwise, and the test folder is deep.
    if (@import("builtin").os.tag == .windows) try test_git(sys, dir, &.{ "git", "config", "core.longpaths", "true" });
    try test_git(sys, dir, &.{ "git", "commit", "-q", "--allow-empty", "-m", "first" });
}

test "a switch git reports failed after HEAD moved is not called unchanged" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-branch-unclean", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    test_repo(sys, dir) catch return error.SkipZigTest;
    try test_git(sys, dir, &.{ "git", "branch", "other" });
    // A post-checkout hook that fails: git switches, then exits non-zero, as a checkout cut off
    // part-way would leave things changed behind a failure.
    var hb: [128]u8 = undefined;
    const hook = try std.fmt.bufPrint(&hb, "{s}/.git/hooks/post-checkout", .{dir});
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = hook, .data = "#!/bin/sh\nexit 1\n" });
    try test_git(sys, dir, &.{ "chmod", "+x", ".git/hooks/post-checkout" });
    const before = git.status(sys, dir);
    var target: refs.Branch = named("other").?;
    const outcome = git.switch_branch(sys, dir, &target);
    try testing.expect(outcome != .switched);
    try testing.expect(!unchanged(before, git.status(sys, dir)));
    // A refusal that truly changed nothing reads as unchanged.
    target = named("nope").?;
    const before2 = git.status(sys, dir);
    try testing.expectEqual(refs.SwitchOutcome.not_found, git.switch_branch(sys, dir, &target));
    try testing.expect(unchanged(before2, git.status(sys, dir)));
}

test "a switch names no changes while it holds the lock; the listing after it does" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-branch-changes-lock", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    test_repo(sys, dir) catch return error.SkipZigTest;
    try test_git(sys, dir, &.{ "git", "branch", "other" });
    var pb: [128]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/new.toml", .{dir}), .data = "x = 1\n" });
    const store = try testing.allocator.create(changes.Store);
    defer testing.allocator.destroy(store);
    var m: Mailbox = .{ .changes = .{ .store = store } };
    try testing.expect(m.begin(.switch_to, sys, dir));
    m.target = named("other").?;
    work(&m);
    m.finish();
    _ = m.take().?;
    m.release();
    try testing.expectEqual(refs.SwitchOutcome.switched, m.outcome);
    try testing.expect(!m.changes_ok);
    try testing.expect(m.begin(.list, sys, dir));
    work(&m);
    try testing.expect(m.changes_ok);
    try testing.expectEqual(@as(u16, 1), m.changes.len);
}

test "a repository with more refs than the list holds lists the current branch, locals, then remotes" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-branch-many", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    test_repo(sys, dir) catch return error.SkipZigTest;
    try test_git(sys, dir, &.{ "git", "remote", "add", "origin", "/nonexistent/dover-test" });
    var sha_buf: [64]u8 = undefined;
    const sha = blk: {
        var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
        defer threaded.deinit();
        const r = try std.process.run(sys.gpa, threaded.io(), .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .cwd = .{ .path = dir } });
        defer sys.gpa.free(r.stdout);
        defer sys.gpa.free(r.stderr);
        const t = std.mem.trim(u8, r.stdout, " \n");
        @memcpy(sha_buf[0..t.len], t);
        break :blk sha_buf[0..t.len];
    };
    // 400 local and 400 remote branches with long names: far past 64 KB of for-each-ref output.
    var packed_refs: std.ArrayList(u8) = .empty;
    defer packed_refs.deinit(testing.allocator);
    try packed_refs.appendSlice(testing.allocator, "# pack-refs with: peeled fully-peeled sorted\n");
    const pad: [150]u8 = @splat('x');
    for (0..400) |i| try packed_refs.print(testing.allocator, "{s} refs/heads/feature/{s}-{d:0>4}\n", .{ sha, &pad, i });
    for (0..400) |i| try packed_refs.print(testing.allocator, "{s} refs/remotes/origin/r/{s}-{d:0>4}\n", .{ sha, &pad, i });
    var pb: [128]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/.git/packed-refs", .{dir}), .data = packed_refs.items });

    var list: refs.List = .{};
    try testing.expect(git.branches(sys, dir, &list));
    try testing.expectEqual(@as(u16, refs.BRANCH_MAX), list.len);
    try testing.expect(list.truncated);
    try testing.expectEqual(@as(u32, 801), list.total);
    try testing.expect(list.current() != null);
    try testing.expectEqualStrings("main", list.current().?.name());
    // No remote branch pushes a local one out: the list is all local.
    for (list.slice()) |*b| try testing.expect(!b.is_remote());

    // A search reaches past the cut.
    try testing.expect(git.search_branches(sys, dir, "r/x", &list));
    var remotes_found: usize = 0;
    for (list.slice()) |*b| {
        if (b.is_remote()) remotes_found += 1;
    }
    try testing.expect(remotes_found > 0);
}

test "a detached HEAD reads as its short commit id, and a long branch name fits the status" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-branch-detached", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    test_repo(sys, dir) catch return error.SkipZigTest;
    const long = "team/" ++ @as([150]u8, @splat('a'));
    try test_git(sys, dir, &.{ "git", "switch", "-q", "-c", long });
    try testing.expectEqualStrings(long, git.status(sys, dir).?.branch());
    try test_git(sys, dir, &.{ "git", "switch", "-q", "--detach" });
    const st = git.status(sys, dir).?;
    try testing.expect(st.detached);
    try testing.expectEqual(@as(usize, 7), st.branch().len);
    try testing.expect(std.mem.startsWith(u8, st.oid(), st.branch()));
}
