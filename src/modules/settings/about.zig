const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const build_options = @import("build_options");
const logo = @import("../../core/logo.zig");
const addon = @import("addon");
const licenses = @import("licenses.zig");
const update_ui = @import("../update/ui.zig");
const log_actions = @import("log_actions.zig");
const legacy = @import("../legacy/legacy.zig");
const app_version = @import("../../core/version_label.zig")
    .label(build_options.version, build_options.build);

// The Settings "About" panel: the brand header, the update check, the build facts (version,
// channel, OS, architecture), then the licenses.
pub fn view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .gap = .{ .px = 4 } }, &.{
        logo.lockup(t, logo.LOCKUP_HEIGHT),
        zigui.text("An API client with no browser inside.", .{ .size = 13, .muted = true, .weight = .semi_bold }),
    })) catch {};
    kids.append(f.arena, update_ui.about_block(f, app)) catch {};
    kids.append(f.arena, zigui.col(.{ .radius = 8, .border = t.border }, &.{
        fact(t, "App name", "Dover", false),
        fact(t, "Edition", addon.edition(app), true),
        fact(t, "App version", app_version, true),
        fact(t, "OS", @tagName(builtin.os.tag), true),
        fact(t, "Architecture", @tagName(builtin.cpu.arch), true),
        fact(t, "Website", "usedover.app", true),
        log_row(t, app),
        legacy_row(t, app),
    })) catch {};
    // The addon (when built) renders its own block here.
    if (addon.settings_about(f, app)) |n| kids.append(f.arena, n) catch {};
    kids.append(f.arena, licenses.view(f, app)) catch {};
    return zigui.col(.{ .pad = .{ .px = 24 }, .gap = .{ .px = 20 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

// The log's row: what it holds, and the button that opens its folder.
fn log_row(t: *const zigui.Theme, app: *App) *Node {
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 16 }, .pad = .{ .px = 12 } }, &.{
            zigui.col(.{ .grow = 1, .gap = .{ .px = 3 } }, &.{
                zigui.text("Log", .{ .size = 13, .color = t.foreground }),
                zigui.text("Kept on this computer. It never holds variable values or other secrets.", .{ .size = 12, .muted = true }),
            }),
            zigui.button("Show Log", .{ .variant = .outline, .size = .sm, .icon = .folder_open, .on_click = zigui.on(App, log_actions.show), .ctx = app }),
        }),
    });
}

// Dover Legacy's workspaces, copied in on request; only where Dover Legacy's database is.
fn legacy_row(t: *const zigui.Theme, app: *App) *Node {
    if (comptime !legacy.available) return zigui.col(.{}, &.{});
    if (!app.legacy.present) return zigui.col(.{}, &.{});
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 16 }, .pad = .{ .px = 12 } }, &.{
            zigui.col(.{ .grow = 1, .gap = .{ .px = 3 } }, &.{
                zigui.text("Dover Legacy", .{ .size = 13, .color = t.foreground }),
                zigui.text("Copy its workspaces into Dover. Its own files stay as they are.", .{ .size = 12, .muted = true }),
            }),
            zigui.button("Migrate", .{ .variant = .outline, .size = .sm, .icon = .download, .on_click = zigui.on(App, legacy.open), .ctx = app }),
        }),
    });
}

// One label/value row; `top` draws a divider above it (all but the first).
fn fact(t: *const zigui.Theme, label: []const u8, value: []const u8, top: bool) *Node {
    const row = zigui.row(.{ .height = 40, .cross = .center, .justify = .space_between, .pad = .{ .px = 12 } }, &.{
        zigui.text(label, .{ .size = 13, .color = t.foreground }),
        zigui.text(value, .{ .size = 13, .muted = true }),
    });
    if (!top) return row;
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        row,
    });
}
