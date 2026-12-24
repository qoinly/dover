const std = @import("std");
const workspace_registry = @import("workspace_registry.zig");

// Which local files a request may read in a workspace that takes requests from elsewhere (a
// synced copy from another device). Such a request could name ~/.ssh/id_rsa and a URL its author
// reads, so a path it names is read only once the user allowed it on this device, or picked it
// here. Kept on this device only, never synced, keyed by workspace id, scope and the file's
// resolved path: an allowed name can't be pointed at another file later, a file allowed for one
// host can't be sent to another, and a .proto allowed to load can't be sent as a body.
//
//   <data>/file_consent : text
//     dover-file-consent 3
//     F <TAB> <ws>                            the workspace takes requests from elsewhere ("*": all)
//     A <TAB> <ws> <TAB> <scope> <TAB> <path> the file at that resolved path may be read
//   scope: "send:<host:port>" (uploaded to that host), "load" (a .proto read to describe a call).
//   A file picked on this device is allowed the same way, for where its request went then.
//
// A file that doesn't parse allows nothing and treats every workspace as fed from elsewhere:
// failing closed costs a prompt, failing open could send a key.

pub const FILE = "file_consent";
pub const BYTES_MAX = 32 * 1024; // a few hundred allowed files
pub const PATH_MAX = 1024;
const HEADER = "dover-file-consent 3\n";
const ALL = "*";
pub const SCOPE_LOAD = "load";
const SEND_PREFIX = "send:";
pub const SEND_PREFIX_LEN = SEND_PREFIX.len;
pub const HOST_MAX = 300; // a DNS name is at most 253 bytes, then ":" and a port

// The scope of a file sent to `host` (lowercased host:port), into `buf`.
pub fn send_scope(buf: *[SEND_PREFIX.len + HOST_MAX]u8, host: []const u8) []const u8 {
    std.debug.assert(host.len <= HOST_MAX);
    @memcpy(buf[0..SEND_PREFIX.len], SEND_PREFIX);
    @memcpy(buf[SEND_PREFIX.len..][0..host.len], host);
    const out = buf[0 .. SEND_PREFIX.len + host.len];
    std.debug.assert(std.mem.startsWith(u8, out, SEND_PREFIX));
    return out;
}
const FED_ALL = "F\t" ++ ALL ++ "\n";
const FED_LINE_MAX = "F\t".len + workspace_registry.ID_MAX + "\n".len;
// Kept from approvals so a mark for every workspace Dover keeps fits without evicting one.
const FED_ROOM = workspace_registry.MAX * FED_LINE_MAX + FED_ALL.len + 1;
const APPROVAL_LINE_MAX = "A\t".len + PATH_MAX + 1 + SEND_PREFIX.len + HOST_MAX + 1 + PATH_MAX + 1;

comptime {
    std.debug.assert(HEADER.len + FED_ALL.len < BYTES_MAX);
    std.debug.assert(PATH_MAX + 128 < BYTES_MAX / 4); // an approval never needs most of the file
    std.debug.assert(FED_ROOM <= BYTES_MAX / 4);
    std.debug.assert(HEADER.len + FED_ALL.len + APPROVAL_LINE_MAX < BYTES_MAX - FED_ROOM);
}

