const std = @import("std");
const builtin = @import("builtin");
const crypt = @import("crypt.zig");
const Sys = @import("../platform/sys.zig").Sys;
const ResponseRecord = @import("../model/ResponseRecord.zig");

// The last response of each request, kept across a restart, one file per request under
// `<cache>/responses/<ws>/`: the platform's cache folder, which roams and backs up nowhere, and
// outside every workspace folder, so no sync, export or git ever sees them. Each is sealed with
// a key of its own (`derive`) that needs both this device's key and the workspace's variables
// key, under a frame of its own whose authenticated header names the workspace and request.

pub const Key = [crypt.KEY_LEN]u8;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
const MAGIC = "DVRS";
const HEAD_LEN = MAGIC.len + 1 + Aead.nonce_length;
const INFO = "dover-responses-v1";
pub const BODY_KEEP: usize = 1 << 20; // a larger body keeps its metadata only
pub const WS_CAP: u64 = 50 << 20; // past this, a workspace's oldest files go first
const VERSION: u8 = 2;
const EXT = ".resp";
pub const DIR = "responses";
const NAME_LEN = 16; // hex of a 64-bit hash

// What a file holds, before sealing. `rec.body_text` travels as `body` in base64, since a body
// need not be text.
const Envelope = struct {
    v: u8,
    body: []const u8 = "",
    body_dropped: bool = false,
    rec: ResponseRecord,
};

pub const Loaded = struct {
    rec: *ResponseRecord,
    arena: *std.heap.ArenaAllocator, // backed by a zeroing allocator, see `zeroing`
    body_dropped: bool,
};

// The sealing key: a teammate holding the variables key lacks this device's, and a device
// removed from a team lacks the team's, so neither opens a file on its own.
pub fn derive(device: Key, vars: Key) Key {
    std.debug.assert(device.len == vars.len);
    const prk = Hkdf.extract(&vars, &device);
    var out: Key = undefined;
    Hkdf.expand(&out, INFO, prk);
    std.debug.assert(!std.mem.eql(u8, &out, &device));
    return out;
}

// The header and the names it stands for, authenticated with the ciphertext, so a file moved
// under another workspace's or request's name never opens as theirs.
fn ad_into(buf: []u8, head: []const u8, ws: []const u8, rid: []const u8) ![]const u8 {
    std.debug.assert(head.len == HEAD_LEN);
    return std.fmt.bufPrint(buf, "{s}{d}:{s}{d}:{s}", .{ head, ws.len, ws, rid.len, rid });
}

fn seal(a: std.mem.Allocator, io: std.Io, key: Key, ws: []const u8, rid: []const u8, plain: []const u8) ![]u8 {
    const out = try a.alloc(u8, HEAD_LEN + plain.len + Aead.tag_length);
    @memcpy(out[0..MAGIC.len], MAGIC);
    out[MAGIC.len] = VERSION;
    io.random(out[MAGIC.len + 1 .. HEAD_LEN]);
    var adb: [HEAD_LEN + 2 * 300]u8 = undefined;
    const ad = try ad_into(&adb, out[0..HEAD_LEN], ws, rid);
    const nonce = out[MAGIC.len + 1 ..][0..Aead.nonce_length].*;
    const tag = out[out.len - Aead.tag_length ..][0..Aead.tag_length];
    Aead.encrypt(out[HEAD_LEN .. out.len - Aead.tag_length], tag, plain, ad, nonce, key);
    return out;
}

fn open(a: std.mem.Allocator, key: Key, ws: []const u8, rid: []const u8, framed: []const u8) ![]u8 {
    if (framed.len < HEAD_LEN + Aead.tag_length) return error.BadFormat;
    if (!std.mem.eql(u8, framed[0..MAGIC.len], MAGIC) or framed[MAGIC.len] != VERSION) return error.BadFormat;
    var adb: [HEAD_LEN + 2 * 300]u8 = undefined;
    const ad = ad_into(&adb, framed[0..HEAD_LEN], ws, rid) catch return error.BadFormat;
    const nonce = framed[MAGIC.len + 1 ..][0..Aead.nonce_length].*;
    const tag = framed[framed.len - Aead.tag_length ..][0..Aead.tag_length].*;
    const ct = framed[HEAD_LEN .. framed.len - Aead.tag_length];
    const plain = try a.alloc(u8, ct.len);
    Aead.decrypt(plain, ct, tag, ad, nonce, key) catch return error.AuthFailed;
    return plain;
}

