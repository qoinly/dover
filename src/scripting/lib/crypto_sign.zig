// dover.crypto signing: Ed25519, ECDSA and RSA sign and verify over PEM keys. Signatures encode as
// base64 (default), base64url or hex; verify detects which. std.crypto has no RSA private-key
// operation, so RSA signing is built here on std.crypto.ff modular exponentiation.

const std = @import("std");
const talas = @import("talas");
const c = @import("common.zig");
const pem = @import("pem.zig");

const Ed25519 = std.crypto.sign.Ed25519;

pub fn register(eng: *talas.Engine, obj: talas.Value) !void {
    try eng.set_property(obj, "signEd25519", talas.Value.from_native(sign_ed25519));
    try eng.set_property(obj, "verifyEd25519", talas.Value.from_native(verify_ed25519));
    try eng.set_property(obj, "signRSA", talas.Value.from_native(sign_rsa));
    try eng.set_property(obj, "verifyRSA", talas.Value.from_native(verify_rsa));
    try eng.set_property(obj, "signRSAPSS", talas.Value.from_native(sign_rsa_pss));
    try eng.set_property(obj, "verifyRSAPSS", talas.Value.from_native(verify_rsa_pss));
    try eng.set_property(obj, "signECDSA", talas.Value.from_native(sign_ecdsa));
    try eng.set_property(obj, "verifyECDSA", talas.Value.from_native(verify_ecdsa));
}

pub const Encoding = enum { base64, base64url, hex };

pub fn encoding_of(s: ?[]const u8) Encoding {
    const e = s orelse return .base64;
    if (std.mem.eql(u8, e, "base64url")) return .base64url;
    if (std.mem.eql(u8, e, "hex")) return .hex;
    return .base64; // "", "base64", or anything else
}

pub fn encode(h: *c.Host, raw: []const u8, enc: Encoding) c.Value {
    const s = switch (enc) {
        .base64 => b64_encode(h, std.base64.standard, raw),
        .base64url => b64_encode(h, std.base64.url_safe_no_pad, raw),
        .hex => hex_encode(h, raw),
    } orelse return c.type_err(h, "dover.crypto: out of memory");
    return h.make_string(s) orelse c.Value.undef;
}

pub fn b64_encode(h: *c.Host, comptime codecs: std.base64.Codecs, raw: []const u8) ?[]const u8 {
    const buf = h.arena.alloc(u8, codecs.Encoder.calcSize(raw.len)) catch return null;
    return codecs.Encoder.encode(buf, raw);
}

fn hex_encode(h: *c.Host, raw: []const u8) ?[]const u8 {
    const buf = h.arena.alloc(u8, raw.len * 2) catch return null;
    const H = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        buf[i * 2] = H[b >> 4];
        buf[i * 2 + 1] = H[b & 0xf];
    }
    return buf;
}

// Decode a signature string for verify: hex if it is all hex and even length, otherwise base64
// (standard, then URL-safe). Null on a value that is none of these.
pub fn decode(arena: std.mem.Allocator, s: []const u8) ?[]const u8 {
    if (s.len > 0 and s.len % 2 == 0 and is_hex(s)) {
        const out = arena.alloc(u8, s.len / 2) catch return null;
        _ = std.fmt.hexToBytes(out, s) catch return null;
        return out;
    }
    return b64_any(arena, s);
}

// Standard base64, else URL-safe without padding; null when it is neither.
pub fn b64_any(arena: std.mem.Allocator, s: []const u8) ?[]const u8 {
    return b64_decode(arena, std.base64.standard, s) orelse b64_decode(arena, std.base64.url_safe_no_pad, s);
}

fn b64_decode(arena: std.mem.Allocator, comptime codecs: std.base64.Codecs, s: []const u8) ?[]const u8 {
    const n = codecs.Decoder.calcSizeForSlice(s) catch return null;
    const out = arena.alloc(u8, n) catch return null;
    codecs.Decoder.decode(out, s) catch {
        std.crypto.secureZero(u8, out); // a key that failed halfway is still part of a key
        return null;
    };
    return out;
}

