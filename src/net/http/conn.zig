const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;
const tls = std.crypto.tls;
const tls_mtls = @import("tls_client.zig"); // forked TLS client with client-certificate support

pub const ClientAuth = tls_mtls.ClientAuth;

// iOS trusts a server through the system's own evaluation (it has no root store to read),
// which only the forked client can call out to; elsewhere the cached root bundle verifies.
const platform_trust: ?*const fn ([]const []const u8, []const u8) bool =
    if (builtin.os.tag == .ios) @import("../../platform/ios/trust.zig").verify else null;

comptime {
    // The verifier's fixed chain array must hold whatever the client hands it.
    if (builtin.os.tag == .ios) std.debug.assert(@import("../../platform/ios/trust.zig").MAX_CHAIN >= tls_mtls.max_platform_chain);
}

// A connection to one host, assembled by hand from the std building blocks so each
// phase (DNS, TCP, TLS) can be timed on its own. std.http.Client bundles all three
// inside connect() and keeps its TLS type private, so it can't hand back a stamped
// connection; we borrow the same crypto/DNS/TCP primitives and drive them ourselves.
//
// reader()/writer() route through the TLS client on https and straight to the socket
// on plain http. The Session is heap-allocated so those interfaces keep stable
// addresses: the TLS client stores pointers to the socket reader/writer, and its own
// plaintext reader/writer resolve back via @fieldParentPtr.

const TLS_BUF = tls.Client.min_buffer_len; // one max-size ciphertext record
const READ_EXTRA: usize = 16 << 10; // head/body slack on top of one record
const PLAIN_WRITE: usize = 4 << 10;

fn now_ns(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds; // monotonic, for durations
}

pub const Timings = struct {
    dns_ns: u64 = 0,
    tcp_ns: u64 = 0,
    tls_ns: u64 = 0,
};

// The TLS client on a secure session: std's for the common path, the fork when a client
// certificate is configured (mutual-TLS). Both expose plaintext reader/writer fields.
const Tls = union(enum) {
    std: tls.Client,
    mtls: tls_mtls,
};

pub const Session = struct {
    io: std.Io,
    stream: net.Stream,
    stream_reader: net.Stream.Reader,
    stream_writer: net.Stream.Writer,
    secure: bool,
    tls: Tls, // valid only when secure

    enc_in: [TLS_BUF]u8, // ciphertext read from the socket, or the plain read buffer
    enc_out: [TLS_BUF]u8, // ciphertext for the socket, or the plain write buffer
    plain_in: [TLS_BUF + READ_EXTRA]u8, // TLS decrypted read buffer
    plain_out: [PLAIN_WRITE]u8, // TLS plaintext write buffer

    pub fn writer(s: *Session) *std.Io.Writer {
        if (!s.secure) return &s.stream_writer.interface;
        return switch (s.tls) {
            .std => &s.tls.std.writer,
            .mtls => &s.tls.mtls.writer,
        };
    }
    pub fn reader(s: *Session) *std.Io.Reader {
        if (!s.secure) return &s.stream_reader.interface;
        return switch (s.tls) {
            .std => &s.tls.std.reader,
            .mtls => &s.tls.mtls.reader,
        };
    }
    // Push everything buffered out to the socket. TLS staging (encrypt) then the socket.
    pub fn flush(s: *Session) !void {
        if (s.secure) try s.writer().flush();
        try s.stream_writer.interface.flush();
    }
    pub fn close(s: *Session, gpa: std.mem.Allocator) void {
        s.stream.close(s.io);
        gpa.destroy(s);
    }
    pub fn fd(s: *Session) std.posix.fd_t {
        return s.stream.socket.handle;
    }
};

