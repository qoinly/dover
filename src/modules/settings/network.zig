const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const c = @import("common.zig");
const cookies_manager = @import("cookies_manager.zig");
const client_certs_manager = @import("client_certs_manager.zig");
const kept = @import("../response/kept.zig");
const watch = @import("../response/watch.zig");

// Network defaults applied to every outgoing request: request timeout, redirect
// following + cap, and TLS verification.
pub fn view(f: *Frame, app: *App) *Node {
    const s = &app.settings;
    return zigui.col(.{ .pad = .{ .px = 24 } }, &.{
        c.section_head("Network", "Defaults applied to outgoing HTTP requests."),
        c.setting_block(f, "Request timeout", "0 disables the timeout. Default is 30,000 ms.", stepper(f, "request timeout", ms_label(f, s.request_timeout_ms), zigui.on(App, App.net_timeout_dec), zigui.on(App, App.net_timeout_inc)), false),
        c.setting_block(f, "Follow redirects", "Follow 3xx responses automatically.", zigui.toggle(s.follow_redirects, "", .{ .a11y_label = "Follow redirects", .on_change = zigui.on(App, App.net_toggle_follow) }), false),
        c.setting_block(f, "Max redirects", "Maximum hops before giving up.", stepper(f, "max redirects", hops_label(f, s.max_redirects), zigui.on(App, App.net_redirects_dec), zigui.on(App, App.net_redirects_inc)), false),
        c.setting_block(f, "SSL verification", "Reject responses with invalid certificates. Disable only for local self-signed hosts.", zigui.toggle(s.ssl_verify, "", .{ .a11y_label = "SSL verification", .on_change = zigui.on(App, App.net_toggle_ssl) }), false),
        c.setting_block(f, "Send cookies", "Capture Set-Cookie responses and replay them on matching requests.", zigui.toggle(s.send_cookies, "", .{ .a11y_label = "Send cookies", .on_change = zigui.on(App, App.net_toggle_cookies) }), false),
        c.setting_block(f, "Keep last responses", "Each request's last response stays on this device after a restart, encrypted. Never synced or exported.", zigui.toggle(s.keep_responses, "", .{ .a11y_label = "Keep last responses", .on_change = zigui.on(App, kept.toggle) }), false),
        c.setting_block(f, "Watch values", watch_note, zigui.toggle(s.watch_values, "", .{
            .a11y_label = "Watch values",
            .on_change = zigui.on(App, watch.toggle_global),
        }), false),
        c.setting_block(f, "Saved responses", "Remove every response kept on this device.", zigui.button("Clear", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, kept.clear) }), false),
        c.setting_block(f, "Stored cookies", "View and remove cookies held for this workspace.", zigui.button("Manage", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, cookies_manager.open) }), false),
        c.setting_block(f, "Client certificates", "Certificates sent to hosts that require mutual-TLS (TLS 1.3).", zigui.button("Manage", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, client_certs_manager.open) }), true),
    });
}

const watch_note = "Values you watch in a response are recorded on each send, on this " ++
    "device only. Never synced or exported.";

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
    if (ms == 0) return "Off";
    return std.fmt.allocPrint(f.arena, "{d} ms", .{ms}) catch "30000 ms";
}

fn hops_label(f: *Frame, n: u32) []const u8 {
    return std.fmt.allocPrint(f.arena, "{d} hops", .{n}) catch "5 hops";
}
