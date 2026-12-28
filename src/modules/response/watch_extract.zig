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
    paths: [watch_set.MAX_WATCHES]Text(watch_set.PATH_MAX) = @splat(.{}),
    unit_paths: [watch_set.MAX_WATCHES]Text(watch_set.PATH_MAX) = @splat(.{}),
    // Filled by run():
    found: [watch_set.MAX_WATCHES]bool = @splat(false),
    entries: [watch_set.MAX_WATCHES]Entry = undefined,
    units: [watch_set.MAX_WATCHES]Text(watch_set.UNIT_MAX) = undefined,
    // The send says what the unit is (possibly none); false leaves the watch's unit as it was.
    unit_read: [watch_set.MAX_WATCHES]bool = @splat(false),

    pub fn capture(job: *Job, set: *const watch_set.Set) void {
        job.* = .{};
        for (set.active(), 0..) |*w, i| {
            job.paths[i] = w.path;
            job.unit_paths[i] = w.unit_path;
        }
        job.count = set.count;
        std.debug.assert(job.count <= watch_set.MAX_WATCHES);
    }

    // The value found for `path`, with its unit, if the send's body had it. A null unit leaves
    // the watch's as it was; "" takes it away.
    pub fn get(job: *const Job, path: []const u8) ?struct { entry: Entry, unit: ?[]const u8 } {
        for (job.paths[0..job.count], 0..) |*p, i| {
            if (!job.found[i]) continue;
            if (!std.mem.eql(u8, p.slice(), path)) continue;
            const unit: ?[]const u8 = if (job.unit_read[i]) job.units[i].slice() else null;
            return .{ .entry = job.entries[i], .unit = unit };
        }
        return null;
    }
};

// Every watched path of a send with no response to read (it failed before one came).
pub fn no_response(job: *Job) void {
    mark_all(job, .no_response);
}

