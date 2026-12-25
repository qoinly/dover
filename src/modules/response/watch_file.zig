const std = @import("std");
const builtin = @import("builtin");
const Sys = @import("../../platform/sys.zig").Sys;
const reader = @import("../../store/toml/reader.zig");
const Writer = @import("../../store/toml/writer.zig").Writer;
const ws_mod = @import("watch_set.zig");
const Set = ws_mod.Set;
const Entry = ws_mod.Entry;

// Watched values on disk: <data>/watch/<workspace>/<request>.toml, one small file per
// request, named by hashes of the ids. Only on this device: never in a workspace's files
// (Git and Cloud Sync carry those) and never in the variables store.

pub const DIR = "watch";
const EXT = ".toml";
const READ_LIMIT = std.Io.Limit.limited(1 << 20);

comptime {
    // The largest file a full set writes stays well under what is read back.
    const entry_line = 96;
    std.debug.assert(ws_mod.MAX_WATCHES * ws_mod.MAX_ENTRIES * (entry_line + 64) < 1 << 20);
}

fn name(buf: *[16]u8, id: []const u8) []const u8 {
    std.debug.assert(id.len > 0);
    return std.fmt.bufPrint(buf, "{x:0>16}", .{std.hash.Wyhash.hash(0, id)}) catch unreachable;
}

fn ws_dir(buf: []u8, base: []const u8, ws: []const u8) ![]const u8 {
    var hb: [16]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/" ++ DIR ++ "/{s}", .{ base, name(&hb, ws) });
}

fn file_path(buf: []u8, base: []const u8, ws: []const u8, rid: []const u8) ![]const u8 {
    var wb: [16]u8 = undefined;
    var rb: [16]u8 = undefined;
    const w = name(&wb, ws);
    return std.fmt.bufPrint(buf, "{s}/" ++ DIR ++ "/{s}/{s}" ++ EXT, .{ base, w, name(&rb, rid) });
}

// `set` becomes what is kept for (ws, rid), or an empty set when nothing is (or the file
// can't be read: a watch history is worth less than a crash or a stuck screen).
pub fn load(sys: Sys, base: []const u8, ws: []const u8, rid: []const u8, set: *Set) void {
    set.reset(ws, rid);
    if (base.len == 0 or ws.len == 0 or rid.len == 0) return;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = file_path(&pb, base, ws, rid) catch return;
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, p, sys.gpa, READ_LIMIT) catch return;
    defer sys.gpa.free(bytes);
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const doc = reader.parse(arena.allocator(), bytes) catch return;
    decode(doc, set);
    std.debug.assert(set.is(ws, rid));
}

pub fn decode(doc: anytype, set: *Set) void {
    std.debug.assert(set.loaded);
    std.debug.assert(set.count == 0);
    for (doc.sections) |sec| {
        const t = sec.table;
        if (std.mem.eql(u8, sec.path, "request")) {
            set.off = t.get_bool("off") orelse false;
            set.hidden = t.get_bool("hidden") orelse false;
            set.cards = t.get_bool("cards") orelse false;
        } else if (std.mem.eql(u8, sec.path, "watch")) {
            if (set.add(t.get_string("path") orelse continue) != .added) continue;
            set.watches[set.count - 1].unit.set(t.get_string("unit") orelse "");
        } else if (std.mem.eql(u8, sec.path, "entry")) {
            const i = t.get_int("w") orelse continue;
            if (i < 0 or i >= set.count) continue;
            var e = Entry.of(t.get_int("at") orelse continue, t.get_string("v") orelse continue);
            if (t.get_int("hash")) |h| e.hash = @bitCast(h);
            set.watches[@intCast(i)].record(e);
        }
    }
}

pub fn encode(w: *Writer, set: *const Set) !void {
    std.debug.assert(set.loaded);
    std.debug.assert(set.count <= ws_mod.MAX_WATCHES);
    try w.table("request");
    try w.boolean("off", set.off);
    try w.boolean("hidden", set.hidden);
    try w.boolean("cards", set.cards);
    for (set.active()) |*watch| {
        try w.array("watch");
        try w.string("path", watch.path.slice());
        if (watch.unit.n > 0) try w.string("unit", watch.unit.slice());
    }
    for (set.active(), 0..) |*watch, i| for (watch.history()) |*e| {
        try w.array("entry");
        try w.int("w", @intCast(i));
        try w.int("at", e.at_ms);
        try w.int("hash", @bitCast(e.hash));
        try w.string("v", e.value());
    };
}

