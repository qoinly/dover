const std = @import("std");
const builtin = @import("builtin");
const verify = @import("verify.zig");

// The update manifest: a strict parser with the same rules as the signing tool's, which writes
// it, and the check of a parsed manifest against this build (freshness, version, rollout).
// Parsing runs only after the signature verified (feed.zig), on the exact bytes that were signed.

const SemVer = std.SemanticVersion;

pub const MAX_MANIFEST = verify.MAX_MANIFEST;
// A manifest that stays valid for long would let a stale mirror hide a security update.
pub const MAX_DAYS = 90;
const MAX_ARTIFACT_SIZE: u64 = 4 << 30;
const MAX_PLATFORMS = 16;

pub const Channel = enum { stable, beta };
pub const Edition = enum { community, addon };

pub const Artifact = struct {
    platform: []const u8,
    // Community: the feed path of the file ("url"). Add-on: its object key in the private bucket
    // ("key").
    loc: []const u8,
    size: u64,
    sha256: [32]u8,
    min_os: ?[]const u8 = null,
};

pub const Manifest = struct {
    channel: Channel,
    seq: u64,
    issued: i64,
    expires: i64,
    version: []const u8,
    min_from: ?[]const u8 = null,
    notes: []const u8,
    rollout: u8,
    critical: bool = false,
    community: []const Artifact,
    addon: []const Artifact,
    // The dov command-line runner, which the install scripts on usedover.app read; the app itself
    // never installs these. Laid out like community files, and optional.
    cli: []const Artifact = &.{},
};

pub const Error = error{
    InvalidJson,
    UnknownField,
    MissingField,
    WrongType,
    BadFormatVersion,
    BadChannel,
    BadSeq,
    BadTime,
    BadValidity,
    BadVersion,
    BadMinFrom,
    BadNotes,
    BadRollout,
    BadPlatform,
    BadLocation,
    BadSize,
    BadSha256,
    BadMinOs,
    NoArtifacts,
    TooLarge,
} || std.mem.Allocator.Error;

// Where a parse failed: the field, and the platform when it's in an artifact. For the log.
pub const Diag = struct {
    field: []const u8 = "",
    platform: []const u8 = "",
};

const PLATFORMS = [_][]const u8{
    "macos-aarch64",  "macos-x86_64",
    "linux-x86_64",   "linux-aarch64",
    "windows-x86_64", "windows-aarch64",
};

// This build's platform name in the manifest, or null where Dover has no desktop build.
pub fn platform() ?[]const u8 {
    return platform_of(builtin.os.tag, builtin.cpu.arch, builtin.abi);
}

fn platform_of(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch, abi: std.Target.Abi) ?[]const u8 {
    if (abi.isAndroid()) return null;
    return switch (os) {
        .macos => switch (arch) {
            .aarch64 => "macos-aarch64",
            .x86_64 => "macos-x86_64",
            else => null,
        },
        .linux => switch (arch) {
            .x86_64 => "linux-x86_64",
            .aarch64 => "linux-aarch64",
            else => null,
        },
        .windows => switch (arch) {
            .x86_64 => "windows-x86_64",
            .aarch64 => "windows-aarch64",
            else => null,
        },
        else => null,
    };
}

// A plain semver with an optional prerelease and no build metadata, as the feed uses.
pub fn valid_semver(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
    const v = SemVer.parse(s) catch return false;
    return v.build == null;
}

// Semver precedence: a prerelease sorts before its release, numeric identifiers compare as
// numbers (beta.2 < beta.10). Both sides must be valid_semver.
pub fn order(a: []const u8, b: []const u8) std.math.Order {
    std.debug.assert(valid_semver(a) and valid_semver(b));
    const va = SemVer.parse(a) catch unreachable;
    const vb = SemVer.parse(b) catch unreachable;
    return va.order(vb);
}

// Characters safe in a URL path, an object key and the JSON writer without escaping.
fn safe_name(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') return false;
    return true;
}

fn valid_notes(s: []const u8) bool {
    if (s.len <= "https://".len or s.len > 512) return false;
    if (!std.mem.startsWith(u8, s, "https://")) return false;
    for (s) |c| if (c <= ' ' or c >= 0x7f or c == '"' or c == '\\') return false;
    return true;
}

