const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const modal = @import("../../core/widget/modal.zig");
const st = @import("state.zig");
const c = @import("common.zig");
const appearance = @import("appearance.zig");
const network = @import("network.zig");
const performance = @import("performance.zig");
const scripts = @import("scripts.zig");
const shortcuts = @import("shortcuts.zig");
const search = @import("search.zig");
const about = @import("about.zig");
const file_access = @import("file_access.zig");
const theme = @import("../../core/theme/theme.zig");
const addon = @import("addon");

// The Settings modal shell: a left nav over a per-section panel + footer actions,
// composed over modal.centered. Each section's content lives in its own module
// (settings/appearance.zig, settings/performance.zig, ...); this file owns only
// the nav data, routing, and chrome.
pub const State = st.State;
pub const Section = st.Section;

pub fn open(app: *App) void {
    app.settings.open = true;
}
fn close(app: *App) void {
    app.settings.open = false;
}
fn done(app: *App) void {
    app.settings.open = false;
}
fn reset_defaults(app: *App) void {
    app.idle_poll_enabled = true;
    app.idle_poll_ms = 250;
    app.sidebar_w = 260;
    app.settings.word_wrap = true;
    app.settings.json_comments = true;
    app.settings.scripts_enabled = true;
    app.settings.scripts_timeout_ms = 5000;
    app.settings.scripts_halt_on_error = false;
    app.update.auto = true;
    app.keymap.reset();
    app.shortcut_capture = null;
    app.set_theme_id(theme.default_id); // applies the theme live + persists settings
    app.apply_idle_poll();
    app.save_settings();
    app.toast("Settings reset to defaults", .default);
}

const Nav = struct { section: st.Section, label: []const u8, icon: zigui.Icon };
const nav_items = [_]Nav{
    .{ .section = .appearance, .label = "Appearance", .icon = .sun },
    .{ .section = .network, .label = "Network", .icon = .network },
    .{ .section = .performance, .label = "Performance", .icon = .bolt },
    .{ .section = .scripts, .label = "Scripts", .icon = .file_code },
    .{ .section = .shortcuts, .label = "Shortcuts", .icon = .keyboard },
    .{ .section = .search, .label = "Search", .icon = .search },
    .{ .section = .files, .label = "File access", .icon = .lock },
    .{ .section = .about, .label = "About", .icon = .info },
};

const SecPick = struct { app: *App, section: st.Section };
fn select_section(ctx: ?*anyopaque) void {
    const p: *SecPick = @ptrCast(@alignCast(ctx.?));
    p.app.settings.section = p.section;
}

const CARD_W: f32 = 880;
// A card narrower than this (a window tiled to half a laptop screen) shows the section list as
// icons, so the section itself keeps the room.
const COMPACT_BELOW: f32 = 720;
const NAV_W: f32 = 216;
const NAV_W_COMPACT: f32 = 56;

fn compact(f: *const Frame) bool {
    return card_rect(f)[2] < COMPACT_BELOW;
}

fn card_h(f: *const Frame) f32 {
    return @min(@as(f32, 620), f.size.height * 0.85);
}

// Where the Settings card sits in the window (x, y, w, h), as modal.centered places it: the
// pickers keep their lists inside it.
pub fn card_rect(f: *const Frame) [4]f32 {
    const w = @min(CARD_W, f.size.width - 32);
    const h = card_h(f);
    return .{ (f.size.width - w) / 2, (f.size.height - h) / 2, w, h };
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.settings.open) return null;
    const t = f.theme;
    return modal.centered(f, .{
        .width = CARD_W,
        .height = card_h(f),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
        .title = "Settings",
    }, &.{
        header(),
        c.divider(t),
        zigui.row(.{ .grow = 1 }, &.{
            nav(f, app),
            c.divider_v(t),
            panel(f, app),
        }),
        c.divider(t),
        footer(),
    });
}

