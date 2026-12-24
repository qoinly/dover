const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const select_field = @import("../../core/widget/select_field.zig");
const metrics = @import("../../platform/metrics.zig");
const c = @import("common.zig");

// Power settings: adaptive idle polling, its interval, and the footer CPU meter's mode.
pub fn view(f: *Frame, app: *App) *Node {
    return zigui.col(.{ .pad = .{ .px = 24 } }, &.{
        c.section_head("Performance", "Keep Dover light on your machine when it sits idle."),
        c.setting_block(f, "Adaptive idle polling", "When nothing's moving on screen, Dover checks for input less often to save power.", zigui.toggle(app.idle_poll_enabled, "", .{ .a11y_label = "Adaptive idle polling", .on_change = zigui.on(App, App.toggle_idle_poll), .ctx = app }), false),
        c.setting_block(f, "Poll interval", "How long Dover waits between checks while idle.", select_field.view(f, interval_label(f, app.idle_poll_ms), .{
            .width = 120,
            .height = 34,
            .rect_out = &app.settings.poll_rect,
            .on_click = zigui.on(App, open_poll_menu),
            .click_ctx = app,
        }), false),
        c.setting_block(f, "CPU across all cores", cpu_help(f), zigui.toggle(app.settings.cpu_normalized, "", .{ .a11y_label = "CPU across all cores", .on_change = zigui.on(App, App.toggle_cpu_normalized), .ctx = app }), true),
    });
}

fn cpu_help(f: *Frame) []const u8 {
    return std.fmt.allocPrint(f.arena, "Show the footer CPU meter as a share of your whole machine (0-100%). Off shows per-core usage, up to {d}x100%.", .{metrics.cpu_count()}) catch "Show the footer CPU meter across all cores instead of per-core.";
}

fn interval_label(f: *Frame, ms: u32) []const u8 {
    return std.fmt.allocPrint(f.arena, "{d} ms", .{ms}) catch "250 ms";
}

fn open_poll_menu(app: *App) void {
    app.menu = .poll_interval;
    app.menu_state.reset();
}
