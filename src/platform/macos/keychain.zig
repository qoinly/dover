const std = @import("std");
const Sys = @import("../sys.zig").Sys;
const keychain = @import("../keychain.zig");

pub const KEY_LEN = 32;

const ACCOUNT = "vars-master-key";

const Backend = struct {
    pub fn read(_: Backend, service: []const u8) !?[KEY_LEN]u8 {
        return copy_existing(service);
    }
    pub fn write(_: Backend, service: []const u8, key: [KEY_LEN]u8) !void {
        return add(service, &key);
    }
};

// Reads or creates the 32-byte master key as a keychain generic password.
// Security.framework via extern decls only; the frameworks are linked for the
// macOS target in build.zig. Losing a race to another Dover instance surfaces
// as errSecDuplicateItem on add, answered by re-reading the winner's key.
pub fn get_or_create_key(sys: Sys) ![KEY_LEN]u8 {
    if (try keychain.find_or_adopt(Backend{})) |k| return k;
    var k: [KEY_LEN]u8 = undefined;
    sys.io.random(&k);
    add(keychain.SERVICE, &k) catch |e| switch (e) {
        error.DuplicateItem => return try copy_existing(keychain.SERVICE) orelse error.KeychainUnavailable,
        else => return e,
    };
    return k;
}

fn copy_existing(service_name: []const u8) !?[KEY_LEN]u8 {
    const service = cf_string(service_name) orelse return error.KeychainUnavailable;
    defer CFRelease(service);
    const account = cf_string(ACCOUNT) orelse return error.KeychainUnavailable;
    defer CFRelease(account);

    const keys = [_]CFTypeRef{ kSecClass, kSecAttrService, kSecAttrAccount, kSecReturnData, kSecMatchLimit };
    const values = [_]CFTypeRef{ kSecClassGenericPassword, service, account, kCFBooleanTrue, kSecMatchLimitOne };
    const query = cf_dict(&keys, &values) orelse return error.KeychainUnavailable;
    defer CFRelease(query);

    var result: CFTypeRef = null;
    const status = SecItemCopyMatching(query, &result);
    if (status == errSecItemNotFound) return null;
    if (status != errSecSuccess) return error.KeychainUnavailable;
    const data = result orelse return error.KeychainUnavailable;
    defer CFRelease(data);

    // Anything but exactly 32 bytes is not our item; treat it as unavailable
    // rather than silently shadowing it with a second key.
    if (CFDataGetLength(data) != KEY_LEN) return error.KeychainUnavailable;
    const bytes = CFDataGetBytePtr(data) orelse return error.KeychainUnavailable;
    var k: [KEY_LEN]u8 = undefined;
    @memcpy(&k, bytes[0..KEY_LEN]);
    return k;
}

fn add(service_name: []const u8, key: *const [KEY_LEN]u8) !void {
    const service = cf_string(service_name) orelse return error.KeychainUnavailable;
    defer CFRelease(service);
    const account = cf_string(ACCOUNT) orelse return error.KeychainUnavailable;
    defer CFRelease(account);
    const data = CFDataCreate(null, key, KEY_LEN) orelse return error.KeychainUnavailable;
    defer CFRelease(data);

    const keys = [_]CFTypeRef{ kSecClass, kSecAttrService, kSecAttrAccount, kSecValueData };
    const values = [_]CFTypeRef{ kSecClassGenericPassword, service, account, data };
    const attrs = cf_dict(&keys, &values) orelse return error.KeychainUnavailable;
    defer CFRelease(attrs);

    const status = SecItemAdd(attrs, null);
    if (status == errSecDuplicateItem) return error.DuplicateItem;
    if (status != errSecSuccess) return error.KeychainUnavailable;
}

const CFTypeRef = ?*const anyopaque;
const CFIndex = c_long;
const OSStatus = i32;

const errSecSuccess: OSStatus = 0;
const errSecItemNotFound: OSStatus = -25300;
const errSecDuplicateItem: OSStatus = -25299;
const kCFStringEncodingUTF8: u32 = 0x0800_0100;

extern "c" var kSecClass: CFTypeRef;
extern "c" var kSecClassGenericPassword: CFTypeRef;
extern "c" var kSecAttrService: CFTypeRef;
extern "c" var kSecAttrAccount: CFTypeRef;
extern "c" var kSecReturnData: CFTypeRef;
extern "c" var kSecMatchLimit: CFTypeRef;
extern "c" var kSecMatchLimitOne: CFTypeRef;
extern "c" var kSecValueData: CFTypeRef;
extern "c" var kCFBooleanTrue: CFTypeRef;
extern "c" var kCFTypeDictionaryKeyCallBacks: anyopaque;
extern "c" var kCFTypeDictionaryValueCallBacks: anyopaque;

extern "c" fn SecItemCopyMatching(query: CFTypeRef, result: *CFTypeRef) OSStatus;
extern "c" fn SecItemAdd(attributes: CFTypeRef, result: ?*CFTypeRef) OSStatus;
extern "c" fn CFRelease(cf: CFTypeRef) void;
extern "c" fn CFStringCreateWithBytes(
    alloc: CFTypeRef,
    bytes: [*]const u8,
    len: CFIndex,
    encoding: u32,
    is_external: u8,
) CFTypeRef;
extern "c" fn CFDataCreate(alloc: CFTypeRef, bytes: [*]const u8, len: CFIndex) CFTypeRef;
extern "c" fn CFDataGetLength(data: CFTypeRef) CFIndex;
extern "c" fn CFDataGetBytePtr(data: CFTypeRef) ?[*]const u8;
extern "c" fn CFDictionaryCreate(
    alloc: CFTypeRef,
    keys: [*]const CFTypeRef,
    values: [*]const CFTypeRef,
    count: CFIndex,
    key_callbacks: *const anyopaque,
    value_callbacks: *const anyopaque,
) CFTypeRef;

fn cf_string(s: []const u8) CFTypeRef {
    return CFStringCreateWithBytes(null, s.ptr, @intCast(s.len), kCFStringEncodingUTF8, 0);
}

fn cf_dict(keys: []const CFTypeRef, values: []const CFTypeRef) CFTypeRef {
    std.debug.assert(keys.len == values.len);
    std.debug.assert(keys.len <= 8);
    return CFDictionaryCreate(
        null,
        keys.ptr,
        values.ptr,
        @intCast(keys.len),
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks,
    );
}
