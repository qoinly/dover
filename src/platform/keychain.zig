const std = @import("std");
const builtin = @import("builtin");
const Sys = @import("sys.zig").Sys;
const paths = @import("paths.zig");

pub const KEY_LEN = 32;

// Where the desktop keeps the variable-store key: the macOS keychain service and the Linux
// Secret Service schema. It is the app id, so a dev build keeps a key of its own. Dover Legacy
// uses "dover", so neither one touches the other's.
pub const SERVICE: [:0]const u8 = std.fmt.comptimePrint("{s}", .{paths.APP_ID});
// Every build before 2.0 used this one.
pub const PREVIOUS_SERVICE: [:0]const u8 = "app.dover";

// The key under SERVICE; else the one a pre-2.0 build kept under PREVIOUS_SERVICE, copied to
// SERVICE; else null, for the caller to make one. The old item stays: a secret is never deleted
// on the user's behalf. `backend` reads and writes one service:
//   read(service) !?[KEY_LEN]u8, write(service, key) !void (error.DuplicateItem when taken).
pub fn find_or_adopt(backend: anytype) !?[KEY_LEN]u8 {
    if (try backend.read(SERVICE)) |k| return k;
    const old = (try backend.read(PREVIOUS_SERVICE)) orelse return null;
    backend.write(SERVICE, old) catch |e| {
        // Another instance copied it first.
        if (@as(anyerror, e) == error.DuplicateItem) return (try backend.read(SERVICE)) orelse error.KeychainUnavailable;
        // The old key still opens the variables, so use it now and copy it next time.
        std.log.warn("keychain: can't copy the key to {s}: {s}", .{ SERVICE, @errorName(e) });
        return old;
    };
    std.log.info("keychain: copied the variable-store key from {s} to {s}; the old item stays", .{ PREVIOUS_SERVICE, SERVICE });
    return old;
}

// The master-key source for the encrypted variable store. One real backend per build plus a
// fake for tests, so a tagged union rather than a vtable.
pub const Keychain = union(enum) {
    system,
    fake: *Fake,
    provided: [KEY_LEN]u8, // a caller-supplied 32-byte key (held elsewhere, not by the OS keychain)

    pub fn get_or_create_key(self: Keychain, sys: Sys) ![KEY_LEN]u8 {
        return switch (self) {
            .system => system_get_or_create_key(sys),
            .fake => |f| f.get_or_create_key(sys),
            .provided => |k| k,
        };
    }
};

// In-memory keychain for tests: never touches the OS. Holds one key for the
// process; reuse the same Fake across VarStore opens to simulate a stable machine.
pub const Fake = struct {
    key: ?[KEY_LEN]u8 = null,

    pub fn get_or_create_key(self: *Fake, sys: Sys) ![KEY_LEN]u8 {
        if (self.key) |k| return k;
        var k: [KEY_LEN]u8 = undefined;
        sys.io.random(&k);
        self.key = k;
        return k;
    }
};

// Comptime-dispatched per OS. Non-target branches are pruned before analysis, so
// the macOS/Windows backends never break a Linux build (and vice versa).
fn system_get_or_create_key(sys: Sys) ![KEY_LEN]u8 {
    if (comptime dev_keyfile) {
        if (try dev_file_key(sys)) |k| return k;
    }
    return switch (builtin.os.tag) {
        // Android has no secret-service (os.tag reads .linux); the master key is sealed
        // by the AndroidKeyStore through napi.secure instead.
        .linux => if (builtin.abi == .android)
            mobile_get_or_create_key()
        else
            @import("linux/keychain.zig").get_or_create_key(sys),
        .macos => @import("macos/keychain.zig").get_or_create_key(sys),
        .ios => mobile_get_or_create_key(),
        .windows => @import("windows/keychain.zig").get_or_create_key(sys),
        else => error.KeychainUnavailable,
    };
}

// The secure store's alias for the master key on phones.
const MOBILE_ALIAS = "vars-master-key";

// Phones: the 32-byte master key from napi.secure (Android: sealed by an AndroidKeyStore
// key; iOS: the keychain, this device only), created once and stable across launches.
// Analyzed only on the phone builds, so the facade never resolves on desktop. Unavailable (vars stay off) when the secure
// store can't provide a key; KeyLost when it kept one that can't be read back.
fn mobile_get_or_create_key() ![KEY_LEN]u8 {
    const zigui = @import("zigui");
    var k: [KEY_LEN]u8 = undefined;
    return switch (zigui.napi.secure.get_key(MOBILE_ALIAS, &k)) {
        .ok => k,
        .lost => error.KeyLost,
        .unavailable => error.KeychainUnavailable,
    };
}

