const std = @import("std");

// Branch names and the branch list, as plain data: what git prints, parsed, and what a person
// types, checked. No git runs here; git.zig feeds the text in.

pub const NAME_MAX = 200;
pub const BRANCH_MAX = 256;

pub const Branch = struct {
    // "feature" for a local branch, "origin/feature" for a remote one.
    name_buf: [NAME_MAX]u8 = undefined,
    name_len: u8 = 0,
    // For a remote branch, the length of its remote's name at the front of `name`; 0 when local.
    remote_len: u8 = 0,
    current: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
    // Its upstream was deleted on the remote.
    gone: bool = false,
    // Unix seconds of its last commit; 0 when git gave none.
    committed_s: i64 = 0,
    // A local branch with an upstream set.
    has_upstream: bool = false,
    // A remote branch a local one already has the name of: picking it would land on that local
    // branch, so the picker leaves it out, while a pull still offers it.
    shadowed: bool = false,

    pub fn name(self: *const Branch) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn is_remote(self: *const Branch) bool {
        return self.remote_len > 0;
    }

    pub fn remote(self: *const Branch) []const u8 {
        return self.name_buf[0..self.remote_len];
    }

    // The branch name without its remote: what a local branch made from it is called.
    pub fn short(self: *const Branch) []const u8 {
        if (self.remote_len == 0) return self.name();
        std.debug.assert(self.name_len > self.remote_len + 1);
        return self.name_buf[self.remote_len + 1 .. self.name_len];
    }
};

pub const List = struct {
    items: [BRANCH_MAX]Branch = undefined,
    len: u16 = 0,
    // More refs than fit: the rest were left out.
    truncated: bool = false,
    // How many branches the repository has, listed or not.
    total: u32 = 0,

    pub fn slice(self: *const List) []const Branch {
        return self.items[0..self.len];
    }

    pub fn current(self: *const List) ?*const Branch {
        for (self.slice()) |*b| if (b.current) return b;
        return null;
    }

    pub fn find_local(self: *const List, name: []const u8) ?*const Branch {
        for (self.slice()) |*b| {
            if (!b.is_remote() and std.mem.eql(u8, b.name(), name)) return b;
        }
        return null;
    }
};

// The for-each-ref format parse() reads: HEAD marker, full ref name, symref target, upstream
// tracking ("ahead 2, behind 1", "gone" or empty), last commit time in unix seconds, upstream
// ref (empty for none), tab-separated. Tabs can't occur in a ref name.
pub const FORMAT = "--format=%(HEAD)%09%(refname)%09%(symref)%09%(upstream:track,nobracket)%09%(committerdate:unix)%09%(upstream)";

// Fill `out` from for-each-ref output (in git's order) and the `git remote` listing. Remote HEAD
// aliases are skipped; a remote branch a local one already has the name of is kept and marked
// shadowed.
pub fn parse(out: *List, refs_text: []const u8, remotes_text: []const u8) void {
    out.len = 0;
    out.truncated = false;
    append(out, refs_text, remotes_text, false);
    mark_shadowed(out);
    out.total = out.len;
}

// The same from separate listings, so the list's room goes first to the current branch, then to
// local branches, and only what is left to remote ones.
pub fn parse_parts(out: *List, current: []const u8, locals: []const u8, remote_refs: []const u8, remotes_text: []const u8) void {
    out.len = 0;
    out.truncated = false;
    append(out, current, remotes_text, true);
    append(out, locals, remotes_text, false);
    append(out, remote_refs, remotes_text, false);
    mark_shadowed(out);
}

