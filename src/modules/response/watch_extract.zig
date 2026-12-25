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

// Worker side: read every captured path from `body`.
pub fn run(job: *Job, gpa: std.mem.Allocator, body: []const u8) void {
    if (job.count == 0) return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Numbers stay text, so 12.50 keeps its trailing zero and a long one its digits.
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{
        .parse_numbers = false,
    }) catch return;
    for (job.paths[0..job.count], 0..) |*p, i| {
        const v = scalar(root, p.slice()) orelse continue;
        job.entries[i] = Entry.of(0, v.text);
        job.entries[i].number = v.number;
        job.units[i] = .{};
        if (unit_of(root, p.slice())) |u| job.units[i].set(u);
        job.found[i] = true;
    }
}

const Scalar = struct { text: []const u8, number: bool };

// The text of the scalar at `path`: a string's contents, a number as written, true, false or
// null. Objects, arrays and a missing path have none.
fn scalar(root: std.json.Value, path: []const u8) ?Scalar {
    const v = if (path.len == 0) root else assert_eval.navigate(root, path) orelse return null;
    return switch (v) {
        .string => |s| .{ .text = s, .number = false },
        .number_string => |s| .{ .text = s, .number = true },
        .bool => |b| .{ .text = if (b) "true" else "false", .number = false },
        .null => .{ .text = "null", .number = false },
        .integer, .float, .array, .object => null, // not with parse_numbers off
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
    try testing.expect(job.get("data.gone") == null);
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
    try testing.expect(job.get("a") == null);
}
