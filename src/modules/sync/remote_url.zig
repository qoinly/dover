const std = @import("std");

// Remote names and URLs as a person types them, checked before git ever sees them, and what a
// network git command's output says went wrong. Pure; git.zig runs the commands.

pub const URL_MAX = 512;
pub const NAME_MAX = 64;

pub const Kind = enum { https, ssh, local };

// How Dover would reach `url`, or null when it isn't one Dover takes.
pub fn kind(url: []const u8) ?Kind {
    if (url_problem(url) != null) return null;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return .https;
    if (std.ascii.startsWithIgnoreCase(url, "ssh://")) return .ssh;
    if (is_local(url)) return .local;
    return .ssh; // user@host:path
}

fn is_local(url: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(url, "file:///")) return true;
    if (url[0] == '/') return true;
    // A Windows drive path: C:\ or C:/.
    return url.len >= 3 and std.ascii.isAlphabetic(url[0]) and url[1] == ':' and (url[2] == '\\' or url[2] == '/');
}

// Why `url` can't be a remote, in words for the person typing it; null when it can. Takes HTTPS,
// SSH (ssh:// or user@host:path) and a folder on this computer; never a password in the URL, so
// credentials stay with git's own helpers and never land in the repository's config.
pub fn url_problem(url: []const u8) ?[]const u8 {
    if (url.len == 0) return "Enter the remote's URL.";
    if (url.len > URL_MAX) return "That URL is too long.";
    if (url[0] == '-') return "A URL can't start with a dash.";
    // A folder's name may hold spaces (C:\Users\Ada Lovelace\repos); a URL's can't.
    const folder = is_local(url);
    for (url) |c| {
        if (c < ' ' or c == 0x7f or (c == ' ' and !folder)) return "A URL can't contain spaces or control characters.";
    }
    if (std.mem.indexOf(u8, url, "::") != null) return "Dover connects over HTTPS, SSH or to a folder on this computer.";
    if (std.ascii.startsWithIgnoreCase(url, "http://")) return "Use https:// so nothing you send travels unencrypted.";
    if (std.ascii.startsWithIgnoreCase(url, "https://")) {
        const host = authority(url["https://".len..]);
        if (std.mem.indexOfScalar(u8, host, '@') != null) return "Leave your name and password out of the URL. Git's credential helper asks for them.";
        if (host.len == 0) return "Add the server's name after https://.";
        // A token in the query string would sit in .git/config and in git's error lines.
        if (std.mem.indexOfScalar(u8, url, '?') != null) return "Leave tokens out of the URL. Git's credential helper asks for them.";
        return null;
    }
    if (std.ascii.startsWithIgnoreCase(url, "ssh://")) {
        const host = authority(url["ssh://".len..]);
        const at = std.mem.lastIndexOfScalar(u8, host, '@');
        if (at) |i| if (std.mem.indexOfScalar(u8, host[0..i], ':') != null) return "Leave the password out of the URL. SSH uses your keys.";
        if (at) |i| if (i > 0 and host[0] == '-') return "A user name can't start with a dash.";
        const bare = if (at) |i| host[i + 1 ..] else host;
        if (bare.len == 0) return "Add the server's name after ssh://.";
        if (bare[0] == '-') return "A server's name can't start with a dash.";
        return null;
    }
    if (is_local(url)) return null;
    if (std.mem.indexOf(u8, url, "://") != null) return "Dover connects over HTTPS, SSH or to a folder on this computer.";
    // user@host:path, the form git hosts show for SSH.
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return "That doesn't look like a Git URL. Try https://host/team/repo.git or git@host:team/repo.git.";
    if (std.mem.indexOfScalar(u8, url[0..colon], '/') != null) return "That doesn't look like a Git URL. Try https://host/team/repo.git or git@host:team/repo.git.";
    const user_host = url[0..colon];
    const host = if (std.mem.lastIndexOfScalar(u8, user_host, '@')) |i| user_host[i + 1 ..] else user_host;
    if (host.len == 0) return "Add the server's name before the colon.";
    // ssh would read a host starting with a dash as an option.
    if (host[0] == '-') return "A server's name can't start with a dash.";
    if (colon + 1 >= url.len) return "Add the repository's path after the colon.";
    return null;
}

