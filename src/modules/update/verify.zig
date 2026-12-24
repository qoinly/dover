const std = @import("std");
const keys = @import("keys.zig");

// The update manifest's signature check, std only. The signing tool makes the signature; this
// file carries its own copy of the framing rather than importing the tool's, and the shared test
// vector in testdata/update keeps the two in step.
//
//   manifest.sig   DVUP | ver(1) | key id(32) | ed25519 sig(64) | ml-dsa-65 sig(3309)
//   msg            len(channel) | channel | the manifest's exact bytes
//   Ed25519        signs len(ctx) | ctx | msg
//   ML-DSA-65      signs msg with ctx as its context string
//   ctx            "dover-update-v1"
//
// Both halves must verify: the signature holds while either scheme is unbroken.

const Ed25519 = keys.Ed25519;
const MlDsa = keys.MlDsa;

pub const CTX = "dover-update-v1";
const SIG_MAGIC = "DVUP";
const SIG_VER: u8 = 1;
const ED_SIG_LEN = Ed25519.Signature.encoded_length; // 64
const DSA_SIG_LEN = MlDsa.Signature.encoded_length; // 3309
pub const SIG_FILE_LEN = SIG_MAGIC.len + 1 + keys.ID_LEN + ED_SIG_LEN + DSA_SIG_LEN; // 3410
pub const MAX_CHANNEL = 16;
// sign-update's limit: the framed message (channel byte, channel, manifest) fits in 16 KiB.
pub const MAX_MANIFEST = 16 * 1024 - 1 - MAX_CHANNEL;

comptime {
    std.debug.assert(SIG_FILE_LEN == 3410);
    std.debug.assert(CTX.len <= 255);
}

pub const Error = error{ NotConfigured, BadFormat, UnknownKey, BadSignature, TooLarge };

pub const Sig = struct {
    key_id: [keys.ID_LEN]u8,
    ed: [ED_SIG_LEN]u8,
    dsa: [DSA_SIG_LEN]u8,
};

pub fn parse_sig(bytes: []const u8) error{BadFormat}!Sig {
    if (bytes.len != SIG_FILE_LEN) return error.BadFormat;
    if (!std.mem.eql(u8, bytes[0..SIG_MAGIC.len], SIG_MAGIC)) return error.BadFormat;
    if (bytes[SIG_MAGIC.len] != SIG_VER) return error.BadFormat;
    const body = bytes[SIG_MAGIC.len + 1 ..];
    return .{
        .key_id = body[0..keys.ID_LEN].*,
        .ed = body[keys.ID_LEN..][0..ED_SIG_LEN].*,
        .dsa = body[keys.ID_LEN + ED_SIG_LEN ..][0..DSA_SIG_LEN].*,
    };
}

// The key that signed `manifest` for `channel`, when the signature names a key in `trusted` and
// both halves verify over these exact bytes. An empty `trusted` trusts nothing.
pub fn verify(trusted: []const keys.Key, channel: []const u8, manifest: []const u8, sig_bytes: []const u8) Error!*const keys.Key {
    if (trusted.len == 0) return error.NotConfigured;
    if (channel.len == 0 or channel.len > MAX_CHANNEL) return error.BadFormat;
    if (manifest.len > MAX_MANIFEST) return error.TooLarge;
    const sig = try parse_sig(sig_bytes);
    const key = keys.find(trusted, &sig.key_id) orelse return error.UnknownKey;
    const channel_len = [1]u8{@intCast(channel.len)};

    const ed_pub = Ed25519.PublicKey.fromBytes(key.ed25519) catch return error.BadSignature;
    var ev = Ed25519.Signature.fromBytes(sig.ed).verifier(ed_pub) catch return error.BadSignature;
    ev.update(&[1]u8{CTX.len});
    ev.update(CTX);
    ev.update(&channel_len);
    ev.update(channel);
    ev.update(manifest);
    ev.verify() catch return error.BadSignature;

    const dsa_pub = MlDsa.PublicKey.fromBytes(key.ml_dsa_65) catch return error.BadSignature;
    const dsa_sig = MlDsa.Signature.fromBytes(sig.dsa) catch return error.BadSignature;
    var dv = dsa_sig.verifierWithContext(dsa_pub, CTX) catch return error.BadSignature;
    dv.update(&channel_len);
    dv.update(channel);
    dv.update(manifest);
    dv.verify() catch return error.BadSignature;
    return key;
}

const testing = std.testing;

const vector_manifest = @embedFile("update_vector_manifest");
const vector_sig = @embedFile("update_vector_sig");

// The tests trust the test-vector key on their own; keys.trusted never holds it.
fn vector_key() !keys.Key {
    return keys.decode_public(@embedFile("update_vector_pub"));
}

test "the shared test vector verifies" {
    const k = try vector_key();
    const signer = try verify(&.{k}, "stable", vector_manifest, vector_sig);
    try testing.expectEqualStrings(keys.VECTOR_ID, &std.fmt.bytesToHex(signer.id, .lower));
    try testing.expectEqualSlices(u8, &k.id, &(try parse_sig(vector_sig)).key_id);
}

