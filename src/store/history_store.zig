const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const paths = @import("../platform/paths.zig");
const reader = @import("toml/reader.zig");
const Writer = @import("toml/writer.zig").Writer;
const history = @import("../history.zig");
const model = @import("../model/root.zig");

// Sent-request history: <state>/history.toml holds [[entry]] sections, oldest first, so
// loading replays them into the ring in order. Best-effort like the other small stores:
// a missing or corrupt file means an empty history.

const FILE = "history.toml";
const READ_LIMIT = std.Io.Limit.limited(1 << 20);

// Fills `log` where it lives: the ring is too large to pass around by value.
pub fn load(sys: Sys, log: *history.Log) void {
    log.* = .{};
    load_impl(sys, log) catch {
        log.* = .{};
    };
}

fn load_impl(sys: Sys, log: *history.Log) !void {
    const path = try paths.file(sys, .state, FILE);
    defer sys.gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, READ_LIMIT) catch return;
    defer sys.gpa.free(bytes);
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    decode(try reader.parse(arena.allocator(), bytes), log);
}

fn decode(doc: anytype, log: *history.Log) void {
    std.debug.assert(log.count == 0);
    for (doc.sections) |sec| {
        if (!std.mem.eql(u8, sec.path, "entry")) continue;
        const t = sec.table;
        const rid = t.get_string("rid") orelse continue;
        const method = std.meta.stringToEnum(model.Method, t.get_string("method") orelse "GET") orelse .GET;
        log.record(
            t.get_string("ws") orelse "",
            method,
            t.get_string("url") orelse "",
            rid,
            @intCast(std.math.clamp(t.get_int("status") orelse 0, 0, std.math.maxInt(u16))),
            @intCast(std.math.clamp(t.get_int("duration_ms") orelse 0, 0, std.math.maxInt(u32))),
            t.get_int("sent_at") orelse 0,
            // Absent in a file written before checks were kept: none failed.
            @intCast(std.math.clamp(t.get_int("checks_failed") orelse 0, 0, std.math.maxInt(u16))),
        );
    }
}

pub fn save(sys: Sys, log: *const history.Log) void {
    save_impl(sys, log) catch {};
}

fn save_impl(sys: Sys, log: *const history.Log) !void {
    const path = try paths.file(sys, .state, FILE);
    defer sys.gpa.free(path);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sys.gpa);
    try encode(&buf, sys.gpa, log);
    try write_atomic(sys, path, buf.items);
}

// Through a temporary file and a rename: a crash mid-write leaves the history as it was, not a
// cut file that reads as an empty one.
fn write_atomic(sys: Sys, p: []const u8, data: []const u8) !void {
    std.debug.assert(p.len > 0);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{p});
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(sys.io, .{ .sub_path = tmp, .data = data });
    cwd.rename(tmp, cwd, p, sys.io) catch |e| {
        cwd.deleteFile(sys.io, tmp) catch {};
        return e;
    };
}

fn encode(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, log: *const history.Log) !void {
    var w = Writer{ .buf = buf, .gpa = gpa };
    var i = log.len();
    while (i > 0) {
        i -= 1; // oldest first
        const e = log.at(i);
        try w.array("entry");
        try w.string("ws", e.ws());
        try w.string("rid", e.rid());
        try w.string("method", e.method.label());
        try w.string("url", e.url());
        try w.int("status", e.status);
        try w.int("duration_ms", e.duration_ms);
        try w.int("sent_at", e.sent_at);
        if (e.checks_failed > 0) try w.int("checks_failed", e.checks_failed);
    }
}

test "history round-trips through the file format in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const log = try a.create(history.Log);
    log.* = .{};
    log.record("ws-a", .GET, "https://api.test/users?q=\"x\"", "r1", 200, 62, 1000, 0);
    log.record("ws-b", .POST, "https://api.test/posts", "r2", 201, 1350, 2000, 3);
    var buf: std.ArrayList(u8) = .empty;
    try encode(&buf, a, log);
    const back = try a.create(history.Log);
    back.* = .{};
    decode(try reader.parse(a, buf.items), back);
    try std.testing.expectEqual(@as(usize, 2), back.len());
    const newest = back.at(0);
    try std.testing.expectEqualStrings("r2", newest.rid());
    try std.testing.expectEqualStrings("ws-b", newest.ws());
    try std.testing.expectEqual(model.Method.POST, newest.method);
    try std.testing.expectEqual(@as(u32, 1350), newest.duration_ms);
    try std.testing.expectEqual(@as(u16, 3), newest.checks_failed);
    try std.testing.expectEqual(@as(u16, 0), back.at(1).checks_failed);
    try std.testing.expectEqualStrings("https://api.test/users?q=\"x\"", back.at(1).url());
}
