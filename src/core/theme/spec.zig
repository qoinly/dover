const zigui = @import("zigui");
const Theme = zigui.Theme;
const Rgba = zigui.Rgba;

pub const Appearance = enum { dark, light };

// The shadcn semantic token set, as sRGB hex (0xRRGGBB). This is the `.zon`
// theme contract: a theme file (built-in or a user drop-in) fills exactly these.
pub const Colors = struct {
    background: u32,
    foreground: u32,
    card: u32,
    card_foreground: u32,
    popover: u32,
    popover_foreground: u32,
    primary: u32,
    primary_foreground: u32,
    secondary: u32,
    secondary_foreground: u32,
    muted: u32,
    muted_foreground: u32,
    accent: u32,
    accent_foreground: u32,
    destructive: u32,
    destructive_foreground: u32,
    success: u32,
    success_foreground: u32,
    border: u32,
    input: u32,
    ring: u32,
};

// Decorative hues (the Settings icon tiles, workspace avatars), from the theme's own palette.
// Optional: a theme without them falls back to Dover's dark or light ramp (color_maps.hue).
pub const Accents = struct {
    mauve: u32,
    blue: u32,
    sky: u32,
    green: u32,
    peach: u32,
    red: u32,
};

pub const ThemeSpec = struct {
    id: []const u8,
    name: []const u8,
    appearance: Appearance,
    radius: f32 = 8,
    colors: Colors,
    accents: ?Accents = null,

    pub fn to_theme(spec: ThemeSpec) Theme {
        const c = spec.colors;
        return .{
            .background = Rgba.from_hex(c.background),
            .foreground = Rgba.from_hex(c.foreground),
            .card = Rgba.from_hex(c.card),
            .card_foreground = Rgba.from_hex(c.card_foreground),
            .popover = Rgba.from_hex(c.popover),
            .popover_foreground = Rgba.from_hex(c.popover_foreground),
            .primary = Rgba.from_hex(c.primary),
            .primary_foreground = Rgba.from_hex(c.primary_foreground),
            .secondary = Rgba.from_hex(c.secondary),
            .secondary_foreground = Rgba.from_hex(c.secondary_foreground),
            .muted = Rgba.from_hex(c.muted),
            .muted_foreground = Rgba.from_hex(c.muted_foreground),
            .accent = Rgba.from_hex(c.accent),
            .accent_foreground = Rgba.from_hex(c.accent_foreground),
            .destructive = Rgba.from_hex(c.destructive),
            .destructive_foreground = Rgba.from_hex(c.destructive_foreground),
            .success = Rgba.from_hex(c.success),
            .success_foreground = Rgba.from_hex(c.success_foreground),
            .border = Rgba.from_hex(c.border),
            .input = Rgba.from_hex(c.input),
            .ring = Rgba.from_hex(c.ring),
            .radius = spec.radius,
        };
    }
};
