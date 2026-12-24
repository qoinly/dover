// dover.crypto post-quantum functions: ML-DSA signatures (FIPS 204), ML-KEM key encapsulation
// (FIPS 203) and X-Wing, which combines X25519 with ML-KEM-768. Keys, signatures, ciphertexts and
// shared secrets are base64. A private key in base64 is the seed: 32 bytes for ML-DSA, 64 (d || z)
// for ML-KEM and 32 for X-Wing. ML-DSA and ML-KEM keys may also be PEM, PKCS#8 for private keys and
// SubjectPublicKeyInfo for public keys, as RFC 9881 (ML-DSA) and RFC 9935 (ML-KEM) define them.
// Key pairs and encapsulations leave Zig as JSON text; crypto.js turns them into objects.

const std = @import("std");
const talas = @import("talas");
const c = @import("common.zig");
const pem = @import("pem.zig");
const sign = @import("crypto_sign.zig");

const mldsa = std.crypto.sign.mldsa;
const ml_kem = std.crypto.kem.ml_kem;
const secureZero = std.crypto.secureZero;

// X-Wing (draft-connolly-cfrg-xwing-kem), named MlKem768X25519 in std after
// draft-irtf-cfrg-concrete-hybrid-kems. SHAKE256 expands the 32-byte seed into an ML-KEM-768 key
// pair and an X25519 key. The public key is the ML-KEM-768 key then the X25519 key (1216 bytes),
// the ciphertext the ML-KEM-768 ciphertext then the X25519 share (1120 bytes), and the shared
// secret is SHA3-256(ss_mlkem || ss_x25519 || ct_x25519 || pk_x25519 || "\.//^\").
const XWing = std.crypto.kem.hybrid.MlKem768X25519;

pub fn register(eng: *talas.Engine, obj: talas.Value) !void {
    try eng.set_property(obj, "__mldsaKeygen", talas.Value.from_native(mldsa_keygen));
    try eng.set_property(obj, "signMLDSA", talas.Value.from_native(sign_mldsa));
    try eng.set_property(obj, "verifyMLDSA", talas.Value.from_native(verify_mldsa));
    try eng.set_property(obj, "__mlkemKeygen", talas.Value.from_native(mlkem_keygen));
    try eng.set_property(obj, "__mlkemEncapsulate", talas.Value.from_native(mlkem_encapsulate));
    try eng.set_property(obj, "mlkemDecapsulate", talas.Value.from_native(mlkem_decapsulate));
    try eng.set_property(obj, "__hybridKeygen", talas.Value.from_native(hybrid_keygen));
    try eng.set_property(obj, "__hybridEncapsulate", talas.Value.from_native(hybrid_encapsulate));
    try eng.set_property(obj, "hybridDecapsulate", talas.Value.from_native(hybrid_decapsulate));
}

// Parameter sets

const Family = struct {
    name: []const u8,
    levels: [3]u16,
    default: u16,
    levels_text: []const u8,
    oids: [3][]const u8, // DER content of each level's algorithm OID, in `levels` order
};

const dsa = Family{
    .name = "ML-DSA",
    .levels = .{ 44, 65, 87 },
    .default = 65,
    .levels_text = "44, 65 or 87",
    .oids = .{ // 2.16.840.1.101.3.4.3.17, .18, .19
        &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x11 },
        &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x12 },
        &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x13 },
    },
};

const kem = Family{
    .name = "ML-KEM",
    .levels = .{ 512, 768, 1024 },
    .default = 768,
    .levels_text = "512, 768 or 1024",
    .oids = .{ // 2.16.840.1.101.3.4.4.1, .2, .3
        &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x04, 0x01 },
        &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x04, 0x02 },
        &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x04, 0x03 },
    },
};

fn Dsa(comptime level: u16) type {
    return switch (level) {
        44 => mldsa.MLDSA44,
        65 => mldsa.MLDSA65,
        87 => mldsa.MLDSA87,
        else => @compileError("no such ML-DSA level"),
    };
}

fn Kem(comptime level: u16) type {
    return switch (level) {
        512 => ml_kem.MLKem512,
        768 => ml_kem.MLKem768,
        1024 => ml_kem.MLKem1024,
        else => @compileError("no such ML-KEM level"),
    };
}

pub const KeyError = error{
    BadLevel,
    BadPem,
    NotBase64,
    WrongKind,
    LevelMismatch,
    BadLength,
    ExpandedOnly,
    Inconsistent,
    BadKey,
    OutOfMemory,
};

// The level argument at `i`: null when absent (undefined or null), else the number it names, or 0
// when it names none (no family has a level 0, so the check that follows refuses it).
fn level_arg(args: []const c.Value, i: usize) ?u32 {
    if (i >= args.len) return null;
    const v = args[i];
    if (v.is(.undef) or v.is(.nul)) return null;
    if (v.is(.number)) {
        const n = v.as_number();
        if (!(n >= 1 and n <= 65535) or @floor(n) != n) return 0;
        return @intFromFloat(n);
    }
    if (talas.string_bytes(v)) |s| return std.fmt.parseInt(u16, s, 10) catch 0;
    return 0;
}

fn check_level(comptime fam: Family, given: ?u32) KeyError!void {
    const g = given orelse return;
    for (fam.levels) |l| if (g == l) return;
    return KeyError.BadLevel;
}

// The level to use: the PEM key's own when it has one (a different level argument is an error),
// else the argument, else the family default.
fn pick_level(comptime fam: Family, given: ?u32, from_key: ?u16) KeyError!u16 {
    try check_level(fam, given);
    if (from_key) |k| {
        if (given) |g| if (g != k) return KeyError.LevelMismatch;
        return k;
    }
    return @intCast(given orelse fam.default);
}

// Key input