// A read-only view over the store's lines. Cheap to copy: a worker thread gets its own copy of
// the bytes (see Store.snapshot), the UI thread borrows them.
pub const Consent = struct {
    bytes: []const u8,

    // Whether the workspace takes requests from elsewhere, so its file paths need consent.
    pub fn fed(self: Consent, ws: []const u8) bool {
        std.debug.assert(ws.len > 0);
        var it = self.lines();
        var guard: u32 = 0;
        while (it.next()) |line| : (guard += 1) {
            std.debug.assert(guard < BYTES_MAX); // a line is at least one byte
            if (line.len < 2 or line[0] != 'F') continue;
            const name = line[2..];
            if (std.mem.eql(u8, name, ALL) or std.mem.eql(u8, name, ws)) return true;
        }
        return false;
    }

    // Whether the file at `path` may be read in `scope` for the workspace.
    pub fn approved(self: Consent, ws: []const u8, scope: []const u8, path: []const u8) bool {
        std.debug.assert(ws.len > 0);
        std.debug.assert(scope.len > 0);
        if (path.len == 0) return false;
        var it = self.lines();
        var guard: u32 = 0;
        while (it.next()) |line| : (guard += 1) {
            std.debug.assert(guard < BYTES_MAX);
            if (line.len < 2 or line[0] != 'A') continue;
            var fields = std.mem.splitScalar(u8, line[2..], '\t');
            if (!std.mem.eql(u8, fields.next() orelse continue, ws)) continue;
            const line_scope = fields.next() orelse continue;
            if (!std.mem.eql(u8, line_scope, scope)) continue;
            if (std.mem.eql(u8, fields.rest(), path)) return true;
        }
        return false;
    }

    // Whether an unreadable file left every workspace asking (until the user resets it).
    pub fn fed_all(self: Consent) bool {
        var it = self.lines();
        var guard: u32 = 0;
        while (it.next()) |line| : (guard += 1) {
            std.debug.assert(guard < BYTES_MAX);
            if (std.mem.eql(u8, line, FED_ALL[0 .. FED_ALL.len - 1])) return true;
        }
        return false;
    }

    // Every approval, oldest first, for the Settings list.
    pub fn approvals(self: Consent) ApprovalIterator {
        return .{ .lines = self.lines() };
    }

    fn lines(self: Consent) std.mem.TokenIterator(u8, .scalar) {
        std.debug.assert(std.mem.startsWith(u8, self.bytes, HEADER));
        std.debug.assert(self.bytes.len <= BYTES_MAX);
        return std.mem.tokenizeScalar(u8, self.bytes[HEADER.len..], '\n');
    }
};

pub const Approval = struct { ws: []const u8, scope: []const u8, path: []const u8 };

pub const ApprovalIterator = struct {
    lines: std.mem.TokenIterator(u8, .scalar),

    pub fn next(self: *ApprovalIterator) ?Approval {
        var guard: u32 = 0;
        while (self.lines.next()) |line| : (guard += 1) {
            std.debug.assert(guard < BYTES_MAX);
            if (line.len < 2 or line[0] != 'A') continue;
            var fields = std.mem.splitScalar(u8, line[2..], '\t');
            const ws = fields.next() orelse continue;
            const scope = fields.next() orelse continue;
            return .{ .ws = ws, .scope = scope, .path = fields.rest() };
        }
        return null;
    }
};

// The host a send scope names, or null for a load scope.
pub fn scope_host(scope: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, scope, SEND_PREFIX)) return null;
    return scope[SEND_PREFIX.len..];
}

// What a missing or corrupt store reads as: every workspace fed from elsewhere, nothing allowed.
pub const nothing_allowed: Consent = .{ .bytes = HEADER ++ FED_ALL };

// Whether `s` can be one field of a line: not empty, no separator or line break.
fn field_ok(s: []const u8, max: usize) bool {
    if (s.len == 0 or s.len > max) return false;
    return std.mem.indexOfAny(u8, s, "\t\n\r\x00") == null;
}

// Whether `bytes` is a whole, well-formed file.
pub fn valid(bytes: []const u8) bool {
    if (bytes.len > BYTES_MAX) return false;
    if (!std.mem.startsWith(u8, bytes, HEADER)) return false;
    if (bytes.len == HEADER.len) return true;
    if (bytes[bytes.len - 1] != '\n') return false;
    var it = std.mem.splitScalar(u8, bytes[HEADER.len .. bytes.len - 1], '\n');
    var guard: u32 = 0;
    while (it.next()) |line| : (guard += 1) {
        std.debug.assert(guard < BYTES_MAX);
        if (line.len < 3 or line[1] != '\t') return false;
        const rest = line[2..];
        switch (line[0]) {
            'F' => if (!field_ok(rest, PATH_MAX)) return false,
            'A' => {
                var fields = std.mem.splitScalar(u8, rest, '\t');
                if (!field_ok(fields.next() orelse return false, PATH_MAX)) return false;
                if (!field_ok(fields.next() orelse return false, SEND_PREFIX.len + HOST_MAX)) return false;
                if (!field_ok(fields.rest(), PATH_MAX)) return false;
            },
            else => return false,
        }
    }
    std.debug.assert(guard > 0);
    return true;
}

