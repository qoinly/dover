// The mobile Settings tab, in the host platform idiom through zigui.adaptive's list: inset
// grouped cards with solid icon tiles on iOS, labeled cards with tinted glyphs and Material
// switches on Android. Theme selection drills into its own detail screen (theme_view). Every
// control drives the same app.settings the desktop panels do, so a change persists and
// applies live as it does there.
const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const platform = @import("platform.zig");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const kept = @import("../modules/response/kept.zig");
const watch = @import("../modules/response/watch.zig");
const theme = @import("../core/theme/theme.zig");
const fonts = @import("../core/theme/fonts.zig");
const color_maps = @import("../core/theme/color_maps.zig");
const build_options = @import("build_options");
const addon = @import("addon");
const haptic = @import("haptic.zig");
const file_access = @import("../modules/settings/file_access.zig");
const licenses = @import("../modules/settings/licenses.zig");
const log_actions = @import("../modules/settings/log_actions.zig");
const logo = @import("../core/logo.zig");

const ThemePick = struct { app: *App, id: []const u8 };
const AddonPick = struct { app: *App, id: []const u8, select: *const fn (*App, []const u8) bool };

// Set by the Appearance row; the shell consumes it to show the theme detail screen.
pub var open_theme: bool = false;

pub fn open_theme_active() bool {
    return open_theme;
}
pub fn close_theme() void {
    open_theme = false;
}

// Set by the Licenses row, as open_theme is by the Appearance row.
pub var open_licenses: bool = false;
// The Licenses page's own scroll, back at the top each time the page opens.
pub var licenses_scroll: zigui.ScrollState = .{};

pub fn open_licenses_active() bool {
    return open_licenses;
}
pub fn close_licenses() void {
    open_licenses = false;
}

const list = zigui.adaptive;

// How much of the Appearance page still covers this one (0 when it does not): the Theme row
// stays selected under it, set by the shell before each build.
pub var theme_glow: f32 = 0;
pub var licenses_glow: f32 = 0;
// The same for an addon page, and which of its rows opened it (copied: the entry ids come
// from the addon each frame).
pub var addon_glow: f32 = 0;
var opened_buf: [64]u8 = undefined;
var opened_len: usize = 0;

fn addon_highlight(id: []const u8) f32 {
    if (addon_glow <= 0 or opened_len == 0) return 0;
    return if (std.mem.eql(u8, id, opened_buf[0..opened_len])) addon_glow else 0;
}