// A key as given: base64 bytes whose meaning the caller reads off the length, or the parts of a
// PEM key. Slices point into `der` or `raw`, both arena memory that `wipe` clears.
const Loaded = struct {
    der: []const u8 = "",
    raw: ?[]const u8 = null,
    level: ?u16 = null, // from the PEM's algorithm OID
    public: []const u8 = "",
    seed: ?[]const u8 = null,
    expanded: ?[]const u8 = null,

    fn wipe(self: Loaded) void {
        secureZero(u8, @constCast(self.der));
        if (self.raw) |r| secureZero(u8, @constCast(r));
    }
};

const Kind = enum { public, private };

fn is_pem(s: []const u8) bool {
    return std.mem.indexOf(u8, s, "-----BEGIN") != null;
}

fn load(arena: std.mem.Allocator, comptime fam: Family, s: []const u8, kind: Kind) KeyError!Loaded {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (!is_pem(t)) return .{ .raw = sign.b64_any(arena, t) orelse return KeyError.NotBase64 };
    const d = pem.to_der(arena, t) catch |e| return switch (e) {
        error.OutOfMemory => KeyError.OutOfMemory,
        else => KeyError.BadPem,
    };
    errdefer secureZero(u8, @constCast(d));
    var out: Loaded = switch (kind) {
        .private => pkcs8(fam, d) catch |e| return der_err(e),
        .public => spki(fam, d) catch |e| return der_err(e),
    };
    out.der = d;
    return out;
}

fn der_err(e: anyerror) KeyError {
    return switch (e) {
        error.BadDer => KeyError.BadPem,
        error.WrongKind => KeyError.WrongKind,
        else => KeyError.BadKey,
    };
}

fn is_tag(el: pem.Element, tag: pem.der.Tag) bool {
    return el.identifier.class == .universal and el.identifier.tag == tag;
}

fn inside(outer: pem.Element, el: pem.Element) bool {
    return el.slice.end <= outer.slice.end;
}

// AlgorithmIdentifier { OID } with no parameters, as both RFCs require: the OID's level.
fn oid_level(comptime fam: Family, d: []const u8, algo: pem.Element) !u16 {
    if (!is_tag(algo, .sequence)) return error.BadDer;
    const oid = try pem.child(d, algo);
    if (!is_tag(oid, .object_identifier) or oid.slice.end != algo.slice.end) return error.WrongKind;
    for (fam.oids, fam.levels) |o, l| if (std.mem.eql(u8, pem.bytes_of(d, oid), o)) return l;
    return error.WrongKind;
}

// OneAsymmetricKey (PKCS#8): SEQUENCE { INTEGER version, AlgorithmIdentifier, OCTET STRING key,
// ... }, where key is the DER of the RFC's PrivateKey CHOICE: seed [0] IMPLICIT OCTET STRING,
// expandedKey OCTET STRING, or both SEQUENCE { seed OCTET STRING, expandedKey OCTET STRING }.
fn pkcs8(comptime fam: Family, d: []const u8) !Loaded {
    const outer = try pem.at(d, 0);
    if (!is_tag(outer, .sequence) or outer.slice.end != d.len) return error.BadDer;
    const version = try pem.child(d, outer);
    if (!is_tag(version, .integer)) return error.WrongKind; // a public key starts with a SEQUENCE
    const algo = try pem.next(d, version);
    if (!inside(outer, algo)) return error.BadDer;
    const level = try oid_level(fam, d, algo);
    const octet = try pem.next(d, algo);
    if (!is_tag(octet, .octetstring) or !inside(outer, octet)) return error.BadDer;
    const inner = pem.bytes_of(d, octet);
    const key = try pem.at(inner, 0);
    if (key.slice.end != inner.len) return error.BadDer;
    var out: Loaded = .{ .level = level };
    const id = key.identifier;
    if (id.class == .context_specific and id.pc == .primitive and @backingInt(id.tag) == 0) {
        out.seed = pem.bytes_of(inner, key);
    } else if (is_tag(key, .octetstring)) {
        out.expanded = pem.bytes_of(inner, key);
    } else if (is_tag(key, .sequence)) {
        const seed = try pem.child(inner, key);
        const expanded = try pem.next(inner, seed);
        if (!is_tag(seed, .octetstring) or !is_tag(expanded, .octetstring)) return error.BadDer;
        if (expanded.slice.end != key.slice.end) return error.BadDer;
        out.seed = pem.bytes_of(inner, seed);
        out.expanded = pem.bytes_of(inner, expanded);
    } else return error.BadDer;
    return out;
}

// SubjectPublicKeyInfo: SEQUENCE { AlgorithmIdentifier, BIT STRING key }.
fn spki(comptime fam: Family, d: []const u8) !Loaded {
    const outer = try pem.at(d, 0);
    if (!is_tag(outer, .sequence) or outer.slice.end != d.len) return error.BadDer;
    const algo = try pem.child(d, outer);
    if (!is_tag(algo, .sequence)) return error.WrongKind; // a private key starts with an INTEGER
    const level = try oid_level(fam, d, algo);
    const bits = try pem.next(d, algo);
    if (!is_tag(bits, .bitstring) or bits.slice.end != outer.slice.end) return error.BadDer;
    const content = pem.bytes_of(d, bits);
    if (content.len < 1 or content[0] != 0) return error.BadDer; // the unused-bits count
    return .{ .level = level, .public = content[1..] };
}

// ML-DSA keys

fn dsa_public(comptime L: u16, l: Loaded) KeyError!Dsa(L).PublicKey {
    const D = Dsa(L);
    const bytes = l.raw orelse l.public;
    if (bytes.len != D.PublicKey.encoded_length) return KeyError.BadLength;
    return D.PublicKey.fromBytes(bytes[0..D.PublicKey.encoded_length].*) catch KeyError.BadKey;
}

