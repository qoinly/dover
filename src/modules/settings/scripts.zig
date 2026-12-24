const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const c = @import("common.zig");

// Scripting defaults: whether pre/post scripts run at all, the per-stage cap, and whether a
// failed pre-request script aborts Send. The timeout maps to the engine's instruction budget.
pub fn view(f: *Frame, app: *App) *Node {
    const s = &app.settings;
    const halt = zigui.toggle(s.scripts_halt_on_error, "", .{
        .a11y_label = "Halt on pre-script error",
        .on_change = zigui.on(App, App.scripts_toggle_halt),
    });
    return zigui.col(.{ .pad = .{ .px = 24 } }, &.{
        c.section_head("Scripts", "Pre-request and post-response JavaScript run via the dover.* namespace."),
        c.setting_block(f, "Enable scripts", "When off, pre/post scripts are skipped entirely on Send.", zigui.toggle(s.scripts_enabled, "", .{ .a11y_label = "Enable scripts", .on_change = zigui.on(App, App.scripts_toggle_enabled) }), false),
        c.setting_block(f, "Script timeout", "Per-stage cap. Tight infinite loops break at this limit. Default 5,000 ms.", stepper(f, "script timeout", ms_label(f, s.scripts_timeout_ms), zigui.on(App, App.scripts_timeout_dec), zigui.on(App, App.scripts_timeout_inc)), false),
        c.setting_block(f, "Halt on pre-script error", halt_desc, halt, true),
    });
}

const halt_desc = "When on, a thrown pre-request script aborts Send. Off: the request still " ++
    "goes out and the error shows in the Console tab.";

fn stepper(f: *Frame, comptime what: []const u8, label: []const u8, dec: zigui.ClickFn, inc: zigui.ClickFn) *Node {
    _ = f;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.button("", .{ .variant = .outline, .size = .icon_sm, .icon = .minus, .a11y_label = "Decrease " ++ what, .on_click = dec }),
        zigui.row(.{ .width = 72, .justify = .center }, &.{
            zigui.text(label, .{ .size = 13, .weight = .medium }),
        }),
        zigui.button("", .{ .variant = .outline, .size = .icon_sm, .icon = .plus, .a11y_label = "Increase " ++ what, .on_click = inc }),
    });
}

fn ms_label(f: *Frame, ms: u32) []const u8 {
    return std.fmt.allocPrint(f.arena, "{d} ms", .{ms}) catch "5000 ms";
}
