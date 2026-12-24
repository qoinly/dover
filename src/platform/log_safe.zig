const std = @import("std");

// What a log line may say about an address or a tool's output. The log is kept on the device
// and can be mailed, so it never holds a variable's value, a token, a body or a key: an address
// shrinks to its host (a path or query can carry a key, the user part a password), and of a
// tool's output only its own error line is kept.

// The host of `url`, without scheme, user part, port, path, query or fragment. "" when there
// is none.
pub fn url_host(url: []const u8) []const u8 {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#\\ ") orelse rest.len;
    rest = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| rest = rest[at + 1 ..];
    if (rest.len > 0 and rest[0] == '[') {
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return rest;
        return rest[0 .. close + 1];
    }
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
    return rest[0..colon];
}

// The last two parts of a path ("requests/get-post.toml"), for a log line: the folders above
// hold the user's name and where they keep their work.
pub fn path_tail(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    var cut: usize = 0;
    var seps: u8 = 0;
    var i: usize = trimmed.len;
    while (i > 0) {
        i -= 1;
        if (trimmed[i] != '/' and trimmed[i] != '\\') continue;
        seps += 1;
        if (seps == 2) {
            cut = i + 1;
            break;
        }
    }
    std.debug.assert(cut <= trimmed.len);
    return trimmed[cut..];
}

pub const LINE_MAX = 200;

// The messages git itself prints for the failures a sync or a clone meets. Only these reach the
// log: a hook, a filter, a merge driver or a credential helper prints its own "error:" lines
// too, and those can name what they found (a key a scanner caught, a token it refused).
const git_stems = [_][]const u8{
    "unable to access",
    "Authentication failed",
    "Could not resolve host",
    "could not read Username",
    "could not read Password",
    "Repository not found",
    "repository not found",
    "does not appear to be a git repository",
    "not a git repository",
    "Could not read from remote repository",
    "Permission denied (publickey",
    "Host key verification failed",
    "Connection timed out",
    "Connection refused",
    "failed to push some refs",
    "couldn't find remote ref",
    "not something we can merge",
    "refusing to merge unrelated histories",
    "There is no tracking information",
    "would be overwritten by",
    "cannot lock ref",
    "Unable to create",
    "unable to auto-detect email address",
    "could not apply",
    "the remote end hung up unexpectedly",
    "RPC failed",
};

// For a failed git step: the stem of git's own first "fatal:" or "error:" message and the host
// it names, as "unable to access (github.com)", at most LINE_MAX bytes. "" when no line is one
// of git's known messages; nothing else of the output is kept.
pub fn tool_error_line(buf: *[LINE_MAX]u8, text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var seen: u32 = 0;
    while (lines.next()) |raw| : (seen += 1) {
        if (seen == 64) break; // git's own message comes first; a long output is a hook's
        const l = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, l, "fatal:") and !std.mem.startsWith(u8, l, "error:")) continue;
        for (git_stems) |stem| {
            if (std.mem.indexOf(u8, l, stem) == null) continue;
            const host = line_host(l);
            if (host.len == 0) return std.fmt.bufPrint(buf, "{s}", .{stem}) catch unreachable;
            const n = @min(host.len, LINE_MAX - stem.len - 3);
            return std.fmt.bufPrint(buf, "{s} ({s})", .{ stem, host[0..n] }) catch unreachable;
        }
    }
    return "";
}

// The host of the first address in a line: a URL, or scp-style user@host:path.
fn line_host(line: []const u8) []const u8 {
    var words = std.mem.tokenizeAny(u8, line, " '\"`");
    while (words.next()) |word| {
        if (std.mem.indexOf(u8, word, "://") != null) return host_chars(url_host(word));
        const at = std.mem.indexOfScalar(u8, word, '@') orelse continue;
        const colon = std.mem.indexOfScalarPos(u8, word, at, ':') orelse continue;
        return host_chars(word[at + 1 .. colon]);
    }
    return "";
}

// A host is letters, digits, dots, dashes and brackets; anything else is not one.
fn host_chars(host: []const u8) []const u8 {
    for (host) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '[' and c != ']' and c != ':') return "";
    }
    return host;
}

const testing = std.testing;

test "log safe: a path keeps its last two parts" {
    try testing.expectEqualStrings("requests/get-post.toml", path_tail("/Users/me/work/personal/requests/get-post.toml"));
    try testing.expectEqualStrings("Roaming\\app.usedover.dover", path_tail("C:\\Users\\me\\AppData\\Roaming\\app.usedover.dover\\"));
    try testing.expectEqualStrings("a.toml", path_tail("a.toml"));
    try testing.expectEqualStrings("x/a.toml", path_tail("x/a.toml"));
}

test "log safe: an address shrinks to its host" {
    try testing.expectEqualStrings("api.example.com", url_host("https://api.example.com/v1/users?token=abc#x"));
    try testing.expectEqualStrings("git.example.com", url_host("https://me:ghp_secret@git.example.com:8443/org/repo.git"));
    try testing.expectEqualStrings("[::1]", url_host("http://[::1]:8080/a"));
    try testing.expectEqualStrings("localhost", url_host("localhost:3000/path?key=1"));
    try testing.expectEqualStrings("", url_host("https:///nothing"));
}

test "log safe: only git's own message is kept, as its stem and the host" {
    var buf: [LINE_MAX]u8 = undefined;
    const out =
        "remote: your token ghp_abc is about to expire\n" ++
        "fatal: unable to access 'https://me:ghp_abc@github.com/org/repo.git/': The requested URL returned error: 403\n";
    try testing.expectEqualStrings("unable to access (github.com)", tool_error_line(&buf, out));
    const scp = "error: failed to push some refs to 'git@git.example.com:org/repo.git'\n";
    try testing.expectEqualStrings("failed to push some refs (git.example.com)", tool_error_line(&buf, scp));
    try testing.expectEqualStrings("could not read Username", tool_error_line(&buf, "fatal: could not read Username for terminal prompts disabled\n"));
}

test "log safe: a hook's or a helper's error lines are dropped" {
    var buf: [LINE_MAX]u8 = undefined;
    try testing.expectEqualStrings("", tool_error_line(&buf, "error: secret found: AKIAIOSFODNN7EXAMPLE in vars.toml\n"));
    try testing.expectEqualStrings("", tool_error_line(&buf, "fatal: blocked, token ghp_0123456789 is not allowed\n"));
    try testing.expectEqualStrings("", tool_error_line(&buf, "hint: a hook said something\nremote: secret=1\n"));
    // A known stem keeps only the stem, not what a hook wrote around it.
    try testing.expectEqualStrings("Authentication failed", tool_error_line(&buf, "error: Authentication failed, password hunter2\n"));
}