fn append(out: *List, refs_text: []const u8, remotes_text: []const u8, only_current: bool) void {
    var it = std.mem.splitScalar(u8, refs_text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        var f = std.mem.splitScalar(u8, line, '\t');
        const head = f.next() orelse continue;
        const ref = f.next() orelse continue;
        const symref = f.next() orelse "";
        const track = f.next() orelse "";
        const when = f.next() orelse "";
        const upstream = f.next() orelse "";
        if (symref.len > 0) continue;
        const is_current = std.mem.eql(u8, head, "*");
        if (only_current and !is_current) continue;
        var b: Branch = .{};
        if (std.mem.startsWith(u8, ref, "refs/heads/")) {
            if (!set_name(&b, ref["refs/heads/".len..])) continue;
            b.current = is_current;
        } else if (std.mem.startsWith(u8, ref, "refs/remotes/")) {
            const rest = ref["refs/remotes/".len..];
            const rlen = remote_prefix(rest, remotes_text);
            if (rlen == 0 or rlen + 1 >= rest.len) continue;
            if (!set_name(&b, rest)) continue;
            b.remote_len = @intCast(rlen);
        } else continue;
        if (contains(out, &b)) continue;
        parse_track(&b, track);
        b.committed_s = std.fmt.parseInt(i64, when, 10) catch 0;
        b.has_upstream = upstream.len > 0;
        if (out.len == BRANCH_MAX) {
            out.truncated = true;
            return;
        }
        out.items[out.len] = b;
        out.len += 1;
    }
}

fn contains(list: *const List, b: *const Branch) bool {
    for (list.slice()) |*x| {
        if (x.is_remote() == b.is_remote() and std.mem.eql(u8, x.name(), b.name())) return true;
    }
    return false;
}

// The for-each-ref lines whose ref name holds `query` (any case), into `a`; "" when none or out
// of memory.
pub fn matching(a: std.mem.Allocator, refs_text: []const u8, query: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, refs_text, '\n');
    while (it.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        _ = f.next() orelse continue;
        const ref = f.next() orelse continue;
        const short = if (std.mem.startsWith(u8, ref, "refs/heads/")) ref["refs/heads/".len..] else if (std.mem.startsWith(u8, ref, "refs/remotes/")) ref["refs/remotes/".len..] else ref;
        if (std.ascii.findIgnoreCase(short, query) == null) continue;
        out.appendSlice(a, line) catch return "";
        out.append(a, '\n') catch return "";
    }
    return out.items;
}

// How many refs a `for-each-ref --format=%(symref)` listing names that are branches, not aliases.
pub fn count_branches(listing: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, listing, '\n');
    while (it.next()) |line| {
        if (it.peek() == null and line.len == 0) break; // the newline that ends the last line
        if (std.mem.trim(u8, line, "\r").len == 0) n += 1;
    }
    return n;
}

// Whether `git --version` output names at least major.minor.
pub fn version_at_least(text: []const u8, major: u32, minor: u32) bool {
    const pre = "git version ";
    const at = std.mem.indexOf(u8, text, pre) orelse return true;
    var parts = std.mem.splitScalar(u8, text[at + pre.len ..], '.');
    const ma = std.fmt.parseInt(u32, parts.next() orelse return true, 10) catch return true;
    const mi_text = parts.next() orelse return true;
    var end: usize = 0;
    while (end < mi_text.len and std.ascii.isDigit(mi_text[end])) end += 1;
    const mi = std.fmt.parseInt(u32, mi_text[0..end], 10) catch return true;
    return ma > major or (ma == major and mi >= minor);
}

fn set_name(b: *Branch, name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_MAX) return false;
    @memcpy(b.name_buf[0..name.len], name);
    b.name_len = @intCast(name.len);
    return true;
}

// The longest remote name `rest` starts with followed by '/'; remote names may hold slashes.
fn remote_prefix(rest: []const u8, remotes_text: []const u8) usize {
    var best: usize = 0;
    var it = std.mem.splitScalar(u8, remotes_text, '\n');
    while (it.next()) |raw| {
        const r = std.mem.trim(u8, raw, " \r");
        if (r.len == 0 or r.len <= best or r.len >= rest.len) continue;
        if (std.mem.startsWith(u8, rest, r) and rest[r.len] == '/') best = r.len;
    }
    return best;
}

