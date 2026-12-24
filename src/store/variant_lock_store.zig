const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const paths = @import("../platform/paths.zig");
const reader = @import("toml/reader.zig");
const bad_file = @import("bad_file.zig");
const ast = @import("toml/ast.zig");
const Writer = @import("toml/writer.zig").Writer;

// Remembered send-time variant picks in <state>/variant_locks.toml, local and plaintext. Each
// [[lock]] row pins one scope (a collection or one of its folders) to a variant ("" = the scope
// defaults). Best-effort: a missing or corrupt file means no locks.

const FILE = "variant_locks.toml";
const MAX = 512;
const READ_LIMIT = std.Io.Limit.limited(1 << 20);

pub const Pick = struct { scope: []const u8, variant: []const u8 };
const Row = struct { ws: []const u8, coll: []const u8, scope: []const u8, variant: []const u8 };

// The active workspace's rows, arena-backed. Reloaded on workspace switch; a mutation
// rewrites the whole file (preserving every other workspace's rows) and updates memory.
pub const Locks = struct {
    sys: Sys,
    arena: std.heap.ArenaAllocator,
    ws: []const u8 = "",
    rows: std.ArrayListUnmanaged(Row) = .empty,

    pub fn init(sys: Sys) Locks {
        return .{ .sys = sys, .arena = std.heap.ArenaAllocator.init(sys.gpa) };
    }

    pub fn deinit(self: *Locks) void {
        self.arena.deinit();
    }

    pub fn load(self: *Locks, ws: []const u8) void {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        self.rows = .empty;
        self.ws = a.dupe(u8, ws) catch "";
        for (read_all(self.sys, a)) |r| {
            if (std.mem.eql(u8, r.ws, ws)) self.rows.append(a, r) catch {};
        }
    }

    // The remembered variant for one scope under a collection, or null (ask again).
    pub fn get(self: *const Locks, coll: []const u8, scope: []const u8) ?[]const u8 {
        for (self.rows.items) |r| {
            if (std.mem.eql(u8, r.coll, coll) and std.mem.eql(u8, r.scope, scope)) return r.variant;
        }
        return null;
    }

    // Any remembered non-defaults pick under this collection (drives the badge).
    pub fn any(self: *const Locks, coll: []const u8) bool {
        for (self.rows.items) |r| {
            if (std.mem.eql(u8, r.coll, coll) and r.variant.len > 0) return true;
        }
        return false;
    }

    pub fn set(self: *Locks, coll: []const u8, picks: []const Pick) void {
        const a = self.arena.allocator();
        self.drop(coll);
        for (picks) |p| self.rows.append(a, .{
            .ws = self.ws,
            .coll = a.dupe(u8, coll) catch continue,
            .scope = a.dupe(u8, p.scope) catch continue,
            .variant = a.dupe(u8, p.variant) catch continue,
        }) catch {};
        self.persist();
    }

    // Forget a collection's picks and persist (next Send asks again).
    pub fn clear(self: *Locks, coll: []const u8) void {
        self.drop(coll);
        self.persist();
    }

    // Forget every row of a workspace that is gone from this device. Not the loaded one,
    // which still has a live store behind it.
    pub fn drop_workspace(sys: Sys, ws: []const u8) void {
        drop_ws_impl(sys, ws) catch {};
    }

    fn drop_ws_impl(sys: Sys, ws: []const u8) !void {
        const path = try paths.file(sys, .state, FILE);
        defer sys.gpa.free(path);
        var scratch = std.heap.ArenaAllocator.init(sys.gpa);
        defer scratch.deinit();
        const rows = read_all(sys, scratch.allocator());
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(sys.gpa);
        var w = Writer{ .buf = &buf, .gpa = sys.gpa };
        var dropped = false;
        for (rows) |r| {
            if (std.mem.eql(u8, r.ws, ws)) dropped = true else try write_row(&w, r);
        }
        if (dropped) try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = buf.items });
    }

    fn drop(self: *Locks, coll: []const u8) void {
        var i: usize = 0;
        while (i < self.rows.items.len) {
            if (std.mem.eql(u8, self.rows.items[i].coll, coll)) _ = self.rows.orderedRemove(i) else i += 1;
        }
    }

    fn persist(self: *Locks) void {
        persist_impl(self) catch {};
    }

    fn persist_impl(self: *Locks) !void {
        const path = try paths.file(self.sys, .state, FILE);
        defer self.sys.gpa.free(path);
        var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
        defer scratch.deinit();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.sys.gpa);
        var w = Writer{ .buf = &buf, .gpa = self.sys.gpa };
        for (read_all(self.sys, scratch.allocator())) |r| {
            if (!std.mem.eql(u8, r.ws, self.ws)) try write_row(&w, r);
        }
        for (self.rows.items) |r| try write_row(&w, r);
        try std.Io.Dir.cwd().writeFile(self.sys.io, .{ .sub_path = path, .data = buf.items });
    }
};

