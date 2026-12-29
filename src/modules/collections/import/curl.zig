const std = @import("std");
const model = @import("../../../model/root.zig");

// A curl command turned into a request. The text is untrusted (it comes off the clipboard), so
// nothing here touches the disk, and a pasted command must not be able to send a local file or
// shape the request head: a file part comes in switched off for the user to turn on, an @file
// that would be read is left out, and a control byte in the URL or a header is refused.

pub const MAX_INPUT: usize = 256 << 10;
pub const MAX_ARGS: usize = 2048;

pub const Error = error{
    NotCurl,
    TooLong,
    TooManyArgs,
    UnclosedQuote,
    NoUrl,
    BadUrl,
    Conflict,
    OutOfMemory,
};

pub const Parsed = struct {
    method: model.Method = .GET,
    url: []const u8 = "",
    headers: []const model.KeyValueEntry = &.{},
    body: model.Body = .{},
    // None unless the command names one: an inherited credential is not the pasted host's to get.
    auth: model.Auth = .{ .kind = .none },
    // What the command asks for that the request cannot hold, as the user wrote it but never a
    // value that could be a secret.
    left_out: []const []const u8 = &.{},
    files_off: usize = 0, // file parts that came in switched off
};

pub fn is_curl(text: []const u8) bool {
    const t = std.mem.trimStart(u8, text, " \t\r\n");
    if (t.len < 5) return false;
    if (!std.ascii.eqlIgnoreCase(t[0..4], "curl")) return false;
    return switch (t[4]) {
        ' ', '\t', '\r', '\n' => true,
        else => false,
    };
}

pub fn parse(a: std.mem.Allocator, text: []const u8) Error!Parsed {
    if (text.len > MAX_INPUT) return error.TooLong;
    if (!is_curl(text)) return error.NotCurl;
    const words = try split(a, text);
    if (words.len == 0) return error.NotCurl;
    return read_args(a, words[1..]);
}

// Up to the first `;`, `|`, `&&` or line end that ends the command: a paste of several commands
// fills the request from the first only.
pub fn split(a: std.mem.Allocator, text: []const u8) Error![]const []const u8 {
    if (text.len > MAX_INPUT) return error.TooLong;
    if (!is_cmd(text)) return split_posix(a, text);
    return split_crt(a, try uncaret(a, text));
}

// Chrome's "Copy as cURL (cmd)" escapes every quote as ^" and ends its lines with ^. A ^ elsewhere
// is a plain byte in a POSIX command, so only those two shapes switch to cmd's rules.
fn is_cmd(s: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < s.len) : (i += 1) {
        if (s[i] != '^') continue;
        const n = s[i + 1];
        if (n == '\n' or (n == '\r' and i + 2 < s.len and s[i + 2] == '\n')) return true;
        if (n == '"' and (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t' or s[i - 1] == '\n')) return true;
    }
    return false;
}

const Words = struct {
    list: std.ArrayList([]const u8) = .empty,
    cur: std.ArrayList(u8) = .empty,
    open: bool = false, // '' is a word too

    fn add(w: *Words, a: std.mem.Allocator, bytes: []const u8) !void {
        w.open = true;
        try w.cur.appendSlice(a, bytes);
    }
    fn end(w: *Words, a: std.mem.Allocator) Error!void {
        if (!w.open) return;
        if (w.list.items.len == MAX_ARGS) return error.TooManyArgs;
        try w.list.append(a, try w.cur.toOwnedSlice(a));
        w.open = false;
    }
};

fn split_posix(a: std.mem.Allocator, s: []const u8) Error![]const []const u8 {
    var w: Words = .{};
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        switch (c) {
            ' ', '\t' => {
                try w.end(a);
                i += 1;
            },
            '\r', '\n' => {
                try w.end(a);
                // Blank lines before the command are not its end.
                if (w.list.items.len > 1) break;
                i += 1;
            },
            ';', '|' => {
                try w.end(a);
                break;
            },
            '&' => {
                if (i + 1 < s.len and s[i + 1] == '&') {
                    try w.end(a);
                    break;
                }
                try w.add(a, s[i .. i + 1]);
                i += 1;
            },
            '\\' => {
                if (i + 1 >= s.len) {
                    i += 1;
                    continue;
                }
                const n = s[i + 1];
                if (n == '\n') {
                    i += 2;
                } else if (n == '\r' and i + 2 < s.len and s[i + 2] == '\n') {
                    i += 3;
                } else {
                    try w.add(a, s[i + 1 .. i + 2]);
                    i += 2;
                }
            },
            '\'' => {
                const close = std.mem.indexOfScalarPos(u8, s, i + 1, '\'') orelse return error.UnclosedQuote;
                try w.add(a, s[i + 1 .. close]);
                i = close + 1;
            },
            '"' => i = try double_quoted(a, &w, s, i + 1),
            '$' => {
                if (i + 1 < s.len and s[i + 1] == '\'') {
                    i = try ansi_c(a, &w, s, i + 2);
                } else {
                    try w.add(a, "$");
                    i += 1;
                }
            },
            else => {
                try w.add(a, s[i .. i + 1]);
                i += 1;
            },
        }
    }
    try w.end(a);
    return w.list.toOwnedSlice(a);
}

// As in sh: inside "...", a backslash escapes only $ ` " \ and a line break.
fn double_quoted(a: std.mem.Allocator, w: *Words, s: []const u8, start: usize) Error!usize {
    w.open = true;
    var i = start;
    while (i < s.len) {
        const c = s[i];
        if (c == '"') return i + 1;
        if (c == '\\' and i + 1 < s.len) {
            const n = s[i + 1];
            switch (n) {
                '$', '`', '"', '\\' => try w.add(a, s[i + 1 .. i + 2]),
                '\n' => {},
                else => try w.add(a, s[i .. i + 2]),
            }
            i += 2;
            continue;
        }
        try w.add(a, s[i .. i + 1]);
        i += 1;
    }
    return error.UnclosedQuote;
}

// $'...': bash's ANSI-C quoting, which Chrome and Firefox use for a body with control bytes.
fn ansi_c(a: std.mem.Allocator, w: *Words, s: []const u8, start: usize) Error!usize {
    w.open = true;
    var i = start;
    while (i < s.len) {
        const c = s[i];
        if (c == '\'') return i + 1;
        if (c != '\\' or i + 1 >= s.len) {
            try w.add(a, s[i .. i + 1]);
            i += 1;
            continue;
        }
        const n = s[i + 1];
        i += 2;
        switch (n) {
            'n' => try w.add(a, "\n"),
            't' => try w.add(a, "\t"),
            'r' => try w.add(a, "\r"),
            'a' => try w.add(a, "\x07"),
            'b' => try w.add(a, "\x08"),
            'e', 'E' => try w.add(a, "\x1b"),
            'f' => try w.add(a, "\x0c"),
            'v' => try w.add(a, "\x0b"),
            '\\', '\'', '"', '?' => try w.add(a, &.{n}),
            'x' => {
                const got = hex_run(s, i, 2);
                if (got.len == 0) {
                    try w.add(a, "\\x");
                } else {
                    try w.add(a, &.{@intCast(got.value)});
                    i += got.len;
                }
            },
            'u', 'U' => {
                const got = hex_run(s, i, if (n == 'u') 4 else 8);
                if (got.len == 0) {
                    try w.add(a, &.{ '\\', n });
                    continue;
                }
                var buf: [4]u8 = undefined;
                const cp = std.math.cast(u21, got.value) orelse 0xFFFD;
                const len = std.unicode.utf8Encode(cp, &buf) catch std.unicode.utf8Encode(0xFFFD, &buf) catch unreachable;
                try w.add(a, buf[0..len]);
                i += got.len;
            },
            '0'...'7' => {
                var v: u32 = n - '0';
                var k: usize = 0;
                while (k < 2 and i < s.len and s[i] >= '0' and s[i] <= '7') : (k += 1) {
                    v = v * 8 + (s[i] - '0');
                    i += 1;
                }
                try w.add(a, &.{@truncate(v)});
            },
            else => try w.add(a, &.{ '\\', n }),
        }
    }
    return error.UnclosedQuote;
}

