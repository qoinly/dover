const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const vars_recovery = @import("../../store/vars_recovery.zig");
const confirm_dialog = @import("../../core/widget/confirm_dialog.zig");

const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// What shows in place of the variables when they didn't open: why, and the ways back. Bringing
// them back from sync comes first when the add-on can; starting fresh asks before it does
// anything, keeps the old file and never deletes it.
pub const Copy = struct {
    title: []const u8,
    body: []const u8,
    kept: []const u8 = "", // "Older variable files kept on this device: N", or empty
};

pub fn copy(a: std.mem.Allocator, p: vars_recovery.Problem, kept: usize, stuck: bool) Copy {
    std.debug.assert(kept < 1 << 32);
    const c: Copy = switch (p) {
        // Sealed under a key the add-on holds and hasn't unlocked yet.
        .none => .{
            .title = "Waiting for this workspace's key",
            .body = "Its variables are sealed with a key this device gets with the next sync.",
        },
        .unavailable => if (stuck) .{
            .title = "Variables unavailable",
            .body = "This device's keychain couldn't be opened the last few times Dover " ++
                "started. Starting fresh makes a new key, and keeps the old one and its file.",
        } else .{
            .title = "Variables unavailable",
            .body = "This device's keychain or variable store couldn't be opened. Try again " ++
                "after restarting Dover.",
        },
        .lost_key => .{
            .title = "Variables can't be opened on this device",
            .body = "They were saved with a key this device no longer has, for example after " ++
                "restoring a backup on a new phone.",
        },
        .unreadable => .{
            .title = "Variables can't be opened on this device",
            .body = "They were saved with a key this device doesn't have, for example after " ++
                "restoring a backup on a new device, or the file is damaged.",
        },
    };
    var out = c;
    if (kept > 0) {
        const line = "Older variable files kept on this device: {d}";
        out.kept = std.fmt.allocPrint(a, line, .{kept}) catch "";
    }
    std.debug.assert(out.title.len > 0 and out.body.len > 0);
    return out;
}

// The phone's Envs screen.
pub fn mobile_view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const c = copy(f.arena, app.vars_problem, app.vars_kept, app.vars_stuck);
    var kids: std.ArrayList(*Node) = .empty;
    const body_size: f32 = if (builtin.os.tag == .ios) 15 else 14;
    const quiet = t.muted_foreground;
    const head = zigui.text(c.title, .{
        .size = 17,
        .weight = .semi_bold,
        .color = t.foreground,
        .heading = true,
    });
    kids.append(f.arena, head) catch {};
    kids.append(f.arena, zigui.text(c.body, .{ .size = body_size, .color = quiet })) catch {};
    if (c.kept.len > 0) {
        kids.append(f.arena, zigui.text(c.kept, .{ .size = 13, .color = quiet })) catch {};
    }
    if (vars_recovery.can_start_over(app.vars_problem, app.vars_stuck)) {
        const lead = lead_action(app);
        if (lead) |l| if (l.note.len > 0) {
            const note = zigui.text(l.note, .{ .size = body_size, .color = t.foreground });
            kids.append(f.arena, note) catch {};
        };
        kids.append(f.arena, zigui.col(.{ .height = 8 }, &.{})) catch {};
        if (lead) |l| kids.append(f.arena, zigui.adaptive.button(.{
            .label = l.label,
            .on_click = l.run,
            .ctx = app,
        })) catch {};
        kids.append(f.arena, zigui.adaptive.button(.{
            .label = start_label(app),
            .style = if (lead != null) .gray else .prominent,
            .on_click = zigui.on(App, ask_start_fresh),
            .ctx = app,
        })) catch {};
    }
    std.debug.assert(kids.items.len >= 2);
    return zigui.col(.{
        .cross = .flex_start,
        .gap = .{ .px = 10 },
        .pad = .{ .px = 24 },
    }, kids.items);
}

