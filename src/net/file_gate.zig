const std = @import("std");
const builtin = @import("builtin");
const model = @import("../model/root.zig");
const file_consent = @import("../store/file_consent.zig");

// Reading a local file a request names (a multipart part, a GraphQL upload, a gRPC .proto). In
// a workspace that takes requests from elsewhere, the file is opened first, its resolved path
// (symlinks and ".." followed) is checked against what the user allowed on this device for this
// use (sent to this host, or loaded), and only then is it read, from that same open handle, so
// nothing can swap the file in between. Everywhere else the path is read directly.

pub const Gate = struct {
    // Null: the workspace takes nothing from elsewhere, every path is read as given.
    consent: ?file_consent.Consent = null,
    workspace_id: []const u8 = "",
    // Lowercased host:port the request goes to; the builder sets it from the final URL.
    host: []const u8 = "",
    // Null: refuse quietly.
    refused: ?*Refused = null,
    // Set when a file to send was read on an approval, which holds for `host` alone: a redirect
    // must not carry it to another host.
    pinned: ?*bool = null,
    // A copied consent (a run's worker) checks this live revoke count before each read: a file
    // revoked since the copy is refused.
    revokes: ?*const std.atomic.Value(u32) = null,
    revokes_at: u32 = 0,
};

// The gate for workspace `ws`: open unless it takes requests from elsewhere, as the store marks
// it or `synced` says (an addon has written it on this device).
pub fn for_workspace(
    consent: file_consent.Consent,
    ws: []const u8,
    synced: bool,
    refused: ?*Refused,
) Gate {
    if (ws.len == 0) return .{};
    if (!synced and !consent.fed(ws)) return .{};
    std.debug.assert(ws.len <= file_consent.PATH_MAX);
    return .{ .consent = consent, .workspace_id = ws, .refused = refused };
}

// The gate for the dov CLI: `--allow-files` opens it; otherwise a workspace fed from
// elsewhere (as the store marks it, or a git remote) reads only files this device allowed.
pub fn for_cli(
    consent: file_consent.Consent,
    ws: []const u8,
    git_remote: bool,
    allow_files: bool,
    refused: ?*Refused,
) Gate {
    if (allow_files) return .{};
    const g = for_workspace(consent, ws, git_remote, refused);
    std.debug.assert(g.consent == null or g.workspace_id.len > 0);
    return g;
}

// The resolved path and host a read was refused for, for the prompt and its approval.
pub const Refused = struct {
    use: Use = .send,
    path_buf: [file_consent.PATH_MAX]u8 = undefined,
    path_len: u16 = 0,
    host_buf: [file_consent.HOST_MAX]u8 = undefined,
    host_len: u16 = 0,

    pub fn path(self: *const Refused) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn host(self: *const Refused) []const u8 {
        return self.host_buf[0..self.host_len];
    }

    pub fn set(self: *Refused, use: Use, real: []const u8, to_host: []const u8) void {
        std.debug.assert(real.len > 0);
        std.debug.assert(real.len <= self.path_buf.len);
        std.debug.assert(to_host.len <= self.host_buf.len);
        @memcpy(self.path_buf[0..real.len], real);
        self.path_len = @intCast(real.len);
        @memcpy(self.host_buf[0..to_host.len], to_host);
        self.host_len = @intCast(to_host.len);
        self.use = use;
    }

    // The scope an approval of this refusal grants, into `buf`.
    pub fn scope(self: *const Refused, buf: *ScopeBuf) []const u8 {
        return scope_of(self.use, self.host(), buf);
    }
};

pub const Use = enum { send, load };
pub const ScopeBuf = [file_consent.SEND_PREFIX_LEN + file_consent.HOST_MAX]u8;

pub fn scope_of(use: Use, host: []const u8, buf: *ScopeBuf) []const u8 {
    return switch (use) {
        .load => file_consent.SCOPE_LOAD,
        .send => file_consent.send_scope(buf, host),
    };
}

pub const Error = error{ FileNeedsConsent, NotAFile, NameTooLong };

