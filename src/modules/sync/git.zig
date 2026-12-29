const std = @import("std");
const Sys = @import("../../platform/sys.zig").Sys;
const ast = @import("../../store/toml/ast.zig");
const merge = @import("../../store/toml/merge.zig");
const reader = @import("../../store/toml/reader.zig");
const refs = @import("refs.zig");
const changes = @import("changes.zig");
const durable = @import("../../platform/durable.zig");
const remote_url = @import("remote_url.zig");
const log_safe = @import("../../platform/log_safe.zig");

// Sync over the system `git`, shelled out per command. Zero bytes of git code in
// the binary, and auth stays the user's own git setup (SSH agent, credential
// helpers), so private remotes work exactly as well as the user's terminal does.
// Absent git degrades to .local. Detection runs once per workspace open/switch,
// never per frame.

pub const Method = enum {
    local,
    git,

    pub fn label(m: Method) []const u8 {
        return switch (m) {
            .local => "Local",
            .git => "Git",
        };
    }
};

// A hung child (network-less remote FS, a wedged git) must never wedge the app.
const TIMEOUT: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };
// pull/push cross the network; they run on a background task, so a slow remote may
// take its time, bounded only against hanging forever.
const TIMEOUT_NET: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } };
const OUT_LIMIT: std.Io.Limit = .limited(64 << 10);

// A workspace counts as git only when the repo was made for Dover data: its root at
// the workspace dir itself, the workspaces/ dir, or the dover root (prefix depth
// <= 2). A repo found further up (a dotfiles $HOME, a repo containing the whole
// disk) is incidental containment, not a sync setup, and must not flip the label.
pub fn detect(sys: Sys, dir: []const u8) Method {
    // No .git that near means local, whatever git would say, and starting git to hear it costs
    // several milliseconds on the UI thread at every workspace switch.
    if (!in_repo(sys, dir, PREFIX_MAX + 1)) return .local;
    const res = run(sys, dir, &.{ "git", "rev-parse", "--show-prefix" }) catch return .local;
    defer free(sys, res);
    if (!ok(res.term)) return .local;
    const prefix = std.mem.trim(u8, res.stdout, " \r\n");
    return if (std.mem.count(u8, prefix, "/") <= PREFIX_MAX) .git else .local;
}

const PREFIX_MAX = 2;

// Whether `dir` sits inside a larger repository rather than being one itself. Removing such a
// folder from this device would become a deletion the next commit in that repo pushes.
pub fn inside_larger_repo(sys: Sys, dir: []const u8) bool {
    const res = run(sys, dir, &.{ "git", "rev-parse", "--show-prefix" }) catch return false;
    defer free(sys, res);
    if (!ok(res.term)) return false;
    return std.mem.trim(u8, res.stdout, " \r\n").len > 0;
}

pub const Status = struct {
    branch_buf: [refs.NAME_MAX]u8 = undefined,
    branch_len: usize = 0,
    dirty: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
    has_upstream: bool = false,
    has_remote: bool = false,
    // A hash of the whole porcelain status, so any change to the tree shows.
    tree_hash: u64 = 0,
    // HEAD's commit id; "" before the first commit.
    oid_buf: [40]u8 = undefined,
    oid_len: usize = 0,
    detached: bool = false,

    pub fn oid(self: *const Status) []const u8 {
        return self.oid_buf[0..self.oid_len];
    }

    pub fn branch(self: *const Status) []const u8 {
        return self.branch_buf[0..self.branch_len];
    }
};

pub fn status(sys: Sys, dir: []const u8) ?Status {
    const res = run(sys, dir, &.{ "git", "status", "--porcelain=v2", "--branch" }) catch return null;
    defer free(sys, res);
    if (!ok(res.term)) return null;
    var st: Status = .{ .tree_hash = std.hash.Wyhash.hash(0, res.stdout) };
    var it = std.mem.splitScalar(u8, res.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "# branch.head ")) {
            const name = std.mem.trim(u8, line["# branch.head ".len..], " \r");
            st.detached = std.mem.eql(u8, name, "(detached)");
            st.branch_len = @min(name.len, st.branch_buf.len);
            @memcpy(st.branch_buf[0..st.branch_len], name[0..st.branch_len]);
        } else if (std.mem.startsWith(u8, line, "# branch.oid ")) {
            const id = std.mem.trim(u8, line["# branch.oid ".len..], " \r");
            if (!std.mem.eql(u8, id, "(initial)")) {
                st.oid_len = @min(id.len, st.oid_buf.len);
                @memcpy(st.oid_buf[0..st.oid_len], id[0..st.oid_len]);
            }
        } else if (std.mem.startsWith(u8, line, "# branch.upstream ")) {
            st.has_upstream = true;
        } else if (std.mem.startsWith(u8, line, "# branch.ab ")) {
            var parts = std.mem.tokenizeScalar(u8, line["# branch.ab ".len..], ' ');
            while (parts.next()) |p| {
                if (p.len < 2) continue;
                const n = std.fmt.parseInt(u32, p[1..], 10) catch 0;
                if (p[0] == '+') st.ahead = n;
                if (p[0] == '-') st.behind = n;
            }
        } else if (line.len > 0 and line[0] != '#') {
            st.dirty = true;
        }
    }
    // A detached HEAD reads as the short id of the commit it sits on.
    if (st.detached and st.oid_len >= 7) {
        @memcpy(st.branch_buf[0..7], st.oid_buf[0..7]);
        st.branch_len = 7;
    }
    st.has_remote = st.has_upstream or has_remote(sys, dir);
    std.debug.assert(!st.has_upstream or st.has_remote);
    return st;
}

// Make the workspace a repo: init + the two seed files that keep TOML data sane in
// git. No commit here; the first checkpoint rides the normal sync() path so the
// missing-identity case surfaces exactly once, there.
pub fn init_repo(sys: Sys, dir: []const u8) !void {
    const res = try run(sys, dir, &.{ "git", "init", "-q" });
    defer free(sys, res);
    if (!ok(res.term)) return error.InitFailed;
    // autocrlf on Windows would rewrite TOML line endings into spurious diffs.
    try seed_file(sys, dir, ".gitattributes", "*.toml text eol=lf\n");
    // The store's atomic writes go through *.tmp; a sync racing one must not stage it.
    try seed_file(sys, dir, ".gitignore", "*.tmp\n");
}

fn seed_file(sys: Sys, dir: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(sys.gpa, &.{ dir, name });
    defer sys.gpa.free(path);
    if (std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, .limited(4096))) |old| {
        sys.gpa.free(old); // present already (the user's own): leave it alone
        return;
    } else |_| {}
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = data });
}

pub const Outcome = enum {
    synced, // committed (if needed), pulled, pushed
    committed, // no remote: the checkpoint commit is the whole sync
    clean, // nothing to commit, nothing to push or pull
    conflict, // rebase hit conflicts; aborted, workspace restored
    no_identity, // git has no user.name/user.email
    auth, // the remote rejected credentials
    failed,
};

// The built-in git sync action, run on a background task (network). Order matters:
// commit first so the local state is a commit the rebase can replay; pulling onto a
// dirty tree is refused by git.
pub fn sync(sys: Sys, dir: []const u8) Outcome {
    // A conflict left in the tree is never committed: `add -A` would take its markers as resolved.
    if (has_unmerged(sys, dir)) return .conflict;
    {
        const add = run(sys, dir, &.{ "git", "add", "-A" }) catch |e| {
            start_failed("add", e);
            return .failed;
        };
        defer free(sys, add);
        if (!ok(add.term)) {
            step_failed("add", add);
            return .failed;
        }
    }
    const st = status(sys, dir) orelse {
        step_failed_plain("status");
        return .failed;
    };
    var committed = false;
    if (st.dirty) {
        const c = run(sys, dir, &.{ "git", "commit", "-q", "-m", "dover sync" }) catch |e| {
            start_failed("commit", e);
            return .failed;
        };
        defer free(sys, c);
        if (!ok(c.term)) {
            if (contains_any(c, &.{ "user.name", "user.email", "who you are" })) return .no_identity;
            step_failed("commit", c);
            return .failed;
        }
        committed = true;
    }
    if (!has_remote(sys, dir)) return if (committed) .committed else .clean;
    if (st.has_upstream) {
        const p = run_net(sys, dir, &.{ "git", "pull", "--rebase", "-q" }) catch |e| {
            start_failed("pull", e);
            return .failed;
        };
        defer free(sys, p);
        if (!ok(p.term)) {
            // Never leave the repo mid-rebase: the store reads these files live.
            const abort = run(sys, dir, &.{ "git", "rebase", "--abort" }) catch null;
            if (abort) |a| free(sys, a);
            if (contains_any(p, &.{ "Authentication", "could not read Username", "Permission denied", "access denied" })) return .auth;
            if (contains_any(p, &.{ "CONFLICT", "could not apply", "Merge conflict" })) return .conflict;
            step_failed("pull", p);
            return .failed;
        }
    }
    const push_argv: []const []const u8 = if (st.has_upstream)
        &.{ "git", "push", "-q" }
    else
        &.{ "git", "push", "-q", "-u", "origin", "HEAD" };
    const push = run_net(sys, dir, push_argv) catch |e| {
        start_failed("push", e);
        return .failed;
    };
    defer free(sys, push);
    if (!ok(push.term)) {
        if (contains_any(push, &.{ "Authentication", "could not read Username", "Permission denied", "access denied" })) return .auth;
        step_failed("push", push);
        return .failed;
    }
    // A first push (no upstream yet) always moved something; otherwise "synced"
    // only when the round actually committed, pushed, or pulled.
    return if (committed or !st.has_upstream or st.ahead > 0 or st.behind > 0) .synced else .clean;
}

// The local and remote branches, most recently committed first: every local one up to the
// list's room (the current branch always), then the remote ones in the room left. `total`
// counts them all, so a cut list can say so. False when git couldn't list them.
pub fn branches(sys: Sys, dir: []const u8, out: *refs.List) bool {
    out.len = 0;
    out.truncated = false;
    out.total = 0;
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const remotes = capture_alloc(sys, dir, a, &.{ "git", "remote" }) orelse return false;
    const count = std.fmt.comptimePrint("--count={d}", .{refs.BRANCH_MAX});
    const locals = capture_alloc(sys, dir, a, &.{ "git", "for-each-ref", "--sort=-committerdate", count, refs.FORMAT, "refs/heads" }) orelse return false;
    const remote_refs = capture_alloc(sys, dir, a, &.{ "git", "for-each-ref", "--sort=-committerdate", count, refs.FORMAT, "refs/remotes" }) orelse return false;
    // The current branch, in case it is older than every local branch that fit.
    const current = capture_alloc(sys, dir, a, &.{ "git", "for-each-ref", refs.FORMAT, "--points-at=HEAD", "refs/heads" }) orelse "";
    // One line per ref, empty for a branch and the target for an alias (origin/HEAD), which
    // the list leaves out and so must not count.
    const all = capture_alloc(sys, dir, a, &.{ "git", "for-each-ref", "--format=%(symref)", "refs/heads", "refs/remotes" }) orelse "";
    refs.parse_parts(out, current, locals, remote_refs, remotes);
    out.total = @intCast(@min(refs.count_branches(all), std.math.maxInt(u32)));
    if (out.total > out.len) out.truncated = true;
    return true;
}

// Branches whose name holds `query` (any case), local and remote, for a search past a cut list.
// Git lists every ref and the filter runs here: a ref pattern's wildcards stop at slashes.
pub fn search_branches(sys: Sys, dir: []const u8, query: []const u8, out: *refs.List) bool {
    if (query.len == 0) return branches(sys, dir, out);
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const remotes = capture_alloc(sys, dir, a, &.{ "git", "remote" }) orelse return false;
    const locals = capture_alloc(sys, dir, a, &.{ "git", "for-each-ref", "--sort=-committerdate", refs.FORMAT, "refs/heads" }) orelse return false;
    const remote_refs = capture_alloc(sys, dir, a, &.{ "git", "for-each-ref", "--sort=-committerdate", refs.FORMAT, "refs/remotes" }) orelse return false;
    refs.parse_parts(out, "", refs.matching(a, locals, query), refs.matching(a, remote_refs, query), remotes);
    out.total = out.len;
    return true;
}

// The oldest git Dover works with: switch and --end-of-options need 2.24, a commit's
// --pathspec-from-file 2.25.
pub const MIN_GIT = "2.25";
const MIN_MAJOR = 2;
const MIN_MINOR = 25;

// Whether this machine's git is new enough. Asked once per run; a git that can't answer counts as
// new enough, so a check never blocks a working setup.
pub fn version_ok(sys: Sys) bool {
    const State = struct {
        var known: std.atomic.Value(u8) = .init(0); // 0 unknown, 1 ok, 2 too old
    };
    switch (State.known.load(.acquire)) {
        1 => return true,
        2 => return false,
        else => {},
    }
    var buf: [128]u8 = undefined;
    const text = capture(sys, ".", &.{ "git", "--version" }, &buf);
    const good = version_text_ok(text);
    State.known.store(if (good) 1 else 2, .release);
    return good;
}

fn version_text_ok(text: []const u8) bool {
    comptime std.debug.assert(MIN_MAJOR == 2 and MIN_MINOR == 25); // MIN_GIT says the same
    return text.len == 0 or refs.version_at_least(text, MIN_MAJOR, MIN_MINOR);
}

test "git 2.25 is the oldest Dover takes, and a git that doesn't say counts as new enough" {
    try testing.expect(!version_text_ok("git version 2.24.4\n"));
    try testing.expect(version_text_ok("git version 2.25.0\n"));
    try testing.expect(version_text_ok("git version 2.43.0\n"));
    try testing.expect(version_text_ok(""));
}

// Switch to `target`, carrying uncommitted changes when git can. A remote branch becomes a local
// one of the same name that tracks it. Nothing is forced: when the changes would be overwritten
// git refuses and the tree stays exactly as it was.
pub fn switch_branch(sys: Sys, dir: []const u8, target: *const refs.Branch) refs.SwitchOutcome {
    if (refs.name_problem(target.short()) != null) return .invalid_name;
    // The long timeout: a checkout cut off mid-way leaves a half-written tree, worse than a wait.
    const res = if (target.is_remote())
        run_long(sys, dir, &.{ "git", "switch", "--no-guess", "--track", "-c", target.short(), "--end-of-options", target.name() })
    else
        run_long(sys, dir, &.{ "git", "switch", "--no-guess", "--end-of-options", target.name() });
    const r = res catch return .failed;
    defer free(sys, r);
    if (ok(r.term)) return .switched;
    return refs.classify_switch(r.stderr);
}

// A new branch at the current commit, switched to; uncommitted changes come along untouched.
pub fn create_branch(sys: Sys, dir: []const u8, name: []const u8) refs.SwitchOutcome {
    if (refs.name_problem(name) != null) return .invalid_name;
    {
        const c = run(sys, dir, &.{ "git", "check-ref-format", "--branch", name }) catch return .failed;
        defer free(sys, c);
        if (!ok(c.term)) return .invalid_name;
    }
    const r = run_long(sys, dir, &.{ "git", "switch", "--no-guess", "-c", name }) catch return .failed;
    defer free(sys, r);
    if (ok(r.term)) return .switched;
    return refs.classify_switch(r.stderr);
}

// The uncommitted changes, each named as Dover shows it: a request's name, method and the
// collection and folders it sits in. False when git couldn't say.
pub fn uncommitted(sys: Sys, dir: []const u8, out: *changes.List) bool {
    out.len = 0;
    out.total = 0;
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Only the workspace's own files, named from the workspace even when the repository's root
    // is above it (porcelain paths are from the root).
    const raw = capture_alloc(sys, dir, a, &.{ "git", "status", "--porcelain", "-z", "--untracked-files=all", "--", "." }) orelse return false;
    const text = strip_status_prefix(a, raw, show_prefix(sys, dir, a));
    changes.parse(out, text);
    // Deleted files are read from HEAD through one git process, not one per file.
    var head: HeadBlobs = .{ .sys = sys, .dir = dir };
    defer head.close();
    // Many changes share a collection or folder: each manifest is read once.
    var parent_names: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    for (out.store.items[0..out.len]) |*c| {
        if (c.kind == .file) continue;
        var item = std.heap.ArenaAllocator.init(sys.gpa);
        defer item.deinit();
        const ia = item.allocator();
        if (entity_doc(&head, out.path(c), ia)) |doc| {
            if (doc.root.get_string("name")) |n| out.set_name(c, n);
            if (doc.root.get_string("id")) |v| out.set_id(c, v);
            if (c.kind == .request) {
                if (doc.root.get_string("method")) |m| c.method = std.meta.stringToEnum(changes.Method, m);
            }
        }
        var parent_paths: [8][changes.PATH_MAX]u8 = undefined;
        var lens: [8]usize = undefined;
        const n = changes.parents(out.path(c), &parent_paths, &lens);
        for (0..n) |i| {
            const pp = parent_paths[i][0..lens[i]];
            if (std.mem.eql(u8, pp, out.path(c))) continue; // a manifest is not its own parent
            const got = parent_names.getOrPut(a, pp) catch continue;
            if (!got.found_existing) {
                got.key_ptr.* = a.dupe(u8, pp) catch pp;
                got.value_ptr.* = null;
                if (entity_doc(&head, pp, a)) |doc| if (doc.root.get_string("name")) |name| {
                    got.value_ptr.* = name;
                };
            }
            if (got.value_ptr.*) |name| out.add_crumb(c, name);
        }
    }
    return true;
}

