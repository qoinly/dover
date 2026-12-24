// The phone's live stream: Server-Sent Events and GraphQL subscription results, on the
// Response screen while the request streams. A status line (the connection's state and
// numbers, Disconnect or Reconnect) over the events, newest at the bottom as a log reads.
// The list follows the newest while the reader is at its bottom; scrolling up pauses it and
// a button counts what arrived meanwhile. Only the rows in view are built, each fetched by
// its number from the stream, and nothing draws while the stream is quiet: the stream wakes
// the screen when an event lands, and the clock in the status line ticks once a second.
// Tapping an event opens it in full.
const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const model = @import("../model/root.zig");
const sse = @import("../net/sse.zig");
const net_send = @import("../net/send.zig");
const sse_view = @import("../modules/response/sse_view.zig");
const pretty = @import("../modules/response/pretty.zig");
const format = @import("../modules/response/format.zig");
const color_maps = @import("../core/theme/color_maps.zig");
const fonts = @import("../core/theme/fonts.zig");
const haptic = @import("haptic.zig");
const live_list = @import("live_list.zig");
const ta = zigui.kit.textarea;

pub const EVENT_ROUTE = "event";

const is_cupertino = builtin.os.tag == .ios;
const EDGE: f32 = 16;
// Two lines: the event's number, type and time, then its data on one line.
const ROW_H: f32 = if (is_cupertino) 64 else 72;
const PREVIEW_CHARS = 72; // the one-line preview: glyphs are shaped even where clipped
const MONO = fonts.mono;
// The event page shows at most this much of an event's data.
const DETAIL_MAX = 256 * 1024;

var list: zigui.VirtualListState = .{};
var follow: live_list.Follow = .{};
var follow_stream: usize = 0; // the stream `follow` tracks: a new one starts over
var follow_dropped: usize = 0; // events dropped off the front as of the last frame

// A live stream on this tab owns the Response screen. WebSocket keeps its own pane, which
// sends as well as receives.
pub fn shown(app: *const App, tab: model.Tab) bool {
    return tab.sse != null and app.editors.protocol != .websocket;
}

// The active tab is streaming: its stream draws a frame per event and per phase move, so
// the screen needs no frames of its own while it waits.
pub fn streaming(app: *const App) bool {
    if (app.active_tab >= app.tabs.len) return false;
    return app.tabs[app.active_tab].sse != null;
}

fn now_ms(app: *App) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(app.sys.io, .real).nanoseconds, std.time.ns_per_ms));
}

const Ctx = struct {
    app: *App,
    arena: std.mem.Allocator,
    theme: *const zigui.Theme,
    stream: *sse.SseStream,
    first: usize, // the number of the first event kept
    open: *const fn (*App, usize) void,
};

pub fn view(f: *Frame, app: *App, tab: model.Tab, open: *const fn (*App, usize) void) *Node {
    const stream = tab.sse.?;
    const t = f.theme;
    const phase = stream.get_phase();
    const now = now_ms(app);
    const live = phase == .connecting or phase == .streaming;
    // The status line's clock moves once a second; events wake the screen on their own.
    // Not while the window is hidden: its reveal draws a frame, which ticks it again.
    if (live and !zigui.window_occluded()) zigui.request_redraw_after(1.0 - @as(f64, @floatFromInt(@mod(now, 1000))) / 1000.0 + 0.01);
    const c = stream.counts();
    if (follow_stream != @intFromPtr(stream)) {
        follow_stream = @intFromPtr(stream);
        follow = .{};
        follow_dropped = 0;
        list = .{};
    }
    return zigui.col(.{ .grow = 1, .bg = t.background }, &.{
        status(f, app, stream, phase, c, now),
        zigui.col(.{ .height = 1, .shrink = 0, .bg = t.border }, &.{}),
        body(f, app, stream, phase, c, open),
    });
}