pub fn view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const s = &app.settings;
    var kids: std.ArrayList(*Node) = .empty;
    const own = addon_section(f, app);
    if (own) |sec| add(f, &kids, sec);
    add(f, &kids, list.list_section(.{ .header = "Appearance", .first = own == null }, &.{
        list.list_tile(.{
            .title = "Theme",
            .icon = .eclipse,
            .icon_color = color_maps.hue(t, .mauve),
            .value = current_theme_name(app),
            .navigates = true,
            .highlight = theme_glow,
            .on_click = zigui.on(App, open_appearance),
            .ctx = app,
        }),
        toggle_tile(f, app, .align_left, .blue, "Editor word wrap", "Wrap long lines in the response and raw editors.", s.word_wrap, toggle_wrap),
        toggle_tile(f, app, .braces, .green, "Comments in JSON body", "Write // or /* */ notes; stripped before sending.", s.json_comments, toggle_comments),
    }));
    add(f, &kids, list.list_section(.{ .header = "Network" }, &.{
        timeout_tile(f, app),
        toggle_tile(f, app, .lock, .green, "Verify SSL certificates", "Reject invalid certificates.", s.ssl_verify, App.net_toggle_ssl),
        toggle_tile(f, app, .arrow_right, .peach, "Follow redirects", "Follow 3xx responses automatically.", s.follow_redirects, App.net_toggle_follow),
        toggle_tile(f, app, .package, .mauve, "Send cookies", "Store Set-Cookie and replay on matching hosts.", s.send_cookies, App.net_toggle_cookies),
        toggle_tile(f, app, .archive, .sky, "Keep last responses", "Kept on this device after a restart, encrypted. Never synced.", s.keep_responses, kept.toggle),
        watch_tile(f, app),
        list.list_tile(.{
            .title = "Clear saved responses",
            .icon = .trash,
            .icon_color = color_maps.hue(t, .red),
            .on_click = zigui.on(App, kept.clear),
            .ctx = app,
        }),
    }));
    sync_sections(f, app, &kids);
    add(f, &kids, file_access.mobile_section(f, app));
    // The lockup and the line Dover is known by, above the facts, with the press kit's clear
    // space above the lockup: a quarter of its width.
    const clear = logo.LOCKUP_HEIGHT * logo.LOCKUP_RATIO / 4;
    add(f, &kids, zigui.col(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.col(.{ .height = clear, .shrink = 0 }, &.{}),
        logo.lockup(t, logo.LOCKUP_HEIGHT),
        zigui.text("An API client with no browser inside.", .{ .size = 13, .muted = true }),
    }));
    add(f, &kids, list.list_section(.{ .header = "About" }, &.{
        value_tile(f, .info, .red, "Dover", "", "v" ++ build_options.version),
        value_tile(f, .package, .sky, "Edition", "On this device", addon.edition(app)),
        list.list_tile(.{
            .title = "Share Log",
            .icon = .share,
            .icon_color = color_maps.hue(t, .blue),
            .on_click = zigui.on(App, log_actions.share),
            .ctx = app,
        }),
        list.list_tile(.{
            .title = "Licenses",
            .icon = .doc,
            .icon_color = color_maps.hue(t, .green),
            .navigates = true,
            .highlight = licenses_glow,
            .on_click = zigui.on(App, open_licenses_page),
            .ctx = app,
        }),
    }));
    add(f, &kids, zigui.col(.{ .height = 28 }, &.{}));
    return zigui.col(.{ .grow = 1, .bg = list.list_background() }, kids.toOwnedSlice(f.arena) catch &.{});
}

// The theme detail screen the Appearance row drills into: one tappable row per theme,
// each with a mini swatch preview and the platform's choice mark. Selecting applies live
// and stays, so themes can be compared before stepping back.
pub fn theme_view(f: *Frame, app: *App) *Node {
    var rows: std.ArrayList(*Node) = .empty;
    // Offered only where the system reports its mode.
    if (zigui.system_dark() != null) add(f, &rows, auto_tile(f, app));
    for (theme.available()) |spec| add(f, &rows, theme_tile(f, app, spec));
    // The swatch is wider than an icon tile, so the dividers start past it: 20 + 50 + 14.
    const sec = list.list_section(.{ .header = "Theme", .first = true, .divider_inset = 84 }, rows.toOwnedSlice(f.arena) catch &.{});
    return zigui.col(.{ .grow = 1, .bg = list.list_background() }, &.{ sec, zigui.col(.{ .height = 28 }, &.{}) });
}

// The licenses screen the About section's Licenses row drills into: Dover's own license
// and source, then each third-party work, whose row shows its license text under it.
pub fn licenses_view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    var own: std.ArrayList(*Node) = .empty;
    add(f, &own, license_tile(f, app, licenses.app, licenses.app_index));
    if (app.settings.license_open == licenses.app_index) add(f, &own, licenses.text_block(f, licenses.app_index, 16, 13));
    add(f, &own, zigui.col(.{ .pad = .{ .px = 16 } }, &.{
        zigui.text(licenses.no_warranty, .{ .size = 13, .color = t.muted_foreground }),
    }));
    add(f, &own, list.list_tile(.{
        .title = "Source code",
        .subtitle = "github.com/qoinly/dover",
        .icon = .code,
        .icon_color = color_maps.hue(t, .blue),
        .navigates = true,
        .on_click = zigui.on(App, licenses.open_source),
        .ctx = app,
    }));
    add(f, &kids, list.list_section(.{ .header = "Dover", .first = true, .divider_inset = 20 }, own.toOwnedSlice(f.arena) catch &.{}));
    var rows: std.ArrayList(*Node) = .empty;
    for (licenses.works, 0..) |w, i| {
        add(f, &rows, license_tile(f, app, w, i));
        if (app.settings.license_open == i) add(f, &rows, licenses.text_block(f, i, 16, 13));
    }
    add(f, &kids, list.list_section(.{ .header = "Third-party software", .divider_inset = 20 }, rows.toOwnedSlice(f.arena) catch &.{}));
    add(f, &kids, zigui.col(.{ .height = 28 }, &.{}));
    return zigui.col(.{ .grow = 1, .bg = list.list_background() }, kids.toOwnedSlice(f.arena) catch &.{});
}