fn hex_run(s: []const u8, at: usize, max: usize) struct { value: u32, len: usize } {
    var v: u32 = 0;
    var k: usize = 0;
    while (k < max and at + k < s.len) : (k += 1) {
        const d = std.fmt.charToDigit(s[at + k], 16) catch break;
        v = v * 16 + d;
    }
    return .{ .value = v, .len = k };
}

// What cmd hands the program, as Windows does it: the first of two passes. Outside cmd's own
// quotes a ^ makes the next byte plain and a ^ at a line end joins the lines (the byte after the
// break is plain too, which is how Chrome writes a line break in a body); a bare " turns cmd's
// quoting, and with it the carets, off and on. An unescaped & or | or line end ends the command.
fn uncaret(a: std.mem.Allocator, s: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var quoted = false;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '"') {
            quoted = !quoted;
            try out.append(a, c);
            i += 1;
            continue;
        }
        if (quoted) {
            try out.append(a, c);
            i += 1;
            continue;
        }
        if (c == '^') {
            if (i + 1 >= s.len) break;
            const n = s[i + 1];
            if (n == '\n' or (n == '\r' and i + 2 < s.len and s[i + 2] == '\n')) {
                i += if (n == '\n') 2 else 3;
                if (i < s.len) {
                    if (s[i] == '\r' and i + 1 < s.len and s[i + 1] == '\n') {
                        try out.append(a, '\n');
                        i += 2;
                    } else {
                        try out.append(a, s[i]);
                        i += 1;
                    }
                }
                continue;
            }
            try out.append(a, n);
            i += 2;
            continue;
        }
        if (c == '\r' or c == '\n') {
            if (std.mem.trim(u8, out.items, " \t").len > 0) break;
            i += 1;
            continue;
        }
        if (c == '&' or c == '|') break;
        try out.append(a, c);
        i += 1;
    }
    return out.items;
}

// The second pass: the C runtime's split of a Windows command line. Backslashes count only before
// a quote (2n+1 of them make n and a literal quote), and "" inside quotes is a quote.
fn split_crt(a: std.mem.Allocator, s: []const u8) Error![]const []const u8 {
    var w: Words = .{};
    var quoted = false;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\') {
            var run: usize = 0;
            while (i + run < s.len and s[i + run] == '\\') run += 1;
            const j = i + run;
            if (j < s.len and s[j] == '"') {
                try add_n(a, &w, "\\", run / 2);
                if (run % 2 == 1) {
                    try w.add(a, "\"");
                    i = j + 1;
                } else i = j;
                continue;
            }
            try add_n(a, &w, "\\", run);
            i = j;
            continue;
        }
        if (c == '"') {
            if (quoted and i + 1 < s.len and s[i + 1] == '"') {
                try w.add(a, "\"");
                i += 2;
                continue;
            }
            quoted = !quoted;
            w.open = true;
            i += 1;
            continue;
        }
        if (!quoted and (c == ' ' or c == '\t')) {
            try w.end(a);
            i += 1;
            continue;
        }
        try w.add(a, &.{c});
        i += 1;
    }
    if (quoted) return error.UnclosedQuote;
    try w.end(a);
    return w.list.toOwnedSlice(a);
}

fn add_n(a: std.mem.Allocator, w: *Words, bytes: []const u8, n: usize) !void {
    var k: usize = 0;
    while (k < n) : (k += 1) try w.add(a, bytes);
}

const Opt = enum {
    request,
    header,
    data, // curl reads an @file
    data_raw, // an @ is text
    data_urlencode,
    json,
    form,
    form_string,
    user,
    cookie,
    get,
    head,
    url,
    url_query,
    user_agent,
    referer,
    oauth2_bearer,
    upload_file,
    ignore_value,
    ignore,
};

