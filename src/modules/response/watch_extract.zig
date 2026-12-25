const std = @import("std");
const assert_eval = @import("../../net/assert_eval.zig");
const watch_set = @import("watch_set.zig");
const Entry = watch_set.Entry;
const Text = watch_set.Text;

// The watched values of one send, read off the UI thread: the send captures the paths when it
// starts, its worker reads them from the body it already holds, and the landing records only
// what was found. A large body never parses on the thread that draws.

pub const Job = struct {
    count: u8 = 0,
    paths: [watch_set.MAX_WATCHES]Text(watch_set.PATH_MAX) = undefined,
    // Filled by run():
    found: [watch_set.MAX_WATCHES]bool = @splat(false),
    entries: [watch_set.MAX_WATCHES]Entry = undefined,
    units: [watch_set.MAX_WATCHES]Text(watch_set.UNIT_MAX) = undefined,

    pub fn capture(job: *Job, set: *const watch_set.Set) void {
        job.* = .{};
        for (set.active(), 0..) |*w, i| job.paths[i] = w.path;
        job.count = set.count;
        std.debug.assert(job.count <= watch_set.MAX_WATCHES);
    }

    // The value found for `path`, with its unit, if the send's body had it.
    pub fn get(job: *const Job, path: []const u8) ?struct { entry: Entry, unit: []const u8 } {
        for (job.paths[0..job.count], 0..) |*p, i| {
            if (!job.found[i]) continue;
            if (!std.mem.eql(u8, p.slice(), path)) continue;
            return .{ .entry = job.entries[i], .unit = job.units[i].slice() };
        }
        return null;
    }
};

// Every watched path of a send with no response to read (it failed before one came).
pub fn no_response(job: *Job) void {
    mark_all(job, .no_response);
}

fn mark_all(job: *Job, state: watch_set.State) void {
    std.debug.assert(state != .value);
    for (0..job.count) |i| {
        job.entries[i] = Entry.none(0, state);
        job.units[i] = .{};
        job.found[i] = true;
    }
}

// Worker side: read every captured path from `body`. Whatever the body holds (not JSON, empty,
// cut short, a path gone, a type changed) each path gets an entry: its value, or what stood
// in its place. Nothing here trusts the body's shape.
pub fn run(job: *Job, gpa: std.mem.Allocator, body: []const u8) void {
    if (job.count == 0) return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Numbers stay text, so 12.50 keeps its trailing zero and a long one its digits.
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch return mark_all(job, .missing);
    for (job.paths[0..job.count], 0..) |*p, i| {
        job.units[i] = .{};
        job.found[i] = true;
        const v = scalar(root, p.slice());
        if (v.state != .value) {
            job.entries[i] = Entry.none(0, v.state);
            continue;
        }
        job.entries[i] = Entry.of(0, v.text);
        job.entries[i].number = v.number;
        if (unit_of(root, p.slice())) |u| job.units[i].set(u);
    }
}

const Scalar = struct { text: []const u8 = "", number: bool = false, state: watch_set.State };

// The text of the scalar at `path`: a string's contents, a number as written, true, false or
// null; or, with none there, why.
fn scalar(root: std.json.Value, path: []const u8) Scalar {
    const missing: Scalar = .{ .state = .missing };
    const v = if (path.len == 0) root else assert_eval.navigate(root, path) orelse return missing;
    return switch (v) {
        .string => |s| .{ .text = s, .state = .value },
        .number_string => |s| .{ .text = s, .number = true, .state = .value },
        .bool => |b| .{ .text = if (b) "true" else "false", .state = .value },
        .null => .{ .text = "null", .state = .value },
        .array, .object => .{ .state = .not_value },
        .integer, .float => missing, // not with parse_numbers off
    };
}

// A "currency" beside the value, as {"value": "10.00", "currency": "IDR"} sends it: a short
// code of letters, or nothing.
fn unit_of(root: std.json.Value, path: []const u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.');
    const leaf = if (dot) |d| path[d + 1 ..] else path;
    if (leaf.len == 0 or std.mem.indexOfScalar(u8, leaf, '[') != null) return null;
    if (std.mem.eql(u8, leaf, "currency")) return null;
    const up = if (dot) |d| path[0..d] else "";
    const parent = if (up.len > 0) assert_eval.navigate(root, up) orelse return null else root;
    if (parent != .object) return null;
    const c = parent.object.get("currency") orelse return null;
    if (c != .string) return null;
    if (c.string.len == 0 or c.string.len > watch_set.UNIT_MAX) return null;
    for (c.string) |ch| if (!std.ascii.isAlphabetic(ch)) return null;
    return c.string;
}