// The key pair of a seed. An expanded key alone is refused: whether its parts belong together
// cannot be checked without the seed. Next to the seed it must match the one the seed gives.
fn dsa_keypair(comptime L: u16, l: Loaded) KeyError!Dsa(L).KeyPair {
    const D = Dsa(L);
    const seed = if (l.raw) |raw| blk: {
        if (raw.len == D.SecretKey.encoded_length) return KeyError.ExpandedOnly;
        break :blk raw;
    } else l.seed orelse return KeyError.ExpandedOnly;
    if (seed.len != D.seed_length) return if (l.raw != null) KeyError.BadLength else KeyError.BadKey;
    var kp = D.KeyPair.generateDeterministic(seed[0..D.seed_length].*) catch return KeyError.BadKey;
    if (l.expanded) |e| {
        const n = D.SecretKey.encoded_length;
        var mine = kp.secret_key.toBytes();
        defer secureZero(u8, &mine);
        if (e.len != n or !std.crypto.timing_safe.eql([n]u8, mine, e[0..n].*)) {
            secureZero(u8, std.mem.asBytes(&kp));
            return KeyError.Inconsistent;
        }
    }
    return kp;
}

fn dsa_verify_bytes(comptime L: u16, pk: Dsa(L).PublicKey, msg: []const u8, sig: []const u8, context: []const u8) bool {
    const D = Dsa(L);
    if (sig.len != D.Signature.encoded_length) return false;
    const s = D.Signature.fromBytes(sig[0..D.Signature.encoded_length].*) catch return false;
    s.verifyWithContext(msg, pk, context) catch return false;
    return true;
}

// ML-KEM keys

fn kem_public(comptime L: u16, l: Loaded) KeyError!Kem(L).PublicKey {
    const K = Kem(L);
    const bytes = l.raw orelse l.public;
    if (bytes.len != K.PublicKey.encoded_length) return KeyError.BadLength;
    return K.PublicKey.fromBytes(bytes[0..K.PublicKey.encoded_length]) catch KeyError.BadKey;
}

// `probe` is random bytes for the pairwise test of an expanded key.
fn kem_secret(comptime L: u16, l: Loaded, probe: *const [32]u8) KeyError!Kem(L).SecretKey {
    const K = Kem(L);
    if (l.raw) |raw| {
        if (raw.len == K.seed_length) return kem_from_seed(L, raw, null);
        return kem_expanded(L, raw, probe);
    }
    if (l.seed) |seed| {
        if (seed.len != K.seed_length) return KeyError.BadKey;
        return kem_from_seed(L, seed, l.expanded);
    }
    return kem_expanded(L, l.expanded.?, probe);
}

fn kem_from_seed(comptime L: u16, seed: []const u8, expanded: ?[]const u8) KeyError!Kem(L).SecretKey {
    const K = Kem(L);
    var kp = K.KeyPair.generateDeterministic(seed[0..K.seed_length].*) catch return KeyError.BadKey;
    defer secureZero(u8, std.mem.asBytes(&kp));
    if (expanded) |e| {
        const n = K.SecretKey.encoded_length;
        var mine = kp.secret_key.toBytes();
        defer secureZero(u8, &mine);
        if (e.len != n or !std.crypto.timing_safe.eql([n]u8, mine, e[0..n].*)) return KeyError.Inconsistent;
    }
    return kp.secret_key;
}

// An expanded decapsulation key, dk_pke || ek || H(ek) || z, checked as FIPS 203 section 7.3 asks
// (the stored hash is H(ek)) and by a pairwise test: a secret part that does not belong to the
// public part decapsulates to some other secret.
fn kem_expanded(comptime L: u16, e: []const u8, m: *const [32]u8) KeyError!Kem(L).SecretKey {
    const K = Kem(L);
    const n = K.SecretKey.encoded_length;
    const ek_len = K.PublicKey.encoded_length;
    if (e.len != n) return KeyError.BadLength;
    const ek = e[n - 64 - ek_len ..][0..ek_len];
    var h: [32]u8 = undefined;
    std.crypto.hash.sha3.Sha3_256.hash(ek, &h, .{});
    if (!std.mem.eql(u8, &h, e[n - 64 ..][0..32])) return KeyError.Inconsistent;
    var sk = K.SecretKey.fromBytes(e[0..n]) catch return KeyError.BadKey;
    errdefer secureZero(u8, std.mem.asBytes(&sk));
    const pk = K.PublicKey.fromBytes(ek) catch return KeyError.BadKey;
    var probe = pk.encapsDeterministic(m);
    defer secureZero(u8, std.mem.asBytes(&probe));
    var back = sk.decaps(&probe.ciphertext) catch return KeyError.BadKey;
    defer secureZero(u8, &back);
    if (!std.crypto.timing_safe.eql([32]u8, back, probe.shared_secret)) return KeyError.Inconsistent;
    return sk;
}

// Script errors. Messages name the function and the problem, never key bytes.

fn key_err(h: *c.Host, comptime func: []const u8, comptime fam: Family, comptime what: []const u8, e: KeyError) c.Value {
    const p = "dover.crypto." ++ func ++ ": ";
    return c.type_err(h, switch (e) {
        KeyError.BadLevel => p ++ "level must be " ++ fam.levels_text,
        KeyError.BadPem => p ++ "invalid PEM",
        KeyError.NotBase64 => p ++ "the " ++ what ++ " is neither base64 nor PEM",
        KeyError.WrongKind => p ++ "not an " ++ fam.name ++ " " ++ what,
        KeyError.LevelMismatch => p ++ "the level argument differs from the level of the PEM key",
        KeyError.BadLength => p ++ "the " ++ what ++ " length does not match " ++ fam.name ++ " at this level",
        KeyError.ExpandedOnly => p ++ "an expanded " ++ what ++ " without its seed is not supported, use the seed",
        KeyError.Inconsistent => p ++ "the parts of the " ++ what ++ " do not belong together",
        KeyError.BadKey => p ++ "invalid " ++ what,
        KeyError.OutOfMemory => p ++ "out of memory",
    });
}