fn status(f: *Frame, app: *App, stream: *sse.SseStream, phase: sse.SseStream.Phase, c: sse.SseStream.Counts, now: i64) *Node {
    const t = f.theme;
    const accent = sse_view.phase_color(t, phase);
    const live = phase == .connecting or phase == .streaming;
    var head: std.ArrayList(*Node) = .empty;
    head.append(f.arena, zigui.col(.{ .width = 8, .height = 8, .radius = 4, .shrink = 0, .bg = accent }, &.{})) catch {};
    head.append(f.arena, zigui.text(sse_view.phase_label(phase), .{ .size = 15, .weight = .semi_bold, .color = accent })) catch {};
    if (stream.status_code != 0) {
        const code = std.fmt.allocPrint(f.arena, "{d}", .{stream.status_code}) catch "";
        head.append(f.arena, zigui.text(code, .{ .size = 14, .color = t.muted_foreground, .font_family = MONO })) catch {};
    }
    head.append(f.arena, zigui.col(.{ .grow = 1 }, &.{})) catch {};
    head.append(f.arena, if (live)
        zigui.adaptive.button(.{ .label = "Disconnect", .style = .destructive, .on_click = disconnect, .ctx = stream })
    else
        zigui.adaptive.button(.{ .label = "Reconnect", .style = .gray, .on_click = zigui.on(App, reconnect), .ctx = app })) catch {};

    const last = stream.last_at_ms() orelse stream.started_ms;
    const end = if (live) now else last;
    const parts = [_][]const u8{
        sse_view.duration(f.arena, if (stream.started_ms > 0) end - stream.started_ms else 0),
        std.fmt.allocPrint(f.arena, "{d} {s}{s}", .{ c.total, noun(app), if (c.total == 1) "" else "s" }) catch "",
        rate(f, c.total, last - stream.started_ms),
        // Only while live: a finished stream draws no more frames to keep "ago" true.
        if (c.total > 0 and live) std.fmt.allocPrint(f.arena, "last {s}", .{sse_view.ago(f.arena, now - last)}) catch "" else "",
    };
    var line: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        if (p.len == 0) continue;
        if (line.items.len > 0) line.appendSlice(f.arena, "  \u{00b7}  ") catch {};
        line.appendSlice(f.arena, p) catch {};
    }
    return zigui.col(.{ .shrink = 0, .pad = .{ .px = EDGE }, .gap = .{ .px = 6 } }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 }, .min_width = 0 }, head.toOwnedSlice(f.arena) catch &.{}),
        zigui.text(line.items, .{ .size = 13, .color = t.muted_foreground, .font_family = MONO, .truncate = true }),
    });
}

// Events a second over the span they arrived in, which changes only when one lands.
fn rate(f: *Frame, total: usize, span_ms: i64) []const u8 {
    if (span_ms <= 900 or total < 2) return "";
    const r = @as(f64, @floatFromInt(total)) / (@as(f64, @floatFromInt(span_ms)) / 1000.0);
    return std.fmt.allocPrint(f.arena, "{d:.2}/s", .{r}) catch "";
}

fn disconnect(ctx: ?*anyopaque) void {
    const s: *sse.SseStream = @ptrCast(@alignCast(ctx orelse return));
    haptic.hold();
    s.stop();
}

fn reconnect(app: *App) void {
    if (net_send.busy(app)) return; // the old worker is still letting go
    haptic.hold();
    net_send.toggle(app);
}

fn body(f: *Frame, app: *App, stream: *sse.SseStream, phase: sse.SseStream.Phase, c: sse.SseStream.Counts, open: *const fn (*App, usize) void) *Node {
    const t = f.theme;
    if (c.kept == 0) {
        if (phase == .failed) return centered(f, .close_circle, "Stream failed", stream.err, color_maps.status_color(500, t));
        const subscription = app.editors.protocol == .graphql;
        const msg = switch (phase) {
            .connecting => if (subscription) "Subscribing\u{2026}" else "Connecting to the event stream\u{2026}",
            .streaming => if (subscription) "Waiting for results\u{2026}" else "Waiting for events\u{2026}",
            else => if (subscription) "No results arrived." else "No events arrived.",
        };
        return centered(f, .wifi, msg, "", t.muted_foreground);
    }
    const content_h = @as(f32, @floatFromInt(c.kept)) * ROW_H;
    const dropped_h = @as(f32, @floatFromInt(c.dropped - follow_dropped)) * ROW_H;
    follow_dropped = c.dropped;
    if (follow.step(list.scroll.y, list.scroll.viewport_h, content_h, c.total, dropped_h)) |y| {
        list.scroll.y = y;
        list.scroll.vel = 0;
    }
    const ctx = f.arena.create(Ctx) catch return zigui.col(.{}, &.{});
    ctx.* = .{ .app = app, .arena = f.arena, .theme = f.theme, .stream = stream, .first = c.dropped + 1, .open = open };
    const rows = zigui.virtual_list(&list, .{
        .count = c.kept,
        .row_height = ROW_H,
        .key = row_key,
        .key_ctx = ctx,
    }, ctx, row);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, rows) catch {};
    if (phase == .failed) kids.append(f.arena, failed_line(f, stream)) catch {};
    const listed = zigui.col(.{ .grow = 1 }, kids.toOwnedSlice(f.arena) catch &.{});
    const unseen = follow.unseen();
    if (unseen == 0) return listed;
    return zigui.layers(&.{ listed, new_button(f, app, unseen) });
}

// A subscription's messages are its results; a stream's are events.
fn noun(app: *const App) []const u8 {
    return if (app.editors.protocol == .graphql) "result" else "event";
}

fn row_key(key_ctx: ?*const anyopaque, index: usize) u64 {
    const ctx: *const Ctx = @ptrCast(@alignCast(key_ctx.?));
    return ctx.first + index;
}