fn valid_min_os(s: []const u8) bool {
    if (s.len == 0 or s.len > 16) return false;
    if (s[0] == '.' or s[s.len - 1] == '.') return false;
    for (s) |c| if (!std.ascii.isDigit(c) and c != '.') return false;
    return true;
}

fn platform_known(p: []const u8) bool {
    for (PLATFORMS) |k| if (std.mem.eql(u8, k, p)) return true;
    return false;
}

// Community files live at /v1/artifacts/<version>/<file>, add-on objects at <version>/<file>, so a
// file from another release can't slip in.
fn valid_location(edition: Edition, version: []const u8, loc: []const u8) bool {
    const prefix = switch (edition) {
        .community => "/v1/artifacts/",
        .addon => "",
    };
    if (!std.mem.startsWith(u8, loc, prefix)) return false;
    const rest = loc[prefix.len..];
    if (!std.mem.startsWith(u8, rest, version) or rest.len <= version.len + 1) return false;
    if (rest[version.len] != '/') return false;
    return safe_name(rest[version.len + 1 ..]);
}

fn validate_artifacts(edition: Edition, name: []const u8, version: []const u8, list: []const Artifact, d: *Diag) Error!void {
    d.field = name;
    if (list.len == 0) return error.NoArtifacts;
    if (list.len > MAX_PLATFORMS) return error.BadPlatform;
    for (list, 0..) |art, i| {
        d.platform = art.platform;
        if (!platform_known(art.platform)) return error.BadPlatform;
        for (list[0..i]) |prev| if (std.mem.eql(u8, prev.platform, art.platform)) return error.BadPlatform;
        if (!valid_location(edition, version, art.loc)) return error.BadLocation;
        if (art.size == 0 or art.size > MAX_ARTIFACT_SIZE) return error.BadSize;
        if (art.min_os) |m| if (!valid_min_os(m)) return error.BadMinOs;
    }
    d.platform = "";
}

// Everything that doesn't depend on the clock.
pub fn validate(m: *const Manifest, d: *Diag) Error!void {
    d.* = .{};
    d.field = "seq";
    if (m.seq == 0) return error.BadSeq;
    d.field = "expires";
    if (m.issued < 0 or m.expires <= m.issued) return error.BadValidity;
    if (m.expires - m.issued > @as(i64, MAX_DAYS) * std.time.s_per_day) return error.BadValidity;
    d.field = "version";
    if (!valid_semver(m.version)) return error.BadVersion;
    if (m.channel == .stable and (SemVer.parse(m.version) catch unreachable).pre != null) return error.BadVersion;
    d.field = "min_from";
    if (m.min_from) |mf| {
        if (!valid_semver(mf)) return error.BadMinFrom;
        if (order(mf, m.version) != .lt) return error.BadMinFrom;
    }
    d.field = "notes";
    if (!valid_notes(m.notes)) return error.BadNotes;
    d.field = "rollout";
    if (m.rollout > 100) return error.BadRollout;
    try validate_artifacts(.community, "community", m.version, m.community, d);
    try validate_artifacts(.addon, "addon", m.version, m.addon, d);
    if (m.cli.len > 0) try validate_artifacts(.community, "cli", m.version, m.cli, d);
    d.* = .{};
}

const Value = std.json.Value;

fn field(obj: *const std.json.ObjectMap, name: []const u8, d: *Diag) Error!Value {
    d.field = name;
    return obj.get(name) orelse error.MissingField;
}

fn only_fields(obj: *const std.json.ObjectMap, allowed: []const []const u8, d: *Diag) Error!void {
    var it = obj.iterator();
    outer: while (it.next()) |e| {
        for (allowed) |k| if (std.mem.eql(u8, k, e.key_ptr.*)) continue :outer;
        d.field = e.key_ptr.*;
        return error.UnknownField;
    }
}

fn as_string(v: Value) Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => error.WrongType,
    };
}

fn as_uint(v: Value) Error!u64 {
    return switch (v) {
        .integer => |n| if (n < 0) error.WrongType else @intCast(n),
        else => error.WrongType,
    };
}

fn as_object(v: Value) Error!std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => error.WrongType,
    };
}

// A key given twice is an error here (std.json's default), so two readers can't see two values.
fn parse_json(arena: std.mem.Allocator, bytes: []const u8) Error!Value {
    if (bytes.len > MAX_MANIFEST) return error.TooLarge;
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
}