// A loaded response may hold secrets: what backs its arena is wiped as it is given back.
var zeroing: crypt.Zeroing = undefined;
var zeroing_set = false;

// Set once at startup, before any send's worker can ask for it.
pub fn init_wiping(gpa: std.mem.Allocator) void {
    _ = wiping(gpa);
}

// The allocator a response's arena takes, so a body's bytes are wiped as the arena goes. Only
// the arena: the buffers a body is read and decompressed through are not.
pub fn wiping(gpa: std.mem.Allocator) std.mem.Allocator {
    if (!zeroing_set) {
        zeroing = .{ .child = gpa };
        zeroing_set = true;
    }
    std.debug.assert(zeroing_set);
    return zeroing.allocator();
}

fn hex(buf: *[NAME_LEN]u8, s: []const u8) []const u8 {
    std.debug.assert(s.len > 0);
    const h = std.hash.Wyhash.hash(0x7265_7370, s);
    const out = std.fmt.bufPrint(buf, "{x:0>16}", .{h}) catch unreachable;
    std.debug.assert(out.len == NAME_LEN);
    return out;
}

fn ws_dir(buf: []u8, base: []const u8, ws: []const u8) ![]const u8 {
    var hb: [NAME_LEN]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/" ++ DIR ++ "/{s}", .{ base, hex(&hb, ws) });
}

fn file_path(buf: []u8, base: []const u8, ws: []const u8, rid: []const u8) ![]const u8 {
    var wb: [NAME_LEN]u8 = undefined;
    var rb: [NAME_LEN]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/" ++ DIR ++ "/{s}/{s}" ++ EXT, .{ base, hex(&wb, ws), hex(&rb, rid) });
}

const TRIM_EVERY = 16; // a workspace may run past its cap by at most this many bodies
var saves: u32 = 0;

// Keep `rec` as `rid`'s last response in `ws`. Best effort: a failure leaves the previous file.
pub fn save(sys: Sys, base: []const u8, key: Key, ws: []const u8, rid: []const u8, rec: *const ResponseRecord) void {
    if (base.len == 0 or ws.len == 0 or rid.len == 0) return;
    std.debug.assert(rec.status_code < 1000);
    save_impl(sys, base, key, ws, rid, rec) catch |e| {
        std.log.warn("responses: couldn't keep a response: {s}", .{@errorName(e)});
        return;
    };
    if (saves % TRIM_EVERY == 0) trim(sys, base, ws, WS_CAP);
    saves +%= 1;
}

fn save_impl(sys: Sys, base: []const u8, key: Key, ws: []const u8, rid: []const u8, rec: *const ResponseRecord) !void {
    var arena = std.heap.ArenaAllocator.init(wiping(sys.gpa));
    defer arena.deinit();
    const a = arena.allocator();
    const keep = rec.body_text.len <= BODY_KEEP;
    var bare = rec.*;
    bare.body_text = "";
    const b64 = std.base64.standard.Encoder;
    const body = if (keep) try a.alloc(u8, b64.calcSize(rec.body_text.len)) else "";
    if (keep) _ = b64.encode(@constCast(body), rec.body_text);
    const env: Envelope = .{ .v = VERSION, .body = body, .body_dropped = !keep, .rec = bare };
    const plain = try std.json.Stringify.valueAlloc(a, env, .{});
    const framed = try seal(a, sys.io, key, ws, rid, plain);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try file_path(&pb, base, ws, rid);
    var db: [std.fs.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.cwd().createDirPathStatus(sys.io, try ws_dir(&db, base, ws), owner_dir);
    try write_atomic(sys, p, framed);
}

const owner_file: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
const owner_dir: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);

fn write_atomic(sys: Sys, p: []const u8, data: []const u8) !void {
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{p});
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(sys.io, .{ .sub_path = tmp, .data = data, .flags = .{ .permissions = owner_file } });
    cwd.rename(tmp, cwd, p, sys.io) catch |e| {
        cwd.deleteFile(sys.io, tmp) catch {};
        return e;
    };
}

