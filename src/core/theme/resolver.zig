const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Sys = @import("../../platform/sys.zig").Sys;
const paths = @import("../../platform/paths.zig");
const fs_name = @import("../../store/fs_name.zig");
const ThemeSpec = @import("spec.zig").ThemeSpec;
const Accents = @import("spec.zig").Accents;

// Built-in themes ship as .zon token files under assets/theme/, wired into the module in
// build.zig and parsed at comptime. Custom themes are drop-in .zon files under <config>/themes/,
// parsed at runtime via std.zon into the same ThemeSpec and resolved through the same path.
const catppuccin_mocha: ThemeSpec = @import("builtin_catppuccin_mocha");
const dover_dark: ThemeSpec = @import("builtin_dover_dark");
const dover_light: ThemeSpec = @import("builtin_dover_light");
const tokyo_night: ThemeSpec = @import("builtin_tokyo_night");
const tokyo_night_day: ThemeSpec = @import("builtin_tokyo_night_day");
const rose_pine: ThemeSpec = @import("builtin_rose_pine");
const rose_pine_dawn: ThemeSpec = @import("builtin_rose_pine_dawn");

const builtin_specs = [_]ThemeSpec{
    catppuccin_mocha,
    dover_dark,
    dover_light,
    tokyo_night,
    tokyo_night_day,
    rose_pine,
    rose_pine_dawn,
};

// Every platform opens on Dover Dark, the brand theme.
pub const default_id: []const u8 = "dover-dark";
comptime {
    for (builtin_specs) |spec| {
        if (std.mem.eql(u8, spec.id, default_id)) break;
    } else @compileError("default_id must name a built-in theme");
}
pub const light_id: []const u8 = "dover-light";
// The automatic choice: the default dark or light theme, following the system's mode.
pub const system_id: []const u8 = "system";

// The theme an id stands for now: the automatic choice picks by the system's mode (dark when
// the platform reports none); any other id stands for itself.
pub fn effective_id(id: []const u8, dark: ?bool) []const u8 {
    if (!std.mem.eql(u8, id, system_id)) return id;
    return if (dark orelse true) default_id else light_id;
}

// Custom-theme registry. The arena is append-only (never reset), so an installed theme's id/name
// slices stay valid for the whole process: a persisted custom theme_id keeps resolving. `g_all`
// is builtins + customs, rebuilt on load/install.
const THEMES_SUBDIR = "themes";
const READ_LIMIT = std.Io.Limit.limited(1 << 20);
var g_inited = false;
var g_arena: std.heap.ArenaAllocator = undefined;
var g_custom: std.ArrayListUnmanaged(ThemeSpec) = .empty;
var g_all: []const ThemeSpec = &builtin_specs;

fn arena() std.mem.Allocator {
    return g_arena.allocator();
}

fn ensure(sys: Sys) void {
    if (g_inited) return;
    g_arena = std.heap.ArenaAllocator.init(sys.gpa);
    g_inited = true;
}

pub fn builtins() []const ThemeSpec {
    return &builtin_specs;
}

// Every theme the picker offers: builtins then customs.
pub fn available() []const ThemeSpec {
    return g_all;
}

pub fn resolve(id: []const u8) zigui.Theme {
    for (g_all) |spec| {
        if (std.mem.eql(u8, spec.id, id)) return spec.to_theme();
    }
    return resolve_builtin(default_id);
}

fn resolve_builtin(id: []const u8) zigui.Theme {
    for (builtin_specs) |spec| {
        if (std.mem.eql(u8, spec.id, id)) return spec.to_theme();
    }
    unreachable;
}

// The accents of the theme a resolved zigui.Theme came from. The theme carries no id, so the
// spec is found by its core colors; null for a theme without accents (or not one of ours).
pub fn accents_of(t: *const zigui.Theme) ?Accents {
    for (g_all) |spec| {
        const a = spec.accents orelse continue;
        const c = spec.colors;
        if (!same(t.background, c.background) or !same(t.primary, c.primary)) continue;
        if (!same(t.foreground, c.foreground)) continue;
        return a;
    }
    return null;
}

fn same(c: zigui.Rgba, hex: u32) bool {
    const h = zigui.Rgba.from_hex(hex);
    return c.r == h.r and c.g == h.g and c.b == h.b;
}

// Map a possibly-external id to a resolvable one (built-in comptime literal, or a custom's
// arena slice that lives the whole process), or the default if unknown.
pub fn canonical_id(id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, system_id)) return system_id;
    for (g_all) |spec| {
        if (std.mem.eql(u8, spec.id, id)) return spec.id;
    }
    return default_id;
}

pub fn default_dark() zigui.Theme {
    return resolve(default_id);
}

pub fn default_light() zigui.Theme {
    return resolve(light_id);
}