// The desktop Variables panel.
pub fn desktop_view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const c = copy(f.arena, app.vars_problem, app.vars_kept, app.vars_stuck);
    var kids: std.ArrayList(*Node) = .empty;
    const head = zigui.text(c.title, .{ .size = 14, .weight = .semi_bold, .heading = true });
    kids.append(f.arena, head) catch {};
    kids.append(f.arena, zigui.text(c.body, .{ .size = 13, .muted = true })) catch {};
    if (c.kept.len > 0) {
        kids.append(f.arena, zigui.text(c.kept, .{ .size = 12, .muted = true })) catch {};
    }
    if (vars_recovery.can_start_over(app.vars_problem, app.vars_stuck)) {
        const lead = lead_action(app);
        if (lead) |l| if (l.note.len > 0) {
            kids.append(f.arena, zigui.text(l.note, .{ .size = 13 })) catch {};
        };
        var row: std.ArrayList(*Node) = .empty;
        if (lead) |l| row.append(f.arena, zigui.button(l.label, .{
            .size = .sm,
            .on_click = l.run,
            .ctx = app,
        })) catch {};
        row.append(f.arena, zigui.button(start_label(app), .{
            .variant = if (lead != null) .outline else .default,
            .size = .sm,
            .on_click = zigui.on(App, ask_start_fresh),
            .ctx = app,
        })) catch {};
        kids.append(f.arena, zigui.col(.{ .height = 6 }, &.{})) catch {};
        kids.append(f.arena, zigui.row(.{ .gap = .{ .px = 8 } }, row.items)) catch {};
    }
    std.debug.assert(kids.items.len >= 2);
    return zigui.col(.{
        .grow = 1,
        .cross = .center,
        .justify = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 24 },
        .bg = t.background,
    }, kids.items);
}

// "anyway": nothing says the old key is gone, only that it keeps failing.
fn start_label(app: *App) []const u8 {
    return if (app.vars_problem == .unavailable) "Start Fresh Anyway" else "Start Fresh";
}

// The action offered before Start Fresh: what clears the way to a restore (with why), else the
// restore itself; null when the add-on can't restore these variables.
const Lead = struct { label: []const u8, run: zigui.ClickFn, note: []const u8 = "" };

fn lead_action(app: *App) ?Lead {
    if (app.vars_recover_blocker()) |b| {
        return .{ .label = b.label, .run = zigui.on(App, unblock), .note = b.reason };
    }
    if (!app.can_recover_vars()) return null;
    return .{ .label = "Restore from Sync", .run = zigui.on(App, ask_recover) };
}

fn unblock(app: *App) void {
    app.unblock_recover_vars();
}

const kept_aside = "The file that can't be opened stays on this device, and opens again if " ++
    "its key comes back.";

fn ask_recover(app: *App) void {
    std.debug.assert(app.can_recover_vars());
    confirm_dialog.ask(app, "Restore variables from sync?", kept_aside, zigui.on(App, recover));
    app.confirm.confirm_label = "Restore";
}

// Only from the dialog's confirm, as start_fresh.
fn recover(app: *App) void {
    if (app.recover_vars()) {
        app.toast("Getting your variables from sync.", .success);
    } else if (app.vars_ok) {
        const no_sync = "Started with empty variables, but sync couldn't start. Try Sync Now.";
        app.toast(no_sync, .destructive);
    } else {
        const failed = "Couldn't restore the variables. The old file is still on this device.";
        app.toast(failed, .destructive);
    }
}

fn ask_start_fresh(app: *App) void {
    std.debug.assert(vars_recovery.can_start_over(app.vars_problem, app.vars_stuck));
    confirm_dialog.ask(app, "Start with empty variables?", kept_aside, zigui.on(App, start_fresh));
    app.confirm.confirm_label = "Start Fresh";
}

// Only from the dialog's confirm: the one way a key or a variable file is replaced.
fn start_fresh(app: *App) void {
    if (app.start_vars_fresh()) {
        app.toast("Started with empty variables.", .success);
    } else {
        app.toast("Couldn't start fresh. The old file is still on this device.", .destructive);
    }
}

test "the recovery copy names the reason and counts the files kept aside" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lost = copy(a, .lost_key, 0, false);
    try std.testing.expect(std.mem.indexOf(u8, lost.body, "no longer has") != null);
    try std.testing.expectEqualStrings("", lost.kept);
    const unreadable = copy(a, .unreadable, 2, false);
    const two = "Older variable files kept on this device: 2";
    try std.testing.expectEqualStrings(two, unreadable.kept);
    const off = copy(a, .unavailable, 0, false);
    try std.testing.expectEqualStrings("Variables unavailable", off.title);
    const stuck = copy(a, .unavailable, 0, true);
    try std.testing.expect(std.mem.indexOf(u8, stuck.body, "new key") != null);
}