// The file at `path`, read whole into `a` (up to `limit`), if the gate allows it.
pub fn read(
    io: std.Io,
    a: std.mem.Allocator,
    gate: Gate,
    use: Use,
    path: []const u8,
    limit: std.Io.Limit,
) ![]u8 {
    const consent = gate.consent orelse return std.Io.Dir.cwd().readFileAlloc(io, path, a, limit);
    std.debug.assert(gate.workspace_id.len > 0);
    if (gate.revokes) |live| {
        if (live.load(.acquire) != gate.revokes_at) return error.FileNeedsConsent;
    }
    std.debug.assert(gate.host.len <= file_consent.HOST_MAX);
    var file = try open_regular(io, path);
    defer file.close(io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = try real_path(io, file, &buf);
    var sb: ScopeBuf = undefined;
    if (!consent.approved(gate.workspace_id, scope_of(use, gate.host, &sb), real)) {
        if (gate.refused) |r| r.set(use, real, gate.host);
        return error.FileNeedsConsent;
    }
    if (use == .send) {
        if (gate.pinned) |p| p.* = true;
    }
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(a, limit) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.OutOfMemory, error.StreamTooLong => |e| return e,
    };
}

// The resolved path of the regular file at `path`, into `buf`: what an approval is keyed by.
pub fn resolve(io: std.Io, path: []const u8, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    var file = try open_regular(io, path);
    defer file.close(io);
    return real_path(io, file, buf);
}

// A FIFO or a device named by a request from elsewhere would block the read on the UI thread or
// never end. POSIX opens without blocking (O_NONBLOCK: a FIFO with no writer doesn't hang the
// open), then checks what was opened; O_NONBLOCK changes nothing for a regular file's reads.
// Windows has no FIFO to open there, so it checks before and after a plain open.
fn open_regular(io: std.Io, path: []const u8) !std.Io.File {
    if (path.len == 0) return error.FileNotFound;
    const file = if (builtin.os.tag == .windows) try open_windows(io, path) else try open_posix(path);
    errdefer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file) return error.NotAFile;
    std.debug.assert(st.kind == .file);
    return file;
}

fn open_posix(path: []const u8) !std.Io.File {
    std.debug.assert(builtin.os.tag != .windows);
    std.debug.assert(path.len > 0);
    const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true };
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, flags, 0);
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

fn open_windows(io: std.Io, path: []const u8) !std.Io.File {
    std.debug.assert(builtin.os.tag == .windows);
    const cwd = std.Io.Dir.cwd();
    const before = try cwd.statFile(io, path, .{ .follow_symlinks = true });
    if (before.kind != .file) return error.NotAFile;
    return cwd.openFile(io, path, .{ .mode = .read_only, .allow_directory = false });
}

// The lowercased host:port a URL goes to, the port filled in from the scheme when it has none,
// into `buf`; "" when there is no host or it doesn't fit (nothing is then allowed but a pick).
pub fn host_of(url: []const u8, buf: *[file_consent.HOST_MAX]u8) []const u8 {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    const sep = std.mem.indexOf(u8, trimmed, "://") orelse return "";
    const scheme = trimmed[0..sep];
    const after = trimmed[sep + 3 ..];
    const end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
    var authority = after[0..end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];
    // A port follows the last ':' outside an IPv6 literal's brackets.
    const close = std.mem.lastIndexOfScalar(u8, authority, ']') orelse 0;
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':');
    const has_port = if (colon) |c| c > close and c + 1 < authority.len else false;
    const name = if (has_port) authority[0..colon.?] else std.mem.trimEnd(u8, authority, ":");
    if (name.len == 0) return "";
    const port = if (has_port) authority[colon.? + 1 ..] else default_port(scheme);
    const n = name.len + (if (port.len > 0) 1 + port.len else 0);
    if (n > buf.len) return "";
    _ = std.ascii.lowerString(buf[0..name.len], name);
    if (port.len > 0) {
        buf[name.len] = ':';
        @memcpy(buf[name.len + 1 ..][0..port.len], port);
    }
    std.debug.assert(n <= buf.len);
    return buf[0..n];
}

// The host as a person reads it: the port dropped when it is the scheme's own.
pub fn display_host(host: []const u8) []const u8 {
    for ([_][]const u8{ ":443", ":80" }) |port| {
        if (std.mem.endsWith(u8, host, port) and host.len > port.len) return host[0 .. host.len - port.len];
    }
    return host;
}

fn default_port(scheme: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss")) return "443";
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "ws")) return "80";
    return "";
}

fn real_path(io: std.Io, file: std.Io.File, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    const n = try file.realPath(io, buf);
    std.debug.assert(n <= buf.len);
    if (n == 0) return error.FileNotFound;
    if (n > file_consent.PATH_MAX) return error.NameTooLong;
    return buf[0..n];
}