// A cancellation handle shared between the UI thread and the worker running a request. The
// worker arms it with the live socket while it blocks on I/O; the UI calls request() to abort.
// Shutting the socket down (rather than closing it) unblocks the worker's read at once and
// leaves the fd for the worker to close, so there is no cross-thread close race. The mutex
// makes request() atomic against arm/disarm, so a shutdown never lands on a reused fd (the
// worker always disarms before it closes).
pub const Cancel = struct {
    mu: std.atomic.Mutex = .unlocked,
    flag: bool = false,
    expired: bool = false, // the request's deadline passed (a timeout, not the user's cancel)
    // A socket was armed since the deadline started: the request got a connection, so a timeout
    // after it is a slow server, not an address the network drops.
    connected: bool = false,
    socket: ?std.posix.fd_t = null,

    // Tiny spinlock: the critical sections are a field write plus at most one shutdown()
    // syscall, and contention only occurs the instant a cancel races the worker's disarm.
    fn lock(self: *Cancel) void {
        while (!self.mu.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn reset(self: *Cancel) void {
        self.lock();
        defer self.mu.unlock();
        self.flag = false;
        self.expired = false;
        self.connected = false;
        self.socket = null;
    }
    pub fn request(self: *Cancel) void {
        self.lock();
        defer self.mu.unlock();
        self.flag = true;
        if (self.socket) |s| abort_socket(s);
    }
    pub fn canceled(self: *Cancel) bool {
        self.lock();
        defer self.mu.unlock();
        return self.flag;
    }
    // The deadline watchdog: unblock the read the same way a cancel does, but leave a mark so
    // the failure reads as a timeout rather than a user's Stop.
    pub fn expire(self: *Cancel) void {
        self.lock();
        defer self.mu.unlock();
        self.expired = true;
        if (self.socket) |s| abort_socket(s);
    }
    pub fn timed_out(self: *Cancel) bool {
        self.lock();
        defer self.mu.unlock();
        return self.expired;
    }
    // A new request starts its own budget: one Cancel serves a whole collection run, and a
    // deadline that fired on an earlier item (or just after it finished) must not end this one.
    // The user's Stop (`flag`) is left alone; it stops the whole run.
    pub fn new_deadline(self: *Cancel) void {
        self.lock();
        defer self.mu.unlock();
        std.debug.assert(self.socket == null); // no request of this Cancel is in flight
        self.expired = false;
        self.connected = false;
    }
    pub fn was_connected(self: *Cancel) bool {
        self.lock();
        defer self.mu.unlock();
        return self.connected;
    }
    // disarm, also telling whether the deadline had passed first: a read the abort cut short
    // returns what it had, and the caller must not take that partial body for the response.
    pub fn disarm_late(self: *Cancel) bool {
        self.lock();
        defer self.mu.unlock();
        std.debug.assert(self.socket != null);
        self.socket = null;
        return self.expired;
    }
    // A socket armed after the deadline passed or a Stop (during DNS or connect, before any
    // socket was armed) is aborted at once, so the handshake or read that follows ends.
    pub fn arm(self: *Cancel, s: std.posix.fd_t) void {
        self.lock();
        defer self.mu.unlock();
        self.socket = s;
        self.connected = true;
        if (self.expired or self.flag) abort_socket(s);
    }
    pub fn disarm(self: *Cancel) void {
        self.lock();
        defer self.mu.unlock();
        self.socket = null;
    }
};

// Shut the socket down so a blocking read returns at once. posix (Linux/macOS) via libc
// shutdown. On Windows the std socket is a bare \Device\Afd handle ws2_32 has no bookkeeping
// for (its shutdown() fails WSAENOTSOCK), and a graceful AFD partial-disconnect leaves an
// already-pending receive blocked; only the abortive form completes it. The connection is
// being abandoned anyway, so abort it outright (the worker's read fails and it unwinds).
fn abort_socket(s: std.posix.fd_t) void {
    if (builtin.os.tag == .windows) {
        const windows = std.os.windows;
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        const info = windows.AFD.PARTIAL_DISCONNECT_INFO{
            .DisconnectMode = .{ .SEND = true, .RECEIVE = true, .ABORTIVE = true },
            .Timeout = -1,
        };
        _ = windows.ntdll.NtDeviceIoControlFile(
            s,
            null,
            null,
            null,
            &iosb,
            windows.IOCTL.AFD.PARTIAL_DISCONNECT,
            &info,
            @sizeOf(windows.AFD.PARTIAL_DISCONNECT_INFO),
            null,
            0,
        );
    } else if (builtin.os.tag == .linux and !builtin.link_libc) {
        // The CLI on Linux links no libc: the syscall itself.
        _ = std.os.linux.shutdown(s, std.os.linux.SHUT.RDWR);
    } else {
        _ = std.c.shutdown(s, std.posix.SHUT.RDWR);
    }
}

// Nagle off for a Windows socket: it is a bare \Device\Afd handle (posix setsockopt is a
// compile error there, ws2_32 does not know the handle), so the option goes through the
// AFD sockopt ioctl, the same route std uses for its own socket options.
fn afd_set_nodelay(s: std.posix.fd_t) void {
    const windows = std.os.windows;
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    const one: c_int = 1;
    const info = windows.AFD.SOCKOPT_INFO{
        .mode = .set,
        .level = 6, // IPPROTO_TCP
        .optname = 1, // TCP_NODELAY
        .optval = &one,
        .optlen = @sizeOf(c_int),
    };
    _ = windows.ntdll.NtDeviceIoControlFile(
        s,
        null,
        null,
        null,
        &iosb,
        windows.IOCTL.AFD.SOCKOPT,
        &info,
        @sizeOf(windows.AFD.SOCKOPT_INFO),
        null,
        0,
    );
}

// Root certificate store for verifying the server on https. Borrowed only during the
// handshake; the caller owns it (and its lock) so it can be cached across requests.
pub const Ca = struct {
    bundle: *std.crypto.Certificate.Bundle,
    lock: *std.Io.RwLock,
};

pub const DialOpts = struct {
    verify: bool = true, // reject invalid certs; false skips TLS verification (self-signed)
    // A Stop or the request's deadline ends the wait for DNS and connect (they finish on a
    // thread of their own) and, armed right after connect, a hung TLS handshake.
    cancel: ?*Cancel = null,
    client_auth: ?tls_mtls.ClientAuth = null, // set: answers the server's CertificateRequest (mutual-TLS)
    alpn: []const []const u8 = &.{}, // ALPN protocols to advertise (e.g. "h2" for gRPC over TLS); non-empty forces the fork
};

// Android has no /etc/resolv.conf, so std.Io's DNS resolver fails (NameServerFailure).
// Resolve through bionic getaddrinfo, which queries Android's system DNS (netd). Comptime
// gated so the extern is only pulled on an Android build.
const android_dns = if (builtin.abi == .android) struct {
    const AddrInfo = extern struct { // bionic/BSD order: canonname before addr
        flags: c_int,
        family: c_int,
        socktype: c_int,
        protocol: c_int,
        addrlen: u32,
        canonname: ?[*:0]u8,
        addr: ?*anyopaque,
        next: ?*AddrInfo,
    };
    extern fn getaddrinfo(node: [*:0]const u8, service: ?[*:0]const u8, hints: ?*const AddrInfo, res: *?*AddrInfo) c_int;
    extern fn freeaddrinfo(res: ?*AddrInfo) void;

    // Every address the system gives, in its order, so the connect race can move past one a
    // network drops (a CDN host has several, and some networks block one of them).
    fn resolve(host: []const u8, port: u16, out: []net.IpAddress) !usize {
        var hostz: [256]u8 = undefined;
        if (host.len >= hostz.len) return error.UnknownHostName;
        @memcpy(hostz[0..host.len], host);
        hostz[host.len] = 0;
        var hints: AddrInfo = std.mem.zeroes(AddrInfo);
        hints.family = 0; // AF_UNSPEC
        hints.socktype = 1; // SOCK_STREAM
        var res: ?*AddrInfo = null;
        if (getaddrinfo(@ptrCast(&hostz), null, &hints, &res) != 0) return error.NameServerFailure;
        defer freeaddrinfo(res);
        var n: usize = 0;
        var it = res;
        while (it) |ai| : (it = ai.next) {
            const sa = ai.addr orelse continue;
            const ip = sockaddr_ip(ai.family, @ptrCast(sa), ai.addrlen, port) orelse continue;
            n = add_unique(out, n, ip);
        }
        if (n == 0) return error.UnknownHostName;
        return n;
    }
} else struct {};

// The address in a bionic sockaddr of `family` and `len` bytes, or null for any other family or a
// sockaddr too short to hold the address.
fn sockaddr_ip(family: c_int, p: [*]const u8, len: usize, port: u16) ?net.IpAddress {
    // sockaddr_in: family(2) port(2) addr(4); sockaddr_in6: family(2) port(2) flow(4) addr(16).
    if (family == 2 and len >= 8) return .{ .ip4 = .{ .bytes = p[4..8].*, .port = port } };
    if (family == 10 and len >= 24) return .{ .ip6 = .{ .port = port, .bytes = p[8..24].* } };
    return null;
}

// Appends `ip` to out[0..n] unless it is there already or out is full; the new length.
fn add_unique(out: []net.IpAddress, n: usize, ip: net.IpAddress) usize {
    std.debug.assert(n <= out.len);
    if (n == out.len) return n;
    for (out[0..n]) |have| if (have.eql(&ip)) return n;
    out[n] = ip;
    return n + 1;
}

// What a name lookup and a connect give: the stream and how long each phase took.
const Reached = struct { stream: net.Stream, dns_ns: u64, tcp_ns: u64 };
const ReachFn = *const fn (io: std.Io, host: []const u8, port: u16) anyerror!Reached;

// DNS then TCP, blocking until the system gives up (a connect to a host that never answers
// takes about 75 s on macOS, 20 s on Windows, two minutes on Linux).
fn reach(io: std.Io, host: []const u8, port: u16) anyerror!Reached {
    const t_dns = now_ns(io);
    var addrs: [ADDR_MAX]net.IpAddress = undefined;
    var n: u32 = 0;
    if (builtin.abi == .android) {
        if (android_dns.resolve(host, port, &addrs)) |got| {
            n = @intCast(got);
        } else |_| {}
    } else {
        const hn = try net.HostName.init(host);
        var lr_buf: [32]net.HostName.LookupResult = undefined;
        var q: std.Io.Queue(net.HostName.LookupResult) = .init(&lr_buf);
        try hn.lookup(io, &q, .{ .port = port });
        while (q.getOneUncancelable(io)) |res| {
            switch (res) {
                .address => |addr| if (n < ADDR_MAX) {
                    addrs[n] = addr;
                    n += 1;
                },
                .canonical_name => {},
            }
        } else |err| switch (err) {
            error.Closed => {},
        }
    }
    const dns_ns: u64 = @intCast(now_ns(io) - t_dns);
    if (n == 0) return error.UnknownHostName;

    const t_tcp = now_ns(io);
    // The attempts a race leaves behind outlive this call, so they never run on the caller's io.
    const stream = try race(reach_io(), addrs[0..n], connect_ip);
    return .{ .stream = stream, .dns_ns = dns_ns, .tcp_ns = @intCast(now_ns(io) - t_tcp) };
}

const ADDR_MAX = 8;
// How long an address that hasn't answered has the line to itself before the next one starts
// (RFC 8305's Connection Attempt Delay).
const STAGGER_NS: i96 = 250 * std.time.ns_per_ms;

// Attempts still dialing across every race. A won race leaves its slower attempts running
// until the system gives up on them, which takes minutes.
const ATTEMPTS_MAX: u32 = 32;
var g_attempts: std.atomic.Value(u32) = .init(0);
// A blocking connect needs little, but glibc carves the process's static TLS (about 256 KiB in
// the app, more in the test binary) out of each new thread's stack and refuses a smaller one
// with EINVAL, which std asserts unreachable: the same floor as http.zig's WATCH_STACK.
const ATTEMPT_STACK = 1024 * 1024;

// Addresses that were still dialing when another one won, tried last until SLOW_NS passes, so
// a dropped address costs one attempt every few minutes rather than one per connection.
const SLOW_MAX = 16;
const SLOW_NS: i96 = 5 * 60 * std.time.ns_per_s;
const Slow = struct { addr: net.IpAddress, until: i96 };
var g_slow: [SLOW_MAX]Slow = undefined;
var g_slow_len: usize = 0;
var g_slow_lock: std.atomic.Value(u32) = .init(0);

fn slow_lock() void {
    while (g_slow_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn slow_unlock() void {
    g_slow_lock.store(0, .release);
}

fn mark_slow(addr: net.IpAddress, now: i96) void {
    slow_lock();
    defer slow_unlock();
    std.debug.assert(g_slow_len <= SLOW_MAX);
    const live = g_slow[0..g_slow_len];
    var slot: usize = for (live, 0..) |s, i| {
        if (std.meta.eql(s.addr, addr)) break i;
    } else for (live, 0..) |s, i| {
        if (s.until <= now) break i;
    } else g_slow_len;
    if (slot == SLOW_MAX) { // full of live entries: the one closest to its end goes
        slot = 0;
        for (g_slow[1..], 1..) |s, i| if (s.until < g_slow[slot].until) {
            slot = i;
        };
    }
    g_slow[slot] = .{ .addr = addr, .until = now + SLOW_NS };
    if (slot == g_slow_len) g_slow_len += 1;
}

fn is_slow(addr: net.IpAddress, now: i96) bool {
    for (g_slow[0..g_slow_len]) |s| if (s.until > now and std.meta.eql(s.addr, addr)) return true;
    return false;
}

// Moves the slow addresses behind the rest, each group keeping its order.
fn slow_last(addrs: []net.IpAddress, now: i96) void {
    std.debug.assert(addrs.len <= ADDR_MAX);
    var slow_buf: [ADDR_MAX]net.IpAddress = undefined;
    var fast: usize = 0;
    var slow: usize = 0;
    slow_lock();
    for (addrs) |a| {
        if (is_slow(a, now)) {
            slow_buf[slow] = a;
            slow += 1;
        } else {
            addrs[fast] = a;
            fast += 1;
        }
    }
    slow_unlock();
    @memcpy(addrs[fast..], slow_buf[0..slow]);
}

const ConnectFn = *const fn (io: std.Io, address: net.IpAddress) anyerror!net.Stream;

fn connect_ip(io: std.Io, address: net.IpAddress) anyerror!net.Stream {
    if (builtin.os.tag == .windows) return address.connect(io, .{ .mode = .stream });
    return connect_posix(address);
}

// std's connect takes a connect the network aborted (CONNABORTED: airplane mode switched on
// mid-connect) or one the system won't let the app make (PERM: Android without network access)
// for a programmer bug, a panic in a debug build. Both are a network the app can't use, so the
// connect is made here and every errno it can give is an error of its own.
fn connect_posix(address: net.IpAddress) anyerror!net.Stream {
    const posix = std.posix;
    const Sa = extern union { any: posix.sockaddr, in: posix.sockaddr.in, in6: posix.sockaddr.in6 };
    var sa: Sa = undefined;
    const len: posix.socklen_t = switch (address) {
        .ip4 => |a| blk: {
            sa.in = .{ .port = std.mem.nativeToBig(u16, a.port), .addr = @bitCast(a.bytes) };
            break :blk @sizeOf(posix.sockaddr.in);
        },
        .ip6 => |a| blk: {
            sa.in6 = .{
                .port = std.mem.nativeToBig(u16, a.port),
                .flowinfo = a.flow,
                .addr = a.bytes,
                .scope_id = a.interface.index,
            };
            break :blk @sizeOf(posix.sockaddr.in6);
        },
    };
    const family: u32 = if (address == .ip4) posix.AF.INET else posix.AF.INET6;
    const darwin = comptime builtin.os.tag.isDarwin();
    const cloexec: u32 = if (darwin) 0 else posix.SOCK.CLOEXEC;
    const rc = posix.system.socket(family, posix.SOCK.STREAM | cloexec, posix.IPPROTO.TCP);
    if (posix.errno(rc) != .SUCCESS) return error.SystemResources;
    const fd: posix.fd_t = @intCast(rc);
    errdefer std.Io.Threaded.closeFd(fd);
    if (darwin) _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
    var interrupted = false;
    while (true) {
        const e = posix.errno(posix.system.connect(fd, &sa.any, len));
        switch (e) {
            .INTR => {
                interrupted = true;
                continue;
            },
            // Called again after a signal, the connect the first call began goes on: it is
            // made already, or still on its way.
            .ISCONN => if (interrupted) break,
            .ALREADY, .INPROGRESS => if (interrupted) {
                try wait_connected(fd);
                break;
            },
            else => {},
        }
        if (connect_error(e)) |err| return err;
        break;
    }
    return .{ .socket = .{ .handle = fd, .address = address } };
}

// Waits for a connect already on its way, then gives its outcome as connect would have.
fn wait_connected(fd: std.posix.fd_t) ConnectError!void {
    const posix = std.posix;
    var pfd = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    while (true) {
        const e = posix.errno(posix.system.poll(&pfd, 1, -1));
        if (e == .INTR) continue;
        if (e != .SUCCESS) return error.Unexpected;
        break;
    }
    var so_error: i32 = 0;
    var n: posix.socklen_t = @sizeOf(i32);
    const out: [*]u8 = @ptrCast(&so_error);
    const opt = posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, out, &n);
    if (posix.errno(opt) != .SUCCESS) return error.Unexpected;
    if (connect_error(@fromBackingInt(@intCast(so_error)))) |err| return err;
}

const ConnectError = error{
    ConnectionRefused,
    ConnectionResetByPeer,
    ConnectionAborted,
    ConnectionTimedOut,
    HostUnreachable,
    NetworkUnreachable,
    NetworkDown,
    PermissionDenied,
    AccessDenied,
    AddressUnavailable,
    AddressFamilyUnsupported,
    Unexpected,
};

// The error a connect's errno stands for; null when it connected.
fn connect_error(e: std.posix.E) ?ConnectError {
    return switch (e) {
        .SUCCESS => null,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .CONNABORTED => error.ConnectionAborted,
        .TIMEDOUT => error.ConnectionTimedOut,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .NETDOWN => error.NetworkDown,
        .PERM => error.PermissionDenied,
        .ACCES => error.AccessDenied,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        else => error.Unexpected,
    };
}

test "every errno a connect gives is an error, none a panic" {
    const t = std.testing;
    try t.expectEqual(@as(?ConnectError, null), connect_error(.SUCCESS));
    try t.expectEqual(@as(?ConnectError, error.ConnectionAborted), connect_error(.CONNABORTED));
    try t.expectEqual(@as(?ConnectError, error.PermissionDenied), connect_error(.PERM));
    try t.expectEqual(@as(?ConnectError, error.NetworkUnreachable), connect_error(.NETUNREACH));
    try t.expectEqual(@as(?ConnectError, error.HostUnreachable), connect_error(.HOSTUNREACH));
    try t.expectEqual(@as(?ConnectError, error.ConnectionTimedOut), connect_error(.TIMEDOUT));
    try t.expectEqual(@as(?ConnectError, error.ConnectionRefused), connect_error(.CONNREFUSED));
    try t.expectEqual(@as(?ConnectError, error.Unexpected), connect_error(.BADF));
    try t.expectEqual(@as(?ConnectError, error.Unexpected), connect_error(.NOTSOCK));
}

test "the own connect reaches a listening port and is refused by a closed one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    const any = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try any.listen(io, .{});
    const port = server.socket.address.getPort();
    const to = try net.IpAddress.parseIp4("127.0.0.1", port);
    const s = try connect_posix(to);
    s.close(io);
    server.deinit(io);
    try std.testing.expectError(error.ConnectionRefused, connect_posix(to));
}

// The connects of one race. Each attempt runs on a thread of its own; the race and every
// attempt hold a reference, and the last one out frees it, so an attempt still blocked on an
// address that never answers outlives the race without holding it up.
const Race = struct {
    io: std.Io,
    connect: ConnectFn,
    addrs: [ADDR_MAX]net.IpAddress,
    streams: [ADDR_MAX]net.Stream = undefined, // the winner's slot is written before `winner`
    errs: [ADDR_MAX]anyerror = undefined, // each written before `failed` counts it
    done: [ADDR_MAX]std.atomic.Value(bool) = @splat(.init(false)),
    winner: std.atomic.Value(u32) = .init(0), // 1 + the winning index; 0 while none has won
    failed: std.atomic.Value(u32) = .init(0),
    events: std.atomic.Value(u32) = .init(0), // the futex word: bumped on every outcome
    refs: std.atomic.Value(u32) = .init(1),

    fn attempt(r: *Race, i: u32) void {
        std.debug.assert(i < ADDR_MAX);
        if (r.connect(r.io, r.addrs[i])) |s| {
            r.streams[i] = s;
            // A connect that lands after another won is closed: nobody wants it.
            if (r.winner.cmpxchgStrong(0, i + 1, .acq_rel, .acquire) != null) s.close(r.io);
        } else |err| {
            r.errs[i] = err;
            _ = r.failed.fetchAdd(1, .acq_rel);
        }
        r.done[i].store(true, .release);
        _ = g_attempts.fetchSub(1, .acq_rel);
        _ = r.events.fetchAdd(1, .release);
        r.io.futexWake(u32, &r.events.raw, 1);
        r.release();
    }

    fn release(r: *Race) void {
        if (r.refs.fetchSub(1, .acq_rel) == 1) std.heap.smp_allocator.destroy(r);
    }
};

// Connects to the first of `addrs` that answers, trying them in order: the next one starts
// when every one before it has failed or after STAGGER_NS, so an address the network drops
// (one of a CDN's, or an IPv6 one without a route) costs a quarter second, not the request.
// An address that was still dialing when another won is tried last for a while, and at
// ATTEMPTS_MAX the next address waits for the one before it to fail, so a dropped address
// can't pile up threads and sockets. All failing gives the error of the first one tried.
fn race(io: std.Io, addrs: []const net.IpAddress, connect: ConnectFn) anyerror!net.Stream {
    std.debug.assert(addrs.len > 0 and addrs.len <= ADDR_MAX);
    if (addrs.len == 1) return connect(io, addrs[0]);
    const n: u32 = @intCast(addrs.len);
    const r = std.heap.smp_allocator.create(Race) catch return connect(io, addrs[0]);
    r.* = .{ .io = io, .connect = connect, .addrs = undefined };
    @memcpy(r.addrs[0..n], addrs);
    defer r.release();
    slow_last(r.addrs[0..n], now_ns(io));

    var started: u32 = 0;
    var last: i96 = 0;
    while (true) {
        const seen = r.events.load(.acquire);
        const won = r.winner.load(.acquire);
        if (won != 0) {
            const t = now_ns(io);
            for (0..started) |i| if (i != won - 1 and !r.done[i].load(.acquire)) mark_slow(r.addrs[i], t);
            return r.streams[won - 1];
        }
        const failed = r.failed.load(.acquire);
        if (failed == n) return r.errs[0];
        const now = now_ns(io);
        const idle = failed == started;
        const side_ok = now - last >= STAGGER_NS and g_attempts.load(.acquire) < ATTEMPTS_MAX;
        if (started < n and (idle or side_ok)) {
            _ = r.refs.fetchAdd(1, .acq_rel);
            _ = g_attempts.fetchAdd(1, .acq_rel);
            if (std.Thread.spawn(.{ .stack_size = ATTEMPT_STACK }, Race.attempt, .{ r, started })) |th| {
                th.detach();
            } else |_| {
                r.attempt(started); // no thread: this one blocks, as a single connect would
            }
            started += 1;
            last = now;
            continue;
        }
        // At the cap, only this race's next outcome or another race's attempt ending lets the
        // next one start; the latter wakes nobody, so it is polled.
        const wait_ns: i96 = if (started < n and now - last < STAGGER_NS) STAGGER_NS - (now - last) else 100 * std.time.ns_per_ms;
        const slice: std.Io.Timeout = .{ .duration = .{
            .raw = .fromNanoseconds(@max(wait_ns, 1)),
            .clock = .awake,
        } };
        io.futexWaitTimeout(u32, &r.events.raw, seen, slice) catch {};
    }
}

// A lookup and connect on a thread of their own, so a Stop or the request's deadline ends
// the caller's wait at once. A reach the caller left runs on to the system's own timeout,
// then closes what it got and frees itself. Only so many may be left running at a time:
// past that, the reach blocks the caller, so threads stay bounded.
const REACH_PENDING: u32 = 0;
const REACH_DONE: u32 = 1;
const REACH_LEFT: u32 = 2;
const REACH_LEFT_MAX: u32 = 16;
const REACH_POLL_MS: i96 = 25; // how soon a Stop or a deadline is noticed
const HOST_MAX = 255; // the longest name DNS has

var g_reach_left: std.atomic.Value(u32) = .init(0);

// The Io a reach runs on. A reach that was left outlives its caller, and a name lookup reads
// the Io it runs on throughout, so it cannot be the caller's (a caller may tear its own down
// the moment it leaves). This one is made once and lives as long as the process; the stream
// it hands over is the system's, usable from any Io.
var g_reach_io: std.Io.Threaded = undefined;
var g_reach_io_state: std.atomic.Value(u32) = .init(0); // 0 not made, 1 being made, 2 ready

fn reach_io() std.Io {
    while (true) {
        switch (g_reach_io_state.load(.acquire)) {
            2 => return g_reach_io.io(),
            0 => if (g_reach_io_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
                g_reach_io = .init(std.heap.smp_allocator, .{});
                g_reach_io_state.store(2, .release);
            },
            else => std.atomic.spinLoopHint(), // another thread is making it
        }
    }
}

const Reach = struct {
    state: std.atomic.Value(u32) = .init(REACH_PENDING),
    gpa: std.mem.Allocator,
    io: std.Io, // reach_io(): never the caller's
    run: ReachFn,
    host_buf: [HOST_MAX]u8 = undefined,
    host_len: usize,
    port: u16,
    result: anyerror!Reached = error.Unexpected,

    fn work(r: *Reach) void {
        std.debug.assert(r.host_len <= r.host_buf.len);
        r.result = r.run(r.io, r.host_buf[0..r.host_len], r.port);
        if (r.state.cmpxchgStrong(REACH_PENDING, REACH_DONE, .acq_rel, .acquire) == null) {
            r.io.futexWake(u32, &r.state.raw, 1);
            return; // the caller takes the result and frees this
        }
        // The caller left: nobody wants the connection.
        std.debug.assert(r.state.load(.acquire) == REACH_LEFT);
        if (r.result) |got| got.stream.close(r.io) else |_| {}
        const gpa = r.gpa;
        gpa.destroy(r);
        const before = g_reach_left.fetchSub(1, .acq_rel);
        std.debug.assert(before > 0);
    }
};

fn reach_leavable(
    gpa: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    port: u16,
    cancel: *Cancel,
    run: ReachFn,
) anyerror!Reached {
    if (host.len > HOST_MAX) return error.UnknownHostName;
    if (g_reach_left.load(.acquire) >= REACH_LEFT_MAX) return run(io, host, port);
    const r = gpa.create(Reach) catch return run(io, host, port);
    r.* = .{ .gpa = gpa, .io = reach_io(), .run = run, .host_len = host.len, .port = port };
    @memcpy(r.host_buf[0..host.len], host);
    const th = std.Thread.spawn(.{}, Reach.work, .{r}) catch {
        gpa.destroy(r);
        return run(io, host, port);
    };
    while (r.state.load(.acquire) == REACH_PENDING) {
        const stop = cancel.canceled();
        const late = cancel.timed_out();
        if (stop or late) {
            // Counted before the state says so: the thread gives its count back only after
            // it has seen the state.
            _ = g_reach_left.fetchAdd(1, .acq_rel);
            if (r.state.cmpxchgStrong(REACH_PENDING, REACH_LEFT, .acq_rel, .acquire) == null) {
                th.detach();
                return if (late) error.ConnectionTimedOut else error.Canceled;
            }
            _ = g_reach_left.fetchSub(1, .acq_rel); // it finished first: take the result
            break;
        }
        const slice: std.Io.Timeout = .{ .duration = .{
            .raw = .fromNanoseconds(REACH_POLL_MS * std.time.ns_per_ms),
            .clock = .awake,
        } };
        io.futexWaitTimeout(u32, &r.state.raw, REACH_PENDING, slice) catch {};
    }
    std.debug.assert(r.state.load(.acquire) == REACH_DONE);
    th.join();
    const result = r.result;
    gpa.destroy(r);
    return result;
}

// DNS, TCP, then TLS on https. Stamps each phase into `t`. On https with `opts.verify`, `ca`
// verifies the server certificate during the handshake and must be non-null.
pub fn dial(
    gpa: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    port: u16,
    secure: bool,
    ca: ?Ca,
    opts: DialOpts,
    t: *Timings,
) !*Session {
    // With a cancel to answer to, the name lookup and the connect run where the caller can
    // leave them: neither can be timed out or aborted from here.
    const got = if (opts.cancel) |c|
        try reach_leavable(gpa, io, host, port, c, reach)
    else
        try reach(io, host, port);
    t.dns_ns = got.dns_ns;
    t.tcp_ns = got.tcp_ns;
    const stream = got.stream;
    errdefer stream.close(io);

    // Disable Nagle: HTTP is request/response with small writes, and Nagle interacting with
    // the peer's delayed-ACK adds tens of ms of stall. Every HTTP client sets this.
    const fd = stream.socket.handle;
    if (builtin.os.tag == .windows) {
        afd_set_nodelay(fd);
    } else {
        const one: c_int = 1;
        _ = std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
    }
    // No SO_RCVTIMEO: std's socket read treats the EAGAIN it causes as a programmer bug (a
    // panic in a debug build), and Windows' AFD ignores it. The request's deadline watchdog
    // (http.run) aborts the socket through `cancel` instead, on every platform.
    if (opts.cancel) |c| c.arm(fd);
    errdefer if (opts.cancel) |c| c.disarm();

    const s = try gpa.create(Session);
    errdefer gpa.destroy(s);
    s.io = io;
    s.stream = stream;
    s.secure = secure;

    if (!secure) {
        s.stream_reader = stream.reader(io, &s.plain_in);
        s.stream_writer = stream.writer(io, &s.plain_out);
        return s;
    }

    s.stream_reader = stream.reader(io, &s.enc_in);
    s.stream_writer = stream.writer(io, &s.enc_out);
    var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    const t_tls = now_ns(io);
    // The forked client is used for mutual-TLS (client cert) and for ALPN (gRPC's "h2" over TLS),
    // since std's TLS client supports neither. Plain https with no cert / no ALPN stays on std.
    if (opts.client_auth != null or opts.alpn.len > 0 or platform_trust != null) {
        s.tls = .{ .mtls = tls_mtls.init(&s.stream_reader.interface, &s.stream_writer.interface, .{
            .host = if (opts.verify) .{ .explicit = host } else .no_verification,
            .ca = if (!opts.verify) .no_verification else if (platform_trust) |v| .{ .platform = v } else .{ .bundle = .{ .gpa = gpa, .io = io, .lock = ca.?.lock, .bundle = ca.?.bundle } },
            .read_buffer = &s.plain_in,
            .write_buffer = &s.plain_out,
            .entropy = &entropy,
            .realtime_now = std.Io.Timestamp.now(io, .real),
            .allow_truncation_attacks = true,
            .client_auth = opts.client_auth,
            .alpn = opts.alpn,
        }) catch |err| switch (err) {
            error.WriteFailed => return s.stream_writer.err.?,
            error.ReadFailed => return s.stream_reader.err.?,
            else => |e| return e,
        } };
    } else {
        s.tls = .{
            .std = tls.Client.init(&s.stream_reader.interface, &s.stream_writer.interface, .{
                .host = if (opts.verify) .{ .explicit = host } else .no_verification,
                .ca = if (opts.verify) .{ .bundle = .{ .gpa = gpa, .io = io, .lock = ca.?.lock, .bundle = ca.?.bundle } } else .no_verification,
                .read_buffer = &s.plain_in,
                .write_buffer = &s.plain_out,
                .entropy = &entropy,
                // HTTP carries its own length framing, so a socket close without close_notify
                // is not a truncation attack here.
                .realtime_now = std.Io.Timestamp.now(io, .real),
                .allow_truncation_attacks = true,
            }) catch |err| switch (err) {
                error.WriteFailed => return s.stream_writer.err.?,
                error.ReadFailed => return s.stream_reader.err.?,
                else => |e| return e,
            },
        };
    }
    t.tls_ns = @intCast(now_ns(io) - t_tls);
    return s;
}

const testing = std.testing;

test "own-client: HTTPS GET example.com over hand-rolled TLS, phase-timed" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    var lock: std.Io.RwLock = .init;
    bundle.rescan(testing.allocator, io, std.Io.Timestamp.now(io, .real)) catch return;

    var t: Timings = .{};
    const s = dial(testing.allocator, io, "example.com", 443, true, .{ .bundle = &bundle, .lock = &lock }, .{}, &t) catch |err| switch (err) {
        error.UnknownHostName,
        error.NameServerFailure,
        error.ConnectionRefused,
        error.NetworkUnreachable,
        error.ConnectionResetByPeer,
        => return, // offline / DNS down: skip like the git-sync tests
        else => return err,
    };
    defer s.close(testing.allocator);

    try s.writer().writeAll("GET / HTTP/1.1\r\nHost: example.com\r\nAccept: */*\r\nConnection: close\r\n\r\n");
    try s.flush();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = s.reader();
    _ = try r.peek(1); // block until the first response byte (TTFB)
    const all = try r.allocRemaining(a, .limited(4 << 20));
    const sep = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return error.NoHead;
    const head = try std.http.Client.Response.Head.parse(all[0 .. sep + 4]);
    const body = all[sep + 4 ..];

    try testing.expectEqual(std.http.Status.ok, head.status);
    try testing.expect(body.len > 0);
    try testing.expect(t.dns_ns > 0);
    try testing.expect(t.tcp_ns > 0);
    try testing.expect(t.tls_ns > 0);
}

// A reach that never answers in time: stands in for a host that drops every packet.
fn reach_never(io: std.Io, host: []const u8, port: u16) anyerror!Reached {
    _ = host;
    _ = port;
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(600), .awake) catch {};
    return error.ConnectionTimedOut;
}