fn is_hex(s: []const u8) bool {
    for (s) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

// Ed25519

// PKCS#8: SEQUENCE { INTEGER version, SEQUENCE algo, OCTET STRING { OCTET STRING seed(32) } }.
fn ed25519_seed(d: []const u8) ![32]u8 {
    const outer = try pem.at(d, 0);
    const version = try pem.child(d, outer);
    const algo = try pem.next(d, version);
    const priv = try pem.next(d, algo);
    const inner = try pem.child(d, priv);
    const seed = pem.bytes_of(d, inner);
    if (seed.len != 32) return pem.Error.BadDer;
    return seed[0..32].*;
}

// SPKI: SEQUENCE { SEQUENCE algo, BIT STRING { unused(1) ++ pubkey(32) } }.
fn ed25519_pub(d: []const u8) ![32]u8 {
    const outer = try pem.at(d, 0);
    const algo = try pem.child(d, outer);
    const bit = try pem.next(d, algo);
    const content = pem.bytes_of(d, bit);
    if (content.len != 33) return pem.Error.BadDer;
    return content[1..33].*;
}

fn sign_ed25519(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const payload = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.signEd25519: payload + private key PEM required");
    const key_pem = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.signEd25519: payload + private key PEM required");
    const der_bytes = pem.to_der(h.arena, key_pem) catch return c.type_err(h, "dover.crypto.signEd25519: invalid PEM");
    const seed = ed25519_seed(der_bytes) catch return c.type_err(h, "dover.crypto.signEd25519: not an Ed25519 private key");
    const kp = Ed25519.KeyPair.generateDeterministic(seed) catch return c.type_err(h, "dover.crypto.signEd25519: invalid key");
    const sig = kp.sign(payload, null) catch return c.type_err(h, "dover.crypto.signEd25519: sign failed");
    return encode(h, &sig.toBytes(), encoding_of(c.arg(args, 2)));
}

fn verify_ed25519(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const payload = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.verifyEd25519: payload + signature + public key PEM required");
    const sig_str = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.verifyEd25519: payload + signature + public key PEM required");
    const key_pem = c.arg(args, 2) orelse return c.type_err(h, "dover.crypto.verifyEd25519: payload + signature + public key PEM required");
    const der_bytes = pem.to_der(h.arena, key_pem) catch return c.type_err(h, "dover.crypto.verifyEd25519: invalid PEM");
    const pub_bytes = ed25519_pub(der_bytes) catch return c.type_err(h, "dover.crypto.verifyEd25519: not an Ed25519 public key");
    const raw = decode(h.arena, sig_str) orelse return c.Value.from_bool(false);
    if (raw.len != 64) return c.Value.from_bool(false);
    const pk = Ed25519.PublicKey.fromBytes(pub_bytes) catch return c.Value.from_bool(false);
    const sig = Ed25519.Signature.fromBytes(raw[0..64].*);
    sig.verify(payload, pk) catch return c.Value.from_bool(false);
    return c.Value.from_bool(true);
}

// RSA, PKCS#1 v1.5

const RSA_BITS = 4096; // widest modulus supported (covers 2048/3072/4096)
const Modulus = std.crypto.ff.Modulus(RSA_BITS);
const Fe = Modulus.Fe;

const HashAlgo = enum { sha256, sha384, sha512 };

fn hash_algo(s: ?[]const u8) ?HashAlgo {
    const n = s orelse return .sha256;
    if (n.len == 0 or std.mem.eql(u8, n, "SHA256")) return .sha256;
    if (std.mem.eql(u8, n, "SHA384")) return .sha384;
    if (std.mem.eql(u8, n, "SHA512")) return .sha512;
    return null;
}

// Hash `payload` into `out`, returning the used prefix; also the fixed DER DigestInfo prefix.
fn digest(algo: HashAlgo, payload: []const u8, out: *[64]u8) []const u8 {
    switch (algo) {
        .sha256 => {
            std.crypto.hash.sha2.Sha256.hash(payload, out[0..32], .{});
            return out[0..32];
        },
        .sha384 => {
            std.crypto.hash.sha2.Sha384.hash(payload, out[0..48], .{});
            return out[0..48];
        },
        .sha512 => {
            std.crypto.hash.sha2.Sha512.hash(payload, out[0..64], .{});
            return out[0..64];
        },
    }
}

fn digest_info(algo: HashAlgo) []const u8 {
    return switch (algo) {
        .sha256 => &[_]u8{ 0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20 },
        .sha384 => &[_]u8{ 0x30, 0x41, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02, 0x05, 0x00, 0x04, 0x30 },
        .sha512 => &[_]u8{ 0x30, 0x51, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03, 0x05, 0x00, 0x04, 0x40 },
    };
}

// EMSA-PKCS1-v1_5: 0x00 || 0x01 || 0xFF.. || 0x00 || DigestInfo || H, padded to the modulus length.
fn emsa_pkcs1(arena: std.mem.Allocator, algo: HashAlgo, payload: []const u8, em_len: usize) ![]u8 {
    var hbuf: [64]u8 = undefined;
    const h = digest(algo, payload, &hbuf);
    const di = digest_info(algo);
    const t_len = di.len + h.len;
    if (em_len < t_len + 11) return error.KeyTooSmall;
    const em = try arena.alloc(u8, em_len);
    em[0] = 0x00;
    em[1] = 0x01;
    const ps_len = em_len - t_len - 3;
    @memset(em[2 .. 2 + ps_len], 0xff);
    em[2 + ps_len] = 0x00;
    @memcpy(em[3 + ps_len ..][0..di.len], di);
    @memcpy(em[3 + ps_len + di.len ..][0..h.len], h);
    return em;
}

const RsaPriv = struct { n: []const u8, d: []const u8 };
const RsaPub = struct { n: []const u8, e: []const u8 };

// PKCS#8 { version, algo SEQUENCE, OCTET STRING{ RSAPrivateKey } } or a bare PKCS#1 RSAPrivateKey
// { version, n, e, d, ... }. Only n + d are needed for the (non-CRT) signing exponentiation.
fn rsa_priv(d: []const u8) !RsaPriv {
    const outer = try pem.at(d, 0);
    const version = try pem.child(d, outer);
    const second = try pem.next(d, version);
    if (second.identifier.tag == .sequence) { // PKCS#8: unwrap to the inner key
        const octet = try pem.next(d, second);
        return rsa_priv_pkcs1(pem.bytes_of(d, octet));
    }
    const e = try pem.next(d, second);
    const dd = try pem.next(d, e);
    return .{ .n = pem.uint_of(d, second), .d = pem.uint_of(d, dd) };
}

fn rsa_priv_pkcs1(d: []const u8) !RsaPriv {
    const outer = try pem.at(d, 0);
    const version = try pem.child(d, outer);
    const n = try pem.next(d, version);
    const e = try pem.next(d, n);
    const dd = try pem.next(d, e);
    return .{ .n = pem.uint_of(d, n), .d = pem.uint_of(d, dd) };
}

// SPKI { algo SEQUENCE, BIT STRING{ RSAPublicKey{ n, e } } }.
fn rsa_pub(d: []const u8) !RsaPub {
    const outer = try pem.at(d, 0);
    const algo = try pem.child(d, outer);
    const bit = try pem.next(d, algo);
    const content = pem.bytes_of(d, bit);
    if (content.len < 2) return pem.Error.BadDer;
    const inner = content[1..]; // drop the unused-bits byte
    const seq = try pem.at(inner, 0);
    const n = try pem.child(inner, seq);
    const e = try pem.next(inner, n);
    return .{ .n = pem.uint_of(inner, n), .e = pem.uint_of(inner, e) };
}

// base^exp mod n, written big-endian into `out` (out.len == modulus byte length). `public` selects
// the fast public-exponent path (verify) vs the constant-time path (sign, secret exponent).
fn modexp(n_bytes: []const u8, exp_bytes: []const u8, base_bytes: []const u8, out: []u8, public: bool) !void {
    const m = Modulus.fromBytes(n_bytes, .big) catch return error.BadKey;
    const base = Fe.fromBytes(m, base_bytes, .big) catch return error.BadKey;
    const exp = Fe.fromBytes(m, exp_bytes, .big) catch return error.BadKey;
    const result = if (public)
        m.powPublic(base, exp) catch return error.BadKey
    else
        m.pow(base, exp) catch return error.BadKey;
    result.toBytes(out, .big) catch return error.BadKey;
}

fn sign_rsa(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const payload = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.signRSA: payload + private key PEM required");
    const key_pem = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.signRSA: payload + private key PEM required");
    const algo = hash_algo(c.arg(args, 2)) orelse return c.type_err(h, "dover.crypto.signRSA: unsupported hash (want SHA256/SHA384/SHA512)");
    const enc = encoding_of(c.arg(args, 3));
    const der_bytes = pem.to_der(h.arena, key_pem) catch return c.type_err(h, "dover.crypto.signRSA: invalid PEM");
    const key = rsa_priv(der_bytes) catch return c.type_err(h, "dover.crypto.signRSA: not an RSA private key");
    const em_len = key.n.len;
    const em = emsa_pkcs1(h.arena, algo, payload, em_len) catch return c.type_err(h, "dover.crypto.signRSA: key too small for this hash");
    const sig = h.arena.alloc(u8, em_len) catch return c.type_err(h, "dover.crypto.signRSA: out of memory");
    modexp(key.n, key.d, em, sig, false) catch return c.type_err(h, "dover.crypto.signRSA: sign failed");
    return encode(h, sig, enc);
}

fn verify_rsa(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const payload = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.verifyRSA: payload + signature + public key PEM required");
    const sig_str = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.verifyRSA: payload + signature + public key PEM required");
    const key_pem = c.arg(args, 2) orelse return c.type_err(h, "dover.crypto.verifyRSA: payload + signature + public key PEM required");
    const algo = hash_algo(c.arg(args, 3)) orelse return c.type_err(h, "dover.crypto.verifyRSA: unsupported hash");
    const der_bytes = pem.to_der(h.arena, key_pem) catch return c.type_err(h, "dover.crypto.verifyRSA: invalid PEM");
    const key = rsa_pub(der_bytes) catch return c.type_err(h, "dover.crypto.verifyRSA: not an RSA public key");
    const raw = decode(h.arena, sig_str) orelse return c.Value.from_bool(false);
    if (raw.len != key.n.len) return c.Value.from_bool(false);
    const em = h.arena.alloc(u8, key.n.len) catch return c.type_err(h, "dover.crypto.verifyRSA: out of memory");
    modexp(key.n, key.e, raw, em, true) catch return c.Value.from_bool(false);
    const expected = emsa_pkcs1(h.arena, algo, payload, key.n.len) catch return c.Value.from_bool(false);
    return c.Value.from_bool(std.mem.eql(u8, em, expected));
}

// RSA-PSS

fn hash_len(algo: HashAlgo) usize {
    return switch (algo) {
        .sha256 => 32,
        .sha384 => 48,
        .sha512 => 64,
    };
}

fn hash_into(algo: HashAlgo, data: []const u8, out: *[64]u8) void {
    switch (algo) {
        .sha256 => std.crypto.hash.sha2.Sha256.hash(data, out[0..32], .{}),
        .sha384 => std.crypto.hash.sha2.Sha384.hash(data, out[0..48], .{}),
        .sha512 => std.crypto.hash.sha2.Sha512.hash(data, out[0..64], .{}),
    }
}

fn bit_len(n: []const u8) usize {
    if (n.len == 0) return 0;
    return (n.len - 1) * 8 + (8 - @clz(n[0]));
}

// MGF1(seed, out.len): the PSS mask generation function over the run's hash.
fn mgf1(algo: HashAlgo, seed: []const u8, out: []u8) void {
    const hl = hash_len(algo);
    var buf: [64 + 4]u8 = undefined;
    @memcpy(buf[0..seed.len], seed);
    var counter: u32 = 0;
    var pos: usize = 0;
    while (pos < out.len) : (counter += 1) {
        std.mem.writeInt(u32, buf[seed.len..][0..4], counter, .big);
        var block: [64]u8 = undefined;
        hash_into(algo, buf[0 .. seed.len + 4], &block);
        const take = @min(hl, out.len - pos);
        @memcpy(out[pos .. pos + take], block[0..take]);
        pos += take;
    }
}

// EMSA-PSS-ENCODE with salt length = hash length; `em` is em_len (== modulus byte length) bytes.
fn emsa_pss_encode(arena: std.mem.Allocator, algo: HashAlgo, payload: []const u8, em_len: usize, em_bits: usize) ![]u8 {
    const hl = hash_len(algo);
    const sl = hl;
    if (em_len < hl + sl + 2) return error.KeyTooSmall;
    var m_hash: [64]u8 = undefined;
    hash_into(algo, payload, &m_hash);
    var salt: [64]u8 = undefined;
    c.fill_random(salt[0..sl]);
    var mp: [8 + 64 + 64]u8 = undefined; // M' = 8 zero bytes || mHash || salt
    @memset(mp[0..8], 0);
    @memcpy(mp[8 .. 8 + hl], m_hash[0..hl]);
    @memcpy(mp[8 + hl .. 8 + hl + sl], salt[0..sl]);
    var big_h: [64]u8 = undefined;
    hash_into(algo, mp[0 .. 8 + hl + sl], &big_h);

    const db_len = em_len - hl - 1;
    const em = try arena.alloc(u8, em_len);
    const db = em[0..db_len]; // DB = 0x00.. || 0x01 || salt, then masked in place
    @memset(db, 0);
    db[db_len - sl - 1] = 0x01;
    @memcpy(db[db_len - sl ..], salt[0..sl]);
    const mask = try arena.alloc(u8, db_len);
    mgf1(algo, big_h[0..hl], mask);
    for (db, mask) |*x, m| x.* ^= m;
    const clear = 8 * em_len - em_bits; // zero the leftmost bits so EM < n
    if (clear > 0) db[0] &= @as(u8, 0xff) >> @intCast(clear);
    @memcpy(em[db_len .. db_len + hl], big_h[0..hl]);
    em[em_len - 1] = 0xbc;
    return em;
}

fn emsa_pss_verify(arena: std.mem.Allocator, algo: HashAlgo, payload: []const u8, em: []const u8, em_bits: usize) bool {
    const hl = hash_len(algo);
    const em_len = em.len;
    if (em_len < hl + 2 or em[em_len - 1] != 0xbc) return false;
    const db_len = em_len - hl - 1;
    const masked = em[0..db_len];
    const big_h = em[db_len .. db_len + hl];
    const clear = 8 * em_len - em_bits;
    if (clear > 0 and (masked[0] & (@as(u8, 0xff) << @intCast(8 - clear))) != 0) return false;
    const mask = arena.alloc(u8, db_len) catch return false;
    mgf1(algo, big_h, mask);
    const db = arena.alloc(u8, db_len) catch return false;
    for (db, masked, mask) |*x, md, m| x.* = md ^ m;
    if (clear > 0) db[0] &= @as(u8, 0xff) >> @intCast(clear);
    var i: usize = 0;
    while (i < db_len and db[i] == 0) i += 1;
    if (i == db_len or db[i] != 0x01) return false;
    const salt = db[i + 1 ..];
    var m_hash: [64]u8 = undefined;
    hash_into(algo, payload, &m_hash);
    const mp = arena.alloc(u8, 8 + hl + salt.len) catch return false;
    @memset(mp[0..8], 0);
    @memcpy(mp[8 .. 8 + hl], m_hash[0..hl]);
    @memcpy(mp[8 + hl ..], salt);
    var hp: [64]u8 = undefined;
    hash_into(algo, mp, &hp);
    return std.mem.eql(u8, hp[0..hl], big_h);
}

fn sign_rsa_pss(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const payload = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.signRSAPSS: payload + private key PEM required");
    const key_pem = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.signRSAPSS: payload + private key PEM required");
    const algo = hash_algo(c.arg(args, 2)) orelse return c.type_err(h, "dover.crypto.signRSAPSS: unsupported hash");
    const enc = encoding_of(c.arg(args, 3));
    const der_bytes = pem.to_der(h.arena, key_pem) catch return c.type_err(h, "dover.crypto.signRSAPSS: invalid PEM");
    const key = rsa_priv(der_bytes) catch return c.type_err(h, "dover.crypto.signRSAPSS: not an RSA private key");
    const em_bits = bit_len(key.n) - 1;
    const em = emsa_pss_encode(h.arena, algo, payload, key.n.len, em_bits) catch return c.type_err(h, "dover.crypto.signRSAPSS: key too small for this hash");
    const sig = h.arena.alloc(u8, key.n.len) catch return c.type_err(h, "dover.crypto.signRSAPSS: out of memory");
    modexp(key.n, key.d, em, sig, false) catch return c.type_err(h, "dover.crypto.signRSAPSS: sign failed");
    return encode(h, sig, enc);
}

fn verify_rsa_pss(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const payload = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.verifyRSAPSS: payload + signature + public key PEM required");
    const sig_str = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.verifyRSAPSS: payload + signature + public key PEM required");
    const key_pem = c.arg(args, 2) orelse return c.type_err(h, "dover.crypto.verifyRSAPSS: payload + signature + public key PEM required");
    const algo = hash_algo(c.arg(args, 3)) orelse return c.type_err(h, "dover.crypto.verifyRSAPSS: unsupported hash");
    const der_bytes = pem.to_der(h.arena, key_pem) catch return c.type_err(h, "dover.crypto.verifyRSAPSS: invalid PEM");
    const key = rsa_pub(der_bytes) catch return c.type_err(h, "dover.crypto.verifyRSAPSS: not an RSA public key");
    const raw = decode(h.arena, sig_str) orelse return c.Value.from_bool(false);
    if (raw.len != key.n.len) return c.Value.from_bool(false);
    const em = h.arena.alloc(u8, key.n.len) catch return c.type_err(h, "dover.crypto.verifyRSAPSS: out of memory");
    modexp(key.n, key.e, raw, em, true) catch return c.Value.from_bool(false);
    return c.Value.from_bool(emsa_pss_verify(h.arena, algo, payload, em, bit_len(key.n) - 1));
}

// ECDSA, P-256 and P-384

const P256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const P384 = std.crypto.sign.ecdsa.EcdsaP384Sha384;

const Curve = enum { p256, p384 };

const oid_p256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 }; // 1.2.840.10045.3.1.7
const oid_p384 = [_]u8{ 0x2b, 0x81, 0x04, 0x00, 0x22 }; // 1.3.132.0.34

