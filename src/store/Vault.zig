// An arena whose memory is zeroed before it goes back to the backing allocator: the variable
// store's decrypted values, secrets among them, must not linger in freed memory. Heap-boxed
// so the arena's child allocator can point at it while the store that owns it moves by value.
const std = @import("std");
const Allocator = std.mem.Allocator;

backing: Allocator,
arena: std.heap.ArenaAllocator,

const Vault = @This();

pub fn create(backing: Allocator) !*Vault {
    const v = try backing.create(Vault);
    v.* = .{ .backing = backing, .arena = undefined };
    v.arena = .init(v.wiping());
    std.debug.assert(v.arena.child_allocator.ptr == @as(*anyopaque, v));
    return v;
}

pub fn destroy(v: *Vault) void {
    const backing = v.backing;
    v.arena.deinit(); // every chunk passes through free below, zeroed
    backing.destroy(v);
}

pub fn allocator(v: *Vault) Allocator {
    return v.arena.allocator();
}

fn wiping(v: *Vault) Allocator {
    return .{ .ptr = v, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
    const v: *Vault = @ptrCast(@alignCast(ctx));
    std.debug.assert(len > 0);
    return v.backing.rawAlloc(len, al, ra);
}

// A shrink gives the tail back whether or not it moves, so the tail is zeroed first.
fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) bool {
    const v: *Vault = @ptrCast(@alignCast(ctx));
    std.debug.assert(new_len > 0);
    if (new_len < mem.len) std.crypto.secureZero(u8, mem[new_len..]);
    return v.backing.rawResize(mem, al, new_len, ra);
}

// A move would free the old copy unzeroed inside the backing allocator. Refusing it makes
// the caller allocate, copy and free through here.
fn remap(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
    if (resize(ctx, mem, al, new_len, ra)) return mem.ptr;
    return null;
}

fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
    const v: *Vault = @ptrCast(@alignCast(ctx));
    std.debug.assert(mem.len > 0);
    std.crypto.secureZero(u8, mem);
    v.backing.rawFree(mem, al, ra);
}

test "a vault zeroes its memory before freeing it" {
    // A backing allocator that records whether every byte it is handed back is zero.
    const Probe = struct {
        inner: Allocator,
        dirty: bool = false,
        fn a(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            return p.inner.rawAlloc(len, al, ra);
        }
        fn r(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            return p.inner.rawResize(m, al, n, ra);
        }
        fn f(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            // The vault's own box is freed as-is; only the arena's chunks carry secrets.
            if (m.len != @sizeOf(Vault)) {
                for (m) |b| if (b != 0) {
                    p.dirty = true;
                };
            }
            p.inner.rawFree(m, al, ra);
        }
    };
    var probe: Probe = .{ .inner = std.testing.allocator };
    const backing: Allocator = .{ .ptr = &probe, .vtable = &.{
        .alloc = Probe.a,
        .resize = Probe.r,
        .remap = Allocator.noRemap,
        .free = Probe.f,
    } };
    const v = try create(backing);
    const s = try v.allocator().dupe(u8, "s3cr3t-token");
    try std.testing.expectEqualStrings("s3cr3t-token", s);
    _ = try v.allocator().alloc(u8, 64 << 10); // a second chunk
    v.destroy();
    try std.testing.expect(!probe.dirty);
}