fn reach_refused(io: std.Io, host: []const u8, port: u16) anyerror!Reached {
    _ = io;
    _ = host;
    _ = port;
    return error.ConnectionRefused;
}

fn reach_left_wait(io: std.Io) void {
    var i: usize = 0;
    while (g_reach_left.load(.acquire) != 0 and i < 400) : (i += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
}

test "a stop or a passed deadline ends the wait for a connect that never answers" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    // The deadline passed: the caller is back long before the reach gives up.
    var late: Cancel = .{};
    late.expire();
    const t0 = now_ns(io);
    try testing.expectError(
        error.ConnectionTimedOut,
        reach_leavable(testing.allocator, io, "host.test", 80, &late, reach_never),
    );
    try testing.expect(now_ns(io) - t0 < 300 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 1), g_reach_left.load(.acquire));
    // A Stop reads as a cancel.
    var stopped: Cancel = .{};
    stopped.request();
    try testing.expectError(
        error.Canceled,
        reach_leavable(testing.allocator, io, "host.test", 80, &stopped, reach_never),
    );
    // The reaches left behind end on their own and free themselves (the allocator checks).
    reach_left_wait(io);
    try testing.expectEqual(@as(u32, 0), g_reach_left.load(.acquire));
}

test "a reach that answers is handed over whole, and nothing is left running" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var cancel: Cancel = .{};
    try testing.expectError(
        error.ConnectionRefused,
        reach_leavable(testing.allocator, io, "host.test", 80, &cancel, reach_refused),
    );
    try testing.expectEqual(@as(u32, 0), g_reach_left.load(.acquire));
    var long: [HOST_MAX + 1]u8 = undefined;
    @memset(&long, 'a');
    try testing.expectError(
        error.UnknownHostName,
        reach_leavable(testing.allocator, io, &long, 80, &cancel, reach_refused),
    );
}