// A workspace file parsed, from the working tree or, when it is gone or doesn't parse (conflict
// markers left by git run outside Dover), from HEAD.
fn entity_doc(head: *HeadBlobs, rel: []const u8, a: std.mem.Allocator) ?ast.Doc {
    const work = work_blob(head.sys, head.dir, rel, a);
    if (work.len > 0) {
        if (reader.parse(a, work)) |d| return d else |_| {}
    }
    const src = head.get(rel, a);
    if (src.len == 0) return null;
    return reader.parse(a, src) catch null;
}

// `git remote -v`: name, URL and (fetch) or (push), tab and space separated, one line each.
pub fn remotes_text(sys: Sys, dir: []const u8, buf: []u8) []const u8 {
    return capture(sys, dir, &.{ "git", "remote", "-v" }, buf);
}

pub const RemoteOutcome = enum { done, exists, invalid, failed };

pub fn remote_add(sys: Sys, dir: []const u8, name: []const u8, url: []const u8) RemoteOutcome {
    if (remote_url.name_problem(name) != null or remote_url.url_problem(url) != null) return .invalid;
    const r = run(sys, dir, &.{ "git", "remote", "add", "--", name, url }) catch return .failed;
    defer free(sys, r);
    if (ok(r.term)) return .done;
    return if (contains_any(r, &.{"already exists"})) .exists else .failed;
}

pub fn remote_remove(sys: Sys, dir: []const u8, name: []const u8) RemoteOutcome {
    if (remote_url.name_problem(name) != null) return .invalid;
    const r = run(sys, dir, &.{ "git", "remote", "remove", "--", name }) catch return .failed;
    defer free(sys, r);
    return if (ok(r.term)) .done else .failed;
}

pub fn fetch_remote(sys: Sys, dir: []const u8, remote: []const u8) remote_url.NetOutcome {
    if (remote_url.name_problem(remote) != null) return .failed;
    const r = run_net(sys, dir, &.{ "git", "fetch", "-q", "--prune", "--", remote }) catch |err| return net_error(err);
    defer free(sys, r);
    return net_outcome(r);
}

// Push local `branch` to the same name on `remote`, optionally making it the branch's upstream.
// Never forced: a remote that moved on refuses, and the person pulls first.
pub fn push_branch(sys: Sys, dir: []const u8, remote: []const u8, branch: []const u8, upstream: bool) remote_url.NetOutcome {
    if (remote_url.name_problem(remote) != null or refs.name_problem(branch) != null) return .failed;
    var spec_buf: [2 * refs.NAME_MAX + 32]u8 = undefined;
    const spec = std.fmt.bufPrint(&spec_buf, "refs/heads/{s}:refs/heads/{s}", .{ branch, branch }) catch return .failed;
    const argv: []const []const u8 = if (upstream)
        &.{ "git", "push", "-q", "--porcelain", "-u", "--", remote, spec }
    else
        &.{ "git", "push", "-q", "--porcelain", "--", remote, spec };
    const r = run_net(sys, dir, argv) catch |err| return net_error(err);
    defer free(sys, r);
    return net_outcome(r);
}

// Bring `branch` of `remote` into the current branch by rebasing onto it. Uncommitted changes
// are set aside for the pull and put back after; a conflict in the rebase undoes the whole pull,
// changes and all. When the rebase lands but putting the changes back clashes (git still exits 0
// and leaves conflict markers), the tree goes back to the pulled commit and the changes stay in
// git's autostash entry: .stashed.
pub fn pull_branch(sys: Sys, dir: []const u8, remote: []const u8, branch: []const u8) remote_url.NetOutcome {
    if (remote_url.name_problem(remote) != null or refs.name_problem(branch) != null) return .failed;
    var before_buf: [64]u8 = undefined;
    const before = stash_top(sys, dir, &before_buf);
    const r = run_net(sys, dir, &.{ "git", "pull", "-q", "--rebase", "--autostash", "--", remote, branch }) catch |err| {
        if (rebase_in_progress(sys, dir)) abort_rebase(sys, dir);
        return net_error(err);
    };
    defer free(sys, r);
    const outcome = net_outcome(r);
    if (outcome != .ok and rebase_in_progress(sys, dir)) abort_rebase(sys, dir);
    if (outcome == .ok and (has_unmerged(sys, dir) or contains_any(r, &.{"resulted in conflicts"}))) return settle_autostash(sys, dir, before);
    return outcome;
}

// The autostash's re-apply clashed: conflict markers sit in the tree. When git kept the changes
// in a fresh "autostash" entry, the whole tree goes back to HEAD (everything that was uncommitted
// is in that entry; untracked files were never stashed and stay). Otherwise only the conflicted
// paths go back to HEAD. Either way no marker is left for a sync to commit.
fn settle_autostash(sys: Sys, dir: []const u8, before: []const u8) remote_url.NetOutcome {
    var after_buf: [64]u8 = undefined;
    const after = stash_top(sys, dir, &after_buf);
    var subject_buf: [64]u8 = undefined;
    const subject = std.mem.trim(u8, capture(sys, dir, &.{ "git", "stash", "list", "-n", "1", "--format=%gs" }, &subject_buf), " \r\n");
    const fresh = after.len > 0 and !std.mem.eql(u8, after, before) and std.mem.eql(u8, subject, "autostash");
    if (fresh) {
        const reset = run(sys, dir, &.{ "git", "reset", "-q", "--hard", "HEAD" }) catch return .failed;
        defer free(sys, reset);
        if (ok(reset.term) and !has_unmerged(sys, dir)) return .stashed;
    }
    restore_unmerged(sys, dir);
    return if (has_unmerged(sys, dir)) .failed else if (fresh) .stashed else .conflict;
}

// The id refs/stash points at, "" when there is no stash.
fn stash_top(sys: Sys, dir: []const u8, buf: []u8) []const u8 {
    return std.mem.trim(u8, capture(sys, dir, &.{ "git", "rev-parse", "-q", "--verify", "refs/stash" }, buf), " \r\n");
}

// Whether git holds any path as unmerged: a conflict left in the tree.
pub fn has_unmerged(sys: Sys, dir: []const u8) bool {
    const r = run(sys, dir, &.{ "git", "ls-files", "-u", "-z" }) catch return false;
    defer free(sys, r);
    return ok(r.term) and r.stdout.len > 0;
}

// Put every unmerged path back as HEAD has it; a path HEAD doesn't have leaves the index and
// the tree. Paths are taken literally, never as patterns.
fn restore_unmerged(sys: Sys, dir: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = capture_alloc(sys, dir, a, &.{ "git", "diff", "--name-only", "-z", "--diff-filter=U" }) orelse return;
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |p| {
        if (p.len == 0) continue;
        const co = run(sys, dir, &.{ "git", "--literal-pathspecs", "checkout", "-q", "HEAD", "--", p }) catch continue;
        const restored = ok(co.term);
        free(sys, co);
        if (restored) continue;
        const rm = run(sys, dir, &.{ "git", "--literal-pathspecs", "rm", "-q", "-f", "--", p }) catch continue;
        free(sys, rm);
    }
}

fn net_outcome(r: std.process.RunResult) remote_url.NetOutcome {
    if (ok(r.term)) return .ok;
    const out = remote_url.classify_net(r.stderr);
    return if (out == .failed) remote_url.classify_net(r.stdout) else out;
}

fn net_error(err: anyerror) remote_url.NetOutcome {
    return if (err == error.Timeout) .timed_out else .failed;
}

// The stashes, newest first: "stash@{N}<TAB>commit id<TAB>unix seconds<TAB>message" per line.
pub fn stash_list(sys: Sys, dir: []const u8, buf: []u8) []const u8 {
    return capture(sys, dir, &.{ "git", "stash", "list", "--format=%gd%x09%H%x09%ct%x09%gs" }, buf);
}

// The files each stash holds, untracked ones included where git can show them (2.32 on):
// per stash "stash@{N}\0<count>\0" then <count> pairs "<status>\0<path>\0" (A, M or D), renames
// as a delete and an add. At most STASH_FILES_MAX stashes.
pub const STASH_FILES_MAX = 64;
pub fn stash_files(sys: Sys, dir: []const u8, buf: []u8) []const u8 {
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const refs_text = capture_alloc(sys, dir, a, &.{ "git", "stash", "list", "--format=%gd" }) orelse return "";
    var out: std.Io.Writer = .fixed(buf);
    var it = std.mem.splitScalar(u8, refs_text, '\n');
    var n: usize = 0;
    while (it.next()) |raw| {
        const ref = std.mem.trim(u8, raw, " \r");
        if (!valid_stash_ref(ref)) continue;
        if (n == STASH_FILES_MAX) break;
        n += 1;
        const files = capture_alloc(sys, dir, a, &.{ "git", "stash", "show", "--include-untracked", "--name-status", "--no-renames", "-z", ref }) orelse
            capture_alloc(sys, dir, a, &.{ "git", "stash", "show", "--name-status", "--no-renames", "-z", ref }) orelse "";
        // Whole pairs only, so a cut-off listing never shifts the next stash's fields.
        const pairs = std.mem.count(u8, files, "\x00") / 2;
        var end: usize = 0;
        for (0..pairs * 2) |_| end = (std.mem.indexOfScalarPos(u8, files, end, 0) orelse break) + 1;
        out.print("{s}\x00{d}\x00", .{ ref, pairs }) catch break;
        out.writeAll(files[0..end]) catch break;
    }
    return out.buffered();
}

// What a stash holds, as a unified diff: untracked files included where git can show them
// (2.32 on), the tracked ones alone before that.
pub fn stash_show(sys: Sys, dir: []const u8, ref: []const u8, buf: []u8) []const u8 {
    if (!valid_stash_ref(ref)) return "";
    const full = capture(sys, dir, &.{ "git", "stash", "show", "-p", "--include-untracked", "--no-color", ref }, buf);
    if (full.len > 0) return full;
    return capture(sys, dir, &.{ "git", "stash", "show", "-p", "--no-color", ref }, buf);
}

// Whether `ref` still names the stash with commit `id`: a stash is acted on by its place in the
// list and its id together, so a list that moved since it was read never touches another one.
pub fn stash_is(sys: Sys, dir: []const u8, ref: []const u8, id: []const u8) bool {
    if (!valid_stash_ref(ref) or id.len != 40) return false;
    for (id) |c| if (!std.ascii.isHex(c)) return false;
    var buf: [64]u8 = undefined;
    const got = std.mem.trim(u8, capture(sys, dir, &.{ "git", "rev-parse", "-q", "--verify", "--end-of-options", ref }, &buf), " \r\n");
    return std.mem.eql(u8, got, id);
}

pub const StashOutcome = enum { done, nothing, dirty, conflict, invalid, failed };

// Put the uncommitted changes (untracked files too) aside under `message`.
pub fn stash_push(sys: Sys, dir: []const u8, message: []const u8) StashOutcome {
    if (message.len > 200) return .invalid;
    for (message) |c| if (c < 0x20) return .invalid;
    const st = status(sys, dir) orelse return .failed;
    if (!st.dirty) return .nothing;
    const r = run_long(sys, dir, &.{ "git", "stash", "push", "--include-untracked", "-m", message }) catch return .failed;
    defer free(sys, r);
    return if (ok(r.term)) .done else .failed;
}

// Apply a stash, and with `drop` remove it once applied. Only onto a clean tree, so undoing an
// apply never costs the person anything: a stash made on another commit can still clash with the
// tree (conflict markers, files it adds), and then the tree goes back to exactly what it was:
// HEAD, minus the untracked files the apply wrote. The stash is kept (git keeps it on a failed pop).
pub fn stash_apply(sys: Sys, dir: []const u8, ref: []const u8, id: []const u8, drop: bool) StashOutcome {
    if (!stash_is(sys, dir, ref, id)) return .invalid;
    const st = status(sys, dir) orelse return .failed;
    if (st.dirty) return .dirty;
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const untracked_before = capture_alloc(sys, dir, a, &.{ "git", "ls-files", "--others", "--exclude-standard", "-z" }) orelse return .failed;
    const r = run_long(sys, dir, &.{ "git", "stash", if (drop) "pop" else "apply", "--index", ref }) catch return .failed;
    defer free(sys, r);
    if (ok(r.term) and !has_unmerged(sys, dir)) return .done;
    const clashed = has_unmerged(sys, dir) or contains_any(r, &.{ "CONFLICT", "conflict" });
    undo_apply(sys, dir, a, untracked_before);
    return if (clashed) .conflict else .failed;
}

// Back to HEAD after a failed apply on a clean tree: tracked files reset, and the untracked
// files that weren't there before removed, one literal path at a time.
fn undo_apply(sys: Sys, dir: []const u8, a: std.mem.Allocator, untracked_before: []const u8) void {
    const reset = run(sys, dir, &.{ "git", "reset", "-q", "--hard", "HEAD" }) catch return;
    free(sys, reset);
    const after = capture_alloc(sys, dir, a, &.{ "git", "ls-files", "--others", "--exclude-standard", "-z" }) orelse return;
    var it = std.mem.splitScalar(u8, after, 0);
    while (it.next()) |p| {
        if (p.len == 0 or nul_list_has(untracked_before, p)) continue;
        const c = run(sys, dir, &.{ "git", "--literal-pathspecs", "clean", "-q", "-f", "--", p }) catch continue;
        free(sys, c);
    }
}

fn nul_list_has(list: []const u8, item: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, 0);
    while (it.next()) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

pub fn stash_drop(sys: Sys, dir: []const u8, ref: []const u8, id: []const u8) StashOutcome {
    if (!stash_is(sys, dir, ref, id)) return .invalid;
    const r = run(sys, dir, &.{ "git", "stash", "drop", "-q", ref }) catch return .failed;
    defer free(sys, r);
    return if (ok(r.term)) .done else .failed;
}

// "stash@{N}" and nothing else, so a stash argument can never be read as an option or a ref.
pub fn valid_stash_ref(ref: []const u8) bool {
    const pre = "stash@{";
    if (!std.mem.startsWith(u8, ref, pre) or ref.len < pre.len + 2 or ref[ref.len - 1] != '}') return false;
    const digits = ref[pre.len .. ref.len - 1];
    if (digits.len > 6) return false;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

// Push the current branch to its upstream; not_found when it has none (the person picks a
// remote in Push then). Never forced.
pub fn push_upstream(sys: Sys, dir: []const u8) remote_url.NetOutcome {
    const st = status(sys, dir) orelse return .failed;
    if (!st.has_upstream) return .not_found;
    const r = run_net(sys, dir, &.{ "git", "push", "-q", "--porcelain" }) catch |err| return net_error(err);
    defer free(sys, r);
    return net_outcome(r);
}

pub const CommitOutcome = enum { done, nothing, no_identity, invalid, old_git, failed };

// Commit just the listed workspace files (one relative path per line) with `message`: new files
// are added first, and nothing else staged rides along. Each path must be a plain relative path
// inside the workspace that git reports as changed.
// Any number of paths: they reach git in a file in the git dir, NUL-ended, never on the command line
// (named for this process, so another Dover on the same repository never takes them).
pub fn commit_paths(sys: Sys, dir: []const u8, paths_text: []const u8, message: []const u8) CommitOutcome {
    const msg = std.mem.trim(u8, message, " \t\r\n");
    if (msg.len == 0 or msg.len > 4096) return .invalid;
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var spec: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, paths_text, '\n');
    while (it.next()) |raw| {
        const p = std.mem.trimEnd(u8, raw, "\r");
        if (p.len == 0) continue;
        if (!changes.plain_path(p)) return .invalid;
        spec.appendSlice(a, p) catch return .failed;
        spec.append(a, 0) catch return .failed;
        count += 1;
    }
    if (count == 0) return .nothing;
    std.debug.assert(spec.items.len > count);
    if (!version_ok(sys)) return .old_git;
    if (has_unmerged(sys, dir)) return .failed;
    const git_dir = std.mem.trim(u8, capture_alloc(sys, dir, a, &.{ "git", "rev-parse", "--absolute-git-dir" }) orelse return .failed, " \r\n");
    const spec_path = std.fmt.allocPrint(a, "{s}/dover-commit-paths-{d}", .{ git_dir, durable.pid() }) catch return .failed;
    std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = spec_path, .data = spec.items }) catch return .failed;
    defer std.Io.Dir.cwd().deleteFile(sys.io, spec_path) catch {};
    const from = std.fmt.allocPrint(a, "--pathspec-from-file={s}", .{spec_path}) catch return .failed;
    // Literal pathspecs: a file named a?.toml never stages a1.toml and ab.toml with it.
    {
        const r = run(sys, dir, &.{ "git", "--literal-pathspecs", "add", "-A", from, "--pathspec-file-nul" }) catch return .failed;
        defer free(sys, r);
        if (!ok(r.term)) return .failed;
    }
    const r = run_noedit(sys, dir, &.{ "git", "--literal-pathspecs", "commit", "-q", "--cleanup=whitespace", "-m", msg, from, "--pathspec-file-nul" }) catch return .failed;
    defer free(sys, r);
    if (ok(r.term)) return .done;
    if (contains_any(r, &.{ "user.name", "user.email", "who you are" })) return .no_identity;
    if (contains_any(r, &.{ "nothing to commit", "no changes added" })) return .nothing;
    return .failed;
}