fn curve_of(oid: []const u8) ?Curve {
    if (std.mem.eql(u8, oid, &oid_p256)) return .p256;
    if (std.mem.eql(u8, oid, &oid_p384)) return .p384;
    return null;
}

// PKCS#8 EC private key: SEQUENCE { INTEGER, SEQUENCE{ OID ecPublicKey, OID curve }, OCTET STRING{
// ECPrivateKey{ INTEGER 1, OCTET STRING scalar, ... } } }. Returns the curve + the fixed-length scalar.
const EcPriv = struct { curve: Curve, scalar: []const u8 };
fn ec_priv(d: []const u8) !EcPriv {
    const outer = try pem.at(d, 0);
    const version = try pem.child(d, outer);
    const algo = try pem.next(d, version);
    const ec_oid = try pem.child(d, algo);
    const curve_oid = try pem.next(d, ec_oid);
    const curve = curve_of(pem.bytes_of(d, curve_oid)) orelse return pem.Error.BadDer;
    const octet = try pem.next(d, algo);
    const inner = pem.bytes_of(d, octet); // ECPrivateKey
    const seq = try pem.at(inner, 0);
    const ec_ver = try pem.child(inner, seq);
    const scalar_oct = try pem.next(inner, ec_ver);
    return .{ .curve = curve, .scalar = pem.bytes_of(inner, scalar_oct) };
}