const long_opts = std.StaticStringMap(Opt).initComptime(.{
    .{ "request", .request },                        .{ "header", .header },                   .{ "data", .data },
    .{ "data-ascii", .data },                        .{ "data-binary", .data },                .{ "data-raw", .data_raw },
    .{ "data-urlencode", .data_urlencode },          .{ "json", .json },                       .{ "form", .form },
    .{ "form-string", .form_string },                .{ "user", .user },                       .{ "cookie", .cookie },
    .{ "get", .get },                                .{ "head", .head },                       .{ "url", .url },
    .{ "url-query", .url_query },                    .{ "user-agent", .user_agent },           .{ "referer", .referer },
    .{ "oauth2-bearer", .oauth2_bearer },            .{ "upload-file", .upload_file },
    // Every other option curl reads a value for: the value must not be taken for the URL, and
    // none of them changes what is sent.
            .{ "abstract-unix-socket", .ignore_value },
    .{ "alt-svc", .ignore_value },                   .{ "aws-sigv4", .ignore_value },          .{ "cacert", .ignore_value },
    .{ "capath", .ignore_value },                    .{ "cert", .ignore_value },               .{ "cert-type", .ignore_value },
    .{ "ciphers", .ignore_value },                   .{ "config", .ignore_value },             .{ "connect-timeout", .ignore_value },
    .{ "connect-to", .ignore_value },                .{ "continue-at", .ignore_value },        .{ "cookie-jar", .ignore_value },
    .{ "create-file-mode", .ignore_value },          .{ "crlfile", .ignore_value },            .{ "curves", .ignore_value },
    .{ "delegation", .ignore_value },                .{ "dns-interface", .ignore_value },      .{ "dns-ipv4-addr", .ignore_value },
    .{ "dns-ipv6-addr", .ignore_value },             .{ "dns-servers", .ignore_value },        .{ "doh-url", .ignore_value },
    .{ "dump-header", .ignore_value },               .{ "ech", .ignore_value },                .{ "egd-file", .ignore_value },
    .{ "engine", .ignore_value },                    .{ "etag-compare", .ignore_value },       .{ "etag-save", .ignore_value },
    .{ "expect100-timeout", .ignore_value },         .{ "ftp-account", .ignore_value },        .{ "ftp-alternative-to-user", .ignore_value },
    .{ "ftp-method", .ignore_value },                .{ "ftp-port", .ignore_value },           .{ "ftp-ssl-ccc-mode", .ignore_value },
    .{ "happy-eyeballs-timeout-ms", .ignore_value }, .{ "haproxy-clientip", .ignore_value },   .{ "hostpubmd5", .ignore_value },
    .{ "hostpubsha256", .ignore_value },             .{ "hsts", .ignore_value },               .{ "interface", .ignore_value },
    .{ "ip-tos", .ignore_value },                    .{ "ipfs-gateway", .ignore_value },       .{ "keepalive-cnt", .ignore_value },
    .{ "keepalive-time", .ignore_value },            .{ "key", .ignore_value },                .{ "key-type", .ignore_value },
    .{ "krb", .ignore_value },                       .{ "libcurl", .ignore_value },            .{ "limit-rate", .ignore_value },
    .{ "local-port", .ignore_value },                .{ "login-options", .ignore_value },      .{ "mail-auth", .ignore_value },
    .{ "mail-from", .ignore_value },                 .{ "mail-rcpt", .ignore_value },          .{ "max-filesize", .ignore_value },
    .{ "max-redirs", .ignore_value },                .{ "max-time", .ignore_value },           .{ "netrc-file", .ignore_value },
    .{ "noproxy", .ignore_value },                   .{ "output", .ignore_value },             .{ "output-dir", .ignore_value },
    .{ "parallel-max", .ignore_value },              .{ "pass", .ignore_value },               .{ "pinnedpubkey", .ignore_value },
    .{ "preproxy", .ignore_value },                  .{ "proto", .ignore_value },              .{ "proto-default", .ignore_value },
    .{ "proto-redir", .ignore_value },               .{ "proxy", .ignore_value },              .{ "proxy-cacert", .ignore_value },
    .{ "proxy-capath", .ignore_value },              .{ "proxy-cert", .ignore_value },         .{ "proxy-cert-type", .ignore_value },
    .{ "proxy-ciphers", .ignore_value },             .{ "proxy-crlfile", .ignore_value },      .{ "proxy-header", .ignore_value },
    .{ "proxy-key", .ignore_value },                 .{ "proxy-key-type", .ignore_value },     .{ "proxy-pass", .ignore_value },
    .{ "proxy-pinnedpubkey", .ignore_value },        .{ "proxy-service-name", .ignore_value }, .{ "proxy-tls13-ciphers", .ignore_value },
    .{ "proxy-tlsauthtype", .ignore_value },         .{ "proxy-tlspassword", .ignore_value },  .{ "proxy-tlsuser", .ignore_value },
    .{ "proxy-user", .ignore_value },                .{ "proxy1.0", .ignore_value },           .{ "pubkey", .ignore_value },
    .{ "quote", .ignore_value },                     .{ "random-file", .ignore_value },        .{ "range", .ignore_value },
    .{ "rate", .ignore_value },                      .{ "request-target", .ignore_value },     .{ "resolve", .ignore_value },
    .{ "retry", .ignore_value },                     .{ "retry-delay", .ignore_value },        .{ "retry-max-time", .ignore_value },
    .{ "sasl-authzid", .ignore_value },              .{ "service-name", .ignore_value },       .{ "socks4", .ignore_value },
    .{ "socks4a", .ignore_value },                   .{ "socks5", .ignore_value },             .{ "socks5-gssapi-service", .ignore_value },
    .{ "socks5-hostname", .ignore_value },           .{ "speed-limit", .ignore_value },        .{ "speed-time", .ignore_value },
    .{ "stderr", .ignore_value },                    .{ "telnet-option", .ignore_value },      .{ "tftp-blksize", .ignore_value },
    .{ "time-cond", .ignore_value },                 .{ "tls-max", .ignore_value },            .{ "tls13-ciphers", .ignore_value },
    .{ "tlsauthtype", .ignore_value },               .{ "tlspassword", .ignore_value },        .{ "tlsuser", .ignore_value },
    .{ "trace", .ignore_value },                     .{ "trace-ascii", .ignore_value },        .{ "trace-config", .ignore_value },
    .{ "unix-socket", .ignore_value },               .{ "variable", .ignore_value },           .{ "vlan-priority", .ignore_value },
    .{ "write-out", .ignore_value },                 .{ "ssl-sessions", .ignore_value },
    // Flags without a value that leave the request as it is.
          .{ "insecure", .ignore },
    .{ "location", .ignore },                        .{ "location-trusted", .ignore },         .{ "silent", .ignore },
    .{ "show-error", .ignore },                      .{ "verbose", .ignore },                  .{ "include", .ignore },
    .{ "compressed", .ignore },                      .{ "http1.0", .ignore },                  .{ "http1.1", .ignore },
    .{ "http2", .ignore },                           .{ "http2-prior-knowledge", .ignore },    .{ "http3", .ignore },
    .{ "http3-only", .ignore },                      .{ "fail", .ignore },                     .{ "fail-with-body", .ignore },
    .{ "globoff", .ignore },                         .{ "netrc", .ignore },                    .{ "netrc-optional", .ignore },
    .{ "progress-bar", .ignore },                    .{ "remote-name", .ignore },              .{ "remote-name-all", .ignore },
    .{ "remote-header-name", .ignore },              .{ "path-as-is", .ignore },               .{ "raw", .ignore },
    .{ "tr-encoding", .ignore },                     .{ "ssl-no-revoke", .ignore },            .{ "ssl-revoke-best-effort", .ignore },
    .{ "tlsv1", .ignore },                           .{ "tlsv1.0", .ignore },                  .{ "tlsv1.1", .ignore },
    .{ "tlsv1.2", .ignore },                         .{ "tlsv1.3", .ignore },                  .{ "ipv4", .ignore },
    .{ "ipv6", .ignore },                            .{ "junk-session-cookies", .ignore },     .{ "show-headers", .ignore },
    .{ "styled-output", .ignore },                   .{ "disable", .ignore },                  .{ "anyauth", .ignore },
    .{ "basic", .ignore },                           .{ "digest", .ignore },                   .{ "ntlm", .ignore },
    .{ "ntlm-wb", .ignore },                         .{ "negotiate", .ignore },                .{ "parallel", .ignore },
    .{ "parallel-immediate", .ignore },              .{ "fail-early", .ignore },               .{ "remote-time", .ignore },
    .{ "create-dirs", .ignore },                     .{ "ssl", .ignore },                      .{ "ssl-reqd", .ignore },
    .{ "ssl-allow-beast", .ignore },                 .{ "ssl-auto-client-cert", .ignore },     .{ "proxy-insecure", .ignore },
    .{ "proxy-anyauth", .ignore },                   .{ "proxy-basic", .ignore },              .{ "proxy-digest", .ignore },
    .{ "proxy-ntlm", .ignore },                      .{ "proxy-negotiate", .ignore },          .{ "proxytunnel", .ignore },
    .{ "tcp-nodelay", .ignore },                     .{ "tcp-fastopen", .ignore },             .{ "xattr", .ignore },
    .{ "manual", .ignore },                          .{ "version", .ignore },                  .{ "help", .ignore },
    .{ "list-only", .ignore },                       .{ "append", .ignore },                   .{ "use-ascii", .ignore },
    .{ "crlf", .ignore },                            .{ "skip-existing", .ignore },            .{ "remove-on-error", .ignore },
    .{ "no-buffer", .ignore },                       .{ "sessionid", .ignore },                .{ "suppress-connect-headers", .ignore },
    .{ "retry-all-errors", .ignore },                .{ "retry-connrefused", .ignore },        .{ "cert-status", .ignore },
    .{ "doh-insecure", .ignore },                    .{ "doh-cert-status", .ignore },          .{ "false-start", .ignore },
    .{ "mail-rcpt-allowfails", .ignore },            .{ "metalink", .ignore },
});

fn short_opt(c: u8) ?Opt {
    return switch (c) {
        'X' => .request,
        'H' => .header,
        'd' => .data,
        'F' => .form,
        'u' => .user,
        'b' => .cookie,
        'G' => .get,
        'I' => .head,
        'A' => .user_agent,
        'e' => .referer,
        'T' => .upload_file,
        'c', 'C', 'D', 'E', 'K', 'm', 'o', 'P', 'Q', 'r', 't', 'U', 'w', 'x', 'y', 'Y', 'z' => .ignore_value,
        '#', '0', '1', '2', '3', '4', '6', 'a', 'B', 'f', 'g', 'h', 'i', 'j', 'J', 'k', 'l', 'L', 'M', 'n', 'N', 'O', 'p', 'q', 'R', 's', 'S', 'v', 'V', 'Z' => .ignore,
        else => null,
    };
}

fn takes_value(o: Opt) bool {
    return switch (o) {
        .get, .head, .ignore => false,
        else => true,
    };
}

const State = struct {
    a: std.mem.Allocator,
    method: ?[]const u8 = null,
    head: bool = false,
    get: bool = false,
    url: ?[]const u8 = null,
    positional: std.ArrayList([]const u8) = .empty,
    headers: std.ArrayList(model.KeyValueEntry) = .empty,
    data: std.ArrayList([]const u8) = .empty,
    queries: std.ArrayList([]const u8) = .empty,
    json: bool = false,
    plain_data: bool = false, // a -d of any kind, which curl will not mix with --json
    posts: bool = false, // curl would POST, even when its data was left out
    form: std.ArrayList(model.KeyValueEntry) = .empty,
    files_off: usize = 0,
    auth: model.Auth = .{ .kind = .none },
    no_auth: bool = false,
    left_out: std.ArrayList([]const u8) = .empty,

    fn leave(st: *State, flag: []const u8, value: ?[]const u8) !void {
        const text = if (value) |v| try std.fmt.allocPrint(st.a, "{s} {s}", .{ flag, v }) else flag;
        try st.left_out.append(st.a, text);
    }
};