pub const ApproveError = error{ BadPath, BadWorkspace };

// The store the UI thread owns: the file's bytes in one buffer taken at load, so a lookup or an
// approval allocates nothing.
pub const Store = struct {
    buf: []u8 = &.{},
    len: u32 = 0,
    path_buf: [PATH_MAX]u8 = undefined,
    path_len: u16 = 0, // 0: no data dir, so nothing is kept across launches
    rev: u32 = 0, // advances on every change, so a cached refusal knows to look again
    // Advances on every revoke; a collection run's worker reads it before each file, so a file
    // revoked mid-run is not read on a copy of the approvals taken before.
    revokes: std.atomic.Value(u32) = .init(0),

    // Read <data_dir>/file_consent ("" keeps it in memory only). Allocates BYTES_MAX once; a
    // failed allocation leaves a store that allows nothing and treats every workspace as fed.
    pub fn load(self: *Store, gpa: std.mem.Allocator, io: std.Io, data_dir: []const u8) void {
        std.debug.assert(self.buf.len == 0);
        self.path_len = 0;
        if (data_dir.len > 0) {
            if (std.fmt.bufPrint(&self.path_buf, "{s}{c}{s}", .{ data_dir, std.fs.path.sep, FILE })) |p| {
                self.path_len = @intCast(p.len);
            } else |_| {}
        }
        self.buf = gpa.alloc(u8, BYTES_MAX) catch &.{};
        if (self.buf.len == 0) return;
        // No data dir: nothing is kept, so no fed mark would survive a launch; every workspace
        // asks (kept in memory only, as nothing is saved without a path).
        const read: ?[]const u8 = if (self.path_len > 0) read_file(io, self.path(), self.buf) else "";
        self.len = @intCast(adopt(self.buf, read));
        std.debug.assert(valid(self.buf[0..self.len]));
    }

    // A store for a machine with no record at all (a CI runner with no Dover data dir): nothing
    // marked, nothing allowed, kept in memory only.
    pub fn load_fresh(self: *Store, gpa: std.mem.Allocator) void {
        std.debug.assert(self.buf.len == 0);
        self.path_len = 0;
        self.buf = gpa.alloc(u8, BYTES_MAX) catch &.{};
        if (self.buf.len == 0) return;
        self.len = @intCast(adopt(self.buf, null));
        std.debug.assert(!self.view().fed_all());
    }

    pub fn deinit(self: *Store, gpa: std.mem.Allocator) void {
        if (self.buf.len > 0) gpa.free(self.buf);
        self.* = .{};
    }

    fn path(self: *const Store) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn view(self: *const Store) Consent {
        if (self.buf.len == 0) return nothing_allowed;
        return .{ .bytes = self.buf[0..self.len] };
    }

    // A copy of the view in `a`, for a worker thread that must not read the live buffer. Out of
    // memory, the copy allows nothing.
    pub fn snapshot(self: *const Store, a: std.mem.Allocator) Consent {
        const bytes = a.dupe(u8, self.view().bytes) catch return nothing_allowed;
        std.debug.assert(valid(bytes));
        return .{ .bytes = bytes };
    }

    // Record that the workspace takes requests from elsewhere. Kept even if the sync is left
    // later: what it brought stays in the workspace. The workspace gets its own line even while
    // the "every workspace" mark is there, so a reset of that mark doesn't ungate it.
    pub fn mark_fed(self: *Store, io: std.Io, ws: []const u8) void {
        if (!field_ok(ws, PATH_MAX)) return;
        var line_buf: [PATH_MAX + 4]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "F\t{s}\n", .{ws}) catch return;
        if (self.buf.len == 0) return;
        if (find_line(self.buf[HEADER.len..self.len], line) != null) return;
        if (!self.append(&.{ "F\t", ws, "\n" })) {
            // Approvals all went and marks alone fill the file: every workspace asks, in the
            // room kept for that line; no mark is dropped.
            self.append_fed_all();
        }
        self.save(io);
        std.debug.assert(self.view().fed(ws));
    }

    fn append_fed_all(self: *Store) void {
        if (self.view().fed_all()) return;
        std.debug.assert(self.len + FED_ALL.len < self.buf.len); // the tail kept for it
        @memcpy(self.buf[self.len..][0..FED_ALL.len], FED_ALL);
        self.len += FED_ALL.len;
        self.rev +%= 1;
        std.debug.assert(self.view().fed_all());
    }

    // Allow the file at the resolved path `real` in `scope` for the workspace, on this device.
    pub fn approve(self: *Store, io: std.Io, ws: []const u8, scope: []const u8, real: []const u8) ApproveError!void {
        if (!field_ok(ws, PATH_MAX)) return error.BadWorkspace;
        if (!field_ok(scope, SEND_PREFIX.len + HOST_MAX)) return error.BadPath;
        if (!field_ok(real, PATH_MAX)) return error.BadPath;
        if (self.view().approved(ws, scope, real)) return;
        if (self.buf.len == 0) return error.BadPath;
        if (!self.append(&.{ "A\t", ws, "\t", scope, "\t", real, "\n" })) return error.BadPath;
        self.save(io);
        std.debug.assert(self.view().approved(ws, scope, real));
    }

    // Take back one approval; false when it was already gone. The fields may point into this
    // store's own bytes, so they are copied before the line goes.
    pub fn revoke(self: *Store, io: std.Io, ws: []const u8, scope: []const u8, file: []const u8) bool {
        var line_buf: [PATH_MAX * 2 + SEND_PREFIX.len + HOST_MAX + 8]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "A\t{s}\t{s}\t{s}\n", .{ ws, scope, file }) catch return false;
        if (self.buf.len == 0) return false;
        const at = find_line(self.buf[HEADER.len..self.len], line) orelse return false;
        self.cut(HEADER.len + at, line.len);
        _ = self.revokes.fetchAdd(1, .release);
        self.save(io);
        std.debug.assert(find_line(self.buf[HEADER.len..self.len], line) == null);
        return true;
    }

    // Lift the "every workspace asks" mark an unreadable file left (see adopt). What that file
    // held is unknown, so every workspace on this device (`workspaces`, the registry's ids) gets
    // its own mark first and keeps asking; only workspaces made after the reset start unmarked.
    pub fn reset_unreadable(self: *Store, io: std.Io, workspaces: []const []const u8) void {
        if (self.buf.len == 0) return;
        std.debug.assert(workspaces.len < 1 << 16);
        for (workspaces) |ws| self.mark_fed(io, ws);
        for (workspaces) |ws| {
            var lb: [PATH_MAX + 4]u8 = undefined;
            const line = std.fmt.bufPrint(&lb, "F\t{s}\n", .{ws}) catch continue;
            // A mark that didn't fit leaves the "every workspace" mark in place.
            if (field_ok(ws, PATH_MAX) and find_line(self.buf[HEADER.len..self.len], line) == null) return;
        }
        var guard: u32 = 0;
        while (find_line(self.buf[HEADER.len..self.len], FED_ALL)) |at| : (guard += 1) {
            std.debug.assert(guard < BYTES_MAX);
            self.cut(HEADER.len + at, FED_ALL.len);
        }
        self.save(io);
        std.debug.assert(!self.view().fed_all());
    }

    // Take back every approval; the workspaces stay marked as fed.
    pub fn revoke_all(self: *Store, io: std.Io) void {
        if (self.buf.len == 0) return;
        var guard: u32 = 0;
        while (self.drop_oldest_approval()) : (guard += 1) std.debug.assert(guard < BYTES_MAX);
        self.rev +%= 1;
        _ = self.revokes.fetchAdd(1, .release);
        self.save(io);
        var it = self.view().approvals();
        std.debug.assert(it.next() == null);
    }

    fn cut(self: *Store, at: usize, n: usize) void {
        std.debug.assert(at >= HEADER.len);
        std.debug.assert(at + n <= self.len);
        std.mem.copyForwards(u8, self.buf[at .. self.len - n], self.buf[at + n .. self.len]);
        self.len -= @intCast(n);
        self.rev +%= 1;
    }

    // Append one line, dropping the oldest approvals while it doesn't fit. False if it can't.
    fn append(self: *Store, parts: []const []const u8) bool {
        std.debug.assert(parts.len <= 8);
        var n: usize = 0;
        for (parts) |p| n += p.len;
        std.debug.assert(n > 0);
        // Strictly under the cap: a file that fills the read buffer reads back as cut off.
        // Room is kept at the end for the "every workspace" mark, and approvals may use only
        // what leaves FED_ROOM for workspace marks: those are tiny and never evicted.
        const room = if (parts[0][0] == 'A') self.buf.len - FED_ROOM else self.buf.len - FED_ALL.len - 1;
        var guard: u32 = 0;
        while (self.len + n >= room) : (guard += 1) {
            std.debug.assert(guard < BYTES_MAX);
            if (!self.drop_oldest_approval()) return false;
        }
        var at: usize = self.len;
        for (parts) |p| {
            @memcpy(self.buf[at..][0..p.len], p);
            at += p.len;
        }
        self.len = @intCast(at);
        self.rev +%= 1;
        std.debug.assert(valid(self.buf[0..self.len]));
        return true;
    }

    fn drop_oldest_approval(self: *Store) bool {
        std.debug.assert(self.len >= HEADER.len);
        const body = self.buf[HEADER.len..self.len];
        var start: usize = 0;
        while (start < body.len) { // advances past a newline each turn
            const end = std.mem.indexOfScalarPos(u8, body, start, '\n') orelse return false;
            if (body[start] == 'A') {
                self.cut(HEADER.len + start, end + 1 - start);
                return true;
            }
            start = end + 1;
        }
        return false;
    }

    // Write aside and rename over: a crash leaves the old file whole. Best effort: an approval
    // that can't be written still holds until the app quits.
    fn save(self: *const Store, io: std.Io) void {
        if (self.path_len == 0) return;
        var tmp_buf: [PATH_MAX + 8]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{self.path()}) catch return;
        const cwd = std.Io.Dir.cwd();
        cwd.writeFile(io, .{ .sub_path = tmp, .data = self.buf[0..self.len] }) catch |err| {
            std.log.warn("file consent: write: {s}", .{@errorName(err)});
            return;
        };
        cwd.rename(tmp, cwd, self.path(), io) catch |err| {
            std.log.warn("file consent: rename: {s}", .{@errorName(err)});
            cwd.deleteFile(io, tmp) catch {};
        };
    }
};

