const std = @import("std");
const tabs = @import("tabs.zig");
const model = @import("../../model/root.zig");

// The last responses of a workspace switched away from, kept for this run so switching back
// shows them again. Keyed by workspace and request; the oldest goes when it is full.

pub const MAX = 16;
pub const BYTES_CAP: usize = 32 << 20; // what they may hold together, oldest out first
const ID = 64;

const Slot = struct {
    ws: [ID]u8 = undefined,
    ws_len: usize = 0,
    rid: [ID]u8 = undefined,
    rid_len: usize = 0,
    response: *model.ResponseRecord,
    arena: *std.heap.ArenaAllocator,
    example: ?model.Tab.ViewingExample,
    bytes: usize,

    fn is(self: *const Slot, ws: []const u8, rid: []const u8) bool {
        return std.mem.eql(u8, self.ws[0..self.ws_len], ws) and std.mem.eql(u8, self.rid[0..self.rid_len], rid);
    }
};

var slots: [MAX]Slot = undefined;
var len: usize = 0;
var held: usize = 0; // the slots' bytes, summed

// Move a request tab's response here; a live stream has nothing to keep and stops.
pub fn park(gpa: std.mem.Allocator, ws: []const u8, t: *tabs.OpenTab) void {
    std.debug.assert(len <= MAX);
    const rid = t.request_id();
    const fits = ws.len <= ID and rid.len <= ID and t.kind == .request;
    const rec = t.response orelse return t.free_response(gpa);
    const ar = t.response_arena orelse return t.free_response(gpa);
    if (!fits) return t.free_response(gpa);
    drop(gpa, ws, rid); // a stale one for the same request
    const bytes = ar.queryCapacity();
    if (bytes > BYTES_CAP) return t.free_response(gpa);
    while (len == MAX or held + bytes > BYTES_CAP) free_at(gpa, 0);
    var s: Slot = .{ .response = rec, .arena = ar, .example = t.viewing_example, .bytes = bytes };
    @memcpy(s.ws[0..ws.len], ws);
    s.ws_len = ws.len;
    @memcpy(s.rid[0..rid.len], rid);
    s.rid_len = rid.len;
    slots[len] = s;
    len += 1;
    held += bytes;
    t.response = null;
    t.response_arena = null;
    t.free_response(gpa); // what is left: a stream, the example marker
    std.debug.assert(len <= MAX);
}

// Hand a reopened tab the response it had in `ws`, if one was kept.
pub fn take(ws: []const u8, t: *tabs.OpenTab) void {
    std.debug.assert(len <= MAX);
    if (t.kind != .request or t.response != null or t.sse != null) return;
    for (slots[0..len], 0..) |*s, i| {
        if (!s.is(ws, t.request_id())) continue;
        t.response = s.response;
        t.response_arena = s.arena;
        t.viewing_example = s.example;
        held -= s.bytes;
        remove(i);
        return;
    }
}

fn drop(gpa: std.mem.Allocator, ws: []const u8, rid: []const u8) void {
    for (slots[0..len], 0..) |*s, i| if (s.is(ws, rid)) return free_at(gpa, i);
}

fn free_at(gpa: std.mem.Allocator, i: usize) void {
    std.debug.assert(i < len);
    std.debug.assert(held >= slots[i].bytes);
    held -= slots[i].bytes;
    slots[i].arena.deinit();
    gpa.destroy(slots[i].arena);
    remove(i);
}

fn remove(i: usize) void {
    std.debug.assert(i < len);
    std.mem.copyForwards(Slot, slots[i .. len - 1], slots[i + 1 .. len]);
    len -= 1;
}

pub fn free_all(gpa: std.mem.Allocator) void {
    while (len > 0) free_at(gpa, len - 1);
    std.debug.assert(held == 0);
}

// A workspace removed for good: what it left here goes too.
pub fn forget_workspace(gpa: std.mem.Allocator, ws: []const u8) void {
    var i: usize = 0;
    while (i < len) {
        if (std.mem.eql(u8, slots[i].ws[0..slots[i].ws_len], ws)) free_at(gpa, i) else i += 1;
    }
    std.debug.assert(len <= MAX);
}

const testing = std.testing;

fn sent(gpa: std.mem.Allocator, rid: []const u8, status: u16) !tabs.OpenTab {
    var t: tabs.OpenTab = .{ .kind = .request };
    t.set(rid);
    const ar = try gpa.create(std.heap.ArenaAllocator);
    ar.* = .init(gpa);
    const rec = try ar.allocator().create(model.ResponseRecord);
    rec.* = .{ .status_code = status, .status_text = "", .duration_ms = 0, .size_bytes = 0 };
    t.response = rec;
    t.response_arena = ar;
    return t;
}

test "a response comes back to its request in the workspace it was sent in, the oldest going when full" {
    const gpa = testing.allocator;
    defer free_all(gpa);
    var a = try sent(gpa, "r1", 200);
    park(gpa, "ws-a", &a);
    try testing.expect(a.response == null and a.response_arena == null);
    var other: tabs.OpenTab = .{ .kind = .request };
    other.set("r1");
    take("ws-b", &other); // the same request id in another workspace
    try testing.expect(other.response == null);
    take("ws-a", &other);
    try testing.expectEqual(@as(u16, 200), other.response.?.status_code);
    other.free_response(gpa);
    try testing.expectEqual(@as(usize, 0), len);

    for (0..MAX + 1) |i| {
        var buf: [8]u8 = undefined;
        var t = try sent(gpa, try std.fmt.bufPrint(&buf, "q{d}", .{i}), 201);
        park(gpa, "ws-a", &t);
    }
    try testing.expectEqual(@as(usize, MAX), len);
    var first: tabs.OpenTab = .{ .kind = .request };
    first.set("q0");
    take("ws-a", &first);
    try testing.expect(first.response == null); // the oldest went
}

test "parked responses keep under the byte cap, and a removed workspace's go" {
    const gpa = testing.allocator;
    defer free_all(gpa);
    var big = try sent(gpa, "b1", 200);
    _ = try big.response_arena.?.allocator().alloc(u8, BYTES_CAP / 2 + 1);
    park(gpa, "ws-a", &big);
    var big2 = try sent(gpa, "b2", 200);
    _ = try big2.response_arena.?.allocator().alloc(u8, BYTES_CAP / 2 + 1);
    park(gpa, "ws-b", &big2);
    try testing.expectEqual(@as(usize, 1), len); // the first went to make room
    try testing.expect(held <= BYTES_CAP);
    var small = try sent(gpa, "s", 200);
    park(gpa, "ws-a", &small);
    forget_workspace(gpa, "ws-b");
    try testing.expectEqual(@as(usize, 1), len);
    try testing.expectEqualStrings("s", slots[0].rid[0..slots[0].rid_len]);
}