fn parse_track(b: *Branch, track: []const u8) void {
    if (std.mem.eql(u8, track, "gone")) {
        b.gone = true;
        return;
    }
    var parts = std.mem.splitSequence(u8, track, ", ");
    while (parts.next()) |p| {
        if (std.mem.startsWith(u8, p, "ahead ")) b.ahead = std.fmt.parseInt(u32, p["ahead ".len..], 10) catch 0;
        if (std.mem.startsWith(u8, p, "behind ")) b.behind = std.fmt.parseInt(u32, p["behind ".len..], 10) catch 0;
    }
}

fn mark_shadowed(list: *List) void {
    for (list.items[0..list.len]) |*b| {
        b.shadowed = b.is_remote() and list.find_local(b.short()) != null;
    }
}

// Why `name` can't be a branch, in words for the person typing it; null when it can. Follows
// git check-ref-format --branch, which still runs before anything is created, and also refuses
// a leading dash so a name can never read as an option.
pub fn name_problem(name: []const u8) ?[]const u8 {
    if (name.len == 0) return "Enter a branch name.";
    if (name.len > NAME_MAX) return "That name is too long.";
    if (name[0] == '-') return "A branch name can't start with a dash.";
    if (std.mem.eql(u8, name, "@") or std.mem.eql(u8, name, "HEAD")) return "That name is reserved by Git.";
    for (name) |c| {
        if (c == ' ' or c == '\t') return "Use dashes instead of spaces.";
        if (c < 0x20 or c == 0x7f) return "A branch name can't contain control characters.";
        if (std.mem.indexOfScalar(u8, "~^:?*[\\", c) != null) return "A branch name can't contain ~ ^ : ? * [ or a backslash.";
    }
    if (std.mem.indexOf(u8, name, "..") != null) return "A branch name can't contain two dots in a row.";
    if (std.mem.indexOf(u8, name, "@{") != null) return "A branch name can't contain @{.";
    if (name[0] == '/' or name[name.len - 1] == '/' or std.mem.indexOf(u8, name, "//") != null)
        return "Slashes separate parts of the name, and no part can be empty.";
    if (name[name.len - 1] == '.') return "A branch name can't end with a dot.";
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |p| {
        std.debug.assert(p.len > 0);
        if (p[0] == '.') return "No part of the name can start with a dot.";
        if (std.mem.endsWith(u8, p, ".lock")) return "No part of the name can end with .lock.";
    }
    return null;
}

pub const SwitchOutcome = enum {
    switched,
    // Uncommitted changes touch files that differ on the target: git refused and changed nothing.
    would_overwrite,
    exists,
    not_found,
    invalid_name,
    // This machine's git predates the commands Dover uses.
    old_git,
    busy,
    failed,
};

// What a failed `git switch` said, as an outcome.
pub fn classify_switch(stderr: []const u8) SwitchOutcome {
    const has = struct {
        fn f(hay: []const u8, needles: []const []const u8) bool {
            for (needles) |n| if (std.mem.indexOf(u8, hay, n) != null) return true;
            return false;
        }
    }.f;
    if (has(stderr, &.{ "unknown option", "is not a git command", "unknown switch" })) return .old_git;
    if (has(stderr, &.{ "would be overwritten", "commit your changes or stash them", "would be removed by checkout" })) return .would_overwrite;
    if (has(stderr, &.{"already exists"})) return .exists;
    if (has(stderr, &.{ "not a valid branch name", "is not a valid branch name" })) return .invalid_name;
    if (has(stderr, &.{ "invalid reference", "did not match any", "not a commit", "unknown revision" })) return .not_found;
    return .failed;
}

