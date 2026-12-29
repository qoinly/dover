const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Rgba = zigui.Rgba;
const App = @import("../../app.zig").App;
const sse = @import("../../net/sse.zig");
const response_panel = @import("response_panel.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const fonts = @import("../../core/theme/fonts.zig");

// The response pane for a live Server-Sent Events stream: a stats bar (status + connection time +
// event count/rate + last-event age, with Disconnect while live) over a scrolling list of event
// cards. Each card is type-colored; JSON data is pretty-printed and syntax-highlighted, plain data
// shown as-is. The stream is snapshotted under its lock each frame; a redraw is requested while
// live so events appear without input, and the list auto-tails to the newest.

const MONO = fonts.mono;
// The GPU glyph buffer is a fixed per-frame budget (~4096 sprites, app-wide), so the list stays
// compact: only the newest event pretty-prints its JSON; older ones show a one-line preview, and
// only the last RENDER_CAP are drawn (the tail; the rest stay counted in the buffer).
const RENDER_CAP = 18; // event cards drawn (the tail); the buffer keeps far more
const JSON_LINE_CAP = 40; // pretty-JSON lines for the newest event
// The newest event's data copied each redraw: its pretty JSON stops at JSON_LINE_CAP lines.
const NEWEST_MAX = 64 * 1024;
const PREVIEW_CHARS = 64; // hard cap on the compact preview: glyphs are shaped even when clipped

pub fn view(f: *Frame, app: *App, stream: *sse.SseStream) *Node {
    const t = f.theme;
    const phase = stream.get_phase();
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(app.sys.io, .real).nanoseconds, std.time.ns_per_ms));
    if (phase == .connecting or phase == .streaming) {
        zigui.request_redraw_after(0.25); // seconds
        app.response_scroll.y = std.math.floatMax(f32); // tail: pin to the newest while live
    }
    // Copies only what it draws: a line of each older event, the newest one's pretty JSON.
    const snap = stream.snapshot_tail(f.arena, RENDER_CAP, PREVIEW_CHARS * 4, NEWEST_MAX);
    return zigui.col(.{ .grow = 1, .bg = t.background }, &.{
        stats(f, stream, phase, snap, now_ms),
        divider(t),
        body(f, app, stream, phase, snap, now_ms),
    });
}