// {"<a>":"<base64 x>","<b>":"<base64 y>"}, for crypto.js to parse; `y` is secret, so its text is
// wiped from the arena once the string holds it.
fn pair(h: *c.Host, comptime a: []const u8, x: []const u8, comptime b: []const u8, y: []const u8) c.Value {
    const oom = "dover.crypto: out of memory";
    const xs = sign.b64_encode(h, std.base64.standard, x) orelse return c.type_err(h, oom);
    const ys = sign.b64_encode(h, std.base64.standard, y) orelse return c.type_err(h, oom);
    defer secureZero(u8, @constCast(ys));
    const json = std.fmt.allocPrint(h.arena, "{{\"" ++ a ++ "\":\"{s}\",\"" ++ b ++ "\":\"{s}\"}}", .{ xs, ys }) catch
        return c.type_err(h, oom);
    defer secureZero(u8, json);
    return h.make_string(json) orelse c.Value.undef;
}

fn secret_b64(h: *c.Host, raw: []const u8) c.Value {
    const s = sign.b64_encode(h, std.base64.standard, raw) orelse return c.type_err(h, "dover.crypto: out of memory");
    defer secureZero(u8, @constCast(s));
    return h.make_string(s) orelse c.Value.undef;
}

// Fuel for the work done here, so a loop of these calls meets the script's instruction budget the
// way an instruction loop does: talas charges a heavy native about a sixteenth of its time at ~4 ns
// an instruction. From ReleaseSafe timings of the largest level on an Apple M-series core,
// thread start included, rounded up.
const work = struct {
    const mldsa_keygen = 4_000;
    const mldsa_sign = 8_000;
    const mldsa_verify = 2_500;
    const mlkem = 1_000;
    const xwing = 2_000;
};

// ML-DSA-87 signing peaks near 1 MiB of stack in a release build and 2.5 MiB in Debug. iOS gives
// the main thread 1 MiB in all, and talas lets a script recurse to within 128 KiB of the end, so
// every operation here runs on a thread of its own with room to spare while the script waits.
// The randomness is drawn before, on the script's thread, and the fuel charged before the work.
const op_stack_bytes = 4 << 20;

fn ResultOf(comptime f: anytype) type {
    return @typeInfo(@TypeOf(f)).@"fn".return_type.?;
}

fn off_thread(comptime f: anytype, args: anytype) error{NoThread}!ResultOf(f) {
    if (@import("builtin").single_threaded) return @call(.auto, f, args);
    const Job = struct {
        args: @TypeOf(args),
        out: ResultOf(f) = undefined,
        fn run(j: *@This()) void {
            j.out = @call(.auto, f, j.args);
        }
    };
    var job: Job = .{ .args = args };
    defer secureZero(u8, std.mem.asBytes(&job)); // seeds and secrets went in or came out here
    const t = std.Thread.spawn(.{ .stack_size = op_stack_bytes }, Job.run, .{&job}) catch return error.NoThread;
    t.join();
    return job.out;
}

fn DsaOps(comptime L: u16) type {
    const D = Dsa(L);
    return struct {
        fn keygen(seed: [D.seed_length]u8) [D.PublicKey.encoded_length]u8 {
            var kp = D.KeyPair.generateDeterministic(seed) catch unreachable; // std never fails here
            defer secureZero(u8, std.mem.asBytes(&kp.secret_key));
            return kp.public_key.toBytes();
        }

        fn sign(l: Loaded, msg: []const u8, noise: [D.noise_length]u8) KeyError![D.Signature.encoded_length]u8 {
            var kp = try dsa_keypair(L, l);
            defer secureZero(u8, std.mem.asBytes(&kp.secret_key));
            const sig = kp.sign(msg, noise) catch return KeyError.BadKey;
            return sig.toBytes();
        }

        fn verify(l: Loaded, msg: []const u8, sig: []const u8) KeyError!bool {
            return dsa_verify_bytes(L, try dsa_public(L, l), msg, sig, "");
        }
    };
}

fn KemOps(comptime L: u16) type {
    const K = Kem(L);
    return struct {
        fn keygen(seed: [K.seed_length]u8) [K.PublicKey.encoded_length]u8 {
            var kp = K.KeyPair.generateDeterministic(seed) catch unreachable; // std never fails here
            defer secureZero(u8, std.mem.asBytes(&kp.secret_key));
            return kp.public_key.toBytes();
        }

        fn encaps(l: Loaded, m: [32]u8) KeyError!K.EncapsulatedSecret {
            return (try kem_public(L, l)).encapsDeterministic(&m);
        }

        fn decaps(l: Loaded, ct: *const [K.ciphertext_length]u8, probe: [32]u8) KeyError![32]u8 {
            var sk = try kem_secret(L, l, &probe);
            defer secureZero(u8, std.mem.asBytes(&sk));
            return sk.decaps(ct) catch KeyError.BadKey;
        }
    };
}

const XWingOps = struct {
    fn keygen(seed: [XWing.SecretKey.encoded_length]u8) error{BadKey}![XWing.PublicKey.encoded_length]u8 {
        var kp = XWing.KeyPair.generateDeterministic(seed) catch return error.BadKey;
        defer secureZero(u8, std.mem.asBytes(&kp.secret_key));
        return kp.public_key.toBytes();
    }

    fn encaps(pk: *const [XWing.PublicKey.encoded_length]u8, seed: [XWing.encaps_seed_length]u8) error{BadKey}!XWing.EncapsulatedSecret {
        return XWing.PublicKey.fromBytes(pk).encapsDeterministic(&seed) catch error.BadKey;
    }

    fn decaps(sk: [XWing.SecretKey.encoded_length]u8, ct: *const [XWing.EncapsulatedSecret.ciphertext_length]u8) error{BadKey}![32]u8 {
        return XWing.SecretKey.fromBytes(&sk).decaps(ct) catch error.BadKey;
    }
};

fn no_thread(h: *c.Host, comptime func: []const u8) c.Value {
    return c.type_err(h, "dover.crypto." ++ func ++ ": could not start a thread to run on");
}

// ML-DSA

fn mldsa_keygen(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const level = pick_level(dsa, level_arg(args, 0), null) catch |e| return key_err(h, "mldsaKeygen", dsa, "key", e);
    inline for (dsa.levels) |L| if (level == L) {
        var seed: [32]u8 = undefined;
        if (!c.fill_secure(&seed)) return c.type_err(h, c.no_entropy);
        defer secureZero(u8, &seed);
        h.charge_work(work.mldsa_keygen);
        const pk = off_thread(DsaOps(L).keygen, .{seed}) catch return no_thread(h, "mldsaKeygen");
        return pair(h, "publicKey", &pk, "privateKey", &seed);
    };
    unreachable;
}

