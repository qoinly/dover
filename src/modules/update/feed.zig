const std = @import("std");
const builtin = @import("builtin");
const Sys = @import("../../platform/sys.zig").Sys;
const http = @import("../../net/http/http.zig");
const conn = @import("../../net/http/conn.zig");
const cookies = @import("../../net/http/cookies.zig");
const keys = @import("keys.zig");
const verify = @import("verify.zig");
const manifest = @import("manifest.zig");
const stage = @import("stage.zig");

// One update check: GET <base>/v1/<channel>/manifest.json and manifest.sig through Dover's own HTTP
// stack, verify the signature, parse the manifest and weigh it against this build. It runs whole on
// a zigui.background job and hands back a small Result; the UI thread stores it (state.zig).
//
// The requests carry nothing but what every Dover request carries (Host, User-Agent, Accept,
// Accept-Encoding): no cookie, no client certificate, no identifier of this install.

const log_safe = @import("../../platform/log_safe.zig");
const log = std.log.scoped(.update);

pub const DEFAULT_BASE = "https://updates.usedover.app";
pub const MAX_BASE = 200;
const TIMEOUT_MS = 15_000;
const MAX_VERSION = 64;

// What the environment says about updates, read once at start.
//   DOVER_UPDATES=off              no checks at all (a managed machine)
//   DOVER_UPDATE_BASE=<url>        another feed, for tests and staging; the signature still decides
//   DOVER_UPDATE_TEST_PUBKEY=<f>   one more trusted key, Debug builds only (see test_key_honoured)
pub const Config = struct {
    disabled: bool = false,
    // False when DOVER_UPDATE_BASE is set but isn't a usable http(s) address: checks then fail
    // with that reason instead of quietly going to the default feed.
    base_ok: bool = true,
    // DOVER_UPDATE_BASE is set: a development build may then check by hand, for testing.
    base_overridden: bool = false,
    base_buf: [MAX_BASE]u8 = undefined,
    base_len: usize = 0,
    key_buf: [keys.MAX_TRUSTED + 1]keys.Key = undefined,
    key_count: usize = 0,

    pub fn base(self: *const Config) []const u8 {
        return self.base_buf[0..self.base_len];
    }

    pub fn trusted(self: *const Config) []const keys.Key {
        return self.key_buf[0..self.key_count];
    }
};

// A throwaway key for a local feed is only ever trusted by a Debug build: a release build doesn't
// read the variable, so no environment can add a key to it.
pub const test_key_honoured = builtin.mode == .debug;

pub fn config_from_env(sys: Sys) Config {
    var c: Config = .{};
    if (env(sys, "DOVER_UPDATES")) |v| {
        defer sys.gpa.free(v);
        c.disabled = std.ascii.eqlIgnoreCase(v, "off");
    }
    if (env(sys, "DOVER_UPDATE_BASE")) |v| {
        defer sys.gpa.free(v);
        c.base_overridden = true;
        c.base_ok = set_base(&c, v);
        if (!c.base_ok) log.warn("DOVER_UPDATE_BASE isn't an http(s) address; update checks will fail", .{});
    } else {
        const ok = set_base(&c, DEFAULT_BASE);
        std.debug.assert(ok);
    }
    for (keys.trusted) |k| {
        c.key_buf[c.key_count] = k;
        c.key_count += 1;
    }
    if (comptime test_key_honoured) {
        if (env(sys, "DOVER_UPDATE_TEST_PUBKEY")) |path| {
            defer sys.gpa.free(path);
            if (read_test_key(sys, path)) |k| {
                c.key_buf[c.key_count] = k;
                c.key_count += 1;
                log.warn("trusting the update test key from DOVER_UPDATE_TEST_PUBKEY (Debug build)", .{});
            } else |err| log.warn("DOVER_UPDATE_TEST_PUBKEY: {s}", .{@errorName(err)});
        }
    }
    std.debug.assert(c.key_count <= c.key_buf.len);
    return c;
}