// Best effort: a failure keeps the previous file. A set with nothing in it and no switch
// set takes its file away instead.
pub fn save(sys: Sys, base: []const u8, set: *const Set) void {
    if (base.len == 0 or set.ws.n == 0 or set.rid.n == 0) return;
    save_impl(sys, base, set) catch |e| {
        std.log.warn("watch: couldn't keep watched values: {s}", .{@errorName(e)});
    };
}

const owner_file: std.Io.File.Permissions =
    if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
const owner_dir: std.Io.File.Permissions =
    if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);

fn save_impl(sys: Sys, base: []const u8, set: *const Set) !void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try file_path(&pb, base, set.ws.slice(), set.rid.slice());
    const cwd = std.Io.Dir.cwd();
    if (set.count == 0 and !set.off) {
        cwd.deleteFile(sys.io, p) catch {};
        return;
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sys.gpa);
    var w = Writer{ .buf = &buf, .gpa = sys.gpa };
    try encode(&w, set);
    var db: [std.fs.max_path_bytes]u8 = undefined;
    _ = try cwd.createDirPathStatus(sys.io, try ws_dir(&db, base, set.ws.slice()), owner_dir);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tb, "{s}.tmp", .{p});
    try cwd.writeFile(sys.io, .{
        .sub_path = tmp,
        .data = buf.items,
        .flags = .{ .permissions = owner_file },
    });
    cwd.rename(tmp, cwd, p, sys.io) catch |e| {
        cwd.deleteFile(sys.io, tmp) catch {};
        return e;
    };
}

// Every watch of `ws`, as when the workspace goes.
pub fn forget_workspace(sys: Sys, base: []const u8, ws: []const u8) void {
    if (base.len == 0 or ws.len == 0) return;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const d = ws_dir(&db, base, ws) catch return;
    std.debug.assert(std.mem.indexOf(u8, d, "/" ++ DIR ++ "/") != null);
    std.Io.Dir.cwd().deleteTree(sys.io, d) catch {};
}

const testing = std.testing;
const test_dir = @import("../../store/test_dir.zig");

fn test_sys() Sys {
    const io = std.Io.Threaded.global_single_threaded.io();
    return .{ .gpa = testing.allocator, .io = io, .env = std.process.Environ.empty };
}

test "watched values come back after a restart, exact, with the request's switches" {
    const sys = test_sys();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-watch-a", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, dir) catch {};
    defer cwd.deleteTree(sys.io, dir) catch {};
    const sets = try testing.allocator.alloc(Set, 2);
    defer testing.allocator.free(sets);
    const s = &sets[0];
    s.reset("ws_a", "req-1");
    s.cards = true;
    try testing.expectEqual(ws_mod.Added.added, s.add("data.accountInfos[0].amount.value"));
    s.watches[0].unit.set("IDR");
    s.watches[0].record(Entry.of(1000, "139968742901.00"));
    s.watches[0].record(Entry.of(121_000, "139968742401.00"));
    try testing.expectEqual(ws_mod.Added.added, s.add("status"));
    s.watches[1].record(Entry.of(1000, "say \"hi\"\nthere"));
    save(sys, dir, s);

    const back = &sets[1];
    load(sys, dir, "ws_a", "req-1", back);
    try testing.expect(back.cards);
    try testing.expect(!back.off);
    try testing.expectEqual(@as(u8, 2), back.count);
    const amount = &back.watches[0];
    try testing.expectEqualStrings("data.accountInfos[0].amount.value", amount.path.slice());
    try testing.expectEqualStrings("IDR", amount.unit.slice());
    try testing.expectEqual(@as(u16, 2), amount.count);
    try testing.expectEqualStrings("139968742401.00", amount.entries[1].value());
    try testing.expectEqual(@as(i64, 121_000), amount.entries[1].at_ms);
    try testing.expectEqual(s.watches[0].entries[1].hash, amount.entries[1].hash);
    try testing.expectEqualStrings("say \"hi\" there", back.watches[1].entries[0].value());

    // Another request, or another workspace, keeps nothing of this one's.
    load(sys, dir, "ws_b", "req-1", back);
    try testing.expectEqual(@as(u8, 0), back.count);
    load(sys, dir, "ws_a", "req-2", back);
    try testing.expectEqual(@as(u8, 0), back.count);

    // Watching nothing, with watching on, leaves no file behind.
    s.count = 0;
    save(sys, dir, s);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try file_path(&pb, dir, "ws_a", "req-1");
    try testing.expectError(error.FileNotFound, cwd.statFile(sys.io, p, .{}));

    s.watches[0].count = 0;
    s.count = 1;
    save(sys, dir, s);
    forget_workspace(sys, dir, "ws_a");
    try testing.expectError(error.FileNotFound, cwd.statFile(sys.io, p, .{}));
}
