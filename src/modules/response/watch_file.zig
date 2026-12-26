const std = @import("std");
const builtin = @import("builtin");
const Sys = @import("../../platform/sys.zig").Sys;
const reader = @import("../../store/toml/reader.zig");
const Writer = @import("../../store/toml/writer.zig").Writer;
const sealed = @import("../../store/sealed.zig");
const ws_mod = @import("watch_set.zig");
const Set = ws_mod.Set;
const Entry = ws_mod.Entry;

// Watched values on disk: <data>/watch/<workspace>/<request>.wv, one small file per request,
// named by hashes of the ids. Only on this device: never in a workspace's files (Git and Cloud
// Sync carry those) and never in the variables store. Each file is sealed like a kept response
// (store/sealed.zig), with a key of its own, under a header that names the workspace and
// request, so a renamed or swapped file never opens as another's.

pub const DIR = "watch";
const EXT = ".wv";
const READ_LIMIT: usize = 1 << 20;
const FRAME: sealed.Frame = .{ .magic = "DVWT", .version = 1 };
pub const INFO = "dover-watch-v1";
pub const Key = sealed.Key;

comptime {
    // The largest file a full set writes stays well under what is read back.
    const entry_line = 120;
    std.debug.assert(ws_mod.MAX_WATCHES * ws_mod.MAX_ENTRIES * entry_line < READ_LIMIT);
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

// `set` becomes what is kept for (ws, rid). Without the key, or with a file this key doesn't
// open (the workspace's key may not be here yet), it starts empty and is not to be written
// over the file (`persist` false). A file that is no frame of this format can never open and
// goes. A file that can't be read is worth less than a crash or a stuck screen.
pub fn load(
    sys: Sys,
    base: []const u8,
    key: ?Key,
    ws: []const u8,
    rid: []const u8,
    set: *Set,
) void {
    set.reset(ws, rid);
    if (base.len == 0 or ws.len == 0 or rid.len == 0) return;
    const k = key orelse return;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = file_path(&pb, base, ws, rid) catch return;
    const cwd = std.Io.Dir.cwd();
    const framed = cwd.readFileAlloc(sys.io, p, sys.gpa, .limited(READ_LIMIT)) catch |e| {
        if (e == error.FileNotFound) set.persist = true;
        return;
    };
    defer sys.gpa.free(framed);
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = sealed.open(a, k, FRAME, ws, rid, framed) catch |e| {
        if (e == error.BadFormat) {
            cwd.deleteFile(sys.io, p) catch {};
            set.persist = true;
        }
        return;
    };
    set.persist = true;
    const doc = reader.parse(a, plain) catch return;
    decode(doc, set);
    std.debug.assert(set.is(ws, rid));
}

// The [[watch]] sections a file may name; past these, the rest are ignored.
const FILE_WATCHES = 64;

pub fn decode(doc: anytype, set: *Set) void {
    std.debug.assert(set.loaded);
    std.debug.assert(set.count == 0);
    // An entry names its watch by the watch's place among the file's [[watch]] sections. A
    // section that isn't taken (a repeat, an over-long path, one past the cap) takes its
    // entries with it, so none land on another watch; an entry may come before its watch.
    var map: [FILE_WATCHES]?u8 = @splat(null);
    var k: usize = 0;
    for (doc.sections) |sec| {
        const t = sec.table;
        if (std.mem.eql(u8, sec.path, "request")) {
            set.off = t.get_bool("off") orelse false;
            set.hidden = t.get_bool("hidden") orelse false;
            set.cards = t.get_bool("cards") orelse false;
            continue;
        }
        if (!std.mem.eql(u8, sec.path, "watch")) continue;
        if (k == FILE_WATCHES) break;
        defer k += 1;
        if (set.add(t.get_string("path") orelse continue) != .added) continue;
        map[k] = set.count - 1;
        const w = &set.watches[set.count - 1];
        if (ws_mod.unit_text(t.get_string("unit") orelse "")) |u| w.unit.set(u);
        const up = t.get_string("unit_path") orelse "";
        if (up.len <= ws_mod.PATH_MAX and !std.mem.eql(u8, up, w.path.slice())) w.unit_path.set(up);
        w.trimmed = t.get_bool("trimmed") orelse false;
    }
    // A watch holds at most MAX_ENTRIES; a file with more keeps the newest only, skipped over
    // here rather than shifted out one by one.
    var total: [ws_mod.MAX_WATCHES]u32 = @splat(0);
    for (doc.sections) |sec| if (entry_watch(sec, &map)) |wi| {
        total[wi] += 1;
    };
    var seen: [ws_mod.MAX_WATCHES]u32 = @splat(0);
    for (doc.sections) |sec| {
        const wi = entry_watch(sec, &map) orelse continue;
        seen[wi] += 1;
        if (total[wi] - seen[wi] >= ws_mod.MAX_ENTRIES) { // older than the newest kept
            set.watches[wi].trimmed = true;
            continue;
        }
        decode_entry(sec.table, &set.watches[wi]);
    }
}

// The set's watch an [[entry]] section belongs to, or null.
fn entry_watch(sec: anytype, map: *const [FILE_WATCHES]?u8) ?usize {
    if (!std.mem.eql(u8, sec.path, "entry")) return null;
    const i = sec.table.get_int("w") orelse return null;
    if (i < 0 or i >= FILE_WATCHES) return null;
    const wi = map[@intCast(i)] orelse return null;
    std.debug.assert(wi < ws_mod.MAX_WATCHES);
    return wi;
}

fn decode_entry(t: anytype, w: *ws_mod.Watch) void {
    std.debug.assert(w.count <= ws_mod.MAX_ENTRIES);
    var e = Entry.of(t.get_int("at") orelse return, t.get_string("v") orelse return);
    if (t.get_int("hash")) |h| e.hash = @bitCast(h);
    e.number = t.get_bool("n") orelse false;
    if (t.get_int("st")) |st| {
        const last = @backingInt(ws_mod.State.no_response);
        if (st > 0 and st <= last) e = Entry.none(e.at_ms, @fromBackingInt(@intCast(st)));
    }
    if (w.count == ws_mod.MAX_ENTRIES) return; // a well-formed file never gets here
    w.record(e);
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
        if (watch.unit_path.n > 0) try w.string("unit_path", watch.unit_path.slice());
        if (watch.trimmed) try w.boolean("trimmed", true);
    }
    for (set.active(), 0..) |*watch, i| for (watch.history()) |*e| {
        try w.array("entry");
        try w.int("w", @intCast(i));
        try w.int("at", e.at_ms);
        try w.int("hash", @bitCast(e.hash));
        if (e.number) try w.boolean("n", true);
        if (e.state != .value) try w.int("st", @backingInt(e.state));
        try w.string("v", e.value());
    };
}