// The commits that touched one workspace file, newest first, following renames. Per commit six
// NUL-ended fields: full id, unix seconds, author, subject, the file's path in that commit and
// its path in the commit's parent (different at a rename). Paths are workspace-relative even when
// the repository's root is above the workspace. No field can hold a NUL, so nothing a message
// says can shift them.
pub fn file_log(sys: Sys, dir: []const u8, rel: []const u8, buf: []u8) []const u8 {
    if (!changes.plain_path(rel)) return "";
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const raw = capture_alloc(sys, dir, a, &.{ "git", "--literal-pathspecs", "log", "--follow", "-n", "50", "-z", "--name-status", "--format=%x1e%H%x00%ct%x00%an%x00%s", "--", rel }) orelse return "";
    const prefix = show_prefix(sys, dir, a);
    var out: std.Io.Writer = .fixed(buf);
    var pos: usize = 0;
    while (pos < raw.len) {
        if (raw[pos] != 0x1e) {
            pos += 1;
            continue;
        }
        pos += 1;
        var head: [4][]const u8 = undefined;
        var ok_head = true;
        for (&head) |*h| h.* = next_field(raw, &pos) orelse blk: {
            ok_head = false;
            break :blk "";
        };
        if (!ok_head) break;
        if (pos < raw.len and raw[pos] == '\n') pos += 1;
        const status_field = next_field(raw, &pos) orelse break;
        const first = next_field(raw, &pos) orelse break;
        const two = status_field.len > 0 and (status_field[0] == 'R' or status_field[0] == 'C');
        const second = if (two) (next_field(raw, &pos) orelse break) else first;
        // At a rename the first path is the parent's, the second this commit's.
        const now_path = strip_prefix(second, prefix);
        const parent_path = if (two) strip_prefix(first, prefix) else now_path;
        out.print("{s}\x00{s}\x00{s}\x00{s}\x00{s}\x00{s}\x00", .{ head[0], head[1], head[2], head[3], now_path, parent_path }) catch break;
    }
    return out.buffered();
}

// `git status --porcelain -z` with the workspace's prefix taken off every path: entries
// "XY path\0", a rename's original path as its own "path\0" after it.
fn strip_status_prefix(a: std.mem.Allocator, text: []const u8, prefix: []const u8) []const u8 {
    if (prefix.len == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, 0);
    var orig_next = false;
    while (it.next()) |e| {
        if (e.len == 0 and it.index == null) break;
        if (orig_next) {
            out.appendSlice(a, strip_prefix(e, prefix)) catch return text;
            orig_next = false;
        } else if (e.len > 3) {
            out.appendSlice(a, e[0..3]) catch return text;
            out.appendSlice(a, strip_prefix(e[3..], prefix)) catch return text;
            orig_next = e[0] == 'R' or e[0] == 'C' or e[1] == 'R' or e[1] == 'C';
        } else out.appendSlice(a, e) catch return text;
        out.append(a, 0) catch return text;
    }
    return out.items;
}

fn next_field(raw: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= raw.len) return null;
    const end = std.mem.indexOfScalarPos(u8, raw, pos.*, 0) orelse return null;
    const f = raw[pos.*..end];
    pos.* = end + 1;
    return f;
}

// Where the workspace sits inside its repository ("" at the root, "sub/dir/" below it).
fn show_prefix(sys: Sys, dir: []const u8, a: std.mem.Allocator) []const u8 {
    const p = capture_alloc(sys, dir, a, &.{ "git", "rev-parse", "--show-prefix" }) orelse return "";
    return std.mem.trim(u8, p, "\r\n");
}

fn strip_prefix(path: []const u8, prefix: []const u8) []const u8 {
    return if (prefix.len > 0 and std.mem.startsWith(u8, path, prefix)) path[prefix.len..] else path;
}

// A file as it was at commit `rev` (a commit id, optionally followed by "^" for its parent).
// Empty when it didn't exist there. `rel` is workspace-relative, so it reads as "./rel" from
// the workspace even when the repository's root is above it.
pub fn show_at(sys: Sys, dir: []const u8, rev: []const u8, rel: []const u8, buf: []u8) []const u8 {
    if (!valid_rev(rev) or !changes.plain_path(rel)) return "";
    var spec_buf: [512]u8 = undefined;
    const spec = std.fmt.bufPrint(&spec_buf, "{s}:./{s}", .{ rev, rel }) catch return "";
    return capture(sys, dir, &.{ "git", "show", spec }, buf);
}

// A commit id (7 to 40 hex digits), optionally with one trailing "^" for its parent, or "^2" /
// "^3" for a merge's other parents (a stash keeps its index and untracked files there).
pub fn valid_rev(rev: []const u8) bool {
    const id = if (std.mem.endsWith(u8, rev, "^"))
        rev[0 .. rev.len - 1]
    else if (rev.len > 2 and rev[rev.len - 2] == '^' and rev[rev.len - 1] >= '1' and rev[rev.len - 1] <= '3')
        rev[0 .. rev.len - 2]
    else
        rev;
    if (id.len < 7 or id.len > 40) return false;
    for (id) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

// Each remote, one line: "name\x1f<ahead>\x1f<behind>\x1f<fetched>". Ahead and behind compare
// the current branch with the remote's branch of the same name ("-" for both when the remote has
// none); fetched is the unix time FETCH_HEAD was last written for that remote, or the remote's
// newest ref update, "0" when neither says. One git call per remote with a twin branch, at most.
pub fn remote_status(sys: Sys, dir: []const u8, buf: []u8) []const u8 {
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const urls = capture_alloc(sys, dir, a, &.{ "git", "config", "--get-regexp", "^remote\\..*\\.url$" }) orelse "";
    const remote_refs = capture_alloc(sys, dir, a, &.{ "git", "for-each-ref", "--format=%(refname)", "refs/remotes" }) orelse "";
    const git_dir = std.mem.trim(u8, capture_alloc(sys, dir, a, &.{ "git", "rev-parse", "--absolute-git-dir" }) orelse "", " \r\n");
    const st = status(sys, dir);
    const branch = if (st) |*x| (if (x.detached) "" else x.branch()) else "";
    const fetch_head = read_stamped(sys, a, git_dir, "FETCH_HEAD");
    var out: std.Io.Writer = .fixed(buf);
    var it = std.mem.splitScalar(u8, urls, '\n');
    while (it.next()) |line| {
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const key = line[0..sp];
        const url = std.mem.trim(u8, line[sp + 1 ..], " \r");
        if (!std.mem.startsWith(u8, key, "remote.") or !std.mem.endsWith(u8, key, ".url")) continue;
        const name = key["remote.".len .. key.len - ".url".len];
        if (remote_url.name_problem(name) != null) continue;
        var ahead: []const u8 = "-";
        var behind: []const u8 = "-";
        var ref_buf: [refs.NAME_MAX + remote_url.NAME_MAX + 32]u8 = undefined;
        const twin = if (branch.len > 0) std.fmt.bufPrint(&ref_buf, "refs/remotes/{s}/{s}", .{ name, branch }) catch "" else "";
        if (twin.len > 0 and line_list_has(remote_refs, twin)) {
            var range_buf: [2 * refs.NAME_MAX + remote_url.NAME_MAX + 48]u8 = undefined;
            const range = std.fmt.bufPrint(&range_buf, "refs/heads/{s}...{s}", .{ branch, twin }) catch "";
            const counts = capture_alloc(sys, dir, a, &.{ "git", "rev-list", "--left-right", "--count", "--end-of-options", range, "--" }) orelse "";
            var parts = std.mem.tokenizeAny(u8, counts, " \t\r\n");
            if (parts.next()) |x| if (parts.next()) |y| {
                ahead = x;
                behind = y;
            };
        }
        var when: i64 = 0;
        if (fetch_head.mtime > 0 and fetch_head_names(fetch_head.text, url)) when = fetch_head.mtime;
        if (when == 0) {
            var logs_buf: [1024]u8 = undefined;
            const logs = std.fmt.bufPrint(&logs_buf, "logs/refs/remotes/{s}", .{name}) catch "";
            when = newest_mtime(sys, git_dir, logs);
        }
        out.print("{s}\x1f{s}\x1f{s}\x1f{d}\n", .{ name, ahead, behind, when }) catch break;
    }
    return out.buffered();
}

const Stamped = struct { text: []const u8 = "", mtime: i64 = 0 };

fn read_stamped(sys: Sys, a: std.mem.Allocator, git_dir: []const u8, name: []const u8) Stamped {
    if (git_dir.len == 0) return .{};
    var d = std.Io.Dir.cwd().openDir(sys.io, git_dir, .{}) catch return .{};
    defer d.close(sys.io);
    const stat = d.statFile(sys.io, name, .{}) catch return .{};
    const text = d.readFileAlloc(sys.io, name, a, .limited(1 << 20)) catch return .{};
    return .{ .text = text, .mtime = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_s)) };
}

// The newest modification time among the files right under `sub` (a remote's reflogs), 0 for none.
fn newest_mtime(sys: Sys, git_dir: []const u8, sub: []const u8) i64 {
    if (git_dir.len == 0 or sub.len == 0) return 0;
    var root = std.Io.Dir.cwd().openDir(sys.io, git_dir, .{}) catch return 0;
    defer root.close(sys.io);
    var d = root.openDir(sys.io, sub, .{ .iterate = true }) catch return 0;
    defer d.close(sys.io);
    var newest: i64 = 0;
    var it = d.iterate();
    var seen: usize = 0;
    while (it.next(sys.io) catch null) |e| {
        seen += 1;
        if (seen > 256) break;
        if (e.kind != .file) continue;
        const stat = d.statFile(sys.io, e.name, .{}) catch continue;
        newest = @max(newest, @as(i64, @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_s))));
    }
    return newest;
}

// Whether FETCH_HEAD's lines ("<id>\t[not-for-merge]\tbranch 'x' of <url>") came from `url`.
// Git writes the URL with a trailing ".git" or "/" dropped.
fn fetch_head_names(text: []const u8, url: []const u8) bool {
    const want = trim_repo_url(url);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const of = std.mem.lastIndexOf(u8, line, " of ") orelse continue;
        if (std.mem.eql(u8, trim_repo_url(std.mem.trim(u8, line[of + 4 ..], " \r")), want)) return true;
    }
    return false;
}

fn trim_repo_url(u: []const u8) []const u8 {
    var x = std.mem.trimEnd(u8, u, "/");
    if (std.mem.endsWith(u8, x, ".git")) x = x[0 .. x.len - 4];
    return std.mem.trimEnd(u8, x, "/");
}

fn line_list_has(text: []const u8, item: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |x| if (std.mem.eql(u8, std.mem.trim(u8, x, "\r"), item)) return true;
    return false;
}

pub const RANGE_LOG_MAX = 200;

// The commits between local `branch` and `remote_branch` on `remote`, newest first, at most
// RANGE_LOG_MAX. Each record ends in NUL, which no commit message holds, and reads
// "<mark>\x1f<full id>\x1f<unix seconds>\x1f<author>\x1f<subject>": mark '<' for a commit only the
// remote branch has, '>' for one only the local branch has. With `remote_branch` empty (the
// branch isn't on the remote yet) it lists the local commits no branch of `remote` has.
pub fn range_log(sys: Sys, dir: []const u8, remote: []const u8, branch: []const u8, remote_branch: []const u8, buf: []u8) []const u8 {
    if (remote_url.name_problem(remote) != null or refs.name_problem(branch) != null) return "";
    if (remote_branch.len > 0 and refs.name_problem(remote_branch) != null) return "";
    var local_buf: [refs.NAME_MAX + 16]u8 = undefined;
    const local = std.fmt.bufPrint(&local_buf, "refs/heads/{s}", .{branch}) catch return "";
    const n = std.fmt.comptimePrint("{d}", .{RANGE_LOG_MAX});
    const format = "--format=%m%x1f%H%x1f%ct%x1f%an%x1f%s";
    if (remote_branch.len == 0) {
        var glob_buf: [remote_url.NAME_MAX + 16]u8 = undefined;
        const glob = std.fmt.bufPrint(&glob_buf, "--remotes={s}", .{remote}) catch return "";
        return capture(sys, dir, &.{ "git", "log", "-z", "-n", n, format, "--not", glob, "--not", "--end-of-options", local, "--" }, buf);
    }
    var range_buf: [2 * refs.NAME_MAX + remote_url.NAME_MAX + 32]u8 = undefined;
    const range = std.fmt.bufPrint(&range_buf, "refs/remotes/{s}/{s}...{s}", .{ remote, remote_branch, local }) catch return "";
    return capture(sys, dir, &.{ "git", "log", "-z", "-n", n, "--left-right", format, "--end-of-options", range, "--" }, buf);
}

// Same-field clashes a semantic merge could not settle, as tab-separated
// lines (relative path, entity scope, key, our value, their value) for a person to
// read. Bounded; extra clashes past the buffer are dropped (the count still counts).
pub const ConflictReport = struct {
    buf: [8 << 10]u8 = undefined,
    len: usize = 0,
    files: u16 = 0,

    pub fn text(self: *const ConflictReport) []const u8 {
        return self.buf[0..self.len];
    }
    fn line(self: *ConflictReport, rel: []const u8, scope: []const u8, key: []const u8, ours: []const u8, theirs: []const u8) void {
        var tmp: [1024]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{s}\t{s}\t{s}\t{s}\t{s}\n", .{ rel, scope, key, ours, theirs }) catch return;
        if (self.len + s.len > self.buf.len) return;
        @memcpy(self.buf[self.len..][0..s.len], s);
        self.len += s.len;
    }
};

// Like sync(), but a conflicting rebase is not aborted at once: each conflicted TOML file is
// merged field by field from git's :1:/:2:/:3: stages (merge.zig). Files whose edits don't
// overlap are resolved and the rebase continues; a same-field clash aborts (restoring the
// tree) and lands in `report`. The tree is never left mid-rebase.
// `resolutions_text` carries a person's earlier keep-mine/keep-theirs picks (one
// `scope\tkey\tmine|theirs` line each), empty on the first pass.
pub fn sync_resolving(sys: Sys, dir: []const u8, report: *ConflictReport, resolutions_text: []const u8) Outcome {
    report.len = 0;
    report.files = 0;
    var res_arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer res_arena.deinit();
    const resolutions = parse_resolutions(res_arena.allocator(), resolutions_text);
    if (has_unmerged(sys, dir)) return .conflict;
    {
        const add = run(sys, dir, &.{ "git", "add", "-A" }) catch |e| {
            start_failed("add", e);
            return .failed;
        };
        defer free(sys, add);
        if (!ok(add.term)) {
            step_failed("add", add);
            return .failed;
        }
    }
    const st = status(sys, dir) orelse {
        step_failed_plain("status");
        return .failed;
    };
    var committed = false;
    if (st.dirty) {
        const c = run(sys, dir, &.{ "git", "commit", "-q", "-m", "dover sync" }) catch |e| {
            start_failed("commit", e);
            return .failed;
        };
        defer free(sys, c);
        if (!ok(c.term)) {
            if (contains_any(c, &.{ "user.name", "user.email", "who you are" })) return .no_identity;
            step_failed("commit", c);
            return .failed;
        }
        committed = true;
    }
    if (!has_remote(sys, dir)) return if (committed) .committed else .clean;
    if (st.has_upstream) {
        const p = run_net(sys, dir, &.{ "git", "pull", "--rebase", "-q" }) catch |e| {
            start_failed("pull", e);
            return .failed;
        };
        const failed = !ok(p.term);
        const is_auth = contains_any(p, &.{ "Authentication", "could not read Username", "Permission denied", "access denied" });
        const is_conflict = contains_any(p, &.{ "CONFLICT", "could not apply", "Merge conflict" });
        free(sys, p);
        if (failed) {
            if (is_auth) {
                abort_rebase(sys, dir);
                return .auth;
            }
            if (!is_conflict or !resolve_rebase(sys, dir, report, resolutions)) {
                abort_rebase(sys, dir);
                return .conflict;
            }
        }
    }
    const push_argv: []const []const u8 = if (st.has_upstream)
        &.{ "git", "push", "-q" }
    else
        &.{ "git", "push", "-q", "-u", "origin", "HEAD" };
    const push = run_net(sys, dir, push_argv) catch |e| {
        start_failed("push", e);
        return .failed;
    };
    defer free(sys, push);
    if (!ok(push.term)) {
        if (contains_any(push, &.{ "Authentication", "could not read Username", "Permission denied", "access denied" })) return .auth;
        step_failed("push", push);
        return .failed;
    }
    return .synced;
}

// Drive the paused rebase to completion, merging each round's conflicted TOML files.
// Returns false (leaving the rebase for the caller to abort) on any clash a merge
// cannot settle, a non-TOML conflict, or if it fails to converge.
fn resolve_rebase(sys: Sys, dir: []const u8, report: *ConflictReport, resolutions: []const merge.Resolution) bool {
    var pbuf: [64 << 10]u8 = undefined;
    var round: u8 = 0;
    while (round < 100) : (round += 1) {
        if (!rebase_in_progress(sys, dir)) return true;
        const paths = conflicted_paths(sys, dir, &pbuf);
        if (std.mem.trim(u8, paths, " \r\n").len == 0) {
            continue_rebase(sys, dir);
            continue;
        }
        var genuine = false;
        var it = std.mem.splitScalar(u8, paths, '\n');
        while (it.next()) |raw| {
            const rel = std.mem.trim(u8, raw, " \r");
            if (rel.len == 0) continue;
            if (!std.mem.endsWith(u8, rel, ".toml")) {
                report.line(rel, "", "(unmergeable)", "", "");
                report.files += 1;
                genuine = true;
                continue;
            }
            if (!merge_one(sys, dir, rel, report, resolutions)) genuine = true;
        }
        if (genuine) return false;
        continue_rebase(sys, dir);
    }
    return false;
}