fn parse_artifacts(arena: std.mem.Allocator, edition: Edition, name: []const u8, v: Value, d: *Diag) Error![]Artifact {
    d.field = name;
    const obj = &try as_object(v);
    if (obj.count() > MAX_PLATFORMS) return error.BadPlatform;
    const out = try arena.alloc(Artifact, obj.count());
    const loc_name = switch (edition) {
        .community => "url",
        .addon => "key",
    };
    var it = obj.iterator();
    var i: usize = 0;
    while (it.next()) |e| : (i += 1) {
        d.platform = e.key_ptr.*;
        const a = &try as_object(e.value_ptr.*);
        try only_fields(a, &.{ loc_name, "size", "sha256", "min_os" }, d);
        var art = Artifact{ .platform = e.key_ptr.*, .loc = undefined, .size = undefined, .sha256 = undefined };
        art.loc = try as_string(try field(a, loc_name, d));
        art.size = try as_uint(try field(a, "size", d));
        const hex = try as_string(try field(a, "sha256", d));
        if (hex.len != 64) return error.BadSha256;
        for (hex) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.BadSha256;
        _ = std.fmt.hexToBytes(&art.sha256, hex) catch return error.BadSha256;
        if (a.get("min_os")) |m| {
            d.field = "min_os";
            art.min_os = try as_string(m);
        }
        out[i] = art;
    }
    d.platform = "";
    return out;
}

// Strict: every field known, each with its type, then validate(). The result's slices point into
// the arena and the input bytes.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8, d: *Diag) Error!Manifest {
    d.* = .{};
    const root = &try as_object(try parse_json(arena, bytes));
    try only_fields(root, &.{ "format", "channel", "seq", "issued", "expires", "version", "min_from", "notes", "rollout", "critical", "artifacts" }, d);
    if (try as_uint(try field(root, "format", d)) != 1) return error.BadFormatVersion;
    var m: Manifest = undefined;
    m.channel = std.meta.stringToEnum(Channel, try as_string(try field(root, "channel", d))) orelse return error.BadChannel;
    m.seq = try as_uint(try field(root, "seq", d));
    m.issued = parse_time(try as_string(try field(root, "issued", d))) catch return error.BadTime;
    m.expires = parse_time(try as_string(try field(root, "expires", d))) catch return error.BadTime;
    m.version = try as_string(try field(root, "version", d));
    m.min_from = null;
    if (root.get("min_from")) |v| {
        d.field = "min_from";
        m.min_from = try as_string(v);
    }
    m.notes = try as_string(try field(root, "notes", d));
    const rollout = try as_uint(try field(root, "rollout", d));
    if (rollout > 100) return error.BadRollout;
    m.rollout = @intCast(rollout);
    m.critical = switch (try field(root, "critical", d)) {
        .bool => |b| b,
        else => return error.WrongType,
    };
    const arts = &try as_object(try field(root, "artifacts", d));
    // Editions this build doesn't know are skipped, not refused: a later list may add one, and an
    // app that refused it could never update to a build that knows it. The signature covers them.
    m.community = try parse_artifacts(arena, .community, "community", try field(arts, "community", d), d);
    m.addon = try parse_artifacts(arena, .addon, "addon", try field(arts, "addon", d), d);
    m.cli = if (arts.get("cli")) |v| try parse_artifacts(arena, .community, "cli", v, d) else &.{};
    if (arts.get("cli") != null and m.cli.len == 0) {
        d.field = "cli";
        return error.NoArtifacts;
    }
    try validate(&m, d);
    return m;
}

pub const Running = struct {
    version: []const u8,
    channel: Channel,
    edition: Edition,
    platform: ?[]const u8,
    // The person asked to move this build to another edition: that edition's build of the same
    // version is offered too, whatever the rollout.
    upgrade: bool = false,
};

// What this install remembers between checks (state.zig).
pub const Local = struct {
    highest_seq: u64 = 0,
    // 0-99, picked once and kept on this machine; never sent anywhere.
    bucket: u8,
};

pub const Offer = struct {
    version: []const u8,
    critical: bool,
    artifact: *const Artifact,
    // False when min_from asks for an intermediate release first: the new build can't be applied
    // over this one directly, though a fresh download still works.
    direct: bool,
};

