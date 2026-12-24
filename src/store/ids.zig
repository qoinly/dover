const std = @import("std");

// Entity id generation. An id is `<prefix>_<22 url-safe base64 chars>` over 16
// random bytes from the OS CSPRNG (via the Io). The prefix keeps ids
// self-describing in files and logs; the 128 bits of entropy make collisions a
// non-issue. Dover Legacy ids are preserved verbatim on migration, never regenerated.

pub const Kind = enum { workspace, collection, folder, request, environment, variable, variant, example };

// Longest prefix ("folder") + '_' + 22 chars.
pub const MAX = 32;

fn prefix(kind: Kind) []const u8 {
    return switch (kind) {
        .workspace => "ws",
        .collection => "col",
        .folder => "folder",
        .request => "req",
        .environment => "env",
        .variable => "kv",
        .variant => "vnt",
        .example => "ex",
    };
}

// The longest id taken from outside (a synced copy's): the same bound the remote side checks.
pub const SAFE_MAX = 64;

// Whether `id` has a shape this app or a remote copy mints: 1 to SAFE_MAX of [A-Za-z0-9_.-],
// never "." or "..". Ids from elsewhere are checked with this before they name anything on
// disk. Minted ids ("<prefix>_<22 base64url>") and Dover Legacy UUIDs pass.
pub fn safe(id: []const u8) bool {
    comptime std.debug.assert(MAX <= SAFE_MAX); // every minted id fits
    if (id.len == 0 or id.len > SAFE_MAX) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '.', '-' => {},
        else => return false,
    };
    std.debug.assert(std.mem.indexOfScalar(u8, id, '/') == null);
    std.debug.assert(id.len <= SAFE_MAX);
    return true;
}

// Weaker than `safe`: only that `id` is one path component (not empty, no separator, NUL or
// ':', not "." or ".."). A ':' is a drive on Windows: "a:b.vars.enc" is drive-relative there.
// For a file an existing install already keeps under its id, where an odd but harmless legacy
// id must still open while a climbing one must not.
pub fn one_component(id: []const u8) bool {
    if (id.len == 0) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    if (std.mem.indexOfAny(u8, id, "/\\:\x00") != null) return false;
    std.debug.assert(id.len > 0);
    std.debug.assert(std.fs.path.basename(id).len == id.len); // std sees one component too
    return true;
}

// Writes a fresh id into `out` (which must be at least MAX bytes) and returns the
// written slice. The slice is valid as long as `out` is.
pub fn new(io: std.Io, kind: Kind, out: []u8) []const u8 {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    var enc: [22]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&enc, &raw);

    const p = prefix(kind);
    var i: usize = 0;
    @memcpy(out[0..p.len], p);
    i += p.len;
    out[i] = '_';
    i += 1;
    @memcpy(out[i .. i + enc.len], &enc);
    i += enc.len;
    return out[0..i];
}

test "ids are unique, prefixed, and non-degenerate" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var a: [MAX]u8 = undefined;
    var b: [MAX]u8 = undefined;
    const x = new(io, .request, &a);
    const y = new(io, .request, &b);
    try std.testing.expect(std.mem.startsWith(u8, x, "req_"));
    try std.testing.expect(!std.mem.eql(u8, x, y)); // OS entropy, not all-zero
    try std.testing.expectEqual(@as(usize, 26), x.len); // "req_" + 22
    try std.testing.expect(safe(x)); // every minted id passes
}

test "a safe id is one path component of the minted shape" {
    try std.testing.expect(safe("ws_aB3-x.y"));
    try std.testing.expect(safe("6f1c2d3e-0a1b-4c5d-8e9f-0123456789ab")); // a Dover Legacy UUID
    for ([_][]const u8{ "", ".", "..", "../x", "a/b", "a\\b", "c:x", "a b" }) |bad|
        try std.testing.expect(!safe(bad));
    var over: [SAFE_MAX + 1]u8 = undefined;
    @memset(&over, 'a');
    try std.testing.expect(!safe(&over));
    try std.testing.expect(safe(over[0..SAFE_MAX]));
}

test "one component: a legacy id opens, a separator, drive or dot name does not" {
    try std.testing.expect(one_component("ws_aB3-x.y"));
    try std.testing.expect(one_component("old id with spaces")); // odd but harmless: still opens
    const bad = [_][]const u8{ "", ".", "..", "a/b", "a\\b", "a\x00b", "C:", "a:b", "C:x" };
    for (bad) |b| try std.testing.expect(!one_component(b));
}