// The part of a URL after its scheme up to the first slash: user@host:port.
fn authority(rest: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return rest[0..end];
}

// Why `name` can't name a remote; null when it can. Kept to letters, digits, dot, dash and
// underscore, never leading with a dash or a dot.
pub fn name_problem(name: []const u8) ?[]const u8 {
    if (name.len == 0) return "Enter a name for the remote.";
    if (name.len > NAME_MAX) return "That name is too long.";
    if (name[0] == '-') return "A remote name can't start with a dash.";
    if (name[0] == '.') return "A remote name can't start with a dot.";
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_' and c != '/')
            return "Use letters, digits, dots, dashes, underscores or slashes.";
    }
    if (std.mem.indexOf(u8, name, "..") != null) return "A remote name can't contain two dots in a row.";
    if (name[name.len - 1] == '.' or std.mem.endsWith(u8, name, ".lock")) return "A remote name can't end with a dot or .lock.";
    // Slashes group remotes (team/origin), as they group branches: no part empty, none hidden.
    if (name[0] == '/' or name[name.len - 1] == '/' or std.mem.indexOf(u8, name, "//") != null) return "Slashes separate parts of the name, and no part can be empty.";
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |p| {
        if (p.len > 0 and p[0] == '.') return "No part of the name can start with a dot.";
        if (std.mem.endsWith(u8, p, ".lock")) return "No part of the name can end with .lock.";
    }
    return null;
}

pub const NetOutcome = enum {
    ok,
    // The remote refused this machine's credentials.
    auth,
    // The remote has commits this branch doesn't; a pull comes first.
    rejected,
    // Nothing answered at that address, or the branch isn't there.
    not_found,
    // A pull's rebase hit conflicting edits; it was undone and nothing changed.
    conflict,
    // A pull landed, but the uncommitted changes clashed with it going back: they are kept in a
    // stash (the newest, "autostash") and the tree is the pulled commit.
    stashed,
    timed_out,
    failed,
};

pub fn classify_net(output: []const u8) NetOutcome {
    const has = struct {
        fn f(hay: []const u8, needles: []const []const u8) bool {
            for (needles) |n| if (std.mem.indexOf(u8, hay, n) != null) return true;
            return false;
        }
    }.f;
    if (has(output, &.{ "Authentication failed", "could not read Username", "could not read Password", "Permission denied", "access denied", "Access denied", "terminal prompts disabled", "403" })) return .auth;
    if (has(output, &.{ "CONFLICT", "could not apply", "Merge conflict" })) return .conflict;
    if (has(output, &.{ "[rejected]", "non-fast-forward", "fetch first", "Updates were rejected" })) return .rejected;
    if (has(output, &.{ "Could not resolve host", "does not appear to be a git repository", "Repository not found", "not found", "couldn't find remote ref", "does not exist", "Connection refused", "No route to host" })) return .not_found;
    return .failed;
}

const testing = std.testing;