// SPKI EC public key: SEQUENCE { SEQUENCE{ OID ecPublicKey, OID curve }, BIT STRING{ 04 X Y } }.
const EcPub = struct { curve: Curve, point: []const u8 };
fn ec_pub(d: []const u8) !EcPub {
    const outer = try pem.at(d, 0);
    const algo = try pem.child(d, outer);
    const ec_oid = try pem.child(d, algo);
    const curve_oid = try pem.next(d, ec_oid);
    const curve = curve_of(pem.bytes_of(d, curve_oid)) orelse return pem.Error.BadDer;
    const bit = try pem.next(d, algo);
    const content = pem.bytes_of(d, bit);
    if (content.len < 2) return pem.Error.BadDer;
    return .{ .curve = curve, .point = content[1..] }; // drop the unused-bits byte -> SEC1 point
}

fn is_der(s: ?[]const u8) bool {
    const f = s orelse return false;
    return std.mem.eql(u8, f, "der") or std.mem.eql(u8, f, "asn1") or std.mem.eql(u8, f, "DER");
}

fn ecdsa_sign(comptime E: type, h: *c.Host, scalar: []const u8, payload: []const u8, der_fmt: bool, enc: Encoding) c.Value {
    var sk_bytes: [E.SecretKey.encoded_length]u8 = @splat(0);
    if (scalar.len > sk_bytes.len) return c.type_err(h, "dover.crypto.signECDSA: bad private key");
    @memcpy(sk_bytes[sk_bytes.len - scalar.len ..], scalar); // left-pad to the field size
    const sk = E.SecretKey.fromBytes(sk_bytes) catch return c.type_err(h, "dover.crypto.signECDSA: bad private key");
    const kp = E.KeyPair.fromSecretKey(sk) catch return c.type_err(h, "dover.crypto.signECDSA: bad private key");
    const sig = kp.sign(payload, null) catch return c.type_err(h, "dover.crypto.signECDSA: sign failed");
    if (der_fmt) {
        var buf: [E.Signature.der_encoded_length_max]u8 = undefined;
        return encode(h, sig.toDer(&buf), enc);
    }
    return encode(h, &sig.toBytes(), enc);
}