// Best effort: a failure keeps the previous file. A set with nothing in it and no switch set
// takes its file away instead. Nothing is written without the key, or over a file the set
// couldn't open.
pub fn save(sys: Sys, base: []const u8, key: ?Key, set: *const Set) void {
    if (base.len == 0 or set.ws.n == 0 or set.rid.n == 0) return;
    if (!set.persist) return;
    const k = key orelse return;
    save_impl(sys, base, k, set) catch |e| {
        std.log.warn("watch: couldn't keep watched values: {s}", .{@errorName(e)});
    };
}

const owner_file: std.Io.File.Permissions =
    if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
const owner_dir: std.Io.File.Permissions =
    if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);

fn save_impl(sys: Sys, base: []const u8, key: Key, set: *const Set) !void {
    std.debug.assert(set.persist);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try file_path(&pb, base, set.ws.slice(), set.rid.slice());
    const cwd = std.Io.Dir.cwd();
    if (set.count == 0 and !set.off) {
        cwd.deleteFile(sys.io, p) catch {};
        return;
    }
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };
    try encode(&w, set);
    const ws = set.ws.slice();
    const framed = try sealed.seal(a, sys.io, key, FRAME, ws, set.rid.slice(), buf.items);
    var db: [std.fs.max_path_bytes]u8 = undefined;
    _ = try cwd.createDirPathStatus(sys.io, try ws_dir(&db, base, set.ws.slice()), owner_dir);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tb, "{s}.tmp", .{p});
    try cwd.writeFile(sys.io, .{
        .sub_path = tmp,
        .data = framed,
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

const K1: Key = @splat(1);
const K2: Key = @splat(2);

test "watched values come back after a restart, sealed, exact, with the request's switches" {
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
    s.persist = true;
    s.cards = true;
    try testing.expectEqual(ws_mod.Added.added, s.add("data.accountInfos[0].amount.value"));
    s.watches[0].unit.set("IDR");
    s.watches[0].unit_path.set("data.accountInfos[0].amount.currency");
    s.watches[0].record(Entry.of(1000, "139968742901.00"));
    s.watches[0].record(Entry.of(121_000, "139968742401.00"));
    try testing.expectEqual(ws_mod.Added.added, s.add("status"));
    var num = Entry.of(1000, "12.50");
    num.number = true;
    s.watches[1].record(num);
    s.watches[1].record(Entry.of(2000, "say \"hi\"\nthere"));
    save(sys, dir, K1, s);

    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try file_path(&pb, dir, "ws_a", "req-1");
    const raw = try cwd.readFileAlloc(sys.io, p, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "139968742") == null); // nothing in the clear

    const back = &sets[1];
    load(sys, dir, K1, "ws_a", "req-1", back);
    try testing.expect(back.persist);
    try testing.expect(back.cards);
    try testing.expectEqual(@as(u8, 2), back.count);
    const amount = &back.watches[0];
    try testing.expectEqualStrings("data.accountInfos[0].amount.value", amount.path.slice());
    try testing.expectEqualStrings("IDR", amount.unit.slice());
    try testing.expectEqualStrings("data.accountInfos[0].amount.currency", amount.unit_path.slice());
    try testing.expectEqualStrings("139968742401.00", amount.entries[1].value());
    try testing.expectEqual(@as(i64, 121_000), amount.entries[1].at_ms);
    try testing.expectEqual(s.watches[0].entries[1].hash, amount.entries[1].hash);
    try testing.expect(back.watches[1].entries[0].number);
    try testing.expect(!back.watches[1].entries[1].number);
    try testing.expectEqualStrings("say \"hi\" there", back.watches[1].entries[1].value());

    // The wrong key opens nothing and the file is not written over; no key, the same.
    load(sys, dir, K2, "ws_a", "req-1", back);
    try testing.expectEqual(@as(u8, 0), back.count);
    try testing.expect(!back.persist);
    save(sys, dir, K2, back);
    load(sys, dir, null, "ws_a", "req-1", back);
    try testing.expect(!back.persist);
    load(sys, dir, K1, "ws_a", "req-1", back);
    try testing.expectEqual(@as(u8, 2), back.count); // still there

    // Another request, or another workspace, keeps nothing of this one's.
    load(sys, dir, K1, "ws_b", "req-1", back);
    try testing.expectEqual(@as(u8, 0), back.count);
    try testing.expect(back.persist); // no file yet
    load(sys, dir, K1, "ws_a", "req-2", back);
    try testing.expectEqual(@as(u8, 0), back.count);

    // Watching nothing, with watching on, leaves no file behind.
    s.count = 0;
    save(sys, dir, K1, s);
    try testing.expectError(error.FileNotFound, cwd.statFile(sys.io, p, .{}));

    s.watches[0].count = 0;
    s.count = 1;
    save(sys, dir, K1, s);
    forget_workspace(sys, dir, "ws_a");
    try testing.expectError(error.FileNotFound, cwd.statFile(sys.io, p, .{}));
}

test "a file moved under another request's name doesn't open as that request's" {
    const sys = test_sys();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-watch-b", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, dir) catch {};
    defer cwd.deleteTree(sys.io, dir) catch {};
    const sets = try testing.allocator.alloc(Set, 1);
    defer testing.allocator.free(sets);
    const s = &sets[0];
    s.reset("ws", "req-1");
    s.persist = true;
    _ = s.add("a");
    s.watches[0].record(Entry.of(1, "1"));
    save(sys, dir, K1, s);
    var pa: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const from = try file_path(&pa, dir, "ws", "req-1");
    const to = try file_path(&pb, dir, "ws", "req-2");
    try cwd.rename(from, cwd, to, sys.io);
    load(sys, dir, K1, "ws", "req-2", s);
    try testing.expectEqual(@as(u8, 0), s.count);
    try testing.expect(!s.persist);
}

test "entries follow their watch by its place in the file, whatever the order or repeats" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\[[entry]]
        \\w = 2
        \\at = 1
        \\v = "c"
        \\
        \\[[watch]]
        \\path = "a"
        \\
        \\[[watch]]
        \\path = "a"
        \\
        \\[[watch]]
        \\path = "b"
        \\
        \\[[entry]]
        \\w = 1
        \\at = 2
        \\v = "dup"
        \\
        \\[[entry]]
        \\w = 0
        \\at = 3
        \\v = "a1"
        \\
        \\[[entry]]
        \\w = 9
        \\at = 4
        \\v = "nowhere"
    ;
    const sets = try testing.allocator.alloc(Set, 1);
    defer testing.allocator.free(sets);
    sets[0].reset("ws", "r");
    decode(try reader.parse(a, text), &sets[0]);
    const s = &sets[0];
    try testing.expectEqual(@as(u8, 2), s.count);
    try testing.expectEqual(@as(u16, 1), s.watches[0].count);
    try testing.expectEqualStrings("a1", s.watches[0].entries[0].value());
    try testing.expectEqualStrings("b", s.watches[1].path.slice());
    try testing.expectEqual(@as(u16, 1), s.watches[1].count);
    try testing.expectEqualStrings("c", s.watches[1].entries[0].value());
}

