const std = @import("std");
const model = @import("../../../model/root.zig");
const lex = @import("js_lex.zig");

// Rewrites an imported Postman / Insomnia / Bruno script onto the dover.* API, token by token
// (js_lex.zig), so text inside strings, comments, template text and regex literals is never
// touched. A call with no Dover equivalent is left as written and the script gets one leading
// `// dover:` line naming what needs a manual port; the importer counts those scripts.

pub const Dialect = enum { postman, insomnia, bruno };

pub const Converted = struct {
    text: []const u8,
    flagged: bool,
};

pub const note_prefix = "// dover: no Dover equivalent, port by hand: ";

pub fn convert(a: std.mem.Allocator, dialect: Dialect, src: []const u8) !Converted {
    if (src.len == 0) return .{ .text = src, .flagged = false };
    const toks = try lex.tokenize(a, src);
    var sig: std.ArrayList(u32) = .empty;
    for (toks, 0..) |t, i| if (t.kind != .space and t.kind != .comment) try sig.append(a, @intCast(i));
    if (sig.items.len == 0) return .{ .text = src, .flagged = false };

    var c: Conv = .{ .a = a, .src = src, .toks = toks, .sig = sig.items, .dialect = dialect };
    try c.collect_declared();
    const n = sig.items.len;
    const body = try c.render(0, n);
    const head = src[0..toks[sig.items[0]].start];
    const tail = src[toks[sig.items[n - 1]].end..];

    var out: std.ArrayList(u8) = .empty;
    if (c.flags.items.len > 0) {
        try out.appendSlice(a, note_prefix);
        for (c.flags.items, 0..) |f, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, f);
        }
        try out.append(a, '\n');
    }
    try out.appendSlice(a, head);
    try out.appendSlice(a, body);
    try out.appendSlice(a, tail);
    return .{ .text = out.items, .flagged = c.flags.items.len > 0 };
}

// Both scripts of a request; `notes` counts each script that came back flagged.
pub fn convert_script(a: std.mem.Allocator, dialect: Dialect, s: model.Script, notes: *u32) !model.Script {
    var out = s;
    const pre = try convert(a, dialect, s.pre_request);
    const post = try convert(a, dialect, s.post_response);
    out.pre_request = pre.text;
    out.post_response = post.text;
    notes.* += @intFromBool(pre.flagged) + @intFromBool(post.flagged);
    return out;
}

pub const Tree = struct {
    folders: []const model.Folder,
    requests: []const model.Request,
};

// A copy of an imported subtree with every request's scripts converted.
pub fn convert_tree(a: std.mem.Allocator, dialect: Dialect, folders: []const model.Folder, requests: []const model.Request, notes: *u32) !Tree {
    const reqs = try a.alloc(model.Request, requests.len);
    for (requests, reqs) |r, *dst| {
        dst.* = r;
        dst.script = try convert_script(a, dialect, r.script, notes);
    }
    const flds = try a.alloc(model.Folder, folders.len);
    for (folders, flds) |f, *dst| {
        const sub = try convert_tree(a, dialect, f.folders, f.requests, notes);
        dst.* = f;
        dst.folders = sub.folders;
        dst.requests = sub.requests;
    }
    return .{ .folders = flds, .requests = reqs };
}

// The dover.expect words prelude.js defines. A chai chain using anything else is flagged
// instead of converted, so a converted assertion never silently passes on an unknown word.
pub const expect_words = [_][]const u8{
    "to",          "be",       "been",   "is",      "that",   "which",     "and",      "has",
    "have",        "with",     "at",     "of",      "same",   "does",      "not",      "deep",
    "ok",          "exist",    "true",   "false",   "null",   "undefined", "empty",    "equal",
    "equals",      "eq",       "eql",    "a",       "an",     "property",  "include",  "contain",
    "includes",    "contains", "string", "below",   "above",  "lt",        "lessThan", "gt",
    "greaterThan", "least",    "gte",    "most",    "lte",    "within",    "oneOf",    "lengthOf",
    "length",      "keys",     "match",  "matches", "status",
};

// The expect words that are functions: one not called asserts nothing.
const expect_fn_words = [_][]const u8{
    "equal",    "equals",      "eq",       "eql",    "a",       "an",     "property", "include",
    "contain",  "includes",    "contains", "string", "below",   "above",  "lt",       "lessThan",
    "gt",       "greaterThan", "least",    "gte",    "most",    "lte",    "within",   "oneOf",
    "lengthOf", "length",      "keys",     "match",  "matches", "status",
};
const include_words = [_][]const u8{ "include", "contain", "includes", "contains" };

const store_methods = [_][]const u8{ "get", "set", "unset", "has", "toObject" };
const read_methods = [_][]const u8{ "get", "has", "toObject" };

// Postman's named status assertions (pm.response.to.be.<name>).
const status_names = [_]struct { []const u8, []const u8 }{
    .{ "ok", "200" },           .{ "accepted", "202" },  .{ "badRequest", "400" },
    .{ "unauthorized", "401" }, .{ "forbidden", "403" }, .{ "notFound", "404" },
    .{ "rateLimited", "429" },
};
const status_classes = [_]struct { []const u8, []const u8 }{
    .{ "info", "1" },        .{ "success", "2" },     .{ "redirection", "3" },
    .{ "clientError", "4" }, .{ "serverError", "5" },
};

// Globals other clients provide that Dover has no counterpart for.
const foreign_globals = [_][]const u8{ "CryptoJS", "cheerio", "tv4", "xml2Json" };

const bruno_body = "(function () { try { return dover.response.json(); } catch (e) { return dover.response.text(); } })()";

const Match = struct { end: usize, text: []const u8 };
const Range = struct { lo: usize, hi: usize };

