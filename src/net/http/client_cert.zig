// Client certificate for mutual-TLS: parse a PEM cert chain + private key (RSA or EC P-256) into an
// Identity, and expose a signer the TLS client uses for the CertificateVerify. std.crypto verifies
// RSA but cannot sign it, so RSA-PSS is built here on std.crypto.ff modular exponentiation (the same
// approach as the scripting-side signer); ECDSA P-256 signs directly through std.crypto.

const std = @import("std");
const tls = std.crypto.tls;
const pem = @import("../../scripting/lib/pem.zig");
const tls_client = @import("tls_client.zig");

const RSA_BITS = 4096;
const Modulus = std.crypto.ff.Modulus(RSA_BITS);
const Fe = Modulus.Fe;
const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = error{ BadCertPem, BadKeyPem, UnsupportedKey };

pub const Identity = struct {
    certs: []const []const u8, // DER, leaf first
    key: Key,

    pub const Key = union(enum) {
        rsa: struct { n: []const u8, d: []const u8 },
        ec_p256: EcdsaP256.SecretKey,
    };

    fn scheme(self: *const Identity) tls.SignatureScheme {
        return switch (self.key) {
            .rsa => .rsa_pss_rsae_sha256,
            .ec_p256 => .ecdsa_secp256r1_sha256,
        };
    }

    // The ClientAuth the TLS client consumes. `self` must stay alive across the handshake.
    pub fn client_auth(self: *Identity) tls_client.ClientAuth {
        return .{
            .certs = self.certs,
            .scheme = self.scheme(),
            .sign_ctx = self,
            .sign_fn = sign_thunk,
        };
    }
};

fn sign_thunk(ctx: *anyopaque, msg: []const u8, out: []u8) anyerror!usize {
    const id: *Identity = @ptrCast(@alignCast(ctx));
    return switch (id.key) {
        .rsa => |k| sign_rsa_pss(k.n, k.d, msg, out),
        .ec_p256 => |sk| sign_ecdsa_p256(sk, msg, out),
    };
}

pub fn parse(arena: std.mem.Allocator, cert_pem: []const u8, key_pem: []const u8) !Identity {
    return .{
        .certs = try parse_cert_chain(arena, cert_pem),
        .key = try parse_key(arena, key_pem),
    };
}

// Every -----BEGIN CERTIFICATE----- block in the PEM, base64-decoded to DER, leaf first.
fn parse_cert_chain(arena: std.mem.Allocator, cert_pem: []const u8) ![]const []const u8 {
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    var list: std.ArrayList([]const u8) = .empty;
    var rest = cert_pem;
    while (std.mem.indexOf(u8, rest, begin)) |b| {
        const after = rest[b + begin.len ..];
        const e = std.mem.indexOf(u8, after, end) orelse return Error.BadCertPem;
        const der = try b64_decode(arena, after[0..e]);
        try list.append(arena, der);
        rest = after[e + end.len ..];
    }
    if (list.items.len == 0) return Error.BadCertPem;
    return list.toOwnedSlice(arena);
}

// Decodes base64 with embedded whitespace (a PEM body).
fn b64_decode(arena: std.mem.Allocator, body: []const u8) ![]u8 {
    var clean: std.ArrayList(u8) = .empty;
    for (body) |ch| if (!std.ascii.isWhitespace(ch)) try clean.append(arena, ch);
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(clean.items) catch return Error.BadCertPem;
    const out = try arena.alloc(u8, n);
    dec.decode(out, clean.items) catch return Error.BadCertPem;
    return out;
}

// OID contents (tag/len stripped) inside a PKCS#8 AlgorithmIdentifier.
const RSA_OID = [_]u8{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01 }; // 1.2.840.113549.1.1.1
const EC_OID = [_]u8{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01 }; // 1.2.840.10045.2.1 ecPublicKey

// The PEM label picks the format: PKCS#1 RSA / SEC1 EC / PKCS#8 (algorithm OID then decides). Trying
// parsers blind does not work: an EC key parses as a bogus RSA key without erroring.
fn parse_key(arena: std.mem.Allocator, key_pem: []const u8) !Identity.Key {
    const der = pem.to_der(arena, key_pem) catch return Error.BadKeyPem;
    if (std.mem.indexOf(u8, key_pem, "RSA PRIVATE KEY") != null) return rsa_from_pkcs1(arena, der);
    if (std.mem.indexOf(u8, key_pem, "EC PRIVATE KEY") != null) return ec_from_sec1(der);
    return pkcs8(arena, der); // "BEGIN PRIVATE KEY"
}