// Load every custom theme from <config>/themes/ at startup. Best-effort: a missing dir or an
// unparseable file means fewer themes.
pub fn load_custom(sys: Sys) void {
    ensure(sys);
    const dir_path = themes_dir(sys) catch return;
    defer sys.gpa.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(sys.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(sys.io);
    var it = dir.iterate();
    while (it.next(sys.io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zon")) continue;
        const path = std.fs.path.join(sys.gpa, &.{ dir_path, entry.name }) catch continue;
        defer sys.gpa.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, READ_LIMIT) catch continue;
        defer sys.gpa.free(bytes);
        const spec = parse_spec(bytes) orelse continue;
        if (!safe_id(spec.id) or clashes_builtin(spec.id) or has_custom(spec.id)) continue;
        g_custom.append(arena(), spec) catch {};
    }
    rebuild_all();
}

pub const InstallError = error{ Unparseable, BadId, IdTaken, WriteFailed };

// Install a .zon theme file: parse + validate, copy it into <config>/themes/, register, and
// return the new spec's id (arena-owned, stable). Reinstalling the same id replaces it.
pub fn install(sys: Sys, src_path: []const u8) InstallError![]const u8 {
    ensure(sys);
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, src_path, sys.gpa, READ_LIMIT) catch return error.Unparseable;
    defer sys.gpa.free(bytes);
    const spec = parse_spec(bytes) orelse return error.Unparseable;
    if (!safe_id(spec.id)) return error.BadId;
    if (clashes_builtin(spec.id)) return error.IdTaken;

    const dir_path = themes_dir(sys) catch return error.WriteFailed;
    defer sys.gpa.free(dir_path);
    std.Io.Dir.cwd().createDirPath(sys.io, dir_path) catch {};
    const fname = fs_name.file_name_alloc(sys.gpa, spec.id, ".zon") catch return error.WriteFailed;
    defer sys.gpa.free(fname);
    const dst = std.fs.path.join(sys.gpa, &.{ dir_path, fname }) catch return error.WriteFailed;
    defer sys.gpa.free(dst);
    std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = dst, .data = bytes }) catch return error.WriteFailed;

    for (g_custom.items) |*existing| {
        if (std.mem.eql(u8, existing.id, spec.id)) {
            existing.* = spec;
            rebuild_all();
            return existing.id;
        }
    }
    g_custom.append(arena(), spec) catch return error.WriteFailed;
    rebuild_all();
    return g_custom.items[g_custom.items.len - 1].id;
}

fn rebuild_all() void {
    const list = arena().alloc(ThemeSpec, builtin_specs.len + g_custom.items.len) catch return;
    @memcpy(list[0..builtin_specs.len], &builtin_specs);
    @memcpy(list[builtin_specs.len..], g_custom.items);
    g_all = list;
}

fn parse_spec(bytes: []const u8) ?ThemeSpec {
    @setEvalBranchQuota(20000); // the ZON parser's per-field inline loop (ThemeSpec has 25 fields)
    const src = arena().dupeSentinel(u8, bytes, 0) catch return null;
    var diag: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(ThemeSpec, .{
        .gpa = arena(),
        .arena = arena(),
        .source = src,
        .diagnostics = &diag,
    }) catch null;
}

fn themes_dir(sys: Sys) ![]const u8 {
    const cfg = try paths.dir(sys, .config);
    defer sys.gpa.free(cfg);
    return std.fs.path.join(sys.gpa, &.{ cfg, THEMES_SUBDIR });
}

// A filesystem-safe id (used as the on-disk filename): non-empty, no path separators or dots
// that could escape the themes dir.
fn safe_id(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_';
        if (!ok) return false;
    }
    return true;
}

fn clashes_builtin(id: []const u8) bool {
    for (builtin_specs) |spec| if (std.mem.eql(u8, spec.id, id)) return true;
    return false;
}

fn has_custom(id: []const u8) bool {
    for (g_custom.items) |spec| if (std.mem.eql(u8, spec.id, id)) return true;
    return false;
}

fn parse_for_test(a: std.mem.Allocator, src: [:0]const u8) !ThemeSpec {
    @setEvalBranchQuota(20000);
    var diag: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(ThemeSpec, .{ .gpa = a, .arena = a, .source = src, .diagnostics = &diag });
}

const test_colors =
    \\    .colors = .{ .background = 0x101010, .foreground = 0xeeeeee, .card = 0x101010,
    \\        .card_foreground = 0xeeeeee, .popover = 0x101010, .popover_foreground = 0xeeeeee,
    \\        .primary = 0x88aaff, .primary_foreground = 0x101010, .secondary = 0x202020,
    \\        .secondary_foreground = 0xeeeeee, .muted = 0x202020, .muted_foreground = 0x999999,
    \\        .accent = 0x202020, .accent_foreground = 0xeeeeee, .destructive = 0xff5555,
    \\        .destructive_foreground = 0x101010, .success = 0x55ff55,
    \\        .success_foreground = 0x101010, .border = 0x303030, .input = 0x303030,
    \\        .ring = 0x88aaff },
;

test "a custom theme parses with or without accents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const plain = try parse_for_test(a, ".{ .id = \"t\", .name = \"T\", .appearance = .dark,\n" ++ test_colors ++ "}");
    try std.testing.expect(plain.accents == null);
    const with = try parse_for_test(a, ".{ .id = \"u\", .name = \"U\", .appearance = .dark,\n" ++ test_colors ++
        "    .accents = .{ .mauve = 1, .blue = 2, .sky = 3, .green = 4, .peach = 5, .red = 6 },\n}");
    try std.testing.expectEqual(@as(u32, 4), with.accents.?.green);
}

test "a built-in theme's accents are found from its resolved colors" {
    const t = resolve("tokyo-night");
    try std.testing.expectEqual(@as(u32, 0x9ece6a), accents_of(&t).?.green);
    const dd = resolve("dover-dark");
    try std.testing.expect(accents_of(&dd) == null); // keeps Dover's own ramp
}

test "the automatic theme follows the system's mode and survives a save" {
    try std.testing.expectEqualStrings(default_id, effective_id(system_id, true));
    try std.testing.expectEqualStrings(light_id, effective_id(system_id, false));
    try std.testing.expectEqualStrings(default_id, effective_id(system_id, null));
    try std.testing.expectEqualStrings(light_id, effective_id(light_id, true));
    try std.testing.expectEqualStrings(system_id, canonical_id("system"));
}