// A picked unit path in a body that isn't JSON is missing like the value: no unit. With no
// response at all, the unit stays.
fn mark_all(job: *Job, state: watch_set.State) void {
    std.debug.assert(state != .value);
    for (0..job.count) |i| {
        job.entries[i] = Entry.none(0, state);
        job.units[i] = .{};
        job.unit_read[i] = state == .missing and job.unit_paths[i].n > 0;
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
        job.unit_read[i] = false;
        job.found[i] = true;
        const v = scalar(root, p.slice());
        if (job.unit_paths[i].n > 0) {
            // A picked unit overrides the sibling, and a send without it has none.
            job.unit_read[i] = true;
            if (unit_at(root, job.unit_paths[i].slice())) |u| job.units[i].set(u);
        }
        if (v.state != .value) {
            job.entries[i] = Entry.none(0, v.state);
            continue;
        }
        job.entries[i] = Entry.of(0, v.text);
        job.entries[i].number = v.number;
        if (job.unit_paths[i].n > 0) continue;
        if (sibling_unit(root, p.slice())) |u| {
            job.units[i].set(u);
            job.unit_read[i] = true;
        }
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

// Sibling names a unit goes by, after "<leaf>_unit" and "<leaf>Unit".
const UNIT_NAMES = [_][]const u8{ "unit", "units", "uom", "currency" };

// A unit beside the value, as {"value": "10.00", "currency": "IDR"} or {"speed": 40,
// "speed_unit": "km/h"} sends it: the first sibling that is a unit string, or nothing.
fn sibling_unit(root: std.json.Value, path: []const u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.');
    const leaf = if (dot) |d| path[d + 1 ..] else path;
    if (leaf.len == 0 or std.mem.indexOfScalar(u8, leaf, '[') != null) return null;
    for (UNIT_NAMES) |n| if (std.mem.eql(u8, leaf, n)) return null;
    const up = if (dot) |d| path[0..d] else "";
    const parent = if (up.len > 0) assert_eval.navigate(root, up) orelse return null else root;
    if (parent != .object) return null;
    std.debug.assert(leaf.len <= watch_set.PATH_MAX);
    var buf: [watch_set.PATH_MAX + "Unit".len + 1]u8 = undefined;
    const snake = std.fmt.bufPrint(&buf, "{s}_unit", .{leaf}) catch unreachable;
    if (unit_string(parent.object.get(snake))) |u| return u;
    const camel = std.fmt.bufPrint(&buf, "{s}Unit", .{leaf}) catch unreachable;
    if (unit_string(parent.object.get(camel))) |u| return u;
    for (UNIT_NAMES) |n| if (unit_string(parent.object.get(n))) |u| return u;
    return null;
}

// Whether `path` is one of the siblings sibling_unit reads for the value at `watch_path`.
pub fn is_sibling_path(watch_path: []const u8, path: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, watch_path, '.');
    const leaf = if (dot) |d| watch_path[d + 1 ..] else watch_path;
    const up = if (dot) |d| watch_path[0 .. d + 1] else "";
    if (leaf.len == 0 or std.mem.indexOfScalar(u8, leaf, '[') != null) return false;
    for (UNIT_NAMES) |n| if (std.mem.eql(u8, leaf, n)) return false;
    if (!std.mem.startsWith(u8, path, up)) return false;
    const name = path[up.len..];
    if (std.mem.startsWith(u8, name, leaf)) {
        const tail = name[leaf.len..];
        if (std.mem.eql(u8, tail, "_unit") or std.mem.eql(u8, tail, "Unit")) return true;
    }
    for (UNIT_NAMES) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

// The unit at a picked path: a string that passes as one, or nothing.
fn unit_at(root: std.json.Value, path: []const u8) ?[]const u8 {
    const v = if (path.len == 0) root else assert_eval.navigate(root, path) orelse return null;
    return unit_string(v);
}

fn unit_string(v: ?std.json.Value) ?[]const u8 {
    const s = switch (v orelse return null) {
        .string => |s| s,
        else => return null,
    };
    return watch_set.unit_text(s);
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
    try testing.expectEqualStrings("IDR", amount.unit.?);
    try testing.expect(!amount.entry.number);
    try testing.expectEqualStrings("007", job.get("data.code").?.entry.value());
    try testing.expect(job.get("data.gone").?.entry.state == .missing);
    const n = job.get("data.n").?;
    try testing.expectEqualStrings("1.50", n.entry.value());
    try testing.expect(n.entry.number);
}

// The unit one send gives the watch at `path`: null leaves it as it was.
fn unit_for(path: []const u8, unit_path: []const u8, body: []const u8) ?Text(watch_set.UNIT_MAX) {
    var job: Job = .{ .count = 1 };
    job.paths[0].set(path);
    job.unit_paths[0].set(unit_path);
    run(&job, testing.allocator, body);
    const u = job.get(path).?.unit orelse return null;
    var t: Text(watch_set.UNIT_MAX) = .{};
    t.set(u);
    return t;
}

fn expect_unit(want: []const u8, path: []const u8, body: []const u8) !void {
    const got = unit_for(path, "", body) orelse return error.TestExpectedUnit;
    try testing.expectEqualStrings(want, got.slice());
}

test "a unit comes from the first sibling that is one, in order" {
    try expect_unit("°C", "d.temp",
        \\{"d": {"temp": 21.5, "temp_unit": "°C", "tempUnit": "F", "unit": "K"}}
    );
    try expect_unit("°F", "temp",
        \\{"temp": 21.5, "tempUnit": "°F", "unit": "K"}
    );
    try expect_unit("%", "v",
        \\{"v": 40, "units": "x", "unit": "%"}
    );
    try expect_unit("m", "v",
        \\{"v": 1, "uom": "kg", "units": "m"}
    );
    try expect_unit("kg", "v",
        \\{"v": 1, "currency": "IDR", "uom": "kg"}
    );
    // A ticker isn't a unit.
    try testing.expect(unit_for("v", "",
        \\{"v": 1, "symbol": "AAPL"}
    ) == null);
    // Only a unit string counts; the next name is tried.
    try expect_unit("kWh", "v",
        \\{"v": 1, "v_unit": "", "vUnit": 5, "unit": null, "units": " kWh "}
    );
    try expect_unit("\u{b5}s", "[0].t",
        \\[{"t": 3, "unit": "\u00b5s"}]
    );
    // A unit name watched itself, an array leaf, or no sibling: none.
    try testing.expect(unit_for("currency", "",
        \\{"currency": "IDR", "unit": "x"}
    ) == null);
    try testing.expect(unit_for("unit", "",
        \\{"unit": "kg", "currency": "x"}
    ) == null);
    try testing.expect(unit_for("a[0]", "",
        \\{"a": [1], "unit": "x"}
    ) == null);
    try testing.expect(unit_for("v", "",
        \\{"v": 1}
    ) == null);
}

test "a unit with control characters, a line break, too many bytes or only spaces is none" {
    const bodies = [_][]const u8{
        \\{"v": 1, "unit": "a\u0001"}
        ,
        \\{"v": 1, "unit": "k\nm"}
        ,
        \\{"v": 1, "unit": "k\tm"}
        ,
        \\{"v": 1, "unit": "kilowatthours"}
        ,
        \\{"v": 1, "unit": "   "}
        ,
        \\{"v": 1, "unit": "\udc00"}
        ,
        \\{"v": 1, "unit": "x\u0085"}
        ,
    };
    for (bodies) |b| try testing.expect(unit_for("v", "", b) == null);
    try expect_unit("kilowatthour", "v",
        \\{"v": 1, "unit": "kilowatthour"}
    );
}

test "a picked unit path wins over a sibling, and a send without it has no unit" {
    const body =
        \\{"t": 21.5, "unit": "K", "meta": {"scale": "°C", "n": 3, "bad": "a\nb"}}
    ;
    try testing.expectEqualStrings("°C", unit_for("t", "meta.scale", body).?.slice());
    try testing.expectEqualStrings("", unit_for("t", "meta.gone", body).?.slice());
    try testing.expectEqualStrings("", unit_for("t", "meta.n", body).?.slice());
    try testing.expectEqualStrings("", unit_for("t", "meta.bad", body).?.slice());
    try testing.expectEqualStrings("", unit_for("t", "meta.scale", "not json").?.slice());
    // The unit is read even when the value isn't there this time.
    try testing.expectEqualStrings("°C", unit_for("gone", "meta.scale", body).?.slice());
    var job: Job = .{ .count = 1 };
    job.paths[0].set("t");
    job.unit_paths[0].set("meta.scale");
    no_response(&job);
    try testing.expect(job.get("t").?.unit == null); // no response: the unit stays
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

test "the sibling paths a value's unit is read from" {
    try testing.expect(is_sibling_path("d.temp", "d.temp_unit"));
    try testing.expect(is_sibling_path("d.temp", "d.tempUnit"));
    try testing.expect(is_sibling_path("d.temp", "d.currency"));
    try testing.expect(is_sibling_path("temp", "unit"));
    try testing.expect(!is_sibling_path("d.temp", "e.unit"));
    try testing.expect(!is_sibling_path("d.temp", "d.symbol"));
    try testing.expect(!is_sibling_path("d.temp", "d.x.unit"));
    try testing.expect(!is_sibling_path("d.unit", "d.currency"));
    try testing.expect(!is_sibling_path("a[0]", "unit"));
}
