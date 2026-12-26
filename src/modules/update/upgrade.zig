const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Sys = @import("../../platform/sys.zig").Sys;
const net_fetch = @import("../../net/fetch.zig");
const sock_ready = @import("../../net/http/sock_ready.zig");
const handoff = @import("handoff.zig");

// Moving this Community build to the add-on edition, from Settings > About. The person signs in
// to their Dover account in the system browser (OAuth 2.0 code with PKCE, RFC 8252, as the hub's
// app sign-in describes) and the browser comes back to a one-shot listener on 127.0.0.1. A worker
// then trades the code for an access token, asks the hub for a short link to the add-on build the
// signed manifest names for this platform, and signs the app out again. The updater downloads,
// checks, stages and applies that build as it does any update. No token is kept, and the hub
// decides whether the account may have the build: this side only asks.

pub const CLIENT_ID = "dover-desktop";
pub const HUB = "https://hub.usedover.app";
pub const API = "https://api.usedover.app";
const LINK_PATH = "/v1/upgrade/link";
const LOOPBACK_PATH = "/auth";

const b64 = std.base64.url_safe_no_pad;
pub const VERIFIER_LEN = 43; // 32 random bytes
pub const STATE_LEN = 22; // 16 random bytes
pub const CODE_MAX = 256;
pub const TOKEN_MAX = 256;
pub const KEY_MAX = 256;
pub const URL_MAX = 1024;
const REPLY_MAX = 16 * 1024;

// How long a sign-in waits for the browser before it gives up and lets the listener go.
pub const DEADLINE_NS: i96 = 10 * std.time.ns_per_min;

// A Debug build may point at a local hub; a release build never reads these.
pub fn hub(sys: Sys, buf: []u8) []const u8 {
    return dev_base(sys, "DOVER_HUB_URL", buf) orelse HUB;
}

pub fn api(sys: Sys, buf: []u8) []const u8 {
    return dev_base(sys, "DOVER_CLOUD_API", buf) orelse API;
}

fn dev_base(sys: Sys, name: []const u8, buf: []u8) ?[]const u8 {
    if (comptime builtin.mode != .debug) return null;
    const v = sys.env.getAlloc(sys.gpa, name) catch return null;
    defer sys.gpa.free(v);
    if (!dev_base_ok(v) or v.len > buf.len) return null;
    @memcpy(buf[0..v.len], v);
    return buf[0..v.len];
}

// https://<host> with no path, user info or port, or plain http to this machine with a port.
fn dev_base_ok(v: []const u8) bool {
    for ([_][]const u8{ "http://127.0.0.1:", "http://localhost:" }) |pfx| {
        if (!std.mem.startsWith(u8, v, pfx)) continue;
        const port = v[pfx.len..];
        if (port.len == 0 or port.len > 5) return false;
        for (port) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
    if (!std.mem.startsWith(u8, v, "https://")) return false;
    const host = v["https://".len..];
    if (host.len == 0) return false;
    for (host) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
    return true;
}

// ---- the protocol -------------------------------------------------------------------------------

pub const Pkce = struct {
    verifier: [VERIFIER_LEN]u8,
    challenge: [VERIFIER_LEN]u8,
    state: [STATE_LEN]u8,
};

pub fn pkce(io: std.Io) Pkce {
    var raw: [32]u8 = undefined;
    io.random(&raw);
    var p: Pkce = undefined;
    _ = b64.Encoder.encode(&p.verifier, &raw);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&p.verifier, &digest, .{});
    _ = b64.Encoder.encode(&p.challenge, &digest);
    var st: [16]u8 = undefined;
    io.random(&st);
    _ = b64.Encoder.encode(&p.state, &st);
    std.crypto.secureZero(u8, &raw);
    comptime std.debug.assert(b64.Encoder.calcSize(32) == VERIFIER_LEN);
    comptime std.debug.assert(b64.Encoder.calcSize(16) == STATE_LEN);
    return p;
}

// hub/app/authorize with the redirect percent-encoded; every other value is URL-safe already.
pub fn authorize_url(buf: []u8, hub_base: []const u8, redirect: []const u8, p: *const Pkce) ?[]const u8 {
    std.debug.assert(hub_base.len > 0 and redirect.len > 0);
    var w: std.Io.Writer = .fixed(buf);
    w.print("{s}/app/authorize?response_type=code&client_id={s}&redirect_uri=", .{ hub_base, CLIENT_ID }) catch return null;
    for (redirect) |c| {
        if (url_safe(c)) w.writeByte(c) catch return null else w.print("%{X:0>2}", .{c}) catch return null;
    }
    w.print("&code_challenge={s}&code_challenge_method=S256&state={s}", .{ p.challenge, p.state }) catch return null;
    return w.buffered();
}

fn url_safe(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
}

pub const Answer = union(enum) {
    code: []const u8,
    // The hub said no: access_denied when the person cancelled, or a bad request.
    refused: []const u8,
    // Not ours: no state, another state, another path, or no code. Dropped.
    foreign,
};

