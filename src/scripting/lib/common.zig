// Shared helpers for the dover.* built-in libraries. Each lib builds its namespace object in Zig
// and registers it as a `__<lib>` global that the prelude attaches to `dover`.

const std = @import("std");
const talas = @import("talas");

pub const Value = talas.Value;
pub const Host = talas.Host;

pub fn host(ctx: *anyopaque) *Host {
    return @ptrCast(@alignCast(ctx));
}

// The i-th argument as string bytes (borrowed, valid for the call), or null when absent/non-string.
pub fn arg(args: []const Value, i: usize) ?[]const u8 {
    if (i >= args.len) return null;
    return talas.string_bytes(args[i]);
}

// Raise a JS TypeError and return undefined, so a misused lib fn fails inside dover.test rather
// than returning "".
pub fn type_err(h: *Host, msg: []const u8) Value {
    h.throw_error(.type_error, msg);
    return Value.undef;
}

// Fill `buf` with OS CSPRNG bytes (same source as store/ids: the single-threaded blocking Io the app
// runs on). Scripts run on the main thread, so this global Io is the live one.
pub fn fill_random(buf: []u8) void {
    std.Io.Threaded.global_single_threaded.io().random(buf);
}

// Fill `buf` straight from the OS for key material: arc4random_buf on macOS, iOS and Android,
// getrandom on Linux, the CNG device on Windows. Unlike fill_random this never falls back to a
// seed made of the time and an address: false when the OS has no entropy to give, and the caller
// refuses the operation.
pub fn fill_secure(buf: []u8) bool {
    if (@import("builtin").is_test and test_no_entropy) return false;
    std.Io.Threaded.global_single_threaded.io().randomSecure(buf) catch {
        std.crypto.secureZero(u8, buf);
        return false;
    };
    return true;
}

// Tests set this to see the callers of fill_secure refuse when the OS has no entropy.
pub var test_no_entropy = false;

pub const no_entropy = "dover.crypto: no secure random source";

// A random index in [0, n). Mod bias is irrelevant for faker-style picks (not cryptographic use).
pub fn rand_below(n: usize) usize {
    if (n <= 1) return 0;
    var b: [8]u8 = undefined;
    fill_random(&b);
    return @intCast(std.mem.readInt(u64, &b, .little) % n);
}