// A work's row: a tap shows its license text under it, or hides it.
fn license_tile(f: *Frame, app: *App, w: licenses.Work, index: usize) *Node {
    const open = app.settings.license_open == index;
    return list.list_tile(.{
        .title = w.name,
        .subtitle = w.copyright,
        .value = w.license,
        .trailing = zigui.icon(if (open) .chevron_up else .chevron_down, .{ .size = 15, .color = f.theme.muted_foreground }),
        .on_click = licenses.toggle,
        .ctx = licenses.pick(f, app, index),
    });
}

fn add(f: *Frame, kids: *std.ArrayList(*Node), n: *Node) void {
    kids.append(f.arena, n) catch {};
}

// A setting with a switch: on iOS the switch takes the tap, on Android the whole row does
// (and explains the setting under its title).
const watch_note = "Recorded on each send, on this device only. Never synced or exported.";

fn watch_tile(f: *Frame, app: *App) *Node {
    const on = app.settings.watch_values;
    return toggle_tile(f, app, .eye, .peach, "Watch values", watch_note, on, watch.toggle_global);
}

fn toggle_tile(f: *Frame, app: *App, ico: zigui.Icon, hue: color_maps.Hue, name: []const u8, summary: []const u8, on: bool, comptime handler: fn (*App) void) *Node {
    // One switch state per setting: naming the handler makes the type (and its state) its own.
    const Switch = struct {
        const owner = handler;
        var state: zigui.adaptive.SwitchState = .{};
    };
    return list.list_tile(.{
        .title = name,
        .summary = summary,
        .icon = ico,
        .icon_color = color_maps.hue(f.theme, hue),
        .switch_state = &Switch.state,
        .switch_on = on,
        .on_click = zigui.on(App, haptic.Select(App, handler)),
        .ctx = app,
    });
}

// A read-only setting: a trailing mono value.
fn value_tile(f: *Frame, ico: zigui.Icon, hue: color_maps.Hue, name: []const u8, summary: []const u8, value: []const u8) *Node {
    const t = f.theme;
    return list.list_tile(.{
        .title = name,
        .summary = summary,
        .icon = ico,
        .icon_color = color_maps.hue(t, hue),
        .trailing = zigui.text(value, .{ .size = 12, .font_family = fonts.mono, .color = t.muted_foreground }),
    });
}

// The timeout row reads as one adjustable control, "Request timeout, 30s": its title, value
// and step buttons would each be read on their own otherwise, the name twice on iOS.
fn timeout_tile(f: *Frame, app: *App) *Node {
    const s = &app.settings;
    const value = ms_label(f, s.request_timeout_ms);
    std.debug.assert(value.len > 0);
    const fns: StepFns = .{
        .dec = App.net_timeout_dec,
        .inc = App.net_timeout_inc,
        .down = App.net_timeout_down,
        .up = App.net_timeout_up,
    };
    const tile = list.list_tile(.{
        .title = "Request timeout",
        .icon = .clock,
        .icon_color = color_maps.hue(f.theme, .sky),
        .trailing = stepper(f, app, "Request timeout", value, .{
            .can_dec = s.request_timeout_ms > 0,
            .can_inc = s.request_timeout_ms < App.net_timeout_max_ms,
        }, fns),
    });
    const inc = zigui.on(App, haptic.Select(App, fns.inc));
    const sem = adjustable("Request timeout", value, inc, zigui.on(App, haptic.Select(App, fns.dec)));
    std.debug.assert(sem.role == .slider);
    return zigui.col(.{ .click_ctx = app, .semantics = &sem }, &.{
        zigui.col(.{ .semantics = &.{ .hidden = true } }, &.{tile}),
    });
}