fn sign_mldsa(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const payload = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.signMLDSA: payload + private key required");
    const key = c.arg(args, 1) orelse return c.type_err(h, "dover.crypto.signMLDSA: payload + private key required");
    const given = level_arg(args, 2);
    check_level(dsa, given) catch |e| return key_err(h, "signMLDSA", dsa, "private key", e);
    const enc = sign.encoding_of(c.arg(args, 3));
    const l = load(h.arena, dsa, key, .private) catch |e| return key_err(h, "signMLDSA", dsa, "private key", e);
    defer l.wipe();
    const level = pick_level(dsa, given, l.level) catch |e| return key_err(h, "signMLDSA", dsa, "private key", e);
    var noise: [32]u8 = undefined; // hedged signing, as FIPS 204 recommends
    if (!c.fill_secure(&noise)) return c.type_err(h, c.no_entropy);
    defer secureZero(u8, &noise);
    inline for (dsa.levels) |L| if (level == L) {
        h.charge_work(work.mldsa_sign + payload.len / 64);
        const signed = off_thread(DsaOps(L).sign, .{ l, payload, noise }) catch return no_thread(h, "signMLDSA");
        const sig = signed catch |e| return key_err(h, "signMLDSA", dsa, "private key", e);
        return sign.encode(h, &sig, enc);
    };
    unreachable;
}

fn verify_mldsa(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const usage = "dover.crypto.verifyMLDSA: payload + signature + public key required";
    const payload = c.arg(args, 0) orelse return c.type_err(h, usage);
    const sig_str = c.arg(args, 1) orelse return c.type_err(h, usage);
    const key = c.arg(args, 2) orelse return c.type_err(h, usage);
    const given = level_arg(args, 3);
    check_level(dsa, given) catch |e| return key_err(h, "verifyMLDSA", dsa, "public key", e);
    const l = load(h.arena, dsa, key, .public) catch |e| return key_err(h, "verifyMLDSA", dsa, "public key", e);
    const level = pick_level(dsa, given, l.level) catch |e| return key_err(h, "verifyMLDSA", dsa, "public key", e);
    // A signature that does not decode is a false, not an error; the key is still checked.
    const sig = sign.decode(h.arena, sig_str) orelse "";
    inline for (dsa.levels) |L| if (level == L) {
        h.charge_work(work.mldsa_verify + payload.len / 64);
        const checked = off_thread(DsaOps(L).verify, .{ l, payload, sig }) catch return no_thread(h, "verifyMLDSA");
        const ok = checked catch |e| return key_err(h, "verifyMLDSA", dsa, "public key", e);
        return c.Value.from_bool(ok);
    };
    unreachable;
}

// ML-KEM

fn mlkem_keygen(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const level = pick_level(kem, level_arg(args, 0), null) catch |e| return key_err(h, "mlkemKeygen", kem, "key", e);
    var seed: [64]u8 = undefined;
    if (!c.fill_secure(&seed)) return c.type_err(h, c.no_entropy);
    defer secureZero(u8, &seed);
    inline for (kem.levels) |L| if (level == L) {
        h.charge_work(work.mlkem);
        const pk = off_thread(KemOps(L).keygen, .{seed}) catch return no_thread(h, "mlkemKeygen");
        return pair(h, "publicKey", &pk, "privateKey", &seed);
    };
    unreachable;
}

fn mlkem_encapsulate(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const key = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.mlkemEncapsulate: public key required");
    const given = level_arg(args, 1);
    check_level(kem, given) catch |e| return key_err(h, "mlkemEncapsulate", kem, "public key", e);
    const l = load(h.arena, kem, key, .public) catch |e| return key_err(h, "mlkemEncapsulate", kem, "public key", e);
    const level = pick_level(kem, given, l.level) catch |e| return key_err(h, "mlkemEncapsulate", kem, "public key", e);
    var m: [32]u8 = undefined;
    if (!c.fill_secure(&m)) return c.type_err(h, c.no_entropy);
    defer secureZero(u8, &m);
    inline for (kem.levels) |L| if (level == L) {
        h.charge_work(work.mlkem);
        const result = off_thread(KemOps(L).encaps, .{ l, m }) catch return no_thread(h, "mlkemEncapsulate");
        var enc = result catch |e| return key_err(h, "mlkemEncapsulate", kem, "public key", e);
        defer secureZero(u8, std.mem.asBytes(&enc));
        return pair(h, "ciphertext", &enc.ciphertext, "sharedSecret", &enc.shared_secret);
    };
    unreachable;
}

fn mlkem_decapsulate(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const usage = "dover.crypto.mlkemDecapsulate: ciphertext + private key required";
    const ct_str = c.arg(args, 0) orelse return c.type_err(h, usage);
    const key = c.arg(args, 1) orelse return c.type_err(h, usage);
    const given = level_arg(args, 2);
    check_level(kem, given) catch |e| return key_err(h, "mlkemDecapsulate", kem, "private key", e);
    const ct = sign.b64_any(h.arena, std.mem.trim(u8, ct_str, " \t\r\n")) orelse
        return c.type_err(h, "dover.crypto.mlkemDecapsulate: ciphertext is not base64");
    const l = load(h.arena, kem, key, .private) catch |e| return key_err(h, "mlkemDecapsulate", kem, "private key", e);
    defer l.wipe();
    const level = pick_level(kem, given, l.level) catch |e| return key_err(h, "mlkemDecapsulate", kem, "private key", e);
    var probe: [32]u8 = undefined;
    if (!c.fill_secure(&probe)) return c.type_err(h, c.no_entropy);
    defer secureZero(u8, &probe);
    inline for (kem.levels) |L| if (level == L) {
        const n = Kem(L).ciphertext_length;
        if (ct.len != n)
            return c.type_err(h, "dover.crypto.mlkemDecapsulate: the ciphertext length does not match ML-KEM at this level");
        h.charge_work(work.mlkem);
        const result = off_thread(KemOps(L).decaps, .{ l, ct[0..n], probe }) catch return no_thread(h, "mlkemDecapsulate");
        var ss = result catch |e| return key_err(h, "mlkemDecapsulate", kem, "private key", e);
        defer secureZero(u8, &ss);
        return secret_b64(h, &ss);
    };
    unreachable;
}

