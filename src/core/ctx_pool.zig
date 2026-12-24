const std = @import("std");

// Click and drag contexts for rows: zigui keeps a ctx pointer from press to release (and a
// focused field's across frames), so it must outlive the frame. A pool hands out stable
// slots, rebuilt every frame from the first: blocks are added as a list grows and never move
// or go, so a pointer from an earlier frame still lands on a slot of the same type. A slot
// from the frame arena could be freed under a drag once zigui trims the arena.
pub fn CtxPool(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const BLOCK = 256;

        first: [BLOCK]T = undefined,
        more: std.ArrayListUnmanaged(*[BLOCK]T) = .empty,
        n: usize = 0,

        pub fn reset(self: *Self) void {
            self.n = 0;
        }

        // The next slot this frame, or null when a new block can't be had (the row then
        // goes without its handler rather than sharing another row's slot).
        pub fn next(self: *Self, gpa: std.mem.Allocator) ?*T {
            const block = self.n / BLOCK;
            const at = self.n % BLOCK;
            if (block > self.more.items.len) {
                std.debug.assert(block == self.more.items.len + 1); // blocks fill in order
                const b = gpa.create([BLOCK]T) catch return null;
                self.more.append(gpa, b) catch {
                    gpa.destroy(b);
                    return null;
                };
            }
            const slot = if (block == 0) &self.first[at] else &self.more.items[block - 1][at];
            self.n += 1;
            std.debug.assert(self.n <= BLOCK * (self.more.items.len + 1));
            return slot;
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            for (self.more.items) |b| gpa.destroy(b);
            self.more.deinit(gpa);
        }
    };
}

test "a pool's slots stay put across frames and past a block" {
    const gpa = std.testing.allocator;
    var pool: CtxPool(u32) = .{};
    defer pool.deinit(gpa);
    var seen: [600]*u32 = undefined;
    for (&seen, 0..) |*p, i| {
        p.* = pool.next(gpa).?;
        p.*.* = @intCast(i);
    }
    try std.testing.expectEqual(@as(usize, 2), pool.more.items.len);
    // The next frame hands out the same slots, in the same order, and adds no block.
    pool.reset();
    for (seen) |p| try std.testing.expectEqual(p, pool.next(gpa).?);
    try std.testing.expectEqual(@as(usize, 2), pool.more.items.len);
    // Every slot is its own: no two rows share one.
    for (seen, 0..) |p, i| try std.testing.expectEqual(@as(u32, @intCast(i)), p.*);
}

test "a pool that can't grow says so instead of handing out a used slot" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var pool: CtxPool(u8) = .{};
    defer pool.deinit(failing.allocator());
    for (0..256) |_| try std.testing.expect(pool.next(failing.allocator()) != null);
    try std.testing.expect(pool.next(failing.allocator()) == null);
    try std.testing.expectEqual(@as(usize, 0), pool.more.items.len);
}