fn sign_ecdsa(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const payload = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.signECDSA: payload + private key PEM required");
    const key_pem = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.signECDSA: payload + private key PEM required");
    const der_fmt = is_der(c.arg(args, 2));
    const enc = encoding_of(c.arg(args, 3));
    const der_bytes = pem.to_der(h.arena, key_pem) catch return c.type_err(h, "dover.crypto.signECDSA: invalid PEM");
    const key = ec_priv(der_bytes) catch return c.type_err(h, "dover.crypto.signECDSA: not a P-256/P-384 EC private key");
    return switch (key.curve) {
        .p256 => ecdsa_sign(P256, h, key.scalar, payload, der_fmt, enc),
        .p384 => ecdsa_sign(P384, h, key.scalar, payload, der_fmt, enc),
    };
}

fn ecdsa_verify(comptime E: type, h: *c.Host, point: []const u8, payload: []const u8, raw: []const u8) c.Value {
    const pk = E.PublicKey.fromSec1(point) catch return c.type_err(h, "dover.crypto.verifyECDSA: bad public key");
    // A fixed-length r||s is the raw form; anything else is parsed as DER.
    const sig = if (raw.len == E.Signature.encoded_length)
        E.Signature.fromBytes(raw[0..E.Signature.encoded_length].*)
    else
        (E.Signature.fromDer(raw) catch return c.Value.from_bool(false));
    sig.verify(payload, pk) catch return c.Value.from_bool(false);
    return c.Value.from_bool(true);
}