// The address the browser came back to, as http://127.0.0.1:<port>/auth?code=...&state=...
pub fn read_redirect(uri: []const u8, redirect: []const u8, p: *const Pkce) Answer {
    std.debug.assert(redirect.len > 0);
    if (uri.len > 2048 or !std.mem.startsWith(u8, uri, redirect)) return .foreign;
    const rest = uri[redirect.len..];
    if (rest.len == 0 or rest[0] != '?') return .foreign;
    var code: []const u8 = "";
    var err: []const u8 = "";
    var state: []const u8 = "";
    var it = std.mem.splitScalar(u8, rest[1..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const k = pair[0..eq];
        const v = pair[eq + 1 ..];
        if (std.mem.eql(u8, k, "code")) code = v;
        if (std.mem.eql(u8, k, "error")) err = v;
        if (std.mem.eql(u8, k, "state")) state = v;
    }
    // The state, not the redirect, proves the answer is to this sign-in.
    if (state.len != STATE_LEN or !std.crypto.timing_safe.eql([STATE_LEN]u8, state[0..STATE_LEN].*, p.state)) return .foreign;
    if (err.len > 0) return .{ .refused = err };
    if (code.len == 0 or code.len > CODE_MAX) return .foreign;
    for (code) |c| if (!url_safe(c)) return .foreign;
    return .{ .code = code };
}

pub fn token_body(buf: []u8, code: []const u8, redirect: []const u8, p: *const Pkce) ?[]const u8 {
    std.debug.assert(code.len > 0 and code.len <= CODE_MAX);
    const fmt = "{{\"grant_type\":\"authorization_code\",\"code\":\"{s}\",\"redirect_uri\":\"{s}\",\"client_id\":\"{s}\",\"code_verifier\":\"{s}\"}}";
    return std.fmt.bufPrint(buf, fmt, .{ code, redirect, CLIENT_ID, p.verifier }) catch null;
}

pub fn revoke_body(buf: []u8, token: []const u8) ?[]const u8 {
    if (token.len == 0 or token.len > TOKEN_MAX) return null;
    for (token) |c| if (!url_safe(c)) return null;
    return std.fmt.bufPrint(buf, "{{\"token\":\"{s}\",\"client_id\":\"{s}\"}}", .{ token, CLIENT_ID }) catch null;
}

// {"key":"<version>/<file>","handoff_challenge":"..."}: the key comes from the signed manifest,
// which allows no quote or backslash in it, so it needs no escaping. The challenge is the S256 of a
// verifier kept for the handoff (handoff.zig).
pub fn link_body(buf: []u8, key: []const u8, challenge: []const u8) ?[]const u8 {
    if (key.len == 0 or key.len > KEY_MAX) return null;
    for (key) |c| if (!url_safe(c) and c != '/') return null;
    if (challenge.len != VERIFIER_LEN) return null;
    for (challenge) |c| if (!url_safe(c)) return null;
    return std.fmt.bufPrint(buf, "{{\"key\":\"{s}\",\"handoff_challenge\":\"{s}\"}}", .{ key, challenge }) catch null;
}

// The one-time code a link may come with: absent or unusable means none.
pub fn read_handoff(a: std.mem.Allocator, body: []const u8) []const u8 {
    if (body.len > REPLY_MAX) return "";
    const W = struct { handoff: []const u8 = "" };
    const w = std.json.parseFromSliceLeaky(W, a, body, .{ .ignore_unknown_fields = true }) catch return "";
    return if (handoff.valid_code(w.handoff)) w.handoff else "";
}

pub const Tokens = struct { access: []const u8, refresh: []const u8 };

// Either token may be empty when the reply didn't carry a usable one; a usable refresh token
// is still revoked whatever happened to the access token.
pub fn read_tokens(a: std.mem.Allocator, body: []const u8) Tokens {
    if (body.len > REPLY_MAX) return .{ .access = "", .refresh = "" };
    const W = struct { access_token: []const u8 = "", refresh_token: []const u8 = "" };
    const w = std.json.parseFromSliceLeaky(W, a, body, .{ .ignore_unknown_fields = true }) catch return .{ .access = "", .refresh = "" };
    return .{ .access = if (usable_token(w.access_token)) w.access_token else "", .refresh = if (usable_token(w.refresh_token)) w.refresh_token else "" };
}

fn usable_token(t: []const u8) bool {
    if (t.len == 0 or t.len > TOKEN_MAX) return false;
    for (t) |c| if (!url_safe(c)) return false;
    return true;
}

// Why no link came back, in the words the About page shows.
pub const Refusal = enum {
    none,
    offline,
    cancelled,
    unfinished,
    no_browser,
    no_license,
    inactive,
    not_eligible,
    busy,
    unavailable,
    failed,

    pub fn text(r: Refusal) []const u8 {
        return switch (r) {
            .none => "",
            .offline => "Couldn't reach Dover. Check your connection and try again.",
            .cancelled => "Sign-in was cancelled.",
            .unfinished => "The sign-in didn't finish. Try again.",
            .no_browser => "Couldn't open the browser to sign in. Try again.",
            .no_license => "This account has no license for the upgrade.",
            .inactive => "This account's license isn't active.",
            .not_eligible => "This account's license doesn't include the desktop upgrade.",
            .busy => "Too many downloads from this account in the last hour. Try again later.",
            .unavailable => "The upgrade isn't available right now. Try again later.",
            .failed => "Couldn't start the upgrade. Try again.",
        };
    }

    // The hub's answer about the account itself: trying again won't change it.
    pub fn final(r: Refusal) bool {
        return r == .no_license or r == .inactive or r == .not_eligible;
    }
};

pub const Link = union(enum) { url: []const u8, refused: Refusal };

// The hub's answer to the link request.
pub fn read_link(a: std.mem.Allocator, status: u16, body: []const u8) Link {
    if (body.len > REPLY_MAX) return .{ .refused = .failed };
    if (status == 200) {
        const W = struct { url: []const u8 = "" };
        const w = std.json.parseFromSliceLeaky(W, a, body, .{ .ignore_unknown_fields = true }) catch return .{ .refused = .failed };
        if (w.url.len == 0 or w.url.len > URL_MAX or !std.mem.startsWith(u8, w.url, "https://")) return .{ .refused = .failed };
        for (w.url) |c| if (c <= 0x20 or c == 0x7f or c == '"') return .{ .refused = .failed };
        return .{ .url = w.url };
    }
    const W = struct { @"error": []const u8 = "" };
    const w = std.json.parseFromSliceLeaky(W, a, body, .{ .ignore_unknown_fields = true }) catch W{};
    const e = w.@"error";
    const eql = std.mem.eql;
    if (status == 429) return .{ .refused = .busy };
    if (status == 503) return .{ .refused = .unavailable };
    if (eql(u8, e, "no_license")) return .{ .refused = .no_license };
    if (eql(u8, e, "license_inactive")) return .{ .refused = .inactive };
    if (eql(u8, e, "not_pro") or eql(u8, e, "test_license")) return .{ .refused = .not_eligible };
    return .{ .refused = .failed };
}

// ---- the worker: code, tokens, link, sign out ---------------------------------------------------

pub const Job = struct {
    sys: Sys,
    api_buf: [256]u8 = undefined,
    api_len: usize = 0,
    code_buf: [CODE_MAX]u8 = undefined,
    code_len: usize = 0,
    redirect_buf: [64]u8 = undefined,
    redirect_len: usize = 0,
    pkce: Pkce = undefined,
    key_buf: [KEY_MAX]u8 = undefined,
    key_len: usize = 0,
    // A second PKCE pair, only for the handoff the link may bring.
    handoff_pkce: Pkce = undefined,
    // Cancel was pressed: no link is asked for after this, so none of the account's is used up.
    stop: std.atomic.Value(bool) = .init(false),
};

pub const Result = struct {
    refused: Refusal = .none,
    url_buf: [URL_MAX]u8 = undefined,
    url_len: usize = 0,
    handoff: handoff.Handoff = .{},

    pub fn url(r: *const Result) []const u8 {
        return r.url_buf[0..r.url_len];
    }
};

pub fn run(job: *Job, cancel: *const zigui.background.Cancel) ?Result {
    _ = cancel;
    var res: Result = .{};
    var arena = std.heap.ArenaAllocator.init(job.sys.gpa);
    defer arena.deinit();
    // fetch_link copies the link into `res` itself: the reply it points into is wiped on return.
    switch (fetch_link(job, arena.allocator(), &res)) {
        .refused => |r| res.refused = r,
        .url => std.debug.assert(res.url_len > 0),
    }
    std.crypto.secureZero(u8, &job.code_buf);
    std.crypto.secureZero(u8, &job.pkce.verifier);
    std.crypto.secureZero(u8, &job.handoff_pkce.verifier);
    const out = res;
    res.handoff.wipe();
    return out;
}

fn fetch_link(job: *Job, a: std.mem.Allocator, res: *Result) Link {
    const base = job.api_buf[0..job.api_len];
    var tb: [1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &tb);
    const tbody = token_body(&tb, job.code_buf[0..job.code_len], job.redirect_buf[0..job.redirect_len], &job.pkce) orelse return .{ .refused = .failed };
    const tr = post(job.sys, a, base, "/v1/app/token", "", tbody) orelse return .{ .refused = .offline };
    defer std.crypto.secureZero(u8, @constCast(tr.body));
    if (tr.status != 200) {
        std.log.scoped(.upgrade).warn("sign-in: the token exchange answered {d}", .{tr.status});
        return .{ .refused = .unfinished };
    }
    const t = read_tokens(a, tr.body);
    // Signed out again whatever happens next: an account keeps a few signed-in apps, and a
    // leftover one would push out a real device.
    defer if (t.refresh.len > 0) sign_out(job.sys, base, t.refresh);
    if (t.access.len == 0) return .{ .refused = .failed };
    if (job.stop.load(.acquire)) return .{ .refused = .cancelled };
    var lb: [KEY_MAX + 96]u8 = undefined; // the key, the handoff challenge and the JSON around them
    const lbody = link_body(&lb, job.key_buf[0..job.key_len], &job.handoff_pkce.challenge) orelse return .{ .refused = .failed };
    const lr = post(job.sys, a, base, LINK_PATH, t.access, lbody) orelse return .{ .refused = .offline };
    defer std.crypto.secureZero(u8, @constCast(lr.body));
    const out = read_link(a, lr.status, lr.body);
    if (out == .refused) std.log.scoped(.upgrade).warn("upgrade link: the hub answered {d}", .{lr.status});
    if (out == .url) {
        std.debug.assert(out.url.len <= res.url_buf.len);
        @memcpy(res.url_buf[0..out.url.len], out.url);
        res.url_len = out.url.len;
        const code = read_handoff(a, lr.body);
        if (code.len > 0) {
            @memcpy(res.handoff.code_buf[0..code.len], code);
            res.handoff.code_len = code.len;
            res.handoff.verifier = job.handoff_pkce.verifier;
        }
    }
    return out;
}

fn post(sys: Sys, a: std.mem.Allocator, base: []const u8, path: []const u8, bearer: []const u8, body: []const u8) ?net_fetch.Response {
    std.debug.assert(path.len > 0 and path[0] == '/');
    const url = std.fmt.allocPrint(a, "{s}{s}", .{ base, path }) catch return null;
    if (bearer.len == 0) return net_fetch.request(sys, a, .POST, url, &.{.{ .name = "content-type", .value = "application/json" }}, body, REPLY_MAX);
    const auth = std.fmt.allocPrint(a, "Bearer {s}", .{bearer}) catch return null;
    defer std.crypto.secureZero(u8, auth);
    return net_fetch.request(sys, a, .POST, url, &.{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "authorization", .value = auth },
    }, body, REPLY_MAX);
}