fn adjustable(
    name: []const u8,
    value: []const u8,
    inc: zigui.ClickFn,
    dec: zigui.ClickFn,
) zigui.semantics.Semantics {
    std.debug.assert(name.len > 0);
    const sem: zigui.semantics.Semantics = .{
        .role = .slider,
        .label = name,
        .value = value,
        .merge = false,
        .actions = .{
            .increment = inc,
            .decrement = dec,
        },
    };
    std.debug.assert(sem.actions.increment != null and sem.actions.decrement != null);
    return sem;
}

test "the timeout row is one adjustable control named once, with its value" {
    const step = struct {
        fn up(_: ?*anyopaque) void {}
        fn down(_: ?*anyopaque) void {}
    };
    const sem = adjustable("Request timeout", "30s", step.up, step.down);
    try std.testing.expectEqual(zigui.semantics.Role.slider, sem.role.?);
    try std.testing.expectEqualStrings("Request timeout", sem.label);
    try std.testing.expectEqualStrings("30s", sem.value);
    try std.testing.expectEqual(@as(?zigui.ClickFn, step.up), sem.actions.increment);
    try std.testing.expectEqual(@as(?zigui.ClickFn, step.down), sem.actions.decrement);
}

const Limits = struct { can_dec: bool, can_inc: bool };
// A step that saves (a tap on a round button), and one that leaves the save to the end of
// the stepper's press, so a held side writes the settings once.
const StepFns = struct { dec: fn (*App) void, inc: fn (*App) void, down: fn (*App) void, up: fn (*App) void };

// The timeout's two tap targets beside its value, so the row itself stays inert. iOS shows
// the value and then the native stepper, a held side repeating; elsewhere the value sits
// between two round buttons.
fn stepper(f: *Frame, app: *App, name: []const u8, value: []const u8, lim: Limits, comptime fns: StepFns) *Node {
    const t = f.theme;
    if (builtin.os.tag == .ios) {
        // One state per stepper: naming the handler makes the type (and its state) its own.
        const Step = struct {
            const owner = fns.dec;
            var state: zigui.cupertino.StepperState = .{};
        };
        return zigui.row(.{ .cross = .center, .gap = .{ .px = 10 }, .shrink = 0 }, &.{
            // The stepper reads the value itself, as one adjustable control.
            zigui.col(.{ .semantics = &.{ .hidden = true } }, &.{zigui.text(value, .{ .size = 17, .color = t.muted_foreground })}),
            zigui.cupertino.stepper(f, .{
                .label = name,
                .value = value,
                .state = &Step.state,
                .can_dec = lim.can_dec,
                .can_inc = lim.can_inc,
                .on_dec = zigui.on(App, haptic.Select(App, fns.down)),
                .on_inc = zigui.on(App, haptic.Select(App, fns.up)),
                .on_end = zigui.on(App, App.save_settings),
                .ctx = app,
            }),
        });
    }
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 6 }, .shrink = 0 }, &.{
        step_btn(f, app, .minus, "Decrease", zigui.on(App, haptic.Select(App, fns.dec))),
        zigui.row(.{ .width = 54, .justify = .center }, &.{
            zigui.text(value, .{ .size = 12, .font_family = fonts.mono, .color = t.foreground }),
        }),
        step_btn(f, app, .plus, "Increase", zigui.on(App, haptic.Select(App, fns.inc))),
    });
}

fn step_btn(f: *Frame, app: *App, ico: zigui.Icon, words: []const u8, on_click: zigui.ClickFn) *Node {
    const t = f.theme;
    return zigui.col(.{
        .semantics = &.{ .label = words },
        .width = 30,
        .height = 30,
        .radius = 15,
        .cross = .center,
        .justify = .center,
        .border = t.border,
        .border_width = 1,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
        .on_click = on_click,
        .click_ctx = app,
    }, &.{zigui.icon(ico, .{ .size = 15, .color = t.foreground })});
}