// `rid`'s kept response in `ws`, or null. A file that is no sealed frame of this format, or
// whose opened text isn't one, is removed: it can never be read. One that this key doesn't
// open stays: the key may be the wrong one for now (a workspace's variables key that hasn't
// arrived), and the next save, the sweep or the cap replaces it otherwise.
pub fn load(sys: Sys, base: []const u8, key: Key, ws: []const u8, rid: []const u8) ?Loaded {
    if (base.len == 0 or ws.len == 0 or rid.len == 0) return null;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = file_path(&pb, base, ws, rid) catch return null;
    const framed = std.Io.Dir.cwd().readFileAlloc(sys.io, p, sys.gpa, .limited(BODY_KEEP * 2 + (1 << 20))) catch return null;
    defer sys.gpa.free(framed);
    const ar = sys.gpa.create(std.heap.ArenaAllocator) catch return null;
    ar.* = .init(wiping(sys.gpa));
    const got = open_into(ar.allocator(), key, framed, ws, rid) catch |e| {
        ar.deinit();
        sys.gpa.destroy(ar);
        if (e != error.OutOfMemory and e != error.AuthFailed) std.Io.Dir.cwd().deleteFile(sys.io, p) catch {};
        return null;
    };
    std.debug.assert(got.rec.status_code < 1000);
    return .{ .rec = got.rec, .arena = ar, .body_dropped = got.dropped };
}

const Opened = struct { rec: *ResponseRecord, dropped: bool };

fn open_into(a: std.mem.Allocator, key: Key, framed: []const u8, ws: []const u8, rid: []const u8) !Opened {
    const plain = try open(a, key, ws, rid, framed);
    const env = try std.json.parseFromSliceLeaky(Envelope, a, plain, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    if (env.v != VERSION) return error.BadFormat;
    if (env.rec.status_code >= 1000) return error.BadFormat;
    const rec = try a.create(ResponseRecord);
    rec.* = env.rec;
    const b64 = std.base64.standard.Decoder;
    const body = try a.alloc(u8, try b64.calcSizeForSlice(env.body));
    try b64.decode(body, env.body);
    rec.body_text = body;
    std.debug.assert(rec.body_text.len <= BODY_KEEP);
    return .{ .rec = rec, .dropped = env.body_dropped };
}

// Drop `rid`'s kept response in `ws`.
pub fn forget(sys: Sys, base: []const u8, ws: []const u8, rid: []const u8) void {
    if (base.len == 0 or ws.len == 0 or rid.len == 0) return;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = file_path(&pb, base, ws, rid) catch return;
    remove_file(sys, p);
}

// A plain delete: the bytes are sealed, and an overwrite promises nothing on a copy-on-write
// file system or an SSD.
fn remove_file(sys: Sys, p: []const u8) void {
    std.Io.Dir.cwd().deleteFile(sys.io, p) catch {};
}

// Every kept response of `ws`, as when the workspace goes.
pub fn forget_workspace(sys: Sys, base: []const u8, ws: []const u8) void {
    if (base.len == 0 or ws.len == 0) return;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const d = ws_dir(&db, base, ws) catch return;
    remove_dir(sys, d);
}

// Every kept response on this device ("Clear saved responses", or keeping them turned off).
pub fn clear_all(sys: Sys, base: []const u8) void {
    if (base.len == 0) return;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    remove_dir(sys, std.fmt.bufPrint(&db, "{s}/" ++ DIR, .{base}) catch return);
}

fn remove_dir(sys: Sys, dir: []const u8) void {
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
}

// Drop the kept responses of requests `ws` no longer has (deleted here, or by a sync).
pub fn sweep(sys: Sys, base: []const u8, ws: []const u8, ctx: anytype, comptime has: fn (@TypeOf(ctx), []const u8) bool) void {
    if (base.len == 0 or ws.len == 0) return;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = ws_dir(&db, base, ws) catch return;
    var d = std.Io.Dir.cwd().openDir(sys.io, dir, .{ .iterate = true }) catch return;
    defer d.close(sys.io);
    var it = d.iterate();
    while (it.next(sys.io) catch null) |e| {
        if (e.kind != .file) continue;
        const kept = std.mem.endsWith(u8, e.name, EXT) and e.name.len == NAME_LEN + EXT.len;
        if (kept and has(ctx, e.name[0..NAME_LEN])) continue;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        remove_file(sys, std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, e.name }) catch continue);
    }
}

// The file name a request's response is kept under, for `sweep`'s callback to match.
pub fn name_of(buf: *[NAME_LEN]u8, rid: []const u8) []const u8 {
    return hex(buf, rid);
}

const TRIM_MAX = 512;

