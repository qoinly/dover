// CLI secret injection. The keychain-encrypted var store is machine-bound and the CLI never
// touches the OS keychain, so a headless run gets its variables from the environment instead:
// DOVER_VAR_<name> / DOVER_SECRET_<name> become {{<name>}} overrides. The two prefixes are
// equivalent (SECRET just reads better for tokens); <name> keeps its case.

const std = @import("std");
const runner = @import("runner.zig");

const DataKV = runner.DataKV;

pub fn env_overrides(a: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const DataKV {
    var out: std.ArrayList(DataKV) = .empty;
    for (env.keys(), env.values()) |k, v| {
        const name = strip(k, "DOVER_VAR_") orelse strip(k, "DOVER_SECRET_") orelse continue;
        if (name.len == 0) continue;
        try out.append(a, .{ .name = try a.dupe(u8, name), .value = try a.dupe(u8, v) });
    }
    return out.toOwnedSlice(a);
}

fn strip(s: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else null;
}

const testing = std.testing;

test "env_overrides: both prefixes, stripped names, others ignored" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("DOVER_VAR_host", "example.com");
    try env.put("DOVER_SECRET_token", "abc123");
    try env.put("PATH", "/usr/bin");
    try env.put("DOVER_VAR_", "empty-name"); // no name after the prefix -> ignored

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ov = try env_overrides(arena.allocator(), &env);
    try testing.expectEqual(@as(usize, 2), ov.len);

    var host: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    for (ov) |kv| {
        if (std.mem.eql(u8, kv.name, "host")) host = kv.value;
        if (std.mem.eql(u8, kv.name, "token")) token = kv.value;
    }
    try testing.expectEqualStrings("example.com", host.?);
    try testing.expectEqualStrings("abc123", token.?);
}
