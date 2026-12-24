const std = @import("std");
const request_panel = @import("request_panel.zig");
const Editors = @import("Editors.zig");
const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const find = @import("../../core/widget/find.zig");
const fonts = @import("../../core/theme/fonts.zig");
const model = @import("../../model/root.zig");
const sse = @import("../../net/sse.zig");
const send = @import("../../net/send.zig");
const sub_tabs = @import("../../core/widget/sub_tabs.zig");
const headers = @import("headers.zig");
const auth = @import("auth.zig");
const WsSection = @import("ws_section.zig").WsSection;

// The request pane for a WebSocket. The URL bar (ws:// / wss://) + Connect/Disconnect live in the URL
// bar; this pane is the Message composer (send over the live connection) plus Headers/Auth for the
// upgrade handshake. The composer reuses the shared body editor + the SseStream outbox, exactly like
// the gRPC bidi composer.

const MONO = fonts.mono;

// The active tab's live WebSocket, if connected (so the Message tab can offer a Send composer).
fn live_stream(app: *App) ?*sse.SseStream {
    if (app.active_tab >= app.open_count) return null;
    const s = app.open_tabs[app.active_tab].sse orelse return null;
    if (!s.interactive) return null;
    return switch (s.get_phase()) {
        .connecting, .streaming => s,
        else => null,
    };
}

fn send_msg(app: *App) void {
    const s = live_stream(app) orelse return;
    send.push_typed(app, s, app.editors.body.buf.slice());
}

fn focus_msg(app: *App) void {
    app.editors.focus(.body);
}

pub fn view(f: *Frame, app: *App, req: *const model.Request) *Node {
    return zigui.col(.{ .grow = 1 }, &.{
        sub_tabs.view(f, section_items(f, app)),
        zigui.col(.{ .grow = 1 }, &.{content(f, app, req)}),
    });
}

const ws_sections = [_]WsSection{ .message, .headers, .auth };

const Pick = struct { app: *App, section: WsSection };

fn select_section(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    p.app.ws_section = p.section;
}

fn content(f: *Frame, app: *App, req: *const model.Request) *Node {
    return switch (app.ws_section) {
        .message => message_editor(f, app),
        .headers => headers.view(f, app, req),
        .auth => auth.view(f, app, req),
    };
}

fn section_items(f: *Frame, app: *App) []const sub_tabs.Item {
    var items: [ws_sections.len]sub_tabs.Item = undefined;
    const header_n = request_panel.filled_count(&app.editors.header_set);
    std.debug.assert(header_n == null or header_n.? <= app.editors.header_set.count);
    std.debug.assert(items.len > 0);
    for (ws_sections, 0..) |s, i| {
        const p = f.arena.create(Pick) catch unreachable;
        p.* = .{ .app = app, .section = s };
        items[i] = .{
            .label = s.label(),
            .count = if (s == .headers) header_n else null,
            .filled = section_filled(s, app.editors),
            .active = app.ws_section == s,
            .on_click = select_section,
            .ctx = p,
        };
    }
    return f.arena.dupe(sub_tabs.Item, &items) catch &.{};
}

// What the editors hold now, not the saved request, so an edit marks its tab as it is made.
fn section_filled(s: WsSection, ed: *const Editors) bool {
    const on = switch (s) {
        .message => ed.body.buf.slice().len > 0,
        .headers => request_panel.filled_rows(&ed.header_set) > 0,
        .auth => ed.auth_kind.sets_own(),
    };
    std.debug.assert(!on or s != .auth or ed.auth_kind.sets_own());
    std.debug.assert(!on or ed.body.buf.slice().len > 0 or s != .message);
    return on;
}

fn message_editor(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const live = live_stream(app);
    var ctrls: std.ArrayList(*Node) = .empty;
    const title: []const u8 = if (live != null) "Message" else "Message (connect to send)";
    ctrls.append(f.arena, zigui.text(title, .{ .size = 12, .muted = true })) catch {};
    ctrls.append(f.arena, zigui.row(.{ .grow = 1 }, &.{})) catch {};
    if (live) |s| {
        ctrls.append(f.arena, zigui.text(std.fmt.allocPrint(f.arena, "{d} sent", .{s.out_sent()}) catch "", .{ .size = 12, .muted = true })) catch {};
        ctrls.append(f.arena, btn.button("Send", .{ .variant = .default, .size = .sm, .icon = .corner_down_left, .on_click = zigui.on(App, send_msg) })) catch {};
    }
    const header = zigui.row(.{ .height = 36, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, ctrls.toOwnedSlice(f.arena) catch &.{});

    const ed = zigui.textarea(&app.editors.body, .{
        .label = "Message",
        .span_fn = app.editors.highlight(.body, .json, f.theme),
        .grow = 1,
        .bordered = false,
        .wrap = app.settings.word_wrap,
        .line_numbers = true,
        .code_edits = true,
        .font_family = MONO,
        .match_ranges = find.ranges_for(app, .body),
        .active_match = find.active_for(app, .body),
        .on_focus = zigui.on(App, focus_msg),
    });
    const body_node = if (find.editor_bar(f, app, .body)) |b| zigui.col(.{ .grow = 1 }, &.{ b, ed }) else ed;
    return zigui.col(.{ .grow = 1 }, &.{ header, zigui.col(.{ .height = 1, .bg = t.border }, &.{}), body_node });
}