fn read_args(a: std.mem.Allocator, args: []const []const u8) Error!Parsed {
    var st: State = .{ .a = a };
    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        i += 1;
        if (arg.len >= 2 and arg[0] == '-' and arg[1] == '-') {
            if (arg.len == 2) continue; // "--": rare enough to read on as options
            const name = arg[2..];
            const opt = long_opts.get(name) orelse no_opt(name) orelse {
                // Only the flag: what follows it may be its value, and that may be a secret.
                try st.leave(if (clean(arg)) arg else "an unknown option", null);
                continue;
            };
            if (!takes_value(opt)) {
                try apply(&st, opt, arg, "");
                continue;
            }
            if (i >= args.len) break;
            try apply(&st, opt, arg, args[i]);
            i += 1;
            continue;
        }
        if (arg.len >= 2 and arg[0] == '-') {
            // Short flags may be bundled (-sSL), and the last may take its value attached (-XPOST).
            var k: usize = 1;
            while (k < arg.len) : (k += 1) {
                const opt = short_opt(arg[k]) orelse {
                    try st.leave(if (clean(arg)) arg else "an unknown option", null);
                    break;
                };
                if (!takes_value(opt)) {
                    try apply(&st, opt, arg, "");
                    continue;
                }
                const flag = try std.fmt.allocPrint(a, "-{c}", .{arg[k]});
                if (k + 1 < arg.len) {
                    try apply(&st, opt, flag, arg[k + 1 ..]);
                } else if (i < args.len) {
                    try apply(&st, opt, flag, args[i]);
                    i += 1;
                }
                break;
            }
            continue;
        }
        try st.positional.append(a, arg);
    }
    return finish(&st);
}

// --no-<flag> switches a flag off; none of those changes the request.
fn no_opt(name: []const u8) ?Opt {
    if (std.mem.startsWith(u8, name, "no-")) return .ignore;
    return null;
}

fn apply(st: *State, opt: Opt, flag: []const u8, v: []const u8) Error!void {
    const a = st.a;
    switch (opt) {
        .data, .data_raw, .data_urlencode => {
            st.posts = true;
            st.plain_data = true;
        },
        .json => st.posts = true,
        else => {},
    }
    switch (opt) {
        .request => st.method = v,
        .header => try add_header(st, flag, v),
        .data => {
            if (v.len > 0 and v[0] == '@') return st.leave(flag, v);
            try st.data.append(a, v);
        },
        .data_raw => try st.data.append(a, v),
        .data_urlencode => try st.data.append(a, (try urlencode_arg(a, v, false)) orelse return st.leave(flag, v)),
        .json => {
            if (v.len > 0 and v[0] == '@') return st.leave(flag, v);
            st.json = true;
            try st.data.append(a, v);
        },
        .form => try add_form(st, flag, v, false),
        .form_string => try add_form(st, flag, v, true),
        .user => {
            const colon = std.mem.indexOfScalar(u8, v, ':');
            st.auth = .{
                .kind = .basic,
                .basic_username = if (colon) |c| v[0..c] else v,
                .basic_password = if (colon) |c| v[c + 1 ..] else "",
            };
        },
        .oauth2_bearer => st.auth = .{ .kind = .bearer, .bearer_token = v },
        .cookie => {
            // Without a "=" curl reads the value as a cookie file.
            if (std.mem.indexOfScalar(u8, v, '=') == null) return st.leave(flag, v);
            try put_header(st, "Cookie", v);
        },
        .get => st.get = true,
        .head => st.head = true,
        .url => st.url = v,
        .url_query => {
            const plus = v.len > 0 and v[0] == '+';
            const q = (try urlencode_arg(a, if (plus) v[1..] else v, plus)) orelse return st.leave(flag, v);
            try st.queries.append(a, q);
        },
        .user_agent => try put_header(st, "User-Agent", v),
        .referer => {
            const r = if (std.mem.endsWith(u8, v, ";auto")) v[0 .. v.len - 5] else v;
            if (r.len > 0) try put_header(st, "Referer", r);
        },
        .upload_file => try st.leave(flag, v),
        .ignore_value, .ignore => {},
    }
}

fn add_header(st: *State, flag: []const u8, v: []const u8) !void {
    if (v.len > 0 and v[0] == '@') return st.leave(flag, v); // read from a file by curl
    if (std.mem.indexOfScalar(u8, v, ':')) |c| {
        const name = std.mem.trim(u8, v[0..c], " \t");
        const value = std.mem.trim(u8, v[c + 1 ..], " \t");
        // "Name:" with nothing after it removes a header curl would send: nothing to add. For
        // Authorization that is the credential -u or --oauth2-bearer would have sent.
        if (name.len > 0 and value.len == 0 and std.ascii.eqlIgnoreCase(name, "Authorization")) st.no_auth = true;
        if (name.len == 0 or value.len == 0) return;
        // HTTP/2 pseudo-headers (":authority") are the URL's, never a header line.
        if (name[0] == ':') return;
        return put_header(st, name, value);
    }
    // "Name;" sends the header with an empty value.
    if (std.mem.endsWith(u8, v, ";")) {
        const name = std.mem.trim(u8, v[0 .. v.len - 1], " \t");
        if (name.len > 0) return put_header(st, name, "");
    }
}

fn put_header(st: *State, name: []const u8, value: []const u8) !void {
    try st.headers.append(st.a, .{ .id = "", .key = name, .value = value });
}

fn urlencode_arg(a: std.mem.Allocator, v: []const u8, as_is: bool) !?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, v, '=');
    const at = std.mem.indexOfScalar(u8, v, '@');
    if (at) |p| if (eq == null or p < eq.?) return null;
    var out: std.ArrayList(u8) = .empty;
    if (eq) |p| {
        if (p > 0) {
            try out.appendSlice(a, v[0..p]);
            try out.append(a, '=');
        }
        try encode_into(a, &out, v[p + 1 ..], as_is);
    } else try encode_into(a, &out, v, as_is);
    return try out.toOwnedSlice(a);
}

fn encode_into(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, as_is: bool) !void {
    if (as_is) return out.appendSlice(a, s);
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(a, c);
        } else {
            try out.print(a, "%{X:0>2}", .{c});
        }
    }
}