// PKCS#8 PrivateKeyInfo { version, AlgorithmIdentifier{ oid, params }, OCTET STRING{ key } }.
fn pkcs8(arena: std.mem.Allocator, der: []const u8) !Identity.Key {
    const outer = try pem.at(der, 0);
    const version = try pem.child(der, outer);
    const algo = try pem.next(der, version);
    const oid = try pem.child(der, algo);
    const oid_bytes = pem.bytes_of(der, oid);
    const key_octet = try pem.next(der, algo);
    const inner = pem.bytes_of(der, key_octet);
    if (std.mem.eql(u8, oid_bytes, &RSA_OID)) return rsa_from_pkcs1(arena, inner);
    if (std.mem.eql(u8, oid_bytes, &EC_OID)) return ec_from_sec1(inner);
    return Error.UnsupportedKey;
}

// PKCS#1 RSAPrivateKey { version, n, e, d, ... }. Only n + d drive the signing exponentiation.
fn rsa_from_pkcs1(arena: std.mem.Allocator, der: []const u8) !Identity.Key {
    const outer = try pem.at(der, 0);
    const version = try pem.child(der, outer);
    const n = try pem.next(der, version);
    const e = try pem.next(der, n);
    const dd = try pem.next(der, e);
    return .{ .rsa = .{ .n = try dupe(arena, pem.uint_of(der, n)), .d = try dupe(arena, pem.uint_of(der, dd)) } };
}

// SEC1 ECPrivateKey { version, privateKey OCTET STRING(32), ... }: the 32-byte scalar is the secret key.
fn ec_from_sec1(der: []const u8) !Identity.Key {
    const outer = try pem.at(der, 0);
    const version = try pem.child(der, outer);
    const pk = try pem.next(der, version);
    if (pk.identifier.tag != .octetstring) return Error.UnsupportedKey;
    const scalar = pem.bytes_of(der, pk);
    if (scalar.len != 32) return Error.UnsupportedKey;
    var buf: [32]u8 = undefined;
    @memcpy(&buf, scalar);
    const sk = EcdsaP256.SecretKey.fromBytes(buf) catch return Error.UnsupportedKey;
    return .{ .ec_p256 = sk };
}

fn dupe(arena: std.mem.Allocator, b: []const u8) ![]const u8 {
    return arena.dupe(u8, b);
}

fn sign_ecdsa_p256(sk: EcdsaP256.SecretKey, msg: []const u8, out: []u8) !usize {
    const kp = try EcdsaP256.KeyPair.fromSecretKey(sk);
    const sig = try kp.sign(msg, null); // hashes msg with SHA-256 internally
    var der_buf: [EcdsaP256.Signature.der_encoded_length_max]u8 = undefined;
    const bytes = sig.toDer(&der_buf);
    @memcpy(out[0..bytes.len], bytes);
    return bytes.len;
}

// RSASSA-PSS sign over SHA-256(msg): EMSA-PSS-ENCODE then m^d mod n.
fn sign_rsa_pss(n: []const u8, d: []const u8, msg: []const u8, out: []u8) !usize {
    const em_len = n.len;
    if (out.len < em_len or em_len > RSA_BITS / 8) return error.BufferTooSmall;
    var em: [RSA_BITS / 8]u8 = undefined;
    try emsa_pss_encode(msg, em[0..em_len], bit_len(n) - 1);
    const m = Modulus.fromBytes(n, .big) catch return error.BadKey;
    const base = Fe.fromBytes(m, em[0..em_len], .big) catch return error.BadKey;
    const exp = Fe.fromBytes(m, d, .big) catch return error.BadKey;
    const res = m.pow(base, exp) catch return error.BadKey;
    res.toBytes(out[0..em_len], .big) catch return error.BadKey;
    return em_len;
}