fn stats(f: *Frame, stream: *sse.SseStream, phase: sse.SseStream.Phase, snap: sse.SseStream.Snapshot, now_ms: i64) *Node {
    const t = f.theme;
    const accent = phase_color(t, phase);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, dot(accent)) catch {};
    kids.append(f.arena, zigui.text(phase_label(phase), .{ .size = 12, .weight = .semi_bold, .color = accent })) catch {};
    if (stream.status_code != 0) kids.append(f.arena, sep_text(std.fmt.allocPrint(f.arena, "{d}", .{stream.status_code}) catch "")) catch {};

    // Connection time (grows while live).
    const end_ms = if (phase == .streaming or phase == .connecting) now_ms else last_event_ms(snap, stream.started_ms);
    const dur_ms = if (stream.started_ms > 0) end_ms - stream.started_ms else 0;
    kids.append(f.arena, metric(f, .clock, duration(f.arena, dur_ms))) catch {};
    kids.append(f.arena, metric(f, .bolt, std.fmt.allocPrint(f.arena, "{d} event{s}", .{ snap.total, if (snap.total == 1) "" else "s" }) catch "")) catch {};
    // Rate over the span events arrived in (start to last event), not the live clock: now_ms
    // would make it drift and jitter every frame. This way it changes only on a new event.
    const span_ms = last_event_ms(snap, stream.started_ms) - stream.started_ms;
    if (span_ms > 900 and snap.total > 1) {
        const rate = @as(f64, @floatFromInt(snap.total)) / (@as(f64, @floatFromInt(span_ms)) / 1000.0);
        kids.append(f.arena, metric(f, null, std.fmt.allocPrint(f.arena, "{d:.2}/s", .{rate}) catch "")) catch {};
    }
    if (snap.events.len > 0) {
        const last = snap.events[snap.events.len - 1].at_ms;
        kids.append(f.arena, metric(f, null, std.fmt.allocPrint(f.arena, "last {s}", .{ago(f.arena, now_ms - last)}) catch "")) catch {};
    }

    kids.append(f.arena, zigui.row(.{ .grow = 1 }, &.{})) catch {};
    if (phase == .connecting or phase == .streaming) {
        kids.append(f.arena, disconnect_btn(t, stream)) catch {};
    }
    return zigui.row(.{ .height = 42, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 10 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn body(f: *Frame, app: *App, stream: *sse.SseStream, phase: sse.SseStream.Phase, snap: sse.SseStream.Snapshot, now_ms: i64) *Node {
    const t = f.theme;
    if (phase == .failed) {
        const hint = response_panel.error_hint(stream.err);
        const head = zigui.text("Stream failed", .{ .size = 13, .weight = .semi_bold, .color = color_maps.status_color(500, t) });
        const why = zigui.text(stream.err, .{ .size = 12, .muted = true });
        const all = [_]*Node{ head, why, zigui.text(hint, .{ .size = 12, .muted = true }) };
        const kids = f.arena.dupe(*Node, all[0..if (hint.len == 0) 2 else 3]) catch &.{};
        return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .pad = .{ .px = 24 }, .gap = .{ .px = 6 } }, kids);
    }
    if (snap.events.len == 0) {
        const ws = app.editors.protocol == .websocket;
        const msg = if (phase == .connecting)
            (if (ws) "Connecting…" else "Connecting to the event stream…")
        else
            (if (ws) "Waiting for messages…" else "Waiting for events…");
        return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .gap = .{ .px = 8 } }, &.{
            zigui.icon(.wifi, .{ .size = 22, .color = t.muted_foreground }),
            zigui.text(msg, .{ .size = 13, .muted = true }),
        });
    }
    var rows: std.ArrayList(*Node) = .empty;
    const start = snap.kept - snap.events.len;
    const hidden = snap.dropped + start;
    if (hidden > 0) rows.append(f.arena, zigui.row(.{ .pad = .{ .px = 14 }, .height = 26, .cross = .center }, &.{
        zigui.text(std.fmt.allocPrint(f.arena, "… {d} earlier events", .{hidden}) catch "", .{ .size = 11, .muted = true }),
    })) catch {};
    for (snap.events, start..) |ev, i| {
        const newest = i + 1 == snap.kept; // only the tail event pretty-prints; the rest are compact
        rows.append(f.arena, card(f, ev, i + 1, now_ms, newest)) catch {};
    }
    // A flex container caps at 128 children (zigui), so group the cards into sub-columns.
    const content = zigui.col(.{ .pad = .{ .px = 10 }, .gap = .{ .px = 8 } }, chunked(f, rows.items, 100));
    return zigui.scroll(&app.response_scroll, .{ .grow = 1 }, content);
}

// Wrap `items` in sub-columns of at most `size`, so no single flex container exceeds the limit.
fn chunked(f: *Frame, items: []const *Node, size: usize) []const *Node {
    if (items.len <= size) return f.arena.dupe(*Node, items) catch &.{};
    var groups: std.ArrayList(*Node) = .empty;
    var i: usize = 0;
    while (i < items.len) : (i += size) {
        const end = @min(i + size, items.len);
        groups.append(f.arena, zigui.col(.{ .gap = .{ .px = 8 } }, items[i..end])) catch {};
    }
    return groups.toOwnedSlice(f.arena) catch &.{};
}