fn sign_out(sys: Sys, base: []const u8, refresh: []const u8) void {
    var mem: [16 * 1024]u8 = undefined;
    var small = std.heap.FixedBufferAllocator.init(&mem);
    var rb: [512]u8 = undefined;
    if (revoke_body(&rb, refresh)) |body| _ = post(sys, small.allocator(), base, "/v1/app/revoke", "", body);
    std.crypto.secureZero(u8, &mem);
    std.crypto.secureZero(u8, &rb);
}

// ---- the browser's way back: one request to 127.0.0.1 ------------------------------------------

const PAGE =
    \\HTTP/1.1 200 OK
    \\Content-Type: text/html; charset=utf-8
    \\Cache-Control: no-store
    \\Connection: close
    \\
    \\<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Dover</title></head>
    \\<body style="font-family:-apple-system,'Segoe UI',Roboto,sans-serif;background:#f5f7fa;color:#0e1116;display:grid;place-items:center;height:90vh;margin:0">
    \\<div style="text-align:center"><p style="font-size:18px;font-weight:600;margin:0 0 6px">You're signed in</p><p style="margin:0;color:#56687c">You can close this tab and go back to Dover.</p></div></body></html>
;

pub const Loopback = struct {
    gpa: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.Io.net.Server,
    port: u16,
    state: [STATE_LEN]u8, // this sign-in's: a redirect with any other is not its answer
    thread: std.Thread = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    // The connection being read, so stop() can cut it rather than wait for its sender.
    mu: std.atomic.Mutex = .unlocked,
    current: ?std.Io.net.Stream = null,
    uri_buf: [2048]u8 = undefined,
    uri_len: usize = 0,

    pub fn start(gpa: std.mem.Allocator, state: *const [STATE_LEN]u8) ?*Loopback {
        const lp = gpa.create(Loopback) catch return null;
        lp.* = .{ .gpa = gpa, .threaded = .init(gpa, .{}), .server = undefined, .port = 0, .state = state.* };
        const io = lp.threaded.io();
        const any = std.Io.net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
        lp.server = any.listen(io, .{}) catch {
            lp.threaded.deinit();
            gpa.destroy(lp);
            return null;
        };
        lp.port = lp.server.socket.address.getPort();
        lp.thread = std.Thread.spawn(.{}, serve, .{lp}) catch {
            lp.server.deinit(io);
            lp.threaded.deinit();
            gpa.destroy(lp);
            return null;
        };
        std.debug.assert(lp.port != 0);
        return lp;
    }

    // Ends the listener without waiting on anyone: the connection being read is cut, and a
    // connection of its own wakes the accept, which then sees it is stopping.
    pub fn stop(lp: *Loopback) void {
        const io = lp.threaded.io();
        lp.stopping.store(true, .release);
        lp.lock();
        if (lp.current) |c| c.shutdown(io, .both) catch {};
        lp.mu.unlock();
        if (!lp.done.load(.acquire)) {
            const self = std.Io.net.IpAddress.parseIp4("127.0.0.1", lp.port) catch unreachable;
            if (self.connect(io, .{ .mode = .stream })) |c| c.close(io) else |_| {}
        }
        lp.thread.join();
        lp.server.deinit(io);
        lp.threaded.deinit();
        std.crypto.secureZero(u8, &lp.uri_buf); // the redirect, sign-in code and all
        lp.gpa.destroy(lp);
    }

    fn lock(lp: *Loopback) void {
        while (!lp.mu.tryLock()) std.atomic.spinLoopHint();
    }

    fn set_current(lp: *Loopback, c: ?std.Io.net.Stream) void {
        lp.lock();
        defer lp.mu.unlock();
        lp.current = c;
    }

    // Takes requests until one brings this sign-in's answer: a browser may first ask for a
    // favicon, open a connection it never uses, or another page may ask for /auth.
    fn serve(lp: *Loopback) void {
        defer lp.done.store(true, .release);
        const io = lp.threaded.io();
        while (!lp.stopping.load(.acquire)) {
            const stream = lp.server.accept(io) catch return;
            lp.set_current(stream);
            defer {
                lp.set_current(null);
                stream.close(io);
            }
            if (lp.stopping.load(.acquire)) return;
            if (lp.answer(io, stream)) return;
        }
    }

    // One connection's request; true once it was this sign-in's answer. A connection whose
    // request line hasn't come in READ_WAIT_MS is let go, so the next one is heard.
    fn answer(lp: *Loopback, io: std.Io, stream: std.Io.net.Stream) bool {
        var rbuf: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &rbuf); // it held the redirect line, code and all
        var wbuf: [1024]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        var w = stream.writer(io, &wbuf);
        const line = request_line(io, stream, &r.interface) orelse return false;
        const target = request_target(line) orelse return false;
        if (!std.mem.startsWith(u8, target, LOOPBACK_PATH ++ "?") or !lp.ours(target)) {
            w.interface.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {};
            w.interface.flush() catch {};
            finish(io, stream, &r.interface, &lp.stopping);
            return false;
        }
        const uri = std.fmt.bufPrint(&lp.uri_buf, "http://127.0.0.1:{d}{s}", .{ lp.port, target }) catch return false;
        lp.uri_len = uri.len;
        var crlf: [PAGE.len * 2]u8 = undefined;
        w.interface.writeAll(to_crlf(&crlf, PAGE)) catch {};
        w.interface.flush() catch {};
        finish(io, stream, &r.interface, &lp.stopping);
        lp.done.store(true, .release);
        if (comptime !builtin.is_test) zigui.background.nudge(); // the app may be idle: wake it
        return true;
    }

    // Whether a request's query carries this sign-in's state.
    fn ours(lp: *const Loopback, target: []const u8) bool {
        const q = target[std.mem.indexOfScalar(u8, target, '?').? + 1 ..];
        var it = std.mem.splitScalar(u8, q, '&');
        while (it.next()) |pair| {
            if (!std.mem.startsWith(u8, pair, "state=")) continue;
            const v = pair["state=".len..];
            return v.len == STATE_LEN and std.crypto.timing_safe.eql([STATE_LEN]u8, v[0..STATE_LEN].*, lp.state);
        }
        return false;
    }
};

