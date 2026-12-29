const std = @import("std");
const model = @import("../../../model/root.zig");

// A curl command turned into a request. The text is untrusted (it comes off the clipboard), so
// nothing here touches the disk: an `@file` the command names stays a path, as a multipart file
// part (which the send's file consent gate then rules on), or is left out and said in `left_out`.

pub const MAX_INPUT: usize = 256 << 10;
pub const MAX_ARGS: usize = 2048;

pub const Error = error{ NotCurl, TooLong, TooManyArgs, UnclosedQuote, NoUrl, OutOfMemory };

pub const Parsed = struct {
    method: model.Method = .GET,
    url: []const u8 = "",
    headers: []const model.KeyValueEntry = &.{},
    body: model.Body = .{},
    auth: model.Auth = .{},
    // What the command asks for that the request cannot hold, each as the user wrote it.
    left_out: []const []const u8 = &.{},
};

// Whether pasted text reads as a curl command: the word curl, then a space or a line break.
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

// Splits like a shell would, up to the first `;`, `|`, `&&` or line end that ends the command.
// Windows cmd text (Chrome's "Copy as cURL (cmd)") is told by its `^` escapes and read by cmd's
// rules instead.
pub fn split(a: std.mem.Allocator, text: []const u8) Error![]const []const u8 {
    if (text.len > MAX_INPUT) return error.TooLong;
    return if (is_cmd(text)) split_cmd(a, text) else split_posix(a, text);
}

fn is_cmd(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "^\n") != null or
        std.mem.indexOf(u8, text, "^\r\n") != null or
        std.mem.indexOf(u8, text, " ^\"") != null;
}