// Merge a single conflicted TOML file. On success it writes the merged text and
// stages it (true); on a clash it records each conflicting field (false).
fn merge_one(sys: Sys, dir: []const u8, rel: []const u8, report: *ConflictReport, resolutions: []const merge.Resolution) bool {
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Rebase inverts the stages: :2: is the branch we replay onto (the incoming
    // side), :3: is our own commit being reapplied. Feed them as ours/theirs so the
    // report's "mine" is the local edit.
    const base = show_stage(sys, dir, 1, rel, a);
    const ours = show_stage(sys, dir, 3, rel, a);
    const theirs = show_stage(sys, dir, 2, rel, a);
    const res = merge.merge(a, base, ours, theirs, resolutions) catch {
        report.line(rel, "", "(unmergeable)", "", "");
        report.files += 1;
        return false;
    };
    switch (res) {
        .merged => |text| {
            var path_buf: [1024]u8 = undefined;
            const full = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, rel }) catch return false;
            std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = full, .data = text }) catch return false;
            const added = run(sys, dir, &.{ "git", "add", rel }) catch return false;
            defer free(sys, added);
            return ok(added.term);
        },
        .conflicts => |cs| {
            for (cs) |c| report.line(rel, c.scope, c.key, fmt_val(a, c.ours), fmt_val(a, c.theirs));
            report.files += 1;
            return false;
        },
    }
}

fn fmt_val(a: std.mem.Allocator, v: ?ast.Value) []const u8 {
    const val = v orelse return "(absent)";
    return switch (val) {
        .string => |s| s,
        .int => |n| std.fmt.allocPrint(a, "{d}", .{n}) catch "?",
        .boolean => |b| if (b) "true" else "false",
    };
}

// `scope\tkey\tmine|theirs` lines into resolutions (strings duped into `a`). A line
// that doesn't parse is skipped, so a malformed pick stays unresolved.
fn parse_resolutions(a: std.mem.Allocator, text: []const u8) []const merge.Resolution {
    var out: std.ArrayList(merge.Resolution) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var f = std.mem.splitScalar(u8, line, '\t');
        const scope = f.next() orelse continue;
        const key = f.next() orelse continue;
        const choice_s = f.next() orelse continue;
        const choice: merge.Choice = if (std.mem.eql(u8, choice_s, "theirs")) .theirs else .mine;
        out.append(a, .{
            .scope = a.dupe(u8, scope) catch continue,
            .key = a.dupe(u8, key) catch continue,
            .choice = choice,
        }) catch continue;
    }
    return out.toOwnedSlice(a) catch &.{};
}

fn show_stage(sys: Sys, dir: []const u8, stage: u8, rel: []const u8, a: std.mem.Allocator) []const u8 {
    var spec_buf: [1088]u8 = undefined;
    const spec = std.fmt.bufPrint(&spec_buf, ":{d}:{s}", .{ stage, rel }) catch return "";
    const res = run(sys, dir, &.{ "git", "show", spec }) catch return "";
    defer free(sys, res);
    if (!ok(res.term)) return ""; // a missing stage (add/add has no base) reads as empty
    return a.dupe(u8, res.stdout) catch "";
}

fn conflicted_paths(sys: Sys, dir: []const u8, buf: []u8) []const u8 {
    return capture(sys, dir, &.{ "git", "diff", "--name-only", "--diff-filter=U" }, buf);
}

fn rebase_in_progress(sys: Sys, dir: []const u8) bool {
    for ([_][]const u8{ ".git/rebase-merge", ".git/rebase-apply" }) |sub| {
        var buf: [1024]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, sub }) catch continue;
        var d = std.Io.Dir.cwd().openDir(sys.io, p, .{}) catch continue;
        d.close(sys.io);
        return true;
    }
    return false;
}

fn abort_rebase(sys: Sys, dir: []const u8) void {
    const a = run(sys, dir, &.{ "git", "rebase", "--abort" }) catch return;
    free(sys, a);
}

fn continue_rebase(sys: Sys, dir: []const u8) void {
    const r = run_noedit(sys, dir, &.{ "git", "rebase", "--continue" }) catch return;
    free(sys, r);
}

pub const CloneOutcome = enum { ok, auth, not_found, not_workspace, failed };

// The cheap pre-download check: a blobless single-commit probe clone (KBs even for
// a huge repo; servers without filter support silently fall back to a full probe)
// materializes only workspace.toml. A wrong URL never costs the whole repo, and the
// workspace id lands in `id_out` so a duplicate can be refused before anything big
// happens. The probe directory is always removed again.
pub fn probe_workspace(sys: Sys, parent: []const u8, url: []const u8, dest: []const u8, id_out: []u8, id_len: *usize) CloneOutcome {
    id_len.* = 0;
    var probe_buf: [128]u8 = undefined;
    const probe_dir = std.fmt.bufPrint(&probe_buf, "{s}.probe", .{dest}) catch return .failed;
    defer delete_in(sys, parent, probe_dir);

    {
        const res = run_net(sys, parent, &.{ "git", "clone", "-q", "--filter=blob:none", "--no-checkout", "--depth", "1", "--single-branch", url, probe_dir }) catch |e| {
            start_failed("clone", e);
            return .failed;
        };
        defer free(sys, res);
        if (!ok(res.term)) return classify_remote(res);
    }
    var full: [640]u8 = undefined;
    const probe_path = std.fmt.bufPrint(&full, "{s}/{s}", .{ parent, probe_dir }) catch return .failed;
    // Materialize just the marker file (one lazy-fetched blob on filter-capable
    // servers). A missing pathspec = reachable repo, but not a Dover workspace.
    const co = run_net(sys, probe_path, &.{ "git", "checkout", "HEAD", "--", "workspace.toml" }) catch return .failed;
    defer free(sys, co);
    if (!ok(co.term)) return .not_workspace;
    const id = read_workspace_id(sys, probe_path, id_out) orelse return .not_workspace;
    id_len.* = id.len;
    return .ok;
}

// The real download. Runs after a successful probe, so failures here are network
// blips, not validation.
pub fn clone(sys: Sys, parent: []const u8, url: []const u8, dest: []const u8) CloneOutcome {
    const res = run_net(sys, parent, &.{ "git", "clone", "-q", url, dest }) catch |e| {
        start_failed("clone", e);
        return .failed;
    };
    defer free(sys, res);
    if (ok(res.term)) return .ok;
    return classify_remote(res);
}

fn classify_remote(res: std.process.RunResult) CloneOutcome {
    if (contains_any(res, &.{ "Authentication", "could not read Username", "Permission denied", "access denied" })) return .auth;
    if (contains_any(res, &.{ "not found", "does not exist", "Could not resolve", "not read from remote" })) return .not_found;
    step_failed("clone", res);
    return .failed;
}

// A sync or clone that ends in "Details are in the log" says why here: the step, how git
// ended, and which of git's own messages it printed, with the host it names. Nothing else of
// its output, which can hold a remote's messages or a hook's.
fn step_failed(step: []const u8, res: std.process.RunResult) void {
    var buf: [log_safe.LINE_MAX]u8 = undefined;
    const why = log_safe.tool_error_line(&buf, res.stderr);
    switch (res.term) {
        .exited => |code| std.log.err("git {s} failed with exit code {d}{s}{s}", .{ step, code, if (why.len > 0) ": " else "", why }),
        else => std.log.err("git {s} was stopped ({t}){s}{s}", .{ step, res.term, if (why.len > 0) ": " else "", why }),
    }
}

fn step_failed_plain(step: []const u8) void {
    std.log.err("git {s} failed", .{step});
}

fn start_failed(step: []const u8, err: anyerror) void {
    std.log.err("git {s} didn't run: {s}", .{ step, @errorName(err) });
}

fn delete_in(sys: Sys, parent: []const u8, name: []const u8) void {
    var buf: [700]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ parent, name }) catch return;
    std.Io.Dir.cwd().deleteTree(sys.io, p) catch {};
}

// The id from <dir>/workspace.toml, into `out`. Null when absent or malformed.
pub fn read_workspace_id(sys: Sys, dir: []const u8, out: []u8) ?[]const u8 {
    const layout = @import("../../store/layout.zig");
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = std.fs.path.join(a, &.{ dir, layout.workspace_file }) catch return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, p, a, .limited(1 << 16)) catch return null;
    const doc = reader.parse(a, bytes) catch return null;
    const id = doc.root.get_string("id") orelse return null;
    if (id.len == 0 or id.len > out.len) return null;
    @memcpy(out[0..id.len], id);
    return out[0..id.len];
}

// Recent commits as tab-separated lines (hash, relative age, subject), newest
// first, copied into `buf`. Best-effort: any failure reads as "no history".
pub fn log_text(sys: Sys, dir: []const u8, buf: []u8) []const u8 {
    return capture(sys, dir, &.{ "git", "log", "-n", "30", "--pretty=format:%h\t%ar\t%s" }, buf);
}

// The patch a single commit introduced (`--format=` drops the commit header, so the
// output is only the unified diff). Empty on failure or an unknown hash.
pub fn commit_diff(sys: Sys, dir: []const u8, hash: []const u8, buf: []u8) []const u8 {
    return capture(sys, dir, &.{ "git", "show", "--no-color", "--format=", hash }, buf);
}

// The working tree's uncommitted changes vs HEAD, as a unified diff. Empty = clean.
pub fn working_diff(sys: Sys, dir: []const u8, buf: []u8) []const u8 {
    return capture(sys, dir, &.{ "git", "diff", "HEAD", "--no-color" }, buf);
}

// The display name (`name` field) of the entity at a workspace-relative path,
// preferring the working copy and falling back to HEAD for a just-deleted file or one that
// doesn't parse. Empty when neither parses. A generic lookup; the addon frames it into its UI.
pub fn entity_name(sys: Sys, dir: []const u8, rel: []const u8, buf: []u8) []const u8 {
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const work = work_blob(sys, dir, rel, a);
    const doc = (if (work.len > 0) reader.parse(a, work) catch null else null) orelse
        reader.parse(a, head_blob(sys, dir, rel, a)) catch return "";
    const name = doc.root.get_string("name") orelse return "";
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return buf[0..n];
}

// Files as HEAD has them, through one `git cat-file --batch` started at the first ask: a line in,
// that object out, in step, so neither pipe fills. Each wait for git's answer has the local
// command timeout, so a git that hangs costs one listing its names, not every later one.
const HeadBlobs = struct {
    sys: Sys,
    dir: []const u8,
    threaded: ?std.Io.Threaded = null,
    child: ?std.process.Child = null,
    failed: bool = false,
    wait: std.Io.Timeout = TIMEOUT,
    argv: []const []const u8 = &.{ "git", "cat-file", "--batch" },
    wbuf: [1100]u8 = undefined,
    w: std.Io.File.Writer = undefined,
    mr: std.Io.File.MultiReader = undefined,
    mr_buf: std.Io.File.MultiReader.Buffer(1) = undefined,

    fn start(self: *HeadBlobs) bool {
        std.debug.assert(self.child == null and !self.failed);
        self.threaded = .init(self.sys.gpa, .{ .environ = self.sys.env });
        const io = self.threaded.?.io();
        // The arguments are copied before spawn returns, so a buffer of this call's will do.
        var argv_buf: [ARGV_MAX][]const u8 = undefined;
        self.child = std.process.spawn(io, .{
            .argv = spawn_argv(&argv_buf, self.argv),
            // spawn's own default gives a console child a window on Windows: a terminal
            // would flash up each time the reader starts.
            .create_no_window = true,
            .cwd = .{ .path = self.dir },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch {
            self.failed = true;
            return false;
        };
        self.w = self.child.?.stdin.?.writerStreaming(io, &self.wbuf);
        self.mr.init(self.sys.gpa, io, self.mr_buf.toStreams(), &.{self.child.?.stdout.?});
        return true;
    }

    fn get(self: *HeadBlobs, rel: []const u8, a: std.mem.Allocator) []const u8 {
        if (self.failed or std.mem.indexOfAny(u8, rel, "\n\r") != null) return "";
        if (self.child == null and !self.start()) return "";
        const blob = self.ask(rel, a) catch {
            self.failed = true; // out of step with git: ask nothing more
            return "";
        };
        std.debug.assert(blob.len <= BLOB_MAX);
        return blob;
    }

    // "<oid> blob <size>" then the bytes and a newline, or "<spec> missing".
    fn ask(self: *HeadBlobs, rel: []const u8, a: std.mem.Allocator) ![]const u8 {
        try self.w.interface.print("HEAD:./{s}\n", .{rel});
        try self.w.interface.flush();
        const r = self.mr.reader(0);
        const nl = while (true) {
            if (std.mem.indexOfScalar(u8, r.buffered(), '\n')) |i| break i;
            try self.mr.fill(256, self.wait);
        };
        const line = r.buffered()[0..nl];
        const missing = std.mem.endsWith(u8, line, " missing") or std.mem.endsWith(u8, line, " ambiguous");
        const size = if (missing) 0 else blk: {
            const sp = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return error.Unexpected;
            break :blk try std.fmt.parseInt(usize, line[sp + 1 ..], 10);
        };
        r.toss(nl + 1);
        if (missing) return "";
        if (size > BLOB_MAX) {
            var left = size + 1;
            while (left > 0) {
                if (r.bufferedLen() == 0) try self.mr.fill(1, self.wait);
                const n = @min(left, r.bufferedLen());
                r.toss(n);
                left -= n;
            }
            return "";
        }
        while (r.bufferedLen() < size + 1) try self.mr.fill(size + 1 - r.bufferedLen(), self.wait);
        defer r.toss(size + 1);
        return try a.dupe(u8, r.buffered()[0..size]);
    }

    fn close(self: *HeadBlobs) void {
        if (self.child) |*c| {
            self.mr.deinit();
            c.kill(self.threaded.?.io());
        }
        if (self.threaded) |*t| t.deinit();
        self.child = null;
        self.threaded = null;
    }
};

const BLOB_MAX = 1 << 16;

fn head_blob(sys: Sys, dir: []const u8, rel: []const u8, a: std.mem.Allocator) []const u8 {
    var sbuf: [1088]u8 = undefined;
    const spec = std.fmt.bufPrint(&sbuf, "HEAD:./{s}", .{rel}) catch return "";
    const res = run(sys, dir, &.{ "git", "show", spec }) catch return "";
    defer free(sys, res);
    if (!ok(res.term)) return "";
    return a.dupe(u8, res.stdout) catch "";
}

fn work_blob(sys: Sys, dir: []const u8, rel: []const u8, a: std.mem.Allocator) []const u8 {
    var pbuf: [1024]u8 = undefined;
    const full = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, rel }) catch return "";
    return std.Io.Dir.cwd().readFileAlloc(sys.io, full, a, .limited(1 << 16)) catch "";
}

// Run a read-only git command and copy its stdout into `buf` (truncated to fit).
fn capture(sys: Sys, dir: []const u8, argv: []const []const u8, buf: []u8) []const u8 {
    const res = run(sys, dir, argv) catch return "";
    defer free(sys, res);
    if (!ok(res.term)) return "";
    const n = @min(res.stdout.len, buf.len);
    @memcpy(buf[0..n], res.stdout[0..n]);
    return buf[0..n];
}

fn contains_any(res: std.process.RunResult, needles: []const []const u8) bool {
    for (needles) |n| {
        if (std.mem.indexOf(u8, res.stderr, n) != null) return true;
        if (std.mem.indexOf(u8, res.stdout, n) != null) return true;
    }
    return false;
}

// Whether the repo `dir` is in has a remote. Only a `git remote` that ran and listed nothing
// says no: when git can't answer (no binary, a repo it refuses as owned by someone else, in a
// CI container) a `.git` at `dir` or above counts as a remote, so gating fails closed.
pub fn has_remote(sys: Sys, dir: []const u8) bool {
    const r = run(sys, dir, &.{ "git", "remote" }) catch return in_repo(sys, dir, REPO_DEPTH_MAX);
    defer free(sys, r);
    if (!ok(r.term)) return in_repo(sys, dir, REPO_DEPTH_MAX);
    return std.mem.trim(u8, r.stdout, " \r\n").len > 0;
}

const REPO_DEPTH_MAX = 128;

// For a workspace Dover treats as local: whether a repo holding it may have brought requests
// from elsewhere. Any repo above it counts, except one whose top is exactly `home`: a dotfiles
// repo there holds the whole account and says nothing about the workspace. When git answers,
// the repo counts only if it has a remote; when it can't, its .git alone counts.
pub fn shared_repo(sys: Sys, dir: []const u8, home: []const u8) bool {
    var top_buf: [std.fs.max_path_bytes]u8 = undefined;
    var git_answered = false;
    const top = repo_top(sys, dir, &top_buf, &git_answered) orelse return false;
    std.debug.assert(top.len > 0);
    if (same_dir(sys, top, home)) return false;
    return if (git_answered) from_outside(sys, top) else true;
}