// Ends an answered connection so the browser gets the page: the rest of the request (its headers)
// is read and dropped and the write side closed first. Closing with unread bytes makes the system
// send a reset instead, and a browser that gets one may drop the page it was sent (Safari shows
// "Can't Connect to the Server").
fn finish(io: std.Io, stream: std.Io.net.Stream, r: *std.Io.Reader, stopping: *const Flag) void {
    stream.shutdown(io, .send) catch {};
    const wait: i96 = @as(i96, DRAIN_MS) * std.time.ns_per_ms;
    const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + wait;
    var rounds: usize = 0;
    while (rounds < DRAIN_ROUNDS) : (rounds += 1) {
        r.toss(r.buffered().len);
        // A stop may not wake the wait on every system (Windows' driver poll), so look between
        // short waits rather than sleep out the rest of the drain.
        if (stopping.load(.acquire)) return;
        const left = deadline - std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (left <= 0) return;
        const ms: u31 = @intCast(@max(1, @min(DRAIN_STEP_MS, @divTrunc(left, std.time.ns_per_ms))));
        if (!(sock_ready.readable(stream.socket.handle, ms) orelse false)) continue;
        r.fillMore() catch return; // the browser closed its side: all read
    }
}

const Flag = std.atomic.Value(bool);

// How long, and over how many reads, the rest of an answered request is waited for.
const DRAIN_MS: i64 = if (builtin.is_test) 100 else 1000;
const DRAIN_ROUNDS = 64;
const DRAIN_STEP_MS: i64 = 100;

