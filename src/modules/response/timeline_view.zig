const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const model = @import("../../model/root.zig");
const format = @import("format.zig");

// Where the latency went. A DevTools-style waterfall: one row per network phase,
// each bar offset by the phases before it and sized to its share of the total. Fixed
// phase colors (a data-viz convention) rather than theme colors, so the chart reads
// the same in light and dark.

const Rgba = zigui.Rgba;

const Phase = struct {
    label: []const u8,
    ns: u64,
    color: Rgba,
};

// DNS teal, TCP orange, TLS mauve, Send yellow, Wait green, Download blue, Processing grey.
const c_dns = Rgba.init(0.29, 0.72, 0.70, 1);
const c_tcp = Rgba.init(0.95, 0.62, 0.30, 1);
const c_tls = Rgba.init(0.67, 0.51, 0.92, 1);
const c_send = Rgba.init(0.90, 0.80, 0.36, 1);
const c_wait = Rgba.init(0.45, 0.78, 0.48, 1);
const c_dl = Rgba.init(0.40, 0.62, 0.95, 1);
const c_proc = Rgba.init(0.60, 0.60, 0.66, 1);
const c_script = Rgba.init(0.82, 0.48, 0.72, 1); // pre/post script (magenta), distinct from network

// The waterfall rows, header included, as a fixed-height column (no scroll/grow). Framed by the
// caller (the latency hover HUD).
pub fn content(f: *Frame, resp: *const model.ResponseRecord) *Node {
    const tm = resp.timings;
    // Processing = the wall-clock total minus the six network phases: URL parse, the one-time
    // CA-store warmup (first https request of a session), and body decompress. Shown so the
    // rows sum to the total exactly; its bar trails Download.
    const net_sum = tm.dns_ns + tm.tcp_ns + tm.tls_ns + tm.send_ns + tm.wait_ns + tm.download_ns;
    const processing: u64 = if (tm.total_ns > net_sum) tm.total_ns - net_sum else 0;
    // Pre-script bar leads (it runs before the network), post-script trails; shown only when a
    // script actually ran so an ordinary request stays six rows.
    var plist: std.ArrayList(Phase) = .empty;
    if (tm.pre_script_ns > 0) plist.append(f.arena, .{ .label = "Pre-script", .ns = tm.pre_script_ns, .color = c_script }) catch {};
    const net = [_]Phase{
        .{ .label = "DNS Lookup", .ns = tm.dns_ns, .color = c_dns },
        .{ .label = "TCP Connect", .ns = tm.tcp_ns, .color = c_tcp },
        .{ .label = "TLS Handshake", .ns = tm.tls_ns, .color = c_tls },
        .{ .label = "Send", .ns = tm.send_ns, .color = c_send },
        .{ .label = "Wait (TTFB)", .ns = tm.wait_ns, .color = c_wait },
        .{ .label = "Download", .ns = tm.download_ns, .color = c_dl },
        .{ .label = "Processing", .ns = processing, .color = c_proc },
    };
    for (net) |p| plist.append(f.arena, p) catch {};
    if (tm.post_script_ns > 0) plist.append(f.arena, .{ .label = "Post-script", .ns = tm.post_script_ns, .color = c_script }) catch {};
    const phases = plist.items;

    var total: u64 = 0;
    for (phases) |p| total += p.ns;
    if (total == 0) {
        return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center }, &.{
            zigui.text("No timing data for this response.", .{ .size = 13, .muted = true }),
        });
    }

    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, header(f, resp)) catch {};
    rows.append(f.arena, zigui.col(.{ .height = 6 }, &.{})) catch {};
    var offset: u64 = 0;
    for (phases) |p| {
        rows.append(f.arena, row(f, p, offset, total)) catch {};
        offset += p.ns;
    }

    return zigui.col(.{ .gap = .{ .px = 4 } }, rows.toOwnedSlice(f.arena) catch &.{});
}

// Total uses the same value + formatter as the status bar duration, so they never disagree.
fn header(f: *Frame, resp: *const model.ResponseRecord) *Node {
    const t = f.theme;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.text("Total", .{ .size = 13, .weight = .semi_bold }),
        zigui.spacer(),
        zigui.text(format.duration(f.arena, resp.duration_ms), .{ .size = 13, .weight = .semi_bold, .color = t.foreground }),
    });
}

fn row(f: *Frame, p: Phase, offset: u64, total: u64) *Node {
    const t = f.theme;
    return zigui.row(.{ .height = 26, .cross = .center, .gap = .{ .px = 10 } }, &.{
        zigui.col(.{ .width = 10, .height = 10, .radius = 2, .bg = p.color }, &.{}),
        zigui.row(.{ .width = 108 }, &.{
            zigui.text(p.label, .{ .size = 12, .color = t.foreground }),
        }),
        track(f, p, offset, total),
        zigui.row(.{ .width = 76, .justify = .flex_end }, &.{
            zigui.text(fmt_ns(f.arena, p.ns), .{ .size = 12, .muted = true }),
        }),
    });
}

// The waterfall lane: an empty lead sized to this phase's start offset, then the bar.
// Grow weights are the raw nanosecond spans, so every row shares one time axis.
fn track(f: *Frame, p: Phase, offset: u64, total: u64) *Node {
    var lane: std.ArrayList(*Node) = .empty;
    if (offset > 0) lane.append(f.arena, zigui.col(.{ .grow = @floatFromInt(offset) }, &.{})) catch {};
    if (p.ns > 0) {
        lane.append(f.arena, zigui.col(.{ .grow = @floatFromInt(p.ns), .height = 10, .radius = 3, .bg = p.color }, &.{})) catch {};
    }
    const rest = total - offset - p.ns;
    if (rest > 0) lane.append(f.arena, zigui.col(.{ .grow = @floatFromInt(rest) }, &.{})) catch {};
    return zigui.row(.{ .grow = 1, .cross = .center }, lane.toOwnedSlice(f.arena) catch &.{});
}

fn fmt_ns(a: std.mem.Allocator, ns: u64) []const u8 {
    const us = @as(f64, @floatFromInt(ns)) / 1000.0;
    if (us < 1000) return std.fmt.allocPrint(a, "{d:.0} \u{00b5}s", .{us}) catch "";
    const ms = us / 1000.0;
    if (ms < 1000) {
        if (ms < 10) return std.fmt.allocPrint(a, "{d:.2} ms", .{ms}) catch "";
        return std.fmt.allocPrint(a, "{d:.0} ms", .{ms}) catch "";
    }
    return std.fmt.allocPrint(a, "{d:.2} s", .{ms / 1000.0}) catch "";
}