const Conv = struct {
    a: std.mem.Allocator,
    src: []const u8,
    toks: []const lex.Token,
    sig: []const u32,
    dialect: Dialect,
    flags: std.ArrayList([]const u8) = .empty,
    declared: std.StringHashMapUnmanaged(void) = .empty,

    fn tok(c: *const Conv, p: usize) lex.Token {
        return c.toks[c.sig[p]];
    }
    fn txt(c: *const Conv, p: usize) []const u8 {
        return c.tok(p).text(c.src);
    }
    fn is(c: *const Conv, p: usize, hi: usize, s: []const u8) bool {
        if (p >= hi) return false;
        const k = c.tok(p).kind;
        return (k == .punct or k == .ident) and std.mem.eql(u8, c.txt(p), s);
    }
    fn is_ident(c: *const Conv, p: usize, hi: usize) bool {
        return p < hi and c.tok(p).kind == .ident;
    }
    fn is_member(c: *const Conv, p: usize) bool {
        return p > 0 and (std.mem.eql(u8, c.txt(p - 1), ".") or std.mem.eql(u8, c.txt(p - 1), "?."));
    }
    fn is_declared(c: *const Conv, name: []const u8) bool {
        return c.declared.contains(name);
    }
    fn declare(c: *Conv, p: usize) !void {
        try c.declared.put(c.a, c.txt(p), {});
    }
    fn bytes(c: *const Conv, r: Range) []const u8 {
        if (r.lo >= r.hi) return "";
        return c.src[c.tok(r.lo).start..c.tok(r.hi - 1).end];
    }

    fn flag(c: *Conv, comptime fmt: []const u8, args: anytype) !void {
        const label = try std.fmt.allocPrint(c.a, fmt, args);
        for (c.flags.items) |f| if (std.mem.eql(u8, f, label)) return;
        try c.flags.append(c.a, label);
    }

    // Names the script binds itself (var/let/const declarators and destructuring patterns,
    // function and class names, parameters, catch bindings): a script with its own `res` or
    // `environment` is left alone for that name. Over-collecting only skips a rewrite.
    fn collect_declared(c: *Conv) !void {
        const n = c.sig.len;
        for (0..n) |p| {
            const t = c.txt(p);
            if (c.tok(p).kind != .ident and c.tok(p).kind != .punct) continue;
            if (std.mem.eql(u8, t, "var") or std.mem.eql(u8, t, "let") or std.mem.eql(u8, t, "const")) {
                try c.declarators(p + 1, n);
            } else if (std.mem.eql(u8, t, "function") or std.mem.eql(u8, t, "class")) {
                var q = p + 1;
                if (c.is_ident(q, n)) {
                    try c.declare(q);
                    q += 1;
                }
                if (t[0] == 'f' and c.is(q, n, "(")) if (c.close_of(q, n)) |e| try c.params(q + 1, e);
            } else if (std.mem.eql(u8, t, "catch") and c.is(p + 1, n, "(")) {
                if (c.close_of(p + 1, n)) |e| try c.params(p + 2, e);
            } else if (std.mem.eql(u8, t, "=>") and p > 0) {
                if (c.is_ident(p - 1, n)) try c.declare(p - 1);
                if (c.is(p - 1, n, ")")) if (c.open_of(p - 1)) |o| try c.params(o + 1, p - 1);
            }
        }
    }

    // `a = 1, { b, c: d } = o, [e] = l`: each declarator's name or every name in its pattern.
    fn declarators(c: *Conv, lo: usize, hi: usize) !void {
        var q = lo;
        while (q < hi) {
            if (c.is_ident(q, hi)) {
                try c.declare(q);
            } else if (c.is(q, hi, "{") or c.is(q, hi, "[")) {
                const close = c.close_of(q, hi) orelse return;
                try c.params(q + 1, close);
                q = close;
            } else return;
            // Past the initializer, to the next declarator or the end of the statement.
            var d: i32 = 0;
            q += 1;
            while (q < hi) : (q += 1) {
                if (d == 0 and c.line_break_before(q) and !c.continues(q - 1, q)) return;
                const step = c.depth_step(q);
                if (d == 0 and step < 0) return;
                if (d == 0 and c.is(q, hi, ";")) return;
                if (d == 0 and c.is(q, hi, ",")) break;
                d += step;
            }
            q += 1;
        }
    }
    fn params(c: *Conv, lo: usize, hi: usize) !void {
        for (lo..hi) |q| if (c.tok(q).kind == .ident) try c.declare(q);
    }

    fn depth_step(c: *const Conv, p: usize) i32 {
        return switch (c.tok(p).kind) {
            .template_head => 1,
            .template_tail => -1,
            .punct => blk: {
                const t = c.txt(p);
                if (t.len != 1) break :blk 0;
                break :blk switch (t[0]) {
                    '(', '[', '{' => 1,
                    ')', ']', '}' => -1,
                    else => 0,
                };
            },
            else => 0,
        };
    }

    // The bracket closing the one opened at `p`.
    fn close_of(c: *const Conv, p: usize, hi: usize) ?usize {
        var d: i32 = 0;
        var q = p;
        while (q < hi) : (q += 1) {
            d += c.depth_step(q);
            if (d == 0) return q;
        }
        return null;
    }
    fn open_of(c: *const Conv, p: usize) ?usize {
        var d: i32 = 0;
        var q = p + 1;
        while (q > 0) {
            q -= 1;
            d += c.depth_step(q);
            if (d == 0) return q;
        }
        return null;
    }

    // Comma-separated arguments between `(` at `open` and `)` at `close`.
    fn split_args(c: *Conv, open: usize, close: usize) ![]const Range {
        var out: std.ArrayList(Range) = .empty;
        if (close == open + 1) return out.items;
        var d: i32 = 0;
        var lo = open + 1;
        for (open + 1..close) |q| {
            d += c.depth_step(q);
            if (d == 0 and c.is(q, close, ",")) {
                try out.append(c.a, .{ .lo = lo, .hi = q });
                lo = q + 1;
            }
        }
        try out.append(c.a, .{ .lo = lo, .hi = close });
        return out.items;
    }

    // `.name` segments after `p`: their positions.
    fn chain(c: *Conv, p: usize, hi: usize) ![]const usize {
        var out: std.ArrayList(usize) = .empty;
        var q = p + 1;
        while (c.is(q, hi, ".") and c.is_ident(q + 1, hi)) : (q += 2) try out.append(c.a, q + 1);
        return out.items;
    }

    fn render(c: *Conv, lo: usize, hi: usize) error{OutOfMemory}![]const u8 {
        if (lo >= hi) return "";
        var buf: std.ArrayList(u8) = .empty;
        var cursor: usize = c.tok(lo).start;
        var p = lo;
        while (p < hi) {
            if (try c.rule(p, hi)) |m| {
                std.debug.assert(m.end > p and m.end <= hi);
                try buf.appendSlice(c.a, c.src[cursor..c.tok(p).start]);
                try buf.appendSlice(c.a, m.text);
                cursor = c.tok(m.end - 1).end;
                p = m.end;
            } else p += 1;
        }
        try buf.appendSlice(c.a, c.src[cursor..c.tok(hi - 1).end]);
        return buf.items;
    }

    fn rule(c: *Conv, p: usize, hi: usize) !?Match {
        if (c.tok(p).kind != .ident or c.is_member(p)) return null;
        const name = c.txt(p);
        if (c.is_declared(name)) return null;
        // An object literal key, not a reference.
        if (c.is(p + 1, hi, ":") and p > 0 and (c.is(p - 1, hi, "{") or c.is(p - 1, hi, ","))) return null;

        if (std.mem.eql(u8, name, "require") and c.is(p + 1, hi, "(")) {
            try c.flag("require(...)", .{});
            return null;
        }
        if (std.mem.eql(u8, name, "_") and c.is(p + 1, hi, ".")) {
            try c.flag("_ (lodash)", .{});
            return null;
        }
        for (foreign_globals) |g| if (std.mem.eql(u8, name, g)) {
            try c.flag("{s}", .{g});
            return null;
        };

        switch (c.dialect) {
            .postman => {
                if (std.mem.eql(u8, name, "pm")) return c.pm(p, hi);
                return c.legacy(p, hi);
            },
            .insomnia => {
                if (std.mem.eql(u8, name, "insomnia") or std.mem.eql(u8, name, "pm")) return c.pm(p, hi);
            },
            .bruno => {
                if (std.mem.eql(u8, name, "bru")) return c.bru(p, hi);
                if (std.mem.eql(u8, name, "req")) return c.bruno_req(p, hi);
                if (std.mem.eql(u8, name, "res")) return c.bruno_res(p, hi);
                if (std.mem.eql(u8, name, "expect") and c.is(p + 1, hi, "(")) {
                    _ = try c.expect_ok(p + 1, hi, "expect(...)");
                    return null;
                }
            },
        }
        return null;
    }

    fn swap(c: *Conv, end: usize, text: []const u8) !?Match {
        _ = c;
        return .{ .end = end, .text = text };
    }

    // pm.* (and insomnia.*, the same API under another name).
    fn pm(c: *Conv, p: usize, hi: usize) !?Match {
        const root = c.txt(p);
        const ch = try c.chain(p, hi);
        if (ch.len == 0) {
            try c.flag("{s}", .{root});
            return null;
        }
        const n0 = c.txt(ch[0]);
        const n1: []const u8 = if (ch.len > 1) c.txt(ch[1]) else "";

        if (std.mem.eql(u8, n0, "environment") or std.mem.eql(u8, n0, "variables")) {
            if (in(n1, &store_methods)) return c.swap(ch[0] + 1, if (n0[0] == 'e') "dover.environment" else "dover.variables");
            return c.flag_chain(root, ch, 2);
        }
        if (std.mem.eql(u8, n0, "collectionVariables") or std.mem.eql(u8, n0, "globals") or
            (c.dialect == .insomnia and std.mem.eql(u8, n0, "baseEnvironment")))
        {
            // Reads resolve through Dover's scope chain; scripts can't write those scopes.
            if (in(n1, &read_methods)) return c.swap(ch[0] + 1, "dover.variables");
            return c.flag_chain(root, ch, 2);
        }
        if (std.mem.eql(u8, n0, "test") and ch.len == 1) return c.swap(ch[0] + 1, "dover.test");
        if (std.mem.eql(u8, n0, "expect") and ch.len == 1 and c.is(ch[0] + 1, hi, "(")) {
            const label = try std.fmt.allocPrint(c.a, "{s}.expect(...)", .{root});
            if (try c.expect_ok(ch[0] + 1, hi, label)) return c.swap(ch[0] + 1, "dover.expect");
            return null;
        }
        if (std.mem.eql(u8, n0, "cookies")) {
            if (std.mem.eql(u8, n1, "get") or std.mem.eql(u8, n1, "has")) return c.swap(ch[0] + 1, "dover.cookies");
            return c.flag_chain(root, ch, 2);
        }
        if (std.mem.eql(u8, n0, "request")) return c.pm_request(root, ch, hi);
        if (std.mem.eql(u8, n0, "response")) return c.pm_response(root, ch, hi);
        return c.flag_chain(root, ch, 1);
    }

    fn flag_chain(c: *Conv, root: []const u8, ch: []const usize, depth: usize) !?Match {
        var label: std.ArrayList(u8) = .empty;
        try label.appendSlice(c.a, root);
        for (ch[0..@min(depth, ch.len)]) |q| {
            try label.append(c.a, '.');
            try label.appendSlice(c.a, c.txt(q));
        }
        try c.flag("{s}", .{label.items});
        return null;
    }

    fn pm_request(c: *Conv, root: []const u8, ch: []const usize, hi: usize) !?Match {
        if (ch.len < 2) return c.flag_chain(root, ch, 1);
        const n1 = c.txt(ch[1]);
        const n2: []const u8 = if (ch.len > 2) c.txt(ch[2]) else "";
        if (std.mem.eql(u8, n1, "method")) return c.swap(ch[1] + 1, "dover.request.method");
        if (std.mem.eql(u8, n1, "url")) {
            if (n2.len == 0 or std.mem.eql(u8, n2, "toString")) return c.swap(ch[1] + 1, "dover.request.url");
            return c.flag_chain(root, ch, 3);
        }
        if (std.mem.eql(u8, n1, "headers")) {
            const direct = [_][]const u8{ "get", "has", "remove", "all" };
            if (in(n2, &direct)) return c.swap(ch[1] + 1, "dover.request.headers");
            const append = std.mem.eql(u8, n2, "add");
            if ((append or std.mem.eql(u8, n2, "upsert")) and c.is(ch[2] + 1, hi, "(")) {
                const open = ch[2] + 1;
                const close = c.close_of(open, hi) orelse return null;
                const as = try c.split_args(open, close);
                if (as.len == 1 and c.is(as[0].lo, close, "{")) {
                    const arg = try c.render(as[0].lo, as[0].hi);
                    const how = if (append) "add" else "set";
                    const text = try std.fmt.allocPrint(c.a, "(function (h) {{ dover.request.headers.{s}(h.key, h.value); }})({s})", .{ how, arg });
                    return c.swap(close + 1, text);
                }
            }
            return c.flag_chain(root, ch, 3);
        }
        if (std.mem.eql(u8, n1, "body")) {
            if (std.mem.eql(u8, n2, "raw")) return c.swap(ch[2] + 1, "dover.request.body.raw");
            if (std.mem.eql(u8, n2, "toString") and c.is(ch[2] + 1, hi, "(") and c.is(ch[2] + 2, hi, ")"))
                return c.swap(ch[2] + 3, "dover.request.body.raw");
            return c.flag_chain(root, ch, 3);
        }
        return c.flag_chain(root, ch, 2);
    }

    fn pm_response(c: *Conv, root: []const u8, ch: []const usize, hi: usize) !?Match {
        if (ch.len < 2) return c.flag_chain(root, ch, 1);
        const n1 = c.txt(ch[1]);
        const plain = [_]struct { []const u8, []const u8 }{
            .{ "code", "dover.response.code" },
            .{ "status", "dover.response.status" },
            .{ "responseTime", "dover.response.responseTime" },
            .{ "responseSize", "dover.response.size" },
            .{ "json", "dover.response.json" },
            .{ "text", "dover.response.text" },
        };
        for (plain) |m| if (std.mem.eql(u8, n1, m[0])) return c.swap(ch[1] + 1, m[1]);
        if (std.mem.eql(u8, n1, "reason") and c.is(ch[1] + 1, hi, "(") and c.is(ch[1] + 2, hi, ")"))
            return c.swap(ch[1] + 3, "dover.response.status");
        if (std.mem.eql(u8, n1, "headers")) {
            const n2: []const u8 = if (ch.len > 2) c.txt(ch[2]) else "";
            const direct = [_][]const u8{ "get", "has", "all" };
            if (in(n2, &direct)) return c.swap(ch[1] + 1, "dover.response.headers");
            return c.flag_chain(root, ch, 3);
        }
        if (std.mem.eql(u8, n1, "to")) return c.pm_response_to(root, ch, hi);
        return c.flag_chain(root, ch, 2);
    }

    // pm.response.to[.not][.be|.have]...<assertion>: one dover.expect statement.
    fn pm_response_to(c: *Conv, root: []const u8, ch: []const usize, hi: usize) !?Match {
        var not = false;
        var k: usize = 2;
        while (k < ch.len) : (k += 1) {
            const w = c.txt(ch[k]);
            if (std.mem.eql(u8, w, "not")) {
                not = !not;
            } else if (!(std.mem.eql(u8, w, "be") or std.mem.eql(u8, w, "have") or std.mem.eql(u8, w, "and"))) break;
        }
        if (k + 1 != ch.len) return c.flag_chain(root, ch, ch.len);
        const term = c.txt(ch[k]);
        const neg: []const u8 = if (not) ".not" else "";
        const after = ch[k] + 1;

        for (status_names) |s| if (std.mem.eql(u8, term, s[0])) {
            return c.swap(after, try std.fmt.allocPrint(c.a, "dover.expect(dover.response).to{s}.have.status({s})", .{ neg, s[1] }));
        };
        for (status_classes) |s| if (std.mem.eql(u8, term, s[0])) {
            return c.swap(after, try std.fmt.allocPrint(c.a, "dover.expect(Math.floor(dover.response.code / 100)).to{s}.equal({s})", .{ neg, s[1] }));
        };
        if (std.mem.eql(u8, term, "error"))
            return c.swap(after, try std.fmt.allocPrint(c.a, "dover.expect(dover.response.code).to{s}.be.at.least(400)", .{neg}));
        if (std.mem.eql(u8, term, "json"))
            return c.swap(after, try std.fmt.allocPrint(c.a, "dover.expect(dover.response.headers.get('Content-Type') || '').to{s}.include('json')", .{neg}));

        if (!c.is(after, hi, "(")) return c.flag_chain(root, ch, ch.len);
        const close = c.close_of(after, hi) orelse return null;
        const as = try c.split_args(after, close);
        if (std.mem.eql(u8, term, "status") and as.len == 1) {
            const arg = try c.render(as[0].lo, as[0].hi);
            const text = if (c.is_string(as[0]))
                try std.fmt.allocPrint(c.a, "dover.expect(dover.response.status).to{s}.equal({s})", .{ neg, arg })
            else
                try std.fmt.allocPrint(c.a, "dover.expect(dover.response).to{s}.have.status({s})", .{ neg, arg });
            return c.swap(close + 1, text);
        }
        if (std.mem.eql(u8, term, "header") and as.len == 1) {
            const arg = try c.render(as[0].lo, as[0].hi);
            return c.swap(close + 1, try std.fmt.allocPrint(c.a, "dover.expect(dover.response.headers.has({s})).to{s}.be.true", .{ arg, neg }));
        }
        if (std.mem.eql(u8, term, "header") and as.len == 2) {
            const name = try c.render(as[0].lo, as[0].hi);
            const val = try c.render(as[1].lo, as[1].hi);
            return c.swap(close + 1, try std.fmt.allocPrint(c.a, "dover.expect(dover.response.headers.get({s})).to{s}.equal({s})", .{ name, neg, val }));
        }
        if (std.mem.eql(u8, term, "body") and as.len == 0) {
            const has: []const u8 = if (not) "" else ".not";
            return c.swap(close + 1, try std.fmt.allocPrint(c.a, "dover.expect(dover.response.text()).to{s}.be.empty", .{has}));
        }
        if (std.mem.eql(u8, term, "body") and as.len == 1 and c.is_string(as[0])) {
            const arg = try c.render(as[0].lo, as[0].hi);
            return c.swap(close + 1, try std.fmt.allocPrint(c.a, "dover.expect(dover.response.text()).to{s}.equal({s})", .{ neg, arg }));
        }
        return c.flag_chain(root, ch, ch.len);
    }

    fn is_string(c: *const Conv, r: Range) bool {
        if (r.hi != r.lo + 1) return false;
        const k = c.tok(r.lo).kind;
        return k == .string or k == .template_full;
    }

    // An expect(...) chain uses only words dover.expect knows, and calls every matcher that is
    // a function (`.include.keys(...)` aside); flags it under `label` otherwise.
    fn expect_ok(c: *Conv, open: usize, hi: usize, label: []const u8) !bool {
        var q = (c.close_of(open, hi) orelse return false) + 1;
        var prev: []const u8 = "";
        while (c.is(q, hi, ".") and c.is_ident(q + 1, hi)) {
            const w = c.txt(q + 1);
            const keys_of_include = std.mem.eql(u8, w, "keys") and in(prev, &include_words);
            if (!in(w, &expect_words) or (in(prev, &expect_fn_words) and !keys_of_include)) {
                try c.flag("{s}.{s}", .{ label, w });
                return false;
            }
            q += 2;
            prev = w;
            if (c.is(q, hi, "(")) {
                q = (c.close_of(q, hi) orelse return false) + 1;
                prev = "";
            }
        }
        if (in(prev, &expect_fn_words)) {
            try c.flag("{s}.{s}", .{ label, prev });
            return false;
        }
        return true;
    }

    // Postman's pre-pm sandbox: postman.*, tests[...] = ..., responseBody, responseCode, ...
    fn legacy(c: *Conv, p: usize, hi: usize) !?Match {
        const name = c.txt(p);
        if (std.mem.eql(u8, name, "postman")) {
            const ch = try c.chain(p, hi);
            if (ch.len == 0) return c.flag_chain(name, ch, 0);
            const map = [_]struct { []const u8, []const u8 }{
                .{ "setEnvironmentVariable", "dover.environment.set" },
                .{ "getEnvironmentVariable", "dover.environment.get" },
                .{ "clearEnvironmentVariable", "dover.environment.unset" },
                .{ "getGlobalVariable", "dover.variables.get" },
                .{ "getResponseHeader", "dover.response.headers.get" },
            };
            const n0 = c.txt(ch[0]);
            for (map) |m| if (std.mem.eql(u8, n0, m[0])) return c.swap(ch[0] + 1, m[1]);
            return c.flag_chain(name, ch, 1);
        }
        if (std.mem.eql(u8, name, "responseBody")) {
            if (c.assigned(p + 1, hi)) return c.flag_chain(name, &.{}, 0);
            return c.swap(p + 1, "dover.response.text()");
        }
        if (std.mem.eql(u8, name, "responseTime")) {
            if (c.assigned(p + 1, hi)) return c.flag_chain(name, &.{}, 0);
            return c.swap(p + 1, "dover.response.responseTime");
        }
        if (std.mem.eql(u8, name, "responseCode")) {
            const ch = try c.chain(p, hi);
            if (ch.len > 0 and !c.assigned(ch[0] + 1, hi)) {
                const n0 = c.txt(ch[0]);
                if (std.mem.eql(u8, n0, "code")) return c.swap(ch[0] + 1, "dover.response.code");
                if (std.mem.eql(u8, n0, "name") or std.mem.eql(u8, n0, "detail")) return c.swap(ch[0] + 1, "dover.response.status");
            }
            return c.flag_chain(name, ch, 1);
        }
        if (std.mem.eql(u8, name, "responseHeaders") or std.mem.eql(u8, name, "responseCookies") or
            std.mem.eql(u8, name, "iteration"))
        {
            return c.flag_chain(name, &.{}, 0);
        }
        if (std.mem.eql(u8, name, "tests")) return c.legacy_test(p, hi);
        if (std.mem.eql(u8, name, "environment") or std.mem.eql(u8, name, "globals")) {
            const target = if (name[0] == 'e') "dover.environment.get" else "dover.variables.get";
            var key: []const u8 = "";
            var end: usize = 0;
            if (c.is(p + 1, hi, ".") and c.is_ident(p + 2, hi)) {
                key = try std.fmt.allocPrint(c.a, "'{s}'", .{c.txt(p + 2)});
                end = p + 3;
            } else if (c.is(p + 1, hi, "[")) {
                const close = c.close_of(p + 1, hi) orelse return null;
                key = try c.render(p + 2, close);
                end = close + 1;
            } else return null;
            if (c.assigned(end, hi) or c.is(end, hi, "(")) return c.flag_chain(name, &.{}, 0);
            return c.swap(end, try std.fmt.allocPrint(c.a, "{s}({s})", .{ target, key }));
        }
        return null;
    }

    // Whether the token at `p` assigns to what precedes it.
    fn assigned(c: *const Conv, p: usize, hi: usize) bool {
        if (p >= hi or c.tok(p).kind != .punct) return false;
        const t = c.txt(p);
        if (std.mem.eql(u8, t, "++") or std.mem.eql(u8, t, "--")) return true;
        if (t[t.len - 1] != '=') return false;
        const compare = [_][]const u8{ "==", "===", "!=", "!==", "<=", ">=" };
        return !in(t, &compare);
    }

    // tests["name"] = expr  ->  dover.test("name", function () { dover.expect(!!(expr)).to.be.true; })
    fn legacy_test(c: *Conv, p: usize, hi: usize) !?Match {
        if (!c.is(p + 1, hi, "[")) return c.flag_chain("tests", &.{}, 0);
        const close = c.close_of(p + 1, hi) orelse return null;
        if (!c.is(close + 1, hi, "=")) return c.flag_chain("tests", &.{}, 0);
        const lo = close + 2;
        const end = c.expr_end(lo, hi);
        if (end == lo) return c.flag_chain("tests", &.{}, 0);
        const name = try c.render(p + 2, close);
        const expr = try c.render(lo, end);
        return c.swap(end, try std.fmt.allocPrint(c.a, "dover.test({s}, function () {{ dover.expect(!!({s})).to.be.true; }})", .{ name, expr }));
    }

    // Where the expression starting at `lo` ends: a `;` or `,` at its own level, a bracket
    // closing an outer one, or a line break the next line does not continue.
    fn expr_end(c: *const Conv, lo: usize, hi: usize) usize {
        var d: i32 = 0;
        var q = lo;
        while (q < hi) : (q += 1) {
            if (d == 0 and q > lo and c.line_break_before(q) and !c.continues(q - 1, q)) return q;
            const step = c.depth_step(q);
            if (d == 0 and step < 0) return q;
            if (d == 0 and (c.is(q, hi, ";") or c.is(q, hi, ","))) return q;
            d += step;
        }
        return hi;
    }

    fn line_break_before(c: *const Conv, p: usize) bool {
        const prev_end = c.tok(p - 1).end;
        return std.mem.indexOfScalar(u8, c.src[prev_end..c.tok(p).start], '\n') != null;
    }

    fn continues(c: *const Conv, prev: usize, next: usize) bool {
        const pk = c.tok(prev);
        if (pk.kind == .punct) {
            const t = c.txt(prev);
            if (!(std.mem.eql(u8, t, ")") or std.mem.eql(u8, t, "]") or std.mem.eql(u8, t, "}") or
                std.mem.eql(u8, t, "++") or std.mem.eql(u8, t, "--"))) return true;
        }
        if (pk.kind == .template_head or pk.kind == .template_middle) return true;
        const nk = c.tok(next);
        if (nk.kind == .punct) {
            const binary = [_][]const u8{
                ".",  "?.",  "?",  ":",   "+", "-", "*",  "/",  "%", "&&", "||", "??",
                "==", "===", "!=", "!==", "<", ">", "<=", ">=", "&", "|",  "^",  "**",
            };
            return in(c.txt(next), &binary);
        }
        if (nk.kind == .ident) return std.mem.eql(u8, c.txt(next), "instanceof") or std.mem.eql(u8, c.txt(next), "in");
        return false;
    }

    fn bru(c: *Conv, p: usize, hi: usize) !?Match {
        const ch = try c.chain(p, hi);
        if (ch.len == 0) return c.flag_chain("bru", ch, 0);
        const map = [_]struct { []const u8, []const u8 }{
            .{ "getEnvVar", "dover.environment.get" },
            .{ "setEnvVar", "dover.environment.set" },
            .{ "hasEnvVar", "dover.environment.has" },
            .{ "deleteEnvVar", "dover.environment.unset" },
            .{ "getVar", "dover.variables.get" },
            .{ "hasVar", "dover.variables.has" },
            .{ "getCollectionVar", "dover.variables.get" },
            .{ "getFolderVar", "dover.variables.get" },
            .{ "getRequestVar", "dover.variables.get" },
        };
        const n0 = c.txt(ch[0]);
        for (map) |m| if (std.mem.eql(u8, n0, m[0])) return c.swap(ch[0] + 1, m[1]);
        return c.flag_chain("bru", ch, 1);
    }

    fn bruno_req(c: *Conv, p: usize, hi: usize) !?Match {
        const ch = try c.chain(p, hi);
        if (ch.len == 0) return null;
        const n0 = c.txt(ch[0]);
        if (std.mem.eql(u8, n0, "url") or std.mem.eql(u8, n0, "method")) return null; // dover's req has both
        const map = [_]struct { []const u8, []const u8 }{
            .{ "getHeader", "dover.request.headers.get" },
            .{ "setHeader", "dover.request.headers.set" },
            .{ "deleteHeader", "dover.request.headers.remove" },
        };
        for (map) |m| if (std.mem.eql(u8, n0, m[0])) return c.swap(ch[0] + 1, m[1]);
        const call = ch[0] + 1;
        if (c.is(call, hi, "(")) {
            const close = c.close_of(call, hi) orelse return null;
            const as = try c.split_args(call, close);
            if (as.len == 0 and std.mem.eql(u8, n0, "getUrl")) return c.swap(close + 1, "dover.request.url");
            if (as.len == 0 and std.mem.eql(u8, n0, "getMethod")) return c.swap(close + 1, "dover.request.method");
            if (as.len == 1 and (std.mem.eql(u8, n0, "setUrl") or std.mem.eql(u8, n0, "setMethod"))) {
                const field = if (std.mem.eql(u8, n0, "setUrl")) "url" else "method";
                const arg = try c.render(as[0].lo, as[0].hi);
                return c.swap(close + 1, try std.fmt.allocPrint(c.a, "(dover.request.{s} = {s})", .{ field, arg }));
            }
        }
        return c.flag_chain("req", ch, 1);
    }

    fn bruno_res(c: *Conv, p: usize, hi: usize) !?Match {
        if (c.is(p + 1, hi, "(")) return c.flag_chain("res(...)", &.{}, 0);
        const ch = try c.chain(p, hi);
        if (ch.len == 0) return null;
        const n0 = c.txt(ch[0]);
        const props = [_]struct { []const u8, []const u8 }{
            .{ "status", "dover.response.code" },
            .{ "statusText", "dover.response.status" },
            .{ "responseTime", "dover.response.responseTime" },
            .{ "body", bruno_body },
        };
        for (props) |m| if (std.mem.eql(u8, n0, m[0])) return c.swap(ch[0] + 1, m[1]);
        if (std.mem.eql(u8, n0, "getHeader")) return c.swap(ch[0] + 1, "dover.response.headers.get");
        const call = ch[0] + 1;
        if (c.is(call, hi, "(") and c.is(call + 1, hi, ")")) {
            const getters = [_]struct { []const u8, []const u8 }{
                .{ "getStatus", "dover.response.code" },
                .{ "getStatusText", "dover.response.status" },
                .{ "getResponseTime", "dover.response.responseTime" },
                .{ "getBody", bruno_body },
            };
            for (getters) |m| if (std.mem.eql(u8, n0, m[0])) return c.swap(call + 2, m[1]);
        }
        return c.flag_chain("res", ch, 1);
    }
};