pub const Verdict = union(enum) {
    up_to_date,
    available: Offer,
};

pub const FreshError = error{ ChannelMismatch, OldSeq, Expired };

pub fn pick(m: *const Manifest, edition: Edition, plat: []const u8) ?*const Artifact {
    const list = switch (edition) {
        .community => m.community,
        .addon => m.addon,
    };
    for (list) |*art| if (std.mem.eql(u8, art.platform, plat)) return art;
    return null;
}

// A verified, parsed manifest against this build and what it has seen. An error means the
// manifest is not to be trusted now (replayed, expired, or for another channel); a verdict means
// it was, and its seq may be stored.
pub fn assess(m: *const Manifest, now: i64, run: Running, local: Local) FreshError!Verdict {
    std.debug.assert(local.bucket < 100);
    if (m.channel != run.channel) return error.ChannelMismatch;
    if (m.seq < local.highest_seq) return error.OldSeq;
    if (now >= m.expires) return error.Expired;
    // A build whose own version isn't plain semver can't tell newer from older: offer nothing.
    if (!valid_semver(run.version)) return .up_to_date;
    const newer = order(m.version, run.version);
    if (newer == .lt or (newer == .eq and !run.upgrade)) return .up_to_date;
    const plat = run.platform orelse return .up_to_date;
    const art = pick(m, run.edition, plat) orelse return .up_to_date;
    if (!run.upgrade and !m.critical and local.bucket >= m.rollout) return .up_to_date;
    const direct = if (m.min_from) |mf| order(run.version, mf) != .lt else true;
    return .{ .available = .{ .version = m.version, .critical = m.critical, .artifact = art, .direct = direct } };
}

// "YYYY-MM-DDTHH:MM:SSZ", UTC, whole seconds.
pub fn parse_time(s: []const u8) error{BadTime}!i64 {
    if (s.len != 20 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != 'Z') return error.BadTime;
    const year = num(s[0..4]) catch return error.BadTime;
    const month = num(s[5..7]) catch return error.BadTime;
    const day = num(s[8..10]) catch return error.BadTime;
    const hour = num(s[11..13]) catch return error.BadTime;
    const minute = num(s[14..16]) catch return error.BadTime;
    const second = num(s[17..19]) catch return error.BadTime;
    if (year < 1970 or year > 9999 or month < 1 or month > 12 or hour > 23 or minute > 59 or second > 59) return error.BadTime;
    const dim = std.time.epoch.getDaysInMonth(@intCast(year), @fromBackingInt(@as(u4, @intCast(month))));
    if (day < 1 or day > dim) return error.BadTime;
    var days: i64 = 0;
    var y: u16 = 1970;
    while (y < year) : (y += 1) days += std.time.epoch.getDaysInYear(y);
    var mo: u4 = 1;
    while (mo < month) : (mo += 1) days += std.time.epoch.getDaysInMonth(@intCast(year), @fromBackingInt(mo));
    days += day - 1;
    return days * std.time.s_per_day + hour * 3600 + minute * 60 + second;
}

fn num(s: []const u8) !i64 {
    for (s) |c| if (!std.ascii.isDigit(c)) return error.BadTime;
    return std.fmt.parseInt(i64, s, 10);
}

const testing = std.testing;
const vector = @embedFile("update_vector_manifest");

fn expect_bad(expected: Error, bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: Diag = .{};
    try testing.expectError(expected, parse(arena.allocator(), bytes, &d));
}

fn replaced(a: std.mem.Allocator, bytes: []const u8, from: []const u8, to: []const u8) ![]u8 {
    try testing.expect(std.mem.find(u8, bytes, from) != null);
    return std.mem.replaceOwned(u8, a, bytes, from, to);
}

test "the test vector's manifest parses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: Diag = .{};
    const m = try parse(arena.allocator(), vector, &d);
    try testing.expectEqual(Channel.stable, m.channel);
    try testing.expectEqual(@as(u64, 1), m.seq);
    try testing.expectEqualStrings("2.1.0", m.version);
    try testing.expectEqualStrings("2.0.0", m.min_from.?);
    try testing.expectEqual(@as(u8, 10), m.rollout);
    try testing.expectEqual(try parse_time("2026-12-31T00:00:00Z"), m.expires);
    try testing.expectEqualStrings("/v1/artifacts/2.1.0/dover-2.1.0-linux-x86_64.tar.gz", pick(&m, .community, "linux-x86_64").?.loc);
    const addon_file = "2.1.0/dover-addon-2.1.0-linux-x86_64.tar.gz";
    try testing.expectEqualStrings(addon_file, pick(&m, .addon, "linux-x86_64").?.loc);
    try testing.expectEqual(@as(u64, 9), pick(&m, .addon, "linux-x86_64").?.size);
    try testing.expect(pick(&m, .community, "macos-aarch64") == null);
}

