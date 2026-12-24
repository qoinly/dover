const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// A destructive-confirm modal (delete flows). On a phone or tablet it is the platform's
// own alert (iOS's, or Android's Material dialog); elsewhere `zigui.dialog` (the kit
// draws its own scrim + centered card + right-aligned actions). State lives on `App`;
// `overlay.view` renders it first in the modal priority chain.
pub const State = struct {
    open: bool = false,
    title: []const u8 = "",
    description: ?[]const u8 = null,
    confirm_label: []const u8 = "Delete",
    on_confirm: ?zigui.ClickFn = null,
    alert: zigui.cupertino.PullDownState = .{}, // the touch alert's animation
};

fn close(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.confirm.open = false;
}

fn do_confirm(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const cb = app.confirm.on_confirm;
    app.confirm.open = false;
    if (cb) |run| run(ctx);
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.confirm.open) return null;
    const c = &app.confirm;
    if (comptime is_touch) return zigui.adaptive.alert(f, .{
        .state = &c.alert,
        .title = c.title,
        .message = c.description,
        .actions = &.{
            .{ .label = "Cancel", .style = .cancel },
            .{ .label = c.confirm_label, .style = .destructive },
        },
        .on_pick = alert_picked,
        .on_close = alert_closed,
        .ctx = app,
    });
    // Escape is Cancel, as it closes every other dialog; the key is spent. The dialog is still
    // this frame's, so no dialog under it sees the same key; the next frame is drawn without it.
    for (zigui.key_presses()) |ev| if (ev.code == .escape) {
        close(app);
        app.escape_spent = true;
        zigui.request_redraw_after(0);
        break;
    };
    return zigui.dialog(.{
        .title = c.title,
        .description = c.description,
        .width = @min(448, f.size.width - 32), // max-w-md, clamped to a phone screen
        .actions = &.{
            .{ .label = "Cancel", .variant = .outline, .on_click = close },
            .{ .label = c.confirm_label, .variant = .destructive, .on_click = do_confirm },
        },
        .on_dismiss = close,
    });
}

// The confirmed action runs at the tap, between frames, where the store may change; the
// alert then fades over the page it changed.
fn alert_picked(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (index != 1) return;
    if (app.confirm.on_confirm) |run| run(ctx);
}

// Runs while the overlay builds, once the alert has faded: only the dialog's own state.
fn alert_closed(ctx: ?*anyopaque, picked: ?usize) void {
    _ = picked;
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.confirm.open = false;
}

// Open the confirm dialog; `on_confirm` runs (with the App as ctx) on confirm.
pub fn ask(app: *App, title: []const u8, description: ?[]const u8, on_confirm: zigui.ClickFn) void {
    app.confirm = .{
        .open = true,
        .title = title,
        .description = description,
        .on_confirm = on_confirm,
    };
}