test "a tampered manifest fails, a flipped byte or one more newline alike" {
    const k = try vector_key();
    for ([_]usize{ 0, 30, vector_manifest.len / 2, vector_manifest.len - 2, vector_manifest.len - 1 }) |i| {
        var copy: [vector_manifest.len]u8 = vector_manifest.*;
        copy[i] ^= 1;
        try testing.expectError(error.BadSignature, verify(&.{k}, "stable", &copy, vector_sig));
    }
    const longer = vector_manifest ++ "\n";
    try testing.expectError(error.BadSignature, verify(&.{k}, "stable", longer, vector_sig));
    try testing.expectError(error.BadSignature, verify(&.{k}, "stable", vector_manifest[0 .. vector_manifest.len - 1], vector_sig));
}

test "the wrong channel fails" {
    const k = try vector_key();
    try testing.expectError(error.BadSignature, verify(&.{k}, "beta", vector_manifest, vector_sig));
    try testing.expectError(error.BadSignature, verify(&.{k}, "stablE", vector_manifest, vector_sig));
    try testing.expectError(error.BadFormat, verify(&.{k}, "", vector_manifest, vector_sig));
}

test "the wrong key fails: unknown id, or the right id over other halves" {
    const k = try vector_key();
    // A key the signature doesn't name.
    var other = k;
    other.id[0] ^= 1;
    try testing.expectError(error.UnknownKey, verify(&.{other}, "stable", vector_manifest, vector_sig));
    // A key listed under the vector's id whose halves are someone else's.
    var swapped_ed = k;
    swapped_ed.ed25519 = (try Ed25519.KeyPair.generateDeterministic(@splat(7))).public_key.toBytes();
    try testing.expectError(error.BadSignature, verify(&.{swapped_ed}, "stable", vector_manifest, vector_sig));
    var swapped_dsa = k;
    swapped_dsa.ml_dsa_65 = (try MlDsa.KeyPair.generateDeterministic(@splat(7))).public_key.toBytes();
    try testing.expectError(error.BadSignature, verify(&.{swapped_dsa}, "stable", vector_manifest, vector_sig));
    // With the right key next to a wrong one, the right one is found.
    const signer = try verify(&.{ other, k }, "stable", vector_manifest, vector_sig);
    try testing.expectEqualSlices(u8, &k.id, &signer.id);
}

test "both halves are required: each one bad alone fails" {
    const k = try vector_key();
    const ed_at = SIG_MAGIC.len + 1 + keys.ID_LEN;
    const dsa_at = ed_at + ED_SIG_LEN;
    var bad_ed: [SIG_FILE_LEN]u8 = vector_sig.*;
    bad_ed[ed_at + 7] ^= 1;
    try testing.expectError(error.BadSignature, verify(&.{k}, "stable", vector_manifest, &bad_ed));
    var bad_dsa: [SIG_FILE_LEN]u8 = vector_sig.*;
    bad_dsa[dsa_at + 500] ^= 1;
    try testing.expectError(error.BadSignature, verify(&.{k}, "stable", vector_manifest, &bad_dsa));
    var zero_ed: [SIG_FILE_LEN]u8 = vector_sig.*;
    @memset(zero_ed[ed_at..dsa_at], 0);
    try testing.expectError(error.BadSignature, verify(&.{k}, "stable", vector_manifest, &zero_ed));
    var zero_dsa: [SIG_FILE_LEN]u8 = vector_sig.*;
    @memset(zero_dsa[dsa_at..], 0);
    try testing.expectError(error.BadSignature, verify(&.{k}, "stable", vector_manifest, &zero_dsa));
}

test "a malformed signature file or no trusted key is refused before any crypto" {
    const k = try vector_key();
    try testing.expectError(error.BadFormat, verify(&.{k}, "stable", vector_manifest, vector_sig[0 .. vector_sig.len - 1]));
    try testing.expectError(error.BadFormat, verify(&.{k}, "stable", vector_manifest, vector_sig ++ "x"));
    var magic: [SIG_FILE_LEN]u8 = vector_sig.*;
    magic[0] = 'X';
    try testing.expectError(error.BadFormat, verify(&.{k}, "stable", vector_manifest, &magic));
    var ver: [SIG_FILE_LEN]u8 = vector_sig.*;
    ver[4] = 2;
    try testing.expectError(error.BadFormat, verify(&.{k}, "stable", vector_manifest, &ver));
    try testing.expectError(error.NotConfigured, verify(&.{}, "stable", vector_manifest, vector_sig));
    // The build's own list never trusts the vector, whether it is still empty or not.
    const own = verify(&keys.trusted, "stable", vector_manifest, vector_sig);
    try testing.expect(own == error.NotConfigured or own == error.UnknownKey);
    const huge: [MAX_MANIFEST + 1]u8 = @splat(' ');
    try testing.expectError(error.TooLarge, verify(&.{k}, "stable", &huge, vector_sig));
}