// Whether the repo at `dir` took commits from elsewhere: it has a remote, or it fetched once
// (FETCH_HEAD: a `git pull <url>` with no named remote, or a remote since removed).
// Known limit: patches and bundles applied by hand leave no trace and aren't caught.
pub fn from_outside(sys: Sys, dir: []const u8) bool {
    if (has_remote(sys, dir)) return true;
    return fetched(sys, dir);
}

fn fetched(sys: Sys, dir: []const u8) bool {
    // --git-path finds it in a worktree too; when git can't answer, a .git dir's own copy.
    const r = run(sys, dir, &.{ "git", "rev-parse", "--git-path", "FETCH_HEAD" }) catch return in_repo(sys, dir, REPO_DEPTH_MAX);
    defer free(sys, r);
    if (!ok(r.term)) return in_repo(sys, dir, REPO_DEPTH_MAX);
    const rel = std.mem.trim(u8, r.stdout, " \r\n");
    if (rel.len == 0) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (std.fs.path.isAbsolute(rel)) rel else std.fmt.bufPrint(&buf, "{s}{c}{s}", .{ dir, std.fs.path.sep, rel }) catch return true;
    std.debug.assert(path.len > 0);
    _ = std.Io.Dir.cwd().statFile(sys.io, path, .{ .follow_symlinks = true }) catch return false;
    return true;
}

// The repo's top folder: git's answer, or, when git can't give one, the nearest folder above
// `dir` holding a .git. Null when there is none.
fn repo_top(sys: Sys, dir: []const u8, buf: *[std.fs.max_path_bytes]u8, git_answered: *bool) ?[]const u8 {
    if (run(sys, dir, &.{ "git", "rev-parse", "--show-toplevel" })) |r| {
        defer free(sys, r);
        const top = std.mem.trim(u8, r.stdout, " \r\n");
        if (ok(r.term) and top.len > 0 and top.len <= buf.len) {
            git_answered.* = true;
            @memcpy(buf[0..top.len], top);
            return buf[0..top.len];
        }
    } else |_| {}
    git_answered.* = false;
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(sys.io, dir, &abs_buf) catch return null;
    var at: ?[]const u8 = abs_buf[0..n];
    var depth: u32 = 0;
    while (at) |d| : (depth += 1) {
        std.debug.assert(depth < REPO_DEPTH_MAX); // a path has fewer folders than this
        var probe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const probe = std.fmt.bufPrint(&probe_buf, "{s}{c}.git", .{ d, std.fs.path.sep }) catch return null;
        if (std.Io.Dir.cwd().statFile(sys.io, probe, .{ .follow_symlinks = true })) |_| {
            @memcpy(buf[0..d.len], d);
            return buf[0..d.len];
        } else |_| {}
        at = std.fs.path.dirname(d);
    }
    return null;
}

// Whether two paths name the same folder (both resolved, so a symlinked home still matches).
fn same_dir(sys: Sys, a: []const u8, b: []const u8) bool {
    if (b.len == 0) return false;
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const an = std.Io.Dir.cwd().realPathFile(sys.io, a, &ab) catch return std.mem.eql(u8, a, b);
    const bn = std.Io.Dir.cwd().realPathFile(sys.io, b, &bb) catch return std.mem.eql(u8, a, b);
    return std.mem.eql(u8, ab[0..an], bb[0..bn]);
}

// Whether `dir` or one of the `levels - 1` folders above it holds a `.git` (a directory, or a
// worktree's file).
pub fn in_repo(sys: Sys, dir: []const u8, levels: u32) bool {
    std.debug.assert(levels > 0);
    // Absolute, so the walk up reaches the folders above a relative path ("./api").
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(sys.io, dir, &abs_buf) catch return levels >= REPO_DEPTH_MAX;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var at: ?[]const u8 = abs_buf[0..n];
    var depth: u32 = 0;
    while (at) |d| : (depth += 1) {
        if (depth >= levels) return levels >= REPO_DEPTH_MAX; // deeper than any real tree: assume the worst
        if (d.len == 0) return false;
        const probe = std.fmt.bufPrint(&buf, "{s}{c}.git", .{ d, std.fs.path.sep }) catch return true;
        if (std.Io.Dir.cwd().statFile(sys.io, probe, .{ .follow_symlinks = true })) |_| return true else |_| {}
        at = std.fs.path.dirname(d);
    }
    std.debug.assert(depth > 0);
    return false;
}

// Network commands additionally get GIT_TERMINAL_PROMPT=0: a child on pipes has no
// terminal, so a credential prompt would hang until the timeout instead of failing
// fast. Credential helpers and askpass programs still work.
fn run_net(sys: Sys, dir: []const u8, argv: []const []const u8) !std.process.RunResult {
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    var env_map = try sys.env.createMap(arena_state.allocator());
    try env_map.put("GIT_TERMINAL_PROMPT", "0");
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    var argv_buf: [ARGV_MAX][]const u8 = undefined;
    return std.process.run(sys.gpa, threaded.io(), .{
        .argv = spawn_argv(&argv_buf, argv),
        .cwd = .{ .path = dir },
        .environ_map = &env_map,
        .timeout = TIMEOUT_NET,
        .stdout_limit = OUT_LIMIT,
        .stderr_limit = OUT_LIMIT,
    });
}

// A local git command that must never open an editor: `rebase --continue` would
// otherwise block on the commit-message editor with no terminal attached.
fn run_noedit(sys: Sys, dir: []const u8, argv: []const []const u8) !std.process.RunResult {
    var arena_state = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena_state.deinit();
    var env_map = try sys.env.createMap(arena_state.allocator());
    try env_map.put("GIT_EDITOR", "true");
    try env_map.put("GIT_SEQUENCE_EDITOR", "true");
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    var argv_buf: [ARGV_MAX][]const u8 = undefined;
    return std.process.run(sys.gpa, threaded.io(), .{
        .argv = spawn_argv(&argv_buf, argv),
        .cwd = .{ .path = dir },
        .environ_map = &env_map,
        .timeout = TIMEOUT,
        .stdout_limit = OUT_LIMIT,
        .stderr_limit = OUT_LIMIT,
    });
}

// A local command that may take long (a checkout of a big tree, a post-checkout hook): the
// network timeout, never a hang.
fn run_long(sys: Sys, dir: []const u8, argv: []const []const u8) !std.process.RunResult {
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    var argv_buf: [ARGV_MAX][]const u8 = undefined;
    return std.process.run(sys.gpa, threaded.io(), .{
        .argv = spawn_argv(&argv_buf, argv),
        .cwd = .{ .path = dir },
        .timeout = TIMEOUT_NET,
        .stdout_limit = OUT_LIMIT,
        .stderr_limit = OUT_LIMIT,
    });
}

// A read-only command whose output may be large (every ref), into `a`. Null on any failure.
fn capture_alloc(sys: Sys, dir: []const u8, a: std.mem.Allocator, argv: []const []const u8) ?[]const u8 {
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    var argv_buf: [ARGV_MAX][]const u8 = undefined;
    const res = std.process.run(sys.gpa, threaded.io(), .{
        .argv = spawn_argv(&argv_buf, argv),
        .cwd = .{ .path = dir },
        .timeout = TIMEOUT,
        .stdout_limit = .limited(BIG_OUT_LIMIT),
        .stderr_limit = OUT_LIMIT,
    }) catch return null;
    defer free(sys, res);
    if (!ok(res.term)) return null;
    return a.dupe(u8, res.stdout) catch null;
}

const BIG_OUT_LIMIT = 8 << 20;

// Git for Windows stops at 260 characters unless core.longpaths is on, and a workspace's
// folders and request names can run past that. Every git Dover starts there gets the setting
// for that one command: the person's own repository and global config are left as they are.
const ARGV_MAX = 48;
const LONGPATHS = [_][]const u8{ "-c", "core.longpaths=true" };

fn spawn_argv(buf: *[ARGV_MAX][]const u8, argv: []const []const u8) []const []const u8 {
    return argv_for(@import("builtin").os.tag == .windows, buf, argv);
}

fn argv_for(
    windows: bool,
    buf: *[ARGV_MAX][]const u8,
    argv: []const []const u8,
) []const []const u8 {
    std.debug.assert(argv.len > 0);
    if (!windows or !std.mem.eql(u8, argv[0], "git")) return argv;
    std.debug.assert(argv.len + LONGPATHS.len <= ARGV_MAX);
    buf[0] = argv[0];
    @memcpy(buf[1..][0..LONGPATHS.len], &LONGPATHS);
    @memcpy(buf[1 + LONGPATHS.len ..][0 .. argv.len - 1], argv[1..]);
    return buf[0 .. argv.len + LONGPATHS.len];
}

test "on windows every git command carries long paths for itself, and nothing else changes" {
    var buf: [ARGV_MAX][]const u8 = undefined;
    const argv = [_][]const u8{ "git", "remote", "add", "--", "origin", "C:\\repos\\a b" };
    const got = argv_for(true, &buf, &argv);
    try testing.expectEqual(argv.len + 2, got.len);
    try testing.expectEqualStrings("git", got[0]);
    try testing.expectEqualStrings("-c", got[1]);
    try testing.expectEqualStrings("core.longpaths=true", got[2]);
    for (argv[1..], got[3..]) |want, have| try testing.expectEqualStrings(want, have);
    try testing.expectEqual(@as(usize, argv.len), argv_for(false, &buf, &argv).len);
    const other = [_][]const u8{ "sleep", "30" };
    try testing.expectEqual(@as(usize, 2), argv_for(true, &buf, &other).len);
    try testing.expectEqualStrings("git", argv_for(true, &buf, &.{"git"})[0]);
    try testing.expectEqual(@as(usize, 3), argv_for(true, &buf, &.{"git"}).len);
}

fn run(sys: Sys, dir: []const u8, argv: []const []const u8) !std.process.RunResult {
    // Not sys.io: the app's blocking Io (Threaded.global_single_threaded) carries a
    // failing allocator, and spawn marshals argv/env through it (OutOfMemory), plus
    // an empty environ that would exec git without HOME or PATH. A private instance
    // with the real gpa + environ scopes both fixes to the spawn.
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    var argv_buf: [ARGV_MAX][]const u8 = undefined;
    return std.process.run(sys.gpa, threaded.io(), .{
        .argv = spawn_argv(&argv_buf, argv),
        .cwd = .{ .path = dir },
        .timeout = TIMEOUT,
        .stdout_limit = OUT_LIMIT,
        .stderr_limit = OUT_LIMIT,
    });
}

fn free(sys: Sys, res: std.process.RunResult) void {
    sys.gpa.free(res.stdout);
    sys.gpa.free(res.stderr);
}

fn ok(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

const testing = std.testing;
const test_dir = @import("../../store/test_dir.zig");

test "detect: a plain directory is local, a git repo is git" {
    const sys: Sys = .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-detect", &dirbuf);
    try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};

    try testing.expectEqual(Method.local, detect(sys, dir));

    // Skip the repo half only when git is truly absent; any other spawn failure is
    // a real regression (a broken spawn made detect() return .local above, which
    // this half would otherwise silently rubber-stamp).
    const init = run(sys, dir, &.{ "git", "init", "-q" }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    const inited = ok(init.term);
    free(sys, init);
    try testing.expect(inited);
    try testing.expectEqual(Method.git, detect(sys, dir));

    // Two folders down is still Dover's own repo; three is one it only happens to sit in.
    var deep: [96]u8 = undefined;
    const three = try std.fmt.bufPrint(&deep, "{s}/a/b/c", .{dir});
    try std.Io.Dir.cwd().createDirPath(sys.io, three);
    try testing.expectEqual(Method.local, detect(sys, three));
    try testing.expectEqual(Method.git, detect(sys, std.fs.path.dirname(three).?));
}

test "init + sync round trips through a bare remote" {
    const sys: Sys = .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-sync", &dirbuf);
    try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    var barebuf: [80]u8 = undefined;
    const bare = std.fmt.bufPrint(&barebuf, "{s}-bare", .{dir}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(sys.io, bare) catch {};

    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return, // no git on this machine
        else => return err,
    };
    try testing.expectEqual(Method.git, detect(sys, dir));
    // A repo-local identity so the test never depends on (or touches) the
    // machine's global git config.
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "Dover Test", "test@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        defer free(sys, c);
        try testing.expect(ok(c.term));
    }

    var filebuf: [96]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&filebuf, "{s}/a.toml", .{dir}), .data = "id = \"a\"\n" });

    // No remote yet: the checkpoint commit is the whole sync.
    try testing.expectEqual(Outcome.committed, sync(sys, dir));

    // Wire a bare remote (relative to the workspace, both live under the tmp root).
    {
        const b = try run(sys, ".", &.{ "git", "init", "-q", "--bare", bare });
        defer free(sys, b);
        try testing.expect(ok(b.term));
    }
    {
        var urlbuf: [96]u8 = undefined;
        const url = std.fmt.bufPrint(&urlbuf, "../{s}", .{std.fs.path.basename(bare)}) catch unreachable;
        const r = try run(sys, dir, &.{ "git", "remote", "add", "origin", url });
        defer free(sys, r);
        try testing.expect(ok(r.term));
    }

    try testing.expectEqual(Outcome.synced, sync(sys, dir)); // first push (-u origin HEAD)
    try testing.expectEqual(Outcome.clean, sync(sys, dir)); // nothing new

    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&filebuf, "{s}/b.toml", .{dir}), .data = "id = \"b\"\n" });
    try testing.expectEqual(Outcome.synced, sync(sys, dir));

    // The remote really has both commits.
    const count = try run(sys, bare, &.{ "git", "rev-list", "--all", "--count" });
    defer free(sys, count);
    try testing.expect(ok(count.term));
    try testing.expectEqualStrings("2", std.mem.trim(u8, count.stdout, " \r\n"));

    // Status reflects the upstream wiring.
    const st = status(sys, dir).?;
    try testing.expect(st.has_upstream);
    try testing.expect(!st.dirty);
    try testing.expectEqual(@as(u32, 0), st.ahead);
}

test "sync conflict aborts the rebase and restores the tree" {
    const sys: Sys = .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const a_dir = test_dir.path(sys.io, "dover-git-conflict-a", &dirbuf);
    try std.Io.Dir.cwd().createDirPath(sys.io, a_dir);
    defer std.Io.Dir.cwd().deleteTree(sys.io, a_dir) catch {};
    var barebuf: [80]u8 = undefined;
    const bare = std.fmt.bufPrint(&barebuf, "{s}-bare", .{a_dir}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(sys.io, bare) catch {};
    var bbuf: [80]u8 = undefined;
    const b_dir = std.fmt.bufPrint(&bbuf, "{s}-b", .{a_dir}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(sys.io, b_dir) catch {};

    init_repo(sys, a_dir) catch |err| switch (err) {
        error.FileNotFound => return, // no git on this machine
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "A", "a@dover.local" }) |k, v| {
        const c = try run(sys, a_dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var filebuf: [96]u8 = undefined;
    const a_file = try std.fmt.bufPrint(&filebuf, "{s}/r.toml", .{a_dir});
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = a_file, .data = "url = \"base\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, a_dir));
    {
        const b = try run(sys, ".", &.{ "git", "init", "-q", "--bare", bare });
        free(sys, b);
    }
    {
        var urlbuf: [96]u8 = undefined;
        const url = std.fmt.bufPrint(&urlbuf, "../{s}", .{std.fs.path.basename(bare)}) catch unreachable;
        const r = try run(sys, a_dir, &.{ "git", "remote", "add", "origin", url });
        free(sys, r);
    }
    try testing.expectEqual(Outcome.synced, sync(sys, a_dir));

    // A second collaborator clone, its own identity.
    {
        const c = try run(sys, ".", &.{ "git", "clone", "-q", bare, b_dir });
        defer free(sys, c);
        try testing.expect(ok(c.term));
    }
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "B", "b@dover.local" }) |k, v| {
        const c = try run(sys, b_dir, &.{ "git", "config", k, v });
        free(sys, c);
    }

    // Both sides change the same line, A syncs first.
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = a_file, .data = "url = \"from-a\"\n" });
    try testing.expectEqual(Outcome.synced, sync(sys, a_dir));
    var bfilebuf: [96]u8 = undefined;
    const b_file = try std.fmt.bufPrint(&bfilebuf, "{s}/r.toml", .{b_dir});
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = b_file, .data = "url = \"from-b\"\n" });

    // B hits the conflict: the sync reports it, aborts the rebase, and leaves the
    // tree exactly at B's own commit.
    try testing.expectEqual(Outcome.conflict, sync(sys, b_dir));
    {
        var rbuf: [96]u8 = undefined;
        const rebase_dir = try std.fmt.bufPrint(&rbuf, "{s}/.git/rebase-merge", .{b_dir});
        var d = std.Io.Dir.cwd().openDir(sys.io, rebase_dir, .{}) catch null;
        if (d) |*dd| {
            dd.close(sys.io);
            return error.RebaseLeftBehind;
        }
    }
    {
        const back = try std.Io.Dir.cwd().readFileAlloc(sys.io, b_file, sys.gpa, .limited(256));
        defer sys.gpa.free(back);
        try testing.expectEqualStrings("url = \"from-b\"\n", back);
    }
    const st = status(sys, b_dir).?;
    try testing.expect(!st.dirty); // B's edit lives in B's commit, not a dirty tree
    try testing.expectEqual(@as(u32, 1), st.ahead);
    try testing.expectEqual(@as(u32, 1), st.behind);

    // The remote kept A's two commits and never saw B's.
    const remote_count = try run(sys, bare, &.{ "git", "rev-list", "--all", "--count" });
    defer free(sys, remote_count);
    try testing.expectEqualStrings("2", std.mem.trim(u8, remote_count.stdout, " \r\n"));
}