fn in(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

const testing = std.testing;
const engine = @import("../../../scripting/engine.zig");
const import = @import("import.zig");

fn expect_converts(dialect: Dialect, src: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try convert(arena.allocator(), dialect, src);
    try testing.expectEqualStrings(want, got.text);
    try testing.expect(!got.flagged);
}

test "postman calls map onto dover.*" {
    const cases = [_][2][]const u8{
        .{ "pm.environment.get('a')", "dover.environment.get('a')" },
        .{ "pm.environment.set('a', 1); pm.environment.unset('b')", "dover.environment.set('a', 1); dover.environment.unset('b')" },
        .{ "if (pm.environment.has('a')) x = pm.environment.toObject()", "if (dover.environment.has('a')) x = dover.environment.toObject()" },
        .{ "pm.variables.set('t', pm.variables.get('u'))", "dover.variables.set('t', dover.variables.get('u'))" },
        .{ "pm.collectionVariables.get('base') + pm.globals.get('g')", "dover.variables.get('base') + dover.variables.get('g')" },
        .{ "pm.request.url + pm.request.method", "dover.request.url + dover.request.method" },
        .{ "pm.request.url.toString()", "dover.request.url.toString()" },
        .{ "pm.request.headers.get('X'); pm.request.headers.remove('Y')", "dover.request.headers.get('X'); dover.request.headers.remove('Y')" },
        .{ "pm.request.headers.add({key: 'X', value: pm.environment.get('t')})", "(function (h) { dover.request.headers.add(h.key, h.value); })({key: 'X', value: dover.environment.get('t')})" },
        .{ "pm.request.headers.upsert({key: 'X', value: '1'})", "(function (h) { dover.request.headers.set(h.key, h.value); })({key: 'X', value: '1'})" },
        .{ "pm.expect(o).to.include.keys('a', 'b')", "dover.expect(o).to.include.keys('a', 'b')" },
        .{ "pm.request.body.raw", "dover.request.body.raw" },
        .{ "JSON.parse(pm.request.body.toString())", "JSON.parse(dover.request.body.raw)" },
        .{ "pm.response.code === 200 && pm.response.status === 'OK'", "dover.response.code === 200 && dover.response.status === 'OK'" },
        .{ "pm.response.json().id; pm.response.text()", "dover.response.json().id; dover.response.text()" },
        .{ "pm.response.responseTime < 500", "dover.response.responseTime < 500" },
        .{ "pm.response.headers.get('Content-Type')", "dover.response.headers.get('Content-Type')" },
        .{ "pm.response.reason()", "dover.response.status" },
        .{ "pm.test('ok', function () { pm.expect(pm.response.code).to.equal(200); });", "dover.test('ok', function () { dover.expect(dover.response.code).to.equal(200); });" },
        .{ "pm.expect(x).to.be.an('object').that.has.property('id')", "dover.expect(x).to.be.an('object').that.has.property('id')" },
        .{ "pm.expect(a).to.deep.equal(b)", "dover.expect(a).to.deep.equal(b)" },
        .{ "pm.response.to.have.status(201)", "dover.expect(dover.response).to.have.status(201)" },
        .{ "pm.response.to.not.have.status(500)", "dover.expect(dover.response).to.not.have.status(500)" },
        .{ "pm.response.to.have.status('Created')", "dover.expect(dover.response.status).to.equal('Created')" },
        .{ "pm.response.to.be.ok", "dover.expect(dover.response).to.have.status(200)" },
        .{ "pm.response.to.be.notFound", "dover.expect(dover.response).to.have.status(404)" },
        .{ "pm.response.to.be.success", "dover.expect(Math.floor(dover.response.code / 100)).to.equal(2)" },
        .{ "pm.response.to.not.be.error", "dover.expect(dover.response.code).to.not.be.at.least(400)" },
        .{ "pm.response.to.have.header('X-Id')", "dover.expect(dover.response.headers.has('X-Id')).to.be.true" },
        .{ "pm.response.to.have.header('X-Id', '7')", "dover.expect(dover.response.headers.get('X-Id')).to.equal('7')" },
        .{ "pm.response.to.be.json", "dover.expect(dover.response.headers.get('Content-Type') || '').to.include('json')" },
        .{ "pm.response.to.have.body('pong')", "dover.expect(dover.response.text()).to.equal('pong')" },
        .{ "pm.cookies.get('sid'); pm.cookies.has('sid')", "dover.cookies.get('sid'); dover.cookies.has('sid')" },
        .{ "postman.setEnvironmentVariable('t', JSON.parse(responseBody).token)", "dover.environment.set('t', JSON.parse(dover.response.text()).token)" },
        .{ "postman.getEnvironmentVariable('t'); postman.clearEnvironmentVariable('t')", "dover.environment.get('t'); dover.environment.unset('t')" },
        .{ "postman.getResponseHeader('ETag')", "dover.response.headers.get('ETag')" },
        .{ "tests['is 200'] = responseCode.code === 200;", "dover.test('is 200', function () { dover.expect(!!(dover.response.code === 200)).to.be.true; });" },
        .{ "tests[\"fast\"] = responseTime < 200\ntests[\"named\"] = responseCode.name == 'OK'", "dover.test(\"fast\", function () { dover.expect(!!(dover.response.responseTime < 200)).to.be.true; })\ndover.test(\"named\", function () { dover.expect(!!(dover.response.status == 'OK')).to.be.true; })" },
        .{ "var t = environment.token + environment['other']", "var t = dover.environment.get('token') + dover.environment.get('other')" },
        .{ "`Bearer ${pm.environment.get('t')}`", "`Bearer ${dover.environment.get('t')}`" },
    };
    for (cases) |cs| expect_converts(.postman, cs[0], cs[1]) catch |e| {
        std.debug.print("case: {s}\n", .{cs[0]});
        return e;
    };
}

test "pm. inside strings, comments, template text and regex is left alone" {
    const src =
        \\// pm.environment.get('a') in a comment
        \\/* pm.response.code */ var s = 'pm.environment.get("x")' + "pm.test";
        \\var t = `pm.request.url is ${pm.request.url} not pm.x`;
        \\var r = /pm\.response\.code/g;
        \\var o = { pm: 1 }; o.pm.environment = 2;
    ;
    const want =
        \\// pm.environment.get('a') in a comment
        \\/* pm.response.code */ var s = 'pm.environment.get("x")' + "pm.test";
        \\var t = `pm.request.url is ${dover.request.url} not pm.x`;
        \\var r = /pm\.response\.code/g;
        \\var o = { pm: 1 }; o.pm.environment = 2;
    ;
    try expect_converts(.postman, src, want);
}

test "a script's own binding of a legacy name is not rewritten" {
    const kept = [_]struct { Dialect, []const u8 }{
        .{ .postman, "var responseBody = 'x'; log(responseBody)" },
        .{ .bruno, "[1].map((res) => res.status)" },
        .{ .postman, "const { environment } = cfg; log(environment.base)" },
        .{ .postman, "const [ globals ] = list; log(globals.a)" },
        .{ .postman, "let a = f(1, 2), environment = cfg;\nlog(environment.x)" },
        .{ .postman, "try { x() } catch (globals) { log(globals.message) }" },
        .{ .postman, "class tests {}\ntests['a'] = 1" },
        .{ .bruno, "function f({ req }) { return req.getUrl() }" },
    };
    for (kept) |k| expect_converts(k[0], k[1], k[1]) catch |e| {
        std.debug.print("case: {s}\n", .{k[1]});
        return e;
    };
    // A declaration list ends at its statement: a later use of another name still converts.
    try expect_converts(.postman, "var a = 1\nenvironment.x", "var a = 1\ndover.environment.get('x')");
}

test "regex after an if head and division after a keyword property" {
    try expect_converts(.postman, "if (ok) /pm.x/.test(pm.request.url)", "if (ok) /pm.x/.test(dover.request.url)");
    try expect_converts(.postman, "var h = b.in / 2 + pm.environment.get('k') / 3", "var h = b.in / 2 + dover.environment.get('k') / 3");
}

test "an expect chain that leaves a matcher uncalled is flagged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "pm.expect(s).to.include.a('x')", "pm.expect(...).a" },
        .{ "pm.expect(s).to.include;", "pm.expect(...).include" },
        .{ "pm.expect(n).to.have.length.above(2)", "pm.expect(...).above" },
        .{ "pm.expect(o).to.have.all.keys('a')", "pm.expect(...).all" },
    };
    for (cases) |cs| {
        const got = try convert(a, .postman, cs[0]);
        try testing.expect(got.flagged);
        try testing.expect(std.mem.indexOf(u8, got.text, cs[1]) != null);
        try testing.expect(std.mem.endsWith(u8, got.text, cs[0]));
    }
}

