const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha512 = std.crypto.auth.hmac.sha2.HmacSha512;
const Aes256 = std.crypto.core.aes.Aes256;

// Reads a SQLCipher-4 database the way Dover Legacy wrote it: whole-file
// encryption with SQLCipher 4 defaults (AES-256-CBC + HMAC-SHA512, 4096-byte pages,
// PBKDF2-HMAC-SHA512). Dover Legacy supplies a raw 32-byte key (PRAGMA key = x'..'),
// so the passphrase KDF is bypassed; only the fast HMAC-key derivation runs.
//
// Decryption is pure std.crypto, so nothing links a C SQLite.

pub const PAGE: usize = 4096;
// Per-page trailer: 16-byte AES IV + 64-byte HMAC-SHA512, kept out of SQLite's reach
// via the page's reserved-bytes region.
pub const RESERVE: usize = 80;
pub const USABLE: usize = PAGE - RESERVE;

const HMAC_SALT_MASK: u8 = 0x3a;
const KEY_LEN = 32;
const DB_KEY_DOMAIN = "dover-db-v1";
const SQLITE_MAGIC = "SQLite format 3\x00";

pub const Error = error{ NotSqlcipher, WrongKeyOrCorrupt, OutOfMemory };

// Dover Legacy's DB key: SHA-256(master || "dover-db-v1"), used as SQLCipher's raw key.
pub fn derive_db_key(master: [KEY_LEN]u8) [KEY_LEN]u8 {
    var h = Sha256.init(.{});
    h.update(&master);
    h.update(DB_KEY_DOMAIN);
    var out: [KEY_LEN]u8 = undefined;
    h.final(&out);
    return out;
}

// Decrypt every page and return a plaintext SQLite image the reader can parse. Each
// page's HMAC is verified; a mismatch on page 1 means the key is wrong (or the file is
// corrupt/not SQLCipher). Caller owns the returned slice.
pub fn decrypt(a: std.mem.Allocator, cipher: []const u8, db_key: [KEY_LEN]u8) Error![]u8 {
    if (cipher.len < PAGE or cipher.len % PAGE != 0) return error.NotSqlcipher;

    // HMAC key = PBKDF2-HMAC-SHA512(db_key, salt ^ 0x3a, 2, key_sz). The output
    // length is the cipher key size (32), not the hash size.
    const salt = cipher[0..16].*;
    var hmac_salt: [16]u8 = undefined;
    for (salt, 0..) |b, i| hmac_salt[i] = b ^ HMAC_SALT_MASK;
    var hmac_key: [KEY_LEN]u8 = undefined;
    std.crypto.pwhash.pbkdf2(&hmac_key, &db_key, &hmac_salt, 2, HmacSha512) catch unreachable;

    const out = try a.alloc(u8, cipher.len);
    errdefer a.free(out);
    @memset(out, 0);

    const aes = Aes256.initDec(db_key);
    const page_count = cipher.len / PAGE;
    var pg: usize = 0;
    while (pg < page_count) : (pg += 1) {
        const page = cipher[pg * PAGE ..][0..PAGE];
        // Page 1's first 16 bytes hold the plaintext salt in place of the header magic.
        const body_off: usize = if (pg == 0) 16 else 0;
        const ct = page[body_off .. PAGE - RESERVE];
        const iv = page[PAGE - RESERVE .. PAGE - RESERVE + 16];
        const stored = page[PAGE - RESERVE + 16 .. PAGE][0..64];

        var mac = HmacSha512.init(&hmac_key);
        mac.update(ct);
        mac.update(iv);
        var pgno_le: [4]u8 = undefined;
        std.mem.writeInt(u32, &pgno_le, @intCast(pg + 1), .little);
        mac.update(&pgno_le);
        var calc: [64]u8 = undefined;
        mac.final(&calc);
        if (!std.crypto.timing_safe.eql([64]u8, calc, stored.*)) return error.WrongKeyOrCorrupt;

        const dst = out[pg * PAGE + body_off ..][0..ct.len];
        cbc_decrypt(aes, dst, ct, iv[0..16].*);
    }
    // Restore page 1's header magic (SQLCipher replaced it with the salt on disk).
    @memcpy(out[0..16], SQLITE_MAGIC);
    return out;
}

fn cbc_decrypt(aes: anytype, dst: []u8, src: []const u8, iv: [16]u8) void {
    std.debug.assert(src.len % 16 == 0 and dst.len == src.len);
    var prev = iv;
    var off: usize = 0;
    while (off < src.len) : (off += 16) {
        var blk: [16]u8 = undefined;
        aes.decrypt(&blk, src[off..][0..16]);
        for (0..16) |i| blk[i] ^= prev[i];
        @memcpy(dst[off..][0..16], &blk);
        prev = src[off..][0..16].*;
    }
}

const testing = std.testing;

test "derive_db_key is SHA-256(master || domain)" {
    const master: [KEY_LEN]u8 = @splat(9);
    var h = Sha256.init(.{});
    h.update(&master);
    h.update(DB_KEY_DOMAIN);
    var want: [KEY_LEN]u8 = undefined;
    h.final(&want);
    try testing.expectEqualSlices(u8, &want, &derive_db_key(master));
}

test "decrypt rejects non-page-aligned input" {
    try testing.expectError(error.NotSqlcipher, decrypt(testing.allocator, "abc", @splat(0)));
}
