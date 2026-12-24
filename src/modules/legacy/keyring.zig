const std = @import("std");
const builtin = @import("builtin");

// Reads Dover Legacy's 32-byte master key from the OS keyring, the way Dover Legacy
// (zalando/go-keyring) stored it: service "dover", account/username "master_key",
// value = base64 of the 32 raw bytes. Each backend is best-effort; null means the key isn't
// there or the person refused the keychain's question. Linux dlopens libsecret, so nothing is
// linked for it; the key never leaves the machine.

pub fn read_old_master(a: std.mem.Allocator) ?[32]u8 {
    const raw = switch (builtin.os.tag) {
        .linux => linux_lookup(a),
        .macos => macos_lookup(a),
        .windows => windows_lookup(a),
        else => null,
    } orelse return null;
    defer std.crypto.secureZero(u8, @constCast(raw));
    const inner = unwrap(a, raw) orelse return null;
    defer if (inner.ptr != raw.ptr) std.crypto.secureZero(u8, @constCast(inner));
    return decode32(inner);
}

// go-keyring stores binary-unsafe secrets wrapped as "go-keyring-base64:<base64>".
// Strip the wrapper and decode that layer to recover the value Dover Legacy actually
// set (itself base64 of the 32 raw key bytes, which decode32 decodes). A value without
// the prefix passes through unchanged.
fn unwrap(a: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    const prefix = "go-keyring-base64:";
    if (!std.mem.startsWith(u8, raw, prefix)) return raw;
    const inner = raw[prefix.len..];
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(inner) catch return null;
    const buf = a.alloc(u8, n) catch return null;
    dec.decode(buf, inner) catch return null;
    return buf;
}

fn decode32(s: []const u8) ?[32]u8 {
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(s) catch return null;
    if (n != 32) return null;
    var out: [32]u8 = undefined;
    dec.decode(&out, s) catch return null;
    return out;
}

test "unwrap peels the go-keyring base64 wrapper and passes plain values through" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Linux/Windows: the stored value has no wrapper, so it is returned unchanged.
    try std.testing.expectEqualStrings("plain", unwrap(a, "plain").?);
    // macOS: go-keyring wraps the app's value in an outer base64 layer with the prefix.
    const inner = "the-app-value";
    var wbuf: [64]u8 = undefined;
    const wrapped = try std.fmt.allocPrint(a, "go-keyring-base64:{s}", .{std.base64.standard.Encoder.encode(&wbuf, inner)});
    try std.testing.expectEqualStrings(inner, unwrap(a, wrapped).?);
    // End to end: base64(32 raw bytes) wrapped by go-keyring recovers the 32-byte key.
    const key: [32]u8 = @splat('K');
    var kb64: [64]u8 = undefined;
    const app_value = std.base64.standard.Encoder.encode(&kb64, &key); // what Dover Legacy stored
    var ww: [128]u8 = undefined;
    const mac_stored = try std.fmt.allocPrint(a, "go-keyring-base64:{s}", .{std.base64.standard.Encoder.encode(&ww, app_value)});
    try std.testing.expectEqual(key, decode32(unwrap(a, mac_stored).?).?);
    try std.testing.expect(decode32("YWJj") == null); // "abc" decodes to 3 bytes, not 32
}

// Linux: libsecret through dlopen, present wherever gnome-keyring or a Secret Service runs.
const SecretSchemaAttribute = extern struct { name: ?[*:0]const u8, type: c_int };
const SecretSchema = extern struct {
    name: [*:0]const u8,
    flags: c_int,
    attributes: [32]SecretSchemaAttribute,
    // trailing reserved fields libsecret reads past `attributes`; keep the ABI whole.
    reserved: c_int = 0,
    reserved1: ?*anyopaque = null,
    reserved2: ?*anyopaque = null,
    reserved3: ?*anyopaque = null,
    reserved4: ?*anyopaque = null,
    reserved5: ?*anyopaque = null,
    reserved6: ?*anyopaque = null,
    reserved7: ?*anyopaque = null,
};

