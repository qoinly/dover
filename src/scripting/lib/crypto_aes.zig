// dover.crypto AES-256-GCM: aesEncrypt(plaintext, keyBase64) gives base64(nonce || ciphertext ||
// tag) with a fresh random 12-byte nonce; aesDecrypt(ciphertext, keyBase64) reverses it and throws
// when the key is wrong or the data was changed.

const std = @import("std");
const talas = @import("talas");
const c = @import("common.zig");
const sign = @import("crypto_sign.zig");

const Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const n_len = Gcm.nonce_length;
const t_len = Gcm.tag_length;

pub fn register(eng: *talas.Engine, obj: talas.Value) !void {
    try eng.set_property(obj, "aesEncrypt", talas.Value.from_native(aes_encrypt));
    try eng.set_property(obj, "aesDecrypt", talas.Value.from_native(aes_decrypt));
}

pub const Error = error{ BadKey, BadInput, AuthFailed, NoEntropy, OutOfMemory };

// The 32-byte key from its base64 text (standard or URL-safe).
fn key_of(arena: std.mem.Allocator, s: []const u8) Error![Gcm.key_length]u8 {
    const raw = sign.b64_any(arena, std.mem.trim(u8, s, " \t\r\n")) orelse return Error.BadKey;
    defer std.crypto.secureZero(u8, @constCast(raw));
    if (raw.len != Gcm.key_length) return Error.BadKey;
    return raw[0..Gcm.key_length].*;
}

// nonce || ciphertext || tag, in `arena`.
pub fn seal(arena: std.mem.Allocator, plain: []const u8, key_b64: []const u8) Error![]u8 {
    var key = try key_of(arena, key_b64);
    defer std.crypto.secureZero(u8, &key);
    const out = try arena.alloc(u8, n_len + plain.len + t_len);
    var nonce: [n_len]u8 = undefined;
    if (!c.fill_secure(&nonce)) return Error.NoEntropy;
    out[0..n_len].* = nonce;
    Gcm.encrypt(out[n_len..][0..plain.len], out[n_len + plain.len ..][0..t_len], plain, "", nonce, key);
    return out;
}

// The plaintext of nonce || ciphertext || tag, in `arena`.
pub fn open(arena: std.mem.Allocator, sealed: []const u8, key_b64: []const u8) Error![]u8 {
    var key = try key_of(arena, key_b64);
    defer std.crypto.secureZero(u8, &key);
    if (sealed.len < n_len + t_len) return Error.BadInput;
    const ct = sealed[n_len .. sealed.len - t_len];
    const plain = try arena.alloc(u8, ct.len);
    const tag = sealed[sealed.len - t_len ..][0..t_len].*;
    Gcm.decrypt(plain, ct, tag, "", sealed[0..n_len].*, key) catch return Error.AuthFailed;
    return plain;
}

fn aes_encrypt(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const plain = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.aesEncrypt: plaintext + key (base64) required");
    const key = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.aesEncrypt: plaintext + key (base64) required");
    h.charge_work(plain.len / 64);
    const sealed = seal(h.arena, plain, key) catch |e| return switch (e) {
        Error.BadKey => c.type_err(h, "dover.crypto.aesEncrypt: key must be 32 bytes, given as base64"),
        Error.NoEntropy => c.type_err(h, c.no_entropy),
        else => c.type_err(h, "dover.crypto.aesEncrypt: out of memory"),
    };
    return sign.encode(h, sealed, .base64);
}

fn aes_decrypt(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const text = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.aesDecrypt: ciphertext + key (base64) required");
    const key = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.aesDecrypt: ciphertext + key (base64) required");
    h.charge_work(text.len / 64);
    const sealed = sign.b64_any(h.arena, std.mem.trim(u8, text, " \t\r\n")) orelse
        return c.type_err(h, "dover.crypto.aesDecrypt: ciphertext is not base64");
    const plain = open(h.arena, sealed, key) catch |e| return switch (e) {
        Error.BadKey => c.type_err(h, "dover.crypto.aesDecrypt: key must be 32 bytes, given as base64"),
        Error.BadInput => c.type_err(h, "dover.crypto.aesDecrypt: ciphertext is too short to hold a nonce and tag"),
        Error.AuthFailed => c.type_err(h, "dover.crypto.aesDecrypt: wrong key or the data was changed"),
        Error.NoEntropy => unreachable, // opening draws no randomness
        Error.OutOfMemory => c.type_err(h, "dover.crypto.aesDecrypt: out of memory"),
    };
    defer std.crypto.secureZero(u8, plain);
    return h.make_string(plain) orelse c.Value.undef;
}

const testing = std.testing;

const test_key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="; // bytes 00..1f

test "aes-256-gcm seals as nonce || ciphertext || tag and opens back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = "the quick brown fox";
    const sealed = try seal(a, msg, test_key);
    try testing.expectEqual(12 + msg.len + 16, sealed.len);
    try testing.expectEqualStrings(msg, try open(a, sealed, test_key));
    try testing.expectEqualStrings("", try open(a, try seal(a, "", test_key), test_key));
}

test "aes-256-gcm matches a known vector when the nonce is fixed" {
    // NIST GCM test case 14 (McGrew and Viega, "The Galois/Counter Mode of Operation"): zero key,
    // zero nonce, one zero block.
    var sealed: [12 + 16 + 16]u8 = undefined;
    @memset(sealed[0..12], 0);
    _ = try std.fmt.hexToBytes(sealed[12..], "cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const plain = try open(arena.allocator(), &sealed, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=");
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0)), plain);
}

test "aes-256-gcm refuses a changed byte, a wrong key, a short input and a key that is not 32 bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sealed = try seal(a, "attack at dawn", test_key);
    for (0..sealed.len) |i| {
        const bad = try a.dupe(u8, sealed);
        bad[i] ^= 0x01;
        try testing.expectError(Error.AuthFailed, open(a, bad, test_key));
    }
    const other = "HwECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=";
    try testing.expectError(Error.AuthFailed, open(a, sealed, other));
    try testing.expectError(Error.BadInput, open(a, sealed[0..27], test_key));
    try testing.expectError(Error.BadKey, seal(a, "x", "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwd")); // 30 bytes
    try testing.expectError(Error.BadKey, seal(a, "x", "not base64!"));
    try testing.expectError(Error.BadKey, open(a, sealed, ""));
}

test "two encryptions of the same text differ" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try seal(a, "same text", test_key);
    const y = try seal(a, "same text", test_key);
    try testing.expect(!std.mem.eql(u8, x[0..12], y[0..12]));
    try testing.expect(!std.mem.eql(u8, x, y));
}

test "aes-256-gcm refuses to seal when the OS has no entropy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    c.test_no_entropy = true;
    defer c.test_no_entropy = false;
    try testing.expectError(Error.NoEntropy, seal(arena.allocator(), "x", test_key));
}