// How long ago `then` was, as a short label ("just now", "5m ago", "2h ago", "3d ago", "4w ago",
// "5mo ago", "2y ago"), into `buf`; "" for no time or one in the future past a minute's skew.
pub fn age(now_s: i64, then_s: i64, buf: []u8) []const u8 {
    if (then_s <= 0) return "";
    const d = now_s - then_s;
    if (d < -60) return "";
    if (d < 60) return "just now";
    const steps = [_]struct { secs: i64, unit: []const u8 }{
        .{ .secs = 365 * 86400, .unit = "y" },
        .{ .secs = 30 * 86400, .unit = "mo" },
        .{ .secs = 7 * 86400, .unit = "w" },
        .{ .secs = 86400, .unit = "d" },
        .{ .secs = 3600, .unit = "h" },
        .{ .secs = 60, .unit = "m" },
    };
    for (steps) |st| {
        if (d >= st.secs) return std.fmt.bufPrint(buf, "{d}{s} ago", .{ @divTrunc(d, st.secs), st.unit }) catch "";
    }
    unreachable;
}

pub const Step = enum { stay, switch_now, ask_bring_changes };

// What picking a branch does: nothing for the branch you're on, a straight switch on a clean
// tree, and a question first when uncommitted changes would come along.
pub fn plan(target_is_current: bool, dirty: bool) Step {
    if (target_is_current) return .stay;
    return if (dirty) .ask_bring_changes else .switch_now;
}

// Branches whose name holds `query`, case-insensitively, in list order, into `out`.
pub fn filter(list: *const List, query: []const u8, out: []u16) []u16 {
    var n: usize = 0;
    for (list.slice(), 0..) |*b, i| {
        if (n == out.len) break;
        if (query.len > 0 and std.ascii.findIgnoreCase(b.name(), query) == null) continue;
        out[n] = @intCast(i);
        n += 1;
    }
    return out[0..n];
}

const testing = std.testing;

test "name_problem accepts ordinary names" {
    for ([_][]const u8{ "main", "feature/login", "fix-42", "release/2.0", "a.b", "user@host", "x_y" }) |n| {
        try testing.expectEqual(@as(?[]const u8, null), name_problem(n));
    }
}

test "name_problem refuses what git refuses, and a leading dash" {
    for ([_][]const u8{
        "",       "-f",     "--force", "@",  "HEAD", "a b",  "a\tb",   "a~1",
        "a^",     "a:b",    "a?",      "a*", "a[b",  "a\\b", "a..b",   "a@{1}",
        "/a",     "a/",     "a//b",    "a.", ".a",   "a/.b", "a.lock", "a/b.lock/c",
        "a\x01b", "a\x7fb",
    }) |n| {
        if (name_problem(n) == null) {
            std.debug.print("accepted: \"{s}\"\n", .{n});
            return error.TestUnexpectedResult;
        }
    }
    var long: [NAME_MAX + 1]u8 = @splat('a');
    try testing.expect(name_problem(&long) != null);
    try testing.expect(name_problem(long[0..NAME_MAX]) == null);
}

