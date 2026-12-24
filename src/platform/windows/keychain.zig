const std = @import("std");
const Sys = @import("../sys.zig").Sys;
const paths = @import("../paths.zig");

pub const KEY_LEN = 32;

// A DPAPI blob wrapping 32 bytes is a few hundred bytes; anything past this
// limit is not our file and fails the unprotect below.
const MAX_BLOB = 4096;

// Reads or creates the 32-byte master key, protected at rest with DPAPI:
// CryptProtectData ties the blob in <data>\key.bin to the current user
// account. A blob this user cannot decrypt (or of the wrong size) is
// unrecoverable by anyone, so it is treated like a missing file and replaced
// rather than bricking startup.
pub fn get_or_create_key(sys: Sys) ![KEY_LEN]u8 {
    const path = try paths.file(sys, .data, "key.bin");
    defer sys.gpa.free(path);
    const cwd = std.Io.Dir.cwd();

    if (cwd.readFileAlloc(sys.io, path, sys.gpa, std.Io.Limit.limited(MAX_BLOB))) |blob| {
        defer sys.gpa.free(blob);
        if (unprotect(blob)) |k| return k;
        // Undecryptable or the wrong size: made anew below.
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    }

    var k: [KEY_LEN]u8 = undefined;
    sys.io.random(&k);
    const blob = try protect(sys.gpa, &k);
    defer sys.gpa.free(blob);

    // Atomic write like Store.write_path: a temp file in the same directory,
    // then rename over the target.
    const tmp = try std.fmt.allocPrint(sys.gpa, "{s}.tmp", .{path});
    defer sys.gpa.free(tmp);
    try cwd.writeFile(sys.io, .{ .sub_path = tmp, .data = blob });
    try cwd.rename(tmp, cwd, path, sys.io);
    return k;
}

// The DPAPI-protected blob for `key`, owned by the caller.
fn protect(gpa: std.mem.Allocator, key: *const [KEY_LEN]u8) ![]u8 {
    var in: DATA_BLOB = .{ .cbData = KEY_LEN, .pbData = @constCast(key) };
    var out: DATA_BLOB = .{ .cbData = 0, .pbData = null };
    if (CryptProtectData(&in, null, null, null, null, CRYPTPROTECT_UI_FORBIDDEN, &out) == 0)
        return error.KeychainUnavailable;
    const p = out.pbData orelse return error.KeychainUnavailable;
    defer _ = LocalFree(@ptrCast(p));
    return gpa.dupe(u8, p[0..out.cbData]);
}

// The key inside a DPAPI blob, or null if this user cannot decrypt it or the
// plaintext is not exactly KEY_LEN bytes.
fn unprotect(blob: []const u8) ?[KEY_LEN]u8 {
    if (blob.len == 0) return null;
    var in: DATA_BLOB = .{ .cbData = @intCast(blob.len), .pbData = @constCast(blob.ptr) };
    var out: DATA_BLOB = .{ .cbData = 0, .pbData = null };
    if (CryptUnprotectData(&in, null, null, null, null, CRYPTPROTECT_UI_FORBIDDEN, &out) == 0)
        return null;
    const p = out.pbData orelse return null;
    defer _ = LocalFree(@ptrCast(p));
    if (out.cbData != KEY_LEN) return null;
    var k: [KEY_LEN]u8 = undefined;
    @memcpy(&k, p[0..KEY_LEN]);
    return k;
}

// DPAPI externs: crypt32 is linked for the Windows target in build.zig.

const BOOL = c_int;
const DWORD = u32;

const DATA_BLOB = extern struct {
    cbData: DWORD,
    pbData: ?[*]u8,
};

// Never pop a credential UI; fail instead (the app must boot headless).
const CRYPTPROTECT_UI_FORBIDDEN: DWORD = 0x1;

extern "crypt32" fn CryptProtectData(
    data_in: *const DATA_BLOB,
    descr: ?[*:0]const u16,
    entropy: ?*const DATA_BLOB,
    reserved: ?*anyopaque,
    prompt: ?*const anyopaque,
    flags: DWORD,
    data_out: *DATA_BLOB,
) callconv(.winapi) BOOL;

extern "crypt32" fn CryptUnprotectData(
    data_in: *const DATA_BLOB,
    descr: ?*?[*:0]u16,
    entropy: ?*const DATA_BLOB,
    reserved: ?*anyopaque,
    prompt: ?*const anyopaque,
    flags: DWORD,
    data_out: *DATA_BLOB,
) callconv(.winapi) BOOL;

extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