// X-Wing: base64 keys only, as no PEM encoding for it is settled yet.

fn hybrid_raw(h: *c.Host, comptime func: []const u8, comptime what: []const u8, s: []const u8, comptime len: usize) ?*const [len]u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (is_pem(t)) {
        _ = c.type_err(h, "dover.crypto." ++ func ++ ": hybrid keys are base64 only, not PEM");
        return null;
    }
    const raw = sign.b64_any(h.arena, t) orelse {
        _ = c.type_err(h, "dover.crypto." ++ func ++ ": the " ++ what ++ " is not base64");
        return null;
    };
    if (raw.len != len) {
        secureZero(u8, @constCast(raw));
        _ = c.type_err(h, std.fmt.comptimePrint("dover.crypto.{s}: the {s} must be {d} bytes", .{ func, what, len }));
        return null;
    }
    return raw[0..len];
}

fn hybrid_keygen(ctx: *anyopaque, _: c.Value, _: []const c.Value) c.Value {
    const h = c.host(ctx);
    var seed: [XWing.SecretKey.encoded_length]u8 = undefined;
    if (!c.fill_secure(&seed)) return c.type_err(h, c.no_entropy);
    defer secureZero(u8, &seed);
    h.charge_work(work.xwing);
    const result = off_thread(XWingOps.keygen, .{seed}) catch return no_thread(h, "hybridKeygen");
    const pk = result catch return c.type_err(h, "dover.crypto.hybridKeygen: key generation failed");
    return pair(h, "publicKey", &pk, "privateKey", &seed);
}

fn hybrid_encapsulate(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const key = c.arg(args, 0) orelse return c.type_err(h, "dover.crypto.hybridEncapsulate: public key required");
    const pk = hybrid_raw(h, "hybridEncapsulate", "public key", key, XWing.PublicKey.encoded_length) orelse return c.Value.undef;
    var seed: [XWing.encaps_seed_length]u8 = undefined;
    if (!c.fill_secure(&seed)) return c.type_err(h, c.no_entropy);
    defer secureZero(u8, &seed);
    h.charge_work(work.xwing);
    const result = off_thread(XWingOps.encaps, .{ pk, seed }) catch return no_thread(h, "hybridEncapsulate");
    var enc = result catch return c.type_err(h, "dover.crypto.hybridEncapsulate: invalid public key");
    defer secureZero(u8, std.mem.asBytes(&enc));
    return pair(h, "ciphertext", &enc.ciphertext, "sharedSecret", &enc.shared_secret);
}

fn hybrid_decapsulate(ctx: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    const h = c.host(ctx);
    const usage = "dover.crypto.hybridDecapsulate: ciphertext + private key required";
    const ct_str = c.arg(args, 0) orelse return c.type_err(h, usage);
    const key = c.arg(args, 1) orelse return c.type_err(h, usage);
    const n_ct = XWing.EncapsulatedSecret.ciphertext_length;
    const ct = sign.b64_any(h.arena, std.mem.trim(u8, ct_str, " \t\r\n")) orelse
        return c.type_err(h, "dover.crypto.hybridDecapsulate: ciphertext is not base64");
    if (ct.len != n_ct) return c.type_err(h, std.fmt.comptimePrint("dover.crypto.hybridDecapsulate: the ciphertext must be {d} bytes", .{n_ct}));
    const sk = hybrid_raw(h, "hybridDecapsulate", "private key", key, XWing.SecretKey.encoded_length) orelse return c.Value.undef;
    defer secureZero(u8, @constCast(sk));
    h.charge_work(work.xwing);
    const result = off_thread(XWingOps.decaps, .{ sk.*, ct[0..n_ct] }) catch return no_thread(h, "hybridDecapsulate");
    var ss = result catch return c.type_err(h, "dover.crypto.hybridDecapsulate: decapsulation failed");
    defer secureZero(u8, &ss);
    return secret_b64(h, &ss);
}

const testing = std.testing;
const vec = @import("testdata/pq_vectors.zig");
const rfc = @import("testdata/pq_pem.zig");

fn unhex(a: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try a.alloc(u8, s.len / 2);
    _ = try std.fmt.hexToBytes(out, s);
    return out;
}

fn expect_sha256(hex: []const u8, bytes: []const u8) !void {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    try testing.expectEqualStrings(hex, &std.fmt.bytesToHex(d, .lower));
}

const test_probe: [32]u8 = @splat(0x5a);

fn decoded_key(bytes: []const u8) Loaded {
    return .{ .raw = bytes };
}

test "ML-DSA key generation matches the ACVP keyGen vectors at every level" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (vec.mldsa_keygen) |v| {
        const seed = try unhex(a, v.seed);
        inline for (dsa.levels) |L| if (v.level == L) {
            const kp = try dsa_keypair(L, decoded_key(seed));
            try expect_sha256(v.pk_sha256, &kp.public_key.toBytes());
            try expect_sha256(v.sk_sha256, &kp.secret_key.toBytes());
        };
    }
}

test "ML-DSA verify agrees with the ACVP sigVer vectors at every level" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (vec.mldsa_sigver) |v| {
        inline for (dsa.levels) |L| if (v.level == L) {
            const pk = try dsa_public(L, decoded_key(try unhex(a, v.pk)));
            const ok = dsa_verify_bytes(L, pk, try unhex(a, v.message), try unhex(a, v.signature), try unhex(a, v.context));
            testing.expectEqual(v.pass, ok) catch |e| {
                std.debug.print("ACVP ML-DSA sigVer tcId {d}\n", .{v.tc});
                return e;
            };
        };
    }
}