fn card(f: *Frame, ev: sse.Event, seq: usize, now_ms: i64, pretty: bool) *Node {
    const t = f.theme;
    const accent = type_color(t, ev.event);
    var head: std.ArrayList(*Node) = .empty;
    head.append(f.arena, zigui.text(std.fmt.allocPrint(f.arena, "#{d}", .{seq}) catch "", .{ .size = 11, .font_family = MONO, .color = t.muted_foreground })) catch {};
    head.append(f.arena, pill(f, ev.event, accent)) catch {};
    if (ev.id.len > 0) head.append(f.arena, zigui.text(std.fmt.allocPrint(f.arena, "id {s}", .{ev.id}) catch "", .{ .size = 11, .muted = true })) catch {};
    head.append(f.arena, zigui.row(.{ .grow = 1 }, &.{})) catch {};
    head.append(f.arena, zigui.text(std.fmt.allocPrint(f.arena, "{s}  ·  {s}", .{ ago(f.arena, now_ms - ev.at_ms), clock(f.arena, ev.at_ms) }) catch "", .{ .size = 11, .font_family = MONO, .color = t.muted_foreground })) catch {};

    return zigui.row(.{ .radius = 7, .bg = zigui.mix(t.background, t.muted, 0.35) }, &.{
        zigui.col(.{ .width = 3, .bg = accent }, &.{}), // left accent stripe
        zigui.col(.{ .grow = 1, .pad = .{ .px = 10 }, .gap = .{ .px = 6 } }, &.{
            zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, head.toOwnedSlice(f.arena) catch &.{}),
            if (pretty) data_node(f, ev.data) else compact_preview(f, ev.data),
        }),
    });
}

// A single collapsed line of the data (whitespace squeezed, truncated) for the older events, so the
// list stays glyph-light. JSON keeps its shape but on one line.
fn compact_preview(f: *Frame, data: []const u8) *Node {
    var buf: std.ArrayList(u8) = .empty;
    var prev_space = false;
    for (data) |c| {
        const ws = c == ' ' or c == '\t' or c == '\n' or c == '\r';
        if (ws) {
            if (!prev_space and buf.items.len > 0) buf.append(f.arena, ' ') catch {};
            prev_space = true;
        } else {
            buf.append(f.arena, c) catch {};
            prev_space = false;
        }
        if (buf.items.len >= PREVIEW_CHARS) break;
    }
    const truncated = data.len > buf.items.len;
    const s = if (truncated) std.fmt.allocPrint(f.arena, "{s}…", .{buf.items}) catch buf.items else buf.items;
    return zigui.text(s, .{ .size = 12, .font_family = MONO, .color = f.theme.muted_foreground });
}

// JSON data pretty-printed and highlighted; anything else as plain mono text.
fn data_node(f: *Frame, data: []const u8) *Node {
    const trimmed = std.mem.trim(u8, data, " \t\r\n");
    if (trimmed.len > 1 and (trimmed[0] == '{' or trimmed[0] == '[')) {
        if (std.json.parseFromSliceLeaky(std.json.Value, f.arena, trimmed, .{}) catch null) |v| {
            var lines: std.ArrayList(*Node) = .empty;
            json_lines(f, &lines, v, 0, null, "");
            var out = lines.items;
            if (out.len > JSON_LINE_CAP) { // bound the flex-children + glyph budget
                out = out[0..JSON_LINE_CAP];
                out[JSON_LINE_CAP - 1] = zigui.text("…", .{ .size = JSIZE, .font_family = MONO, .color = f.theme.muted_foreground });
            }
            return zigui.col(.{ .gap = .{ .px = 1 } }, out);
        }
    }
    return zigui.text(data, .{ .size = 12.5, .font_family = MONO, .color = f.theme.foreground });
}

// A compact colored JSON renderer, display only.

const JSIZE = 12.5;
const INDENT_PX: f32 = 14;

