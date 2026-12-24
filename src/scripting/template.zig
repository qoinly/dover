// The `{{$fn(...)}}` dynamic-value template functions: timestamps, uuids, random values, encodings;
// a fresh value per call. Resolved by `{{...}}` substitution and exposed to scripts as
// `dover.template.*`.

const std = @import("std");
const faker = @import("lib/faker.zig");

// Randomness + wall clock a resolution needs. The builder fills it from the send's Sys; the script
// binding from the run's injected time + the global Io.
pub const Ctx = struct { io: std.Io, now_ms: i64 };

// The catalogue, so callers (the script binding) can enumerate the surface.
pub const names = [_][]const u8{
    "timestamp",       "timestampMs",  "isoTimestamp", "uuid",           "uuid7",
    "randomInt",       "randomString", "randomEmail",  "randomFromList", "base64Encode",
    "base64UrlEncode", "urlEncode",
};

// Resolve a "$fn" / "$fn(a, b)" token to its value (duped into `arena`), or null when the function
// is unknown; the caller then leaves the token literal.
pub fn token(arena: std.mem.Allocator, ctx: Ctx, tok: []const u8) ?[]const u8 {
    if (tok.len < 2 or tok[0] != '$') return null;
    const body = tok[1..];
    var name = body;
    var argv: [16][]const u8 = undefined;
    var argc: usize = 0;
    if (std.mem.indexOfScalar(u8, body, '(')) |lp| {
        name = body[0..lp];
        const rp = std.mem.lastIndexOfScalar(u8, body, ')') orelse return null;
        const inner = body[lp + 1 .. rp];
        if (std.mem.trim(u8, inner, " ").len > 0) {
            var it = std.mem.splitScalar(u8, inner, ',');
            while (it.next()) |a| {
                if (argc >= argv.len) break;
                argv[argc] = std.mem.trim(u8, a, " ");
                argc += 1;
            }
        }
    }
    return call(arena, ctx, std.mem.trim(u8, name, " "), argv[0..argc]);
}

// Call a template function by name with already-split string args.
pub fn call(arena: std.mem.Allocator, ctx: Ctx, name: []const u8, args: []const []const u8) ?[]const u8 {
    const eq = std.mem.eql;
    if (eq(u8, name, "timestamp")) return fmt(arena, "{d}", .{@divFloor(ctx.now_ms, 1000)});
    if (eq(u8, name, "timestampMs")) return fmt(arena, "{d}", .{ctx.now_ms});
    if (eq(u8, name, "isoTimestamp")) return iso(arena, ctx.now_ms);
    if (eq(u8, name, "uuid")) return uuid(arena, ctx.io, 0x40, 0);
    if (eq(u8, name, "uuid7")) return uuid(arena, ctx.io, 0x70, ctx.now_ms);
    if (eq(u8, name, "randomInt")) return random_int(arena, ctx.io, args);
    if (eq(u8, name, "randomString")) return random_string(arena, ctx.io, args);
    if (eq(u8, name, "randomEmail")) return faker.email_string(arena);
    if (eq(u8, name, "randomFromList")) return random_from_list(ctx.io, args);
    if (eq(u8, name, "base64Encode")) return base64(arena, std.base64.standard, args);
    if (eq(u8, name, "base64UrlEncode")) return base64(arena, std.base64.url_safe_no_pad, args);
    if (eq(u8, name, "urlEncode")) return url_encode(arena, args);
    return null;
}

fn fmt(arena: std.mem.Allocator, comptime f: []const u8, a: anytype) ?[]const u8 {
    return std.fmt.allocPrint(arena, f, a) catch null;
}

fn iso(arena: std.mem.Allocator, now_ms: i64) ?[]const u8 {
    if (now_ms < 0) return null;
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@divFloor(now_ms, 1000)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return fmt(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        yd.year,                                md.month.numeric(),      md.day_index + 1,
        ds.getHoursIntoDay(),                   ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
        @as(u64, @intCast(@mod(now_ms, 1000))),
    });
}

const HEX = "0123456789abcdef";

fn uuid(arena: std.mem.Allocator, io: std.Io, comptime version: u8, now_ms: i64) ?[]const u8 {
    var b: [16]u8 = undefined;
    io.random(&b);
    if (version == 0x70) std.mem.writeInt(u48, b[0..6], @truncate(@as(u64, @intCast(@max(now_ms, 0)))), .big);
    b[6] = (b[6] & 0x0f) | version;
    b[8] = (b[8] & 0x3f) | 0x80;
    const out = arena.alloc(u8, 36) catch return null;
    var j: usize = 0;
    for (b, 0..) |byte, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            out[j] = '-';
            j += 1;
        }
        out[j] = HEX[byte >> 4];
        out[j + 1] = HEX[byte & 0xf];
        j += 2;
    }
    return out;
}

fn random_int(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) ?[]const u8 {
    if (args.len < 2) return null;
    const min = std.fmt.parseInt(i64, args[0], 10) catch return null;
    const max = std.fmt.parseInt(i64, args[1], 10) catch return null;
    if (max < min) return null;
    var r: [8]u8 = undefined;
    io.random(&r);
    const span: u64 = @intCast(max - min + 1);
    const v = min + @as(i64, @intCast(std.mem.readInt(u64, &r, .little) % span));
    return fmt(arena, "{d}", .{v});
}

const ALNUM = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

fn random_string(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) ?[]const u8 {
    const n = if (args.len > 0) (std.fmt.parseInt(usize, args[0], 10) catch 16) else 16;
    const len = @min(n, 4096);
    const out = arena.alloc(u8, len) catch return null;
    const r = arena.alloc(u8, len) catch return null;
    io.random(r);
    for (out, r) |*ch, rb| ch.* = ALNUM[rb % ALNUM.len];
    return out;
}

fn random_from_list(io: std.Io, args: []const []const u8) ?[]const u8 {
    if (args.len == 0) return null;
    var r: [8]u8 = undefined;
    io.random(&r);
    return args[std.mem.readInt(u64, &r, .little) % args.len]; // a slice into the token; caller dupes
}

fn base64(arena: std.mem.Allocator, comptime codecs: std.base64.Codecs, args: []const []const u8) ?[]const u8 {
    const src = if (args.len > 0) args[0] else "";
    const out = arena.alloc(u8, codecs.Encoder.calcSize(src.len)) catch return null;
    return codecs.Encoder.encode(out, src);
}

fn url_encode(arena: std.mem.Allocator, args: []const []const u8) ?[]const u8 {
    const src = if (args.len > 0) args[0] else "";
    var out: std.ArrayList(u8) = .empty;
    for (src) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
            out.append(arena, ch) catch return null;
        } else {
            out.appendSlice(arena, &.{ '%', HEX[ch >> 4], HEX[ch & 0xf] }) catch return null;
        }
    }
    // uppercase hex per RFC 3986 convention
    for (out.items) |*ch| ch.* = std.ascii.toUpper(ch.*);
    return out.toOwnedSlice(arena) catch null;
}