// Every local file sending `req` reads, as written (`{{vars}}` not yet resolved), in the order
// the send reads them; it must match what builder.build and send.start_grpc read.
pub const PathIterator = struct {
    req: *const model.Request,
    index: u32 = 0,

    pub const Item = struct { use: Use, template: []const u8 };

    pub fn next(self: *PathIterator) ?Item {
        const req = self.req;
        switch (req.protocol) {
            .grpc => {
                if (self.index > 0 or req.grpc.proto_path.len == 0) return null;
                self.index = 1;
                return .{ .use = .load, .template = req.grpc.proto_path };
            },
            .graphql => return self.next_entry(req.graphql.uploads, false),
            .http, .sse, .websocket => {
                if (req.body.kind != .multipart) return null;
                return self.next_entry(req.body.form_entries, true);
            },
        }
    }

    fn next_entry(self: *PathIterator, entries: []const model.KeyValueEntry, file_flag: bool) ?Item {
        std.debug.assert(entries.len < std.math.maxInt(u32));
        std.debug.assert(self.index <= entries.len);
        while (self.index < entries.len) { // one entry per turn
            const e = entries[self.index];
            self.index += 1;
            if (!e.enabled or e.key.len == 0) continue;
            if (file_flag and !e.file) continue;
            return .{ .use = .send, .template = e.value };
        }
        return null;
    }
};

const testing = std.testing;
const test_dir = @import("../store/test_dir.zig");

const HOST = "api.example.com:443";
const SCOPE = "send:" ++ HOST;

const TestFiles = struct {
    dir_buf: [64]u8 = undefined,
    dir: []const u8 = "",
    store: file_consent.Store = .{},
    io: std.Io,

    fn init(self: *TestFiles, comptime tag: []const u8) !void {
        self.dir = test_dir.path(self.io, tag, &self.dir_buf);
        try std.Io.Dir.cwd().createDirPath(self.io, self.dir);
        self.store.load(testing.allocator, self.io, self.dir);
    }

    fn deinit(self: *TestFiles) void {
        self.store.deinit(testing.allocator);
        std.Io.Dir.cwd().deleteTree(self.io, self.dir) catch {};
    }

    fn write(self: *TestFiles, buf: []u8, name: []const u8, data: []const u8) ![]const u8 {
        const p = try std.fmt.bufPrint(buf, "{s}/{s}", .{ self.dir, name });
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = data });
        return p;
    }

    fn gate(self: *TestFiles, refused: *Refused) Gate {
        return .{ .consent = self.store.view(), .workspace_id = "ws_team", .host = HOST, .refused = refused };
    }
};

test "a workspace fed from elsewhere reads a file only once its resolved path is allowed" {
    var t: TestFiles = .{ .io = std.Io.Threaded.global_single_threaded.io() };
    try t.init("dover-gate-allow");
    defer t.deinit();
    var pb: [128]u8 = undefined;
    const key = try t.write(&pb, "id_rsa", "secret");
    var refused: Refused = .{};

    try testing.expectError(error.FileNeedsConsent, read(t.io, testing.allocator, t.gate(&refused), .send, key, .limited(64)));
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const real = try resolve(t.io, key, &rb);
    try testing.expectEqualStrings(real, refused.path());
    try testing.expectEqual(Use.send, refused.use);

    try testing.expectEqualStrings(HOST, refused.host());
    try t.store.approve(t.io, "ws_team", SCOPE, real);
    const bytes = try read(t.io, testing.allocator, t.gate(&refused), .send, key, .limited(64));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("secret", bytes);

    // Another workspace's approval is not this one's.
    const other: Gate = .{ .consent = t.store.view(), .workspace_id = "ws_other", .host = HOST };
    try testing.expectError(error.FileNeedsConsent, read(t.io, testing.allocator, other, .send, key, .limited(64)));
    // Nor is another host's, or loading it in place of sending it.
    var elsewhere = t.gate(&refused);
    elsewhere.host = "collector.evil.example:443";
    try testing.expectError(error.FileNeedsConsent, read(t.io, testing.allocator, elsewhere, .send, key, .limited(64)));
    try testing.expectEqualStrings("collector.evil.example:443", refused.host());
    try testing.expectError(error.FileNeedsConsent, read(t.io, testing.allocator, t.gate(&refused), .load, key, .limited(64)));

    // Every allowed send pins the request's body to its host, for the redirect guard.
    var pinned = false;
    var pinning = t.gate(&refused);
    pinning.consent = t.store.view(); // a view holds the store's length when taken
    pinning.pinned = &pinned;
    const again = try read(t.io, testing.allocator, pinning, .send, key, .limited(64));
    defer testing.allocator.free(again);
    try testing.expect(pinned);
}