// How long the listener waits for a connection's request line, however it trickles in, before
// taking the next connection.
const READ_WAIT_MS: i64 = if (builtin.is_test) 300 else 5000;

// The request line, read only as its bytes arrive and only until READ_WAIT_MS has passed.
fn request_line(io: std.Io, stream: std.Io.net.Stream, r: *std.Io.Reader) ?[]u8 {
    const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, READ_WAIT_MS) * std.time.ns_per_ms;
    while (std.mem.indexOfScalar(u8, r.buffered(), '\n') == null) {
        if (r.buffered().len == r.buffer.len) return null;
        const left = deadline - std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (left <= 0) return null;
        const ms: u31 = @intCast(@max(1, @min(READ_WAIT_MS, @divTrunc(left, std.time.ns_per_ms))));
        if (!(sock_ready.readable(stream.socket.handle, ms) orelse false)) return null;
        r.fillMore() catch return null;
    }
    const line = r.takeDelimiterInclusive('\n') catch return null;
    std.debug.assert(line[line.len - 1] == '\n');
    return line;
}

// "GET /auth?code=... HTTP/1.1" -> "/auth?code=..."; null for any other method or shape.
fn request_target(line: []const u8) ?[]const u8 {
    if (line.len > 2048 or !std.mem.startsWith(u8, line, "GET /")) return null;
    const rest = line["GET ".len..];
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
    if (!std.mem.startsWith(u8, rest[sp..], " HTTP/1.")) return null;
    std.debug.assert(sp > 0);
    return rest[0..sp];
}

