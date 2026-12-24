const std = @import("std");
const zigui = @import("zigui");
const Rgba = zigui.Rgba;
const resolver = @import("../../core/theme/resolver.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const ThemeSpec = @import("../../core/theme/spec.zig").ThemeSpec;

// A screenshot's colors, made from one of Dover's themes (from_spec).

pub const Theme = struct {
    label: []const u8,
    backdrop: Rgba,
    backdrop_to: Rgba,
    window_bg: Rgba,
    window_border: Rgba,
    chrome_bg: Rgba,
    chrome_border: Rgba,
    url_bar_bg: Rgba,
    url_bar_text: Rgba,
    pill_text: Rgba,
    body_bg: Rgba,
    body_text: Rgba,
    watermark_text: Rgba,
    key: Rgba,
    string: Rgba,
    number: Rgba,
    boolean: Rgba,
    nul: Rgba,
    punct: Rgba,
};

fn hex(v: u32) Rgba {
    return Rgba.from_hex(v);
}

// The themes on offer are Dover's own, built in and installed: a screenshot looks like the app.
pub fn count() usize {
    return resolver.available().len;
}

pub fn name(i: usize) []const u8 {
    const all = resolver.available();
    return all[@min(i, all.len - 1)].name;
}

pub fn at(i: usize) Theme {
    const all = resolver.available();
    return from_spec(all[@min(i, all.len - 1)]);
}

pub fn is_dark(i: usize) bool {
    const all = resolver.available();
    return all[@min(i, all.len - 1)].appearance == .dark;
}

// The quick picks, best first: the chosen theme, then the others of its kind (dark or light) in
// list order, then the rest. Fills `out` and returns how many it holds.
pub fn picks(chosen: usize, out: []usize) usize {
    const n = count();
    std.debug.assert(out.len > 0 and chosen < n);
    var k: usize = 0;
    out[k] = chosen;
    k += 1;
    const dark = is_dark(chosen);
    for (0..2) |pass| for (0..n) |i| {
        if (k == out.len) return k;
        if (i == chosen or (is_dark(i) == dark) != (pass == 0)) continue;
        out[k] = i;
        k += 1;
    };
    return k;
}

// Where a theme id sits in the list, or 0 when it isn't there.
pub fn index_of(id: []const u8) usize {
    for (resolver.available(), 0..) |spec, i| if (std.mem.eql(u8, spec.id, id)) return i;
    return 0;
}

// A screenshot palette from an app theme: its surfaces and text, and the JSON hues the response
// panel uses on it (the theme's own accents when it ships them).
pub fn from_spec(spec: ThemeSpec) Theme {
    const t = spec.to_theme();
    const light = color_maps.is_light(&t);
    const a = spec.accents;
    const sunk = color_maps.sunken(&t);
    return .{
        .label = spec.name,
        .backdrop = t.background,
        .backdrop_to = t.primary,
        .window_bg = t.background,
        .window_border = t.border,
        .chrome_bg = sunk,
        .chrome_border = t.border,
        .url_bar_bg = zigui.mix(sunk, t.border, 0.35),
        .url_bar_text = t.foreground,
        .pill_text = if (light) hex(0xFFFFFF) else t.background,
        .body_bg = t.background,
        .body_text = t.foreground,
        .watermark_text = t.muted_foreground,
        .key = if (a) |x| hex(x.blue) else color_maps.json_key(&t),
        .string = if (a) |x| hex(x.green) else color_maps.json_string(&t),
        .number = if (a) |x| hex(x.peach) else color_maps.json_number(&t),
        .boolean = if (a) |x| hex(x.mauve) else color_maps.json_boolean(&t),
        .nul = t.muted_foreground,
        .punct = t.muted_foreground,
    };
}

pub fn method_color(method: []const u8) Rgba {
    if (std.mem.eql(u8, method, "GET")) return hex(0x10B981);
    if (std.mem.eql(u8, method, "POST")) return hex(0xF59E0B);
    if (std.mem.eql(u8, method, "PUT")) return hex(0x3B82F6);
    if (std.mem.eql(u8, method, "PATCH")) return hex(0x8B5CF6);
    if (std.mem.eql(u8, method, "DELETE")) return hex(0xEF4444);
    return hex(0x64748B);
}

pub fn status_color(status: u16) Rgba {
    if (status >= 200 and status < 300) return hex(0x10B981);
    if (status >= 300 and status < 400) return hex(0x3B82F6);
    if (status >= 400 and status < 500) return hex(0xF59E0B);
    if (status >= 500) return hex(0xEF4444);
    return hex(0x64748B);
}

test "every built-in theme is on offer, named as in Settings, with its own surfaces" {
    try std.testing.expect(count() >= resolver.builtins().len);
    for (resolver.builtins(), 0..) |spec, i| {
        const th = at(index_of(spec.id));
        try std.testing.expectEqual(i, index_of(spec.id));
        try std.testing.expectEqualStrings(spec.name, th.label);
        try std.testing.expectEqual(hex(spec.colors.background).r, th.window_bg.r);
        try std.testing.expectEqual(hex(spec.colors.foreground).g, th.body_text.g);
    }
    try std.testing.expectEqual(@as(usize, 0), index_of("not-a-theme"));
}

test "quick picks lead with the chosen theme, then its kind, then the rest, each once" {
    var out: [64]usize = undefined;
    const n = count();
    const dl = index_of("dover-light");
    const got = picks(dl, out[0..@min(n, out.len)]);
    try std.testing.expectEqual(@min(n, out.len), got);
    try std.testing.expectEqual(dl, out[0]);
    var light_done = false;
    for (out[1..got]) |i| {
        try std.testing.expect(i != dl);
        if (!is_dark(i)) try std.testing.expect(!light_done) else light_done = true;
    }
    try std.testing.expectEqual(@as(usize, 1), picks(dl, out[0..1]));
}
