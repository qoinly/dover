const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const paths = @import("../platform/paths.zig");
const reader = @import("toml/reader.zig");
const bad_file = @import("bad_file.zig");
const Writer = @import("toml/writer.zig").Writer;

// Pinned-request persistence: <state>/pins.toml holds a flat list of [[pin]] sections, each a
// (workspace id, request id) pair. Pins float to the top of the command palette. Kept in a
// fixed array (pins are few) so there is no allocation to manage. Best-effort: a missing or
// corrupt file means "no pins".

const FILE = "pins.toml";
const MAX = 128;
const READ_LIMIT = std.Io.Limit.limited(1 << 20);

fn Str(comptime N: usize) type {
    return struct {
        b: [N]u8 = undefined,
        n: usize = 0,
        const Self = @This();
        pub fn set(self: *Self, s: []const u8) void {
            const k = @min(s.len, N);
            @memcpy(self.b[0..k], s[0..k]);
            self.n = k;
        }
        pub fn slice(self: *const Self) []const u8 {
            return self.b[0..self.n];
        }
    };
}

const Pin = struct { ws: Str(64) = .{}, id: Str(64) = .{} };

pub const Pins = struct {
    entries: [MAX]Pin = undefined,
    len: usize = 0,

    fn find(self: *const Pins, ws: []const u8, id: []const u8) ?usize {
        for (self.entries[0..self.len], 0..) |*p, i| {
            if (std.mem.eql(u8, p.ws.slice(), ws) and std.mem.eql(u8, p.id.slice(), id)) return i;
        }
        return null;
    }

    pub fn is_pinned(self: *const Pins, ws: []const u8, id: []const u8) bool {
        return self.find(ws, id) != null;
    }

    // Add or remove the pin; returns whether it is pinned afterwards. No-op when full.
    pub fn toggle(self: *Pins, ws: []const u8, id: []const u8) bool {
        if (self.find(ws, id)) |i| {
            self.entries[i] = self.entries[self.len - 1]; // swap-remove
            self.len -= 1;
            return false;
        }
        if (self.len >= MAX) return false;
        self.entries[self.len].ws.set(ws);
        self.entries[self.len].id.set(id);
        self.len += 1;
        return true;
    }
};

pub fn load(sys: Sys) Pins {
    return load_impl(sys) catch Pins{};
}

fn load_impl(sys: Sys) !Pins {
    const path = try paths.file(sys, .state, FILE);
    defer sys.gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, READ_LIMIT) catch return Pins{};
    defer sys.gpa.free(bytes);
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const doc = reader.parse(arena.allocator(), bytes) catch |e| {
        if (e != error.OutOfMemory) bad_file.keep(sys, path, "Pins", e);
        return e;
    };
    return decode(doc);
}

fn decode(doc: anytype) Pins {
    var pins = Pins{};
    for (doc.sections) |sec| {
        if (!std.mem.eql(u8, sec.path, "pin")) continue;
        const ws = sec.table.get_string("ws") orelse continue;
        const id = sec.table.get_string("id") orelse continue;
        if (pins.len >= MAX) break;
        pins.entries[pins.len].ws.set(ws);
        pins.entries[pins.len].id.set(id);
        pins.len += 1;
    }
    return pins;
}

pub fn save(sys: Sys, pins: *const Pins) void {
    save_impl(sys, pins) catch {};
}

fn save_impl(sys: Sys, pins: *const Pins) !void {
    const path = try paths.file(sys, .state, FILE);
    defer sys.gpa.free(path);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sys.gpa);
    var w = Writer{ .buf = &buf, .gpa = sys.gpa };
    for (pins.entries[0..pins.len]) |p| {
        try w.array("pin");
        try w.string("ws", p.ws.slice());
        try w.string("id", p.id.slice());
    }
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = buf.items });
}

test "toggle is idempotent per pin and the section list round-trips" {
    var pins = Pins{};
    try std.testing.expect(pins.toggle("ws-1", "req-a")); // now pinned
    try std.testing.expect(pins.toggle("ws-2", "req-b"));
    try std.testing.expect(pins.is_pinned("ws-1", "req-a"));
    try std.testing.expect(!pins.is_pinned("ws-1", "req-b")); // wrong workspace, not pinned
    try std.testing.expect(!pins.toggle("ws-1", "req-a")); // toggling again unpins
    try std.testing.expect(!pins.is_pinned("ws-1", "req-a"));
    try std.testing.expectEqual(@as(usize, 1), pins.len);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };
    for (pins.entries[0..pins.len]) |p| {
        try w.array("pin");
        try w.string("ws", p.ws.slice());
        try w.string("id", p.id.slice());
    }
    const back = decode(try reader.parse(a, buf.items));
    try std.testing.expectEqual(@as(usize, 1), back.len);
    try std.testing.expect(back.is_pinned("ws-2", "req-b"));
}
