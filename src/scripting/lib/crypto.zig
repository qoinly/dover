// dover.crypto: hashing, HMAC and base64, plus Ed25519/ECDSA/RSA signing (crypto_sign.zig),
// AES-256-GCM (crypto_aes.zig) and ML-DSA, ML-KEM and X-Wing (crypto_pq.zig).
// Hashes and HMACs come out as lowercase hex.

const std = @import("std");
const talas = @import("talas");
const c = @import("common.zig");
const signing = @import("crypto_sign.zig");
const aes = @import("crypto_aes.zig");
const pq = @import("crypto_pq.zig");

const hash = std.crypto.hash;
const Hmac = std.crypto.auth.hmac.Hmac;

pub fn register(eng: *talas.Engine) !void {
    const obj = try eng.make_object();
    try eng.set_property(obj, "MD5", talas.Value.from_native(md5));
    try eng.set_property(obj, "SHA1", talas.Value.from_native(sha1));
    try eng.set_property(obj, "SHA256", talas.Value.from_native(sha256));
    try eng.set_property(obj, "SHA512", talas.Value.from_native(sha512));
    try eng.set_property(obj, "HmacMD5", talas.Value.from_native(hmac_md5));
    try eng.set_property(obj, "HmacSHA1", talas.Value.from_native(hmac_sha1));
    try eng.set_property(obj, "HmacSHA256", talas.Value.from_native(hmac_sha256));
    try eng.set_property(obj, "HmacSHA512", talas.Value.from_native(hmac_sha512));
    try eng.set_property(obj, "base64Encode", talas.Value.from_native(base64_encode));
    try eng.set_property(obj, "base64Decode", talas.Value.from_native(base64_decode));
    try eng.set_property(obj, "base64UrlEncode", talas.Value.from_native(base64_url_encode));
    try eng.set_property(obj, "base64UrlDecode", talas.Value.from_native(base64_url_decode));
    try signing.register(eng, obj); // signEd25519/RSA/ECDSA + verify onto the same object
    try aes.register(eng, obj);
    try pq.register(eng, obj);
    try eng.define_global("__crypto", obj);
}

fn hash_hex(comptime H: type, h: *c.Host, msg: []const u8) c.Value {
    var digest: [H.digest_length]u8 = undefined;
    H.hash(msg, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return h.make_string(&hex) orelse c.Value.undef;
}

fn md5(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    return hash_hex(hash.Md5, h, c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.MD5: input required"));
}
fn sha1(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    return hash_hex(hash.Sha1, h, c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.SHA1: input required"));
}
fn sha256(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    return hash_hex(hash.sha2.Sha256, h, c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.SHA256: input required"));
}
fn sha512(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    return hash_hex(hash.sha2.Sha512, h, c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.SHA512: input required"));
}

// HMAC functions take (message, key).
fn hmac_hex(comptime H: type, h: *c.Host, msg: []const u8, key: []const u8) c.Value {
    const M = Hmac(H);
    var out: [M.mac_length]u8 = undefined;
    M.create(&out, msg, key);
    const hex = std.fmt.bytesToHex(out, .lower);
    return h.make_string(&hex) orelse c.Value.undef;
}

fn hmac_args(h: *c.Host, args: []const c.Value, name: []const u8) ?struct { msg: []const u8, key: []const u8 } {
    const msg = c.arg(args, 0) orelse {
        _ = c.type_err(h, name);
        return null;
    };
    const key = c.arg(args, 1) orelse {
        _ = c.type_err(h, name);
        return null;
    };
    return .{ .msg = msg, .key = key };
}

fn hmac_md5(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const a = hmac_args(h, args, "dover.crypto.HmacMD5: message + key required") orelse return c.Value.undef;
    return hmac_hex(hash.Md5, h, a.msg, a.key);
}
fn hmac_sha1(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const a = hmac_args(h, args, "dover.crypto.HmacSHA1: message + key required") orelse return c.Value.undef;
    return hmac_hex(hash.Sha1, h, a.msg, a.key);
}
fn hmac_sha256(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const a = hmac_args(h, args, "dover.crypto.HmacSHA256: message + key required") orelse return c.Value.undef;
    return hmac_hex(hash.sha2.Sha256, h, a.msg, a.key);
}
fn hmac_sha512(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const a = hmac_args(h, args, "dover.crypto.HmacSHA512: message + key required") orelse return c.Value.undef;
    return hmac_hex(hash.sha2.Sha512, h, a.msg, a.key);
}

fn encode(comptime codecs: std.base64.Codecs, h: *c.Host, src: []const u8) c.Value {
    const buf = h.arena.alloc(u8, codecs.Encoder.calcSize(src.len)) catch return c.type_err(h, "out of memory");
    return h.make_string(codecs.Encoder.encode(buf, src)) orelse c.Value.undef;
}

fn decode(comptime codecs: std.base64.Codecs, h: *c.Host, src: []const u8) c.Value {
    const n = codecs.Decoder.calcSizeForSlice(src) catch return c.type_err(h, "dover.crypto: invalid base64");
    const buf = h.arena.alloc(u8, n) catch return c.type_err(h, "out of memory");
    codecs.Decoder.decode(buf, src) catch return c.type_err(h, "dover.crypto: invalid base64");
    return h.make_string(buf) orelse c.Value.undef;
}

fn base64_encode(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    return encode(std.base64.standard, h, c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.base64Encode: input required"));
}
fn base64_decode(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    return decode(std.base64.standard, h, c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.base64Decode: input required"));
}
fn base64_url_encode(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    return encode(std.base64.url_safe_no_pad, h, c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.base64UrlEncode: input required"));
}
fn base64_url_decode(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    return decode(std.base64.url_safe_no_pad, h, c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.base64UrlDecode: input required"));
}