// Past `cap` bytes, remove `ws`'s least recently written files until it fits.
fn trim(sys: Sys, base: []const u8, ws: []const u8, cap: u64) void {
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = ws_dir(&db, base, ws) catch return;
    var d = std.Io.Dir.cwd().openDir(sys.io, dir, .{ .iterate = true }) catch return;
    defer d.close(sys.io);
    const File = struct { name: [NAME_LEN + EXT.len]u8, size: u64, at: i96 };
    var files: [TRIM_MAX]File = undefined;
    var n: usize = 0;
    var total: u64 = 0;
    var it = d.iterate();
    while (it.next(sys.io) catch null) |e| {
        if (e.kind != .file or e.name.len != NAME_LEN + EXT.len or n == TRIM_MAX) continue;
        const st = d.statFile(sys.io, e.name, .{}) catch continue;
        files[n] = .{ .name = undefined, .size = st.size, .at = st.mtime.nanoseconds };
        @memcpy(&files[n].name, e.name);
        total += st.size;
        n += 1;
    }
    std.mem.sort(File, files[0..n], {}, struct {
        fn older(_: void, l: File, r: File) bool {
            return l.at < r.at;
        }
    }.older);
    var i: usize = 0;
    while (total > cap and i < n) : (i += 1) {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        remove_file(sys, std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, files[i].name }) catch continue);
        total -= files[i].size;
    }
    std.debug.assert(i <= n);
}

const testing = std.testing;
const test_dir = @import("test_dir.zig");

fn test_sys() Sys {
    return .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
}

fn free_loaded(l: Loaded) void {
    l.arena.deinit();
    testing.allocator.destroy(l.arena);
}

fn exists(sys: Sys, p: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(sys.io, p, .{}) catch return false;
    return true;
}

const K1: Key = @splat(1);
const K2: Key = @splat(2);

test "a response comes back after a restart, sealed, and only as the request it was kept for" {
    const sys = test_sys();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-resp-a", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    const hdrs = [_]ResponseRecord.Header{.{ .key = "Content-Type", .value = "image/png" }};
    const rec: ResponseRecord = .{ .status_code = 200, .status_text = "OK", .duration_ms = 12, .size_bytes = 4, .headers = &hdrs, .body_text = "\x89PNG\x00\xff token=s3cret", .sent_at = 77 };
    save(sys, dir, K1, "ws_a", "req-1", &rec);

    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try file_path(&pb, dir, "ws_a", "req-1");
    const raw = try std.Io.Dir.cwd().readFileAlloc(sys.io, p, testing.allocator, .unlimited);
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "s3cret") == null); // sealed on disk

    const got = load(sys, dir, K1, "ws_a", "req-1").?;
    defer free_loaded(got);
    try testing.expectEqualStrings(rec.body_text, got.rec.body_text);
    try testing.expectEqual(@as(u16, 200), got.rec.status_code);
    try testing.expectEqual(@as(i64, 77), got.rec.sent_at);
    try testing.expectEqualStrings("image/png", got.rec.headers[0].value);
    try testing.expect(!got.body_dropped);

    try testing.expect(load(sys, dir, K1, "ws_b", "req-1") == null); // another workspace's
    try testing.expect(exists(sys, p));
}

test "a file another key sealed stays for its own key, a malformed one is removed, and a body over the cap keeps only its metadata" {
    const sys = test_sys();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-resp-b", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    const rec: ResponseRecord = .{ .status_code = 200, .status_text = "OK", .duration_ms = 1, .size_bytes = 1, .body_text = "x" };
    save(sys, dir, K1, "ws", "r", &rec);
    try testing.expect(load(sys, dir, K2, "ws", "r") == null); // another key: not read, not lost
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(exists(sys, try file_path(&pb, dir, "ws", "r")));
    const back = load(sys, dir, K1, "ws", "r").?;
    try testing.expectEqualStrings("x", back.rec.body_text);
    free_loaded(back);

    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = try file_path(&pb, dir, "ws", "r"), .data = "DVRS\x03 a later format" });
    try testing.expect(load(sys, dir, K1, "ws", "r") == null);
    try testing.expect(!exists(sys, try file_path(&pb, dir, "ws", "r")));

    const big = try testing.allocator.alloc(u8, BODY_KEEP + 1);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const large: ResponseRecord = .{ .status_code = 201, .status_text = "Created", .duration_ms = 1, .size_bytes = big.len, .body_text = big };
    save(sys, dir, K1, "ws", "big", &large);
    const got = load(sys, dir, K1, "ws", "big").?;
    defer free_loaded(got);
    try testing.expect(got.body_dropped);
    try testing.expectEqual(@as(usize, 0), got.rec.body_text.len);
    try testing.expectEqual(@as(u64, big.len), got.rec.size_bytes);
}

