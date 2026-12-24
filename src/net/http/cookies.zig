const std = @import("std");
const model = @import("../../model/root.zig");

// A process-lived cookie jar (RFC 6265, simplified): a response's Set-Cookie headers are
// captured, and matching cookies are replayed on later requests to the same host/path. Not
// persisted (cookies often carry session secrets), so it resets each launch. The jar is a global
// updated only on the send worker.

pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    domain: []const u8, // lowercased, no leading dot
    path: []const u8, // default = the request directory
    secure: bool = false,
    host_only: bool = true, // no Domain attribute: exact-host match only
    expires_ms: i64 = 0, // 0 = session cookie (no expiry); else epoch ms
};

// Parse one Set-Cookie header value. `req_host`/`req_path` seed the host-only domain and the
// default path; `now_ms` resolves Max-Age. Returns null when there is no `name=value`. All
// stored strings are duped into `a`.
pub fn parse_set_cookie(a: std.mem.Allocator, line: []const u8, req_host: []const u8, req_path: []const u8, now_ms: i64) ?Cookie {
    var it = std.mem.splitScalar(u8, line, ';');
    const pair = std.mem.trim(u8, it.first(), " \t");
    const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return null;
    const name = std.mem.trim(u8, pair[0..eq], " \t");
    if (name.len == 0) return null;
    const value = std.mem.trim(u8, pair[eq + 1 ..], " \t");

    // Collect attributes as borrowed slices first, then allocate domain/path exactly once (an
    // override must not leak the default allocation).
    var domain_attr: ?[]const u8 = null;
    var path_attr: ?[]const u8 = null;
    var secure = false;
    var max_age: ?i64 = null;
    var expires: ?i64 = null;
    while (it.next()) |raw| {
        const attr = std.mem.trim(u8, raw, " \t");
        const av = std.mem.indexOfScalar(u8, attr, '=');
        const key = if (av) |i| attr[0..i] else attr;
        const val = if (av) |i| attr[i + 1 ..] else "";
        if (eql_ci(key, "Domain")) {
            const d = std.mem.trim(u8, val, " \t.");
            if (d.len > 0) domain_attr = d;
        } else if (eql_ci(key, "Path")) {
            if (val.len > 0 and val[0] == '/') path_attr = val;
        } else if (eql_ci(key, "Secure")) {
            secure = true;
        } else if (eql_ci(key, "Max-Age")) {
            const n = std.fmt.parseInt(i64, std.mem.trim(u8, val, " \t"), 10) catch continue;
            max_age = if (n <= 0) now_ms - 1000 else now_ms + n * 1000;
        } else if (eql_ci(key, "Expires")) {
            expires = parse_http_date(std.mem.trim(u8, val, " \t"));
        }
    }

    const nm = a.dupe(u8, name) catch return null;
    const vl = a.dupe(u8, value) catch {
        a.free(nm);
        return null;
    };
    const dom = lower(a, domain_attr orelse req_host) catch {
        a.free(nm);
        a.free(vl);
        return null;
    };
    const pth = (if (path_attr) |p| a.dupe(u8, p) else default_path(a, req_path)) catch {
        a.free(nm);
        a.free(vl);
        a.free(dom);
        return null;
    };
    return .{
        .name = nm,
        .value = vl,
        .domain = dom,
        .path = pth,
        .secure = secure,
        .host_only = domain_attr == null,
        .expires_ms = max_age orelse expires orelse 0, // Max-Age wins; neither means a session cookie
    };
}

// RFC 6265 default-path: the request path up to (not including) its last '/', or "/".
fn default_path(a: std.mem.Allocator, req_path: []const u8) ![]const u8 {
    if (req_path.len == 0 or req_path[0] != '/') return a.dupe(u8, "/");
    const last = std.mem.lastIndexOfScalar(u8, req_path, '/') orelse return a.dupe(u8, "/");
    if (last == 0) return a.dupe(u8, "/");
    return a.dupe(u8, req_path[0..last]);
}