fn add_form(st: *State, flag: []const u8, v: []const u8, literal: bool) !void {
    const eq = std.mem.indexOfScalar(u8, v, '=') orelse return st.leave(flag, v);
    const name = v[0..eq];
    var value = v[eq + 1 ..];
    var file = false;
    if (!literal and value.len > 0 and value[0] == '<') return st.leave(flag, v);
    if (!literal and value.len > 0 and value[0] == '@') {
        file = true;
        value = value[1..];
        if (value.len > 1 and value[0] == '"') {
            if (std.mem.indexOfScalarPos(u8, value, 1, '"')) |q| value = value[1..q];
        }
    }
    // Postman writes a text part's value in double quotes, which curl takes off.
    if (!file and value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
    // ;type= and ;filename= tune the part; the request has no place for them.
    if (!literal) if (std.mem.indexOf(u8, value, ";type=") orelse std.mem.indexOf(u8, value, ";filename=")) |p| {
        value = value[0..p];
    };
    // The part's name and file name go out inside "..." in its Content-Disposition line.
    if (file and (value.len == 0 or !clean(value) or std.mem.indexOfScalar(u8, value, '"') != null)) return st.leave(flag, v);
    if (!clean(name) or std.mem.indexOfScalar(u8, name, '"') != null or !std.unicode.utf8ValidateSlice(value)) return st.leave(flag, null);
    // A file part the paste chose would be read and sent on Send with nothing asked: it waits off.
    if (file) st.files_off += 1;
    try st.form.append(st.a, .{ .id = "", .key = name, .value = value, .file = file, .enabled = !file });
}

// Dover writes these itself: one pasted beside its own would go out twice or disagree with the
// body, and an encoding it cannot decode would show the answer as noise. Proxy credentials are
// for a proxy, never the server.
const own_headers = [_][]const u8{ "Content-Length", "Transfer-Encoding", "Connection", "Accept-Encoding", "TE", "Upgrade", "Expect", "Keep-Alive", "Proxy-Authorization" };

fn finish(st: *State) Error!Parsed {
    const a = st.a;
    if (st.json and st.plain_data) return error.Conflict;
    if (st.head and st.posts) return error.Conflict;

    var url = st.url orelse pick_url(st.positional.items) orelse return error.NoUrl;
    var extra: usize = 0;
    for (st.positional.items) |p| {
        if (p.ptr != url.ptr) extra += 1;
    }
    // Words past the URL are not named: one may be the value of an option this list lacks.
    if (extra > 0) try st.leave(if (extra == 1) "1 extra argument" else try std.fmt.allocPrint(a, "{d} extra arguments", .{extra}), null);
    if (!url_ok(url)) return error.BadUrl;

    const data = try std.mem.join(a, if (st.json) "" else "&", st.data.items);
    const has_data = st.data.items.len > 0;
    var query = try std.mem.join(a, "&", st.queries.items);
    if (st.get and has_data) query = if (query.len > 0) try std.mem.concat(a, u8, &.{ data, "&", query }) else data;
    if (query.len > 0) {
        const sep: []const u8 = if (std.mem.indexOfScalar(u8, url, '?') == null) "?" else "&";
        url = try std.mem.concat(a, u8, &.{ url, sep, query });
        if (!url_ok(url)) return error.BadUrl;
    }

    if (st.json) {
        if (header_index(st.headers.items, "Content-Type") == null) try put_header(st, "Content-Type", "application/json");
        if (header_index(st.headers.items, "Accept") == null) try put_header(st, "Accept", "application/json");
    }

    var out: Parsed = .{ .url = url, .files_off = st.files_off };
    out.headers = try checked_headers(st);
    // As in curl, an Authorization header given outright is the one sent.
    out.auth = if (st.no_auth or header_index(out.headers, "Authorization") != null) .{ .kind = .none } else try checked_auth(st);
    if (st.form.items.len > 0) {
        out.body = .{ .kind = .multipart, .form_entries = try st.form.toOwnedSlice(a) };
    } else if (has_data and !st.get) {
        if (std.unicode.utf8ValidateSlice(data)) {
            out.body = try body_for(a, data, content_type(out.headers));
        } else try st.leave("the body", null);
    }

    out.method = if (st.head) .HEAD else if (out.body.kind != .none or (st.posts and !st.get)) .POST else .GET;
    if (st.method) |m| {
        if (method_of(m)) |known| out.method = known else try st.leave("-X", if (clean(m)) m else null);
    }
    if (out.method == .HEAD and st.posts) return error.Conflict;
    out.left_out = try st.left_out.toOwnedSlice(a);
    return out;
}

fn is_scheme(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    return true;
}

// A byte below space other than tab, or DEL, would end or split a line of the request head; and
// the editors hold text.
fn clean(s: []const u8) bool {
    for (s) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(s);
}

const known_schemes = [_][]const u8{
    "file",  "ftp",  "ftps", "data",   "javascript", "vbscript", "mailto", "about", "blob",
    "ws",    "wss",  "dict", "gopher", "gophers",    "ldap",     "ldaps",  "smb",   "smbs",
    "scp",   "sftp", "tftp", "telnet", "imap",       "imaps",    "pop3",   "pop3s", "smtp",
    "smtps", "rtsp", "rtmp", "mqtt",
};

fn url_ok(url: []const u8) bool {
    if (url.len == 0 or !clean(url)) return false;
    for (url) |c| if (c == ' ' or c == '\t') return false;
    const sep = std.mem.indexOfScalar(u8, url, ':') orelse return true;
    const scheme = url[0..sep];
    if (!is_scheme(scheme)) return true;
    // curl guesses host:port only for a word that is not a scheme it knows: file:123/etc/passwd
    // reads a local file there, so these are refused before the guess.
    for (known_schemes) |k| if (std.ascii.eqlIgnoreCase(scheme, k)) return false;
    if (!std.mem.startsWith(u8, url[sep..], "://")) {
        // curl reads host:port and user:pass@host without a scheme as http; file:/etc/passwd
        // and mailto:x name one without the //.
        const next = if (sep + 1 < url.len) url[sep + 1] else 0;
        if (std.ascii.isDigit(next) or next == '{') return true;
        const slash = std.mem.indexOfScalar(u8, url, '/') orelse url.len;
        if (std.mem.indexOfScalar(u8, url[0..slash], '@') != null) return true;
    }
    return std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
}

fn checked_headers(st: *State) ![]const model.KeyValueEntry {
    var kept: std.ArrayList(model.KeyValueEntry) = .empty;
    outer: for (st.headers.items) |h| {
        for (own_headers) |own| if (std.ascii.eqlIgnoreCase(h.key, own)) continue :outer;
        if (!token(h.key)) {
            try st.leave("-H", null);
            continue;
        }
        if (!clean(h.value)) {
            try st.leave("-H", h.key);
            continue;
        }
        try kept.append(st.a, h);
    }
    return kept.toOwnedSlice(st.a);
}

fn token(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
        else => return false,
    };
    return true;
}

fn checked_auth(st: *State) !model.Auth {
    const au = st.auth;
    const ok = switch (au.kind) {
        .bearer => clean(au.bearer_token),
        .basic => clean(au.basic_username) and clean(au.basic_password),
        else => true,
    };
    if (ok) return au;
    try st.leave(if (au.kind == .bearer) "--oauth2-bearer" else "-u", null);
    return .{ .kind = .none };
}

fn pick_url(words: []const []const u8) ?[]const u8 {
    for (words) |w| {
        if (std.mem.indexOf(u8, w, "://") != null or std.mem.startsWith(u8, w, "{{")) return w;
    }
    for (words) |w| if (w.len > 0) return w;
    return null;
}

fn method_of(m: []const u8) ?model.Method {
    var buf: [16]u8 = undefined;
    if (m.len > buf.len) return null;
    return std.meta.stringToEnum(model.Method, std.ascii.upperString(&buf, m));
}

fn header_index(headers: []const model.KeyValueEntry, name: []const u8) ?usize {
    for (headers, 0..) |h, i| if (std.ascii.eqlIgnoreCase(h.key, name)) return i;
    return null;
}

fn content_type(headers: []const model.KeyValueEntry) ?[]const u8 {
    const i = header_index(headers, "Content-Type") orelse return null;
    return headers[i].value;
}

fn body_for(a: std.mem.Allocator, data: []const u8, ct: ?[]const u8) !model.Body {
    if (ct) |t| {
        if (contains_ignore_case(t, "json")) return .{ .kind = .json, .raw_text = data };
        if (contains_ignore_case(t, "x-www-form-urlencoded")) {
            if (try form_pairs(a, data)) |rows| return .{ .kind = .form, .form_entries = rows };
            return .{ .kind = .raw, .raw_text = data };
        }
        return .{ .kind = if (parses_as_json(a, data)) .json else .raw, .raw_text = data };
    }
    if (parses_as_json(a, data)) return .{ .kind = .json, .raw_text = data };
    // curl sends -d as a form when nothing says otherwise.
    if (try form_pairs(a, data)) |rows| return .{ .kind = .form, .form_entries = rows };
    return .{ .kind = .raw, .raw_text = data };
}

fn contains_ignore_case(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn parses_as_json(a: std.mem.Allocator, data: []const u8) bool {
    const t = std.mem.trim(u8, data, " \t\r\n");
    if (t.len == 0 or (t[0] != '{' and t[0] != '[')) return false;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, t, .{}) catch return false;
    return v == .object or v == .array;
}

// Null when a part has no "=", which a form could not hold, or decodes to bytes the editors cannot.
fn form_pairs(a: std.mem.Allocator, data: []const u8) !?[]const model.KeyValueEntry {
    var rows: std.ArrayList(model.KeyValueEntry) = .empty;
    var it = std.mem.splitScalar(u8, data, '&');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n == MAX_ARGS) return null;
        if (part.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse return null;
        const key = try decode(a, part[0..eq]);
        const value = try decode(a, part[eq + 1 ..]);
        if (!std.unicode.utf8ValidateSlice(key) or !std.unicode.utf8ValidateSlice(value)) return null;
        try rows.append(a, .{ .id = "", .key = key, .value = value });
    }
    if (rows.items.len == 0) return null;
    return try rows.toOwnedSlice(a);
}