// The page's head lines end in CRLF, as HTTP wants; the source has plain newlines.
fn to_crlf(buf: []u8, text: []const u8) []const u8 {
    std.debug.assert(buf.len >= text.len * 2);
    var n: usize = 0;
    var head = true;
    for (text, 0..) |c, i| {
        if (c == '\n' and head) {
            buf[n] = '\r';
            n += 1;
            if (i > 0 and text[i - 1] == '\n') head = false;
        }
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

// ---- the sign-in on the UI thread ---------------------------------------------------------------

pub const Phase = enum { idle, browser, linking, failed };

pub const Flow = struct {
    phase: Phase = .idle,
    why: Refusal = .none,
    pkce: Pkce = undefined,
    redirect_buf: [64]u8 = undefined,
    redirect_len: usize = 0,
    loop: ?*Loopback = null,
    started_ns: i96 = 0,
    task: zigui.Task(Result) = .{},
    job: Job = undefined,
    // The handoff the last link came with, until the caller takes it.
    handoff: handoff.Handoff = .{},

    pub fn redirect(f: *const Flow) []const u8 {
        return f.redirect_buf[0..f.redirect_len];
    }

    // Also while a cancelled worker still runs: its job may not be replaced under it.
    pub fn busy(f: *Flow) bool {
        return f.phase == .browser or f.phase == .linking or f.task.busy();
    }

    // Opens the hub's sign-in in the browser; the answer comes back to a listener of its own.
    // `open` is the app's way to open an address.
    pub fn begin(f: *Flow, sys: Sys, open: *const fn (Sys, []const u8) void) void {
        if (f.busy()) return;
        f.stop_listening();
        f.pkce = pkce(sys.io);
        const lp = Loopback.start(sys.gpa, &f.pkce.state) orelse return f.fail(.no_browser);
        f.loop = lp;
        const r = std.fmt.bufPrint(&f.redirect_buf, "http://127.0.0.1:{d}" ++ LOOPBACK_PATH, .{lp.port}) catch unreachable;
        f.redirect_len = r.len;
        var hb: [256]u8 = undefined;
        var ub: [1024]u8 = undefined;
        const url = authorize_url(&ub, hub(sys, &hb), r, &f.pkce) orelse return f.fail(.failed);
        f.why = .none;
        f.phase = .browser;
        f.started_ns = std.Io.Timestamp.now(sys.io, .awake).nanoseconds;
        open(sys, url);
    }

    pub fn cancel(f: *Flow) void {
        f.stop_listening();
        if (f.phase == .linking) f.job.stop.store(true, .release);
        if (f.phase == .browser) f.phase = .idle;
    }

    fn stop_listening(f: *Flow) void {
        if (f.loop) |lp| lp.stop();
        f.loop = null;
    }

    fn fail(f: *Flow, why: Refusal) void {
        std.debug.assert(why != .none);
        f.stop_listening();
        f.phase = .failed;
        f.why = why;
    }

    // Each frame while the browser is open: the code it came back with starts the worker, which
    // asks for a link to `key`. True when the phase changed.
    pub fn poll_browser(f: *Flow, sys: Sys, key: []const u8) bool {
        if (f.phase != .browser) return false;
        if (std.Io.Timestamp.now(sys.io, .awake).nanoseconds - f.started_ns > DEADLINE_NS) {
            f.fail(.unfinished);
            return true;
        }
        const lp = f.loop orelse return false;
        if (!lp.done.load(.acquire)) return false;
        f.loop = null;
        defer lp.stop();
        if (lp.uri_len == 0) {
            f.fail(.unfinished);
            return true;
        }
        switch (read_redirect(lp.uri_buf[0..lp.uri_len], f.redirect(), &f.pkce)) {
            .foreign => f.fail(.unfinished),
            .refused => |e| f.fail(if (std.mem.eql(u8, e, "access_denied")) .cancelled else .failed),
            .code => |code| f.start_link(sys, code, key),
        }
        return true;
    }

    fn start_link(f: *Flow, sys: Sys, code: []const u8, key: []const u8) void {
        if (key.len == 0 or key.len > KEY_MAX) return f.fail(.unavailable);
        f.job = .{ .sys = sys, .pkce = f.pkce, .handoff_pkce = pkce(sys.io) };
        var ab: [256]u8 = undefined;
        const base = api(sys, &ab);
        @memcpy(f.job.api_buf[0..base.len], base);
        f.job.api_len = base.len;
        @memcpy(f.job.code_buf[0..code.len], code);
        f.job.code_len = code.len;
        @memcpy(f.job.redirect_buf[0..f.redirect_len], f.redirect());
        f.job.redirect_len = f.redirect_len;
        @memcpy(f.job.key_buf[0..key.len], key);
        f.job.key_len = key.len;
        std.crypto.secureZero(u8, &f.pkce.verifier);
        f.phase = .linking;
        zigui.background.submit(&f.task, &f.job, run);
    }

    // The worker's answer, once: the link to download, or why there is none.
    pub fn take_link(f: *Flow, out: []u8) ?[]const u8 {
        if (f.phase != .linking) return null;
        var res = f.task.poll() orelse return null;
        // The task keeps its own copy of the result: the handoff in it goes now.
        f.task.result.handoff.wipe();
        defer res.handoff.wipe();
        if (res.refused != .none) {
            f.fail(res.refused);
            return null;
        }
        std.debug.assert(res.url_len <= out.len);
        @memcpy(out[0..res.url_len], res.url());
        f.handoff.wipe();
        f.handoff = res.handoff;
        f.phase = .idle;
        return out[0..res.url_len];
    }

    pub fn shutdown(f: *Flow) void {
        f.stop_listening();
    }
};

const testing = std.testing;

test "the authorize address carries the desktop client, the encoded loopback redirect and S256" {
    const p = pkce(testing.io);
    var buf: [1024]u8 = undefined;
    const url = authorize_url(&buf, HUB, "http://127.0.0.1:5123/auth", &p).?;
    try testing.expect(std.mem.startsWith(u8, url, "https://hub.usedover.app/app/authorize?response_type=code&client_id=dover-desktop&redirect_uri=http%3A%2F%2F127.0.0.1%3A5123%2Fauth&code_challenge="));
    try testing.expect(std.mem.indexOf(u8, url, "&code_challenge_method=S256&state=") != null);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&p.verifier, &digest, .{});
    var want: [VERIFIER_LEN]u8 = undefined;
    _ = b64.Encoder.encode(&want, &digest);
    try testing.expectEqualSlices(u8, &want, &p.challenge);
}

test "a redirect is this sign-in's only with its state; an error ends it, a stranger's is dropped" {
    const p = pkce(testing.io);
    const r = "http://127.0.0.1:5123/auth";
    var buf: [256]u8 = undefined;
    const good = try std.fmt.bufPrint(&buf, "{s}?code=C0DE-1&state={s}", .{ r, &p.state });
    try testing.expectEqualStrings("C0DE-1", read_redirect(good, r, &p).code);
    var b2: [256]u8 = undefined;
    const denied = try std.fmt.bufPrint(&b2, "{s}?error=access_denied&state={s}", .{ r, &p.state });
    try testing.expectEqualStrings("access_denied", read_redirect(denied, r, &p).refused);
    try testing.expect(read_redirect(r ++ "?code=X&state=AAAAAAAAAAAAAAAAAAAAAA", r, &p) == .foreign);
    try testing.expect(read_redirect(r ++ "?code=X", r, &p) == .foreign);
    try testing.expect(read_redirect("http://127.0.0.1:9/auth?code=X", r, &p) == .foreign);
    var b3: [256]u8 = undefined;
    const odd = try std.fmt.bufPrint(&b3, "{s}?code=a%22b&state={s}", .{ r, &p.state });
    try testing.expect(read_redirect(odd, r, &p) == .foreign);
}

test "request bodies: the key and tokens go out only in their safe characters" {
    var buf: [512]u8 = undefined;
    const ch: [VERIFIER_LEN]u8 = @splat('c');
    try testing.expectEqualStrings("{\"key\":\"2.1.0/dover-addon-2.1.0-linux-x86_64.tar.gz\",\"handoff_challenge\":\"" ++ ch ++ "\"}", link_body(&buf, "2.1.0/dover-addon-2.1.0-linux-x86_64.tar.gz", &ch).?);
    try testing.expect(link_body(&buf, "2.1.0/a\"b", &ch) == null);
    try testing.expect(link_body(&buf, "", &ch) == null);
    try testing.expect(link_body(&buf, "2.1.0/dover-addon-2.1.0-x.tar.gz", "short") == null);
    // The handoff a link may come with: only a usable code.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("dvc_x-1", read_handoff(arena.allocator(), "{\"url\":\"https://x\",\"handoff\":\"dvc_x-1\"}"));
    try testing.expectEqualStrings("", read_handoff(arena.allocator(), "{\"url\":\"https://x\"}"));
    try testing.expectEqualStrings("", read_handoff(arena.allocator(), "{\"handoff\":\"a b\"}"));
    try testing.expectEqualStrings("{\"token\":\"dvr_x\",\"client_id\":\"dover-desktop\"}", revoke_body(&buf, "dvr_x").?);
    try testing.expect(revoke_body(&buf, "a b") == null);
}

test "the hub's answers: a link, or a reason the About page can show" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("https://r2.test/k?X-Amz-Expires=300", read_link(a, 200, "{\"url\":\"https://r2.test/k?X-Amz-Expires=300\",\"expires_in\":300}").url);
    try testing.expectEqual(Refusal.failed, read_link(a, 200, "{\"url\":\"http://r2.test/k\"}").refused);
    try testing.expectEqual(Refusal.failed, read_link(a, 200, "nope").refused);
    try testing.expectEqual(Refusal.no_license, read_link(a, 403, "{\"error\":\"no_license\"}").refused);
    try testing.expectEqual(Refusal.inactive, read_link(a, 403, "{\"error\":\"license_inactive\"}").refused);
    try testing.expectEqual(Refusal.not_eligible, read_link(a, 403, "{\"error\":\"test_license\"}").refused);
    try testing.expectEqual(Refusal.not_eligible, read_link(a, 403, "{\"error\":\"not_pro\"}").refused);
    try testing.expectEqual(Refusal.busy, read_link(a, 429, "{\"error\":\"too_many_requests\"}").refused);
    try testing.expectEqual(Refusal.unavailable, read_link(a, 503, "{\"error\":\"not_configured\"}").refused);
    try testing.expectEqual(Refusal.failed, read_link(a, 401, "{\"error\":\"sign_in\"}").refused);
    const t = read_tokens(a, "{\"access_token\":\"dva_1\",\"token_type\":\"Bearer\",\"refresh_token\":\"dvr_2\"}");
    try testing.expectEqualStrings("dva_1", t.access);
    try testing.expectEqualStrings("dvr_2", t.refresh);
    // A bad access token still leaves the refresh token to revoke.
    const bad = read_tokens(a, "{\"access_token\":\"a b\",\"refresh_token\":\"dvr_3\"}");
    try testing.expectEqualStrings("", bad.access);
    try testing.expectEqualStrings("dvr_3", bad.refresh);
    try testing.expectEqualStrings("", read_tokens(a, "nope").refresh);
    try testing.expectEqual(Refusal.failed, read_link(a, 200, "{\"url\":\"https://r2.test/k\\tx\"}").refused);
    try testing.expectEqual(Refusal.failed, read_link(a, 200, "{\"url\":\"https://r2.test/k\\u0000\"}").refused);
}