fn theme_tile(f: *Frame, app: *App, spec: theme.ThemeSpec) *Node {
    const p = f.arena.create(ThemePick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .id = spec.id };
    const selected = std.mem.eql(u8, spec.id, app.theme_id);
    return list.list_tile(.{
        .title = spec.name,
        .subtitle = appearance_label(spec.appearance),
        .leading = swatch(f, spec),
        .trailing = platform.choice_mark(f, selected),
        .on_click = set_theme,
        .ctx = p,
    });
}

// The automatic choice: Dover Dark or Dover Light, following the system's light/dark mode.
fn auto_tile(f: *Frame, app: *App) *Node {
    const p = f.arena.create(ThemePick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .id = theme.system_id };
    const selected = std.mem.eql(u8, app.theme_id, theme.system_id);
    return list.list_tile(.{
        .title = "Automatic",
        .subtitle = "Follows the system",
        .leading = auto_swatch(f),
        .trailing = platform.choice_mark(f, selected),
        .on_click = set_theme,
        .ctx = p,
    });
}

// The two themes the automatic choice moves between, side by side.
fn auto_swatch(f: *Frame) *Node {
    const t = f.theme;
    var halves: [2]*Node = undefined;
    for ([_][]const u8{ theme.default_id, theme.light_id }, 0..) |id, i| {
        const th = theme.resolve(id);
        halves[i] = zigui.col(.{ .grow = 1, .bg = th.background, .justify = .flex_end }, &.{
            zigui.col(.{ .height = 6, .bg = th.primary }, &.{}),
        });
    }
    return zigui.row(.{
        .width = 50,
        .height = 34,
        .radius = 7,
        .shrink = 0,
        .clip = true,
        .border = t.border,
        .border_width = 1,
    }, &halves);
}

// The add-on's sync entries, the ones the desktop puts in its sync menu, under "Sync"; a label
// among them starts a section it heads.
fn sync_sections(f: *Frame, app: *App, kids: *std.ArrayList(*Node)) void {
    var entries: std.ArrayList(zigui.MenuEntry) = .empty;
    addon.sync_menu(f, app, &entries);
    var it = Groups{ .entries = entries.items, .header = "Sync" };
    while (it.next()) |g| {
        const rows = addon_rows(f, app, g.entries, sync_select) orelse continue;
        add(f, kids, list.list_section(.{ .header = g.header }, rows));
    }
}

const Group = struct { header: []const u8, entries: []const zigui.MenuEntry };

const Groups = struct {
    entries: []const zigui.MenuEntry,
    header: []const u8,
    at: usize = 0,

    fn next(self: *Groups) ?Group {
        std.debug.assert(self.at <= self.entries.len);
        if (self.at == self.entries.len) return null;
        const start = self.at;
        var end = start;
        while (end < self.entries.len and self.entries[end].kind != .label) end += 1;
        const g: Group = .{ .header = self.header, .entries = self.entries[start..end] };
        if (end < self.entries.len) {
            const h = self.entries[end].label;
            self.header = if (h.len > 0) h else self.header;
            end += 1;
        }
        self.at = end;
        std.debug.assert(self.at > start);
        return g;
    }
};

test "a label among the add-on's sync entries heads the rows after it" {
    const es = [_]zigui.MenuEntry{
        .{ .id = "git", .label = "Open Git" },
        .{ .kind = .separator },
        .{ .kind = .label, .label = "Collections" },
        .{ .id = "run", .label = "Run collection" },
    };
    var it = Groups{ .entries = &es, .header = "Sync" };
    const a = it.next().?;
    try std.testing.expectEqualStrings("Sync", a.header);
    try std.testing.expectEqual(@as(usize, 2), a.entries.len);
    const b = it.next().?;
    try std.testing.expectEqualStrings("Collections", b.header);
    try std.testing.expectEqualStrings("run", b.entries[0].id);
    try std.testing.expect(it.next() == null);
}

// The addon's own section at the top, under the header it names; null when it has none.
fn addon_section(f: *Frame, app: *App) ?*Node {
    if (comptime !@hasDecl(addon, "settings_rows")) return null;
    var entries: std.ArrayList(zigui.MenuEntry) = .empty;
    const header = addon.settings_rows(f, app, &entries);
    if (header.len == 0) return null;
    const rows = addon_rows(f, app, entries.items, settings_select) orelse return null;
    return list.list_section(.{ .header = header, .first = true }, rows);
}