// Where the whole line `line` starts in `body`, matched at line starts only.
fn find_line(body: []const u8, line: []const u8) ?usize {
    std.debug.assert(line.len > 0);
    var start: usize = 0;
    while (start < body.len) { // advances past a newline each turn
        const end = std.mem.indexOfScalarPos(u8, body, start, '\n') orelse return null;
        if (std.mem.eql(u8, body[start .. end + 1], line)) return start;
        start = end + 1;
    }
    return null;
}

// The file's bytes in `buf`, or null when there is none. Too long or unreadable reads as corrupt.
fn read_file(io: std.Io, path: []const u8, buf: []u8) ?[]const u8 {
    const bytes = std.Io.Dir.cwd().readFile(io, path, buf) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return "",
    };
    if (bytes.len == buf.len) return ""; // filled to the brim: cut off, so corrupt
    return bytes;
}

// Fill `buf` from what was read (in place) and return its length: an empty store when there was
// no file, the read bytes when they parse, else the fail-closed store.
fn adopt(buf: []u8, read: ?[]const u8) usize {
    std.debug.assert(buf.len == BYTES_MAX);
    const fresh = read == null;
    const bytes = read orelse "";
    if (!fresh and valid(bytes)) {
        if (bytes.ptr != buf.ptr) @memcpy(buf[0..bytes.len], bytes);
        return bytes.len;
    }
    if (!fresh) std.log.warn("file consent: unreadable file, every workspace asks again", .{});
    const out = if (fresh) HEADER else HEADER ++ FED_ALL;
    @memcpy(buf[0..out.len], out);
    return out.len;
}