fn env(sys: Sys, key: []const u8) ?[]const u8 {
    return sys.env.getAlloc(sys.gpa, key) catch null;
}

fn read_test_key(sys: Sys, path: []const u8) !keys.Key {
    var buf: [keys.PUBLIC_FILE_LEN + 1]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(sys.io, path, &buf);
    return keys.decode_public(bytes);
}

// An http(s) address with a host and nothing after the path, kept without a trailing slash.
fn set_base(c: *Config, raw: []const u8) bool {
    var s = raw;
    while (s.len > 0 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (s.len == 0 or s.len > MAX_BASE) return false;
    for (s) |ch| if (ch <= ' ' or ch >= 0x7f) return false;
    const uri = std.Uri.parse(s) catch return false;
    if (!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) return false;
    const host = uri.host orelse return false;
    if (host.isEmpty()) return false;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return false;
    @memcpy(c.base_buf[0..s.len], s);
    c.base_len = s.len;
    return true;
}

// Everything a check needs, filled on the UI thread before submit and read only by the job.
pub const Job = struct {
    sys: Sys,
    config: *const Config,
    running: manifest.Running,
    local: manifest.Local,
    now: i64,
    // A quit while a check is out shuts its socket instead of waiting for the timeout.
    cancel: conn.Cancel = .{},
};

pub const Outcome = enum { up_to_date, available, failed };

pub const Reason = enum {
    none,
    not_configured,
    bad_base,
    offline,
    timeout,
    tls,
    http_status,
    too_large,
    bad_signature,
    unknown_key,
    bad_manifest,
    old_seq,
    expired,
    wrong_channel,
    internal,
};

pub const Result = struct {
    outcome: Outcome,
    reason: Reason = .none,
    // The channel checked: one left while the check ran is dropped (state.zig).
    channel: manifest.Channel = .stable,
    // The HTTP status when reason is http_status.
    status: u16 = 0,
    // The seq of a manifest that verified and was fresh, for state.zig to remember; 0 otherwise.
    seq: u64 = 0,
    version_buf: [MAX_VERSION]u8 = undefined,
    version_len: u8 = 0,
    critical: bool = false,
    direct: bool = true,
    // The artifact this build downloads for the offer: its feed path or object key, size and
    // SHA-256. Empty when the manifest has none for this platform.
    art_buf: [stage.MAX_URL]u8 = undefined,
    art_len: u16 = 0,
    art_size: u64 = 0,
    art_sha256: [32]u8 = @splat(0),

    pub fn version(self: *const Result) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    fn failed(reason: Reason) Result {
        std.debug.assert(reason != .none);
        return .{ .outcome = .failed, .reason = reason };
    }
};

// The plain-words reason for "Couldn't check: <reason>".
pub fn reason_text(reason: Reason, status: u16, buf: []u8) []const u8 {
    return switch (reason) {
        .none => "",
        .not_configured => "updates aren't configured in this build",
        .bad_base => "DOVER_UPDATE_BASE isn't an http(s) address",
        .offline => "the update server couldn't be reached",
        .timeout => "the update server didn't answer in time",
        .tls => "the update server's certificate couldn't be verified",
        .http_status => std.fmt.bufPrint(buf, "the update server answered {d}", .{status}) catch "the update server answered with an error",
        .too_large => "the update server sent a file larger than allowed",
        .bad_signature => "the update list's signature didn't verify",
        .unknown_key => "the update list is signed with a key this build doesn't trust",
        .bad_manifest => "the update list is malformed",
        .old_seq => "the update server sent an older update list than one already seen",
        .expired => "the update list has expired",
        .wrong_channel => "the update list is for another channel",
        .internal => "out of memory",
    };
}

// The zigui.background entry point.
pub fn run(job: *Job, cancel: *const @import("zigui").background.Cancel) ?Result {
    _ = cancel; // a quit goes through job.cancel, which also shuts the socket
    return check(job);
}

// Blocking: two small GETs, then the signature and the manifest. Never retries; a failure waits
// for the next scheduled check.
pub fn check(job: *Job) Result {
    var res = fetch_and_assess(job);
    res.channel = job.running.channel;
    return res;
}

fn fetch_and_assess(job: *Job) Result {
    const cfg = job.config;
    if (cfg.trusted().len == 0) return .failed(.not_configured);
    if (!cfg.base_ok) return .failed(.bad_base);
    var arena = std.heap.ArenaAllocator.init(job.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const channel = @tagName(job.running.channel);

    const url_m = std.fmt.allocPrint(a, "{s}/v1/{s}/manifest.json", .{ cfg.base(), channel }) catch return .failed(.internal);
    const url_s = std.fmt.allocPrint(a, "{s}/v1/{s}/manifest.sig", .{ cfg.base(), channel }) catch return .failed(.internal);
    var res: Result = .{ .outcome = .failed };
    const body_m = get(job, a, url_m, verify.MAX_MANIFEST, &res) orelse return res;
    const body_s = get(job, a, url_s, verify.SIG_FILE_LEN, &res) orelse return res;

    _ = verify.verify(cfg.trusted(), channel, body_m, body_s) catch |err| {
        log.warn("manifest signature: {s}", .{@errorName(err)});
        return .failed(switch (err) {
            error.NotConfigured => .not_configured,
            error.UnknownKey => .unknown_key,
            error.TooLarge => .too_large,
            error.BadFormat, error.BadSignature => .bad_signature,
        });
    };
    var d: manifest.Diag = .{};
    const m = manifest.parse(a, body_m, &d) catch |err| {
        log.warn("manifest: {s} at {s} {s}", .{ @errorName(err), d.field, d.platform });
        return .failed(if (err == error.OutOfMemory) .internal else .bad_manifest);
    };
    const verdict = manifest.assess(&m, job.now, job.running, job.local) catch |err| {
        log.warn("manifest seq {d}: {s}", .{ m.seq, @errorName(err) });
        return .failed(switch (err) {
            error.OldSeq => .old_seq,
            error.Expired => .expired,
            error.ChannelMismatch => .wrong_channel,
        });
    };
    res = .{ .outcome = .up_to_date, .seq = m.seq };
    switch (verdict) {
        .up_to_date => {},
        .available => |offer| {
            std.debug.assert(offer.version.len <= MAX_VERSION);
            res.outcome = .available;
            @memcpy(res.version_buf[0..offer.version.len], offer.version);
            res.version_len = @intCast(offer.version.len);
            res.critical = offer.critical;
            res.direct = offer.direct;
            // Always this build's own edition: state.zig refuses to compile an add-on build whose
            // artifacts it couldn't fetch.
            if (manifest.pick(&m, job.running.edition, job.running.platform orelse "")) |art| if (art.loc.len <= res.art_buf.len and offer.direct) {
                @memcpy(res.art_buf[0..art.loc.len], art.loc);
                res.art_len = @intCast(art.loc.len);
                res.art_size = art.size;
                res.art_sha256 = art.sha256;
            };
        },
    }
    return res;
}

// The last part of a feed address (manifest.json, manifest.sig) for the log, which names the
// host and not the whole address: DOVER_UPDATE_BASE may be any address.
fn file_of(url: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
    const path = url[0..end];
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    return path[slash + 1 ..];
}

// A 200 body of at most `max` bytes, or null with `res` set to why not.
fn get(job: *Job, a: std.mem.Allocator, url: []const u8, max: usize, res: *Result) ?[]const u8 {
    const opts: http.Options = .{
        .follow_redirects = false,
        .timeout_ms = TIMEOUT_MS,
        .verify_tls = true,
        .max_body = max,
    };
    var jar: cookies.Jar = .{ .enabled = false };
    defer jar.deinit(job.sys.gpa);
    const rec = http.run(job.sys, .{ .method = .GET, .url = url, .headers = &.{} }, opts, &job.cancel, &jar, a) catch |err| {
        log.warn("GET {s} from {s}: {s}", .{ file_of(url), log_safe.url_host(url), @errorName(err) });
        res.* = .failed(reason_of(err));
        return null;
    };
    if (rec.status_code != 200) {
        log.warn("GET {s} from {s}: status {d}", .{ file_of(url), log_safe.url_host(url), rec.status_code });
        res.* = .failed(.http_status);
        res.status = rec.status_code;
        return null;
    }
    std.debug.assert(rec.body_text.len <= max);
    return rec.body_text;
}

fn reason_of(err: anyerror) Reason {
    if (err == error.Timeout) return .timeout;
    if (err == error.BodyTooLarge) return .too_large;
    if (err == error.OutOfMemory) return .internal;
    const name = @errorName(err);
    if (std.mem.indexOf(u8, name, "Tls") != null or std.mem.indexOf(u8, name, "Certificate") != null) return .tls;
    return .offline;
}

const testing = std.testing;

test "config: the default feed, an override, and a bad override that fails instead of falling back" {
    var c: Config = .{};
    try testing.expect(set_base(&c, DEFAULT_BASE));
    try testing.expectEqualStrings("https://updates.usedover.app", c.base());
    try testing.expect(set_base(&c, "http://127.0.0.1:8765/staging//"));
    try testing.expectEqualStrings("http://127.0.0.1:8765/staging", c.base());
    for ([_][]const u8{ "", "/", "updates.usedover.app", "ftp://x", "https://", "https://x/?q=1", "https://x/#f", "https://u:p@x", "https://x /y", "https://x\ny" }) |bad| {
        try testing.expect(!set_base(&c, bad));
    }
}

test "config: DOVER_UPDATES=off disables, and the build's own keys are the only ones without the env" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    const vars = [_:null]?[*:0]const u8{ "DOVER_UPDATES=OFF", "DOVER_UPDATE_BASE=https://staging.example" };
    const sys: Sys = .{ .gpa = testing.allocator, .io = testing.io, .env = .{ .block = .{ .slice = &vars } } };
    const c = config_from_env(sys);
    try testing.expect(c.disabled);
    try testing.expectEqualStrings("https://staging.example", c.base());
    try testing.expect(c.base_overridden);
    try testing.expectEqual(keys.trusted.len, c.trusted().len);
    const none = config_from_env(.{ .gpa = testing.allocator, .io = testing.io, .env = .empty });
    try testing.expect(!none.disabled and none.base_ok and !none.base_overridden);
    try testing.expectEqualStrings(DEFAULT_BASE, none.base());
}

test "a check with no trusted key fails as not configured, before any request" {
    var c: Config = .{};
    try testing.expect(set_base(&c, "http://127.0.0.1:1"));
    var job: Job = .{
        .sys = .{ .gpa = testing.allocator, .io = testing.io, .env = .empty },
        .config = &c,
        .running = .{ .version = "2.0.0", .channel = .stable, .edition = .community, .platform = "linux-x86_64" },
        .local = .{ .bucket = 0 },
        .now = 0,
    };
    const r = check(&job);
    try testing.expectEqual(Outcome.failed, r.outcome);
    try testing.expectEqual(Reason.not_configured, r.reason);
}

// A one-thread HTTP server for the feed test: answers each request from a fixed path table, then
// closes the connection, until `count` requests are served.
const File = struct { []const u8, u16, []const u8 };

const TestServer = struct {
    server: std.Io.net.Server,
    files: []const File,
    count: usize,
    seen: [4][128]u8 = undefined,
    seen_len: [4]usize = @splat(0),

    fn serve(self: *TestServer) void {
        var threaded: std.Io.Threaded = .init(testing.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        for (0..self.count) |i| {
            const stream = self.server.accept(io) catch return;
            defer stream.close(io);
            var rbuf: [2048]u8 = undefined;
            var wbuf: [256]u8 = undefined;
            var r = stream.reader(io, &rbuf);
            var w = stream.writer(io, &wbuf);
            const line = r.interface.takeDelimiterInclusive('\n') catch return;
            if (i < self.seen.len) {
                const n = @min(line.len, self.seen[i].len);
                @memcpy(self.seen[i][0..n], line[0..n]);
                self.seen_len[i] = n;
            }
            while (r.interface.takeDelimiterInclusive('\n')) |h| {
                if (h.len <= 2) break;
            } else |_| return;
            var status: u16 = 404;
            var body: []const u8 = "";
            for (self.files) |f| if (std.mem.indexOf(u8, line, f[0]) != null) {
                status = f[1];
                body = f[2];
            };
            w.interface.print("HTTP/1.1 {d} X\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, body.len }) catch return;
            w.interface.writeAll(body) catch return;
            w.interface.flush() catch return;
        }
    }
};

fn run_against(files: []const File, count: usize, running: manifest.Running, local: manifest.Local, server_out: ?*TestServer) !Result {
    const io = testing.io;
    const any = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var ts: TestServer = .{ .server = try any.listen(io, .{}), .files = files, .count = count };
    defer ts.server.deinit(io);
    const th = try std.Thread.spawn(.{}, TestServer.serve, .{&ts});
    var c: Config = .{};
    var buf: [64]u8 = undefined;
    try testing.expect(set_base(&c, try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{ts.server.socket.address.getPort()})));
    c.key_buf[0] = try keys.decode_public(@embedFile("update_vector_pub"));
    c.key_count = 1;
    var job: Job = .{
        .sys = .{ .gpa = testing.allocator, .io = io, .env = .empty },
        .config = &c,
        .running = running,
        .local = local,
        .now = try manifest.parse_time("2026-12-10T00:00:00Z"),
    };
    const r = check(&job);
    th.join();
    if (server_out) |out| out.* = ts;
    return r;
}

const vector_files = [_]File{
    .{ "/v1/stable/manifest.json", 200, @embedFile("update_vector_manifest") },
    .{ "/v1/stable/manifest.sig", 200, @embedFile("update_vector_sig") },
};
const linux_200 = manifest.Running{ .version = "2.0.0", .channel = .stable, .edition = .community, .platform = "linux-x86_64" };

test "feed: the signed vector served over HTTP offers 2.1.0, with plain GETs to the channel's paths" {
    var ts: TestServer = undefined;
    const r = try run_against(&vector_files, 2, linux_200, .{ .bucket = 3 }, &ts);
    try testing.expectEqual(Outcome.available, r.outcome);
    try testing.expectEqualStrings("2.1.0", r.version());
    try testing.expectEqual(@as(u64, 1), r.seq);
    try testing.expect(r.direct and !r.critical);
    try testing.expectEqualStrings("/v1/artifacts/2.1.0/dover-2.1.0-linux-x86_64.tar.gz", r.art_buf[0..r.art_len]);
    try testing.expect(r.art_size > 0);
    try testing.expectEqualStrings("GET /v1/stable/manifest.json HTTP/1.1\r\n", ts.seen[0][0..ts.seen_len[0]]);
    try testing.expectEqualStrings("GET /v1/stable/manifest.sig HTTP/1.1\r\n", ts.seen[1][0..ts.seen_len[1]]);
}

test "feed: a beta check asks the beta paths, and a stable list served there fails its signature" {
    var beta = linux_200;
    beta.channel = .beta;
    const moved = [_]File{
        .{ "/v1/beta/manifest.json", 200, @embedFile("update_vector_manifest") },
        .{ "/v1/beta/manifest.sig", 200, @embedFile("update_vector_sig") },
    };
    var ts: TestServer = undefined;
    const r = try run_against(&moved, 2, beta, .{ .bucket = 0 }, &ts);
    try testing.expectEqual(Reason.bad_signature, r.reason);
    try testing.expectEqual(manifest.Channel.beta, r.channel);
    try testing.expectEqual(@as(u64, 0), r.seq);
    try testing.expectEqualStrings("GET /v1/beta/manifest.json HTTP/1.1\r\n", ts.seen[0][0..ts.seen_len[0]]);
    // The stable paths aren't asked at all.
    const none = try run_against(&vector_files, 1, beta, .{ .bucket = 0 }, null);
    try testing.expectEqual(Reason.http_status, none.reason);
    try testing.expectEqual(@as(u16, 404), none.status);
}

test "feed: up to date, outside the rollout, or an old seq" {
    var latest = linux_200;
    latest.version = "2.1.0";
    const same = try run_against(&vector_files, 2, latest, .{ .bucket = 0 }, null);
    try testing.expectEqual(Outcome.up_to_date, same.outcome);
    try testing.expectEqual(@as(u64, 1), same.seq);
    const later = try run_against(&vector_files, 2, linux_200, .{ .bucket = 10 }, null);
    try testing.expectEqual(Outcome.up_to_date, later.outcome);
    const replay = try run_against(&vector_files, 2, linux_200, .{ .highest_seq = 5, .bucket = 0 }, null);
    try testing.expectEqual(Reason.old_seq, replay.reason);
    try testing.expectEqual(@as(u64, 0), replay.seq);
}

test "feed: a tampered manifest, a missing sig or a 500 fails with its reason" {
    var tampered: [@embedFile("update_vector_manifest").len]u8 = @embedFile("update_vector_manifest").*;
    tampered[40] ^= 1;
    const bad = [_]File{ .{ "/v1/stable/manifest.json", 200, &tampered }, vector_files[1] };
    try testing.expectEqual(Reason.bad_signature, (try run_against(&bad, 2, linux_200, .{ .bucket = 0 }, null)).reason);
    const no_sig = [_]File{vector_files[0]};
    const r404 = try run_against(&no_sig, 2, linux_200, .{ .bucket = 0 }, null);
    try testing.expectEqual(Reason.http_status, r404.reason);
    try testing.expectEqual(@as(u16, 404), r404.status);
    const down = [_]File{.{ "/v1/stable/manifest.json", 500, "" }};
    try testing.expectEqual(@as(u16, 500), (try run_against(&down, 1, linux_200, .{ .bucket = 0 }, null)).status);
}

test "feed: a manifest or sig over its size cap fails as too large" {
    const big: [verify.MAX_MANIFEST + 1]u8 = @splat(' ');
    const huge = [_]File{.{ "/v1/stable/manifest.json", 200, &big }};
    try testing.expectEqual(Reason.too_large, (try run_against(&huge, 1, linux_200, .{ .bucket = 0 }, null)).reason);
    const long_sig = @embedFile("update_vector_sig") ++ "x";
    const sig_files = [_]File{ vector_files[0], .{ "/v1/stable/manifest.sig", 200, long_sig } };
    try testing.expectEqual(Reason.too_large, (try run_against(&sig_files, 2, linux_200, .{ .bucket = 0 }, null)).reason);
}

test "reasons read as plain words" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("the update server answered 503", reason_text(.http_status, 503, &buf));
    inline for (@typeInfo(Reason).@"enum".field_names) |name| {
        const r = @field(Reason, name);
        if (r != .none) try testing.expect(reason_text(r, 500, &buf).len > 0);
    }
    try testing.expectEqual(Reason.timeout, reason_of(error.Timeout));
    try testing.expectEqual(Reason.tls, reason_of(error.TlsCertificateNotVerified));
    try testing.expectEqual(Reason.offline, reason_of(error.ConnectionRefused));
}
