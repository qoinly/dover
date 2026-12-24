const std = @import("std");

// Authenticated encryption for the variable store. Two framings over std's
// XChaCha20-Poly1305:
//
//   at-rest   DVAR | ver(1) | nonce(24) | ciphertext | tag(16)
//   export    DVEX | ver(1) | salt(16)  | nonce(24)  | ciphertext | tag(16)
//
// At-rest uses the 32-byte machine key from the OS keychain. Export derives its
// key from a user passphrase with Argon2id + a random salt, so the bundle is
// self-contained and opens on any machine given the passphrase. The header
// (magic + version, plus the salt for export) is the AEAD's associated data, so
// tampering with it fails authentication.

const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const argon2 = std.crypto.pwhash.argon2;

pub const KEY_LEN = Aead.key_length; // 32
const NONCE_LEN = Aead.nonce_length; // 24
const TAG_LEN = Aead.tag_length; // 16
const SALT_LEN = 16;
const VERSION: u8 = 1;
const MAGIC_AT_REST = "DVAR";
const MAGIC_EXPORT = "DVEX";
const MAGIC_BOUND = "DVBD";

// OWASP argon2id baseline: 19 MiB, 2 passes, 1 lane. Fast enough for a rare export or import,
// still expensive to brute force.
const ARGON = argon2.Params{ .t = 2, .m = 19 * 1024, .p = 1 };

pub const Error = error{ BadFormat, AuthFailed } || std.mem.Allocator.Error;

pub fn seal(a: std.mem.Allocator, io: std.Io, key: [KEY_LEN]u8, plaintext: []const u8) Error![]u8 {
    const head_len = MAGIC_AT_REST.len + 1 + NONCE_LEN;
    const out = try a.alloc(u8, head_len + plaintext.len + TAG_LEN);
    errdefer a.free(out);
    @memcpy(out[0..MAGIC_AT_REST.len], MAGIC_AT_REST);
    out[MAGIC_AT_REST.len] = VERSION;
    const ad = out[0 .. MAGIC_AT_REST.len + 1];
    var nonce: [NONCE_LEN]u8 = undefined;
    io.random(&nonce);
    @memcpy(out[MAGIC_AT_REST.len + 1 .. head_len], &nonce);
    encrypt_into(out[head_len..], plaintext, ad, nonce, key);
    return out;
}

pub fn open(a: std.mem.Allocator, key: [KEY_LEN]u8, framed: []const u8) Error![]u8 {
    const head_len = MAGIC_AT_REST.len + 1 + NONCE_LEN;
    if (framed.len < head_len + TAG_LEN) return error.BadFormat;
    if (!std.mem.eql(u8, framed[0..MAGIC_AT_REST.len], MAGIC_AT_REST)) return error.BadFormat;
    if (framed[MAGIC_AT_REST.len] != VERSION) return error.BadFormat;
    const ad = framed[0 .. MAGIC_AT_REST.len + 1];
    const nonce = framed[MAGIC_AT_REST.len + 1 ..][0..NONCE_LEN].*;
    return decrypt_alloc(a, framed[head_len..], ad, nonce, key);
}

// At rest under the machine key, bound to a context the reader must name again, so a blob sealed
// for one use never opens as another (the variable store's `seal` names none).
//   bound     DVBD | ver(1) | nonce(24) | ciphertext | tag(16), associated data = header ++ context
pub fn seal_bound(a: std.mem.Allocator, io: std.Io, key: [KEY_LEN]u8, plaintext: []const u8, context: []const u8) Error![]u8 {
    const head_len = MAGIC_BOUND.len + 1 + NONCE_LEN;
    const out = try a.alloc(u8, head_len + plaintext.len + TAG_LEN);
    errdefer a.free(out);
    @memcpy(out[0..MAGIC_BOUND.len], MAGIC_BOUND);
    out[MAGIC_BOUND.len] = VERSION;
    var nonce: [NONCE_LEN]u8 = undefined;
    io.random(&nonce);
    @memcpy(out[MAGIC_BOUND.len + 1 .. head_len], &nonce);
    const ad = try std.mem.concat(a, u8, &.{ out[0 .. MAGIC_BOUND.len + 1], context });
    defer a.free(ad);
    encrypt_into(out[head_len..], plaintext, ad, nonce, key);
    return out;
}