test "sync_resolving auto-merges disjoint field edits, reports a real clash" {
    const sys: Sys = .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const a_dir = test_dir.path(sys.io, "dover-git-resolve-a", &dirbuf);
    try std.Io.Dir.cwd().createDirPath(sys.io, a_dir);
    defer std.Io.Dir.cwd().deleteTree(sys.io, a_dir) catch {};
    var barebuf: [80]u8 = undefined;
    const bare = std.fmt.bufPrint(&barebuf, "{s}-bare", .{a_dir}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(sys.io, bare) catch {};
    var bbuf: [80]u8 = undefined;
    const b_dir = std.fmt.bufPrint(&bbuf, "{s}-b", .{a_dir}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(sys.io, b_dir) catch {};

    init_repo(sys, a_dir) catch |err| switch (err) {
        error.FileNotFound => return, // no git on this machine
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "A", "a@dover.local" }) |k, v| {
        const c = try run(sys, a_dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var filebuf: [96]u8 = undefined;
    const a_file = try std.fmt.bufPrint(&filebuf, "{s}/r.toml", .{a_dir});
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = a_file, .data = "id = \"r1\"\nname = \"base\"\nmethod = \"GET\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, a_dir));
    {
        const b = try run(sys, ".", &.{ "git", "init", "-q", "--bare", bare });
        free(sys, b);
    }
    {
        var urlbuf: [96]u8 = undefined;
        const url = std.fmt.bufPrint(&urlbuf, "../{s}", .{std.fs.path.basename(bare)}) catch unreachable;
        const r = try run(sys, a_dir, &.{ "git", "remote", "add", "origin", url });
        free(sys, r);
    }
    try testing.expectEqual(Outcome.synced, sync(sys, a_dir));

    {
        const c = try run(sys, ".", &.{ "git", "clone", "-q", bare, b_dir });
        defer free(sys, c);
        try testing.expect(ok(c.term));
    }
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "B", "b@dover.local" }) |k, v| {
        const c = try run(sys, b_dir, &.{ "git", "config", k, v });
        free(sys, c);
    }

    // A changes `name`, B changes `method`: different fields of the same file. Git
    // flags a line conflict (adjacent lines); the semantic merge settles it.
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = a_file, .data = "id = \"r1\"\nname = \"from-a\"\nmethod = \"GET\"\n" });
    try testing.expectEqual(Outcome.synced, sync(sys, a_dir));
    var bfilebuf: [96]u8 = undefined;
    const b_file = try std.fmt.bufPrint(&bfilebuf, "{s}/r.toml", .{b_dir});
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = b_file, .data = "id = \"r1\"\nname = \"base\"\nmethod = \"POST\"\n" });

    var report: ConflictReport = .{};
    try testing.expectEqual(Outcome.synced, sync_resolving(sys, b_dir, &report, ""));
    try testing.expectEqual(@as(u16, 0), report.files);

    // Both edits made it to the remote, and B's tree is clean (no rebase left over).
    {
        const merged = try std.Io.Dir.cwd().readFileAlloc(sys.io, b_file, sys.gpa, .limited(512));
        defer sys.gpa.free(merged);
        try testing.expect(std.mem.indexOf(u8, merged, "from-a") != null);
        try testing.expect(std.mem.indexOf(u8, merged, "POST") != null);
    }
    try testing.expect(!rebase_in_progress(sys, b_dir));
    try testing.expect(!status(sys, b_dir).?.dirty);

    // Bring A up to date with B's pushed merge (A is clean, so this fast-forwards).
    _ = sync(sys, a_dir);

    // A real clash: A and B set the same field to different values.
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = a_file, .data = "id = \"r1\"\nname = \"a-wins\"\nmethod = \"POST\"\n" });
    try testing.expectEqual(Outcome.synced, sync(sys, a_dir));
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = b_file, .data = "id = \"r1\"\nname = \"b-wins\"\nmethod = \"GET\"\n" });
    var report2: ConflictReport = .{};
    try testing.expectEqual(Outcome.conflict, sync_resolving(sys, b_dir, &report2, ""));
    try testing.expect(report2.files >= 1);
    try testing.expect(std.mem.indexOf(u8, report2.text(), "name") != null);
    try testing.expect(!rebase_in_progress(sys, b_dir)); // aborted, tree restored

    // B settles the clash by keeping its own value; the resolving sync now completes.
    var report3: ConflictReport = .{};
    try testing.expectEqual(Outcome.synced, sync_resolving(sys, b_dir, &report3, "\tname\tmine\n"));
    try testing.expectEqual(@as(u16, 0), report3.files);
    try testing.expect(!rebase_in_progress(sys, b_dir));
    {
        const back = try std.Io.Dir.cwd().readFileAlloc(sys.io, b_file, sys.gpa, .limited(512));
        defer sys.gpa.free(back);
        try testing.expect(std.mem.indexOf(u8, back, "b-wins") != null); // kept mine
    }
    // The remote received B's resolved commit.
    const remote_name = try run(sys, bare, &.{ "git", "show", "HEAD:r.toml" });
    defer free(sys, remote_name);
    try testing.expect(std.mem.indexOf(u8, remote_name.stdout, "b-wins") != null);
}

test "probe_workspace validates before any real download" {
    const sys: Sys = .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const parent = test_dir.path(sys.io, "dover-git-probe", &dirbuf);
    try std.Io.Dir.cwd().createDirPath(sys.io, parent);
    defer std.Io.Dir.cwd().deleteTree(sys.io, parent) catch {};

    // A source repo that is a workspace, and one that is not.
    var srcbuf: [96]u8 = undefined;
    const ws_src = try std.fmt.bufPrint(&srcbuf, "{s}/ws-src", .{parent});
    try std.Io.Dir.cwd().createDirPath(sys.io, ws_src);
    init_repo(sys, ws_src) catch |err| switch (err) {
        error.FileNotFound => return, // no git on this machine
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "P", "p@dover.local" }) |k, v| {
        const c = try run(sys, ws_src, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var fbuf: [128]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&fbuf, "{s}/workspace.toml", .{ws_src}), .data = "id = \"wprobe1\"\nname = \"P\"\nschema_version = 1\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, ws_src));

    var plainbuf: [96]u8 = undefined;
    const plain_src = try std.fmt.bufPrint(&plainbuf, "{s}/plain-src", .{parent});
    try std.Io.Dir.cwd().createDirPath(sys.io, plain_src);
    {
        const i = try run(sys, plain_src, &.{ "git", "init", "-q" });
        free(sys, i);
    }
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "P", "p@dover.local" }) |k, v| {
        const c = try run(sys, plain_src, &.{ "git", "config", k, v });
        free(sys, c);
    }
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&fbuf, "{s}/readme.md", .{plain_src}), .data = "hi\n" });
    {
        const a1 = try run(sys, plain_src, &.{ "git", "add", "-A" });
        free(sys, a1);
        const c1 = try run(sys, plain_src, &.{ "git", "commit", "-q", "-m", "x" });
        free(sys, c1);
    }

    var idbuf: [64]u8 = undefined;
    var idlen: usize = 0;

    // A workspace repo probes ok and yields its id; the probe dir is gone after.
    try testing.expectEqual(CloneOutcome.ok, probe_workspace(sys, parent, "ws-src", "dest-a", &idbuf, &idlen));
    try testing.expectEqualStrings("wprobe1", idbuf[0..idlen]);
    var probebuf: [128]u8 = undefined;
    const probe_left = try std.fmt.bufPrint(&probebuf, "{s}/dest-a.probe", .{parent});
    var pd = std.Io.Dir.cwd().openDir(sys.io, probe_left, .{}) catch null;
    if (pd) |*d| {
        d.close(sys.io);
        return error.ProbeDirLeftBehind;
    }

    // A plain repo is refused as not_workspace, and nothing big lands on disk.
    try testing.expectEqual(CloneOutcome.not_workspace, probe_workspace(sys, parent, "plain-src", "dest-b", &idbuf, &idlen));
    var destbuf: [128]u8 = undefined;
    const dest_b = try std.fmt.bufPrint(&destbuf, "{s}/dest-b", .{parent});
    var dd = std.Io.Dir.cwd().openDir(sys.io, dest_b, .{}) catch null;
    if (dd) |*d| {
        d.close(sys.io);
        return error.RefusedCloneLanded;
    }
}

test "a .git that git can't read counts as a remote, found from a relative path" {
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const root = @import("../../store/test_dir.zig").path(sys.io, "dover-git-remote", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(sys.io, root) catch {};
    var pb: [160]u8 = undefined;
    const ws = try std.fmt.bufPrint(&pb, "{s}/repo/workspaces/w", .{root});
    try cwd.createDirPath(sys.io, ws);
    // A .git file pointing nowhere: git fails there and doesn't look further up.
    var gb: [160]u8 = undefined;
    const dotgit = try std.fmt.bufPrint(&gb, "{s}/repo/.git", .{root});
    try cwd.writeFile(sys.io, .{ .sub_path = dotgit, .data = "gitdir: /nonexistent/dover-test\n" });
    const r = try run(sys, ws, &.{ "git", "remote" });
    defer free(sys, r);
    try std.testing.expect(!ok(r.term)); // the failure this covers
    try std.testing.expect(in_repo(sys, ws, 3)); // repo/workspaces/w: .git two levels up
    try std.testing.expect(!in_repo(sys, ws, 2));
    try std.testing.expect(has_remote(sys, ws));
}

test "a repo anywhere above a local workspace gates it, unless its top is the home folder" {
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const root = @import("../../store/test_dir.zig").path(sys.io, "dover-git-home", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(sys.io, root) catch {};
    var b1: [160]u8 = undefined;
    var b2: [160]u8 = undefined;
    var b3: [160]u8 = undefined;
    var b4: [160]u8 = undefined;
    // repo/a/b/ws, the repo's .git one git can't open (so the walk finds it), home elsewhere.
    const ws = try std.fmt.bufPrint(&b1, "{s}/repo/a/b/ws", .{root});
    try cwd.createDirPath(sys.io, ws);
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&b2, "{s}/repo/.git", .{root}), .data = "gitdir: /nonexistent/dover-test\n" });
    const home = try std.fmt.bufPrint(&b3, "{s}/home", .{root});
    try std.testing.expect(shared_repo(sys, ws, home));
    // ~/ws under a dotfiles repo at home.
    const home_ws = try std.fmt.bufPrint(&b4, "{s}/home/ws", .{root});
    try cwd.createDirPath(sys.io, home_ws);
    var b5: [160]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&b5, "{s}/home/.git", .{root}), .data = "gitdir: /nonexistent/dover-test\n" });
    try std.testing.expect(!shared_repo(sys, home_ws, home));
}

test "a repo that fetched once counts as from outside, with no remote left" {
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const root = @import("../../store/test_dir.zig").path(sys.io, "dover-git-fetched", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(sys.io, root) catch {};
    try cwd.createDirPath(sys.io, root);
    const init = run(sys, root, &.{ "git", "init", "-q" }) catch return error.SkipZigTest;
    defer free(sys, init);
    if (!ok(init.term)) return error.SkipZigTest;
    try std.testing.expect(!has_remote(sys, root));
    try std.testing.expect(!from_outside(sys, root));
    var b: [160]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&b, "{s}/.git/FETCH_HEAD", .{root}), .data = "0000\t\tbranch 'main' of https://example.invalid/r\n" });
    try std.testing.expect(from_outside(sys, root));
}

test "branches: create, switch carrying changes, refuse an overwrite, track a remote branch" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-branches", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    var barebuf: [80]u8 = undefined;
    const bare = std.fmt.bufPrint(&barebuf, "{s}-bare", .{dir}) catch unreachable;
    defer cwd.deleteTree(sys.io, bare) catch {};
    var otherbuf: [80]u8 = undefined;
    const other = std.fmt.bufPrint(&otherbuf, "{s}-other", .{dir}) catch unreachable;
    defer cwd.deleteTree(sys.io, other) catch {};

    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "T", "t@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var fb: [96]u8 = undefined;
    const file = try std.fmt.bufPrint(&fb, "{s}/r.toml", .{dir});
    var nb: [96]u8 = undefined;
    const note = try std.fmt.bufPrint(&nb, "{s}/n.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"base\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));

    var list: refs.List = .{};
    try testing.expect(branches(sys, dir, &list));
    try testing.expectEqual(@as(u16, 1), list.len);
    const start = list.current().?.*;

    // A new branch takes uncommitted work along.
    try cwd.writeFile(sys.io, .{ .sub_path = note, .data = "x = 1\n" });
    try testing.expectEqual(refs.SwitchOutcome.invalid_name, create_branch(sys, dir, "-f"));
    try testing.expectEqual(refs.SwitchOutcome.switched, create_branch(sys, dir, "topic"));
    try testing.expectEqual(refs.SwitchOutcome.exists, create_branch(sys, dir, "topic"));
    try testing.expectEqualStrings("topic", status(sys, dir).?.branch());
    try testing.expect(status(sys, dir).?.dirty);

    // On topic, r.toml changes and is committed; back on the first branch it differs.
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"topic\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    try testing.expectEqual(refs.SwitchOutcome.switched, switch_branch(sys, dir, &start));
    try testing.expectEqualStrings(start.name(), status(sys, dir).?.branch());

    // An uncommitted edit to the file the other branch changed: git refuses, the edit stays.
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"mine\"\n" });
    try testing.expect(branches(sys, dir, &list));
    const topic = list.find_local("topic").?.*;
    try testing.expectEqual(refs.SwitchOutcome.would_overwrite, switch_branch(sys, dir, &topic));
    try testing.expectEqualStrings(start.name(), status(sys, dir).?.branch());
    {
        const back = try cwd.readFileAlloc(sys.io, file, sys.gpa, .limited(256));
        defer sys.gpa.free(back);
        try testing.expectEqualStrings("url = \"mine\"\n", back);
    }
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"base\"\n" });

    // A branch that exists only on the remote becomes a local branch tracking it.
    {
        const b = try run(sys, ".", &.{ "git", "init", "-q", "--bare", bare });
        free(sys, b);
        var ub: [96]u8 = undefined;
        const url = std.fmt.bufPrint(&ub, "../{s}", .{std.fs.path.basename(bare)}) catch unreachable;
        const r = try run(sys, dir, &.{ "git", "remote", "add", "origin", url });
        free(sys, r);
        const p = try run(sys, dir, &.{ "git", "push", "-q", "origin", "topic", start.name() });
        defer free(sys, p);
        try testing.expect(ok(p.term));
        const c = try run(sys, ".", &.{ "git", "clone", "-q", bare, other });
        defer free(sys, c);
        try testing.expect(ok(c.term));
    }
    try testing.expect(branches(sys, other, &list));
    var remote_topic: ?refs.Branch = null;
    for (list.slice()) |*b| {
        if (b.is_remote() and std.mem.eql(u8, b.short(), "topic")) remote_topic = b.*;
    }
    try testing.expectEqualStrings("origin", remote_topic.?.remote());
    try testing.expectEqual(refs.SwitchOutcome.switched, switch_branch(sys, other, &remote_topic.?));
    const st = status(sys, other).?;
    try testing.expectEqualStrings("topic", st.branch());
    try testing.expect(st.has_upstream);
}

test "uncommitted names changed requests with their method and where they live" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-uncommitted", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(sys.io, dir) catch {};
    var pb: [256]u8 = undefined;
    try cwd.createDirPath(sys.io, try std.fmt.bufPrint(&pb, "{s}/collections/api/folders/posts/requests", .{dir}));
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "T", "t@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/collections/api/collection.toml", .{dir}), .data = "id = \"c\"\nname = \"JSON API\"\n" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/collections/api/folders/posts/folder.toml", .{dir}), .data = "id = \"f\"\nname = \"Posts\"\n" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/collections/api/folders/posts/requests/list.toml", .{dir}), .data = "id = \"r\"\nname = \"List posts\"\nmethod = \"GET\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    const store = try testing.allocator.create(changes.Store);
    defer testing.allocator.destroy(store);
    var list: changes.List = .{ .store = store };
    try testing.expect(uncommitted(sys, dir, &list));
    try testing.expectEqual(@as(u16, 0), list.len);
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/collections/api/folders/posts/requests/list.toml", .{dir}), .data = "id = \"r\"\nname = \"List posts\"\nmethod = \"POST\"\n" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/notes.md", .{dir}), .data = "x\n" });
    try testing.expect(uncommitted(sys, dir, &list));
    try testing.expectEqual(@as(u16, 2), list.len);
    var req: ?*const changes.Change = null;
    for (list.slice()) |*c| if (c.kind == .request) {
        req = c;
    };
    try testing.expectEqualStrings("List posts", list.name(req.?));
    try testing.expectEqual(changes.Method.POST, req.?.method.?);
    try testing.expectEqualStrings("JSON API / Posts", list.crumbs(req.?));
    try testing.expectEqualStrings("r", list.id(req.?));
    try testing.expectEqual(changes.Status.modified, req.?.status);
}