test "parse refuses a manifest with a bad or unknown field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const cases = [_]struct { Error, []const u8, []const u8 }{
        .{ error.BadRollout, "\"rollout\": 10", "\"rollout\": 101" },
        .{ error.WrongType, "\"rollout\": 10", "\"rollout\": -1" },
        .{ error.WrongType, "\"rollout\": 10", "\"rollout\": 10.0" },
        .{ error.WrongType, "\"rollout\": 10", "\"rollout\": \"10\"" },
        .{ error.BadSeq, "\"seq\": 1", "\"seq\": 0" },
        .{ error.WrongType, "\"seq\": 1", "\"seq\": 99999999999999999999999" },
        .{ error.BadFormatVersion, "\"format\": 1", "\"format\": 2" },
        .{ error.BadChannel, "\"stable\"", "\"nightly\"" },
        .{ error.BadVersion, "\"version\": \"2.1.0\"", "\"version\": \"2.1\"" },
        .{ error.BadVersion, "\"version\": \"2.1.0\"", "\"version\": \"2.1.0+build.1\"" },
        .{ error.BadVersion, "\"version\": \"2.1.0\"", "\"version\": \"v2.1.0\"" },
        .{ error.BadVersion, "\"version\": \"2.1.0\"", "\"version\": \"2.1.0-beta.1\"" },
        .{ error.BadMinFrom, "\"min_from\": \"2.0.0\"", "\"min_from\": \"2.1.0\"" },
        .{ error.BadMinFrom, "\"min_from\": \"2.0.0\"", "\"min_from\": \"two\"" },
        .{ error.BadNotes, "https://usedover.app", "http://usedover.app" },
        .{ error.BadTime, "\"issued\": \"2026-12-01T", "\"issued\": \"2026-13-01T" },
        .{ error.BadTime, "\"expires\": \"2026-12-31T00:00:00Z\"", "\"expires\": \"2026-12-31T00:00:00+01:00\"" },
        .{ error.BadValidity, "\"expires\": \"2026-12-31T00:00:00Z\"", "\"expires\": \"2026-11-30T00:00:00Z\"" },
        .{ error.BadValidity, "\"expires\": \"2026-12-31T00:00:00Z\"", "\"expires\": \"2027-03-02T00:00:00Z\"" },
        .{ error.UnknownField, "\"critical\"", "\"critical\": true, \"extra\"" },
        .{ error.InvalidJson, "\"critical\"", "\"critical\": true, \"critical\"" },
        .{ error.InvalidJson, "\"size\": 15", "\"size\": 15, \"size\": 15" },
        .{ error.InvalidJson, "\"addon\": {", "\"community\": {}, \"addon\": {" },
        .{ error.MissingField, "  \"critical\": false,\n", "" },
        .{ error.WrongType, "\"critical\": false", "\"critical\": 0" },
        .{ error.BadSha256, "\"sha256\": \"8f61", "\"sha256\": \"8G61" },
        .{ error.BadSha256, "\"sha256\": \"8f61", "\"sha256\": \"8F61" },
        .{ error.BadSha256, "\"sha256\": \"8f61", "\"sha256\": \"8f6" },
        .{ error.BadPlatform, "\"linux-x86_64\": { \"url\"", "\"linux-riscv\": { \"url\"" },
        .{ error.BadLocation, "/v1/artifacts/2.1.0/dover-2.1.0-linux", "/v1/artifacts/2.0.0/dover-2.1.0-linux" },
        .{ error.BadLocation, "/v1/artifacts/2.1.0/dover-2.1.0-linux", "/v2/artifacts/2.1.0/dover-2.1.0-linux" },
        .{ error.BadLocation, "dover-2.1.0-linux-x86_64.tar.gz", "../x.tar.gz" },
        .{ error.BadLocation, "dover-2.1.0-linux-x86_64.tar.gz", "sub/x.tar.gz" },
        .{ error.BadLocation, "\"key\": \"2.1.0/", "\"key\": \"/v1/artifacts/2.1.0/" },
        .{
            error.UnknownField,
            "\"key\": \"2.1.0/dover-addon-2.1.0-linux",
            "\"url\": \"2.1.0/dover-addon-2.1.0-linux",
        },
        .{ error.BadSize, "\"size\": 15", "\"size\": 0" },
        .{ error.BadSize, "\"size\": 15", "\"size\": 5000000000" },
        .{ error.BadMinOs, "\"size\": 15,", "\"size\": 15, \"min_os\": \"12.\"," },
    };
    for (cases) |c| {
        const bytes = try replaced(aa, vector, c[1], c[2]);
        expect_bad(c[0], bytes) catch |err| {
            std.debug.print("case {s} -> {s}\n", .{ c[1], c[2] });
            return err;
        };
    }
    try expect_bad(error.InvalidJson, vector[0 .. vector.len - 3]);
    // An edition with no build at all.
    const at = std.mem.find(u8, vector, "      \"linux-x86_64\": { \"key\"").?;
    const end = std.mem.findScalarPos(u8, vector, at, '\n').? + 1;
    try expect_bad(error.NoArtifacts, try std.mem.concat(aa, u8, &.{ vector[0..at], vector[end..] }));
    try expect_bad(error.WrongType, "[1]");
    try expect_bad(error.TooLarge, &@as([MAX_MANIFEST + 1]u8, @splat(' ')));
}