pub fn open_bound(a: std.mem.Allocator, key: [KEY_LEN]u8, framed: []const u8, context: []const u8) Error![]u8 {
    const head_len = MAGIC_BOUND.len + 1 + NONCE_LEN;
    if (framed.len < head_len + TAG_LEN) return error.BadFormat;
    if (!std.mem.eql(u8, framed[0..MAGIC_BOUND.len], MAGIC_BOUND)) return error.BadFormat;
    if (framed[MAGIC_BOUND.len] != VERSION) return error.BadFormat;
    const nonce = framed[MAGIC_BOUND.len + 1 ..][0..NONCE_LEN].*;
    const ad = try std.mem.concat(a, u8, &.{ framed[0 .. MAGIC_BOUND.len + 1], context });
    defer a.free(ad);
    return decrypt_alloc(a, framed[head_len..], ad, nonce, key);
}

pub fn seal_passphrase(a: std.mem.Allocator, io: std.Io, passphrase: []const u8, plaintext: []const u8) Error![]u8 {
    return seal_passphrase_bound(a, io, passphrase, plaintext, "");
}

pub fn open_passphrase(a: std.mem.Allocator, io: std.Io, passphrase: []const u8, framed: []const u8) Error![]u8 {
    return open_passphrase_bound(a, io, passphrase, framed, "");
}

fn seal_passphrase_bound(a: std.mem.Allocator, io: std.Io, passphrase: []const u8, plaintext: []const u8, bound: []const u8) Error![]u8 {
    var pk = try PassKey.fresh(a, io, passphrase);
    defer pk.wipe();
    return pk.seal(a, io, plaintext, bound);
}

fn open_passphrase_bound(a: std.mem.Allocator, io: std.Io, passphrase: []const u8, framed: []const u8, bound: []const u8) Error![]u8 {
    var pk = try PassKey.of_box(a, io, passphrase, framed);
    defer pk.wipe();
    return pk.open(a, framed, bound);
}

// dest = ciphertext(plaintext.len) || tag(16).
fn encrypt_into(dest: []u8, plaintext: []const u8, ad: []const u8, nonce: [NONCE_LEN]u8, key: [KEY_LEN]u8) void {
    var tag: [TAG_LEN]u8 = undefined;
    Aead.encrypt(dest[0..plaintext.len], &tag, plaintext, ad, nonce, key);
    @memcpy(dest[plaintext.len..], &tag);
}

// body = ciphertext || tag(16). Returns the decrypted plaintext, or AuthFailed.
fn decrypt_alloc(a: std.mem.Allocator, body: []const u8, ad: []const u8, nonce: [NONCE_LEN]u8, key: [KEY_LEN]u8) Error![]u8 {
    if (body.len < TAG_LEN) return error.BadFormat;
    const ct = body[0 .. body.len - TAG_LEN];
    const tag = body[body.len - TAG_LEN ..][0..TAG_LEN].*;
    const m = try a.alloc(u8, ct.len);
    errdefer a.free(m);
    Aead.decrypt(m, ct, tag, ad, nonce, key) catch return error.AuthFailed;
    return m;
}

fn derive(a: std.mem.Allocator, io: std.Io, passphrase: []const u8, salt: [SALT_LEN]u8) Error![KEY_LEN]u8 {
    var key: [KEY_LEN]u8 = undefined;
    argon2.kdf(a, &key, passphrase, &salt, ARGON, .argon2id, io) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed, // params never invalid here; treat as failure
    };
    return key;
}

const testing = std.testing;
const test_io = std.Io.Threaded.global_single_threaded.io();

test "at-rest seal/open round trips" {
    const a = testing.allocator;
    var key: [KEY_LEN]u8 = undefined;
    test_io.random(&key);
    const msg = "active_environment = \"env_prod\"\n";
    const sealed = try seal(a, test_io, key, msg);
    defer a.free(sealed);
    try testing.expect(std.mem.startsWith(u8, sealed, "DVAR"));
    try testing.expect(std.mem.indexOf(u8, sealed, "env_prod") == null);
    const out = try open(a, key, sealed);
    defer a.free(out);
    try testing.expectEqualStrings(msg, out);
}