test "unconvertible calls stay put under one leading dover: note" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\const moment = require('moment');
        \\pm.sendRequest('https://x', function (err, r) { pm.environment.set('a', r.code); });
        \\pm.collectionVariables.set('k', 1);
        \\pm.expect(list).to.have.members([1]);
        \\pm.visualizer.set(tpl);
        \\pm.sendRequest('https://y');
        \\var h = CryptoJS.SHA256('x');
    ;
    const got = try convert(a, .postman, src);
    try testing.expect(got.flagged);
    const want_note = note_prefix ++ "require(...), pm.sendRequest, pm.collectionVariables.set, " ++
        "pm.expect(...).members, pm.visualizer, CryptoJS\n";
    try testing.expect(std.mem.startsWith(u8, got.text, want_note));
    const body = got.text[want_note.len..];
    // Left as written, while the convertible call inside the callback is still converted.
    try testing.expect(std.mem.indexOf(u8, body, "pm.sendRequest('https://x', function (err, r) { dover.environment.set('a', r.code); });") != null);
    try testing.expect(std.mem.indexOf(u8, body, "pm.collectionVariables.set('k', 1);") != null);
    try testing.expect(std.mem.indexOf(u8, body, "pm.expect(list).to.have.members([1]);") != null);
}

test "bruno bru/req/res calls map onto dover.*" {
    const cases = [_][2][]const u8{
        .{ "bru.setEnvVar('t', bru.getEnvVar('u'))", "dover.environment.set('t', dover.environment.get('u'))" },
        .{ "bru.getVar('a'); bru.hasEnvVar('b')", "dover.variables.get('a'); dover.environment.has('b')" },
        .{ "req.setHeader('X', '1'); req.getHeader('X'); req.deleteHeader('Y')", "dover.request.headers.set('X', '1'); dover.request.headers.get('X'); dover.request.headers.remove('Y')" },
        .{ "req.setUrl(req.getUrl() + '?a=1')", "(dover.request.url = dover.request.url + '?a=1')" },
        .{ "req.setMethod('POST'); req.getMethod()", "(dover.request.method = 'POST'); dover.request.method" },
        .{ "req.url; req.method", "req.url; req.method" },
        .{ "res.status === 200 && res.getStatus() === 200", "dover.response.code === 200 && dover.response.code === 200" },
        .{ "res.getHeader('etag'); res.getResponseTime()", "dover.response.headers.get('etag'); dover.response.responseTime" },
        .{ "res.body.id", bruno_body ++ ".id" },
        .{ "res.getBody().id", bruno_body ++ ".id" },
        .{ "test('ok', function () { expect(res.status).to.equal(200); });", "test('ok', function () { expect(dover.response.code).to.equal(200); });" },
    };
    for (cases) |cs| expect_converts(.bruno, cs[0], cs[1]) catch |e| {
        std.debug.print("case: {s}\n", .{cs[0]});
        return e;
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try convert(arena.allocator(), .bruno, "bru.setVar('t', 1); bru.sendRequest(x); res('a.b'); expect(1).to.satisfy(f)");
    try testing.expect(std.mem.startsWith(u8, got.text, note_prefix ++ "bru.setVar, bru.sendRequest, res(...), expect(...).satisfy\n"));
}

test "insomnia's pm-style API maps the same way" {
    try expect_converts(.insomnia, "insomnia.environment.set('t', insomnia.response.json().token)", "dover.environment.set('t', dover.response.json().token)");
    try expect_converts(.insomnia, "insomnia.test('s', () => insomnia.expect(insomnia.response.code).to.eql(200))", "dover.test('s', () => dover.expect(dover.response.code).to.eql(200))");
    try expect_converts(.insomnia, "insomnia.baseEnvironment.get('base')", "dover.variables.get('base')");
}

test "every expect word the converter keeps exists on dover.expect" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "var e = dover.expect(1), missing = [];\n");
    for (expect_words) |w| try src.print(a, "if (!('{s}' in e)) missing.push('{s}');\n", .{ w, w });
    try src.appendSlice(a, "console.log(missing.join(','));");
    const r = engine.run(testing.allocator, a, .{ .source = src.items });
    try testing.expectEqual(engine.Outcome.ok, r.outcome);
    try testing.expectEqualStrings("", r.console[0].args[0]);
}