test "ML-DSA signs and verifies at every level and refuses a changed payload or signature" {
    var seed: [32]u8 = undefined;
    c.fill_random(&seed);
    inline for (dsa.levels) |L| {
        const kp = try dsa_keypair(L, decoded_key(&seed));
        const sig = (try kp.sign("pay 10 to alice", null)).toBytes();
        try testing.expect(dsa_verify_bytes(L, kp.public_key, "pay 10 to alice", &sig, ""));
        try testing.expect(!dsa_verify_bytes(L, kp.public_key, "pay 99 to alice", &sig, ""));
        var bent = sig;
        bent[7] ^= 0x20;
        try testing.expect(!dsa_verify_bytes(L, kp.public_key, "pay 10 to alice", &bent, ""));
        try testing.expect(!dsa_verify_bytes(L, kp.public_key, "pay 10 to alice", sig[0 .. sig.len - 1], ""));
        try testing.expectError(KeyError.BadLength, dsa_public(L, decoded_key(sig[0..100])));
    }
}

test "ML-KEM key generation matches the ACVP keyGen vectors at every level" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (vec.mlkem_keygen) |v| {
        const seed = try std.mem.concat(a, u8, &.{ try unhex(a, v.d), try unhex(a, v.z) });
        inline for (kem.levels) |L| if (v.level == L) {
            const K = Kem(L);
            const dk = (try kem_secret(L, decoded_key(seed), &test_probe)).toBytes();
            try expect_sha256(v.dk_sha256, &dk);
            const ek_at = K.SecretKey.encoded_length - 64 - K.PublicKey.encoded_length;
            try expect_sha256(v.ek_sha256, dk[ek_at..][0..K.PublicKey.encoded_length]);
        };
    }
}

test "ML-KEM encapsulation and decapsulation match the ACVP encapDecap vectors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (vec.mlkem_encap) |v| {
        inline for (kem.levels) |L| if (v.level == L) {
            const pk = try kem_public(L, decoded_key(try unhex(a, v.ek)));
            const m = try unhex(a, v.m);
            const enc = pk.encapsDeterministic(m[0..32]);
            try expect_sha256(v.c_sha256, &enc.ciphertext);
            try testing.expectEqualSlices(u8, try unhex(a, v.k), &enc.shared_secret);
        };
    }
    for (vec.mlkem_decap) |v| {
        const K = Kem(768);
        const sk = try kem_secret(768, decoded_key(try unhex(a, v.dk)), &test_probe); // the expanded form, checked
        const ss = try sk.decaps((try unhex(a, v.c))[0..K.ciphertext_length]);
        try testing.expectEqualSlices(u8, try unhex(a, v.k), &ss);
    }
    try testing.expectError(KeyError.Inconsistent, kem_secret(768, decoded_key(try unhex(a, vec.mlkem_bad_dk.key)), &test_probe));
    try testing.expectError(KeyError.BadKey, kem_public(768, decoded_key(try unhex(a, vec.mlkem_bad_ek.key))));
}

test "ML-KEM round-trips at every level, and a wrong private key gives another secret" {
    var seed: [64]u8 = undefined;
    var other: [64]u8 = undefined;
    c.fill_random(&seed);
    c.fill_random(&other);
    inline for (kem.levels) |L| {
        const K = Kem(L);
        const kp = try K.KeyPair.generateDeterministic(seed);
        const enc = kp.public_key.encaps(std.Io.Threaded.global_single_threaded.io());
        const sk = try kem_secret(L, decoded_key(&seed), &test_probe);
        try testing.expectEqual(enc.shared_secret, try sk.decaps(&enc.ciphertext));
        const wrong = try kem_secret(L, decoded_key(&other), &test_probe);
        try testing.expect(!std.mem.eql(u8, &enc.shared_secret, &(try wrong.decaps(&enc.ciphertext))));
        try testing.expectError(KeyError.BadLength, kem_secret(L, decoded_key(seed[0..63]), &test_probe));
    }
}

test "X-Wing matches the draft's first test vector and round-trips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kp = try XWing.KeyPair.generateDeterministic((try unhex(a, vec.xwing_seed))[0..32].*);
    try expect_sha256(vec.xwing_pk_sha256, &kp.public_key.toBytes());
    const enc = try kp.public_key.encapsDeterministic((try unhex(a, vec.xwing_eseed))[0..64]);
    try expect_sha256(vec.xwing_ct_sha256, &enc.ciphertext);
    try testing.expectEqualSlices(u8, try unhex(a, vec.xwing_ss), &enc.shared_secret);
    try testing.expectEqual(enc.shared_secret, try kp.secret_key.decaps(&enc.ciphertext));
}

test "RFC 9881 ML-DSA PEM keys: seed and both forms load, the expanded form alone and a bad pair do not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pairs = .{
        .{ 44, rfc.mldsa44_seed, rfc.mldsa44_public },
        .{ 65, rfc.mldsa65_seed, rfc.mldsa65_public },
        .{ 87, rfc.mldsa87_seed, rfc.mldsa87_public },
    };
    inline for (pairs) |p| {
        const priv = try load(a, dsa, p[1], .private);
        const publ = try load(a, dsa, p[2], .public);
        try testing.expectEqual(@as(?u16, p[0]), priv.level);
        try testing.expectEqual(@as(?u16, p[0]), publ.level);
        const kp = try dsa_keypair(p[0], priv);
        const pk = try dsa_public(p[0], publ);
        try testing.expectEqualSlices(u8, &pk.toBytes(), &kp.public_key.toBytes());
    }
    const both = try dsa_keypair(44, try load(a, dsa, rfc.mldsa44_both, .private));
    try testing.expectEqualSlices(u8, &(try dsa_public(44, try load(a, dsa, rfc.mldsa44_public, .public))).toBytes(), &both.public_key.toBytes());
    try testing.expectError(KeyError.ExpandedOnly, dsa_keypair(44, try load(a, dsa, rfc.mldsa44_expanded, .private)));
    try testing.expectError(KeyError.Inconsistent, dsa_keypair(44, try load(a, dsa, rfc.mldsa44_bad_both, .private)));
    try testing.expectError(KeyError.WrongKind, load(a, dsa, rfc.mldsa44_public, .private));
    try testing.expectError(KeyError.WrongKind, load(a, dsa, rfc.mldsa44_seed, .public));
    try testing.expectError(KeyError.WrongKind, load(a, kem, rfc.mldsa44_seed, .private));
}