// Parse an RFC 1123 HTTP-date ("Wdy, DD Mon YYYY HH:MM:SS GMT") to epoch ms; null on any
// deviation (caller then treats the cookie as a session cookie rather than mis-expiring it).
fn parse_http_date(s: []const u8) ?i64 {
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse return null;
    var it = std.mem.tokenizeAny(u8, s[comma + 1 ..], " ");
    const day = it.next() orelse return null;
    const mon = it.next() orelse return null;
    const year = it.next() orelse return null;
    const time = it.next() orelse return null;
    const d = std.fmt.parseInt(i64, day, 10) catch return null;
    const y = std.fmt.parseInt(i64, year, 10) catch return null;
    const mo = month_num(mon) orelse return null;
    var ti = std.mem.splitScalar(u8, time, ':');
    const h = std.fmt.parseInt(i64, ti.first(), 10) catch return null;
    const mi = std.fmt.parseInt(i64, ti.next() orelse return null, 10) catch return null;
    const sec = std.fmt.parseInt(i64, ti.next() orelse "0", 10) catch return null;
    return (days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + sec) * 1000;
}

fn month_num(m: []const u8) ?i64 {
    const names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (names, 1..) |n, i| if (eql_ci(m, n)) return @intCast(i);
    return null;
}

// Days since 1970-01-01 for a proleptic-Gregorian date (Howard Hinnant's algorithm).
fn days_from_civil(y_in: i64, m: i64, d: i64) i64 {
    const y = y_in - @as(i64, if (m <= 2) 1 else 0);
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe = y - era * 400;
    const doy = @divTrunc(153 * (m + (if (m > 2) @as(i64, -3) else 9)) + 2, 5) + d - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const Jar = struct {
    mu: std.atomic.Mutex = .unlocked,
    list: std.ArrayListUnmanaged(Cookie) = .empty,
    // Set from the "Send cookies" setting before each send; when false the jar neither
    // captures nor replays (the Cookies tab still shows a response's Set-Cookie regardless).
    enabled: bool = true,

    fn lock(self: *Jar) void {
        while (!self.mu.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn deinit(self: *Jar, gpa: std.mem.Allocator) void {
        for (self.list.items) |c| free_cookie(gpa, c);
        self.list.deinit(gpa);
        self.* = .{};
    }

    // Capture every Set-Cookie from a response. Same (name,domain,path) replaces; an expired
    // set (Max-Age<=0 / past Expires) deletes the match.
    pub fn set_from_response(self: *Jar, gpa: std.mem.Allocator, host: []const u8, path: []const u8, headers: []const model.ResponseRecord.Header, now_ms: i64) void {
        if (!self.enabled) return;
        self.lock();
        defer self.mu.unlock();
        for (headers) |h| {
            if (!eql_ci(h.key, "Set-Cookie")) continue;
            const c = parse_set_cookie(gpa, h.value, host, path, now_ms) orelse continue;
            self.upsert(gpa, c, now_ms);
        }
    }

    fn upsert(self: *Jar, gpa: std.mem.Allocator, c: Cookie, now_ms: i64) void {
        for (self.list.items, 0..) |old, i| {
            if (std.mem.eql(u8, old.name, c.name) and eql_ci(old.domain, c.domain) and std.mem.eql(u8, old.path, c.path)) {
                free_cookie(gpa, old);
                if (expired(c, now_ms)) {
                    _ = self.list.swapRemove(i);
                    free_cookie(gpa, c); // a deletion carries no useful value
                } else {
                    self.list.items[i] = c;
                }
                return;
            }
        }
        if (expired(c, now_ms)) {
            free_cookie(gpa, c); // deleting a cookie that was not stored
            return;
        }
        self.list.append(gpa, c) catch free_cookie(gpa, c);
    }

    // "k=v; k2=v2" for cookies matching this request, or null if none match.
    pub fn header_for(self: *Jar, a: std.mem.Allocator, host: []const u8, path: []const u8, secure: bool, now_ms: i64) ?[]const u8 {
        if (!self.enabled) return null;
        self.lock();
        defer self.mu.unlock();
        var out: std.ArrayList(u8) = .empty;
        for (self.list.items) |c| {
            if (expired(c, now_ms)) continue;
            if (c.secure and !secure) continue;
            if (!domain_match(host, c)) continue;
            if (!path_match(path, c.path)) continue;
            if (out.items.len > 0) out.appendSlice(a, "; ") catch return null;
            out.appendSlice(a, c.name) catch return null;
            out.append(a, '=') catch return null;
            out.appendSlice(a, c.value) catch return null;
        }
        return if (out.items.len == 0) null else (out.toOwnedSlice(a) catch null);
    }

    // A deep copy of the current cookies into `a` (frame arena), so the manager can render
    // them without holding the lock while the worker may mutate the jar.
    pub fn snapshot(self: *Jar, a: std.mem.Allocator) []Cookie {
        self.lock();
        defer self.mu.unlock();
        const out = a.alloc(Cookie, self.list.items.len) catch return &.{};
        for (self.list.items, 0..) |c, i| out[i] = .{
            .name = a.dupe(u8, c.name) catch "",
            .value = a.dupe(u8, c.value) catch "",
            .domain = a.dupe(u8, c.domain) catch "",
            .path = a.dupe(u8, c.path) catch "",
            .secure = c.secure,
            .host_only = c.host_only,
            .expires_ms = c.expires_ms,
        };
        return out;
    }

    pub fn remove(self: *Jar, gpa: std.mem.Allocator, name: []const u8, domain: []const u8, path: []const u8) void {
        self.lock();
        defer self.mu.unlock();
        for (self.list.items, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, name) and eql_ci(c.domain, domain) and std.mem.eql(u8, c.path, path)) {
                free_cookie(gpa, c);
                _ = self.list.swapRemove(i);
                return;
            }
        }
    }

    pub fn clear(self: *Jar, gpa: std.mem.Allocator) void {
        self.lock();
        defer self.mu.unlock();
        for (self.list.items) |c| free_cookie(gpa, c);
        self.list.clearRetainingCapacity();
    }

    pub fn count(self: *Jar) usize {
        self.lock();
        defer self.mu.unlock();
        return self.list.items.len;
    }
};

var g_jar: Jar = .{};

pub fn jar() *Jar {
    return &g_jar;
}

// Number of Set-Cookie headers in a response (for the Cookies tab badge).
pub fn count_in(headers: []const model.ResponseRecord.Header) usize {
    var n: usize = 0;
    for (headers) |h| {
        if (eql_ci(h.key, "Set-Cookie")) n += 1;
    }
    return n;
}

fn expired(c: Cookie, now_ms: i64) bool {
    return c.expires_ms != 0 and c.expires_ms <= now_ms;
}

fn domain_match(host: []const u8, c: Cookie) bool {
    if (eql_ci(host, c.domain)) return true;
    if (c.host_only) return false;
    // subdomain: host ends with ".domain"
    return host.len > c.domain.len + 1 and
        host[host.len - c.domain.len - 1] == '.' and
        eql_ci(host[host.len - c.domain.len ..], c.domain);
}

fn path_match(req_path: []const u8, cookie_path: []const u8) bool {
    const rp = if (req_path.len == 0) "/" else req_path;
    if (std.mem.eql(u8, rp, cookie_path)) return true;
    if (!std.mem.startsWith(u8, rp, cookie_path)) return false;
    return cookie_path[cookie_path.len - 1] == '/' or rp[cookie_path.len] == '/';
}

fn free_cookie(gpa: std.mem.Allocator, c: Cookie) void {
    gpa.free(c.name);
    gpa.free(c.value);
    gpa.free(c.domain);
    gpa.free(c.path);
}

fn lower(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const out = try a.alloc(u8, s.len);
    for (s, 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out;
}

fn eql_ci(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

const testing = std.testing;

test "parse: name/value + attributes + host-only default" {
    const c = parse_set_cookie(testing.allocator, "sid=abc123; Path=/api; Secure; HttpOnly", "example.com", "/login", 0).?;
    defer free_cookie(testing.allocator, c);
    try testing.expectEqualStrings("sid", c.name);
    try testing.expectEqualStrings("abc123", c.value);
    try testing.expectEqualStrings("/api", c.path);
    try testing.expectEqualStrings("example.com", c.domain);
    try testing.expect(c.secure and c.host_only and c.expires_ms == 0);
}

test "parse: Domain strips dot + lowercases, Max-Age sets expiry" {
    const c = parse_set_cookie(testing.allocator, "a=b; Domain=.Example.COM; Max-Age=60", "www.example.com", "/", 10_000).?;
    defer free_cookie(testing.allocator, c);
    try testing.expectEqualStrings("example.com", c.domain);
    try testing.expect(!c.host_only);
    try testing.expectEqual(@as(i64, 70_000), c.expires_ms);
}

test "parse: default path is the request directory" {
    const c = parse_set_cookie(testing.allocator, "a=b", "h", "/a/b/c", 0).?;
    defer free_cookie(testing.allocator, c);
    try testing.expectEqualStrings("/a/b", c.path);
}

test "parse: Expires date to epoch ms" {
    const c = parse_set_cookie(testing.allocator, "a=b; Expires=Wed, 21 Oct 2015 07:28:00 GMT", "h", "/", 0).?;
    defer free_cookie(testing.allocator, c);
    try testing.expectEqual(@as(i64, 1445412480000), c.expires_ms);
}

test "jar: capture, match by domain/path/secure, replay" {
    var j = Jar{};
    defer j.deinit(testing.allocator);
    const hdrs = [_]model.ResponseRecord.Header{
        .{ .key = "Set-Cookie", .value = "sid=xyz; Path=/" },
        .{ .key = "Set-Cookie", .value = "theme=dark; Path=/app" },
        .{ .key = "Content-Type", .value = "text/html" },
    };
    j.set_from_response(testing.allocator, "example.com", "/login", &hdrs, 0);
    // both cookies match /app on the same host
    const h1 = j.header_for(testing.allocator, "example.com", "/app/x", false, 0).?;
    defer testing.allocator.free(h1);
    try testing.expect(std.mem.indexOf(u8, h1, "sid=xyz") != null and std.mem.indexOf(u8, h1, "theme=dark") != null);
    // only sid matches /other (theme is scoped to /app)
    const h2 = j.header_for(testing.allocator, "example.com", "/other", false, 0).?;
    defer testing.allocator.free(h2);
    try testing.expect(std.mem.indexOf(u8, h2, "sid=xyz") != null and std.mem.indexOf(u8, h2, "theme") == null);
    // a different host matches nothing (host-only)
    try testing.expect(j.header_for(testing.allocator, "other.com", "/app", false, 0) == null);
}

test "jar: replace same key, delete via Max-Age=0" {
    var j = Jar{};
    defer j.deinit(testing.allocator);
    j.set_from_response(testing.allocator, "h", "/", &.{.{ .key = "Set-Cookie", .value = "s=one; Path=/" }}, 0);
    j.set_from_response(testing.allocator, "h", "/", &.{.{ .key = "Set-Cookie", .value = "s=two; Path=/" }}, 0);
    const h = j.header_for(testing.allocator, "h", "/", false, 0).?;
    defer testing.allocator.free(h);
    try testing.expectEqualStrings("s=two", h);
    j.set_from_response(testing.allocator, "h", "/", &.{.{ .key = "Set-Cookie", .value = "s=x; Path=/; Max-Age=0" }}, 0);
    try testing.expect(j.header_for(testing.allocator, "h", "/", false, 0) == null);
}

test "jar: secure cookie only on https" {
    var j = Jar{};
    defer j.deinit(testing.allocator);
    j.set_from_response(testing.allocator, "h", "/", &.{.{ .key = "Set-Cookie", .value = "s=1; Path=/; Secure" }}, 0);
    try testing.expect(j.header_for(testing.allocator, "h", "/", false, 0) == null); // http
    const h = j.header_for(testing.allocator, "h", "/", true, 0).?; // https
    defer testing.allocator.free(h);
    try testing.expectEqualStrings("s=1", h);
}