test "a file with far too many entries keeps the newest 200 per watch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, "[[watch]]\npath = \"n\"\n");
    const n = 5000;
    for (0..n) |i| try buf.print(a, "\n[[entry]]\nw = 0\nat = {d}\nv = \"{d}\"\n", .{ i, i });
    const sets = try testing.allocator.alloc(Set, 1);
    defer testing.allocator.free(sets);
    sets[0].reset("ws", "r");
    decode(try reader.parse(a, buf.items), &sets[0]);
    const w = &sets[0].watches[0];
    try testing.expectEqual(@as(u16, ws_mod.MAX_ENTRIES), w.count);
    try testing.expectEqualStrings("4800", w.entries[0].value());
    try testing.expectEqualStrings("4999", w.entries[ws_mod.MAX_ENTRIES - 1].value());
}

test "a picked unit path comes back from the file, and a file from before it still reads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sets = try testing.allocator.alloc(Set, 2);
    defer testing.allocator.free(sets);
    const s = &sets[0];
    s.reset("ws", "r");
    _ = s.add("data.temp");
    s.watches[0].unit.set("°C");
    s.watches[0].unit_path.set("data.meta[0].scale");
    s.watches[0].record(Entry.of(1, "21.5"));
    _ = s.add("data.n");
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };
    try encode(&w, s);
    const back = &sets[1];
    back.reset("ws", "r");
    decode(try reader.parse(a, buf.items), back);
    try testing.expectEqual(@as(u8, 2), back.count);
    try testing.expectEqualStrings("°C", back.watches[0].unit.slice());
    try testing.expectEqualStrings("data.meta[0].scale", back.watches[0].unit_path.slice());
    try testing.expectEqualStrings("21.5", back.watches[0].entries[0].value());
    try testing.expectEqual(@as(u8, 0), back.watches[1].unit_path.n);

    const old =
        \\[request]
        \\cards = true
        \\
        \\[[watch]]
        \\path = "amount.value"
        \\unit = "IDR"
        \\
        \\[[entry]]
        \\w = 0
        \\at = 5
        \\v = "10.00"
    ;
    back.reset("ws", "r");
    decode(try reader.parse(a, old), back);
    try testing.expect(back.cards);
    try testing.expectEqual(@as(u8, 1), back.count);
    try testing.expectEqualStrings("IDR", back.watches[0].unit.slice());
    try testing.expectEqual(@as(u8, 0), back.watches[0].unit_path.n);
    try testing.expectEqualStrings("10.00", back.watches[0].entries[0].value());
}
