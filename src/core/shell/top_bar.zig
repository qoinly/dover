const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Theme = zigui.Theme;
const Rgba = zigui.Rgba;
const App = @import("../../app.zig").App;
const overlay = @import("overlay.zig");
const cmd_palette = @import("../../modules/command_palette/palette.zig");
const settings_dialog = @import("../../modules/settings/dialog.zig");
const environments = @import("../../modules/environments/environments.zig");
const sync_mod = @import("../../modules/sync/sync.zig");
const switcher = @import("../../modules/workspaces/switcher.zig");
const branch_picker = @import("../../modules/sync/branch_picker.zig");
const git_job = @import("../../modules/sync/git_job.zig");
const fonts = @import("../theme/fonts.zig");
const color_maps = @import("../theme/color_maps.zig");

const SEARCH_W: f32 = 260;
const SEARCH_H: f32 = 28;
const RADIUS_INSET: f32 = 2;
// Below this the centered search crowds the workspace + env chips (they'd truncate); drop it and
// let those names breathe (Cmd/Ctrl+K still opens search).
const SEARCH_MIN_WIN: f32 = 1000;

// The titlebar band IS the app top bar. The shell paints the band bg + bottom
// separator, so nothing here fills a full-band background. Each trigger records its
// rect, and its menu anchors to it.
pub fn view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    if (f.size.width >= SEARCH_MIN_WIN) {
        const lw = @max(0, f.size.width / 2 - SEARCH_W / 2 - f.titlebar.origin.x);
        return zigui.row(.{ .grow = 1, .cross = .center }, &.{
            left_group(lw, t, app),
            search_box(t, app),
            right_group(f, app),
        });
    }
    return zigui.row(.{ .grow = 1, .cross = .center, .gap = .md }, &.{
        left_group(null, t, app),
        right_group(f, app),
    });
}

// A fixed width (search shown) pins the search to true window-centre; null = grow.
fn left_group(width: ?f32, t: *const Theme, app: *App) *Node {
    const mut = t.muted_foreground;
    const opening = switcher.opening(app); // named from the click on, while a sync finishes
    return zigui.row(.{
        .width = width,
        .grow = if (width == null) 1 else 0,
        .gap = .sm,
        .cross = .center,
    }, &.{
        zigui.button("", .{
            .variant = .ghost,
            .size = .icon_sm,
            .icon = .sidebar,
            .a11y_label = "Toggle sidebar",
            .on_click = zigui.on(App, App.toggle_sidebar),
        }),
        zigui.row(.{
            .gap = .sm,
            .cross = .center,
            .pad = .sm,
            .radius = t.radius - RADIUS_INSET,
            .hover_bg = t.accent,
            .rect_out = &app.workspace_rect,
            .on_click = zigui.on(App, overlay.open_workspace),
            .click_ctx = app,
        }, &.{
            if (opening != null) zigui.spinner(6, mut) else zigui.icon(.folder, .{ .size = 15, .color = mut }),
            // truncate: a squeezed titlebar clips the name to one centered line with
            // an ellipsis instead of wrapping it past the chip; with room to spare
            // it stays at natural width.
            zigui.text(opening orelse app.workspace_name, .{ .size = 13, .weight = .semi_bold, .truncate = true }),
            zigui.icon(.chevron_down, .{ .size = 11, .color = mut }),
        }),
    });
}

// A composed look, not the input kit: search glyph + placeholder + shortcut.
fn search_box(t: *const Theme, app: *App) *Node {
    return zigui.row(.{
        .width = SEARCH_W,
        .height = SEARCH_H,
        .gap = .xs,
        .pad = .sm,
        .cross = .center,
        .bg = t.background,
        .border = t.border,
        .radius = t.radius - RADIUS_INSET,
        .on_click = zigui.on(App, cmd_palette.open),
        .click_ctx = app,
    }, &.{
        zigui.icon(.search, .{ .size = 14, .color = t.muted_foreground }),
        zigui.text("Search", .{ .size = 13, .muted = true }),
        zigui.spacer(),
        zigui.kbd(&.{ zigui.key_command, "K" }),
    });
}

fn right_group(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{ .grow = 1, .gap = .sm, .cross = .center, .justify = .flex_end }, &.{
        env_trigger(t, app),
        sync_chip(f, app),
        zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .gear, .a11y_label = "Settings", .on_click = zigui.on(App, settings_dialog.open) }),
        zigui.col(.{ .width = 4 }, &.{}), // gutter off the window edge
    });
}

fn env_trigger(t: *const Theme, app: *App) *Node {
    return zigui.row(.{
        .gap = .sm,
        .cross = .center,
        .pad = .sm,
        .radius = t.radius - RADIUS_INSET,
        .hover_bg = t.accent,
        .rect_out = &app.env_rect,
        .on_click = zigui.on(App, overlay.open_env),
        .click_ctx = app,
    }, &.{
        zigui.col(.{ .width = 8, .height = 8, .radius = 4, .shrink = 0, .bg = environments.active_color(app) orelse t.muted_foreground }, &.{}),
        // truncate so a squeezed titlebar clips the env name to one line instead of wrapping it out
        // of the band; the dot + chevron stay fixed (shrink = 0).
        zigui.text(app.env_name, .{ .size = 13, .weight = .medium, .truncate = true }),
        zigui.icon(.chevron_down, .{ .size = 11, .color = t.muted_foreground }),
    });
}

