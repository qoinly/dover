const std = @import("std");
const conn = @import("conn.zig");
const sock_ready = @import("sock_ready.zig");

// A small pool of idle keep-alive connections, keyed by (secure, host, port). A request
// takes a live connection instead of dialing (skipping DNS/TCP/TLS); after reading a full
// response on a keep-alive connection, it is returned here for the next request. Bounded:
// when full, an extra connection is closed rather than pooled.
//
// A server or proxy closes a keep-alive connection it finds idle (Caddy after 5 s, nginx after
// 75 s, some after 2), and a request sent on it fails with nothing to show for it: for a POST,
// which isn't sent twice, that is the user's request failing. So a connection is handed out
// only while it is younger than the client's own idle limit (IDLE_MAX_NS, or under the server's
// Keep-Alive timeout when it names one) and its socket has nothing to say: a closed one reads
// as readable (the FIN) or as an error (the RST).

const MAX = 8;

// The longest a connection waits in the pool, under the idle cut of the proxies in front of most
// APIs (5 s and up).
pub const IDLE_MAX_NS: i96 = 4 * std.time.ns_per_s;

const Slot = struct {
    session: *conn.Session,
    secure: bool,
    port: u16,
    host_len: u8,
    host_buf: [255]u8,
    // When it came back, and how long it may wait.
    idle_since: i96,
    max_idle: i96,

    fn host(s: *const Slot) []const u8 {
        return s.host_buf[0..s.host_len];
    }
    fn matches(s: *const Slot, secure: bool, h: []const u8, port: u16) bool {
        return s.secure == secure and s.port == port and std.mem.eql(u8, s.host(), h);
    }
};

var slots: [MAX]?Slot = @splat(null);
var mu: std.Io.Mutex = .init;

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

// Take a live idle connection for this host, or null. Ones past their idle limit, or that the
// server has closed, are closed here on the way. The caller owns the one returned until it either
// returns it via release() or closes it.
pub fn acquire(io: std.Io, gpa: std.mem.Allocator, secure: bool, host: []const u8, port: u16) ?*conn.Session {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    const t = now(io);
    for (&slots) |*opt| {
        const s = &(opt.* orelse continue);
        if (!s.matches(secure, host, port)) continue;
        const session = s.session;
        const fresh = t - s.idle_since < s.max_idle;
        opt.* = null;
        if (fresh and alive(session)) return session;
        session.close(gpa);
    }
    return null;
}

// Return a still-good connection for reuse. `keep_alive_s` is the timeout the server's
// Keep-Alive header named, if any: the connection waits a second less than it, so the client
// lets go first. If the pool is full, or the server keeps it under two seconds, close it instead.
pub fn release(io: std.Io, gpa: std.mem.Allocator, secure: bool, host: []const u8, port: u16, session: *conn.Session, keep_alive_s: ?u32) void {
    const max_idle = idle_limit(keep_alive_s) orelse return session.close(gpa);
    assert_limit(max_idle);
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    for (&slots) |*opt| {
        if (opt.* == null) {
            const n: u8 = @intCast(@min(host.len, 255));
            opt.* = .{ .session = session, .secure = secure, .port = port, .host_len = n, .host_buf = undefined, .idle_since = now(io), .max_idle = max_idle };
            @memcpy(opt.*.?.host_buf[0..n], host[0..n]);
            return;
        }
    }
    session.close(gpa); // pool full
}

fn assert_limit(max_idle: i96) void {
    std.debug.assert(max_idle > 0);
    std.debug.assert(max_idle <= IDLE_MAX_NS);
}

// How long a connection may wait in the pool; null when it isn't worth keeping.
pub fn idle_limit(keep_alive_s: ?u32) ?i96 {
    const s = keep_alive_s orelse return IDLE_MAX_NS;
    if (s < 2) return null;
    return @min(IDLE_MAX_NS, @as(i96, s - 1) * std.time.ns_per_s);
}

// Close every pooled connection (tests, and anything that must not leave sockets behind).
pub fn drain(io: std.Io, gpa: std.mem.Allocator) void {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    for (&slots) |*opt| {
        const s = opt.* orelse continue;
        s.session.close(gpa);
        opt.* = null;
    }
}

// Whether an idle connection is still open: its socket has nothing to read (an HTTP/1.1 server
// sends nothing unasked, so any byte is its close, a TLS close_notify, or garbage) and no error.
// Bytes already buffered on our side mean the same.
fn alive(s: *conn.Session) bool {
    if (s.stream_reader.interface.bufferedLen() > 0) return false;
    // Readable, closed or reset, checked without waiting. A failed check counts as closed.
    return !(sock_ready.readable(s.fd(), 0) orelse true);
}

test "the idle limit stays under the server's Keep-Alive timeout and the client's own" {
    try std.testing.expectEqual(@as(?i96, IDLE_MAX_NS), idle_limit(null));
    try std.testing.expectEqual(@as(?i96, IDLE_MAX_NS), idle_limit(75));
    try std.testing.expectEqual(@as(?i96, 2 * std.time.ns_per_s), idle_limit(3));
    try std.testing.expectEqual(@as(?i96, std.time.ns_per_s), idle_limit(2));
    try std.testing.expectEqual(@as(?i96, null), idle_limit(1));
    try std.testing.expectEqual(@as(?i96, null), idle_limit(0));
}