test "an edition this build doesn't know is skipped, so a later list still updates it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const later = try replaced(a, vector, "\"addon\": {", "\"mobile\": { \"anything\": 1 },\n    \"addon\": {");
    var d: Diag = .{};
    const m = try parse(a, later, &d);
    try testing.expectEqual(@as(usize, 1), m.community.len);
}

test "a cli section is optional, laid out like community files, and never empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entry = "\"linux-x86_64\": { \"url\": \"/v1/artifacts/2.1.0/dov-2.1.0-linux-x86_64.tar.gz\", \"size\": 7, \"sha256\": \"8f6107e25ed4445a8cf1e94146cd7a4c625d5ea8d8f250c813c5f0f9381c5dd2\" }";
    const with_cli = try replaced(a, vector, "\"addon\": {", "\"cli\": { " ++ entry ++ " },\n    \"addon\": {");
    var d: Diag = .{};
    const m = try parse(a, with_cli, &d);
    try testing.expectEqual(@as(usize, 1), m.cli.len);
    try testing.expectEqualStrings("/v1/artifacts/2.1.0/dov-2.1.0-linux-x86_64.tar.gz", m.cli[0].loc);
    try testing.expectEqual(@as(usize, 0), (try parse(a, vector, &d)).cli.len);

    try expect_bad(error.NoArtifacts, try replaced(a, vector, "\"addon\": {", "\"cli\": {},\n    \"addon\": {"));
    try expect_bad(error.BadLocation, try replaced(a, with_cli, "/v1/artifacts/2.1.0/dov-", "/v1/artifacts/2.0.0/dov-"));
    try expect_bad(error.BadPlatform, try replaced(a, with_cli, "\"linux-x86_64\": { \"url\": \"/v1/artifacts/2.1.0/dov-", "\"plan9-x86_64\": { \"url\": \"/v1/artifacts/2.1.0/dov-"));
}

test "versions order by semver, prereleases before their release" {
    try testing.expectEqual(std.math.Order.lt, order("2.0.9", "2.1.0"));
    try testing.expectEqual(std.math.Order.lt, order("2.1.0-beta.1", "2.1.0"));
    try testing.expectEqual(std.math.Order.lt, order("2.1.0-beta.2", "2.1.0-beta.10"));
    try testing.expectEqual(std.math.Order.lt, order("2.1.0-alpha", "2.1.0-beta"));
    try testing.expectEqual(std.math.Order.lt, order("2.1.0-beta", "2.1.0-beta.1"));
    try testing.expectEqual(std.math.Order.gt, order("10.0.0", "9.9.9"));
    try testing.expectEqual(std.math.Order.eq, order("2.1.0", "2.1.0"));
    try testing.expect(!valid_semver("2.1.0-beta.99999999999999999999999"));
    try testing.expect(!valid_semver("2.1.0-01"));
    try testing.expectEqual(std.math.Order.lt, order("2.1.0-beta.2", "2.1.0"));
    try testing.expectEqual(std.math.Order.lt, order("2.1.0", "2.1.1-beta.1"));
    try testing.expectEqual(std.math.Order.lt, order("2.1.0-beta.2", "2.1.1-beta.1"));
}

