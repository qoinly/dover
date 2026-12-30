const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const c = @import("common.zig");
const keymap = @import("../../core/keymap.zig");

// Keyboard-shortcut reference + rebinding. Rebindable rows (single Cmd/Ctrl chords) are clickable:
// a click arms capture, the next chord replaces the binding (persisted). The tab-nav rows (arrow
// combos / the 1-9 range) are fixed and shown for reference only.

// Arrow keys: only macOS system fonts carry the glyphs; elsewhere spell the word.
const mac = builtin.os.tag == .macos;
const arrow_right = if (mac) "\u{2192}" else "Right";
const arrow_left = if (mac) "\u{2190}" else "Left";

const kb_next_tab = [_][]const u8{ zigui.key_command, zigui.key_option, arrow_right };
const kb_prev_tab = [_][]const u8{ zigui.key_command, zigui.key_option, arrow_left };
const kb_goto_tab = [_][]const u8{ zigui.key_command, "1-9" };

const Row = union(enum) {
    bind: struct { label: []const u8, action: keymap.Action },
    fixed: struct { label: []const u8, keys: []const []const u8 },
};
const Group = struct { title: []const u8, rows: []const Row };

const groups = [_]Group{
    .{ .title = "Tabs", .rows = &.{
        .{ .bind = .{ .label = "New tab", .action = .new_tab } },
        .{ .bind = .{ .label = "Close tab", .action = .close_tab } },
        .{ .fixed = .{ .label = "Next tab", .keys = &kb_next_tab } },
        .{ .fixed = .{ .label = "Previous tab", .keys = &kb_prev_tab } },
        .{ .fixed = .{ .label = "Go to tab", .keys = &kb_goto_tab } },
    } },
    .{ .title = "Request", .rows = &.{
        .{ .bind = .{ .label = "Send / Cancel", .action = .send } },
        .{ .bind = .{ .label = "Save request", .action = .save } },
        .{ .bind = .{ .label = "Focus URL", .action = .focus_url } },
    } },
    .{ .title = "Editor", .rows = &.{
        .{ .bind = .{ .label = "Find", .action = .find } },
        .{ .bind = .{ .label = "Go to line", .action = .goto_line } },
    } },
    .{ .title = "Collections", .rows = &.{
        .{ .bind = .{ .label = "New collection", .action = .new_collection } },
        .{ .bind = .{ .label = "New folder", .action = .new_folder } },
        .{ .bind = .{ .label = "New request", .action = .new_request } },
        .{ .bind = .{ .label = "Import collection", .action = .import_collection } },
    } },
    .{ .title = "App", .rows = &.{
        .{ .bind = .{ .label = "Command palette", .action = .palette } },
        .{ .bind = .{ .label = "Switch workspace", .action = .switch_workspace } },
    } },
};

fn label_of(a: keymap.Action) []const u8 {
    return switch (a) {
        .new_tab => "New tab",
        .close_tab => "Close tab",
        .send => "Send / Cancel",
        .save => "Save request",
        .find => "Find",
        .goto_line => "Go to line",
        .palette => "Command palette",
        .new_collection => "New collection",
        .new_folder => "New folder",
        .new_request => "New request",
        .import_collection => "Import collection",
        .focus_url => "Focus URL",
        .switch_workspace => "Switch workspace",
    };
}

// Drain the pending capture: Esc cancels; a valid chord rebinds (rejecting a clash) and persists.
fn capture_tick(app: *App) void {
    const action = app.shortcut_capture orelse return;
    for (zigui.key_presses()) |ev| {
        if (ev.code == .escape and !ev.mods.cmd) {
            app.shortcut_capture = null;
            return;
        }
        if (keymap.is_quit(ev)) {
            app.toast("Ctrl+Q quits Dover, so it can't be a shortcut.", .default);
            app.shortcut_capture = null;
            return;
        }
        if (keymap.capture(ev)) |chord| {
            if (app.keymap.conflict(chord, action)) |other| {
                var buf: [80]u8 = undefined;
                app.toast(std.fmt.bufPrint(&buf, "Already used by {s}", .{label_of(other)}) catch "Shortcut already in use", .destructive);
            } else {
                app.keymap.set(action, chord);
                app.save_settings();
            }
            app.shortcut_capture = null;
            return;
        }
    }
}

