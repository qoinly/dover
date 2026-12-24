// Public theme surface. Themes are .zon token files (built-ins in assets/theme/, customs
// in <config>/themes/); the resolver turns an id into a zigui.Theme.
const resolver = @import("resolver.zig");
const spec = @import("spec.zig");

pub const ThemeSpec = spec.ThemeSpec;
pub const Appearance = spec.Appearance;

pub const default_id = resolver.default_id;
pub const light_id = resolver.light_id;
pub const system_id = resolver.system_id;
pub const effective_id = resolver.effective_id;
pub const resolve = resolver.resolve;
pub const accents_of = resolver.accents_of;
pub const canonical_id = resolver.canonical_id;
pub const default_dark = resolver.default_dark;
pub const default_light = resolver.default_light;
pub const builtins = resolver.builtins;
pub const available = resolver.available;
pub const load_custom = resolver.load_custom;
pub const install = resolver.install;
pub const InstallError = resolver.InstallError;