// EMSA-PSS-ENCODE (RFC 8017) with SHA-256 and salt length = hash length (32).
fn emsa_pss_encode(msg: []const u8, em: []u8, em_bits: usize) !void {
    const hl = 32;
    const sl = 32;
    const em_len = em.len;
    if (em_len < hl + sl + 2) return error.EncodingError;
    var m_hash: [32]u8 = undefined;
    Sha256.hash(msg, &m_hash, .{});
    var salt: [32]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&salt);
    // H = SHA-256(0x00*8 || mHash || salt)
    var mp: [8 + 32 + 32]u8 = undefined;
    @memset(mp[0..8], 0);
    @memcpy(mp[8..40], &m_hash);
    @memcpy(mp[40..72], &salt);
    var h: [32]u8 = undefined;
    Sha256.hash(&mp, &h, .{});
    // DB = 0x00... || 0x01 || salt, length em_len - hl - 1
    const db_len = em_len - hl - 1;
    const db = em[0..db_len];
    @memset(db, 0);
    db[db_len - sl - 1] = 0x01;
    @memcpy(db[db_len - sl ..], &salt);
    // maskedDB = DB xor MGF1(H)
    var mask: [RSA_BITS / 8]u8 = undefined;
    mgf1(&h, mask[0..db_len]);
    for (db, 0..) |*b, i| b.* ^= mask[i];
    // Zero the top (8*emLen - emBits) bits of the leading byte.
    const clear_bits: u3 = @intCast(8 * em_len - em_bits);
    db[0] &= @as(u8, 0xff) >> clear_bits;
    // EM = maskedDB || H || 0xbc
    @memcpy(em[db_len..][0..hl], &h);
    em[em_len - 1] = 0xbc;
}

fn mgf1(seed: []const u8, out: []u8) void {
    var counter: u32 = 0;
    var pos: usize = 0;
    while (pos < out.len) : (counter += 1) {
        var hh = Sha256.init(.{});
        hh.update(seed);
        var cbuf: [4]u8 = undefined;
        std.mem.writeInt(u32, &cbuf, counter, .big);
        hh.update(&cbuf);
        var block: [32]u8 = undefined;
        hh.final(&block);
        const take = @min(@as(usize, 32), out.len - pos);
        @memcpy(out[pos..][0..take], block[0..take]);
        pos += take;
    }
}

fn bit_len(n: []const u8) usize {
    if (n.len == 0) return 0;
    return (n.len - 1) * 8 + (8 - @clz(n[0]));
}

const testing = std.testing;

test "parse EC P-256 identity + CertificateVerify signature round-trips" {
    const cert_pem =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBdDCCARmgAwIBAgIUGGOWh0NHs6GGS2oG6BJm25MfAb4wCgYIKoZIzj0EAwIw
        \\DzENMAsGA1UEAwwEdGVzdDAeFw0yNjA3MjExMDI4MzlaFw0zNjA3MTgxMDI4Mzla
        \\MA8xDTALBgNVBAMMBHRlc3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASvZsNE
        \\iklpHDjcb0XIm70ThccqYJMT0qa2it/mHTSmkarOHZYepH7J6l0iaCfiIV60dZB9
        \\MWvzYxO6z6xk3/Pvo1MwUTAdBgNVHQ4EFgQUuvoQdseClIvxNbMccznsl670U7ww
        \\HwYDVR0jBBgwFoAUuvoQdseClIvxNbMccznsl670U7wwDwYDVR0TAQH/BAUwAwEB
        \\/zAKBggqhkjOPQQDAgNJADBGAiEA1DrGiBWG/qmAp3ED2RF1IOu2mTDZcWZD6wvM
        \\/Ysu2cwCIQCGq4MnI0jeMSyibWuF9ZKqzUI733pF4DOGwORRZK+2PQ==
        \\-----END CERTIFICATE-----
    ;
    // Throwaway key (for cert_pem above) generated for this test only; used nowhere else.
    const key_pem =
        \\-----BEGIN EC PRIVATE KEY-----
        \\MHcCAQEEIMVY0PLWOnPfQc+XIVrO3pehhaxv+3MyXXVnySVEdWzNoAoGCCqGSM49
        \\AwEHoUQDQgAEr2bDRIpJaRw43G9FyJu9E4XHKmCTE9Kmtorf5h00ppGqzh2WHqR+
        \\yepdImgn4iFetHWQfTFr82MTus+sZN/z7w==
        \\-----END EC PRIVATE KEY-----
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var id = try parse(a, cert_pem, key_pem);
    try testing.expectEqual(@as(usize, 1), id.certs.len);
    try testing.expect(id.key == .ec_p256);

    const msg = "TLS 1.3, client CertificateVerify sample";
    var sig_buf: [256]u8 = undefined;
    const n = try sign_thunk(&id, msg, &sig_buf);
    const kp = try EcdsaP256.KeyPair.fromSecretKey(id.key.ec_p256);
    const sig = try EcdsaP256.Signature.fromDer(sig_buf[0..n]);
    try sig.verify(msg, kp.public_key); // the signer produces a valid ECDSA signature
}
