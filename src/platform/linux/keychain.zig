const std = @import("std");
const Sys = @import("../sys.zig").Sys;
const paths = @import("../paths.zig");
const keychain = @import("../keychain.zig");

pub const KEY_LEN = 32;

// Keyring identity, distinct from Dover Legacy's (service "dover", account
// "master_key") so migration never clobbers the source key. Mirrors the macOS backend:
// the schema name is keychain.SERVICE, and a pre-2.0 key under keychain.PREVIOUS_SERVICE
// is copied across once.
const ACCOUNT = "vars-master-key";
const LABEL = "Dover variable-store key";

// Reads or creates the 32-byte master key. An existing 0600 key file is authoritative
// (it sealed the variables), so it wins outright. Only a fresh install (no file) uses the
// OS Secret Service (libsecret via dlopen), falling back to a 0600 file when there is no
// Secret Service (headless/CI). Never switches an existing install's key.
pub fn get_or_create_key(sys: Sys) ![KEY_LEN]u8 {
    // An existing install sealed its variables with the key file, so it stays authoritative:
    // a foreign or stale Secret Service entry must never override it and orphan the sealed
    // data. Fresh installs (no file) go to the keyring below.
    if (read_file(sys)) |k| return k;

    var secret = LibSecret.load();
    if (secret) |*s| {
        if (try keychain.find_or_adopt(s)) |k| return k;
    }

    var k: [KEY_LEN]u8 = undefined;
    sys.io.random(&k);
    if (secret) |*s| {
        if (s.write(keychain.SERVICE, k)) return k else |_| {}
    }
    // No Secret Service: persist to a 0600 file (0600 from the first byte, so the fresh
    // key never sits readable under the process umask).
    const path = try paths.file(sys, .data, "key.bin");
    defer sys.gpa.free(path);
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = &k, .flags = .{ .permissions = .fromMode(0o600) } });
    return k;
}

fn read_file(sys: Sys) ?[KEY_LEN]u8 {
    const path = paths.file(sys, .data, "key.bin") catch return null;
    defer sys.gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, std.Io.Limit.limited(KEY_LEN + 1)) catch return null;
    defer sys.gpa.free(bytes);
    if (bytes.len != KEY_LEN) return null;
    var k: [KEY_LEN]u8 = undefined;
    @memcpy(&k, bytes[0..KEY_LEN]);
    return k;
}

// libsecret is loaded with dlopen, not linked, so a machine without it still runs Dover.

const SecretSchemaAttribute = extern struct { name: ?[*:0]const u8, type: c_int };
const SecretSchema = extern struct {
    name: [*:0]const u8,
    flags: c_int,
    attributes: [32]SecretSchemaAttribute,
    // libsecret reads trailing reserved fields past `attributes`; keep the ABI whole.
    reserved: c_int = 0,
    reserved1: ?*anyopaque = null,
    reserved2: ?*anyopaque = null,
    reserved3: ?*anyopaque = null,
    reserved4: ?*anyopaque = null,
    reserved5: ?*anyopaque = null,
    reserved6: ?*anyopaque = null,
    reserved7: ?*anyopaque = null,
};

fn schema_named(comptime name: [:0]const u8) SecretSchema {
    return .{
        .name = name,
        .flags = 0,
        .attributes = blk: {
            var a = std.mem.zeroes([32]SecretSchemaAttribute);
            a[0] = .{ .name = "account", .type = 0 }; // SECRET_SCHEMA_ATTRIBUTE_STRING
            break :blk a;
        },
    };
}
const schema = schema_named(keychain.SERVICE);
const previous_schema = schema_named(keychain.PREVIOUS_SERVICE);

fn schema_for(service: []const u8) *const SecretSchema {
    if (std.mem.eql(u8, service, keychain.SERVICE)) return &schema;
    std.debug.assert(std.mem.eql(u8, service, keychain.PREVIOUS_SERVICE));
    return &previous_schema;
}

const LookupFn = *const fn (*const SecretSchema, ?*anyopaque, ?*anyopaque, ...) callconv(.c) ?[*:0]u8;
const StoreFn = *const fn (*const SecretSchema, ?[*:0]const u8, [*:0]const u8, [*:0]const u8, ?*anyopaque, ?*anyopaque, ...) callconv(.c) c_int;
const FreeFn = *const fn (?[*:0]u8) callconv(.c) void;

const LibSecret = struct {
    lookup_fn: LookupFn,
    store_fn: StoreFn,
    free_fn: ?FreeFn,

    fn load() ?LibSecret {
        var lib = std.DynLib.open("libsecret-1.so.0") catch return null;
        const lookup_fn = lib.lookup(LookupFn, "secret_password_lookup_sync") orelse return null;
        const store_fn = lib.lookup(StoreFn, "secret_password_store_sync") orelse return null;
        return .{ .lookup_fn = lookup_fn, .store_fn = store_fn, .free_fn = lib.lookup(FreeFn, "secret_password_free") };
    }

    // The stored secret is the base64 of the 32 raw bytes (libsecret holds strings).
    pub fn read(self: *LibSecret, service: []const u8) !?[KEY_LEN]u8 {
        const res = self.lookup_fn(schema_for(service), null, null, @as([*:0]const u8, "account"), @as([*:0]const u8, ACCOUNT), @as(?[*:0]const u8, null)) orelse return null;
        defer if (self.free_fn) |f| f(res);
        return decode32(std.mem.span(res));
    }

    pub fn write(self: *LibSecret, service: []const u8, key: [KEY_LEN]u8) !void {
        const Enc = std.base64.standard.Encoder;
        var buf: [Enc.calcSize(KEY_LEN) + 1]u8 = undefined;
        const enc = Enc.encode(buf[0 .. buf.len - 1], &key);
        buf[enc.len] = 0;
        const pw: [*:0]const u8 = @ptrCast(&buf);
        const ok = self.store_fn(schema_for(service), null, LABEL, pw, null, null, @as([*:0]const u8, "account"), @as([*:0]const u8, ACCOUNT), @as(?[*:0]const u8, null));
        if (ok == 0) return error.KeychainUnavailable;
    }
};

fn decode32(s: []const u8) ?[KEY_LEN]u8 {
    const Dec = std.base64.standard.Decoder;
    const n = Dec.calcSizeForSlice(s) catch return null;
    if (n != KEY_LEN) return null;
    var out: [KEY_LEN]u8 = undefined;
    Dec.decode(&out, s) catch return null;
    return out;
}