test "remotes: add and remove checked names, push refused until a pull brings the remote's commits" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-remotes", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    var barebuf: [80]u8 = undefined;
    const bare = std.fmt.bufPrint(&barebuf, "{s}-bare", .{dir}) catch unreachable;
    defer cwd.deleteTree(sys.io, bare) catch {};
    var otherbuf: [80]u8 = undefined;
    const other = std.fmt.bufPrint(&otherbuf, "{s}-other", .{dir}) catch unreachable;
    defer cwd.deleteTree(sys.io, other) catch {};

    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "T", "t@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var fb: [96]u8 = undefined;
    const file = try std.fmt.bufPrint(&fb, "{s}/r.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"base\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    var st = status(sys, dir).?;
    const main = st.branch();
    {
        const b = try run(sys, ".", &.{ "git", "init", "-q", "--bare", bare });
        free(sys, b);
    }
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try cwd.realPathFile(sys.io, bare, &abs_buf);
    const url = abs_buf[0..abs_len];

    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings("", std.mem.trim(u8, remotes_text(sys, dir, &buf), "\n"));
    try testing.expectEqual(RemoteOutcome.invalid, remote_add(sys, dir, "-x", url));
    try testing.expectEqual(RemoteOutcome.invalid, remote_add(sys, dir, "origin", "ext::sh -c touch% x"));
    try testing.expectEqual(RemoteOutcome.done, remote_add(sys, dir, "origin", url));
    try testing.expectEqual(RemoteOutcome.exists, remote_add(sys, dir, "origin", url));
    try testing.expect(std.mem.indexOf(u8, remotes_text(sys, dir, &buf), "origin\t") != null);
    try testing.expectEqual(remote_url.NetOutcome.not_found, pull_branch(sys, dir, "origin", main));

    try testing.expectEqual(remote_url.NetOutcome.ok, push_branch(sys, dir, "origin", main, true));
    st = status(sys, dir).?;
    try testing.expect(st.has_upstream);

    // Someone else pushes first: our push is refused, a pull brings their commit in and keeps
    // our uncommitted edit, then the push goes through.
    {
        const c = try run(sys, ".", &.{ "git", "clone", "-q", bare, other });
        free(sys, c);
        for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "O", "o@dover.local" }) |k, v| {
            const g = try run(sys, other, &.{ "git", "config", k, v });
            free(sys, g);
        }
        var ob: [96]u8 = undefined;
        try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&ob, "{s}/o.toml", .{other}), .data = "x = 1\n" });
        try testing.expectEqual(Outcome.synced, sync(sys, other));
    }
    var nb: [96]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&nb, "{s}/n.toml", .{dir}), .data = "n = 1\n" });
    {
        // A local commit, not a sync: a sync would pull and push on its own.
        const ad = try run(sys, dir, &.{ "git", "add", "-A" });
        free(sys, ad);
        const c = try run(sys, dir, &.{ "git", "commit", "-q", "-m", "local" });
        defer free(sys, c);
        try testing.expect(ok(c.term));
    }
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"editing\"\n" });
    try testing.expectEqual(remote_url.NetOutcome.rejected, push_branch(sys, dir, "origin", main, false));
    try testing.expectEqual(remote_url.NetOutcome.ok, fetch_remote(sys, dir, "origin"));
    try testing.expectEqual(remote_url.NetOutcome.ok, pull_branch(sys, dir, "origin", main));
    {
        const back = try cwd.readFileAlloc(sys.io, file, sys.gpa, .limited(256));
        defer sys.gpa.free(back);
        try testing.expectEqualStrings("url = \"editing\"\n", back);
        var ob: [96]u8 = undefined;
        const theirs = try cwd.readFileAlloc(sys.io, try std.fmt.bufPrint(&ob, "{s}/o.toml", .{dir}), sys.gpa, .limited(256));
        sys.gpa.free(theirs);
    }
    try testing.expectEqual(remote_url.NetOutcome.ok, push_branch(sys, dir, "origin", main, false));
    try testing.expect(!rebase_in_progress(sys, dir));

    try testing.expectEqual(RemoteOutcome.done, remote_remove(sys, dir, "origin"));
    try testing.expectEqualStrings("", std.mem.trim(u8, remotes_text(sys, dir, &buf), "\n"));
}

test "valid_stash_ref takes stash@{N} only" {
    for ([_][]const u8{ "stash@{0}", "stash@{12}" }) |r| try testing.expect(valid_stash_ref(r));
    for ([_][]const u8{ "", "stash", "stash@{}", "stash@{-1}", "stash@{1", "-p", "stash@{1}x", "HEAD", "stash@{1234567}", "stash@{a}" }) |r| try testing.expect(!valid_stash_ref(r));
}

test "stash: push, show, refuse to apply onto changes, pop onto a clean tree" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-stash", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "T", "t@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var fb: [96]u8 = undefined;
    const file = try std.fmt.bufPrint(&fb, "{s}/r.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"base\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    var buf: [4096]u8 = undefined;
    try testing.expectEqual(StashOutcome.nothing, stash_push(sys, dir, "empty"));
    try testing.expectEqual(StashOutcome.invalid, stash_push(sys, dir, "two\nlines"));

    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"stashed\"\n" });
    var nb: [96]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&nb, "{s}/new.toml", .{dir}), .data = "x = 1\n" });
    try testing.expectEqual(StashOutcome.done, stash_push(sys, dir, "try a new url"));
    try testing.expect(!status(sys, dir).?.dirty);
    const listed = stash_list(sys, dir, &buf);
    try testing.expect(std.mem.startsWith(u8, listed, "stash@{0}\t"));
    try testing.expect(std.mem.indexOf(u8, listed, "try a new url") != null);
    const shown = stash_show(sys, dir, "stash@{0}", &buf);
    try testing.expect(std.mem.indexOf(u8, shown, "stashed") != null);
    try testing.expect(std.mem.indexOf(u8, shown, "new.toml") != null); // untracked files come along
    var lb: [256]u8 = undefined;
    const with_id = stash_list(sys, dir, &lb);
    try testing.expect(std.ascii.isHex(with_id["stash@{0}\t".len]) and with_id["stash@{0}\t".len + 40] == '\t');
    const files = stash_files(sys, dir, &buf);
    try testing.expect(std.mem.startsWith(u8, files, "stash@{0}\x002\x00"));
    try testing.expect(std.mem.indexOf(u8, files, "M\x00r.toml\x00") != null);
    try testing.expect(std.mem.indexOf(u8, files, "A\x00new.toml\x00") != null);

    // Changes in the way: apply refuses and touches nothing.
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"mine\"\n" });
    try testing.expectEqual(StashOutcome.dirty, stash_apply(sys, dir, "stash@{0}", top_id(sys, dir), true));
    {
        const back = try cwd.readFileAlloc(sys.io, file, sys.gpa, .limited(256));
        defer sys.gpa.free(back);
        try testing.expectEqualStrings("url = \"mine\"\n", back);
    }
    try testing.expect(std.mem.trim(u8, stash_list(sys, dir, &buf), "\n").len > 0);
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"base\"\n" });

    // A clean tree: pop brings it back and removes the stash.
    try testing.expectEqual(StashOutcome.done, stash_apply(sys, dir, "stash@{0}", top_id(sys, dir), true));
    {
        const back = try cwd.readFileAlloc(sys.io, file, sys.gpa, .limited(256));
        defer sys.gpa.free(back);
        try testing.expectEqualStrings("url = \"stashed\"\n", back);
    }
    try testing.expectEqualStrings("", std.mem.trim(u8, stash_list(sys, dir, &buf), "\n"));
    try testing.expectEqual(StashOutcome.invalid, stash_drop(sys, dir, "--all", top_id(sys, dir)));
    try testing.expectEqual(StashOutcome.done, stash_push(sys, dir, ""));
    try testing.expectEqual(StashOutcome.done, stash_drop(sys, dir, "stash@{0}", top_id(sys, dir)));
    try testing.expectEqualStrings("", std.mem.trim(u8, stash_list(sys, dir, &buf), "\n"));
}

test "commit_paths commits only the chosen files, new ones included, and refuses odd paths" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-commit-paths", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "T", "t@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var pb: [128]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/a.toml", .{dir}), .data = "a = 1\n" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/b.toml", .{dir}), .data = "b = 1\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/a.toml", .{dir}), .data = "a = 2\n" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/b.toml", .{dir}), .data = "b = 2\n" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/c.toml", .{dir}), .data = "c = 1\n" });

    try testing.expectEqual(CommitOutcome.invalid, commit_paths(sys, dir, "a.toml", "  "));
    try testing.expectEqual(CommitOutcome.invalid, commit_paths(sys, dir, "../x.toml", "m"));
    try testing.expectEqual(CommitOutcome.invalid, commit_paths(sys, dir, "-a", "m"));
    try testing.expectEqual(CommitOutcome.invalid, commit_paths(sys, dir, "/etc/passwd", "m"));
    try testing.expectEqual(CommitOutcome.nothing, commit_paths(sys, dir, "", "m"));
    try testing.expectEqual(CommitOutcome.done, commit_paths(sys, dir, "a.toml\nc.toml\n", "Update a, add c"));

    const store = try testing.allocator.create(changes.Store);
    defer testing.allocator.destroy(store);
    var list: changes.List = .{ .store = store };
    try testing.expect(uncommitted(sys, dir, &list));
    try testing.expectEqual(@as(u16, 1), list.len); // b stays uncommitted
    try testing.expectEqualStrings("b.toml", list.path(&list.slice()[0]));
    var buf: [256]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, capture(sys, dir, &.{ "git", "log", "-1", "--format=%s" }, &buf), "Update a, add c"));
    // A message is taken as typed, a line starting with # included, whatever the person's git says.
    const c = try run(sys, dir, &.{ "git", "config", "commit.cleanup", "strip" });
    free(sys, c);
    try testing.expectEqual(CommitOutcome.done, commit_paths(sys, dir, "b.toml\n", "#12 fix b\n\n# kept too"));
    try testing.expectEqualStrings("#12 fix b\n\n# kept too\n\n", capture(sys, dir, &.{ "git", "log", "-1", "--format=%B" }, &buf));
}

test "deleted requests are named from HEAD through one git process, in step past a big file" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-deleted-many", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(sys.io, dir) catch {};
    var pb: [256]u8 = undefined;
    try cwd.createDirPath(sys.io, try std.fmt.bufPrint(&pb, "{s}/collections/api/requests", .{dir}));
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "T", "t@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    const N = 600;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/collections/api/collection.toml", .{dir}), .data = "id = \"c\"\nname = \"API\"\n" });
    const big = try testing.allocator.alloc(u8, BLOB_MAX + 10);
    defer testing.allocator.free(big);
    @memset(big, '#');
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/collections/api/requests/r000.toml", .{dir}), .data = big });
    for (1..N) |i| {
        var db: [96]u8 = undefined;
        const data = try std.fmt.bufPrint(&db, "id = \"r{d}\"\nname = \"Request {d}\"\nmethod = \"GET\"\n", .{ i, i });
        try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/collections/api/requests/r{d:0>3}.toml", .{ dir, i }), .data = data });
    }
    for ([_][]const []const u8{ &.{ "git", "add", "-A" }, &.{ "git", "commit", "-q", "-m", "all" } }) |argv| {
        const c = try run(sys, dir, argv);
        defer free(sys, c);
        try testing.expect(ok(c.term));
    }
    for (0..N) |i| try cwd.deleteFile(sys.io, try std.fmt.bufPrint(&pb, "{s}/collections/api/requests/r{d:0>3}.toml", .{ dir, i }));
    const store = try testing.allocator.create(changes.Store);
    defer testing.allocator.destroy(store);
    var list: changes.List = .{ .store = store };
    const t0 = std.Io.Clock.awake.now(sys.io);
    try testing.expect(uncommitted(sys, dir, &list));
    const took = t0.durationTo(std.Io.Clock.awake.now(sys.io)).toMilliseconds();
    try testing.expectEqual(@as(u16, N), list.len);
    for (list.slice()) |*c| {
        try testing.expectEqual(changes.Status.deleted, c.status);
        const i = try std.fmt.parseInt(usize, list.path(c)["collections/api/requests/r".len..][0..3], 10);
        var nb: [32]u8 = undefined;
        const want = if (i == 0) "r000.toml" else try std.fmt.bufPrint(&nb, "Request {d}", .{i});
        try testing.expectEqualStrings(want, list.name(c));
        try testing.expectEqualStrings("API", list.crumbs(c));
    }
    // One process for all of them: a git per file took about 7 ms each.
    try testing.expect(took < 2000);
}

test "a cat-file that stops answering costs one wait, and nothing more is asked of it" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var head: HeadBlobs = .{ .sys = sys, .dir = ".", .argv = &.{ "sleep", "30" }, .wait = .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } } };
    defer head.close();
    const t0 = std.Io.Clock.awake.now(sys.io);
    try testing.expectEqualStrings("", head.get("a.toml", arena.allocator()));
    try testing.expect(head.failed);
    try testing.expectEqualStrings("", head.get("b.toml", arena.allocator()));
    try testing.expect(t0.durationTo(std.Io.Clock.awake.now(sys.io)).toMilliseconds() < 3000);
}

test "commit_paths takes 500 files with long names, literally" {
    // A file name can't hold ? on Windows: there the odd name is a plain one, and the run still
    // proves git takes 500 names of 200 characters in a deep folder.
    const odd = if (@import("builtin").os.tag == .windows) "q+.toml" else "q?.toml";
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-commit-many", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "T", "t@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var pb: [512]u8 = undefined;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    const long = "a-request-with-a-rather-long-name-that-goes-on-and-on-for-a-while-a-request-with-a-rather-long-name-that-goes-on-and-on-for-a-while-a-request-with-a-rather-long-name-that-goes-on-and-on-for-a-while-";
    for (0..500) |i| {
        var nb: [256]u8 = undefined;
        const name = try std.fmt.bufPrint(&nb, "{s}{d:0>3}.toml", .{ long, i });
        try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name }), .data = "x = 1\n" });
        try text.appendSlice(testing.allocator, name);
        try text.append(testing.allocator, '\n');
    }
    for ([_][]const u8{ odd, "q1.toml" }) |n| try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, n }), .data = "q = 1\n" });
    try text.appendSlice(testing.allocator, odd ++ "\n");
    try testing.expect(text.items.len > 100 << 10);
    try testing.expectEqual(CommitOutcome.done, commit_paths(sys, dir, text.items, "Many"));

    const store = try testing.allocator.create(changes.Store);
    defer testing.allocator.destroy(store);
    var list: changes.List = .{ .store = store };
    try testing.expect(uncommitted(sys, dir, &list));
    var q1 = false;
    for (list.slice()) |*c| {
        try testing.expect(!std.mem.startsWith(u8, list.path(c), "a-request") and !std.mem.eql(u8, list.path(c), odd));
        q1 = q1 or std.mem.eql(u8, list.path(c), "q1.toml"); // q?.toml matched only itself
    }
    try testing.expect(q1);
    const files = capture_alloc(sys, dir, testing.allocator, &.{ "git", "ls-files", "-z" }) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(files);
    try testing.expectEqual(@as(usize, 501), std.mem.count(u8, files, "\x00"));
}

test "valid_rev takes a commit id and its parent only" {
    for ([_][]const u8{ "abc1234", "abc1234^", "abc1234^3", "0123456789abcdef0123456789abcdef01234567" }) |r| try testing.expect(valid_rev(r));
    for ([_][]const u8{ "", "abc", "HEAD", "-p", "abc1234^^", "abc1234^4", "abc1234^0", "abc1234^3^", "abc1234~1", "main", "abc1234:x", "0123456789abcdef0123456789abcdef012345678" }) |r| try testing.expect(!valid_rev(r));
}

test "file_log and show_at read a request's history" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-file-log", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "Tess", "t@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var pb: [128]u8 = undefined;
    const file = try std.fmt.bufPrint(&pb, "{s}/r.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"v1\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"v2\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    var buf: [2048]u8 = undefined;
    const log = file_log(sys, dir, "r.toml", &buf);
    try testing.expectEqual(@as(usize, 12), std.mem.count(u8, log, "\x00")); // two commits, six fields each
    const newest = log[0..40];
    try testing.expect(std.mem.indexOf(u8, log, "\x00Tess\x00") != null);
    var shown_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("url = \"v2\"\n", show_at(sys, dir, newest, "r.toml", &shown_buf));
    var parent_buf: [48]u8 = undefined;
    const parent = std.fmt.bufPrint(&parent_buf, "{s}^", .{newest}) catch unreachable;
    try testing.expectEqualStrings("url = \"v1\"\n", show_at(sys, dir, parent, "r.toml", &shown_buf));
    try testing.expectEqualStrings("", show_at(sys, dir, "HEAD", "r.toml", &shown_buf));
    try testing.expectEqualStrings("", file_log(sys, dir, "../r.toml", &buf));
}