var reach_io_seen: std.atomic.Value(usize) = .init(0);

// Notes which Io it was given, then fails as a refused connect does.
fn reach_noting(io: std.Io, host: []const u8, port: u16) anyerror!Reached {
    _ = host;
    _ = port;
    reach_io_seen.store(@intFromPtr(io.userdata), .release);
    return error.ConnectionRefused;
}

test "a reach runs on the io that outlives every caller, never on the caller's" {
    // A reach that was left outlives its caller, whose io may be torn down by then.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var cancel: Cancel = .{};
    try testing.expectError(
        error.ConnectionRefused,
        reach_leavable(testing.allocator, io, "host.test", 80, &cancel, reach_noting),
    );
    const seen = reach_io_seen.load(.acquire);
    try testing.expect(seen != 0);
    try testing.expect(seen != @intFromPtr(io.userdata));
    try testing.expectEqual(@intFromPtr(reach_io().userdata), seen);
}

// Port 1 never answers (it fails after 2 s, as a dropped address does much later), port 2 is
// refused at once, any other port connects for real.
fn connect_staged(io: std.Io, address: net.IpAddress) anyerror!net.Stream {
    switch (address.getPort()) {
        1 => {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(2000), .awake) catch {};
            return error.ConnectionTimedOut;
        },
        2 => return error.ConnectionRefused,
        else => return connect_ip(io, address),
    }
}