test "RFC 9935 ML-KEM PEM keys: every form loads and each of the RFC's bad keys is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pairs = .{
        .{ 512, rfc.mlkem512_seed, rfc.mlkem512_public },
        .{ 768, rfc.mlkem768_seed, rfc.mlkem768_public },
        .{ 768, rfc.mlkem768_expanded, rfc.mlkem768_public },
        .{ 768, rfc.mlkem768_both, rfc.mlkem768_public },
        .{ 1024, rfc.mlkem1024_seed, rfc.mlkem1024_public },
    };
    inline for (pairs) |p| {
        const sk = try kem_secret(p[0], try load(a, kem, p[1], .private), &test_probe);
        const pk = try kem_public(p[0], try load(a, kem, p[2], .public));
        const enc = pk.encaps(std.Io.Threaded.global_single_threaded.io());
        try testing.expectEqual(enc.shared_secret, try sk.decaps(&enc.ciphertext));
    }
    const bad = [_][]const u8{ rfc.mlkem512_bad_both, rfc.mlkem512_bad_secret, rfc.mlkem512_bad_hash, rfc.mlkem512_bad_z };
    for (bad) |b| {
        const l = try load(a, kem, b, .private);
        try testing.expectEqual(@as(?u16, 512), l.level);
        try testing.expectError(KeyError.Inconsistent, kem_secret(512, l, &test_probe));
    }
}

// The RFC seed form of a raw seed: what another tool exporting our base64 private key as PEM
// would write. Test-only; the script API takes PEM but hands out base64.
fn seed_pkcs8(a: std.mem.Allocator, oid: []const u8, seed: []const u8) ![]const u8 {
    const key_len = 2 + seed.len;
    const der = try std.mem.concat(a, u8, &.{
        &.{ 0x30, @intCast(3 + 2 + 2 + oid.len + 2 + key_len), 0x02, 0x01, 0x00, 0x30, @intCast(2 + oid.len), 0x06, @intCast(oid.len) },
        oid,
        &.{ 0x04, @intCast(key_len), 0x80, @intCast(seed.len) },
        seed,
    });
    const body = try a.alloc(u8, std.base64.standard.Encoder.calcSize(der.len));
    return std.mem.concat(a, u8, &.{ "-----BEGIN PRIVATE KEY-----\n", std.base64.standard.Encoder.encode(body, der), "\n-----END PRIVATE KEY-----\n" });
}

test "a base64 seed and the RFC seed PEM of it are the same key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var seed: [64]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i);
    const dsa_pem = try seed_pkcs8(a, dsa.oids[0], seed[0..32]);
    const kem_pem = try seed_pkcs8(a, kem.oids[1], &seed);
    // Built from 000102..., the DER is the RFCs' example byte for byte.
    try testing.expectEqualSlices(u8, try pem.to_der(a, rfc.mldsa44_seed), try pem.to_der(a, dsa_pem));
    try testing.expectEqualSlices(u8, try pem.to_der(a, rfc.mlkem768_seed), try pem.to_der(a, kem_pem));
    var fresh: [64]u8 = undefined;
    c.fill_random(&fresh);
    const from_pem = try dsa_keypair(44, try load(a, dsa, try seed_pkcs8(a, dsa.oids[0], fresh[0..32]), .private));
    const from_b64 = try dsa_keypair(44, try load(a, dsa, try std.fmt.allocPrint(a, "{b64}", .{fresh[0..32]}), .private));
    try testing.expectEqualSlices(u8, &from_b64.public_key.toBytes(), &from_pem.public_key.toBytes());
    const k_pem = try kem_secret(1024, try load(a, kem, try seed_pkcs8(a, kem.oids[2], &fresh), .private), &test_probe);
    const k_b64 = try kem_secret(1024, try load(a, kem, try std.fmt.allocPrint(a, "{b64}", .{&fresh}), .private), &test_probe);
    try testing.expectEqualSlices(u8, &k_b64.toBytes(), &k_pem.toBytes());
}

test "levels outside the family, a PEM level that differs from the argument and broken PEM are refused" {
    try testing.expectError(KeyError.BadLevel, pick_level(dsa, 66, null));
    try testing.expectError(KeyError.BadLevel, pick_level(kem, 0, null));
    try testing.expectError(KeyError.LevelMismatch, pick_level(dsa, 65, 44));
    try testing.expectEqual(@as(u16, 44), try pick_level(dsa, null, 44));
    try testing.expectEqual(@as(u16, 65), try pick_level(dsa, null, null));
    try testing.expectEqual(@as(u16, 768), try pick_level(kem, null, null));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(KeyError.BadPem, load(a, dsa, "-----BEGIN PRIVATE KEY-----\nMDQCAQAwCwYJ\n-----END PRIVATE KEY-----", .private));
    try testing.expectError(KeyError.BadPem, load(a, dsa, "-----BEGIN PRIVATE KEY-----\n%%%\n-----END PRIVATE KEY-----", .private));
    try testing.expectError(KeyError.NotBase64, load(a, dsa, "not a key", .private));
    // Every truncation of a valid key is refused without reading past its end.
    const d = try pem.to_der(a, rfc.mlkem768_both);
    for (0..d.len) |n| {
        const cut = try std.fmt.allocPrint(a, "-----BEGIN PRIVATE KEY-----\n{b64}\n-----END PRIVATE KEY-----", .{d[0..n]});
        if (load(a, kem, cut, .private)) |_| return error.TestUnexpectedResult else |_| {}
    }
}
