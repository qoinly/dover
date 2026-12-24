const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const file_pick = @import("../../core/file_pick.zig");
const theme = @import("../../core/theme/theme.zig");
const select_field = @import("../../core/widget/select_field.zig");
const c = @import("common.zig");

// The active theme's display name (for the picker trigger).
fn current_theme_name(app: *App) []const u8 {
    for (theme.available()) |spec| {
        if (std.mem.eql(u8, spec.id, app.theme_id)) return spec.name;
    }
    return app.theme_id;
}

// Open the theme dropdown (rendered above the modal via zigui.layers; the items
// and apply live in core/shell/overlay.zig).
fn open_theme_menu(app: *App) void {
    app.menu = .settings_theme;
    app.menu_state.reset();
}

const THEME_EXT = [_][]const u8{"zon"};

// Install a drop-in theme: pick a .zon file, register + apply it (persisted). Errors toast why.
fn install_theme(app: *App) void {
    file_pick.open_once(.{ .title = "Install Theme", .allowed_extensions = &THEME_EXT, .filter_name = "Themes" }, app, on_theme_pick);
}

fn on_theme_pick(ctx: *anyopaque, picked: []const u8, _: []const u8) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const id = theme.install(app.sys, picked) catch |err| {
        app.toast(switch (err) {
            error.Unparseable => "Couldn't read that theme (.zon must define id, name, appearance, and all colors).",
            error.BadId => "Theme id must be letters, digits, - or _.",
            error.IdTaken => "That id matches a built-in theme; rename it.",
            error.WriteFailed => "Couldn't save the theme.",
        }, .destructive);
        return;
    };
    app.set_theme_id(id); // apply live + persist
    app.toast("Theme installed", .success);
}

fn toggle_wrap(app: *App) void {
    app.settings.word_wrap = !app.settings.word_wrap;
    app.save_settings();
}
fn toggle_comments(app: *App) void {
    app.settings.json_comments = !app.settings.json_comments;
    app.save_settings();
}

pub fn view(f: *Frame, app: *App) *Node {
    const s = &app.settings;
    return zigui.col(.{ .pad = .{ .px = 24 } }, &.{
        c.section_head("Appearance", "Theme and visual preferences for Dover."),
        c.setting_block(f, "Theme", "Change how Dover looks.", select_field.view(f, current_theme_name(app), .{
            .width = 176,
            .height = 34,
            .rect_out = &app.settings.theme_rect,
            .on_click = zigui.on(App, open_theme_menu),
            .click_ctx = app,
        }), false),
        c.setting_block(f, "Custom theme", "Load your own theme from a .zon file.", zigui.button("Install…", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, install_theme) }), false),
        c.setting_block(f, "Editor word wrap", "Wrap long lines in the response body and raw editors.", zigui.toggle(s.word_wrap, "", .{ .a11y_label = "Editor word wrap", .on_change = zigui.on(App, toggle_wrap), .ctx = app }), false),
        c.setting_block(f, "Allow comments in JSON body", "Write notes inside JSON bodies using // or /* */. Comments are stripped before the request is sent.", zigui.toggle(s.json_comments, "", .{ .a11y_label = "Allow comments in JSON body", .on_change = zigui.on(App, toggle_comments), .ctx = app }), true),
    });
}
