const std = @import("std");
const zigui = @import("zigui");
const Node = zigui.Node;
const Theme = zigui.Theme;
const color_maps = @import("theme/color_maps.zig");

// The Dover mark (the bird) and the lockup (the bird with the wordmark), from the press kit's
// SVGs (dover-website site/img/press/logo), rendered to PNG at 1x, 2x and 3x the size Dover
// shows them, so each screen draws its own density. The press kit's rule picks the file: the
// on-dark one on a dark theme, the on-light one on a light theme. Decoded once at boot.

// The sizes the PNGs are rendered for, in points.
pub const MARK_SIZE: f32 = 40;
pub const LOCKUP_HEIGHT: f32 = 40;
// The lockup's width over its height, from its viewBox (307 x 100).
pub const LOCKUP_RATIO: f32 = 3.07;

const Variant = struct {
    mark: [3][]const u8,
    lockup: [3][]const u8,
};

const on_dark: Variant = .{
    .mark = .{ @embedFile("logo_mark_on_dark_1x"), @embedFile("logo_mark_on_dark_2x"), @embedFile("logo_mark_on_dark_3x") },
    .lockup = .{ @embedFile("logo_lockup_on_dark_1x"), @embedFile("logo_lockup_on_dark_2x"), @embedFile("logo_lockup_on_dark_3x") },
};
const on_light: Variant = .{
    .mark = .{ @embedFile("logo_mark_on_light_1x"), @embedFile("logo_mark_on_light_2x"), @embedFile("logo_mark_on_light_3x") },
    .lockup = .{ @embedFile("logo_lockup_on_light_1x"), @embedFile("logo_lockup_on_light_2x"), @embedFile("logo_lockup_on_light_3x") },
};

const Decoded = struct {
    mark: [3]?zigui.ImageSource = @splat(null),
    lockup: [3]?zigui.ImageSource = @splat(null),
};

var g_dark: Decoded = .{};
var g_light: Decoded = .{};

pub fn init(gpa: std.mem.Allocator) void {
    decode(gpa, on_dark, &g_dark);
    decode(gpa, on_light, &g_light);
}

fn decode(gpa: std.mem.Allocator, v: Variant, out: *Decoded) void {
    for (v.mark, &out.mark) |bytes, *slot| slot.* = zigui.ImageSource.decode(gpa, bytes) catch null;
    for (v.lockup, &out.lockup) |bytes, *slot| slot.* = zigui.ImageSource.decode(gpa, bytes) catch null;
}

fn set(slots: *[3]?zigui.ImageSource) ?zigui.ImageSet {
    const s: zigui.ImageSet = .{
        .x1 = if (slots[0]) |*p| p else null,
        .x2 = if (slots[1]) |*p| p else null,
        .x3 = if (slots[2]) |*p| p else null,
    };
    if (s.x1 == null and s.x2 == null and s.x3 == null) return null;
    return s;
}

fn decoded(t: *const Theme) *Decoded {
    return if (color_maps.is_light(t)) &g_light else &g_dark;
}

fn variant(t: *const Theme) *const Variant {
    return if (color_maps.is_light(t)) &on_light else &on_dark;
}

// An image whose texture went with the GPU device (Android drops it with the surface when Dover
// is left) is decoded again from its embedded bytes, before it is drawn.
fn keep(slots: *[3]?zigui.ImageSource, bytes: [3][]const u8) void {
    for (slots, bytes) |*slot, b| {
        const img = if (slot.*) |*p| p else continue;
        if (!img.lost()) continue;
        img.reload(b) catch {
            img.deinit();
            slot.* = null; // drawn as the fallback box from now on
        };
    }
}

// The bird alone, `size` points square.
pub fn mark(t: *const Theme, size: f32) *Node {
    std.debug.assert(size > 0);
    keep(&decoded(t).mark, variant(t).mark);
    const s = set(&decoded(t).mark) orelse return fallback(size, size);
    return zigui.col(.{ .width = size, .height = size, .shrink = 0, .cross = .center, .justify = .center }, &.{
        zigui.image_set(s, .{ .fit = .contain }),
    });
}

// The bird with the wordmark, `height` points tall.
pub fn lockup(t: *const Theme, height: f32) *Node {
    std.debug.assert(height > 0);
    const w = height * LOCKUP_RATIO;
    keep(&decoded(t).lockup, variant(t).lockup);
    const s = set(&decoded(t).lockup) orelse return fallback(w, height);
    return zigui.col(.{ .width = w, .height = height, .shrink = 0, .cross = .center, .justify = .center }, &.{
        zigui.image_set(s, .{ .fit = .contain }),
    });
}

// The bird's blue as a plain disc, drawn only if the PNGs didn't decode.
const SKY: zigui.Rgba = .{ .r = 30.0 / 255.0, .g = 111.0 / 255.0, .b = 168.0 / 255.0, .a = 1 }; // #1E6FA8

fn fallback(w: f32, h: f32) *Node {
    const d = @min(w, h);
    return zigui.row(.{ .width = w, .height = h, .shrink = 0, .cross = .center }, &.{
        zigui.col(.{ .width = d, .height = d, .radius = d / 2, .bg = SKY }, &.{}),
    });
}