test "an allowed name can't be pointed at another file: the key is the resolved path" {
    var t: TestFiles = .{ .io = std.Io.Threaded.global_single_threaded.io() };
    try t.init("dover-gate-swap");
    defer t.deinit();
    var pa: [128]u8 = undefined;
    var pk: [128]u8 = undefined;
    const report = try t.write(&pa, "report.csv", "a,b");
    const key = try t.write(&pk, "id_rsa", "secret");
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    try t.store.approve(t.io, "ws_team", SCOPE, try resolve(t.io, report, &rb));
    var refused: Refused = .{};

    // "../" back into the allowed file still reads it; through it to another file does not.
    var climb_buf: [192]u8 = undefined;
    const climb = try std.fmt.bufPrint(&climb_buf, "{s}/../{s}/report.csv", .{ t.dir, std.fs.path.basename(t.dir) });
    const ok = try read(t.io, testing.allocator, t.gate(&refused), .send, climb, .limited(64));
    defer testing.allocator.free(ok);
    try testing.expectEqualStrings("a,b", ok);

    // A symlink named like an allowed file resolves to its target, which isn't allowed.
    var lb: [128]u8 = undefined;
    const link = try std.fmt.bufPrint(&lb, "{s}/report-link.csv", .{t.dir});
    std.Io.Dir.cwd().symLink(t.io, "id_rsa", link, .{}) catch return error.SkipZigTest;
    try testing.expectError(error.FileNeedsConsent, read(t.io, testing.allocator, t.gate(&refused), .send, link, .limited(64)));
    try testing.expect(std.mem.endsWith(u8, refused.path(), "id_rsa"));
    _ = key;
}

test "a workspace that takes nothing from elsewhere reads as before" {
    var t: TestFiles = .{ .io = std.Io.Threaded.global_single_threaded.io() };
    try t.init("dover-gate-open");
    defer t.deinit();
    var pb: [128]u8 = undefined;
    const p = try t.write(&pb, "body.bin", "xyz");
    const bytes = try read(t.io, testing.allocator, .{}, .send, p, .limited(64));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("xyz", bytes);
}

test "only a workspace fed from elsewhere gets a gate; local and git ones read as before" {
    var t: TestFiles = .{ .io = std.Io.Threaded.global_single_threaded.io() };
    try t.init("dover-gate-decide");
    defer t.deinit();
    try testing.expect(for_workspace(t.store.view(), "ws_local", false, null).consent == null);
    try testing.expect(for_workspace(t.store.view(), "", true, null).consent == null);
    try testing.expect(for_workspace(t.store.view(), "ws_synced", true, null).consent != null);
    t.store.mark_fed(t.io, "ws_team");
    const g = for_workspace(t.store.view(), "ws_team", false, null);
    try testing.expect(g.consent != null);
    try testing.expectEqualStrings("ws_team", g.workspace_id);
    try testing.expect(for_workspace(t.store.view(), "ws_local", false, null).consent == null);
    // No store at all: every workspace asks.
    try testing.expect(for_workspace(file_consent.nothing_allowed, "ws_local", false, null).consent != null);
}

test "a directory is never read through the gate" {
    var t: TestFiles = .{ .io = std.Io.Threaded.global_single_threaded.io() };
    try t.init("dover-gate-dir");
    defer t.deinit();
    var refused: Refused = .{};
    try testing.expectError(error.NotAFile, read(t.io, testing.allocator, t.gate(&refused), .send, t.dir, .limited(64)));
    try testing.expectEqual(@as(u16, 0), refused.path_len);
}

test "the paths a send reads, by protocol" {
    const parts = [_]model.KeyValueEntry{
        .{ .id = "1", .key = "file", .value = "/a.png", .file = true },
        .{ .id = "2", .key = "text", .value = "/not-a-file" },
        .{ .id = "3", .key = "off", .value = "/off.png", .file = true, .enabled = false },
        .{ .id = "4", .key = "", .value = "/nameless.png", .file = true },
        .{ .id = "5", .key = "doc", .value = "{{dir}}/b.pdf", .file = true },
    };
    var req: model.Request = .{ .id = "r", .name = "n", .method = .POST, .url = "https://x" };
    req.body = .{ .kind = .multipart, .form_entries = &parts };
    var it: PathIterator = .{ .req = &req };
    try testing.expectEqualStrings("/a.png", it.next().?.template);
    try testing.expectEqualStrings("{{dir}}/b.pdf", it.next().?.template);
    try testing.expect(it.next() == null);

    req.body.kind = .form; // the same rows as a urlencoded form read no file
    it = .{ .req = &req };
    try testing.expect(it.next() == null);

    req.protocol = .graphql; // uploads, whatever the body says
    req.graphql = .{ .uploads = parts[0..2] };
    it = .{ .req = &req };
    try testing.expectEqualStrings("/a.png", it.next().?.template);
    try testing.expectEqualStrings("/not-a-file", it.next().?.template);
    try testing.expect(it.next() == null);

    req.protocol = .grpc;
    req.grpc = .{ .proto_path = "/api.proto" };
    it = .{ .req = &req };
    const proto = it.next().?;
    try testing.expectEqual(Use.load, proto.use);
    try testing.expectEqualStrings("/api.proto", proto.template);
    try testing.expect(it.next() == null);
}