test "platform names cover the desktop builds only" {
    try testing.expectEqualStrings("macos-aarch64", platform_of(.macos, .aarch64, .none).?);
    try testing.expectEqualStrings("linux-x86_64", platform_of(.linux, .x86_64, .gnu).?);
    try testing.expectEqualStrings("windows-x86_64", platform_of(.windows, .x86_64, .gnu).?);
    try testing.expect(platform_of(.linux, .aarch64, .android) == null);
    try testing.expect(platform_of(.ios, .aarch64, .none) == null);
    for (PLATFORMS) |p| try testing.expect(platform_known(p));
}

const DAY = std.time.s_per_day;

fn vector_manifest(a: std.mem.Allocator) !Manifest {
    var d: Diag = .{};
    return parse(a, vector, &d);
}

const run_linux = Running{ .version = "2.0.0", .channel = .stable, .edition = .community, .platform = "linux-x86_64" };

test "assess: a newer version for this platform and edition is offered" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = try vector_manifest(arena.allocator());
    const now = m.issued + DAY;
    const v = try assess(&m, now, run_linux, .{ .bucket = 0 });
    try testing.expectEqualStrings("2.1.0", v.available.version);
    try testing.expectEqualStrings("/v1/artifacts/2.1.0/dover-2.1.0-linux-x86_64.tar.gz", v.available.artifact.loc);
    try testing.expect(v.available.direct);
    var addon = run_linux;
    addon.edition = .addon;
    const vp = try assess(&m, now, addon, .{ .bucket = 0 });
    const addon_file = "2.1.0/dover-addon-2.1.0-linux-x86_64.tar.gz";
    try testing.expectEqualStrings(addon_file, vp.available.artifact.loc);
    var pre = run_linux;
    pre.version = "2.1.0-rc.1";
    try testing.expect(try assess(&m, now, pre, .{ .bucket = 0 }) == .available);
}

test "assess: an upgrade takes the other edition's build of the same version, past the rollout, never an older one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var m = try vector_manifest(arena.allocator());
    const now = m.issued + DAY;
    var r = run_linux;
    r.edition = .addon;
    r.upgrade = true;
    r.version = "2.1.0";
    const same = try assess(&m, now, r, .{ .bucket = 0 });
    try testing.expectEqualStrings("2.1.0/dover-addon-2.1.0-linux-x86_64.tar.gz", same.available.artifact.loc);
    r.version = "2.0.0";
    m.rollout = 0;
    try testing.expect(try assess(&m, now, r, .{ .bucket = 99 }) == .available);
    r.version = "2.1.1";
    try testing.expect(try assess(&m, now, r, .{ .bucket = 0 }) == .up_to_date);
    r.version = "2.1.0";
    r.platform = "plan9-x86_64";
    try testing.expect(try assess(&m, now, r, .{ .bucket = 0 }) == .up_to_date);
}

test "assess: never a downgrade or the same version, nothing for another platform" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = try vector_manifest(arena.allocator());
    const now = m.issued + DAY;
    var r = run_linux;
    for ([_][]const u8{ "2.1.0", "2.1.1", "3.0.0-beta.1", "not-semver" }) |ver| {
        r.version = ver;
        try testing.expect(try assess(&m, now, r, .{ .bucket = 0 }) == .up_to_date);
    }
    r = run_linux;
    r.platform = "macos-aarch64";
    try testing.expect(try assess(&m, now, r, .{ .bucket = 0 }) == .up_to_date);
    r.platform = null;
    try testing.expect(try assess(&m, now, r, .{ .bucket = 0 }) == .up_to_date);
}