fn write_row(w: *Writer, r: Row) !void {
    try w.array("lock");
    try w.string("ws", r.ws);
    try w.string("coll", r.coll);
    try w.string("scope", r.scope);
    try w.string("variant", r.variant);
}

fn read_all(sys: Sys, a: std.mem.Allocator) []const Row {
    return read_impl(sys, a) catch &.{};
}

fn read_impl(sys: Sys, a: std.mem.Allocator) ![]const Row {
    const path = try paths.file(sys, .state, FILE);
    defer sys.gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, READ_LIMIT) catch return &.{};
    defer sys.gpa.free(bytes);
    return parse_rows(a, bytes) catch |e| {
        if (e != error.OutOfMemory) bad_file.keep(sys, path, "Remembered variants", e);
        return e;
    };
}

fn parse_rows(a: std.mem.Allocator, bytes: []const u8) ![]const Row {
    const doc = try reader.parse(a, bytes);
    var out: std.ArrayListUnmanaged(Row) = .empty;
    for (doc.sections) |sec| {
        if (!std.mem.eql(u8, sec.path, "lock")) continue;
        if (out.items.len >= MAX) break;
        try out.append(a, .{
            .ws = sec.table.get_string("ws") orelse continue,
            .coll = sec.table.get_string("coll") orelse continue,
            .scope = sec.table.get_string("scope") orelse continue,
            .variant = sec.table.get_string("variant") orelse "",
        });
    }
    return out.toOwnedSlice(a);
}

test "variant locks: in-memory set/get/replace/clear + any" {
    const gpa = std.testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };

    var locks = Locks.init(sys);
    defer locks.deinit();
    locks.ws = "ws-1"; // empty env: no disk

    try std.testing.expect(locks.get("col-a", "col-a") == null);
    try std.testing.expect(!locks.any("col-a"));

    locks.set("col-a", &.{
        .{ .scope = "col-a", .variant = "vnt_prod" },
        .{ .scope = "fold-1", .variant = "" }, // remembered as defaults
    });
    try std.testing.expectEqualStrings("vnt_prod", locks.get("col-a", "col-a").?);
    try std.testing.expectEqualStrings("", locks.get("col-a", "fold-1").?);
    try std.testing.expect(locks.any("col-a")); // the collection pick is non-empty

    // A defaults-only lock does not light the badge.
    locks.set("col-c", &.{.{ .scope = "col-c", .variant = "" }});
    try std.testing.expect(!locks.any("col-c"));

    // Replacing a collection's picks drops the old ones.
    locks.set("col-a", &.{.{ .scope = "col-a", .variant = "vnt_stage" }});
    try std.testing.expectEqualStrings("vnt_stage", locks.get("col-a", "col-a").?);
    try std.testing.expect(locks.get("col-a", "fold-1") == null);

    // Clear only touches the named collection.
    locks.set("col-b", &.{.{ .scope = "col-b", .variant = "vnt_x" }});
    locks.clear("col-a");
    try std.testing.expect(locks.get("col-a", "col-a") == null);
    try std.testing.expectEqualStrings("vnt_x", locks.get("col-b", "col-b").?);
}

test "variant locks: TOML row round trip (including a defaults-empty pick)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rows = [_]Row{
        .{ .ws = "ws-1", .coll = "col-a", .scope = "col-a", .variant = "vnt_prod" },
        .{ .ws = "ws-1", .coll = "col-a", .scope = "fold-1", .variant = "" },
        .{ .ws = "ws-2", .coll = "col-b", .scope = "col-b", .variant = "vnt_x" },
    };
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };
    for (rows) |r| try write_row(&w, r);

    const back = try parse_rows(a, buf.items);
    try std.testing.expectEqual(@as(usize, 3), back.len);
    try std.testing.expectEqualStrings("ws-1", back[0].ws);
    try std.testing.expectEqualStrings("col-a", back[0].coll);
    try std.testing.expectEqualStrings("vnt_prod", back[0].variant);
    try std.testing.expectEqualStrings("", back[1].variant); // empty pick survives
    try std.testing.expectEqualStrings("ws-2", back[2].ws);
    try std.testing.expectEqualStrings("vnt_x", back[2].variant);
}