// Whether this build can replace a lost master key (phones; the desktop keychains never
// report one lost).
pub const can_reset = builtin.abi == .android or builtin.os.tag == .ios;

// Replaces a lost phone master key with a fresh one. Whatever the old key sealed stays sealed
// under it: only after the user agreed to start over.
pub fn reset_system_key() ![KEY_LEN]u8 {
    if (comptime !can_reset) return error.KeychainUnavailable;
    const zigui = @import("zigui");
    var k: [KEY_LEN]u8 = undefined;
    if (!zigui.napi.secure.reset_key(MOBILE_ALIAS, &k)) return error.KeychainUnavailable;
    return k;
}

// Dev desktop builds only (Debug, or any optimize mode with -Ddev_tools): with DOVER_HOME and
// DOVER_DEV_KEYFILE=1 set, the master key lives in <DOVER_HOME>/dev-master.key (owner-only)
// instead of the OS keychain. Each rebuild is a new binary to macOS, so its keychain asks for the
// password again; a test instance under its own DOVER_HOME can run unattended this way. Shipped
// builds and phones compile none of this. Use it with a fresh DOVER_HOME: data an instance sealed
// under the keychain key won't open under this one.
const dev_keyfile = (builtin.mode == .debug or @import("build_options").dev_tools) and
    builtin.abi != .android and
    (builtin.os.tag == .macos or builtin.os.tag == .linux or builtin.os.tag == .windows);

// Null when DOVER_DEV_KEYFILE=1 isn't set. Once it is, a key that can't be read or made is an
// error, never a fall back to the keychain: the instance was started so it would not ask.
fn dev_file_key(sys: Sys) error{KeychainUnavailable}!?[KEY_LEN]u8 {
    comptime std.debug.assert(dev_keyfile);
    const on = sys.env.getAlloc(sys.gpa, "DOVER_DEV_KEYFILE") catch |e| switch (e) {
        error.EnvironmentVariableMissing => return null,
        else => return error.KeychainUnavailable, // unknown whether it was set: not the keychain
    };
    defer sys.gpa.free(on);
    if (!std.mem.eql(u8, on, "1")) {
        // Set to anything else is still a request not to ask: fail closed, never the keychain.
        std.log.warn("DOVER_DEV_KEYFILE must be 1; variables stay off", .{});
        return error.KeychainUnavailable;
    }
    const home = sys.env.getAlloc(sys.gpa, "DOVER_HOME") catch {
        std.log.warn("DOVER_DEV_KEYFILE=1 without DOVER_HOME; variables stay off", .{});
        return error.KeychainUnavailable;
    };
    defer sys.gpa.free(home);
    if (home.len == 0) return error.KeychainUnavailable;
    var pb: [1024]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/dev-master.key", .{home}) catch
        return error.KeychainUnavailable;
    var tb: [1040]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tb, "{s}/dev-master.key.tmp", .{home}) catch
        return error.KeychainUnavailable;
    // One byte past the key, so a longer file shows as one instead of being cut to fit.
    var buf: [KEY_LEN + 1]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    if (cwd.readFile(sys.io, path, &buf)) |got| {
        if (got.len == KEY_LEN) return buf[0..KEY_LEN].*;
        std.log.warn("{s} is not a {d}-byte key; variables stay off", .{ std.fs.path.basename(path), KEY_LEN });
        return error.KeychainUnavailable;
    } else |e| switch (e) {
        error.FileNotFound => {}, // first run: make one below
        else => {
            // Unreadable now (permissions, a directory there): never write over a key that may
            // exist.
            std.log.warn("can't read {s} ({s}); variables stay off", .{ std.fs.path.basename(path), @errorName(e) });
            return error.KeychainUnavailable;
        },
    }
    var k: [KEY_LEN]u8 = undefined;
    sys.io.random(&k);
    const owner_only: std.Io.File.Permissions =
        if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
    // Written whole, then renamed in: a crash never leaves a short key behind.
    const flags: std.Io.Dir.CreateFileOptions = .{ .permissions = owner_only };
    cwd.writeFile(sys.io, .{ .sub_path = tmp, .data = &k, .flags = flags }) catch
        return error.KeychainUnavailable;
    std.Io.Dir.rename(cwd, tmp, cwd, path, sys.io) catch return error.KeychainUnavailable;
    std.debug.assert(k.len == KEY_LEN);
    return k;
}