const testing = std.testing;
const test_dir = @import("test_dir.zig");
const TS = "send:api.example.com:443";

fn test_store(a: std.mem.Allocator, io: std.Io, dir: []const u8) Store {
    std.Io.Dir.cwd().createDirPath(io, dir) catch unreachable;
    var s: Store = .{};
    s.load(a, io, dir);
    return s;
}

test "an approval holds for its workspace and exact path only" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-approve", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = test_store(testing.allocator, io, dir);
    defer s.deinit(testing.allocator);

    try testing.expect(!s.view().fed("ws_a"));
    try testing.expect(!s.view().approved("ws_a", TS, "/home/me/report.csv"));
    try s.approve(io, "ws_a", TS, "/home/me/report.csv");
    try testing.expect(s.view().approved("ws_a", TS, "/home/me/report.csv"));
    try testing.expect(!s.view().approved("ws_b", TS, "/home/me/report.csv")); // another workspace
    try testing.expect(!s.view().approved("ws_a", TS, "/home/me/.ssh/id_rsa")); // another file
    try testing.expect(!s.view().approved("ws_a", TS, "/home/me/report.csv2"));
    try testing.expect(!s.view().approved("ws_a", TS, "/home/me/report"));
    try testing.expect(!s.view().approved("ws", TS, "_a\t/home/me/report.csv"));
    try s.approve(io, "ws_a", TS, "/home/me/report.csv"); // twice is once
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, s.view().bytes, "report.csv"));
    try testing.expectError(error.BadPath, s.approve(io, "ws_a", TS, "/a\nF\t*"));
    try testing.expectError(error.BadPath, s.approve(io, "ws_a", TS, ""));
    try testing.expectError(error.BadWorkspace, s.approve(io, "w\ts", TS, "/x"));
}

