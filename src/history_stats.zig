// The numbers both History screens show over a workspace's sends: how many, how many succeeded,
// the median time, and the strip of recent response times. Pure, so the phone and the desktop
// draw the same summary from the same rules.
const std = @import("std");
const history = @import("history.zig");

const Entry = history.Entry;

// The strip always has this many slots; the newest sends fill it from the right.
pub const STRIP_MAX = 30;

// A send whose checks failed counts as failed too, as its response page and button say.
pub fn failed(e: *const Entry) bool {
    return e.status == 0 or e.status >= 400 or e.checks_failed > 0;
}

pub const Summary = struct {
    total: usize = 0,
    ok: usize = 0,
    fails: usize = 0,
    pct: usize = 0, // of the sends that succeeded, rounded down
    median_ms: u32 = 0,
};

pub fn summarize(all: []const *const Entry) Summary {
    std.debug.assert(all.len <= history.CAP);
    if (all.len == 0) return .{};
    var times: [history.CAP]u32 = undefined;
    var ok: usize = 0;
    for (all, 0..) |e, i| {
        ok += @intFromBool(!failed(e));
        times[i] = e.duration_ms;
    }
    std.mem.sort(u32, times[0..all.len], {}, std.sort.asc(u32));
    return .{
        .total = all.len,
        .ok = ok,
        .fails = all.len - ok,
        .pct = ok * 100 / all.len,
        .median_ms = times[all.len / 2],
    };
}

pub const Bar = struct {
    // 0..1 of the strip's height: the square root of the time over the slowest shown, so a
    // fast stretch still reads beside one slow send.
    share: f32,
    status: u16,
    // No response, or checks that failed: drawn in the failure color whatever the status.
    bad: bool,
};

// The newest sends of `all` (newest first) as bars, oldest first, at most STRIP_MAX.
pub fn strip(all: []const *const Entry, out: *[STRIP_MAX]Bar) []const Bar {
    const n = @min(all.len, STRIP_MAX);
    var slowest: u32 = 1;
    for (all[0..n]) |e| slowest = @max(slowest, e.duration_ms);
    for (0..n) |k| {
        const e = all[n - 1 - k];
        const ratio = @as(f32, @floatFromInt(e.duration_ms)) / @as(f32, @floatFromInt(slowest));
        out[k] = .{ .share = @sqrt(ratio), .status = e.status, .bad = e.status == 0 or e.checks_failed > 0 };
    }
    return out[0..n];
}

const testing = std.testing;

fn entries(log: *const history.Log, buf: []*const Entry) []*const Entry {
    for (buf[0..log.len()], 0..) |*p, i| p.* = log.at(i);
    return buf[0..log.len()];
}

test "a failed send is a 4xx or 5xx, no answer, or a send whose checks failed" {
    var log = history.Log{};
    log.record("w", .GET, "u", "r", 399, 1, 1, 0);
    try testing.expect(!failed(log.at(0)));
    log.record("w", .GET, "u", "r", 400, 1, 2, 0);
    try testing.expect(failed(log.at(0)));
    log.record("w", .GET, "u", "r", 0, 1, 3, 0);
    try testing.expect(failed(log.at(0)));
    log.record("w", .GET, "u", "r", 200, 1, 4, 1);
    try testing.expect(failed(log.at(0)));
}

test "the summary counts the sends that succeeded and takes the median time" {
    var log = history.Log{};
    log.record("w", .GET, "u", "r", 200, 300, 1, 0);
    log.record("w", .GET, "u", "r", 500, 10, 2, 0);
    log.record("w", .GET, "u", "r", 200, 20, 3, 0);
    log.record("w", .GET, "u", "r", 201, 1000, 4, 0);
    var buf: [history.CAP]*const Entry = undefined;
    const s = summarize(entries(&log, &buf));
    try testing.expectEqual(@as(usize, 4), s.total);
    try testing.expectEqual(@as(usize, 3), s.ok);
    try testing.expectEqual(@as(usize, 1), s.fails);
    try testing.expectEqual(@as(usize, 75), s.pct);
    try testing.expectEqual(@as(u32, 300), s.median_ms);
    try testing.expectEqual(@as(usize, 0), summarize(&.{}).total);
}

test "the strip runs oldest to newest, scaled to the slowest, failures marked" {
    var log = history.Log{};
    log.record("w", .GET, "u", "r", 200, 25, 1, 0);
    log.record("w", .GET, "u", "r", 0, 100, 2, 0);
    log.record("w", .GET, "u", "r", 200, 0, 3, 2);
    var buf: [history.CAP]*const Entry = undefined;
    var bars: [STRIP_MAX]Bar = undefined;
    const got = strip(entries(&log, &buf), &bars);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectApproxEqAbs(@as(f32, 0.5), got[0].share, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1), got[1].share, 0.001);
    try testing.expect(!got[0].bad and got[1].bad and got[2].bad);
    try testing.expectEqual(@as(f32, 0), got[2].share);
}

test "the strip keeps only the newest sends when there are more than it holds" {
    var log = history.Log{};
    for (0..STRIP_MAX + 5) |i| log.record("w", .GET, "u", "r", 200, @intCast(i + 1), @intCast(i), 0);
    var buf: [history.CAP]*const Entry = undefined;
    var bars: [STRIP_MAX]Bar = undefined;
    const got = strip(entries(&log, &buf), &bars);
    try testing.expectEqual(@as(usize, STRIP_MAX), got.len);
    try testing.expectApproxEqAbs(@as(f32, 1), got[STRIP_MAX - 1].share, 0.001);
    try testing.expect(got[0].share < got[1].share);
}