test "at-rest wrong key and tamper fail authentication" {
    const a = testing.allocator;
    var key: [KEY_LEN]u8 = undefined;
    test_io.random(&key);
    const sealed = try seal(a, test_io, key, "secret");
    defer a.free(sealed);

    var bad = key;
    bad[0] +%= 1;
    try testing.expectError(error.AuthFailed, open(a, bad, sealed));

    const tampered = try a.dupe(u8, sealed);
    defer a.free(tampered);
    tampered[tampered.len - 1] +%= 1; // flip a tag byte
    try testing.expectError(error.AuthFailed, open(a, key, tampered));
}

test "a bound seal opens only under its own context and never as the variable store" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const key: [KEY_LEN]u8 = @splat(7);
    const framed = try seal_bound(a, io, key, "code\nverifier", "ctx one");
    defer a.free(framed);
    const plain = try open_bound(a, key, framed, "ctx one");
    defer a.free(plain);
    try std.testing.expectEqualStrings("code\nverifier", plain);
    try std.testing.expectError(error.AuthFailed, open_bound(a, key, framed, "ctx two"));
    try std.testing.expectError(error.BadFormat, open(a, key, framed));
    const vars = try seal(a, io, key, "vars");
    defer a.free(vars);
    try std.testing.expectError(error.BadFormat, open_bound(a, key, vars, "ctx one"));
}

test "empty plaintext round trips" {
    const a = testing.allocator;
    var key: [KEY_LEN]u8 = undefined;
    test_io.random(&key);
    const sealed = try seal(a, test_io, key, "");
    defer a.free(sealed);
    const out = try open(a, key, sealed);
    defer a.free(out);
    try testing.expectEqual(@as(usize, 0), out.len);
}

test "bad magic and short input are rejected" {
    const a = testing.allocator;
    var key: [KEY_LEN]u8 = undefined;
    test_io.random(&key);
    try testing.expectError(error.BadFormat, open(a, key, "nope"));
    try testing.expectError(error.BadFormat, open(a, key, "DVAR\x01short"));
}

test "passphrase export round trips and rejects wrong passphrase" {
    const a = testing.allocator;
    const msg = "token = \"s3cr3t\"\n";
    const sealed = try seal_passphrase(a, test_io, "correct horse", msg);
    defer a.free(sealed);
    try testing.expect(std.mem.startsWith(u8, sealed, "DVEX"));

    const out = try open_passphrase(a, test_io, "correct horse", sealed);
    defer a.free(out);
    try testing.expectEqualStrings(msg, out);

    try testing.expectError(error.AuthFailed, open_passphrase(a, test_io, "wrong passphrase", sealed));
}