fn json_lines(f: *Frame, lines: *std.ArrayList(*Node), v: std.json.Value, indent: usize, prefix: ?*Node, trailing: []const u8) void {
    switch (v) {
        .object => |o| {
            if (o.count() == 0) return lines.append(f.arena, jrow(f, indent, &.{ prefix, punct(f, "{}"), punct(f, trailing) })) catch {};
            lines.append(f.arena, jrow(f, indent, &.{ prefix, punct(f, "{") })) catch {};
            var i: usize = 0;
            var it = o.iterator();
            while (it.next()) |kv| : (i += 1) {
                json_lines(f, lines, kv.value_ptr.*, indent + 1, jkey(f, kv.key_ptr.*), if (i + 1 < o.count()) "," else "");
            }
            lines.append(f.arena, jrow(f, indent, &.{ punct(f, "}"), punct(f, trailing) })) catch {};
        },
        .array => |arr| {
            if (arr.items.len == 0) return lines.append(f.arena, jrow(f, indent, &.{ prefix, punct(f, "[]"), punct(f, trailing) })) catch {};
            lines.append(f.arena, jrow(f, indent, &.{ prefix, punct(f, "[") })) catch {};
            for (arr.items, 0..) |item, i| json_lines(f, lines, item, indent + 1, null, if (i + 1 < arr.items.len) "," else "");
            lines.append(f.arena, jrow(f, indent, &.{ punct(f, "]"), punct(f, trailing) })) catch {};
        },
        else => lines.append(f.arena, jrow(f, indent, &.{ prefix, scalar(f, v), punct(f, trailing) })) catch {},
    }
}

fn jrow(f: *Frame, indent: usize, kids: []const ?*Node) *Node {
    var out: std.ArrayList(*Node) = .empty;
    if (indent > 0) out.append(f.arena, zigui.col(.{ .width = @as(f32, @floatFromInt(indent)) * INDENT_PX }, &.{})) catch {};
    for (kids) |k| if (k) |n| out.append(f.arena, n) catch {};
    return zigui.row(.{ .cross = .center }, out.toOwnedSlice(f.arena) catch &.{});
}

fn jkey(f: *Frame, key: []const u8) *Node {
    const t = f.theme;
    return zigui.row(.{ .cross = .center }, &.{
        zigui.text(std.fmt.allocPrint(f.arena, "\"{s}\"", .{key}) catch key, .{ .size = JSIZE, .font_family = MONO, .color = color_maps.json_key(t) }),
        zigui.text(": ", .{ .size = JSIZE, .font_family = MONO, .color = t.muted_foreground }),
    });
}

fn punct(f: *Frame, s: []const u8) ?*Node {
    if (s.len == 0) return null;
    return zigui.text(s, .{ .size = JSIZE, .font_family = MONO, .color = f.theme.muted_foreground });
}

fn scalar(f: *Frame, v: std.json.Value) *Node {
    const t = f.theme;
    const d: struct { s: []const u8, c: Rgba } = switch (v) {
        .null => .{ .s = "null", .c = t.muted_foreground },
        .bool => |b| .{ .s = if (b) "true" else "false", .c = color_maps.json_boolean(t) },
        .integer => |n| .{ .s = std.fmt.allocPrint(f.arena, "{d}", .{n}) catch "0", .c = color_maps.json_number(t) },
        .float => |x| .{ .s = std.fmt.allocPrint(f.arena, "{d}", .{x}) catch "0", .c = color_maps.json_number(t) },
        .number_string => |s| .{ .s = s, .c = color_maps.json_number(t) },
        .string => |s| .{ .s = std.fmt.allocPrint(f.arena, "\"{s}\"", .{s}) catch s, .c = color_maps.json_string(t) },
        else => .{ .s = "…", .c = t.muted_foreground },
    };
    return zigui.text(d.s, .{ .size = JSIZE, .font_family = MONO, .color = d.c });
}

fn disconnect_btn(t: *const zigui.Theme, stream: *sse.SseStream) *Node {
    return zigui.row(.{
        .radius = 6,
        .height = 26,
        .pad = .{ .px = 10 },
        .cross = .center,
        .gap = .{ .px = 5 },
        .bg = zigui.mix(t.background, t.muted, 0.5),
        .hover_bg = zigui.mix(t.background, t.muted, 0.85),
        .on_click = stop_clicked,
        .click_ctx = stream,
    }, &.{
        zigui.icon(.close, .{ .size = 12, .color = t.foreground }),
        zigui.text("Disconnect", .{ .size = 12, .weight = .medium }),
    });
}

