const std = @import("std");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const file_prompt = @import("../../modules/request/file_prompt.zig");
const Sys = @import("../../platform/sys.zig").Sys;
const paths = @import("../../platform/paths.zig");
const alert = @import("../../core/widget/alert_dialog.zig");
const conn = @import("../http/conn.zig");
const http = @import("../http/http.zig");
const send = @import("../send.zig");
const reflection = @import("reflection.zig");
const descriptor = @import("../protobuf/descriptor.zig");
const schema = @import("../protobuf/schema.zig");

// Fetch a server's schema over gRPC reflection on a worker thread, cache it as a FileDescriptorSet, and
// point the request's proto path at that cache so the method picker + send path load it exactly like a
// .proto file. Same module-static mailbox pattern as modules/sync: the worker publishes with a release
// store, poll() lands it at top-of-frame (sets the proto path on the editor, which is main-thread only).

const Phase = enum(u8) { idle, running, done };

const Mailbox = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    sys: Sys = undefined,
    host: [256]u8 = undefined,
    host_len: usize = 0,
    port: u16 = 0,
    secure: bool = false,
    verify: bool = true,
    timeout_ms: u32 = 0, // the request timeout setting, over the whole fetch; 0 means none
    cancel: conn.Cancel = .{},
    ok: bool = false,
    services: usize = 0,
    // Where the .fdset goes, resolved by start() on the main thread: Android's files dir
    // comes from the activity, which a worker thread has no JNI context to ask.
    cache: [1024]u8 = undefined,
    cache_len: usize = 0,
    err: [128]u8 = undefined,
    err_len: usize = 0,
    alert_body: [256]u8 = undefined, // the failure alert's details line (module-static, so the alert can hold it)

    fn hostname(self: *const Mailbox) []const u8 {
        return self.host[0..self.host_len];
    }
    fn cache_path(self: *const Mailbox) []const u8 {
        return self.cache[0..self.cache_len];
    }
};

var mail: Mailbox = .{};

pub fn busy() bool {
    return mail.phase.load(.acquire) == @backingInt(Phase.running);
}

// Running, or finished and not yet landed: the frames that must keep coming, since a loop
// that idles without input (Android, macOS) would otherwise never run poll().
pub fn pending() bool {
    const p = mail.phase.load(.acquire);
    std.debug.assert(p <= @backingInt(Phase.done));
    std.debug.assert(@backingInt(Phase.idle) == 0);
    return p != @backingInt(Phase.idle);
}

// The cache file for this host and port, written into mail.cache; false when there is no
// cache dir or the path does not fit.
// "grpc-reflection-<host>-<port>-<hash>.fdset": the host comes from a request's URL, so it is
// cut down to [a-z0-9.-] (no separator can climb out of the cache dir, "\\" included on
// Windows), and the hash of the host as written keeps two hosts that clean alike apart.
fn cache_name(buf: *[320]u8, host: []const u8, port: u16) ?[]const u8 {
    if (host.len == 0 or host.len > 253) return null;
    var clean: [253]u8 = undefined;
    for (host, 0..) |c, i| {
        const lc = std.ascii.toLower(c);
        const kept = std.ascii.isAlphanumeric(lc) or lc == '-' or lc == '.';
        clean[i] = if (kept) lc else '-';
    }
    const hash = std.hash.Wyhash.hash(0, host);
    const name = std.fmt.bufPrint(buf, "grpc-reflection-{s}-{d}-{x:0>16}.fdset", .{ clean[0..host.len], port, hash }) catch
        return null;
    std.debug.assert(std.mem.indexOfAny(u8, name, "/\\:") == null);
    std.debug.assert(std.mem.startsWith(u8, name, "grpc-reflection-"));
    return name;
}

fn resolve_cache(sys: Sys) bool {
    std.debug.assert(mail.host_len > 0);
    std.debug.assert(mail.phase.load(.acquire) == @backingInt(Phase.idle));
    mail.cache_len = 0;
    var nb: [320]u8 = undefined;
    const name = cache_name(&nb, mail.hostname(), mail.port) orelse return false;
    const path = paths.file(sys, .cache, name) catch return false;
    defer sys.gpa.free(path);
    std.debug.assert(std.mem.eql(u8, std.fs.path.basename(path), name)); // inside the cache dir
    if (path.len > mail.cache.len) return false;
    @memcpy(mail.cache[0..path.len], path);
    mail.cache_len = path.len;
    return true;
}

// Kick off reflection for the active request's server (host/port/scheme from the URL bar).
pub fn start(app: *App) void {
    if (mail.phase.load(.acquire) != @backingInt(Phase.idle)) return;
    const auth = send.parse_authority(app.editors.url.slice());
    if (auth.host.len == 0 or auth.host.len > mail.host.len) {
        app.toast("Set a gRPC host first (grpc://host:port).", .destructive);
        return;
    }
    @memcpy(mail.host[0..auth.host.len], auth.host);
    mail.host_len = auth.host.len;
    mail.port = auth.port;
    mail.secure = auth.secure;
    mail.verify = app.settings.ssl_verify;
    mail.timeout_ms = app.settings.request_timeout_ms;
    mail.sys = app.sys;
    mail.ok = false;
    mail.err_len = 0;
    if (!resolve_cache(app.sys)) {
        app.toast("Couldn't find the app's cache folder for the schema.", .destructive);
        return;
    }
    mail.phase.store(@backingInt(Phase.running), .release);
    const t = std.Thread.spawn(.{}, worker, .{&mail}) catch {
        worker(&mail); // no thread available: run inline (briefly blocks the frame)
        return;
    };
    t.detach();
}