const fixture =
    \\{
    \\  "info": { "name": "Shop", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json" },
    \\  "item": [
    \\    { "name": "Auth", "item": [
    \\      { "name": "Login",
    \\        "request": { "method": "POST", "url": "https://api/login" },
    \\        "event": [
    \\          { "listen": "prerequest", "script": { "exec": [
    \\            "pm.request.headers.add({ key: 'X-Trace', value: pm.variables.get('trace') });",
    \\            "pm.request.headers.remove('X-Old');",
    \\            "// pm.environment.set('never', 1) stays a comment",
    \\            "console.log('pm.request.url = ' + pm.request.url);"
    \\          ] } },
    \\          { "listen": "test", "script": { "exec": [
    \\            "pm.test('status is 200', function () {",
    \\            "  pm.response.to.have.status(200);",
    \\            "  pm.response.to.be.ok;",
    \\            "  pm.response.to.be.json;",
    \\            "  pm.response.to.have.header('Content-Type');",
    \\            "});",
    \\            "var body = pm.response.json();",
    \\            "pm.test('token', function () {",
    \\            "  pm.expect(body).to.have.property('token').that.is.a('string');",
    \\            "  pm.expect(body.roles).to.be.an('array').with.lengthOf(2);",
    \\            "  pm.expect(pm.response.responseTime).to.be.below(5000);",
    \\            "  pm.expect(pm.cookies.get('sid')).to.eql('abc');",
    \\            "});",
    \\            "pm.environment.set('token', body.token);",
    \\            "tests['legacy code'] = responseCode.code === 200;",
    \\            "tests['legacy body'] = JSON.parse(responseBody).ok === true"
    \\          ] } }
    \\        ]
    \\      }
    \\    ] },
    \\    { "name": "Report",
    \\      "request": { "method": "GET", "url": "https://api/report" },
    \\      "event": [ { "listen": "test", "script": { "exec": [
    \\        "pm.sendRequest('https://api/next', function () {});",
    \\        "pm.test('ok', function () { pm.response.to.be.success; });"
    \\      ] } } ]
    \\    },
    \\    { "name": "Plain", "request": { "method": "GET", "url": "https://api/plain" } }
    \\  ]
    \\}
;

test "a postman collection imports with its scripts on dover.*" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const results = try import.parse_bytes(a, fixture);
    try testing.expectEqual(@as(usize, 1), results.items.len);
    const col = results.items[0];
    try testing.expectEqual(@as(u32, 1), col.script_notes); // only Report's test script

    const login = col.folders[0].requests[0];
    try testing.expectEqualStrings(
        \\(function (h) { dover.request.headers.add(h.key, h.value); })({ key: 'X-Trace', value: dover.variables.get('trace') });
        \\dover.request.headers.remove('X-Old');
        \\// pm.environment.set('never', 1) stays a comment
        \\console.log('pm.request.url = ' + dover.request.url);
    , login.script.pre_request);
    try testing.expectEqualStrings(
        \\dover.test('status is 200', function () {
        \\  dover.expect(dover.response).to.have.status(200);
        \\  dover.expect(dover.response).to.have.status(200);
        \\  dover.expect(dover.response.headers.get('Content-Type') || '').to.include('json');
        \\  dover.expect(dover.response.headers.has('Content-Type')).to.be.true;
        \\});
        \\var body = dover.response.json();
        \\dover.test('token', function () {
        \\  dover.expect(body).to.have.property('token').that.is.a('string');
        \\  dover.expect(body.roles).to.be.an('array').with.lengthOf(2);
        \\  dover.expect(dover.response.responseTime).to.be.below(5000);
        \\  dover.expect(dover.cookies.get('sid')).to.eql('abc');
        \\});
        \\dover.environment.set('token', body.token);
        \\dover.test('legacy code', function () { dover.expect(!!(dover.response.code === 200)).to.be.true; });
        \\dover.test('legacy body', function () { dover.expect(!!(JSON.parse(dover.response.text()).ok === true)).to.be.true; })
    , login.script.post_response);

    const report = col.requests[0];
    try testing.expect(std.mem.startsWith(u8, report.script.post_response, note_prefix ++ "pm.sendRequest\n"));
    try testing.expect(std.mem.endsWith(u8, report.script.post_response, "dover.test('ok', function () { dover.expect(Math.floor(dover.response.code / 100)).to.equal(2); });"));
    try testing.expectEqualStrings("", col.requests[1].script.post_response);
}