test "a connect moves on from an address that never answers or is refused, and all refused gives the first error" {
    // The attempts left behind outlive the test, so they run on the process-long io.
    const io = reach_io();
    const local = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try local.listen(io, .{});
    defer server.deinit(io);
    const up = try net.IpAddress.parseIp4("127.0.0.1", server.socket.address.getPort());
    const silent = try net.IpAddress.parseIp4("192.0.2.1", 1);
    const refused = try net.IpAddress.parseIp4("192.0.2.1", 2);

    var t0 = now_ns(io);
    const a = try race(io, &.{ silent, up }, connect_staged);
    a.close(io);
    try testing.expect(now_ns(io) - t0 < 1500 * std.time.ns_per_ms);

    t0 = now_ns(io);
    const b = try race(io, &.{ refused, up }, connect_staged);
    b.close(io);
    try testing.expect(now_ns(io) - t0 < STAGGER_NS);

    try testing.expectError(error.ConnectionRefused, race(io, &.{ refused, refused }, connect_staged));
    const silent_other = try net.IpAddress.parseIp4("192.0.2.3", 1);
    try testing.expectError(error.ConnectionTimedOut, race(io, &.{ silent_other, refused }, connect_staged));

    // The address that was still dialing when the first race was won now goes last.
    t0 = now_ns(io);
    const c = try race(io, &.{ silent, up }, connect_staged);
    c.close(io);
    try testing.expect(now_ns(io) - t0 < STAGGER_NS);
}