test "approvals and fed workspaces survive a reload" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-reload", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    {
        var s = test_store(testing.allocator, io, dir);
        defer s.deinit(testing.allocator);
        s.mark_fed(io, "ws_team");
        try s.approve(io, "ws_team", TS, "/data/upload.png");
    }
    var again = test_store(testing.allocator, io, dir);
    defer again.deinit(testing.allocator);
    try testing.expect(again.view().fed("ws_team"));
    try testing.expect(!again.view().fed("ws_local"));
    try testing.expect(again.view().approved("ws_team", TS, "/data/upload.png"));
}

test "a corrupt file allows nothing and asks in every workspace" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-corrupt", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    std.Io.Dir.cwd().createDirPath(io, dir) catch unreachable;
    var pbuf: [128]u8 = undefined;
    const p = try std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, FILE });
    const bad = HEADER ++ "A\tws_a\t/etc/passwd\nX garbage\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = bad });
    var s = test_store(testing.allocator, io, dir);
    defer s.deinit(testing.allocator);
    try testing.expect(!s.view().approved("ws_a", TS, "/etc/passwd"));
    try testing.expect(s.view().fed("ws_local"));
    // A later approval keeps the fail-closed mark.
    try s.approve(io, "ws_local", TS, "/tmp/x");
    try testing.expect(s.view().fed("ws_other"));
}

test "the file's shape is checked line by line" {
    try testing.expect(valid(HEADER));
    try testing.expect(valid(HEADER ++ "F\tws_a\nA\tws_a\tload\t/x y/z\n"));
    try testing.expect(!valid(HEADER ++ "A\tws_a\t/x y/z\n")); // no scope
    try testing.expect(!valid(""));
    try testing.expect(!valid("dover-file-consent 2\n")); // the format with a wildcard scope
    try testing.expect(!valid(HEADER ++ "A\tws_a\n")); // no path
    try testing.expect(!valid(HEADER ++ "A\tws_a\t\n"));
    try testing.expect(!valid(HEADER ++ "F\tws_a")); // cut off
    try testing.expect(!valid(HEADER ++ "\n"));
}

test "a full store drops its oldest approvals, never a fed mark" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-full", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = test_store(testing.allocator, io, dir);
    defer s.deinit(testing.allocator);
    s.mark_fed(io, "ws_team");
    var path_buf: [600]u8 = undefined;
    @memset(&path_buf, 'p');
    path_buf[0] = '/';
    var i: u32 = 0;
    while (i < 100) : (i += 1) { // 100 x ~610 bytes is about twice the room
        _ = std.fmt.bufPrint(path_buf[1..8], "{d:0>7}", .{i}) catch unreachable;
        try s.approve(io, "ws_team", TS, &path_buf);
    }
    try testing.expect(s.len <= BYTES_MAX);
    try testing.expect(s.view().fed("ws_team"));
    try testing.expect(s.view().approved("ws_team", TS, &path_buf)); // the newest stays
    _ = std.fmt.bufPrint(path_buf[1..8], "{d:0>7}", .{0}) catch unreachable;
    try testing.expect(!s.view().approved("ws_team", TS, &path_buf)); // the oldest went
}

