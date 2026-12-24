//! The one version and build number every platform shows and packages. Imported by build.zig too
//! (for the Android manifest and the Apple plists), so it imports nothing but std.

const std = @import("std");

/// A version with a pre-release suffix (`0.0.0-dev`, `2.1.0-rc1`) is a dev build.
pub fn is_dev(version: []const u8) bool {
    std.debug.assert(version.len > 0);
    std.debug.assert(version.len <= 64);
    return std.mem.indexOfScalar(u8, version, '-') != null;
}

/// What the footer and About show: `v2.0.0 (build 42)`, or `v0.0.0-dev` for a dev build, which
/// has no build number (nor a local build of a release version made without -Dbuild).
pub fn label(comptime version: []const u8, comptime build: u32) []const u8 {
    comptime std.debug.assert(version.len > 0);
    comptime std.debug.assert(version.len <= 64);
    if (comptime is_dev(version) or build == 0) return "v" ++ version;
    return std.fmt.comptimePrint("v{s} (build {d})", .{ version, build });
}

/// Google Play's largest versionCode; the build number may not pass it.
pub const build_max: u32 = 2_100_000_000;

/// CFBundleShortVersionString takes one to three dot-separated integers, so a pre-release
/// (`-dev`) or build-metadata (`+sha`) suffix is cut; null if what is left isn't that shape.
pub fn bundle_short(version: []const u8) ?[]const u8 {
    const end = std.mem.indexOfAny(u8, version, "-+") orelse version.len;
    std.debug.assert(end <= version.len);
    const short = version[0..end];
    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, short, '.');
    while (it.next()) |part| : (parts += 1) {
        if (parts == 3 or part.len == 0 or part.len > 9) return null;
        for (part) |c| if (!std.ascii.isDigit(c)) return null;
    }
    std.debug.assert(parts >= 1 and parts <= 3);
    return short;
}

/// Android's versionCode and Apple's CFBundleVersion must be a positive integer that only goes
/// up; a dev build (build 0) reports 1, so it still installs.
pub fn bundle_build(build: u32) u32 {
    const code = @max(build, 1);
    std.debug.assert(code >= 1);
    std.debug.assert(code >= build);
    return code;
}

test "a release shows its build, a dev build only its version" {
    try std.testing.expectEqualStrings("v2.0.0 (build 42)", label("2.0.0", 42));
    try std.testing.expectEqualStrings("v0.0.0-dev", label("0.0.0-dev", 0));
    try std.testing.expectEqualStrings("v2.1.0-rc1", label("2.1.0-rc1", 7));
    try std.testing.expectEqualStrings("v2.0.0", label("2.0.0", 0));
}

test "the Apple short version is numeric and the bundle build is positive" {
    try std.testing.expectEqualStrings("2.0.0", bundle_short("2.0.0").?);
    try std.testing.expectEqualStrings("0.0.0", bundle_short("0.0.0-dev").?);
    try std.testing.expectEqualStrings("2.1", bundle_short("2.1+sha.abc").?);
    try std.testing.expectEqualStrings("3", bundle_short("3-rc1").?);
    for ([_][]const u8{ "", "-dev", "2..0", "1.2.3.4", "v2.0.0", "2.0.x", "1.2.3a" }) |bad| {
        try std.testing.expectEqual(@as(?[]const u8, null), bundle_short(bad));
    }
    try std.testing.expectEqual(@as(u32, 1), bundle_build(0));
    try std.testing.expectEqual(@as(u32, 42), bundle_build(42));
    try std.testing.expect(is_dev("1.0.1-rc1"));
    try std.testing.expect(!is_dev("1.0.1"));
}