const testing = std.testing;

test "the worker reads each watched path, numbers as written, with a sibling currency" {
    const s = try testing.allocator.create(watch_set.Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    _ = s.add("data.amount.value");
    _ = s.add("data.code");
    _ = s.add("data.gone");
    _ = s.add("data.n");
    var job: Job = .{};
    job.capture(s);
    const body =
        \\{"data": {"amount": {"value": "12.50", "currency": "IDR"}, "code": "007", "n": 1.50}}
    ;
    run(&job, testing.allocator, body);
    const amount = job.get("data.amount.value").?;
    try testing.expectEqualStrings("12.50", amount.entry.value());
    try testing.expectEqualStrings("IDR", amount.unit);
    try testing.expect(!amount.entry.number);
    try testing.expectEqualStrings("007", job.get("data.code").?.entry.value());
    try testing.expect(job.get("data.gone").?.entry.state == .missing);
    const n = job.get("data.n").?;
    try testing.expectEqualStrings("1.50", n.entry.value());
    try testing.expect(n.entry.number);
}

test "a body that isn't JSON finds nothing" {
    const s = try testing.allocator.create(watch_set.Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    _ = s.add("a");
    var job: Job = .{};
    job.capture(s);
    run(&job, testing.allocator, "<html>");
    try testing.expect(job.get("a").?.entry.state == .missing);
}

fn one(path: []const u8, body: []const u8) Entry {
    var job: Job = .{ .count = 1 };
    job.paths[0].set(path);
    run(&job, testing.allocator, body);
    return job.get(path).?.entry;
}

test "every shape a response can take at a watched path gives an entry, never a crash" {
    const State = watch_set.State;
    try testing.expectEqual(State.missing, one("a", "").state); // empty
    try testing.expectEqual(State.missing, one("a", "not json").state);
    try testing.expectEqual(State.missing, one("a", "{\"a\": \"12.5").state); // cut short
    try testing.expectEqual(State.missing, one("a.b", "{\"a\": 1}").state); // through a number
    try testing.expectEqual(State.missing, one("a[3]", "{\"a\": [1]}").state);
    try testing.expectEqual(State.not_value, one("a", "{\"a\": {\"b\": 1}}").state);
    try testing.expectEqual(State.not_value, one("a", "{\"a\": [1, 2]}").state);
    const nul = one("a", "{\"a\": null}");
    try testing.expectEqualStrings("null", nul.value());
    try testing.expect(!nul.number);
    const huge = one("a", "{\"a\": 1e99999}");
    try testing.expect(huge.number); // kept as written; the math gives up on it, not the read
    try testing.expectEqualStrings("1e99999", huge.value());
    const dup = one("a", "{\"a\": 1, \"a\": 2}");
    try testing.expectEqualStrings("2", dup.value()); // the last one, as JSON.parse does
    try testing.expectEqual(State.missing, one("a", "[1, 2]").state);
    var job: Job = .{ .count = 1 };
    job.paths[0].set("a");
    no_response(&job);
    try testing.expectEqual(State.no_response, job.get("a").?.entry.state);
}

test "random bytes and random JSON shapes never break the read" {
    var prng = std.Random.DefaultPrng.init(0x5741_5443);
    const r = prng.random();
    var buf: [256]u8 = undefined;
    const pieces = [_][]const u8{
        "{",  "}",    "[",    "]",     ",",       ":",    "\"a\"",   "\"b\"", "1",      "-0.5e3",
        "\"", "null", "true", "\"x\"", "{\"a\":", "[[[[", "\\u0000", "1e400", "\u{ff}",
    };
    for (0..2000) |round| {
        var n: usize = 0;
        if (round % 2 == 0) {
            n = r.uintLessThan(usize, buf.len);
            r.bytes(buf[0..n]);
        } else {
            while (n < buf.len - 16) {
                const p = pieces[r.uintLessThan(usize, pieces.len)];
                if (n + p.len > buf.len) break;
                @memcpy(buf[n..][0..p.len], p);
                n += p.len;
                if (r.uintLessThan(u8, 8) == 0) break;
            }
        }
        var job: Job = .{ .count = 3 };
        job.paths[0].set("a");
        job.paths[1].set("a.b[0]");
        job.paths[2].set("");
        run(&job, testing.allocator, buf[0..n]);
        for (0..3) |i| try testing.expect(job.found[i]);
    }
}