test "range_log lists the commits each side of a remote branch, and a branch's unpushed ones" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-range-log", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    var barebuf: [80]u8 = undefined;
    const bare = std.fmt.bufPrint(&barebuf, "{s}-bare", .{dir}) catch unreachable;
    defer cwd.deleteTree(sys.io, bare) catch {};
    var otherbuf: [80]u8 = undefined;
    const other = std.fmt.bufPrint(&otherbuf, "{s}-other", .{dir}) catch unreachable;
    defer cwd.deleteTree(sys.io, other) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "Tess", "t@dover.local" }) |k, v| {
        const c = try run(sys, dir, &.{ "git", "config", k, v });
        free(sys, c);
    }
    var pb: [128]u8 = undefined;
    const file = try std.fmt.bufPrint(&pb, "{s}/r.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"v1\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    const main = status(sys, dir).?.branch();
    {
        const b = try run(sys, ".", &.{ "git", "init", "-q", "--bare", bare });
        free(sys, b);
    }
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try cwd.realPathFile(sys.io, bare, &abs_buf);
    try testing.expectEqual(RemoteOutcome.done, remote_add(sys, dir, "origin", abs_buf[0..abs_len]));
    try testing.expectEqual(remote_url.NetOutcome.ok, push_branch(sys, dir, "origin", main, true));

    // Theirs: one commit on the remote, with a subject that holds the field separator.
    {
        const c = try run(sys, ".", &.{ "git", "clone", "-q", bare, other });
        free(sys, c);
        for ([_][]const u8{ "user.name", "user.email" }, [_][]const u8{ "Sam", "s@dover.local" }) |k, v| {
            const g = try run(sys, other, &.{ "git", "config", k, v });
            free(sys, g);
        }
        var ob: [96]u8 = undefined;
        try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&ob, "{s}/o.toml", .{other}), .data = "x = 1\n" });
        const ad = try run(sys, other, &.{ "git", "add", "-A" });
        free(sys, ad);
        const cm = try run(sys, other, &.{ "git", "commit", "-q", "-m", "theirs \x1f odd" });
        free(sys, cm);
        const ps = try run(sys, other, &.{ "git", "push", "-q" });
        free(sys, ps);
    }
    // Ours: two local commits.
    for ([_][]const u8{ "url = \"v2\"\n", "url = \"v3\"\n" }, [_][]const u8{ "ours one", "ours two" }) |data, msg| {
        try cwd.writeFile(sys.io, .{ .sub_path = file, .data = data });
        const ad = try run(sys, dir, &.{ "git", "add", "-A" });
        free(sys, ad);
        const cm = try run(sys, dir, &.{ "git", "commit", "-q", "-m", msg });
        free(sys, cm);
    }
    try testing.expectEqual(remote_url.NetOutcome.ok, fetch_remote(sys, dir, "origin"));

    var buf: [4096]u8 = undefined;
    const log = range_log(sys, dir, "origin", main, main, &buf);
    var ours: usize = 0;
    var theirs: usize = 0;
    var it = std.mem.splitScalar(u8, log, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        if (rec[0] == '<') theirs += 1 else ours += 1;
        if (rec[0] == '<') try testing.expect(std.mem.indexOf(u8, rec, "\x1fSam\x1ftheirs ") != null);
    }
    try testing.expectEqual(@as(usize, 2), ours);
    try testing.expectEqual(@as(usize, 1), theirs);

    // The same standing, per remote, with when it was fetched.
    var sb: [512]u8 = undefined;
    const standing = remote_status(sys, dir, &sb);
    try testing.expect(std.mem.startsWith(u8, standing, "origin\x1f2\x1f1\x1f"));
    const when = std.mem.trim(u8, standing[std.mem.lastIndexOfScalar(u8, standing, 0x1f).? + 1 ..], "\n");
    try testing.expect((std.fmt.parseInt(i64, when, 10) catch 0) > 0);

    // A branch not on the remote yet: its own commit only.
    {
        const b = try run(sys, dir, &.{ "git", "switch", "-q", "-c", "feature/x" });
        free(sys, b);
    }
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"v4\"\n" });
    {
        const ad = try run(sys, dir, &.{ "git", "add", "-A" });
        free(sys, ad);
        const cm = try run(sys, dir, &.{ "git", "commit", "-q", "-m", "feature work" });
        free(sys, cm);
    }
    const unpushed = range_log(sys, dir, "origin", "feature/x", "", &buf);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, unpushed, "\x1fTess\x1f"));
    try testing.expect(std.mem.indexOf(u8, unpushed, "feature work") != null);

    try testing.expectEqualStrings("", range_log(sys, dir, "-x", main, main, &buf));
    try testing.expectEqualStrings("", range_log(sys, dir, "origin", "--all", main, &buf));
    try testing.expectEqualStrings("", range_log(sys, dir, "origin", main, "a..b", &buf));
}

fn test_git(sys: Sys, dir: []const u8, argv: []const []const u8) !void {
    const r = try run(sys, dir, argv);
    defer free(sys, r);
    if (!ok(r.term)) return error.GitFailed;
}

fn test_read(sys: Sys, path: []const u8, buf: []u8) ![]const u8 {
    const data = try std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, .limited(4096));
    defer sys.gpa.free(data);
    @memcpy(buf[0..data.len], data);
    return buf[0..data.len];
}

test "a pull whose autostash clashes keeps the changes in the stash and leaves no markers; sync won't commit a conflict" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-pull-autostash", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    var barebuf: [80]u8 = undefined;
    const bare = std.fmt.bufPrint(&barebuf, "{s}-bare", .{dir}) catch unreachable;
    defer cwd.deleteTree(sys.io, bare) catch {};
    var otherbuf: [80]u8 = undefined;
    const other = std.fmt.bufPrint(&otherbuf, "{s}-other", .{dir}) catch unreachable;
    defer cwd.deleteTree(sys.io, other) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try test_git(sys, dir, &.{ "git", "config", "user.name", "T" });
    try test_git(sys, dir, &.{ "git", "config", "user.email", "t@dover.local" });
    var pb: [128]u8 = undefined;
    const file = try std.fmt.bufPrint(&pb, "{s}/r.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"v1\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    const main = status(sys, dir).?.branch();
    try test_git(sys, ".", &.{ "git", "init", "-q", "--bare", bare });
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try cwd.realPathFile(sys.io, bare, &abs_buf);
    try testing.expectEqual(RemoteOutcome.done, remote_add(sys, dir, "origin", abs_buf[0..abs_len]));
    try testing.expectEqual(remote_url.NetOutcome.ok, push_branch(sys, dir, "origin", main, true));
    try test_git(sys, ".", &.{ "git", "clone", "-q", bare, other });
    try test_git(sys, other, &.{ "git", "config", "user.name", "S" });
    try test_git(sys, other, &.{ "git", "config", "user.email", "s@dover.local" });
    var ob: [128]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&ob, "{s}/r.toml", .{other}), .data = "url = \"theirs\"\n" });
    try test_git(sys, other, &.{ "git", "commit", "-q", "-am", "theirs" });
    try test_git(sys, other, &.{ "git", "push", "-q" });

    // Mine, uncommitted, on the same line; plus an untracked file of mine.
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"mine\"\n" });
    var ub: [128]u8 = undefined;
    const untracked = try std.fmt.bufPrint(&ub, "{s}/u.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = untracked, .data = "u = 1\n" });
    try testing.expectEqual(remote_url.NetOutcome.stashed, pull_branch(sys, dir, "origin", main));
    try testing.expect(!has_unmerged(sys, dir));
    var rb: [256]u8 = undefined;
    try testing.expectEqualStrings("url = \"theirs\"\n", try test_read(sys, file, &rb));
    try testing.expectEqualStrings("u = 1\n", try test_read(sys, untracked, &rb));
    var sb: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, stash_list(sys, dir, &sb), "autostash") != null);
    try testing.expect(std.mem.indexOf(u8, stash_show(sys, dir, "stash@{0}", &sb), "mine") != null);

    // A conflict left in the tree by hand: sync and commit refuse it and commit nothing.
    try testing.expectEqual(StashOutcome.dirty, stash_apply(sys, dir, "stash@{0}", top_id(sys, dir), false));
    var head_buf: [64]u8 = undefined;
    const head_before = try testing.allocator.dupe(u8, capture(sys, dir, &.{ "git", "rev-parse", "HEAD" }, &head_buf));
    defer testing.allocator.free(head_before);
    try cwd.deleteFile(sys.io, untracked);
    const r = try run(sys, dir, &.{ "git", "stash", "apply", "stash@{0}" });
    free(sys, r);
    try testing.expect(has_unmerged(sys, dir));
    try testing.expectEqual(Outcome.conflict, sync(sys, dir));
    try testing.expectEqual(CommitOutcome.failed, commit_paths(sys, dir, "r.toml", "m"));
    try testing.expectEqualStrings(head_before, capture(sys, dir, &.{ "git", "rev-parse", "HEAD" }, &head_buf));
}

test "a stash applied where it clashes leaves the tree as it was and keeps the stash" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-apply-clash", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try test_git(sys, dir, &.{ "git", "config", "user.name", "T" });
    try test_git(sys, dir, &.{ "git", "config", "user.email", "t@dover.local" });
    var pb: [128]u8 = undefined;
    const file = try std.fmt.bufPrint(&pb, "{s}/r.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"v1\"\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    const main = try testing.allocator.dupe(u8, status(sys, dir).?.branch());
    defer testing.allocator.free(main);
    try test_git(sys, dir, &.{ "git", "switch", "-q", "-c", "other" });
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"other\"\n" });
    try test_git(sys, dir, &.{ "git", "commit", "-q", "-am", "other" });
    try test_git(sys, dir, &.{ "git", "switch", "-q", main });
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "url = \"mine\"\n" });
    var nb: [128]u8 = undefined;
    const added = try std.fmt.bufPrint(&nb, "{s}/new.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = added, .data = "n = 1\n" });
    try testing.expectEqual(StashOutcome.done, stash_push(sys, dir, "on main"));
    try test_git(sys, dir, &.{ "git", "switch", "-q", "other" });

    for ([_]bool{ false, true }) |drop| {
        try testing.expectEqual(StashOutcome.conflict, stash_apply(sys, dir, "stash@{0}", top_id(sys, dir), drop));
        try testing.expect(!has_unmerged(sys, dir));
        try testing.expect(!status(sys, dir).?.dirty);
        var rb: [256]u8 = undefined;
        try testing.expectEqualStrings("url = \"other\"\n", try test_read(sys, file, &rb));
        try testing.expectError(error.FileNotFound, test_read(sys, added, &rb));
        var sb: [512]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, stash_list(sys, dir, &sb), "on main") != null);
    }
}

test "file_log names a request's path in each commit and its parent's, so a rename reads both sides" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-log-rename", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try test_git(sys, dir, &.{ "git", "config", "user.name", "T" });
    try test_git(sys, dir, &.{ "git", "config", "user.email", "t@dover.local" });
    var pb: [128]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/r.toml", .{dir}), .data = "id = \"r\"\nname = \"Old\"\nurl = \"v1\"\n" });
    try test_git(sys, dir, &.{ "git", "add", "-A" });
    try test_git(sys, dir, &.{ "git", "commit", "-q", "-m", "first" });
    try test_git(sys, dir, &.{ "git", "mv", "r.toml", "s.toml" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/s.toml", .{dir}), .data = "id = \"r\"\nname = \"Old\"\nurl = \"v2\"\n" });
    try test_git(sys, dir, &.{ "git", "add", "-A" });
    try test_git(sys, dir, &.{ "git", "commit", "-q", "-m", "rename \x1e and move" });

    var buf: [2048]u8 = undefined;
    const log = file_log(sys, dir, "s.toml", &buf);
    var f = std.mem.splitScalar(u8, log, 0);
    const id = f.next().?;
    _ = f.next().?;
    try testing.expectEqualStrings("T", f.next().?);
    try testing.expectEqualStrings("rename \x1e and move", f.next().?);
    try testing.expectEqualStrings("s.toml", f.next().?);
    try testing.expectEqualStrings("r.toml", f.next().?);
    var parent_buf: [48]u8 = undefined;
    const parent = try std.fmt.bufPrint(&parent_buf, "{s}^", .{id});
    var shown: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, show_at(sys, dir, parent, "r.toml", &shown), "v1") != null);
    _ = f.next().?;
    _ = f.next().?;
    _ = f.next().?;
    try testing.expectEqualStrings("first", f.next().?);
    try testing.expectEqualStrings("r.toml", f.next().?);
}

test "a workspace below its repository's root reads its changes and versions by its own paths" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var rootbuf: [64]u8 = undefined;
    const root = test_dir.path(sys.io, "dover-git-sub-root", &rootbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, root);
    defer cwd.deleteTree(sys.io, root) catch {};
    var dirbuf: [96]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dirbuf, "{s}/team/ws", .{root});
    try cwd.createDirPath(sys.io, dir);
    test_git(sys, root, &.{ "git", "init", "-q" }) catch return;
    try test_git(sys, root, &.{ "git", "config", "user.name", "T" });
    try test_git(sys, root, &.{ "git", "config", "user.email", "t@dover.local" });
    var pb: [160]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/outside.toml", .{root}), .data = "x = 1\n" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/r.toml", .{dir}), .data = "id = \"r\"\nname = \"R\"\nurl = \"v1\"\n" });
    try test_git(sys, root, &.{ "git", "add", "-A" });
    try test_git(sys, root, &.{ "git", "commit", "-q", "-m", "first" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/r.toml", .{dir}), .data = "id = \"r\"\nname = \"R\"\nurl = \"v2\"\n" });
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/outside.toml", .{root}), .data = "x = 2\n" });

    const store = try testing.allocator.create(changes.Store);
    defer testing.allocator.destroy(store);
    var list: changes.List = .{ .store = store };
    try testing.expect(uncommitted(sys, dir, &list));
    try testing.expectEqual(@as(u16, 1), list.len); // the file outside the workspace isn't its
    try testing.expectEqualStrings("r.toml", list.path(&list.slice()[0]));
    var buf: [1024]u8 = undefined;
    const log = file_log(sys, dir, "r.toml", &buf);
    var f = std.mem.splitScalar(u8, log, 0);
    const id = f.next().?;
    for (0..3) |_| _ = f.next().?;
    try testing.expectEqualStrings("r.toml", f.next().?);
    var shown: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, show_at(sys, dir, id, "r.toml", &shown), "v1") != null);
}

test "commit_paths takes each path literally, never as a pattern" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // a file name can't hold ? or * there
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-literal", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try test_git(sys, dir, &.{ "git", "config", "user.name", "T" });
    try test_git(sys, dir, &.{ "git", "config", "user.email", "t@dover.local" });
    var pb: [128]u8 = undefined;
    try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/base.toml", .{dir}), .data = "x = 1\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    for ([_][]const u8{ "a?.toml", "a1.toml", "ab.toml" }) |name| {
        try cwd.writeFile(sys.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name }), .data = "n = 1\n" });
    }
    try testing.expectEqual(CommitOutcome.done, commit_paths(sys, dir, "a?.toml\n", "only the one"));
    const store = try testing.allocator.create(changes.Store);
    defer testing.allocator.destroy(store);
    var list: changes.List = .{ .store = store };
    try testing.expect(uncommitted(sys, dir, &list));
    try testing.expectEqual(@as(u16, 2), list.len); // a1 and ab stay uncommitted
    var sb: [256]u8 = undefined;
    try testing.expectEqualStrings("", capture(sys, dir, &.{ "git", "diff", "--cached", "--name-only" }, &sb)); // and unstaged
    try testing.expectEqualStrings("a?.toml\n", capture(sys, dir, &.{ "git", "show", "--name-only", "--format=" }, &sb));
}

// The newest stash's commit id, for tests that act on it.
var top_id_buf: [64]u8 = undefined;
fn top_id(sys: Sys, dir: []const u8) []const u8 {
    return std.mem.trim(u8, capture(sys, dir, &.{ "git", "rev-parse", "-q", "--verify", "refs/stash" }, &top_id_buf), " \r\n");
}

test "a stash is acted on only while its place still holds the same commit" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-git-stash-id", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(sys.io, dir);
    defer cwd.deleteTree(sys.io, dir) catch {};
    init_repo(sys, dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try test_git(sys, dir, &.{ "git", "config", "user.name", "T" });
    try test_git(sys, dir, &.{ "git", "config", "user.email", "t@dover.local" });
    var pb: [128]u8 = undefined;
    const file = try std.fmt.bufPrint(&pb, "{s}/r.toml", .{dir});
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "v = 0\n" });
    try testing.expectEqual(Outcome.committed, sync(sys, dir));
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "v = 1\n" });
    try testing.expectEqual(StashOutcome.done, stash_push(sys, dir, "first"));
    var first_buf: [64]u8 = undefined;
    const first = try std.fmt.bufPrint(&first_buf, "{s}", .{top_id(sys, dir)});
    try cwd.writeFile(sys.io, .{ .sub_path = file, .data = "v = 2\n" });
    try testing.expectEqual(StashOutcome.done, stash_push(sys, dir, "second"));
    // stash@{0} is now the second one: an action meant for the first is refused.
    try testing.expectEqual(StashOutcome.invalid, stash_drop(sys, dir, "stash@{0}", first));
    try testing.expectEqual(StashOutcome.invalid, stash_apply(sys, dir, "stash@{0}", first, true));
    var lb: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, stash_list(sys, dir, &lb), "second") != null);
    try testing.expectEqual(StashOutcome.done, stash_drop(sys, dir, "stash@{1}", first));
    try testing.expect(std.mem.indexOf(u8, stash_list(sys, dir, &lb), "first") == null);
}