const FakeBackend = struct {
    new: ?[KEY_LEN]u8 = null,
    old: ?[KEY_LEN]u8 = null,
    write_error: ?anyerror = null,
    // Another instance writes this under SERVICE just before our write lands.
    racer: ?[KEY_LEN]u8 = null,
    writes: u32 = 0,

    pub fn read(self: *FakeBackend, service: []const u8) !?[KEY_LEN]u8 {
        if (std.mem.eql(u8, service, SERVICE)) return self.new;
        if (std.mem.eql(u8, service, PREVIOUS_SERVICE)) return self.old;
        unreachable;
    }
    pub fn write(self: *FakeBackend, service: []const u8, key: [KEY_LEN]u8) !void {
        std.debug.assert(std.mem.eql(u8, service, SERVICE));
        self.writes += 1;
        if (self.write_error) |e| return e;
        if (self.racer) |r| {
            self.new = r;
            return error.DuplicateItem;
        }
        self.new = key;
    }
};

test "find_or_adopt keeps a key already under the app id" {
    var b: FakeBackend = .{ .new = @splat(1), .old = @splat(2) };
    try std.testing.expectEqual(@as(?[KEY_LEN]u8, @splat(1)), try find_or_adopt(&b));
    try std.testing.expectEqual(@as(u32, 0), b.writes);
}

test "find_or_adopt copies a pre-2.0 key to the app id and keeps the old item" {
    var b: FakeBackend = .{ .old = @splat(2) };
    try std.testing.expectEqual(@as(?[KEY_LEN]u8, @splat(2)), try find_or_adopt(&b));
    try std.testing.expectEqual(@as(?[KEY_LEN]u8, @splat(2)), b.new);
    try std.testing.expectEqual(@as(?[KEY_LEN]u8, @splat(2)), b.old);
    // The next start reads the copy.
    try std.testing.expectEqual(@as(?[KEY_LEN]u8, @splat(2)), try find_or_adopt(&b));
    try std.testing.expectEqual(@as(u32, 1), b.writes);
}

test "find_or_adopt finds nothing on a fresh install" {
    var b: FakeBackend = .{};
    try std.testing.expectEqual(@as(?[KEY_LEN]u8, null), try find_or_adopt(&b));
    try std.testing.expectEqual(@as(u32, 0), b.writes);
}

test "find_or_adopt uses the old key when the copy fails, and takes a racing copy" {
    var failing: FakeBackend = .{ .old = @splat(2), .write_error = error.KeychainUnavailable };
    try std.testing.expectEqual(@as(?[KEY_LEN]u8, @splat(2)), try find_or_adopt(&failing));
    try std.testing.expectEqual(@as(?[KEY_LEN]u8, null), failing.new);

    var raced: FakeBackend = .{ .old = @splat(2), .racer = @splat(3) };
    try std.testing.expectEqual(@as(?[KEY_LEN]u8, @splat(3)), try find_or_adopt(&raced));
}

test "the keychain service is the app id, apart from the pre-2.0 one" {
    try std.testing.expectEqualStrings(paths.APP_ID, SERVICE);
    try std.testing.expect(std.mem.startsWith(u8, SERVICE, "app.usedover.dover"));
    try std.testing.expect(!std.mem.eql(u8, SERVICE, PREVIOUS_SERVICE));
}

fn test_sys(io: std.Io, vars: [:null]const ?[*:0]const u8) Sys {
    return .{ .gpa = std.testing.allocator, .io = io, .env = .{ .block = .{ .slice = vars } } };
}

test "an opted-in dev keyfile is made once and read back, and never falls back to the keychain" {
    if (comptime !dev_keyfile or builtin.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var home_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const home = try std.fmt.bufPrintSentinel(&home_buf, "DOVER_HOME={s}", .{dir}, 0);

    const off = [_:null]?[*:0]const u8{home.ptr};
    try testing.expectEqual(@as(?[KEY_LEN]u8, null), try dev_file_key(test_sys(io, &off)));

    const on = [_:null]?[*:0]const u8{ "DOVER_DEV_KEYFILE=1", home.ptr };
    const sys = test_sys(io, &on);
    const made = (try dev_file_key(sys)).?;
    try testing.expectEqual(made, (try dev_file_key(sys)).?);

    try tmp.dir.writeFile(io, .{ .sub_path = "dev-master.key", .data = "short" });
    try testing.expectError(error.KeychainUnavailable, dev_file_key(sys));

    const no_home = [_:null]?[*:0]const u8{"DOVER_DEV_KEYFILE=1"};
    try testing.expectError(error.KeychainUnavailable, dev_file_key(test_sys(io, &no_home)));

    // Any other value still asks not to prompt, so it fails closed rather than use the keychain.
    for ([_][*:0]const u8{ "DOVER_DEV_KEYFILE=yes", "DOVER_DEV_KEYFILE=" }) |v| {
        const odd = [_:null]?[*:0]const u8{ v, home.ptr };
        try testing.expectError(error.KeychainUnavailable, dev_file_key(test_sys(io, &odd)));
    }
}