fn decode(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out = try std.ArrayList(u8).initCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '+') {
            out.appendAssumeCapacity(' ');
            i += 1;
        } else if (c == '%' and i + 2 < s.len and hex2(s[i + 1], s[i + 2]) != null) {
            out.appendAssumeCapacity(hex2(s[i + 1], s[i + 2]).?);
            i += 3;
        } else {
            out.appendAssumeCapacity(c);
            i += 1;
        }
    }
    return out.items;
}

fn hex2(h: u8, l: u8) ?u8 {
    const hi = std.fmt.charToDigit(h, 16) catch return null;
    const lo = std.fmt.charToDigit(l, 16) catch return null;
    return hi * 16 + lo;
}

const testing = std.testing;

fn header(p: Parsed, name: []const u8) ?[]const u8 {
    const i = header_index(p.headers, name) orelse return null;
    return p.headers[i].value;
}

fn form_value(rows: []const model.KeyValueEntry, key: []const u8) ?model.KeyValueEntry {
    for (rows) |r| if (std.mem.eql(u8, r.key, key)) return r;
    return null;
}

test "curl: Chrome's Copy as cURL (bash)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(),
        \\curl 'https://api.example.com/v1/items?page=2' \
        \\  -H 'accept: application/json, text/plain, */*' \
        \\  -H 'accept-language: en-US,en;q=0.9' \
        \\  -H 'authorization: Bearer abc.def' \
        \\  -H 'content-type: application/json' \
        \\  -b 'session=xyz; theme=dark' \
        \\  -H 'origin: https://app.example.com' \
        \\  -H 'priority: u=1, i' \
        \\  -H 'sec-ch-ua: "Chromium";v="131", "Not_A Brand";v="24"' \
        \\  -H 'user-agent: Mozilla/5.0 (X11; Linux x86_64)' \
        \\  --data-raw '{"name":"Budi","tags":["a","b"]}'
    );
    try testing.expectEqual(model.Method.POST, p.method);
    try testing.expectEqualStrings("https://api.example.com/v1/items?page=2", p.url);
    try testing.expectEqual(@as(usize, 9), p.headers.len);
    try testing.expectEqualStrings("session=xyz; theme=dark", header(p, "Cookie").?);
    try testing.expectEqualStrings("\"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\"", header(p, "sec-ch-ua").?);
    try testing.expectEqualStrings("Bearer abc.def", header(p, "authorization").?);
    try testing.expectEqual(model.Body.Kind.json, p.body.kind);
    try testing.expectEqualStrings("{\"name\":\"Budi\",\"tags\":[\"a\",\"b\"]}", p.body.raw_text);
    try testing.expectEqual(@as(usize, 0), p.left_out.len);
}

test "curl: Chrome's Copy as cURL (cmd)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(), "curl ^\"https://api.example.com/v1/items^\" ^\r\n" ++
        "  -H ^\"accept: */*^\" ^\r\n" ++
        "  -H ^\"content-type: application/json^\" ^\r\n" ++
        "  --data-raw ^\"^{^\\^\"name^\\^\":^\\^\"Budi ^& co^\\^\"^}^\"");
    try testing.expectEqualStrings("https://api.example.com/v1/items", p.url);
    try testing.expectEqual(@as(usize, 2), p.headers.len);
    try testing.expectEqualStrings("*/*", header(p, "accept").?);
    try testing.expectEqual(model.Body.Kind.json, p.body.kind);
    try testing.expectEqualStrings("{\"name\":\"Budi & co\"}", p.body.raw_text);
    try testing.expectEqual(model.Method.POST, p.method);
}

test "curl: Firefox's Copy as cURL, a form and a $'...' body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const form = try parse(a, "curl 'https://api.example.com/login' -X POST -H 'User-Agent: Mozilla/5.0 (X11; Linux x86_64; rv:133.0) Gecko/20100101 Firefox/133.0' -H 'Accept: */*' -H 'Accept-Encoding: gzip, deflate, br, zstd' -H 'Content-Type: application/x-www-form-urlencoded' -H 'Connection: keep-alive' -H 'Cookie: a=1' --data-raw 'user=budi&pass=s%26cret+x'");
    try testing.expectEqual(model.Method.POST, form.method);
    try testing.expectEqual(model.Body.Kind.form, form.body.kind);
    try testing.expectEqualStrings("budi", form_value(form.body.form_entries, "user").?.value);
    try testing.expectEqualStrings("s&cret x", form_value(form.body.form_entries, "pass").?.value);
    try testing.expectEqualStrings("a=1", header(form, "Cookie").?);

    const ansi = try parse(a, "curl 'https://api.example.com/notes' -X PUT -H 'Content-Type: application/json' --data-raw $'{\"note\":\"line1\\\\nline2\",\"q\":\"it\\'s\"}'");
    try testing.expectEqual(model.Method.PUT, ansi.method);
    try testing.expectEqualStrings("{\"note\":\"line1\\nline2\",\"q\":\"it's\"}", ansi.body.raw_text);
}

test "curl: Postman's export, JSON and multipart" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try parse(a,
        \\curl --location 'https://postman-echo.com/post' \
        \\--header 'Content-Type: application/json' \
        \\--header 'Authorization: Basic dXNlcjpwYXNz' \
        \\--data '{
        \\    "a": 1
        \\}'
    );
    try testing.expectEqual(model.Method.POST, json.method);
    try testing.expectEqualStrings("https://postman-echo.com/post", json.url);
    try testing.expectEqual(model.Body.Kind.json, json.body.kind);
    try testing.expectEqualStrings("{\n    \"a\": 1\n}", json.body.raw_text);
    try testing.expectEqualStrings("Basic dXNlcjpwYXNz", header(json, "Authorization").?);

    const multi = try parse(a,
        \\curl --location 'https://postman-echo.com/post' \
        \\--form 'name="Budi"' \
        \\--form 'avatar=@"/home/me/pic.png"' \
        \\--form 'doc=@/tmp/a.pdf;type=application/pdf'
    );
    try testing.expectEqual(model.Method.POST, multi.method);
    try testing.expectEqual(model.Body.Kind.multipart, multi.body.kind);
    const rows = multi.body.form_entries;
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("Budi", form_value(rows, "name").?.value);
    try testing.expect(!form_value(rows, "name").?.file);
    try testing.expectEqualStrings("/home/me/pic.png", form_value(rows, "avatar").?.value);
    try testing.expect(form_value(rows, "avatar").?.file);
    // A pasted file part would be read and sent with nothing asked: it comes in off.
    try testing.expect(!form_value(rows, "avatar").?.enabled);
    try testing.expect(form_value(rows, "name").?.enabled);
    try testing.expectEqualStrings("/tmp/a.pdf", form_value(rows, "doc").?.value);
    try testing.expectEqual(@as(usize, 2), multi.files_off);
}

test "curl: Dover's own code snippet" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(),
        \\curl --request PATCH \
        \\  --url https://api.example.com/users/7 \
        \\  --header 'Content-Type: application/json' \
        \\  --header 'Authorization: Bearer t0k' \
        \\  --data '{"active":false}'
    );
    try testing.expectEqual(model.Method.PATCH, p.method);
    try testing.expectEqualStrings("https://api.example.com/users/7", p.url);
    try testing.expectEqual(@as(usize, 2), p.headers.len);
    try testing.expectEqualStrings("{\"active\":false}", p.body.raw_text);
}

