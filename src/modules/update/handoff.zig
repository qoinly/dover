const std = @import("std");
const builtin = @import("builtin");
const crypt = @import("../../store/crypt.zig");
const Sys = @import("../../platform/sys.zig").Sys;

// The hub sign-in a Community build hands to the build it upgrades to, so the person signs in
// once: the one-time code and PKCE verifier /v1/upgrade/link gave, sealed under the machine key
// and bound to the version they are for. The upgraded build reads them at its first start and
// drops the file once the hub has answered; the Community build drops it when the upgrade ends any
// other way. The code is useless without the verifier, and the hub accepts it only to sign in a
// device.

pub const FILE = "handoff.enc";
pub const CODE_MAX = 256;
pub const VERIFIER_LEN = 43;
const CONTEXT = "dover handoff v1\n";
const SEALED_MAX = 1024;

pub const Handoff = struct {
    code_buf: [CODE_MAX]u8 = undefined,
    code_len: usize = 0,
    verifier: [VERIFIER_LEN]u8 = undefined,

    pub fn code(h: *const Handoff) []const u8 {
        std.debug.assert(h.code_len <= CODE_MAX);
        return h.code_buf[0..h.code_len];
    }

    pub fn wipe(h: *Handoff) void {
        std.crypto.secureZero(u8, &h.code_buf);
        std.crypto.secureZero(u8, &h.verifier);
        h.code_len = 0;
    }
};

fn url_safe(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
}

pub fn valid_code(c: []const u8) bool {
    if (c.len == 0 or c.len > CODE_MAX) return false;
    for (c) |ch| if (!url_safe(ch)) return false;
    return true;
}

fn path(buf: []u8, data_dir: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ data_dir, FILE }) catch null;
}

fn context(buf: []u8, version: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, CONTEXT ++ "{s}", .{version}) catch null;
}

// Written atomically and readable by this user only. False when it couldn't be: the person then
// signs in again at the first start, as before.
pub fn save(sys: Sys, data_dir: []const u8, key: [crypt.KEY_LEN]u8, h: *const Handoff, version: []const u8) bool {
    if (!valid_code(h.code())) return false;
    var plain: [CODE_MAX + 1 + VERIFIER_LEN]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);
    const text = std.fmt.bufPrint(&plain, "{s}\n{s}", .{ h.code(), &h.verifier }) catch return false;
    var cb: [64]u8 = undefined;
    const ctx = context(&cb, version) orelse return false;
    var mem: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    defer std.crypto.secureZero(u8, &mem);
    const sealed = crypt.seal_bound(fba.allocator(), sys.io, key, text, ctx) catch return false;
    var pb: [1024]u8 = undefined;
    const p = path(&pb, data_dir) orelse return false;
    var tb: [1024]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tb, "{s}.tmp", .{p}) catch return false;
    const cwd = std.Io.Dir.cwd();
    cwd.writeFile(sys.io, .{ .sub_path = tmp, .data = sealed, .flags = .{
        .permissions = if (comptime builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    } }) catch return false;
    cwd.rename(tmp, cwd, p, sys.io) catch {
        cwd.deleteFile(sys.io, tmp) catch {};
        return false;
    };
    return true;
}

pub const Found = enum { none, ok, unreadable };

// The handoff for `version`, if one was left. Leaves the file: drop it once the hub has answered,
// so a start without network keeps it for the next. `unreadable` is a file that will never open
// here (another version, another key, damage): drop it.
pub fn take(sys: Sys, data_dir: []const u8, key: [crypt.KEY_LEN]u8, version: []const u8, out: *Handoff) Found {
    var pb: [1024]u8 = undefined;
    const p = path(&pb, data_dir) orelse return .none;
    var raw: [SEALED_MAX]u8 = undefined;
    defer std.crypto.secureZero(u8, &raw);
    const sealed = std.Io.Dir.cwd().readFile(sys.io, p, &raw) catch |err| return if (err == error.FileNotFound) .none else .unreadable;
    return if (open_into(sealed, key, version, out)) .ok else .unreadable;
}

fn open_into(sealed: []const u8, key: [crypt.KEY_LEN]u8, version: []const u8, out: *Handoff) bool {
    var cb: [64]u8 = undefined;
    const ctx = context(&cb, version) orelse return false;
    var mem: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    defer std.crypto.secureZero(u8, &mem);
    const plain = crypt.open_bound(fba.allocator(), key, sealed, ctx) catch return false;
    const nl = std.mem.indexOfScalar(u8, plain, '\n') orelse return false;
    const code = plain[0..nl];
    const verifier = plain[nl + 1 ..];
    if (!valid_code(code) or verifier.len != VERIFIER_LEN) return false;
    for (verifier) |c| if (!url_safe(c)) return false;
    @memcpy(out.code_buf[0..code.len], code);
    out.code_len = code.len;
    @memcpy(&out.verifier, verifier);
    return true;
}

pub fn drop(sys: Sys, data_dir: []const u8) void {
    var pb: [1024]u8 = undefined;
    const p = path(&pb, data_dir) orelse return;
    std.Io.Dir.cwd().deleteFile(sys.io, p) catch {};
}

const testing = std.testing;
const test_dir = @import("../../store/test_dir.zig");

test "a handoff opens for the version it was saved for, and not for another" {
    const io = testing.io;
    var b: [128]u8 = undefined;
    const dir = test_dir.path(io, "handoff", &b);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const sys: Sys = .{ .gpa = testing.allocator, .io = io, .env = .empty };
    const key: [crypt.KEY_LEN]u8 = @splat(3);
    var h: Handoff = .{};
    const code = "dvc_abc-123";
    @memcpy(h.code_buf[0..code.len], code);
    h.code_len = code.len;
    h.verifier = @splat('v');
    try testing.expect(save(sys, dir, key, &h, "2.1.0"));
    var got: Handoff = .{};
    try testing.expectEqual(Found.ok, take(sys, dir, key, "2.1.0", &got));
    try testing.expectEqualStrings(code, got.code());
    try testing.expectEqualSlices(u8, &h.verifier, &got.verifier);
    try testing.expectEqual(Found.unreadable, take(sys, dir, key, "2.1.1", &got));
    const other: [crypt.KEY_LEN]u8 = @splat(4);
    try testing.expectEqual(Found.unreadable, take(sys, dir, other, "2.1.0", &got));
    drop(sys, dir);
    try testing.expectEqual(Found.none, take(sys, dir, key, "2.1.0", &got));
    drop(sys, dir); // nothing left: still fine
    h.code_len = 0;
    try testing.expect(!save(sys, dir, key, &h, "2.1.0"));
}