fn centered(f: *Frame, ic: zigui.Icon, title: []const u8, detail: []const u8, color: zigui.Rgba) *Node {
    const t = f.theme;
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .gap = .{ .px = 10 }, .pad = .{ .px = 32 } }, &.{
        zigui.icon(ic, .{ .size = 28, .color = color }),
        zigui.text(title, .{ .size = 16, .weight = .semi_bold, .color = t.foreground }),
        zigui.text(detail, .{ .size = 13, .color = t.muted_foreground }),
    });
}

fn failed_line(f: *Frame, stream: *sse.SseStream) *Node {
    const t = f.theme;
    const bad = color_maps.status_color(500, t);
    return zigui.row(.{ .shrink = 0, .pad = .{ .px = EDGE }, .gap = .{ .px = 8 }, .cross = .center, .bg = zigui.mix(t.background, bad, 0.12) }, &.{
        zigui.icon(.close_circle, .{ .size = 16, .color = bad }),
        zigui.text(stream.err, .{ .size = 13, .color = t.foreground, .truncate = true }),
    });
}

const Tap = struct { app: *App, seq: usize, open: *const fn (*App, usize) void };

fn tap(ctx: ?*anyopaque) void {
    const p: *Tap = @ptrCast(@alignCast(ctx.?));
    haptic.select();
    p.open(p.app, p.seq);
}

fn row(ctx: *Ctx, index: usize) *Node {
    const a = ctx.arena;
    const t = ctx.theme;
    const seq = ctx.first + index;
    const ev = ctx.stream.event_by_seq(a, seq, PREVIEW_CHARS * 8) orelse return zigui.col(.{ .height = ROW_H }, &.{});
    const p = a.create(Tap) catch return zigui.col(.{ .height = ROW_H }, &.{});
    p.* = .{ .app = ctx.app, .seq = seq, .open = ctx.open };
    const accent = sse_view.type_color(t, ev.event);
    const number = std.fmt.allocPrint(a, "#{d}", .{seq}) catch "";
    const shown_data = live_list.preview(a, ev.data, PREVIEW_CHARS);
    // Read as the event's number and type, then its time and data: the row keeps its name while
    // the clock moves.
    const sem = a.create(zigui.Semantics) catch return zigui.col(.{ .height = ROW_H }, &.{});
    sem.* = .{
        .label = std.fmt.allocPrint(a, "Event {d}, {s}", .{ seq, ev.event }) catch ev.event,
        .value = std.fmt.allocPrint(a, "{s}, {s}", .{ clock(a, ev.at_ms), shown_data }) catch "",
        .key = seq,
    };
    return zigui.col(.{
        .semantics = sem,
        .height = ROW_H,
        .shrink = 0,
        .on_click = tap,
        .click_ctx = p,
        .hover_bg = zigui.mix(t.background, t.foreground, 0.06),
    }, &.{
        zigui.row(.{ .grow = 1, .cross = .center, .gap = .{ .px = 12 }, .pad = .{ .px = EDGE } }, &.{
            zigui.col(.{ .width = 3, .height = ROW_H - 24, .radius = 1.5, .shrink = 0, .bg = accent }, &.{}),
            zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 5 } }, &.{
                zigui.row(.{ .cross = .center, .gap = .{ .px = 8 }, .min_width = 0 }, &.{
                    zigui.text(ev.event, .{ .size = 15, .weight = .semi_bold, .color = accent, .truncate = true }),
                    zigui.text(number, .{ .size = 13, .color = t.muted_foreground, .font_family = MONO }),
                    zigui.col(.{ .grow = 1 }, &.{}),
                    zigui.text(clock(a, ev.at_ms), .{ .size = 13, .color = t.muted_foreground, .font_family = MONO }),
                }),
                zigui.text(shown_data, .{ .size = 13, .color = t.foreground, .font_family = MONO, .truncate = true }),
            }),
            zigui.icon(.chevron_right, .{ .size = 16, .color = t.muted_foreground }),
        }),
        zigui.row(.{ .height = 1, .shrink = 0 }, &.{
            zigui.col(.{ .width = EDGE + 15, .shrink = 0 }, &.{}),
            zigui.col(.{ .grow = 1, .bg = t.border }, &.{}),
        }),
    });
}

fn clock(a: std.mem.Allocator, ms: i64) []const u8 {
    const l = format.local(ms);
    const s: u32 = @intCast(@mod(@divFloor(ms, 1000), 60));
    return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u32, l.hour), @as(u32, l.min), s }) catch "";
}