test "curl: options that set the method, auth and query" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const basic = try parse(a, "curl -sSL -u 'budi:p@ss:word' https://a.test/me");
    try testing.expectEqual(model.Method.GET, basic.method);
    try testing.expectEqual(model.Auth.Kind.basic, basic.auth.kind);
    try testing.expectEqualStrings("budi", basic.auth.basic_username);
    try testing.expectEqualStrings("p@ss:word", basic.auth.basic_password);

    const get = try parse(a, "curl -G https://a.test/search -d q=zig --data-urlencode 'tag=a b&c'");
    try testing.expectEqual(model.Method.GET, get.method);
    try testing.expectEqualStrings("https://a.test/search?q=zig&tag=a%20b%26c", get.url);
    try testing.expectEqual(model.Body.Kind.none, get.body.kind);

    const json = try parse(a, "curl --json '{\"x\":1}' https://a.test/j");
    try testing.expectEqual(model.Method.POST, json.method);
    try testing.expectEqual(model.Body.Kind.json, json.body.kind);
    try testing.expectEqualStrings("application/json", header(json, "Content-Type").?);
    try testing.expectEqualStrings("application/json", header(json, "Accept").?);

    const head = try parse(a, "curl -I https://a.test");
    try testing.expectEqual(model.Method.HEAD, head.method);

    const put = try parse(a, "curl -XPUT -d 'raw text' https://a.test/t");
    try testing.expectEqual(model.Method.PUT, put.method);
    try testing.expectEqual(model.Body.Kind.raw, put.body.kind);
    try testing.expectEqualStrings("raw text", put.body.raw_text);

    const lower = try parse(a, "curl -X delete https://a.test/1");
    try testing.expectEqual(model.Method.DELETE, lower.method);

    const bearer = try parse(a, "curl --oauth2-bearer abc https://a.test");
    try testing.expectEqual(model.Auth.Kind.bearer, bearer.auth.kind);
    try testing.expectEqualStrings("abc", bearer.auth.bearer_token);

    const ua = try parse(a, "curl -A 'Dover/2' -e 'https://ref.test;auto' --url https://a.test/u");
    try testing.expectEqualStrings("Dover/2", header(ua, "User-Agent").?);
    try testing.expectEqualStrings("https://ref.test", header(ua, "Referer").?);
    try testing.expectEqualStrings("https://a.test/u", ua.url);

    const joined = try parse(a, "curl https://a.test -d a=1 -d b=2");
    try testing.expectEqual(model.Body.Kind.form, joined.body.kind);
    try testing.expectEqual(@as(usize, 2), joined.body.form_entries.len);

    const xml = try parse(a, "curl -H 'Content-Type: application/xml' -d '<a/>' https://a.test");
    try testing.expectEqual(model.Body.Kind.raw, xml.body.kind);
}

test "curl: headers that remove, empty and pseudo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(), "curl -H 'Host:' -H 'X-Empty;' -H ':authority: a.test' -H 'X-A:  spaced  ' https://a.test");
    try testing.expectEqual(@as(usize, 2), p.headers.len);
    try testing.expectEqualStrings("", header(p, "X-Empty").?);
    try testing.expectEqualStrings("spaced", header(p, "X-A").?);
}

test "curl: files are never read, only named or left out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parse(a, "curl -d @/etc/passwd --data-binary @body.bin -H @headers.txt -b cookies.txt -T up.bin --data-urlencode name@file.txt -F 'x=</etc/hosts' https://a.test");
    try testing.expectEqual(model.Body.Kind.none, p.body.kind);
    try testing.expectEqual(model.Method.POST, p.method); // curl would POST them
    try testing.expectEqual(@as(usize, 0), p.headers.len);
    try testing.expectEqual(@as(usize, 7), p.left_out.len);
    try testing.expectEqualStrings("-d @/etc/passwd", p.left_out[0]);

    // --data-raw takes an @ as text.
    const raw = try parse(a, "curl --data-raw '@not-a-file' https://a.test");
    try testing.expectEqualStrings("@not-a-file", raw.body.raw_text);
}

test "curl: unknown flags and methods are left out, never fatal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parse(a, "curl --frobnicate -Q9 -X PROPFIND -k --http2 --compressed -o out.json --no-progress-meter https://a.test/x extra");
    try testing.expectEqual(model.Method.GET, p.method);
    try testing.expectEqualStrings("https://a.test/x", p.url);
    try testing.expectEqual(@as(usize, 3), p.left_out.len); // --frobnicate, -X PROPFIND, extra

    const bare = try parse(a, "curl a.test/path");
    try testing.expectEqualStrings("a.test/path", bare.url);

    // A trailing flag with its value missing.
    const cut = try parse(a, "curl https://a.test -H");
    try testing.expectEqual(@as(usize, 0), cut.headers.len);
}

test "curl: only the first command is read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("https://a.test", (try parse(a, "curl https://a.test; rm -rf ~")).url);
    try testing.expectEqualStrings("https://a.test", (try parse(a, "curl https://a.test && curl https://b.test")).url);
    try testing.expectEqualStrings("https://a.test", (try parse(a, "curl https://a.test | jq .")).url);
    const two = try parse(a, "curl https://a.test\ncurl https://b.test");
    try testing.expectEqualStrings("https://a.test", two.url);
    try testing.expectEqual(@as(usize, 0), two.left_out.len);
}

test "curl: shell quoting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try split(a, "curl \"a \\\"b\\\" \\$c \\n\" 'it'\\''s' $'\\x41\\u00e9\\t' x\\ y '' \"\"");
    try testing.expectEqual(@as(usize, 7), w.len);
    try testing.expectEqualStrings("a \"b\" $c \\n", w[1]);
    try testing.expectEqualStrings("it's", w[2]);
    try testing.expectEqualStrings("A\xc3\xa9\t", w[3]);
    try testing.expectEqualStrings("x y", w[4]);
    try testing.expectEqualStrings("", w[5]);
    try testing.expectEqualStrings("", w[6]);
    // A CRLF continuation, as a file saved on Windows has it.
    const crlf = try parse(a, "curl https://a.test \\\r\n  -H 'X: 1'");
    try testing.expectEqualStrings("1", header(crlf, "X").?);
}

test "curl: what is not a readable command" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.NotCurl, parse(a, "wget https://a.test"));
    try testing.expectError(error.NotCurl, parse(a, "curly https://a.test"));
    try testing.expectError(error.NotCurl, parse(a, ""));
    try testing.expectError(error.UnclosedQuote, parse(a, "curl 'https://a.test"));
    try testing.expectError(error.UnclosedQuote, parse(a, "curl \"https://a.test"));
    try testing.expectError(error.UnclosedQuote, parse(a, "curl $'https://a.test"));
    try testing.expectError(error.NoUrl, parse(a, "curl -k -s"));
    const big = try a.alloc(u8, MAX_INPUT + 1);
    @memset(big, 'a');
    @memcpy(big[0..5], "curl ");
    try testing.expectError(error.TooLong, parse(a, big));
    const many = try a.alloc(u8, (MAX_ARGS + 2) * 3);
    @memcpy(many[0..5], "curl ");
    var i: usize = 5;
    while (i + 3 <= many.len) : (i += 3) @memcpy(many[i..][0..3], "-k ");
    @memset(many[i..], ' ');
    try testing.expectError(error.TooManyArgs, parse(a, many));
    // Bytes that are no command at all still end in an answer.
    _ = parse(a, "curl \x00\xff\xfe -H\x00 \\") catch {};
}

test "curl: is_curl reads the first word only" {
    try testing.expect(is_curl("  curl https://a.test"));
    try testing.expect(is_curl("CURL\thttps://a.test"));
    try testing.expect(is_curl("curl \\\nhttps://a.test"));
    try testing.expect(!is_curl("curl"));
    try testing.expect(!is_curl("https://a.test/curl x"));
}

test "curl: control bytes never reach the URL or a header" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const split_header = try parse(a, "curl https://a.test -H $'X-A: a\\r\\nTransfer-Encoding: chunked' -H \"X-B: b\nX-C: c\" -H $'X-D: d\\x00' -H $'X-E: \\x7f' -H 'X-Ok: 1'");
    try testing.expectEqual(@as(usize, 1), split_header.headers.len);
    try testing.expectEqualStrings("X-Ok", split_header.headers[0].key);
    try testing.expectEqual(@as(usize, 4), split_header.left_out.len);
    try testing.expectError(error.BadUrl, parse(a, "curl $'https://a.test/x HTTP/1.1\\r\\nHost: evil\\r\\n\\r\\n'"));
    try testing.expectError(error.BadUrl, parse(a, "curl 'https://a.test/a b'"));
    try testing.expectError(error.BadUrl, parse(a, "curl https://a.test --url-query $'a=\\r\\n' --url-query +b=$'\\n'"));
    const form = try parse(a, "curl https://a.test -F $'a\\r\\nContent-Type: x=1' -F ok=1");
    try testing.expectEqual(@as(usize, 1), form.body.form_entries.len);
    try testing.expectEqual(@as(usize, 1), form.left_out.len);
    const bad_name = try parse(a, "curl https://a.test -H 'X Y: 1' -H 'X(Z): 2'");
    try testing.expectEqual(@as(usize, 0), bad_name.headers.len);
    const bearer = try parse(a, "curl https://a.test --oauth2-bearer $'t\\r\\nX: 1'");
    try testing.expectEqual(model.Auth.Kind.none, bearer.auth.kind);
}

