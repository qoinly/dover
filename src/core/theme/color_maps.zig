const zigui = @import("zigui");
const Rgba = zigui.Rgba;
const Method = @import("../../model/method.zig").Method;
const resolver = @import("resolver.zig");

// Method and status hues: Catppuccin Mocha on dark themes, Tailwind 600 on light ones. The ramp
// follows the theme's background luminance, so no appearance flag reaches the call sites.

// Dark accents (Catppuccin Mocha).
const d_green = Rgba.from_hex(0xa6e3a1);
const d_peach = Rgba.from_hex(0xfab387);
const d_blue = Rgba.from_hex(0x89b4fa);
const d_mauve = Rgba.from_hex(0xcba6f7);
const d_red = Rgba.from_hex(0xf38ba8);
const d_sky = Rgba.from_hex(0x89dceb);
const d_pink = Rgba.from_hex(0xf5c2e7);
const d_yellow = Rgba.from_hex(0xf9e2af);

// Light accents (Tailwind 600).
const l_get = Rgba.from_hex(0x009966); // emerald
const l_post = Rgba.from_hex(0xe17100); // amber
const l_put = Rgba.from_hex(0x155dfc); // blue
const l_patch = Rgba.from_hex(0x7f22fe); // violet
const l_delete = Rgba.from_hex(0xec003f); // rose
const l_head = Rgba.from_hex(0x0092b8); // cyan
const l_options = Rgba.from_hex(0xc800de); // fuchsia

// Decorative glyph hues (Settings row icons, workspace avatars): the active theme's own
// palette when it ships one, else a ramp with a twin that stays legible on a light surface.
pub const Hue = enum { mauve, blue, sky, green, peach, red };
pub fn hue(theme: *const zigui.Theme, h: Hue) Rgba {
    if (resolver.accents_of(theme)) |a| return Rgba.from_hex(switch (h) {
        .mauve => a.mauve,
        .blue => a.blue,
        .sky => a.sky,
        .green => a.green,
        .peach => a.peach,
        .red => a.red,
    });
    const light = is_light(theme);
    return switch (h) {
        .mauve => if (light) l_patch else d_mauve,
        .blue => if (light) l_put else d_blue,
        .sky => if (light) l_head else d_sky,
        .green => if (light) l_get else d_green,
        .peach => if (light) l_post else d_peach,
        .red => if (light) l_delete else d_red,
    };
}

pub fn is_light(theme: *const zigui.Theme) bool {
    const bg = theme.background;
    return (0.299 * bg.r + 0.587 * bg.g + 0.114 * bg.b) > 0.5;
}

pub fn method_color(m: Method, theme: *const zigui.Theme) Rgba {
    if (is_light(theme)) return switch (m) {
        .GET => l_get,
        .POST => l_post,
        .PUT => l_put,
        .PATCH => l_patch,
        .DELETE => l_delete,
        .HEAD => l_head,
        .OPTIONS => l_options,
    };
    return switch (m) {
        .GET => d_green,
        .POST => d_peach,
        .PUT => d_blue,
        .PATCH => d_mauve,
        .DELETE => d_red,
        .HEAD => d_sky,
        .OPTIONS => d_pink,
    };
}

// Semantic accents used by console levels / decorative dots (info = blue, warn =
// amber). success/error already have theme tokens (theme.success/destructive);
// use those directly; these two don't.
pub fn info(theme: *const zigui.Theme) Rgba {
    return if (is_light(theme)) l_put else d_blue;
}
pub fn warn(theme: *const zigui.Theme) Rgba {
    return if (is_light(theme)) l_post else d_peach;
}

// The variant identity accent (amber), for the send-time variant chip + picker.
pub fn variant(theme: *const zigui.Theme) Rgba {
    return if (is_light(theme)) l_post else d_peach;
}

// gRPC call-type badge accent (violet), distinct from the HTTP method hues.
pub fn grpc(theme: *const zigui.Theme) Rgba {
    return if (is_light(theme)) l_patch else d_mauve;
}

// JSON value hues, matching the request-body editor's palette so request and response read alike:
// keys blue, strings green, numbers peach, booleans/null mauve. null keeps a muted token (absence).
pub fn json_key(theme: *const zigui.Theme) Rgba {
    return if (is_light(theme)) l_put else d_blue;
}
pub fn json_string(theme: *const zigui.Theme) Rgba {
    return if (is_light(theme)) l_get else d_green;
}
pub fn json_number(theme: *const zigui.Theme) Rgba {
    return if (is_light(theme)) l_post else d_peach;
}
pub fn json_boolean(theme: *const zigui.Theme) Rgba {
    return if (is_light(theme)) l_patch else d_mauve;
}

// A surface sunk slightly below the background (Catppuccin's "mantle"), used for inputs,
// cards, and the segmented track. Theme-relative (darken on dark, a hair on light) so it
// holds on any theme, not just Catppuccin.
pub fn sunken(theme: *const zigui.Theme) Rgba {
    return zigui.mix(theme.background, Rgba.from_hex(0x000000), if (is_light(theme)) 0.04 else 0.22);
}

// A card or grouped list resting on the page. Dark themes set it a step below the page;
// light themes lift it to their card color, since a darker card on a pale page reads muddy.
pub fn raised(theme: *const zigui.Theme) Rgba {
    return if (is_light(theme)) theme.card else sunken(theme);
}

pub fn status_color(status: u16, theme: *const zigui.Theme) Rgba {
    if (is_light(theme)) return switch (status / 100) {
        2 => l_get,
        3 => l_put,
        4 => l_post,
        5 => l_delete,
        else => theme.muted_foreground,
    };
    return switch (status / 100) {
        2 => d_green,
        3 => d_blue,
        4 => d_yellow,
        5 => d_red,
        else => theme.muted_foreground,
    };
}
