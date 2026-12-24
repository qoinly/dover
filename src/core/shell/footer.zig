const std = @import("std");
const zigui = @import("zigui");
const build_options = @import("build_options");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const metrics = @import("../../platform/metrics.zig");
const addon = @import("addon");

const version_label = @import("../version_label.zig")
    .label(build_options.version, build_options.build);
const SAMPLE_INTERVAL: f64 = 1.0; // seconds between metric re-reads
// A smaller move keeps the shown values: an idle window then records the same picture and
// zigui does not submit the frame, so the GPU stays idle and its driver releases memory.
const RSS_STEP_BYTES: u64 = 1024 * 1024;
const CPU_STEP_PERCENT: f32 = 0.5;

// The footer band height; the hud reserves it so toasts float above the footer.
pub const HEIGHT: f32 = 24;

// The status bar: process memory and CPU on the left; console, help and the version on the
// right. The meter re-samples once per SAMPLE_INTERVAL.
pub fn view(f: *Frame, app: *App) *Node {
    if (app.meter_last_t < 0 or f.time - app.meter_last_t >= SAMPLE_INTERVAL) {
        const fresh = app.meter.sample(f.time);
        if (app.meter_last_t < 0 or meter_moved(app.meter_sample, fresh)) {
            app.meter_sample = fresh;
        }
        app.meter_last_t = f.time;
    }
    // Wake once per interval rather than every vsync, and not at all while the window is
    // hidden, so an occluded app stops drawing; the shell renders once on reveal.
    if (!zigui.window_occluded()) zigui.request_redraw_after(SAMPLE_INTERVAL);

    const t = f.theme;
    const bar = zigui.mix(t.background, t.muted, 0.5);
    return zigui.row(.{
        .height = HEIGHT,
        .bg = bar,
        .pad = .{ .px = 12 },
        .cross = .center,
        .justify = .space_between,
    }, &.{
        resources(f, app),
        actions(f, app),
    });
}

fn resources(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const s = app.meter_sample;
    // s.cpu_percent is raw per-core (top-style, up to ncores*100%). In normalized mode divide by the
    // core count for a btop/htop-style share of the whole machine. The bar tracks the shown value.
    const cpu = displayed_cpu(app, s.cpu_percent);
    const cpu_txt = std.fmt.allocPrint(f.arena, "{d:.1}%", .{cpu}) catch "-";
    return zigui.row(.{ .gap = .{ .px = 14 }, .cross = .center }, &.{
        metric(f, "RSS", humanize_bytes(f.arena, s.rss_bytes)),
        zigui.row(.{ .gap = .{ .px = 6 }, .cross = .center }, &.{
            zigui.text("CPU", .{ .size = 10, .weight = .semi_bold, .color = t.muted_foreground }),
            zigui.col(.{ .width = 44 }, &.{zigui.progress(cpu_fraction(cpu), 4)}),
            zigui.text(cpu_txt, .{ .size = 11, .color = t.foreground }),
        }),
    });
}

fn meter_moved(shown: metrics.Sample, fresh: metrics.Sample) bool {
    const rss_high = @max(fresh.rss_bytes, shown.rss_bytes);
    const rss_step = rss_high - @min(fresh.rss_bytes, shown.rss_bytes);
    if (rss_step >= RSS_STEP_BYTES) return true;
    // A meter left at 0.4% after work winds down would read busy for the whole idle spell.
    if (fresh.cpu_percent < 0.05 and shown.cpu_percent >= 0.05) return true;
    return @abs(fresh.cpu_percent - shown.cpu_percent) >= CPU_STEP_PERCENT;
}

fn displayed_cpu(app: *App, raw_percent: f32) f32 {
    if (!app.settings.cpu_normalized) return raw_percent;
    const ncores: f32 = @floatFromInt(metrics.cpu_count());
    return raw_percent / ncores;
}

fn cpu_fraction(percent: f32) f32 {
    return std.math.clamp(percent / 100.0, 0, 1);
}

fn metric(f: *Frame, label: []const u8, value: []const u8) *Node {
    const t = f.theme;
    return zigui.row(.{ .gap = .{ .px = 5 }, .cross = .center }, &.{
        zigui.text(label, .{ .size = 10, .weight = .semi_bold, .color = t.muted_foreground }),
        zigui.text(value, .{ .size = 11, .color = t.foreground }),
    });
}

fn actions(f: *Frame, app: *App) *Node {
    const t = f.theme;
    // The edition badge (the addon's edition word): a click opens About.
    return zigui.row(.{ .gap = .{ .px = 8 }, .cross = .center }, &.{
        zigui.row(.{ .pad = .{ .px = 5 }, .radius = 4, .hover_bg = t.accent, .cross = .center, .on_click = zigui.on(App, open_about), .click_ctx = app }, &.{
            zigui.text(addon.edition(app), .{ .size = 11, .weight = .medium, .color = t.muted_foreground }),
        }),
        zigui.text(version_label, .{ .size = 11, .color = t.muted_foreground }),
    });
}

fn open_about(app: *App) void {
    app.settings.open = true;
    app.settings.section = .about;
}

fn humanize_bytes(arena: std.mem.Allocator, n: u64) []const u8 {
    const kb = 1024.0;
    const mb = kb * 1024.0;
    const gb = mb * 1024.0;
    const v: f64 = @floatFromInt(n);
    if (v >= gb) return std.fmt.allocPrint(arena, "{d:.1} GB", .{v / gb}) catch "-";
    if (v >= mb) return std.fmt.allocPrint(arena, "{d:.0} MB", .{v / mb}) catch "-";
    return std.fmt.allocPrint(arena, "{d:.0} KB", .{v / kb}) catch "-";
}