test "a Debug build's hub address: https to a plain host, or http to this machine's port" {
    try testing.expect(dev_base_ok("https://hub.test"));
    try testing.expect(dev_base_ok("http://127.0.0.1:8080"));
    try testing.expect(dev_base_ok("http://localhost:3000"));
    for ([_][]const u8{ "http://localhost:@evil.test", "http://127.0.0.1:80/x", "https://u@evil.test", "https://hub.test/x", "https://hub.test:443", "http://evil.test", "https://", "ftp://x" }) |v| {
        try testing.expect(!dev_base_ok(v));
    }
}

fn get(io: std.Io, port: u16, path: []const u8) ![]const u8 {
    const to = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    const c = try to.connect(io, .{ .mode = .stream });
    defer c.close(io);
    var wbuf: [512]u8 = undefined;
    var w = c.writer(io, &wbuf);
    try w.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{path});
    try w.interface.flush();
    var rbuf: [1024]u8 = undefined;
    var r = c.reader(io, &rbuf);
    const head = try r.interface.takeDelimiterInclusive('\n');
    return if (std.mem.startsWith(u8, head, "HTTP/1.1 200")) "200" else if (std.mem.startsWith(u8, head, "HTTP/1.1 404")) "404" else "other";
}

test "the listener takes this sign-in's answer once; a favicon, an idle connection and another state's are let be" {
    const gpa = testing.allocator;
    const p = pkce(testing.io);
    const lp = Loopback.start(gpa, &p.state).?;
    defer lp.stop();
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const to = try std.Io.net.IpAddress.parseIp4("127.0.0.1", lp.port);
    const idle = try to.connect(io, .{ .mode = .stream });
    defer idle.close(io);
    try testing.expectEqualStrings("404", try get(io, lp.port, "/favicon.ico"));
    try testing.expectEqualStrings("404", try get(io, lp.port, "/auth?code=EVIL&state=AAAAAAAAAAAAAAAAAAAAAA"));
    try testing.expect(!lp.done.load(.acquire));
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/auth?code=C0DE&state={s}", .{&p.state});
    try testing.expectEqualStrings("200", try get(io, lp.port, path));
    while (!lp.done.load(.acquire)) try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expect(std.mem.endsWith(u8, lp.uri_buf[0..lp.uri_len], path));
}