test "parse reads local and remote branches, current and tracking" {
    const refs_text =
        "*\trefs/heads/main\t\tahead 2, behind 1\t1765000000\trefs/remotes/origin/main\n" ++
        " \trefs/heads/feature/x\t\t\n" ++
        " \trefs/heads/old\t\tgone\n" ++
        " \trefs/remotes/origin/HEAD\trefs/remotes/origin/main\t\n" ++
        " \trefs/remotes/origin/main\t\t\n" ++
        " \trefs/remotes/origin/topic\t\t\n" ++
        " \trefs/remotes/team/upstream/rel\t\t\n";
    var list: List = .{};
    parse(&list, refs_text, "origin\nteam\nteam/upstream\n"); // the longest remote name wins
    try testing.expectEqual(@as(u16, 6), list.len);
    const s = list.slice();
    try testing.expectEqualStrings("main", s[0].name());
    try testing.expect(s[0].current);
    try testing.expectEqual(@as(u32, 2), s[0].ahead);
    try testing.expectEqual(@as(u32, 1), s[0].behind);
    try testing.expectEqual(@as(i64, 1765000000), s[0].committed_s);
    try testing.expectEqual(@as(i64, 0), s[1].committed_s);
    try testing.expect(s[0].has_upstream);
    try testing.expect(!s[1].has_upstream);
    try testing.expectEqualStrings("feature/x", s[1].name());
    try testing.expect(!s[1].current);
    try testing.expectEqual(@as(u32, 0), s[1].ahead);
    try testing.expect(s[2].gone);
    // origin/HEAD is an alias; origin/main is kept but shadowed by the local main.
    try testing.expectEqualStrings("origin/main", s[3].name());
    try testing.expect(s[3].shadowed);
    try testing.expectEqualStrings("origin/topic", s[4].name());
    try testing.expect(s[4].is_remote());
    try testing.expect(!s[4].shadowed);
    try testing.expect(!s[0].shadowed);
    try testing.expectEqualStrings("origin", s[4].remote());
    try testing.expectEqualStrings("topic", s[4].short());
    try testing.expectEqualStrings("team/upstream", s[5].remote());
    try testing.expectEqualStrings("rel", s[5].short());
    try testing.expectEqualStrings("main", list.current().?.name());
}

test "parse skips a remote ref no listed remote owns, and caps the list" {
    var list: List = .{};
    parse(&list, " \trefs/remotes/gone/x\t\t\n \trefs/tags/v1\t\t\n", "origin\n");
    try testing.expectEqual(@as(u16, 0), list.len);
    try testing.expect(list.current() == null);

    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..BRANCH_MAX + 3) |i| {
        try big.print(testing.allocator, " \trefs/heads/b{d}\t\t\n", .{i});
    }
    parse(&list, big.items, "");
    try testing.expectEqual(@as(u16, BRANCH_MAX), list.len);
    try testing.expect(list.truncated);
}

test "parse_parts gives the room to the current branch, then local, then remote" {
    var list: List = .{};
    var locals: std.ArrayList(u8) = .empty;
    defer locals.deinit(testing.allocator);
    for (0..BRANCH_MAX - 2) |i| try locals.print(testing.allocator, " \trefs/heads/b{d}\t\t\t\t\n", .{i});
    const remote_refs = " \trefs/remotes/origin/r1\t\t\t\t\n \trefs/remotes/origin/r2\t\t\t\t\n \trefs/remotes/origin/r3\t\t\t\t\n";
    // The current branch is older than every listed local one: the locals listing left it out.
    parse_parts(&list, " \trefs/heads/b0\t\t\t\t\n*\trefs/heads/old\t\t\t\t\n", locals.items, remote_refs, "origin\n");
    try testing.expectEqual(@as(u16, BRANCH_MAX), list.len);
    try testing.expect(list.truncated);
    try testing.expectEqualStrings("old", list.slice()[0].name());
    try testing.expect(list.slice()[0].current);
    try testing.expectEqualStrings("b0", list.slice()[1].name()); // listed once
    try testing.expectEqualStrings("origin/r1", list.slice()[BRANCH_MAX - 1].name());
    try testing.expect(list.current() != null);
}

test "matching keeps the lines whose branch name holds the query" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = " \trefs/heads/Feature/Login\t\t\t\t\n \trefs/heads/main\t\t\t\t\n \trefs/remotes/origin/hotfix/LOGIN\t\t\t\t\n";
    const got = matching(arena.allocator(), text, "login");
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, got, "\n"));
    try testing.expect(std.mem.indexOf(u8, got, "main") == null);
    // The "refs/heads/" prefix itself never matches.
    try testing.expectEqual(@as(usize, 0), matching(arena.allocator(), text, "heads").len);
}

test "count_branches leaves aliases out" {
    try testing.expectEqual(@as(usize, 3), count_branches("\n\nrefs/remotes/origin/main\n\n"));
    try testing.expectEqual(@as(usize, 0), count_branches(""));
    try testing.expectEqual(@as(usize, 1), count_branches("\n"));
}