fn header() *Node {
    return zigui.row(.{ .pad = .{ .px = 20 }, .cross = .flex_start, .justify = .space_between }, &.{
        zigui.col(.{ .gap = .{ .px = 3 } }, &.{
            zigui.text("Settings", .{ .size = 16, .weight = .semi_bold }),
            zigui.text("Configure Dover to suit your workflow.", .{ .size = 13, .muted = true }),
        }),
        zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Close settings", .on_click = zigui.on(App, close) }),
    });
}

fn nav(f: *Frame, app: *App) *Node {
    const icons_only = compact(f);
    var kids: std.ArrayList(*Node) = .empty;
    for (nav_items) |item| {
        if (item.section == .about) if (addon_item(app)) |extra| kids.append(f.arena, nav_row(f, app, extra, icons_only)) catch {};
        kids.append(f.arena, nav_row(f, app, item, icons_only)) catch {};
    }
    return zigui.col(.{
        .width = if (icons_only) NAV_W_COMPACT else NAV_W,
        .shrink = 0,
        .pad = .{ .px = if (icons_only) 8 else 12 },
        .gap = .{ .px = 2 },
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// A section's row: its icon and name, or the icon alone in a narrow card, where the name is
// still what a screen reader says.
fn nav_row(f: *Frame, app: *App, item: Nav, icons_only: bool) *Node {
    const t = f.theme;
    const active = app.settings.section == item.section;
    const p = f.arena.create(SecPick) catch unreachable;
    p.* = .{ .app = app, .section = item.section };
    const glyph = zigui.icon(item.icon, .{ .size = 15, .color = if (active) t.primary else t.muted_foreground });
    if (icons_only) return zigui.row(.{
        .height = 36,
        .radius = 6,
        .cross = .center,
        .justify = .center,
        .bg = if (active) zigui.mix(t.background, t.muted, 0.6) else null,
        .hover_bg = if (active) null else zigui.mix(t.background, t.muted, 0.35),
        .on_click = select_section,
        .click_ctx = p,
        .semantics = &.{ .role = .button, .label = item.label, .flags = .{ .selected = active } },
    }, &.{glyph});
    return zigui.row(.{
        .height = 36,
        .pad = .{ .px = 10 },
        .radius = 6,
        .cross = .center,
        .gap = .{ .px = 10 },
        .bg = if (active) zigui.mix(t.background, t.muted, 0.6) else null,
        .hover_bg = if (active) null else zigui.mix(t.background, t.muted, 0.35),
        .on_click = select_section,
        .click_ctx = p,
    }, &.{
        glyph,
        zigui.text(item.label, .{ .size = 13, .color = if (active) t.foreground else t.muted_foreground }),
    });
}

// The add-on's section in the list, before About; null when the build's add-on offers none.
fn addon_item(app: *App) ?Nav {
    if (comptime !@hasDecl(addon, "settings_section")) return null;
    const label = addon.settings_section_label(app);
    if (label.len == 0) return null;
    return .{ .section = .addon, .label = label, .icon = .person };
}

fn panel(f: *Frame, app: *App) *Node {
    if (app.settings.section == .addon and addon_item(app) == null) app.settings.section = .about;
    return zigui.scroll(&app.settings.scroll, .{ .grow = 1 }, switch (app.settings.section) {
        .appearance => appearance.view(f, app),
        .network => network.view(f, app),
        .performance => performance.view(f, app),
        .scripts => scripts.view(f, app),
        .shortcuts => shortcuts.view(f, app),
        .search => search.view(f, app),
        .files => file_access.view(f, app),
        .about => about.view(f, app),
        .addon => if (comptime @hasDecl(addon, "settings_section")) addon.settings_section(f, app) else about.view(f, app),
    });
}

fn footer() *Node {
    return zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .space_between }, &.{
        zigui.button("Reset Defaults", .{ .variant = .ghost, .size = .sm, .on_click = zigui.on(App, reset_defaults) }),
        zigui.row(.{ .gap = .{ .px = 8 } }, &.{
            zigui.button("Close", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) }),
            zigui.button("Done", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, done) }),
        }),
    });
}