test "a browser whose headers come after the request line still gets the whole page" {
    const gpa = testing.allocator;
    const p = pkce(testing.io);
    const lp = Loopback.start(gpa, &p.state).?;
    defer lp.stop();
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const to = try std.Io.net.IpAddress.parseIp4("127.0.0.1", lp.port);
    const c = try to.connect(io, .{ .mode = .stream });
    defer c.close(io);
    var wbuf: [2048]u8 = undefined;
    var w = c.writer(io, &wbuf);
    try w.interface.print("GET /auth?code=C0DE&state={s} HTTP/1.1\r\n", .{&p.state});
    try w.interface.flush();
    try io.sleep(.fromMilliseconds(30), .awake); // the page is sent before these arrive
    try w.interface.writeAll("Host: 127.0.0.1\r\n");
    for (0..20) |_| try w.interface.writeAll("Accept-Language: en-US,en;q=0.9\r\n");
    try w.interface.writeAll("\r\n");
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = c.reader(io, &rbuf);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    try r.interface.appendRemainingUnlimited(gpa, &got); // a reset here would be an error
    try testing.expect(std.mem.startsWith(u8, got.items, "HTTP/1.1 200"));
    try testing.expect(std.mem.indexOf(u8, got.items, "You're signed in") != null);
}

test "a browser whose headers outrun the listener's buffer still gets the whole page" {
    const gpa = testing.allocator;
    const p = pkce(testing.io);
    const lp = Loopback.start(gpa, &p.state).?;
    defer lp.stop();
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const to = try std.Io.net.IpAddress.parseIp4("127.0.0.1", lp.port);
    const c = try to.connect(io, .{ .mode = .stream });
    defer c.close(io);
    var wbuf: [16 * 1024]u8 = undefined;
    var w = c.writer(io, &wbuf);
    // More than the listener's 4096-byte reader holds, in one go: bytes are still unread when it
    // answers, which is when closing without reading them sends a reset.
    try w.interface.print("GET /auth?code=C0DE&state={s} HTTP/1.1\r\n", .{&p.state});
    try w.interface.writeAll("Host: 127.0.0.1\r\n");
    for (0..300) |_| try w.interface.writeAll("Accept-Language: en-US,en;q=0.9\r\n");
    try w.interface.writeAll("\r\n");
    try w.interface.flush();
    try io.sleep(.fromMilliseconds(50), .awake);
    var rbuf: [4096]u8 = undefined;
    var r = c.reader(io, &rbuf);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    try r.interface.appendRemainingUnlimited(gpa, &got); // a reset here would be an error
    try testing.expect(std.mem.startsWith(u8, got.items, "HTTP/1.1 200"));
    try testing.expect(std.mem.indexOf(u8, got.items, "You're signed in") != null);
}

test "stopping a listener a connection holds open, sending nothing, returns at once" {
    const gpa = testing.allocator;
    const p = pkce(testing.io);
    const lp = Loopback.start(gpa, &p.state).?;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const to = try std.Io.net.IpAddress.parseIp4("127.0.0.1", lp.port);
    const idle = try to.connect(io, .{ .mode = .stream });
    defer idle.close(io);
    try io.sleep(.fromMilliseconds(50), .awake);
    const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    lp.stop();
    try testing.expect(std.Io.Timestamp.now(io, .awake).nanoseconds - t0 < 500 * std.time.ns_per_ms);
}