const Has = struct {
    keep: []const u8,
    fn has(self: *const Has, name: []const u8) bool {
        var b: [NAME_LEN]u8 = undefined;
        return std.mem.eql(u8, name, name_of(&b, self.keep));
    }
};

test "the oldest go past the cap, a deleted request's and a workspace's go with them, and clear leaves nothing" {
    const sys = test_sys();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-resp-c", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    const rec: ResponseRecord = .{ .status_code = 200, .status_text = "OK", .duration_ms = 1, .size_bytes = 1, .body_text = "body" };
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "r1", "r2", "r3" }) |rid| {
        save(sys, dir, K1, "ws", rid, &rec);
        const p = try file_path(&pb, dir, "ws", rid);
        const at: std.Io.Timestamp = .{ .nanoseconds = @as(i96, rid[1]) * std.time.ns_per_s };
        // Through the open file: std has no by-path call on Windows.
        const f = try std.Io.Dir.cwd().openFile(sys.io, p, .{ .mode = .read_write });
        defer f.close(sys.io);
        try f.setTimestamps(sys.io, .{ .access_timestamp = .{ .new = at }, .modify_timestamp = .{ .new = at } });
    }
    const one = (try std.Io.Dir.cwd().statFile(sys.io, try file_path(&pb, dir, "ws", "r1"), .{})).size;
    trim(sys, dir, "ws", one * 2);
    try testing.expect(!exists(sys, try file_path(&pb, dir, "ws", "r1"))); // the oldest
    try testing.expect(exists(sys, try file_path(&pb, dir, "ws", "r3")));

    const h: Has = .{ .keep = "r3" };
    sweep(sys, dir, "ws", &h, Has.has);
    try testing.expect(!exists(sys, try file_path(&pb, dir, "ws", "r2")));
    try testing.expect(exists(sys, try file_path(&pb, dir, "ws", "r3")));

    save(sys, dir, K1, "other", "r9", &rec);
    forget_workspace(sys, dir, "ws");
    try testing.expect(!exists(sys, try file_path(&pb, dir, "ws", "r3")));
    try testing.expect(exists(sys, try file_path(&pb, dir, "other", "r9")));
    clear_all(sys, dir);
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(!exists(sys, try std.fmt.bufPrint(&rb, "{s}/" ++ DIR, .{dir})));
}

test "the key needs both this device's key and the variables key, and the frame is its own" {
    const sys = test_sys();
    const d1: Key = @splat(3);
    const d2: Key = @splat(4);
    const k = derive(d1, K1);
    try testing.expect(!std.mem.eql(u8, &k, &derive(d2, K1))); // a teammate: same team key
    try testing.expect(!std.mem.eql(u8, &k, &derive(d1, K2))); // a removed device: old team key
    try testing.expect(!std.mem.eql(u8, &k, &K1));
    try testing.expectEqualSlices(u8, &k, &derive(d1, K1));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const framed = try seal(a, sys.io, k, "ws", "r", "plain");
    try testing.expect(std.mem.startsWith(u8, framed, MAGIC));
    try testing.expect(!std.mem.startsWith(u8, framed, "DVAR")); // not the variables file's frame
    try testing.expectError(error.BadFormat, crypt.open(a, k, framed)); // never opens as the vars file
    try testing.expectEqualStrings("plain", try open(a, k, "ws", "r", framed));
    try testing.expectError(error.AuthFailed, open(a, k, "wz", "r", framed));
    try testing.expectError(error.AuthFailed, open(a, k, "ws", "q", framed));
    try testing.expectError(error.AuthFailed, open(a, k, "w", "sr", framed)); // the split is part of it
    var bent = try a.dupe(u8, framed);
    bent[MAGIC.len + 1] ^= 1; // the nonce is in the authenticated header
    try testing.expectError(error.AuthFailed, open(a, k, "ws", "r", bent));
}

test "kept files are the owner's alone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const sys = test_sys();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-resp-d", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    const rec: ResponseRecord = .{ .status_code = 200, .status_text = "OK", .duration_ms = 1, .size_bytes = 1, .body_text = "x" };
    save(sys, dir, K1, "ws", "r", &rec);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const f = try std.Io.Dir.cwd().statFile(sys.io, try file_path(&pb, dir, "ws", "r"), .{});
    try testing.expectEqual(@as(u32, 0o600), f.permissions.toMode() & 0o777);
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const d = try std.Io.Dir.cwd().statFile(sys.io, try ws_dir(&db, dir, "ws"), .{});
    try testing.expectEqual(@as(u32, 0o700), d.permissions.toMode() & 0o777);
}
