const std = @import("std");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const VarStore = @import("../../store/VarStore.zig");

// A toast with Undo for an edit to the variables. Each toast undoes its own edit, and only while
// nothing changed since; a toast whose slot a later edit took no longer undoes anything.

pub const Then = *const fn (app: *App, id: []const u8) void;

const Slot = struct {
    app: ?*App = null,
    undo: ?VarStore.Undo = null,
    then: ?Then = null,
    id: [64]u8 = undefined,
    id_len: usize = 0,
};
var slots: [3]Slot = @splat(.{});
var next: usize = 0;

// `then` runs after a successful undo, with `id` (an environment to select, say).
pub fn offer(app: *App, text: []const u8, u: VarStore.Undo, id: []const u8, then: ?Then) void {
    const slot = &slots[next];
    next = (next + 1) % slots.len;
    retire(&app.toasts, slot);
    const len = @min(id.len, slot.id.len);
    slot.* = .{ .app = app, .undo = u, .then = then, .id_len = len };
    @memcpy(slot.id[0..len], id[0..len]);
    std.debug.assert(next < slots.len);
    app.toast_action(text, .default, "Undo", undo, slot);
}

// The button of a toast whose slot is about to be reused goes away.
pub fn retire(toasts: []zigui.ToastSlot, slot: *anyopaque) void {
    for (toasts) |*t| if (t.active and t.action_ctx == slot) {
        t.action = "";
        t.on_action = null;
        t.action_ctx = null;
    };
    std.debug.assert(@intFromPtr(slot) != 0);
}

fn undo(ctx: ?*anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(ctx.?));
    const app = slot.app orelse return;
    const u = slot.undo orelse return;
    slot.undo = null;
    const back = app.var_store.undo_edit(&u) catch false;
    if (!back) return app.toast("Couldn't undo: the variables changed since.", .destructive);
    if (slot.then) |then| then(app, slot.id[0..slot.id_len]);
}

test "a toast whose undo slot was taken by a later edit no longer undoes anything" {
    var toasts: [3]zigui.ToastSlot = @splat(.{});
    var a: Slot = .{};
    var b: Slot = .{};
    const noop = struct {
        fn f(_: ?*anyopaque) void {}
    }.f;
    toasts[0] = .{ .active = true, .action = "Undo", .on_action = noop, .action_ctx = &a };
    toasts[1] = .{ .active = true, .action = "Undo", .on_action = noop, .action_ctx = &b };
    retire(&toasts, &a);
    try std.testing.expect(toasts[0].on_action == null and toasts[0].action.len == 0);
    try std.testing.expect(toasts[1].on_action != null);
}
