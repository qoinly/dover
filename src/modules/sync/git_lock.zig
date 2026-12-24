const std = @import("std");

// One git job writes to a workspace at a time: a sync, a branch switch or an add-on's job. Each
// takes this before it starts and gives it back when its worker is done.

var held_flag: std.atomic.Value(bool) = .init(false);

pub fn try_lock() bool {
    return held_flag.cmpxchgStrong(false, true, .acq_rel, .acquire) == null;
}

pub fn unlock() void {
    std.debug.assert(held_flag.load(.acquire));
    held_flag.store(false, .release);
}

pub fn held() bool {
    return held_flag.load(.acquire);
}

test "the lock is taken once until it is given back" {
    try std.testing.expect(!held());
    try std.testing.expect(try_lock());
    try std.testing.expect(held());
    try std.testing.expect(!try_lock());
    unlock();
    try std.testing.expect(!held());
    try std.testing.expect(try_lock());
    unlock();
}