test "version_at_least" {
    try testing.expect(version_at_least("git version 2.54.0 (Apple Git-157)\n", 2, 24));
    try testing.expect(version_at_least("git version 2.24.0.windows.1\n", 2, 24));
    try testing.expect(version_at_least("git version 3.0.0\n", 2, 24));
    try testing.expect(!version_at_least("git version 2.23.4\n", 2, 24));
    try testing.expect(!version_at_least("git version 1.9.1\n", 2, 24));
    try testing.expect(version_at_least("garbage", 2, 24));
}

test "classify_switch reads git's refusals" {
    try testing.expectEqual(SwitchOutcome.old_git, classify_switch("git: 'switch' is not a git command. See 'git --help'.\n"));
    try testing.expectEqual(SwitchOutcome.old_git, classify_switch("error: unknown option `end-of-options'\n"));
    try testing.expectEqual(SwitchOutcome.would_overwrite, classify_switch(
        "error: Your local changes to the following files would be overwritten by checkout:\n\tr.toml\nPlease commit your changes or stash them before you switch branches.\nAborting\n",
    ));
    try testing.expectEqual(SwitchOutcome.exists, classify_switch("fatal: a branch named 'x' already exists\n"));
    try testing.expectEqual(SwitchOutcome.not_found, classify_switch("fatal: invalid reference: nope\n"));
    try testing.expectEqual(SwitchOutcome.invalid_name, classify_switch("fatal: 'a..b' is not a valid branch name\n"));
    try testing.expectEqual(SwitchOutcome.failed, classify_switch("fatal: something else\n"));
}

test "age reads as the largest whole unit" {
    var buf: [16]u8 = undefined;
    const now: i64 = 2_000_000_000;
    try testing.expectEqualStrings("", age(now, 0, &buf));
    try testing.expectEqualStrings("", age(now, now + 3600, &buf));
    try testing.expectEqualStrings("just now", age(now, now + 30, &buf));
    try testing.expectEqualStrings("just now", age(now, now - 59, &buf));
    try testing.expectEqualStrings("1m ago", age(now, now - 60, &buf));
    try testing.expectEqualStrings("59m ago", age(now, now - 3599, &buf));
    try testing.expectEqualStrings("2h ago", age(now, now - 2 * 3600 - 5, &buf));
    try testing.expectEqualStrings("3d ago", age(now, now - 3 * 86400, &buf));
    try testing.expectEqualStrings("2w ago", age(now, now - 15 * 86400, &buf));
    try testing.expectEqualStrings("5mo ago", age(now, now - 150 * 86400, &buf));
    try testing.expectEqualStrings("2y ago", age(now, now - 800 * 86400, &buf));
}

test "plan asks before bringing changes, and stays on the current branch" {
    try testing.expectEqual(Step.stay, plan(true, true));
    try testing.expectEqual(Step.stay, plan(true, false));
    try testing.expectEqual(Step.switch_now, plan(false, false));
    try testing.expectEqual(Step.ask_bring_changes, plan(false, true));
}

test "filter matches any part of the name, ignoring case" {
    var list: List = .{};
    parse(&list, "*\trefs/heads/main\t\t\n \trefs/heads/Feature/Login\t\t\n \trefs/heads/fix\t\t\n", "");
    var buf: [8]u16 = undefined;
    try testing.expectEqual(@as(usize, 3), filter(&list, "", &buf).len);
    const hits = filter(&list, "LOG", &buf);
    try testing.expectEqual(@as(usize, 1), hits.len);
    try testing.expectEqual(@as(u16, 1), hits[0]);
    try testing.expectEqual(@as(usize, 2), filter(&list, "in", &buf).len);
    var one: [1]u16 = undefined;
    try testing.expectEqual(@as(usize, 1), filter(&list, "", &one).len);
}
