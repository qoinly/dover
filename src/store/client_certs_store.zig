const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const paths = @import("../platform/paths.zig");
const reader = @import("toml/reader.zig");
const bad_file = @import("bad_file.zig");
const writer = @import("toml/writer.zig");

// Client certificates for mutual-TLS, keyed by host. Machine-level config (config/client_certs.toml,
// like settings), each entry pointing at PEM files on disk rather than copying key material into the
// store. Load and save are best-effort; a missing file means no client certs are configured.

const FILE = "client_certs.toml";

pub const Entry = struct {
    host: []const u8, // exact host, or "*.suffix" wildcard
    cert_path: []const u8, // PEM certificate (chain, leaf first)
    key_path: []const u8, // PEM private key (RSA or EC P-256)
    enabled: bool = true,
};

pub fn load(sys: Sys, a: std.mem.Allocator) []const Entry {
    return load_impl(sys, a) catch &.{};
}

fn load_impl(sys: Sys, a: std.mem.Allocator) ![]const Entry {
    const path = try paths.file(sys, .config, FILE);
    defer sys.gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, std.Io.Limit.limited(1 << 20));
    defer sys.gpa.free(bytes);

    const doc = reader.parse(a, bytes) catch |e| {
        if (e != error.OutOfMemory) bad_file.keep(sys, path, "Client certificates", e);
        return e;
    };
    var list: std.ArrayList(Entry) = .empty;
    for (doc.sections) |sec| {
        if (!std.mem.eql(u8, sec.path, "cert")) continue;
        const t = sec.table;
        const host = t.get_string("host") orelse continue;
        const cert = t.get_string("cert_path") orelse continue;
        const key = t.get_string("key_path") orelse continue;
        try list.append(a, .{
            .host = try a.dupe(u8, host),
            .cert_path = try a.dupe(u8, cert),
            .key_path = try a.dupe(u8, key),
            .enabled = t.get_bool("enabled") orelse true,
        });
    }
    return list.toOwnedSlice(a);
}

pub fn save(sys: Sys, entries: []const Entry) void {
    save_impl(sys, entries) catch {};
}

fn save_impl(sys: Sys, entries: []const Entry) !void {
    const path = try paths.file(sys, .config, FILE);
    defer sys.gpa.free(path);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sys.gpa);
    var w = writer.Writer{ .buf = &buf, .gpa = sys.gpa };
    for (entries) |e| {
        try w.array("cert");
        try w.string("host", e.host);
        try w.string("cert_path", e.cert_path);
        try w.string("key_path", e.key_path);
        try w.boolean("enabled", e.enabled);
    }
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = buf.items });
}

// The enabled entry whose host matches `host`: an exact match wins over a "*.suffix" wildcard.
pub fn match(entries: []const Entry, host: []const u8) ?Entry {
    var wild: ?Entry = null;
    for (entries) |e| {
        if (!e.enabled) continue;
        if (std.ascii.eqlIgnoreCase(e.host, host)) return e;
        if (std.mem.startsWith(u8, e.host, "*.")) {
            const suffix = e.host[1..]; // ".example.com"
            if (host.len > suffix.len and std.ascii.endsWithIgnoreCase(host, suffix)) wild = e;
        }
    }
    return wild;
}

test "match: exact beats wildcard, disabled skipped" {
    const entries = [_]Entry{
        .{ .host = "*.example.com", .cert_path = "w", .key_path = "wk" },
        .{ .host = "api.example.com", .cert_path = "c", .key_path = "k" },
        .{ .host = "off.example.com", .cert_path = "o", .key_path = "ok", .enabled = false },
    };
    try std.testing.expectEqualStrings("c", match(&entries, "api.example.com").?.cert_path);
    try std.testing.expectEqualStrings("w", match(&entries, "foo.example.com").?.cert_path);
    // the disabled exact entry is skipped, so the wildcard still matches its host
    try std.testing.expectEqualStrings("w", match(&entries, "off.example.com").?.cert_path);
    try std.testing.expect(match(&entries, "nomatch.org") == null);
}