pub fn view(f: *Frame, app: *App) *Node {
    capture_tick(app);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, c.section_head("Keyboard shortcuts", "Click a shortcut to rebind it, then press the new keys (Esc cancels). The primary modifier is Cmd on macOS, Ctrl on Windows and Linux.")) catch {};
    for (groups) |g| {
        kids.append(f.arena, spacer(16)) catch {};
        kids.append(f.arena, group_block(f, app, g)) catch {};
    }
    return zigui.col(.{ .pad = .{ .px = 24 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn group_block(f: *Frame, app: *App, g: Group) *Node {
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    for (g.rows, 0..) |r, i| {
        if (i > 0) rows.append(f.arena, c.divider(t)) catch {};
        rows.append(f.arena, shortcut_row(f, app, r)) catch {};
    }
    return zigui.col(.{ .gap = .{ .px = 8 } }, &.{
        zigui.text(g.title, .{ .size = 13, .weight = .medium }),
        zigui.col(.{ .border = t.border, .border_width = 1, .radius = 8 }, rows.toOwnedSlice(f.arena) catch &.{}),
    });
}

// A fixed reference row (nav ranges): label + static caps, no interaction.
fn shortcut_row(f: *Frame, app: *App, r: Row) *Node {
    switch (r) {
        .fixed => |x| return zigui.row(.{ .height = 40, .cross = .center, .justify = .space_between, .pad = .{ .px = 12 }, .gap = .{ .px = 12 } }, &.{
            zigui.text(x.label, .{ .size = 13 }),
            zigui.kbd(f.arena.dupe([]const u8, x.keys) catch &.{}),
        }),
        .bind => |b| return bind_row(f, app, b.label, b.action),
    }
}

const Rebind = struct { app: *App, action: keymap.Action };

fn on_rebind(ctx: ?*anyopaque) void {
    const r: *Rebind = @ptrCast(@alignCast(ctx orelse return));
    r.app.shortcut_capture = r.action; // arm; capture_tick reads the next chord
}

// A rebindable row: the whole row is the click target (a row-wide hover marks it clickable), the
// caps render bare like the fixed rows. While capturing, the caps swap for a prompt to press keys.
fn bind_row(f: *Frame, app: *App, label: []const u8, action: keymap.Action) *Node {
    const t = f.theme;
    const capturing = app.shortcut_capture == action;
    const rc = f.arena.create(Rebind) catch unreachable;
    rc.* = .{ .app = app, .action = action };
    const control: *Node = if (capturing)
        zigui.row(.{ .height = 24, .cross = .center, .pad = .{ .px = 8 }, .radius = 5, .bg = zigui.mix(t.background, t.primary, 0.12) }, &.{
            zigui.text("Press keys\u{2026}", .{ .size = 12, .weight = .medium, .color = t.primary }),
        })
    else
        zigui.kbd(keymap.chips(app.keymap.get(action), f.arena));
    return zigui.row(.{
        .height = 40,
        .cross = .center,
        .justify = .space_between,
        .pad = .{ .px = 12 },
        .gap = .{ .px = 12 },
        .on_click = if (capturing) null else on_rebind,
        .click_ctx = rc,
        .hover_bg = if (capturing) null else zigui.mix(t.background, t.muted, 0.35),
    }, &.{
        zigui.text(label, .{ .size = 13 }),
        control,
    });
}

fn spacer(px: f32) *Node {
    return zigui.col(.{ .height = px }, &.{});
}