// The workspace's sync method: Local (files only), Git (workspace-scoped repo),
// or a sync an add-on provides. Click opens the sync menu on this rect (init the repo / sync now).
fn sync_chip(f: *Frame, app: *App) *Node {
    if (app.sync_method == .git) return git_chip(f, app);
    const t = f.theme;
    // A local workspace an add-on keeps in sync says so; git and plain local stay as they are.
    const cloud = if (app.sync_method == .local) sync_mod.cloud_chip(app) else null;
    const busy = sync_mod.busy() or (if (cloud) |c| c.busy else false);
    const icon: zigui.Icon = if (busy) .loader_pinwheel else if (cloud != null) .cloud else .hard_drive;
    const label = if (busy) "Syncing" else if (cloud) |c| c.label else app.sync_method.label();
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.icon(icon, .{ .size = 14, .color = t.muted_foreground })) catch {};
    kids.append(f.arena, zigui.text(label, .{ .size = 13, .weight = .medium, .truncate = true, .color = t.muted_foreground })) catch {};
    const warn = !busy and (if (cloud) |c| c.warn else false);
    if (warn) kids.append(f.arena, zigui.col(.{
        .width = 7,
        .height = 7,
        .radius = 4,
        .shrink = 0,
        .bg = color_maps.warn(t),
    }, &.{})) catch {};
    return zigui.row(.{
        .gap = .sm,
        .cross = .center,
        .pad = .sm,
        .radius = t.radius - RADIUS_INSET,
        .hover_bg = t.accent,
        .rect_out = &app.sync_rect,
        .on_click = zigui.on(App, overlay.open_sync),
        .click_ctx = app,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// A git workspace's chip in two halves: the branch (opens the branch picker) and its sync state
// (opens the sync menu): commits to push and to pull, a dot for uncommitted changes.
fn git_chip(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const busy_label: ?[]const u8 = if (sync_mod.busy()) "Syncing" else git_job.busy_label();
    const busy = busy_label != null;
    const st = &app.sync.status; // the name points into it, so never a copy on this stack
    const branch = if (st.*) |*s| s.branch() else "";
    const r = t.radius - RADIUS_INSET;
    const branch_half = zigui.row(.{
        .gap = .{ .px = 6 },
        .cross = .center,
        .pad = .sm,
        .radius = r,
        .hover_bg = t.accent,
        .rect_out = &app.branches.rect,
        .on_click = zigui.on(App, branch_picker.open),
        .click_ctx = app,
        .semantics = &.{ .label = "Branches" },
        .name = "branch_chip",
    }, &.{
        zigui.icon(.git_branch, .{ .size = 14, .color = t.muted_foreground }),
        zigui.col(.{ .max_width = 180, .min_width = 0 }, &.{
            zigui.text(if (branch.len > 0) branch else "Git", .{ .size = 13, .weight = .medium, .truncate = true, .font_family = fonts.mono }),
        }),
        zigui.icon(.chevron_down, .{ .size = 11, .color = t.muted_foreground }),
    });
    var kids: std.ArrayList(*Node) = .empty;
    if (busy) {
        kids.append(f.arena, zigui.icon(.loader_pinwheel, .{ .size = 14, .color = t.muted_foreground })) catch {};
        kids.append(f.arena, zigui.text(busy_label.?, .{ .size = 13, .weight = .medium, .color = t.muted_foreground })) catch {};
    } else {
        if (st.*) |s| {
            if (s.ahead > 0) kids.append(f.arena, count(f, .arrow_up_to_line, s.ahead)) catch {};
            if (s.behind > 0) kids.append(f.arena, count(f, .arrow_down_to_line, s.behind)) catch {};
            if (s.dirty) kids.append(f.arena, zigui.col(.{ .width = 7, .height = 7, .radius = 4, .bg = t.primary }, &.{})) catch {};
        }
        kids.append(f.arena, zigui.icon(.arrow_clockwise, .{ .size = 14, .color = t.muted_foreground })) catch {};
    }
    const sync_half = zigui.row(.{
        .gap = .{ .px = 6 },
        .cross = .center,
        .pad = .sm,
        .radius = r,
        .hover_bg = t.accent,
        .rect_out = &app.sync_rect,
        .on_click = zigui.on(App, overlay.open_sync),
        .click_ctx = app,
        .semantics = &.{ .label = "Sync" },
    }, kids.toOwnedSlice(f.arena) catch &.{});
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 2 } }, &.{
        branch_half,
        zigui.col(.{ .width = 1, .height = 16, .bg = t.border }, &.{}),
        sync_half,
    });
}

fn count(f: *Frame, icon: zigui.Icon, n: u32) *Node {
    const t = f.theme;
    const label = std.fmt.allocPrint(f.arena, "{d}", .{n}) catch "";
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 2 } }, &.{
        zigui.icon(icon, .{ .size = 12, .color = t.muted_foreground }),
        zigui.text(label, .{ .size = 12, .weight = .medium, .color = t.muted_foreground, .font_family = fonts.mono }),
    });
}