test "url_problem takes HTTPS, SSH and local folders" {
    for ([_][]const u8{
        "https://github.com/team/api.git",
        "HTTPS://gitlab.example.com:8443/group/sub/repo",
        "ssh://git@github.com/team/api.git",
        "ssh://git@host:2222/srv/repo.git",
        "git@github.com:team/api.git",
        "host:repo.git",
        "/srv/git/api.git",
        "file:///srv/git/api.git",
        "C:\\repos\\api.git",
        "D:/repos/api.git",
        "/Users/Ada Lovelace/repos/api.git",
        "C:\\Users\\Ada Lovelace\\repos\\api.git",
    }) |u| {
        if (url_problem(u)) |why| {
            std.debug.print("refused {s}: {s}\n", .{ u, why });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(Kind.https, kind("https://github.com/team/api.git").?);
    try testing.expectEqual(Kind.ssh, kind("git@github.com:team/api.git").?);
    try testing.expectEqual(Kind.ssh, kind("ssh://git@host/x").?);
    try testing.expectEqual(Kind.local, kind("/srv/git/api.git").?);
    try testing.expectEqual(Kind.local, kind("C:\\repos\\api.git").?);
    try testing.expect(kind("ext::sh -c x") == null);
}

test "url_problem refuses credentials, odd transports and option-like input" {
    for ([_][]const u8{
        "",
        "-uhttps://x",
        "--upload-pack=touch /tmp/x",
        "-host:repo.git",
        "git@-oProxyCommand=x:repo.git",
        "ssh://git@-oProxyCommand=x/repo.git",
        "ssh://-oProxyCommand=x@host/repo.git",
        "https://github.com/team/api.git?token=abc",
        "https://user:secret@github.com/team/api.git",
        "https://token@github.com/team/api.git",
        "ssh://git:secret@host/x",
        "http://github.com/team/api.git",
        "ext::sh -c touch% /tmp/pwned",
        "fd::17",
        "git://github.com/team/api.git",
        "ftp://host/x",
        "https:///nohost",
        "ssh:///nohost",
        "github.com/team/api.git",
        "a/b:c",
        "@:path",
        "git@host:",
        "https://host/a b",
        "https://host/a\nb",
        "git@host:team/a b.git",
        "ssh://git@host/a b.git",
        "/srv/git/a\nb.git",
        "C:\\repos\\a\tb.git",
    }) |u| {
        if (url_problem(u) == null) {
            std.debug.print("accepted: {s}\n", .{u});
            return error.TestUnexpectedResult;
        }
    }
    // Plain http is refused for what it is, so the person knows to switch to https.
    try testing.expect(std.mem.indexOf(u8, url_problem("http://github.com/team/api.git").?, "https://") != null);
    var long: [URL_MAX + 1]u8 = @splat('a');
    @memcpy(long[0..8], "https://");
    try testing.expect(url_problem(&long) != null);
}

test "name_problem keeps remote names plain, slashes grouping them as branch names do" {
    for ([_][]const u8{ "origin", "upstream", "team-api", "my_fork", "v2.mirror", "team/origin" }) |n| {
        try testing.expectEqual(@as(?[]const u8, null), name_problem(n));
    }
    for ([_][]const u8{ "", "-f", ".hidden", "a b", "a//b", "a/", "/a", "a/.b", "a.lock/b", "a:b", "a..b", "a.", "x.lock", "na\xc3\xafve" }) |n| {
        if (name_problem(n) == null) {
            std.debug.print("accepted: {s}\n", .{n});
            return error.TestUnexpectedResult;
        }
    }
    const long: [NAME_MAX + 1]u8 = @splat('a');
    try testing.expect(name_problem(&long) != null);
}

test "classify_net reads git's network failures" {
    try testing.expectEqual(NetOutcome.auth, classify_net("fatal: could not read Username for 'https://github.com': terminal prompts disabled\n"));
    try testing.expectEqual(NetOutcome.auth, classify_net("fatal: could not read Username for 'https://github.com'\n"));
    try testing.expectEqual(NetOutcome.auth, classify_net("git@github.com: Permission denied (publickey).\nfatal: Could not read from remote repository.\n"));
    try testing.expectEqual(NetOutcome.rejected, classify_net(" ! [rejected]        main -> main (fetch first)\nerror: failed to push some refs\n"));
    try testing.expectEqual(NetOutcome.not_found, classify_net("fatal: '/nope' does not appear to be a git repository\n"));
    try testing.expectEqual(NetOutcome.not_found, classify_net("fatal: couldn't find remote ref topic\n"));
    try testing.expectEqual(NetOutcome.conflict, classify_net("CONFLICT (content): Merge conflict in r.toml\n"));
    try testing.expectEqual(NetOutcome.failed, classify_net("fatal: something new\n"));
}