test "converted postman scripts run on the real engine" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const results = try import.parse_bytes(a, fixture);
    const login = results.items[0].folders[0].requests[0];

    const pre = engine.run(testing.allocator, a, .{
        .source = login.script.pre_request,
        .stage = .pre,
        .request = .{ .url = "https://api/login", .method = "POST", .headers = &.{.{ .key = "X-Old", .value = "1" }} },
        .variables = &.{.{ .name = "trace", .value = "t-1" }},
    });
    try testing.expectEqual(engine.Outcome.ok, pre.outcome);
    const out = pre.request_out.?;
    try testing.expectEqual(@as(usize, 1), out.headers.len);
    try testing.expectEqualStrings("X-Trace", out.headers[0].key);
    try testing.expectEqualStrings("t-1", out.headers[0].value);
    try testing.expectEqualStrings("pm.request.url = https://api/login", pre.console[0].args[0]);

    const post = engine.run(testing.allocator, a, .{
        .source = login.script.post_response,
        .stage = .post,
        .request = .{ .url = "https://api/login", .method = "POST" },
        .response = .{
            .code = 200,
            .status_text = "OK",
            .duration_ms = 40,
            .headers = &.{.{ .key = "Content-Type", .value = "application/json" }},
            .body = "{\"token\":\"tok-9\",\"roles\":[\"a\",\"b\"],\"ok\":true}",
        },
        .cookies = &.{.{ .name = "sid", .value = "abc" }},
    });
    try testing.expectEqual(engine.Outcome.ok, post.outcome);
    try testing.expectEqual(@as(usize, 4), post.tests.len);
    for (post.tests) |t| {
        if (!t.passed) std.debug.print("{s}: {s}\n", .{ t.name, t.error_message });
        try testing.expect(t.passed);
    }
    try testing.expectEqual(@as(usize, 1), post.env_writes.len);
    try testing.expectEqualStrings("token", post.env_writes[0].key);
    try testing.expectEqualStrings("tok-9", post.env_writes[0].value);

    // The same script against a failing response fails its tests instead of passing silently.
    const bad = engine.run(testing.allocator, a, .{
        .source = login.script.post_response,
        .stage = .post,
        .response = .{ .code = 500, .status_text = "Server Error", .body = "{\"token\":1,\"roles\":[],\"ok\":false}" },
    });
    try testing.expectEqual(engine.Outcome.ok, bad.outcome);
    for (bad.tests) |t| try testing.expect(!t.passed);
}