test "assess: an old seq, an expired manifest or another channel is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var m = try vector_manifest(arena.allocator());
    const now = m.issued + DAY;
    try testing.expectError(error.OldSeq, assess(&m, now, run_linux, .{ .highest_seq = 2, .bucket = 0 }));
    // The same seq again is the same manifest fetched twice.
    _ = try assess(&m, now, run_linux, .{ .highest_seq = 1, .bucket = 0 });
    _ = try assess(&m, m.expires - 1, run_linux, .{ .bucket = 0 });
    try testing.expectError(error.Expired, assess(&m, m.expires, run_linux, .{ .bucket = 0 }));
    var beta = run_linux;
    beta.channel = .beta;
    try testing.expectError(error.ChannelMismatch, assess(&m, now, beta, .{ .bucket = 0 }));
    // Expired wins over "nothing newer": a stale feed is reported, not read as up to date.
    var latest = run_linux;
    latest.version = "2.1.0";
    try testing.expectError(error.Expired, assess(&m, m.expires + DAY, latest, .{ .bucket = 0 }));
    m.seq = 7;
    try testing.expectError(error.OldSeq, assess(&m, now, latest, .{ .highest_seq = 8, .bucket = 0 }));
}

test "assess: either channel offers only a version above the running one, whatever the build's own channel" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const now = (try vector_manifest(arena.allocator())).issued + DAY;
    const Case = struct { Channel, []const u8, []const u8, bool };
    const cases = [_]Case{
        // Back to Stable from a beta: the beta stays until a stable release passes it.
        .{ .stable, "2.0.0", "2.1.0-beta.2", false },
        .{ .stable, "2.1.0", "2.1.0-beta.2", true },
        // Over to Beta: the newest beta, when it's above what runs.
        .{ .beta, "2.1.0-beta.3", "2.1.0", false },
        .{ .beta, "2.1.0-beta.1", "2.1.0-beta.2", false },
        .{ .beta, "2.1.0-beta.2", "2.1.0-beta.2", false },
        .{ .beta, "2.1.0-beta.3", "2.1.0-beta.2", true },
        .{ .beta, "2.1.1-beta.1", "2.1.0", true },
        .{ .beta, "2.1.0", "2.1.0-beta.3", true },
    };
    for (cases) |c| {
        var m = try vector_manifest(arena.allocator());
        m.channel = c[0];
        m.version = c[1];
        m.min_from = null;
        var r = run_linux;
        r.channel = c[0];
        r.version = c[2];
        const v = try assess(&m, now, r, .{ .bucket = 0 });
        testing.expectEqual(c[3], v == .available) catch |err| {
            std.debug.print("{s} list {s}, running {s}\n", .{ @tagName(c[0]), c[1], c[2] });
            return err;
        };
    }
}

test "assess: rollout lets in buckets below it, critical skips it, min_from marks a step" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var m = try vector_manifest(arena.allocator());
    const now = m.issued + DAY;
    try testing.expect(try assess(&m, now, run_linux, .{ .bucket = 9 }) == .available);
    try testing.expect(try assess(&m, now, run_linux, .{ .bucket = 10 }) == .up_to_date);
    m.rollout = 0;
    try testing.expect(try assess(&m, now, run_linux, .{ .bucket = 0 }) == .up_to_date);
    m.rollout = 100;
    try testing.expect(try assess(&m, now, run_linux, .{ .bucket = 99 }) == .available);
    m.rollout = 0;
    m.critical = true;
    const v = try assess(&m, now, run_linux, .{ .bucket = 99 });
    try testing.expect(v.available.critical);
    var old = run_linux;
    old.version = "1.9.0";
    try testing.expect(!(try assess(&m, now, old, .{ .bucket = 0 })).available.direct);
    old.version = "2.0.0-beta.3";
    try testing.expect(!(try assess(&m, now, old, .{ .bucket = 0 })).available.direct);
}

test "times parse as RFC 3339 UTC, whole seconds" {
    try testing.expectEqual(@as(i64, 0), try parse_time("1970-01-01T00:00:00Z"));
    try testing.expectEqual(@as(i64, 1_798_146_000), try parse_time("2026-12-24T21:00:00Z"));
    _ = try parse_time("2028-02-29T23:59:59Z");
    try testing.expectError(error.BadTime, parse_time("2027-02-29T00:00:00Z"));
    try testing.expectError(error.BadTime, parse_time("2026-12-20 09:00:00Z"));
    try testing.expectError(error.BadTime, parse_time("2026-12-20T24:00:00Z"));
    try testing.expectError(error.BadTime, parse_time("+026-12-20T09:00:00Z"));
}