test "no store (allocation failed) allows nothing and treats every workspace as fed" {
    const s: Store = .{};
    try testing.expect(s.view().fed("ws_local"));
    try testing.expect(!s.view().approved("ws_local", TS, "/x"));
}

test "with no data dir every workspace asks, and the store never fills to its read size" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var s: Store = .{};
    s.load(testing.allocator, io, "");
    defer s.deinit(testing.allocator);
    try testing.expect(s.view().fed("ws_local"));
    var path_buf: [900]u8 = undefined;
    @memset(&path_buf, 'q');
    path_buf[0] = '/';
    var i: u32 = 0;
    while (i < 80) : (i += 1) {
        _ = std.fmt.bufPrint(path_buf[1..8], "{d:0>7}", .{i}) catch unreachable;
        try s.approve(io, "ws_local", TS, &path_buf);
        try testing.expect(s.len < BYTES_MAX);
    }
}

test "an approval holds for its scope only" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-scope", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = test_store(testing.allocator, io, dir);
    defer s.deinit(testing.allocator);
    var sb: [SEND_PREFIX.len + HOST_MAX]u8 = undefined;
    try s.approve(io, "ws_a", send_scope(&sb, "api.example.com:443"), "/k.pem");
    try testing.expect(s.view().approved("ws_a", "send:api.example.com:443", "/k.pem"));
    try testing.expect(!s.view().approved("ws_a", "send:evil.example:443", "/k.pem")); // another host
    try testing.expect(!s.view().approved("ws_a", "send:api.example.com:80", "/k.pem")); // another port
    try testing.expect(!s.view().approved("ws_a", SCOPE_LOAD, "/k.pem"));
    try s.approve(io, "ws_a", SCOPE_LOAD, "/api.proto");
    try testing.expect(s.view().approved("ws_a", SCOPE_LOAD, "/api.proto"));
    try testing.expect(!s.view().approved("ws_a", "send:api.example.com:443", "/api.proto")); // load is not send
    try testing.expect(!s.view().approved("ws_a", "*", "/k.pem")); // no wildcard
    try testing.expectError(error.BadPath, s.approve(io, "ws_a", "send:a\tb", "/x"));
}

test "revoking one approval, then all, keeps the fed marks and persists" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-revoke", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    {
        var s = test_store(testing.allocator, io, dir);
        defer s.deinit(testing.allocator);
        s.mark_fed(io, "ws_a");
        try s.approve(io, "ws_a", TS, "/one");
        try s.approve(io, "ws_a", SCOPE_LOAD, "/api.proto");
        try s.approve(io, "ws_b", TS, "/two");
        // Revoke through slices into the store's own bytes, as the Settings list does.
        var it = s.view().approvals();
        const first = it.next().?;
        try testing.expectEqualStrings("/one", first.path);
        try testing.expectEqualStrings("api.example.com:443", scope_host(first.scope).?);
        try testing.expect(s.revoke(io, first.ws, first.scope, "/one"));
        try testing.expect(!s.revoke(io, "ws_a", TS, "/one")); // already gone
        try testing.expect(!s.view().approved("ws_a", TS, "/one"));
        try testing.expect(s.view().approved("ws_b", TS, "/two"));
        try testing.expect(scope_host(SCOPE_LOAD) == null);
    }
    var again = test_store(testing.allocator, io, dir);
    defer again.deinit(testing.allocator);
    try testing.expect(!again.view().approved("ws_a", TS, "/one"));
    try testing.expect(again.view().approved("ws_a", SCOPE_LOAD, "/api.proto"));
    again.revoke_all(io);
    var it = again.view().approvals();
    try testing.expect(it.next() == null);
    try testing.expect(again.view().fed("ws_a"));
}

