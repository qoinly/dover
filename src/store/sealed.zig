const std = @import("std");
const crypt = @import("crypt.zig");

// A file sealed on this device: XChaCha20-Poly1305 under a key derived from this device's key
// and a workspace's variables key, in a frame whose authenticated header names the workspace
// and the request it was written for, so a file moved under another one's name never opens.
// Kept responses and watched values each use their own magic, version and derivation info.

pub const Key = [crypt.KEY_LEN]u8;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;

pub const Frame = struct {
    magic: *const [4]u8,
    version: u8,

    fn head_len(_: Frame) usize {
        return 4 + 1 + Aead.nonce_length;
    }
};

pub const overhead = 4 + 1 + Aead.nonce_length + Aead.tag_length;

// The sealing key: a teammate holding the variables key lacks this device's, and a device
// removed from a team lacks the team's, so neither opens a file on its own.
pub fn derive(device: Key, vars: Key, comptime info: []const u8) Key {
    std.debug.assert(device.len == vars.len);
    std.debug.assert(info.len > 0);
    const prk = Hkdf.extract(&vars, &device);
    var out: Key = undefined;
    Hkdf.expand(&out, info, prk);
    std.debug.assert(!std.mem.eql(u8, &out, &device));
    return out;
}

// The header and the names it stands for, authenticated with the ciphertext.
fn ad_into(buf: []u8, head: []const u8, ws: []const u8, rid: []const u8) ![]const u8 {
    std.debug.assert(head.len == 4 + 1 + Aead.nonce_length);
    return std.fmt.bufPrint(buf, "{s}{d}:{s}{d}:{s}", .{ head, ws.len, ws, rid.len, rid });
}

pub fn seal(
    a: std.mem.Allocator,
    io: std.Io,
    key: Key,
    frame: Frame,
    ws: []const u8,
    rid: []const u8,
    plain: []const u8,
) ![]u8 {
    const head = frame.head_len();
    const out = try a.alloc(u8, head + plain.len + Aead.tag_length);
    @memcpy(out[0..4], frame.magic);
    out[4] = frame.version;
    io.random(out[5..head]);
    var adb: [64 + 2 * 300]u8 = undefined;
    const ad = try ad_into(&adb, out[0..head], ws, rid);
    const nonce = out[5..][0..Aead.nonce_length].*;
    const tag = out[out.len - Aead.tag_length ..][0..Aead.tag_length];
    Aead.encrypt(out[head .. out.len - Aead.tag_length], tag, plain, ad, nonce, key);
    std.debug.assert(out.len == plain.len + overhead);
    return out;
}

pub fn open(
    a: std.mem.Allocator,
    key: Key,
    frame: Frame,
    ws: []const u8,
    rid: []const u8,
    framed: []const u8,
) ![]u8 {
    const head = frame.head_len();
    if (framed.len < head + Aead.tag_length) return error.BadFormat;
    if (!std.mem.eql(u8, framed[0..4], frame.magic)) return error.BadFormat;
    if (framed[4] != frame.version) return error.BadFormat;
    var adb: [64 + 2 * 300]u8 = undefined;
    const ad = ad_into(&adb, framed[0..head], ws, rid) catch return error.BadFormat;
    const nonce = framed[5..][0..Aead.nonce_length].*;
    const tag = framed[framed.len - Aead.tag_length ..][0..Aead.tag_length].*;
    const ct = framed[head .. framed.len - Aead.tag_length];
    const plain = try a.alloc(u8, ct.len);
    Aead.decrypt(plain, ct, tag, ad, nonce, key) catch return error.AuthFailed;
    return plain;
}

test "a sealed file opens only under its own key, names and frame" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = derive(@splat(1), @splat(2), "test-v1");
    const f: Frame = .{ .magic = "TEST", .version = 1 };
    const framed = try seal(a, io, k, f, "ws", "r1", "hello");
    try std.testing.expectEqualStrings("hello", try open(a, k, f, "ws", "r1", framed));
    try std.testing.expectError(error.AuthFailed, open(a, k, f, "ws", "r2", framed));
    try std.testing.expectError(error.AuthFailed, open(a, k, f, "wx", "r1", framed));
    const other = derive(@splat(1), @splat(2), "test-v2");
    try std.testing.expectError(error.AuthFailed, open(a, other, f, "ws", "r1", framed));
    const g: Frame = .{ .magic = "TEST", .version = 2 };
    try std.testing.expectError(error.BadFormat, open(a, k, g, "ws", "r1", framed));
}