fn verify_ecdsa(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const h = c.host(ctx);
    const payload = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.verifyECDSA: payload + signature + public key PEM required");
    const sig_str = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.verifyECDSA: payload + signature + public key PEM required");
    const key_pem = c.arg(args, 2) orelse return c.type_err(h, "dover.crypto.verifyECDSA: payload + signature + public key PEM required");
    const der_bytes = pem.to_der(h.arena, key_pem) catch return c.type_err(h, "dover.crypto.verifyECDSA: invalid PEM");
    const key = ec_pub(der_bytes) catch return c.type_err(h, "dover.crypto.verifyECDSA: not a P-256/P-384 EC public key");
    const raw = decode(h.arena, sig_str) orelse return c.Value.from_bool(false);
    return switch (key.curve) {
        .p256 => ecdsa_verify(P256, h, key.point, payload, raw),
        .p384 => ecdsa_verify(P384, h, key.point, payload, raw),
    };
}

test "a key that only decodes as URL-safe base64 leaves no half-decoded bytes behind" {
    var mem: [256]u8 = undefined;
    @memset(&mem, 0);
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    // 64 characters, so the standard decoder takes it up to the '-' near the end.
    const key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKiss-_-_";
    const std_len = try std.base64.standard.Decoder.calcSizeForSlice(key);
    const out = b64_any(fba.allocator(), key) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0xbf), out[out.len - 1]);
    // The standard decoder's buffer came first in the arena and is all zero again.
    try std.testing.expect(@intFromPtr(out.ptr) >= @intFromPtr(&mem) + std_len);
    for (mem[0..std_len]) |b| try std.testing.expectEqual(@as(u8, 0), b);
}