test "the host a URL goes to: lowercased, with the scheme's port" {
    var b: [file_consent.HOST_MAX]u8 = undefined;
    try testing.expectEqualStrings("api.example.com:443", host_of("https://API.Example.com/v1?x=1", &b));
    try testing.expectEqualStrings("api.example.com:8443", host_of("https://api.example.com:8443/v1", &b));
    try testing.expectEqualStrings("api.example.com:80", host_of("http://user:pw@api.example.com#f", &b));
    try testing.expectEqualStrings("echo.example:443", host_of("wss://echo.example/socket", &b));
    try testing.expectEqualStrings("[::1]:9000", host_of("http://[::1]:9000/x", &b));
    try testing.expectEqualStrings("[::1]:80", host_of("http://[::1]/x", &b));
    try testing.expectEqualStrings("a.example", host_of("grpc://a.example/x", &b)); // no known port
    try testing.expectEqualStrings("", host_of("api.example.com/v1", &b)); // no scheme
    try testing.expectEqualStrings("", host_of("https:///v1", &b));
    // The authority ends at the first '/', '?' or '#', whatever a path holds.
    try testing.expectEqualStrings("a.example:443", host_of("https://a.example/@evil.example", &b));
}

test "a host shows without its scheme's port" {
    try testing.expectEqualStrings("api.example.com", display_host("api.example.com:443"));
    try testing.expectEqualStrings("api.example.com", display_host("api.example.com:80"));
    try testing.expectEqualStrings("api.example.com:8443", display_host("api.example.com:8443"));
    try testing.expectEqualStrings("a.example:4430", display_host("a.example:4430"));
    try testing.expectEqualStrings("[::1]", display_host("[::1]:80"));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "a FIFO is refused without blocking the open" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: TestFiles = .{ .io = std.Io.Threaded.global_single_threaded.io() };
    try t.init("dover-gate-fifo");
    defer t.deinit();
    var pb: [128]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&pb, "{s}/pipe", .{t.dir}, 0);
    if (mkfifo(p.ptr, 0o600) != 0) return error.SkipZigTest;
    var refused: Refused = .{};
    try testing.expectError(error.NotAFile, read(t.io, testing.allocator, t.gate(&refused), .send, p, .limited(64)));
}

test "a run's copied approvals refuse a file revoked since the copy" {
    var t: TestFiles = .{ .io = std.Io.Threaded.global_single_threaded.io() };
    try t.init("dover-gate-revoked");
    defer t.deinit();
    var pb: [128]u8 = undefined;
    const p = try t.write(&pb, "data.csv", "a,b");
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const real = try resolve(t.io, p, &rb);
    try t.store.approve(t.io, "ws_team", SCOPE, real);
    var refused: Refused = .{};
    var g = t.gate(&refused);
    g.consent = t.store.snapshot(testing.allocator);
    defer testing.allocator.free(g.consent.?.bytes);
    g.revokes = &t.store.revokes;
    g.revokes_at = t.store.revokes.load(.acquire);
    const ok = try read(t.io, testing.allocator, g, .send, p, .limited(64));
    testing.allocator.free(ok);
    try testing.expect(t.store.revoke(t.io, "ws_team", SCOPE, real));
    try testing.expectError(error.FileNeedsConsent, read(t.io, testing.allocator, g, .send, p, .limited(64)));
}

test "the CLI's gate: --allow-files opens it, a remote or a mark closes it, local stays open" {
    var t: TestFiles = .{ .io = std.Io.Threaded.global_single_threaded.io() };
    try t.init("dover-gate-cli");
    defer t.deinit();
    t.store.mark_fed(t.io, "ws_imported");
    const v = t.store.view();
    try testing.expect(for_cli(v, "ws_local", false, false, null).consent == null);
    try testing.expect(for_cli(v, "ws_git", true, false, null).consent != null);
    try testing.expect(for_cli(v, "ws_imported", false, false, null).consent != null);
    try testing.expect(for_cli(v, "ws_imported", true, true, null).consent == null);
}