test "reset lifts the unreadable-file mark and keeps the workspace marks" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-reset", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    std.Io.Dir.cwd().createDirPath(io, dir) catch unreachable;
    var pbuf: [128]u8 = undefined;
    const p = try std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, FILE });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "garbage" });
    var s = test_store(testing.allocator, io, dir);
    defer s.deinit(testing.allocator);
    try testing.expect(s.view().fed_all());
    s.mark_fed(io, "ws_team");
    s.reset_unreadable(io, &.{});
    try testing.expect(!s.view().fed_all());
    try testing.expect(!s.view().fed("ws_local"));
    try testing.expect(s.view().fed("ws_team"));
    const before = s.revokes.load(.acquire);
    try s.approve(io, "ws_team", TS, "/x");
    try testing.expect(s.revoke(io, "ws_team", TS, "/x"));
    try testing.expect(s.revokes.load(.acquire) == before + 1);
}

test "a reset keeps every workspace there now gated; only later ones start unmarked" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-reset-reg", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    std.Io.Dir.cwd().createDirPath(io, dir) catch unreachable;
    var pbuf: [128]u8 = undefined;
    const p = try std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, FILE });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "corrupt, held F\tws_imported once" });
    var s = test_store(testing.allocator, io, dir);
    defer s.deinit(testing.allocator);
    s.reset_unreadable(io, &.{ "ws_imported", "ws_local" });
    try testing.expect(!s.view().fed_all());
    try testing.expect(s.view().fed("ws_imported"));
    try testing.expect(s.view().fed("ws_local"));
    try testing.expect(!s.view().fed("ws_made_later"));
}

test "approvals never crowd out workspace marks; a full store gates everything, dropping none" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-room", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = test_store(testing.allocator, io, dir);
    defer s.deinit(testing.allocator);
    var path_buf: [900]u8 = undefined;
    @memset(&path_buf, 'z');
    path_buf[0] = '/';
    var i: u32 = 0;
    while (i < 60) : (i += 1) {
        _ = std.fmt.bufPrint(path_buf[1..8], "{d:0>7}", .{i}) catch unreachable;
        try s.approve(io, "ws_a", TS, &path_buf);
    }
    try testing.expect(s.len < BYTES_MAX - FED_ROOM);
    // Workspace marks until even the kept room is gone.
    var ws_buf: [64]u8 = undefined;
    @memset(&ws_buf, 'w');
    i = 0;
    while (i < 600) : (i += 1) {
        _ = std.fmt.bufPrint(ws_buf[0..8], "{d:0>8}", .{i}) catch unreachable;
        s.mark_fed(io, &ws_buf);
    }
    _ = std.fmt.bufPrint(ws_buf[0..8], "{d:0>8}", .{0}) catch unreachable;
    try testing.expect(std.mem.indexOf(u8, s.view().bytes, &ws_buf) != null); // the first mark stayed
    try testing.expect(s.view().fed_all());
    try testing.expect(s.len < BYTES_MAX);
}

test "a full store of approvals still takes a mark for every workspace Dover keeps" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(io, "dover-consent-every-ws", &dirbuf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = test_store(testing.allocator, io, dir);
    defer s.deinit(testing.allocator);
    // Short lines fill the store to within one mark of the approvals' cap.
    var path_buf: [8]u8 = undefined;
    path_buf[0] = '/';
    const line_len = "A\t".len + "ws_a".len + 1 + TS.len + 1 + path_buf.len + 1;
    var i: u32 = 0;
    while (i < 1000) : (i += 1) {
        _ = std.fmt.bufPrint(path_buf[1..8], "{d:0>7}", .{i}) catch unreachable;
        try s.approve(io, "ws_a", TS, &path_buf);
    }
    try testing.expect(s.len + line_len >= BYTES_MAX - FED_ROOM);
    var it = s.view().approvals();
    var before: u32 = 0;
    while (it.next()) |_| before += 1;
    var ws_buf: [workspace_registry.ID_MAX]u8 = undefined;
    @memset(&ws_buf, 'w');
    i = 0;
    while (i < workspace_registry.MAX) : (i += 1) {
        _ = std.fmt.bufPrint(ws_buf[0..8], "{d:0>8}", .{i}) catch unreachable;
        s.mark_fed(io, &ws_buf);
        try testing.expect(s.view().fed(&ws_buf));
    }
    try testing.expect(!s.view().fed_all());
    var after: u32 = 0;
    it = s.view().approvals();
    while (it.next()) |_| after += 1;
    try testing.expectEqual(before, after); // no approval went to make room
}