fn worker(m: *Mailbox) void {
    if (deadlined(m)) {
        m.ok = true;
    } else |e| {
        m.ok = false;
        const name = @errorName(e);
        const n = @min(name.len, m.err.len);
        @memcpy(m.err[0..n], name[0..n]);
        m.err_len = n;
    }
    m.phase.store(@backingInt(Phase.done), .release);
    zigui.background.nudge(); // poll() lands it on a frame; a hidden window draws none unasked
}

// The fetch under the request timeout: the watchdog aborts the socket in flight, so a peer
// that accepts and then goes quiet ends as a Timeout instead of holding the job forever.
// Connect itself has no deadline (std's has none yet); the OS connect timeout bounds it.
fn deadlined(m: *Mailbox) !void {
    std.debug.assert(m.phase.load(.acquire) == @backingInt(Phase.running));
    m.cancel.reset();
    std.debug.assert(!m.cancel.timed_out());
    var threaded: std.Io.Threaded = .init(m.sys.gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var watch: http.Watch = .{ .io = io, .cancel = &m.cancel, .ms = m.timeout_ms };
    const th = watch.start();
    defer watch.stop(th);
    return do(m, io) catch |e| if (m.cancel.timed_out()) error.Timeout else e;
}

fn do(m: *Mailbox, io: std.Io) !void {
    const ca: ?conn.Ca = if (m.secure and m.verify) http.ensure_ca(m.sys.gpa, io) catch null else null;
    const alpn: []const []const u8 = if (m.secure) &.{"h2"} else &.{};
    const dopts: conn.DialOpts = .{ .verify = m.verify, .alpn = alpn, .cancel = &m.cancel };
    const d: reflection.Dialer = .{
        .gpa = m.sys.gpa,
        .io = io,
        .host = m.hostname(),
        .port = m.port,
        .secure = m.secure,
        .ca = ca,
        .dopts = dopts,
    };

    var arena = std.heap.ArenaAllocator.init(m.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const set = try reflection.fetch_set(a, d);
    const sch = descriptor.decode_set(a, set) catch schema.Schema{};
    m.services = sch.services.len;

    std.debug.assert(m.cache_len > 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = m.cache_path(), .data = set });
}

// Top-of-frame: land a finished reflection exactly once. Points the editor's proto path at the cached
// descriptor set and clears the method (the picker repopulates from the new schema).
pub fn poll(app: *App) void {
    if (mail.phase.load(.acquire) != @backingInt(Phase.done)) return;
    const ok = mail.ok;
    mail.phase.store(@backingInt(Phase.idle), .release);
    if (ok) {
        file_prompt.own_proto(app, mail.cache_path());
        app.editors.set_grpc_proto(mail.cache_path());
        app.editors.set_grpc_service("");
        app.editors.set_grpc_method("");
        var buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Reflection: loaded {d} service{s}", .{ mail.services, if (mail.services == 1) "" else "s" }) catch "Reflection loaded";
        app.toast(msg, .success);
    } else {
        // An alert, not a toast: the reason can be lengthy and a toast truncates it.
        const reason = mail.err[0..mail.err_len];
        const hint = std.fmt.bufPrint(&mail.alert_body, "Details: {s}\nOr load a .proto file for this service instead.", .{reason}) catch "Or load a .proto file for this service instead.";
        alert.show(app, "Server reflection failed", reflect_message(reason), hint);
    }
}

// A human explanation for a reflection failure, keyed off the error name (the full name is still shown
// in the alert's details line).
fn reflect_message(reason: []const u8) []const u8 {
    if (std.mem.eql(u8, reason, "Timeout"))
        return "The server did not answer within the request timeout (Settings > Network).";
    if (std.mem.startsWith(u8, reason, "Reflection"))
        return "The server answered but returned no schema over reflection, so it probably doesn't have server reflection enabled.";
    if (std.mem.indexOf(u8, reason, "Tls") != null or std.mem.indexOf(u8, reason, "Certificate") != null)
        return "The TLS handshake with the server failed. For a self-signed server, turn off certificate verification in Settings > Network.";
    return "Couldn't reach the server over reflection. Check that the host and port are correct and the server is running.";
}

const testing = std.testing;

// A peer that accepts the connection (the kernel's backlog does) and never answers: the
// request timeout ends the fetch as error.Timeout instead of holding the job, and its redraw
// wakes, forever.
test "reflection job: a server that never answers ends as error.Timeout" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const any = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try any.listen(io, .{});
    defer server.deinit(io);
    var m: Mailbox = .{};
    m.sys = .{ .gpa = testing.allocator, .io = io, .env = std.process.Environ.empty };
    @memcpy(m.host[0..9], "127.0.0.1");
    m.host_len = 9;
    m.port = server.socket.address.getPort();
    m.timeout_ms = 200;
    m.phase.store(@backingInt(Phase.running), .release);
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    try testing.expectError(error.Timeout, deadlined(&m));
    const took = std.Io.Clock.awake.now(io).nanoseconds - t0;
    try testing.expect(took >= 150 * std.time.ns_per_ms);
    try testing.expect(took < 5 * std.time.ns_per_s);
}

test "a reflection cache name never names a path outside the cache dir" {
    var b: [320]u8 = undefined;
    const evil = cache_name(&b, "..\\..\\Users\\x/../../y:z", 443).?;
    try std.testing.expect(std.mem.indexOfAny(u8, evil, "/\\:") == null);
    try std.testing.expectEqualStrings(evil, std.fs.path.basename(evil));
    const plain = cache_name(&b, "API.Example.com", 50051).?;
    try std.testing.expect(std.mem.startsWith(u8, plain, "grpc-reflection-api.example.com-50051-"));
    var b2: [320]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, plain, cache_name(&b2, "api_example.com", 50051).?));
    try std.testing.expect(cache_name(&b, "", 1) == null);
}