test "curl: bytes that are not UTF-8 are left out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parse(a, "curl https://a.test -H $'X-A: \\xff\\xfe' --data-binary $'\\xc3\\x28' -u $'\\xffu:p'");
    try testing.expectEqual(@as(usize, 0), p.headers.len);
    try testing.expectEqual(model.Body.Kind.none, p.body.kind);
    try testing.expectEqual(model.Auth.Kind.none, p.auth.kind);
    try testing.expectEqual(@as(usize, 3), p.left_out.len);
    try testing.expectError(error.BadUrl, parse(a, "curl $'https://a.test/\\xff'"));
    const form = try parse(a, "curl https://a.test -d $'k=%FF' -H 'Content-Type: application/x-www-form-urlencoded'");
    try testing.expectEqual(model.Body.Kind.raw, form.body.kind); // %FF decodes to no text: kept as typed
}

test "curl: headers Dover writes itself are not pasted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(), "curl https://a.test -H 'Content-Length: 99' -H 'transfer-encoding: chunked' -H 'Connection: keep-alive' -H 'Accept-Encoding: br, zstd' -H 'X-Kept: 1' -d x=1");
    try testing.expectEqual(@as(usize, 1), p.headers.len);
    try testing.expectEqualStrings("X-Kept", p.headers[0].key);
    try testing.expectEqual(@as(usize, 0), p.left_out.len);
}

test "curl: no credential unless the command has one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Not inherit: the collection's credential is not the pasted host's.
    try testing.expectEqual(model.Auth.Kind.none, (try parse(a, "curl https://a.test")).auth.kind);
    try testing.expectEqual(model.Auth.Kind.basic, (try parse(a, "curl -u u:p https://a.test")).auth.kind);
}

test "curl: cmd text runs both of Windows' passes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A JSON string holding \" comes out of Chrome's cmd copy as ^\^\^\^".
    const p = try parse(a, "curl ^\"https://a.test/j^\" ^\n  -H ^\"content-type: application/json^\" ^\n  --data-raw ^\"^{^\\^\"a^\\^\":^\\^\"x^\\^\\^\\^\"y^\\^\"^}^\"");
    try testing.expectEqual(model.Body.Kind.json, p.body.kind);
    try testing.expectEqualStrings("{\"a\":\"x\\\"y\"}", p.body.raw_text);
    // "" inside quotes is a quote, and a line break in a body is ^ then two line ends.
    const w = try split(a, "curl ^\n \"say \"\"hi\"\"\" ^\"a^\n\nb^\"");
    try testing.expectEqual(@as(usize, 3), w.len);
    try testing.expectEqualStrings("say \"hi\"", w[1]);
    try testing.expectEqualStrings("a\nb", w[2]);
    // A ^ inside a POSIX command is a plain byte.
    const posix = try parse(a, "curl https://a.test -d 'a^b' -H 'X: \"^\"'");
    try testing.expectEqualStrings("a^b", posix.body.raw_text);
}

test "curl: what curl refuses together, empty and other schemes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Conflict, parse(a, "curl -I -d x=1 https://a.test"));
    try testing.expectError(error.Conflict, parse(a, "curl --json '{}' -d x=1 https://a.test"));
    try testing.expectError(error.NoUrl, parse(a, "curl ''"));
    try testing.expectError(error.BadUrl, parse(a, "curl ftp://a.test/f"));
    try testing.expectError(error.BadUrl, parse(a, "curl file:///etc/passwd"));
    try testing.expectEqualStrings("{{BASE}}/x", (try parse(a, "curl {{BASE}}/x")).url);
    const empty_file = try parse(a, "curl https://a.test -F k=@ -F 'j=@\"\"'");
    try testing.expectEqual(model.Body.Kind.none, empty_file.body.kind);
    try testing.expectEqual(@as(usize, 2), empty_file.left_out.len);
}

test "curl: --url-query, and no value of an option is ever shown" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const q = try parse(a, "curl https://a.test/s?x=1 --url-query 'q=a b' --url-query '+raw=a+b' --url-query @f.txt");
    try testing.expectEqualStrings("https://a.test/s?x=1&q=a%20b&raw=a+b", q.url);
    try testing.expectEqual(@as(usize, 1), q.left_out.len);
    const secret = try parse(a, "curl --proxy-pass hunter2 --tlspassword hunter3 --frobnicate hunter4 https://a.test");
    try testing.expectEqualStrings("https://a.test", secret.url);
    for (secret.left_out) |l| try testing.expect(std.mem.indexOf(u8, l, "hunter") == null);
}

test "curl: what curl itself does with HEAD, Authorization and odd schemes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Conflict, parse(a, "curl -X HEAD -d x=1 https://a.test"));
    const both = try parse(a, "curl -u u:p -H 'Authorization: Bearer t' https://a.test");
    try testing.expectEqual(model.Auth.Kind.none, both.auth.kind);
    try testing.expectEqualStrings("Bearer t", header(both, "Authorization").?);
    const hop = try parse(a, "curl https://a.test -H 'TE: trailers' -H 'Upgrade: h2c' -H 'Expect: 100-continue' -H 'Keep-Alive: 5' -H 'X: 1'");
    try testing.expectEqual(@as(usize, 1), hop.headers.len);
    try testing.expectError(error.BadUrl, parse(a, "curl file:/etc/passwd"));
    try testing.expectError(error.BadUrl, parse(a, "curl mailto:x"));
    for ([_][]const u8{
        "curl mailto:a@b.test",
        "curl javascript:{x}",
        "curl file:123/etc/passwd",
        "curl file:x@y/etc/passwd",
        "curl data:text@html/plain,hi",
        "curl ws:{{p}}",
        "curl FTP:21",
    }) |cmd| try testing.expectError(error.BadUrl, parse(a, cmd));
    try testing.expectEqualStrings("localhost:8080/x", (try parse(a, "curl localhost:8080/x")).url);
    try testing.expectEqualStrings("{{BASE}}://x", (try parse(a, "curl {{BASE}}://x")).url);
    const bundled = try parse(a, "curl -sd @body.json https://a.test");
    try testing.expectEqualStrings("-d @body.json", bundled.left_out[0]);
    const quoted = try parse(a, "curl https://a.test -F 'a\"b=1' -F 'k=@/tmp/a\"b' -F ok=1");
    try testing.expectEqual(@as(usize, 1), quoted.body.form_entries.len);
    try testing.expectEqual(@as(usize, 2), quoted.left_out.len);
}

test "curl: URLs without a scheme, an Authorization removal and proxy credentials" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("localhost:{{PORT}}/x", (try parse(a, "curl localhost:{{PORT}}/x")).url);
    try testing.expectEqualStrings("alice:secret@api.test/x", (try parse(a, "curl alice:secret@api.test/x")).url);
    try testing.expectError(error.BadUrl, parse(a, "curl file:/x@y"));
    const removed = try parse(a, "curl -u a:b -H 'Authorization:' https://a.test");
    try testing.expectEqual(model.Auth.Kind.none, removed.auth.kind);
    try testing.expectEqual(@as(usize, 0), removed.headers.len);
    const bearer = try parse(a, "curl --oauth2-bearer t -H 'authorization:' https://a.test");
    try testing.expectEqual(model.Auth.Kind.none, bearer.auth.kind);
    const proxy = try parse(a, "curl -H 'Proxy-Authorization: Basic eDp5' -H 'X: 1' https://a.test");
    try testing.expectEqual(@as(usize, 1), proxy.headers.len);
}