fn stop_clicked(ctx: ?*anyopaque) void {
    const s: *sse.SseStream = @ptrCast(@alignCast(ctx orelse return));
    s.stop();
}

fn pill(f: *Frame, label: []const u8, accent: Rgba) *Node {
    return zigui.row(.{ .radius = 4, .pad = .{ .px = 6 }, .bg = zigui.mix(f.theme.background, accent, 0.2) }, &.{
        zigui.text(label, .{ .size = 11, .weight = .semi_bold, .color = accent }),
    });
}

fn metric(f: *Frame, ic: ?zigui.Icon, txt: []const u8) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    if (ic) |i| kids.append(f.arena, zigui.icon(i, .{ .size = 12, .color = t.muted_foreground })) catch {};
    kids.append(f.arena, zigui.text(txt, .{ .size = 12, .muted = true })) catch {};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 4 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn sep_text(txt: []const u8) *Node {
    return zigui.text(txt, .{ .size = 12, .muted = true, .font_family = MONO });
}

pub fn phase_color(t: *const zigui.Theme, p: sse.SseStream.Phase) Rgba {
    return switch (p) {
        .connecting => color_maps.warn(t),
        .streaming => color_maps.status_color(200, t),
        .done => t.muted_foreground,
        .failed => color_maps.status_color(500, t),
    };
}
pub fn phase_label(p: sse.SseStream.Phase) []const u8 {
    return switch (p) {
        .connecting => "Connecting",
        .streaming => "Connected",
        .done => "Disconnected",
        .failed => "Failed",
    };
}

// A stable-ish color per event type so different event kinds read distinctly.
pub fn type_color(t: *const zigui.Theme, name: []const u8) Rgba {
    const palette = [_]Rgba{ t.primary, color_maps.info(t), color_maps.warn(t), color_maps.variant(t), color_maps.status_color(200, t) };
    var h: usize = 5381;
    for (name) |c| h = h *% 33 +% c;
    return palette[h % palette.len];
}

fn last_event_ms(snap: sse.SseStream.Snapshot, fallback: i64) i64 {
    return if (snap.events.len > 0) snap.events[snap.events.len - 1].at_ms else fallback;
}

pub fn duration(arena: std.mem.Allocator, ms: i64) []const u8 {
    const s: u64 = @intCast(@max(ms, 0) / 1000);
    if (s >= 3600) return std.fmt.allocPrint(arena, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, (s % 3600) / 60, s % 60 }) catch "";
    return std.fmt.allocPrint(arena, "{d}:{d:0>2}", .{ s / 60, s % 60 }) catch "";
}

pub fn ago(arena: std.mem.Allocator, delta_ms: i64) []const u8 {
    const s: u64 = @intCast(@max(delta_ms, 0) / 1000);
    if (s == 0) return "now";
    if (s < 60) return std.fmt.allocPrint(arena, "{d}s ago", .{s}) catch "";
    if (s < 3600) return std.fmt.allocPrint(arena, "{d}m ago", .{s / 60}) catch "";
    return std.fmt.allocPrint(arena, "{d}h ago", .{s / 3600}) catch "";
}

pub fn clock(arena: std.mem.Allocator, ms: i64) []const u8 {
    const secs: u64 = @intCast(@mod(@divTrunc(ms, 1000), 86400));
    return std.fmt.allocPrint(arena, "{d:0>2}:{d:0>2}:{d:0>2}", .{ secs / 3600, (secs % 3600) / 60, secs % 60 }) catch "";
}

fn dot(color: Rgba) *Node {
    return zigui.col(.{ .width = 8, .height = 8, .radius = 4, .bg = color }, &.{});
}
fn divider(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .bg = t.border }, &.{});
}