fn sync_select(app: *App, id: []const u8) bool {
    return addon.sync_select(app, id);
}

fn settings_select(app: *App, id: []const u8) bool {
    if (comptime !@hasDecl(addon, "settings_select")) return false;
    return addon.settings_select(app, id);
}

fn addon_rows(
    f: *Frame,
    app: *App,
    entries: []const zigui.MenuEntry,
    select: *const fn (*App, []const u8) bool,
) ?[]const *Node {
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    // The add-on's rows are its data, so they're clamped here, never asserted on.
    const shown = entries[0..@min(entries.len, 64)];
    for (shown) |e| {
        if (e.kind != .item or e.disabled) continue;
        const p = f.arena.create(AddonPick) catch continue;
        p.* = .{ .app = app, .id = e.id, .select = select };
        rows.append(f.arena, list.list_tile(.{
            .title = e.label,
            .icon = e.icon orelse .package,
            .icon_color = color_maps.hue(t, .sky),
            .value = e.shortcut,
            .navigates = true,
            .highlight = addon_highlight(e.id),
            .on_click = pick_addon,
            .ctx = p,
        })) catch {};
    }
    std.debug.assert(rows.items.len <= shown.len);
    std.debug.assert(shown.len <= 64);
    if (rows.items.len == 0) return null;
    return rows.toOwnedSlice(f.arena) catch null;
}

fn pick_addon(ctx: ?*anyopaque) void {
    const p: *AddonPick = @ptrCast(@alignCast(ctx.?));
    opened_len = @min(p.id.len, opened_buf.len);
    @memcpy(opened_buf[0..opened_len], p.id[0..opened_len]);
    _ = p.select(p.app, p.id);
}

fn open_appearance(app: *App) void {
    _ = app;
    open_theme = true;
}

fn open_licenses_page(app: *App) void {
    _ = app;
    open_licenses = true;
    licenses_scroll = .{};
}

fn toggle_wrap(app: *App) void {
    app.settings.word_wrap = !app.settings.word_wrap;
    app.save_settings();
}
fn toggle_comments(app: *App) void {
    app.settings.json_comments = !app.settings.json_comments;
    app.save_settings();
}

fn current_theme_name(app: *App) []const u8 {
    if (std.mem.eql(u8, app.theme_id, theme.system_id)) return "Automatic";
    for (theme.available()) |spec| {
        if (std.mem.eql(u8, spec.id, app.theme_id)) return spec.name;
    }
    return app.theme_id;
}

// The mini theme preview: a bordered strip of background / surface / accent, sized to sit
// in a list row.
fn swatch(f: *Frame, spec: theme.ThemeSpec) *Node {
    const t = f.theme;
    const base = zigui.Rgba.from_hex(spec.colors.background);
    const surf = zigui.Rgba.from_hex(spec.colors.secondary);
    const accent = zigui.Rgba.from_hex(spec.colors.primary);
    return zigui.col(.{
        .width = 50,
        .height = 34,
        .radius = 7,
        .shrink = 0,
        .clip = true,
        .border = t.border,
        .border_width = 1,
    }, &.{
        zigui.row(.{ .grow = 1 }, &.{
            zigui.col(.{ .grow = 10, .bg = base }, &.{}),
            zigui.col(.{ .grow = 10, .bg = surf }, &.{}),
            zigui.col(.{ .grow = 4, .bg = accent }, &.{}),
        }),
    });
}

fn set_theme(ctx: ?*anyopaque) void {
    const p: *ThemePick = @ptrCast(@alignCast(ctx.?));
    haptic.select();
    p.app.set_theme_id(p.id);
}

fn appearance_label(a: theme.Appearance) []const u8 {
    return switch (a) {
        .dark => "Dark",
        .light => "Light",
    };
}

fn ms_label(f: *Frame, ms: u32) []const u8 {
    if (ms == 0) return "Off";
    if (ms % 1000 == 0) return std.fmt.allocPrint(f.arena, "{d}s", .{ms / 1000}) catch "30s";
    return std.fmt.allocPrint(f.arena, "{d}ms", .{ms}) catch "30s";
}