// A passphrase key held across the steps of a box whose associated data is only known late
// (a file's content, written before the box): derive once, show `check` in the clear, seal
// last. Opening derives again from the box's salt; a `check` that matches tells a right
// passphrase from a changed file, which then fails to open.
pub const PassKey = struct {
    key: [KEY_LEN]u8,
    salt: [SALT_LEN]u8,

    pub fn fresh(a: std.mem.Allocator, io: std.Io, passphrase: []const u8) Error!PassKey {
        var salt: [SALT_LEN]u8 = undefined;
        io.random(&salt);
        return .{ .key = try derive(a, io, passphrase, salt), .salt = salt };
    }

    // The key for an existing box, from the salt in its header.
    pub fn of_box(a: std.mem.Allocator, io: std.Io, passphrase: []const u8, framed: []const u8) Error!PassKey {
        const head_len = MAGIC_EXPORT.len + 1 + SALT_LEN + NONCE_LEN;
        if (framed.len < head_len + TAG_LEN) return error.BadFormat;
        if (!std.mem.eql(u8, framed[0..MAGIC_EXPORT.len], MAGIC_EXPORT)) return error.BadFormat;
        if (framed[MAGIC_EXPORT.len] != VERSION) return error.BadFormat;
        const salt = framed[MAGIC_EXPORT.len + 1 ..][0..SALT_LEN].*;
        return .{ .key = try derive(a, io, passphrase, salt), .salt = salt };
    }

    pub fn wipe(self: *PassKey) void {
        std.crypto.secureZero(u8, &self.key);
    }

    // A value that shows whether a passphrase is the right one without opening anything.
    pub fn check(self: *const PassKey) [32]u8 {
        var out: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&out, "dover export passphrase check", &self.key);
        return out;
    }

    pub fn checks(self: *const PassKey, expected: [32]u8) bool {
        return std.crypto.timing_safe.eql([32]u8, self.check(), expected);
    }

    // A DVEX box (as seal_passphrase) whose associated data also covers `bound`.
    pub fn seal(self: *const PassKey, a: std.mem.Allocator, io: std.Io, plaintext: []const u8, bound: []const u8) Error![]u8 {
        const head_len = MAGIC_EXPORT.len + 1 + SALT_LEN + NONCE_LEN;
        const out = try a.alloc(u8, head_len + plaintext.len + TAG_LEN);
        errdefer a.free(out);
        @memcpy(out[0..MAGIC_EXPORT.len], MAGIC_EXPORT);
        out[MAGIC_EXPORT.len] = VERSION;
        @memcpy(out[MAGIC_EXPORT.len + 1 ..][0..SALT_LEN], &self.salt);
        var nonce: [NONCE_LEN]u8 = undefined;
        io.random(&nonce);
        @memcpy(out[MAGIC_EXPORT.len + 1 + SALT_LEN ..][0..NONCE_LEN], &nonce);
        const ad = try std.mem.concat(a, u8, &.{ out[0 .. MAGIC_EXPORT.len + 1 + SALT_LEN], bound });
        defer a.free(ad);
        encrypt_into(out[head_len..], plaintext, ad, nonce, self.key);
        return out;
    }

    pub fn open(self: *const PassKey, a: std.mem.Allocator, framed: []const u8, bound: []const u8) Error![]u8 {
        const head_len = MAGIC_EXPORT.len + 1 + SALT_LEN + NONCE_LEN;
        if (framed.len < head_len + TAG_LEN) return error.BadFormat;
        if (!std.mem.eql(u8, framed[MAGIC_EXPORT.len + 1 ..][0..SALT_LEN], &self.salt)) return error.BadFormat;
        const nonce = framed[MAGIC_EXPORT.len + 1 + SALT_LEN ..][0..NONCE_LEN].*;
        const ad = try std.mem.concat(a, u8, &.{ framed[0 .. MAGIC_EXPORT.len + 1 + SALT_LEN], bound });
        defer a.free(ad);
        return decrypt_alloc(a, framed[head_len..], ad, nonce, self.key);
    }
};

// An allocator that wipes memory as it gives it back: back an arena that holds decrypted
// values with it, and nothing of them is left in freed memory.
pub const Zeroing = struct {
    child: std.mem.Allocator,

    pub fn allocator(self: *Zeroing) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Zeroing = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, al, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Zeroing = @ptrCast(@alignCast(ctx));
        if (new_len < mem.len) std.crypto.secureZero(u8, mem[new_len..]);
        return self.child.rawResize(mem, al, new_len, ra);
    }
    // Never moved in place: a move would free the old bytes unwiped.
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
        const self: *Zeroing = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, mem);
        self.child.rawFree(mem, al, ra);
    }
};

test "a box bound to content opens only over the same content, and the check tells the passphrase" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const a = std.testing.allocator;
    var pk = try PassKey.fresh(a, io, "pass phrase");
    defer pk.wipe();
    const box = try pk.seal(a, io, "values", "content-1");
    defer a.free(box);

    var right = try PassKey.of_box(a, io, "pass phrase", box);
    defer right.wipe();
    try std.testing.expect(right.checks(pk.check()));
    try std.testing.expectError(error.AuthFailed, right.open(a, box, "content-2"));
    const plain = try right.open(a, box, "content-1");
    defer a.free(plain);
    try std.testing.expectEqualStrings("values", plain);

    var wrong = try PassKey.of_box(a, io, "not it", box);
    defer wrong.wipe();
    try std.testing.expect(!wrong.checks(pk.check()));
}

test "the zeroing allocator wipes what it frees" {
    var backing: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    var z = Zeroing{ .child = fba.allocator() };
    const za = z.allocator();
    const buf = try za.alloc(u8, 16);
    @memcpy(buf, "sixteen secrets!");
    const at = @intFromPtr(buf.ptr) - @intFromPtr(&backing);
    za.free(buf);
    for (backing[at..][0..16]) |b| try std.testing.expectEqual(@as(u8, 0), b);
}