fn new_button(f: *Frame, app: *App, n: usize) *Node {
    const t = f.theme;
    const label = std.fmt.allocPrint(f.arena, "{d} new {s}{s}", .{ n, noun(app), if (n == 1) "" else "s" }) catch "";
    return zigui.col(.{ .grow = 1, .justify = .flex_end, .cross = .center, .pad = .{ .px = 20 } }, &.{
        zigui.row(.{
            .height = 36,
            .shrink = 0,
            .cross = .center,
            .gap = .{ .px = 6 },
            .pad = .{ .px = 14 },
            .radius = 18,
            .bg = t.primary,
            .on_click = jump,
            .semantics = &.{ .label = label },
        }, &.{
            zigui.icon(.chevron_down, .{ .size = 15, .color = t.primary_foreground }),
            zigui.text(label, .{ .size = 14, .weight = .semi_bold, .color = t.primary_foreground }),
        }),
    });
}

fn jump(_: ?*anyopaque) void {
    haptic.select();
    follow.resume_follow();
}

var detail_editor: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } };
var detail_mem: []u8 = &.{};
var detail_key: u64 = 0; // the stream and number the editor holds

pub fn event_page(f: *Frame, app: *App, tab: model.Tab, args: []const u8) *Node {
    const t = f.theme;
    const seq = std.fmt.parseInt(usize, args, 10) catch 0;
    const stream = tab.sse orelse return centered(f, .clock, "This event is gone", "The stream it came from was closed.", t.muted_foreground);
    const ev = stream.event_by_seq(f.arena, seq, DETAIL_MAX) orelse
        return centered(f, .clock, "This event is gone", "Only the last 2000 events are kept.", t.muted_foreground);
    load(app, @intFromPtr(stream) *% 31 +% seq, ev.data);
    const accent = sse_view.type_color(t, ev.event);
    var tiles: std.ArrayList(*Node) = .empty;
    tiles.append(f.arena, zigui.adaptive.list_tile(.{ .title = "Type", .trailing = zigui.text(ev.event, .{ .size = 15, .weight = .semi_bold, .color = accent }) })) catch {};
    if (ev.id.len > 0) tiles.append(f.arena, zigui.adaptive.list_tile(.{ .title = "ID", .value = ev.id })) catch {};
    tiles.append(f.arena, zigui.adaptive.list_tile(.{ .title = "Received", .value = clock(f.arena, ev.at_ms) })) catch {};
    tiles.append(f.arena, zigui.adaptive.list_tile(.{ .title = "Size", .value = format.size(f.arena, ev.data.len) })) catch {};
    return zigui.col(.{ .grow = 1, .bg = zigui.adaptive.list_background() }, &.{
        zigui.adaptive.list_section(.{ .first = true, .divider_inset = EDGE }, tiles.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .height = 12, .shrink = 0 }, &.{}),
        zigui.row(.{ .grow = 1, .basis = 0 }, &.{
            zigui.col(.{ .width = EDGE, .shrink = 0 }, &.{}),
            zigui.col(.{ .grow = 1, .min_width = 0, .radius = if (is_cupertino) 12 else 16, .bg = t.background, .border = t.border, .border_width = 1, .pad = .{ .px = 4 } }, &.{
                zigui.textarea(&detail_editor, .{
                    .label = "Event data",
                    .grow = 1,
                    .bordered = false,
                    .read_only = true,
                    .wrap = true,
                    .font_family = MONO,
                    .font_size = if (is_cupertino) 13 else 14,
                }),
            }),
            zigui.col(.{ .width = EDGE, .shrink = 0 }, &.{}),
        }),
        zigui.row(.{ .shrink = 0, .pad = .{ .px = EDGE } }, &.{
            zigui.col(.{ .grow = 1 }, &.{
                zigui.adaptive.button(.{ .label = "Copy", .style = .gray, .fill = true, .size = .large, .on_click = zigui.on(App, copy_event), .ctx = app }),
            }),
        }),
    });
}

// Put an event's data in the editor, pretty when it is JSON. Only when the page shows another
// event: reseeding resets the editor's scroll.
fn load(app: *App, key: u64, data: []const u8) void {
    if (key == detail_key and detail_editor.buf.bytes.len > 0) return;
    const src = data[0..@min(data.len, DETAIL_MAX)];
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    const json = trimmed.len > 1 and (trimmed[0] == '{' or trimmed[0] == '[') and
        std.json.validate(app.sys.gpa, trimmed) catch false;
    const want = if (json) pretty.json_len(trimmed) else src.len;
    if (app.sys.gpa.realloc(detail_mem, @max(want, 1))) |m| detail_mem = m else |_| return;
    const n = if (json) pretty.json(detail_mem, trimmed) else blk: {
        @memcpy(detail_mem[0..src.len], src);
        break :blk src.len;
    };
    detail_editor.reset(.{ .bytes = detail_mem, .len = @min(n, detail_mem.len) });
    detail_key = key;
}

fn copy_event(app: *App) void {
    zigui.set_clipboard(detail_editor.buf.slice());
    app.toast("Event copied", .success);
}
