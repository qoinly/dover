const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const modal = @import("../../core/widget/modal.zig");

// The "Save as example" modal: a single name field over the active tab's response. The
// response payload and destination request are read from the active tab at commit, so the
// dialog holds only the name. Gated by the meta-bar button (saved request, not an example,
// not an image); open() re-checks defensively.

const NAME_ID: u32 = 30;
const ALERT_NAME_ID: u32 = 7600; // and 7601, which the alert's clear uses

pub const State = struct {
    open: bool = false,
    name: zigui.TextField = .{},
    alert: zigui.cupertino.PullDownState = .{}, // a phone's alert, reset on each open
};

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

pub fn open(app: *App) void {
    if (app.active_tab >= app.open_count) return;
    const t = &app.open_tabs[app.active_tab];
    if (t.draft or t.viewing_example != null) return;
    const resp = t.response orelse return;
    app.save_example_dialog.open = true;
    app.save_example_dialog.alert = .{};
    var buf: [80]u8 = undefined;
    const txt = if (resp.status_text.len > 0) resp.status_text else "Response";
    const name = std.fmt.bufPrint(&buf, "{d} {s}", .{ resp.status_code, txt }) catch "Response";
    app.save_example_dialog.name.set(name);
}

fn close(app: *App) void {
    app.save_example_dialog.open = false;
}

fn commit(app: *App) void {
    const s = &app.save_example_dialog;
    if (!app.store_ok or app.active_tab >= app.open_count) return;
    const t = &app.open_tabs[app.active_tab];
    if (t.draft) return app.toast("Save the request first", .default);
    const resp = t.response orelse return;
    const name = std.mem.trim(u8, s.name.slice(), " \t");
    if (name.len == 0) return app.toast("Name the example first", .destructive);

    const ex = model.SavedResponse{
        .id = "",
        .name = name,
        .status = resp.status_code,
        .status_text = resp.status_text,
        .headers = resp.headers,
        .body = resp.body_text,
        .content_type = content_type_of(resp),
        .duration_ms = resp.duration_ms,
        .captured_at = now_ms(app),
    };
    _ = app.store.add_example(t.request_id(), ex) catch |err| return app.toast(
        if (err == error.NameTaken) "An example with that name already exists" else "Couldn't save the example",
        .destructive,
    );
    app.workspace = app.store.workspace;
    app.collections.expand(t.request_id()); // reveal the new example under its request
    if (!is_touch) s.open = false; // a phone's alert closes itself, fading
    app.toast("Saved as example", .success);
}

fn content_type_of(resp: *const model.ResponseRecord) []const u8 {
    for (resp.headers) |h| if (std.ascii.eqlIgnoreCase(h.key, "content-type")) return h.value;
    return "";
}

fn now_ms(app: *App) i64 {
    const ns = std.Io.Timestamp.now(app.sys.io, .real).nanoseconds;
    return @intCast(@divTrunc(ns, 1_000_000));
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.save_example_dialog.open) return null;
    if (comptime is_touch) return phone_alert(f, app);
    const t = f.theme;
    return modal.centered(f, .{
        .width = 420,
        .height = 196,
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 3 } }, &.{
            zigui.text("Save as example", .{ .size = 16, .weight = .semi_bold }),
            zigui.text("Store this response under the request for quick recall.", .{ .size = 12, .muted = true }),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 8 } }, &.{
            zigui.text("Example name", .{ .size = 12, .muted = true }),
            zigui.text_input(&app.save_example_dialog.name, .{ .placeholder = "200 OK", .id = NAME_ID, .focused = true }),
        }),
        zigui.col(.{ .grow = 1 }, &.{}),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .height = 52, .cross = .center, .pad = .{ .px = 16 }, .justify = .flex_end, .gap = .{ .px = 8 } }, &.{
            btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) }),
            btn.button("Save", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, commit) }),
        }),
    });
}

// A phone: the platform's alert, its field holding the name.
fn phone_alert(f: *Frame, app: *App) *Node {
    const s = &app.save_example_dialog;
    std.debug.assert(s.open);
    return zigui.adaptive.alert(f, .{
        .state = &s.alert,
        .title = "Save as example",
        .message = "Store this response under the request for quick recall.",
        .field = .{ .text = &s.name, .id = ALERT_NAME_ID, .placeholder = "200 OK" },
        .actions = &.{
            .{ .label = "Cancel", .style = .cancel },
            .{ .label = "Save", .preferred = true, .disabled = std.mem.trim(u8, s.name.slice(), " \t").len == 0 },
        },
        .on_pick = alert_picked,
        .on_close = alert_closed,
        .ctx = app,
    });
}

// Save runs at the tap, between frames; the alert then fades over the saved page.
fn alert_picked(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (index == 1) commit(app);
}

fn alert_closed(ctx: ?*anyopaque, picked: ?usize) void {
    _ = picked;
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.save_example_dialog.open = false;
}