test "every address a bionic lookup gives is kept in order, once each, so the race can move on" {
    var in4a: [16]u8 = @splat(0);
    in4a[4..8].* = .{ 104, 21, 64, 213 };
    var in4b: [16]u8 = @splat(0);
    in4b[4..8].* = .{ 172, 67, 136, 174 };
    var in6: [28]u8 = @splat(0);
    in6[8..24].* = .{ 0x26, 0x06, 0x47, 0, 0x30, 0x30, 0, 0, 0, 0, 0, 0, 0xac, 0x43, 0x88, 0xae };
    const unix: [16]u8 = @splat(0);

    var out: [ADDR_MAX]net.IpAddress = undefined;
    var n: usize = 0;
    for ([_]struct { fam: c_int, p: [*]const u8, len: usize }{
        .{ .fam = 2, .p = &in4a, .len = in4a.len },
        .{ .fam = 1, .p = &unix, .len = unix.len }, // AF_UNIX: not an address to dial
        .{ .fam = 2, .p = &in4b, .len = in4b.len },
        .{ .fam = 2, .p = &in4a, .len = in4a.len }, // the same address again
        .{ .fam = 10, .p = &in6, .len = 20 }, // too short for sockaddr_in6: skipped
        .{ .fam = 10, .p = &in6, .len = in6.len },
    }) |e| {
        if (sockaddr_ip(e.fam, e.p, e.len, 443)) |ip| n = add_unique(&out, n, ip);
    }
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualSlices(u8, &.{ 104, 21, 64, 213 }, &out[0].ip4.bytes);
    try std.testing.expectEqualSlices(u8, &.{ 172, 67, 136, 174 }, &out[1].ip4.bytes);
    try std.testing.expectEqual(@as(u16, 443), out[2].getPort());
    try std.testing.expect(out[2] == .ip6);
}

test "a full address list takes no more" {
    var out: [2]net.IpAddress = undefined;
    var n: usize = 0;
    for (0..4) |i| {
        const ip: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, @intCast(i) }, .port = 80 } };
        n = add_unique(&out, n, ip);
    }
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(u8, 1), out[1].ip4.bytes[3]);
}