const Words = struct {
    list: std.ArrayList([]const u8) = .empty,
    cur: std.ArrayList(u8) = .empty,
    open: bool = false, // a word has begun, even an empty one ('' is a word)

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
                // A line break outside quotes ends the command, unless nothing has been said yet.
                try w.end(a);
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

// Inside "...": a backslash escapes only $ ` " \ and a line break, as in sh.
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
                var buf: [4]u8 = undefined;
                const cp = std.math.cast(u21, got.value) orelse 0xFFFD;
                const len = std.unicode.utf8Encode(cp, &buf) catch std.unicode.utf8Encode(0xFFFD, &buf) catch unreachable;
                if (got.len == 0) {
                    try w.add(a, &.{ '\\', n });
                } else {
                    try w.add(a, buf[0..len]);
                    i += got.len;
                }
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

// cmd: `^` escapes the next byte (a `^` line end continues the line), "..." groups, and inside
// it a `\"` is a quote, as the C runtime splits a Windows command line.
fn split_cmd(a: std.mem.Allocator, s: []const u8) Error![]const []const u8 {
    var w: Words = .{};
    var quoted = false;
    var i: usize = 0;
    while (i < s.len) {
        var c = s[i];
        if (c == '^' and i + 1 < s.len) {
            const n = s[i + 1];
            if (n == '\n') {
                i += 2;
                continue;
            }
            if (n == '\r' and i + 2 < s.len and s[i + 2] == '\n') {
                i += 3;
                continue;
            }
            // An escaped quote is still a quote to the C runtime: only cmd is told to pass it on.
            c = n;
            i += 1;
        }
        if (c == '\\') {
            // Backslashes count only before a quote: 2n+1 of them make n and a literal quote.
            var run: usize = 0;
            while (i + run < s.len and s[i + run] == '\\') run += 1;
            var j = i + run;
            if (j + 1 < s.len and s[j] == '^' and s[j + 1] == '"') j += 1;
            if (j < s.len and s[j] == '"') {
                var k: usize = 0;
                while (k < run / 2) : (k += 1) try w.add(a, "\\");
                if (run % 2 == 1) {
                    try w.add(a, "\"");
                    i = j + 1;
                } else i = j;
                continue;
            }
            var k: usize = 0;
            while (k < run) : (k += 1) try w.add(a, "\\");
            i += run;
            continue;
        }
        if (c == '"') {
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
        if (!quoted and (c == '\r' or c == '\n')) {
            try w.end(a);
            if (w.list.items.len > 1) break;
            i += 1;
            continue;
        }
        if (!quoted and (c == '&' or c == '|')) {
            try w.end(a);
            break;
        }
        try w.add(a, &.{c});
        i += 1;
    }
    if (quoted) return error.UnclosedQuote;
    try w.end(a);
    return w.list.toOwnedSlice(a);
}

const Opt = enum {
    request,
    header,
    data, // -d, --data, --data-ascii: an @file is read by curl
    data_raw, // an @ is literal
    data_binary,
    data_urlencode,
    json,
    form,
    form_string,
    user,
    cookie,
    get,
    head,
    url,
    user_agent,
    referer,
    oauth2_bearer,
    upload_file, // -T sends a file; left out
    ignore_value, // takes a value that does not change the request
    ignore,
};

const long_opts = std.StaticStringMap(Opt).initComptime(.{
    .{ "request", .request },                        .{ "header", .header },               .{ "data", .data },
    .{ "data-ascii", .data },                        .{ "data-raw", .data_raw },           .{ "data-binary", .data_binary },
    .{ "data-urlencode", .data_urlencode },          .{ "json", .json },                   .{ "form", .form },
    .{ "form-string", .form_string },                .{ "user", .user },                   .{ "cookie", .cookie },
    .{ "get", .get },                                .{ "head", .head },                   .{ "url", .url },
    .{ "user-agent", .user_agent },                  .{ "referer", .referer },             .{ "oauth2-bearer", .oauth2_bearer },
    .{ "upload-file", .upload_file },
    // Read for their value only: none of them changes what is sent.
                   .{ "output", .ignore_value },         .{ "connect-timeout", .ignore_value },
    .{ "max-time", .ignore_value },                  .{ "retry", .ignore_value },          .{ "retry-delay", .ignore_value },
    .{ "retry-max-time", .ignore_value },            .{ "proxy", .ignore_value },          .{ "proxy-user", .ignore_value },
    .{ "noproxy", .ignore_value },                   .{ "cacert", .ignore_value },         .{ "capath", .ignore_value },
    .{ "cert", .ignore_value },                      .{ "cert-type", .ignore_value },      .{ "key", .ignore_value },
    .{ "key-type", .ignore_value },                  .{ "pass", .ignore_value },           .{ "ciphers", .ignore_value },
    .{ "tls-max", .ignore_value },                   .{ "write-out", .ignore_value },      .{ "cookie-jar", .ignore_value },
    .{ "resolve", .ignore_value },                   .{ "connect-to", .ignore_value },     .{ "limit-rate", .ignore_value },
    .{ "max-redirs", .ignore_value },                .{ "interface", .ignore_value },      .{ "dns-servers", .ignore_value },
    .{ "dump-header", .ignore_value },               .{ "trace", .ignore_value },          .{ "trace-ascii", .ignore_value },
    .{ "stderr", .ignore_value },                    .{ "proto", .ignore_value },          .{ "proto-redir", .ignore_value },
    .{ "speed-limit", .ignore_value },               .{ "speed-time", .ignore_value },     .{ "continue-at", .ignore_value },
    .{ "range", .ignore_value },                     .{ "unix-socket", .ignore_value },    .{ "abstract-unix-socket", .ignore_value },
    .{ "expect100-timeout", .ignore_value },         .{ "keepalive-time", .ignore_value }, .{ "config", .ignore_value },
    .{ "time-cond", .ignore_value },                 .{ "local-port", .ignore_value },     .{ "pinnedpubkey", .ignore_value },
    .{ "crlfile", .ignore_value },                   .{ "aws-sigv4", .ignore_value },      .{ "variable", .ignore_value },
    .{ "create-file-mode", .ignore_value },          .{ "output-dir", .ignore_value },     .{ "parallel-max", .ignore_value },
    .{ "happy-eyeballs-timeout-ms", .ignore_value },
    // Flags with no value that leave the request as it is.
    .{ "insecure", .ignore },             .{ "location", .ignore },
    .{ "location-trusted", .ignore },                .{ "silent", .ignore },               .{ "show-error", .ignore },
    .{ "verbose", .ignore },                         .{ "include", .ignore },              .{ "compressed", .ignore },
    .{ "http1.0", .ignore },                         .{ "http1.1", .ignore },              .{ "http2", .ignore },
    .{ "http2-prior-knowledge", .ignore },           .{ "http3", .ignore },                .{ "http3-only", .ignore },
    .{ "fail", .ignore },                            .{ "fail-with-body", .ignore },       .{ "no-buffer", .ignore },
    .{ "globoff", .ignore },                         .{ "netrc", .ignore },                .{ "progress-bar", .ignore },
    .{ "remote-name", .ignore },                     .{ "remote-header-name", .ignore },   .{ "path-as-is", .ignore },
    .{ "raw", .ignore },                             .{ "tr-encoding", .ignore },          .{ "no-keepalive", .ignore },
    .{ "ssl-no-revoke", .ignore },                   .{ "tlsv1", .ignore },                .{ "tlsv1.2", .ignore },
    .{ "tlsv1.3", .ignore },                         .{ "ipv4", .ignore },                 .{ "ipv6", .ignore },
    .{ "junk-session-cookies", .ignore },            .{ "no-progress-meter", .ignore },    .{ "show-headers", .ignore },
    .{ "styled-output", .ignore },                   .{ "disable", .ignore },              .{ "anyauth", .ignore },
    .{ "basic", .ignore },                           .{ "digest", .ignore },               .{ "ntlm", .ignore },
    .{ "negotiate", .ignore },                       .{ "parallel", .ignore },             .{ "fail-early", .ignore },
    .{ "remote-time", .ignore },                     .{ "create-dirs", .ignore },          .{ "ssl", .ignore },
    .{ "ssl-reqd", .ignore },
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
        'o', 'm', 'x', 'U', 'E', 'w', 'c', 'D', 'r', 'C', 'K', 'Y', 'y', 'z', 'Q', 'P', 't' => .ignore_value,
        'k', 'L', 's', 'S', 'v', 'i', 'f', 'N', 'g', 'n', '#', 'O', 'J', 'R', 'Z', '4', '6', 'j', 'q', 'l', 'B', 'p', 'M', 'V', 'h', '0', '1', '2', '3' => .ignore,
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
    json: bool = false,
    posts: bool = false, // a data option was given, even one left out: curl would POST
    form: std.ArrayList(model.KeyValueEntry) = .empty,
    auth: model.Auth = .{},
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
            if (arg.len == 2) continue; // "--": the rest are positional in curl, rare enough to read on
            const name = arg[2..];
            const opt = long_opts.get(name) orelse no_opt(name) orelse {
                try st.leave(arg, null);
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
                    try st.leave(arg, null);
                    break;
                };
                if (!takes_value(opt)) {
                    try apply(&st, opt, arg, "");
                    continue;
                }
                if (k + 1 < arg.len) {
                    try apply(&st, opt, arg[0..2], arg[k + 1 ..]);
                } else if (i < args.len) {
                    try apply(&st, opt, arg[k - 1 .. k + 1], args[i]);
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
        .data, .data_binary, .data_raw, .data_urlencode, .json => st.posts = true,
        else => {},
    }
    switch (opt) {
        .request => st.method = v,
        .header => try add_header(st, flag, v),
        .data, .data_binary => {
            if (v.len > 0 and v[0] == '@') return st.leave(flag, v);
            try st.data.append(a, v);
        },
        .data_raw => try st.data.append(a, v),
        .data_urlencode => try st.data.append(a, (try urlencode_arg(a, v)) orelse return st.leave(flag, v)),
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
    if (v.len > 0 and v[0] == '@') return st.leave(flag, v); // headers from a file
    if (std.mem.indexOfScalar(u8, v, ':')) |c| {
        const name = std.mem.trim(u8, v[0..c], " \t");
        const value = std.mem.trim(u8, v[c + 1 ..], " \t");
        // "Name:" with nothing after it removes a header curl would send: nothing to add.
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

// --data-urlencode content | =content | name=content; the @file forms are left out (null).
fn urlencode_arg(a: std.mem.Allocator, v: []const u8) !?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, v, '=');
    const at = std.mem.indexOfScalar(u8, v, '@');
    if (at) |p| if (eq == null or p < eq.?) return null;
    var out: std.ArrayList(u8) = .empty;
    if (eq) |p| {
        if (p > 0) {
            try out.appendSlice(a, v[0..p]);
            try out.append(a, '=');
        }
        try percent_encode(a, &out, v[p + 1 ..]);
    } else try percent_encode(a, &out, v);
    return try out.toOwnedSlice(a);
}

fn percent_encode(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(a, c);
        } else {
            try out.print(a, "%{X:0>2}", .{c});
        }
    }
}

// -F name=value, name=@path[;type=...][;filename=...], name=<path (its content as the value).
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
    try st.form.append(st.a, .{ .id = "", .key = name, .value = value, .file = file });
}

fn finish(st: *State) Error!Parsed {
    const a = st.a;
    var url = st.url orelse pick_url(st.positional.items) orelse return error.NoUrl;
    for (st.positional.items) |p| if (p.ptr != url.ptr) try st.leave(p, null);

    const data = try std.mem.join(a, if (st.json) "" else "&", st.data.items);
    const has_data = st.data.items.len > 0;
    if (st.get and has_data) {
        const sep: []const u8 = if (std.mem.indexOfScalar(u8, url, '?') == null) "?" else "&";
        url = try std.mem.concat(a, u8, &.{ url, sep, data });
    }

    if (st.json) {
        if (header_index(st.headers.items, "Content-Type") == null) try put_header(st, "Content-Type", "application/json");
        if (header_index(st.headers.items, "Accept") == null) try put_header(st, "Accept", "application/json");
    }

    var out: Parsed = .{ .url = url, .auth = st.auth };
    if (st.form.items.len > 0) {
        out.body = .{ .kind = .multipart, .form_entries = try st.form.toOwnedSlice(a) };
    } else if (has_data and !st.get) {
        out.body = try body_for(a, data, content_type(st.headers.items));
    }

    const inferred: model.Method = if (st.head) .HEAD else if (out.body.kind != .none or (st.posts and !st.get)) .POST else .GET;
    out.method = inferred;
    if (st.method) |m| {
        if (method_of(m)) |known| out.method = known else try st.leave("-X", m);
    }
    out.headers = try st.headers.toOwnedSlice(a);
    out.left_out = try st.left_out.toOwnedSlice(a);
    return out;
}

// The URL among the bare words: the first that reads like one, else the first.
fn pick_url(words: []const []const u8) ?[]const u8 {
    for (words) |w| {
        if (std.mem.indexOf(u8, w, "://") != null or std.mem.startsWith(u8, w, "{{")) return w;
    }
    return if (words.len > 0) words[0] else null;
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

// key=value&... with each part decoded; null when a part has no "=", which a form would not hold.
fn form_pairs(a: std.mem.Allocator, data: []const u8) !?[]const model.KeyValueEntry {
    var rows: std.ArrayList(model.KeyValueEntry) = .empty;
    var it = std.mem.splitScalar(u8, data, '&');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n == MAX_ARGS) return null;
        if (part.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse return null;
        try rows.append(a, .{ .id = "", .key = try decode(a, part[0..eq]), .value = try decode(a, part[eq + 1 ..]) });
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
    // A file stays a path: the send's file consent gate decides whether it is read.
    try testing.expectEqualStrings("/home/me/pic.png", form_value(rows, "avatar").?.value);
    try testing.expect(form_value(rows, "avatar").?.file);
    try testing.expectEqualStrings("/tmp/a.pdf", form_value(rows, "doc").?.value);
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