fn linux_lookup(a: std.mem.Allocator) ?[]const u8 {
    var lib = std.DynLib.open("libsecret-1.so.0") catch return null;
    // gchar* secret_password_lookup_sync(schema, GCancellable*, GError**, ...attrs..., NULL)
    const LookupFn = *const fn (*const SecretSchema, ?*anyopaque, ?*anyopaque, ...) callconv(.c) ?[*:0]u8;
    const lookup = lib.lookup(LookupFn, "secret_password_lookup_sync") orelse return null;

    var schema: SecretSchema = .{
        .name = "org.freedesktop.Secret.Generic",
        .flags = 0,
        .attributes = std.mem.zeroes([32]SecretSchemaAttribute),
    };
    schema.attributes[0] = .{ .name = "service", .type = 0 }; // SECRET_SCHEMA_ATTRIBUTE_STRING
    schema.attributes[1] = .{ .name = "username", .type = 0 };

    const res = lookup(
        &schema,
        null,
        null,
        @as([*:0]const u8, "service"),
        @as([*:0]const u8, "dover"),
        @as([*:0]const u8, "username"),
        @as([*:0]const u8, "master_key"),
        @as(?[*:0]const u8, null),
    ) orelse return null;
    return a.dupe(u8, std.mem.span(res)) catch null;
}

// macOS: a Security.framework generic-password query (build.zig links the framework).
const CFTypeRef = ?*anyopaque;
extern "c" fn SecItemCopyMatching(query: CFTypeRef, result: *CFTypeRef) i32;
extern "c" fn CFDictionaryCreate(alloc: CFTypeRef, keys: [*]const CFTypeRef, values: [*]const CFTypeRef, count: isize, kcb: CFTypeRef, vcb: CFTypeRef) CFTypeRef;
extern "c" fn CFStringCreateWithBytes(alloc: CFTypeRef, bytes: [*]const u8, len: isize, encoding: u32, external: u8) CFTypeRef;
extern "c" fn CFDataGetLength(data: CFTypeRef) isize;
extern "c" fn CFDataGetBytePtr(data: CFTypeRef) ?[*]const u8;
extern "c" fn CFRelease(cf: CFTypeRef) void;
extern "c" var kSecClass: CFTypeRef;
extern "c" var kSecClassGenericPassword: CFTypeRef;
extern "c" var kSecAttrService: CFTypeRef;
extern "c" var kSecAttrAccount: CFTypeRef;
extern "c" var kSecReturnData: CFTypeRef;
extern "c" var kSecMatchLimit: CFTypeRef;
extern "c" var kSecMatchLimitOne: CFTypeRef;
extern "c" var kCFBooleanTrue: CFTypeRef;

fn macos_lookup(a: std.mem.Allocator) ?[]const u8 {
    const utf8: u32 = 0x08000100; // kCFStringEncodingUTF8
    const svc = CFStringCreateWithBytes(null, "dover", 5, utf8, 0) orelse return null;
    defer CFRelease(svc);
    const acct = CFStringCreateWithBytes(null, "master_key", 10, utf8, 0) orelse return null;
    defer CFRelease(acct);
    const keys = [_]CFTypeRef{ kSecClass, kSecAttrService, kSecAttrAccount, kSecReturnData, kSecMatchLimit };
    const vals = [_]CFTypeRef{ kSecClassGenericPassword, svc, acct, kCFBooleanTrue, kSecMatchLimitOne };
    const query = CFDictionaryCreate(null, &keys, &vals, keys.len, null, null) orelse return null;
    defer CFRelease(query);
    var result: CFTypeRef = null;
    if (SecItemCopyMatching(query, &result) != 0) return null;
    defer CFRelease(result);
    const ptr = CFDataGetBytePtr(result) orelse return null;
    const len: usize = @intCast(CFDataGetLength(result));
    return a.dupe(u8, ptr[0..len]) catch null;
}

// Windows: Credential Manager (wincred), target "dover:master_key".
const CREDENTIALW = extern struct {
    Flags: u32,
    Type: u32,
    TargetName: ?[*:0]const u16,
    Comment: ?[*:0]const u16,
    LastWritten: u64,
    CredentialBlobSize: u32,
    CredentialBlob: ?[*]u8,
    Persist: u32,
    AttributeCount: u32,
    Attributes: ?*anyopaque,
    TargetAlias: ?[*:0]const u16,
    UserName: ?[*:0]const u16,
};
extern "advapi32" fn CredReadW(target: [*:0]const u16, type: u32, flags: u32, cred: *?*CREDENTIALW) callconv(.winapi) i32;
extern "advapi32" fn CredFree(buf: ?*anyopaque) callconv(.winapi) void;

fn windows_lookup(a: std.mem.Allocator) ?[]const u8 {
    var cred: ?*CREDENTIALW = null;
    const target = std.unicode.utf8ToUtf16LeStringLiteral("dover:master_key");
    if (CredReadW(target, 1, 0, &cred) == 0) return null; // 1 = CRED_TYPE_GENERIC
    const c = cred orelse return null;
    defer CredFree(c);
    const blob = c.CredentialBlob orelse return null;
    return a.dupe(u8, blob[0..c.CredentialBlobSize]) catch null;
}
