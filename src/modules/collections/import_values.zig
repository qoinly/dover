const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const modal = @import("../../core/widget/modal.zig");
const btn = @import("../../core/widget/button.zig");
const importer = @import("import/import.zig");

// Importing a Dover bundle whose variable values are sealed: ask for the passphrase, or skip
// and import the variables by name with empty values. A wrong passphrase keeps the prompt up.
// Desktop: a modal with a masked field. Touch: the platform alert with a field, its choice
// landed from App.tick once the alert has gone (the import changes the store).
const PASS_ID: u32 = 6110; // and 6111, which the touch alert's clear uses
const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

const Choice = enum { none, import, skip, cancel };

pub const State = struct {
    open: bool = false,
    file: [512]u8 = undefined,
    file_len: usize = 0,
    pass: zigui.TextField = .{},
    focused: bool = false,
    reveal: bool = false,
    err: []const u8 = "",
    // The passphrase was right but the file was changed after the export: its values stay
    // shut, and only an import without them is offered.
    tampered: bool = false,
    alert: zigui.cupertino.PullDownState = .{},
    choice: Choice = .none,

    fn path(self: *const State) []const u8 {
        return self.file[0..self.file_len];
    }
};

pub fn open(app: *App, path: []const u8) void {
    const s = &app.import_values;
    scrub(s);
    const n = @min(path.len, s.file.len);
    @memcpy(s.file[0..n], path[0..n]);
    s.file_len = n;
    s.focused = true;
    s.reveal = false;
    s.err = "";
    s.tampered = false;
    s.alert = .{};
    s.choice = .none;
    s.open = true;
}

// The passphrase sits in this buffer as plaintext; do not leave it there.
fn scrub(s: *State) void {
    std.crypto.secureZero(u8, &s.pass.buf);
    s.pass.len = 0;
}

fn close(app: *App) void {
    scrub(&app.import_values);
    app.import_values.open = false;
}

fn cancel(app: *App) void {
    close(app);
}

// With the passphrase; a wrong one keeps the prompt up with the reason.
fn submit(app: *App) void {
    const s = &app.import_values;
    if (s.pass.len == 0) {
        s.err = "Enter the passphrase, or skip the values.";
        return;
    }
    importer.finish(app, s.path(), s.pass.slice()) catch |e| switch (e) {
        error.AuthFailed => {
            s.err = "Wrong passphrase.";
            if (is_mobile) s.alert = .{}; // the alert comes back with the reason
            return;
        },
        error.Tampered => {
            scrub(s);
            s.tampered = true;
            s.err = "";
            if (is_mobile) s.alert = .{};
            return;
        },
        else => {
            close(app);
            app.toast("Couldn't import that file.", .destructive);
            return;
        },
    };
    close(app);
}

fn skip(app: *App) void {
    const s = &app.import_values;
    close(app);
    importer.finish(app, s.path(), null) catch app.toast("Couldn't import that file.", .destructive);
}

const tampered_message = "This file was changed after it was exported, so its values can't be restored.";

pub fn view(f: *Frame, app: *App) ?*Node {
    const s = &app.import_values;
    if (!s.open) return null;
    if (is_mobile) return alert_view(f, app);
    if (s.tampered) return tampered_view(f, app);
    return modal.centered(f, .{
        .width = 460,
        .on_dismiss = zigui.on(App, cancel),
        .ctx = app,
    }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, &.{
            zigui.row(.{ .cross = .center, .justify = .space_between }, &.{
                zigui.text("Variable values", .{ .size = 16, .weight = .semi_bold }),
                btn.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .on_click = zigui.on(App, cancel) }),
            }),
            zigui.text(message, .{ .size = 13, .muted = true }),
        }),
        body(f, app),
        zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{}),
        zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .space_between }, &.{
            btn.button("Skip Values", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, skip) }),
            btn.button("Import", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, submit) }),
        }),
    });
}

// Desktop: the file was changed; Cancel, or import it without its values.
fn tampered_view(f: *Frame, app: *App) *Node {
    return modal.centered(f, .{
        .width = 460,
        .on_dismiss = zigui.on(App, cancel),
        .ctx = app,
    }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, &.{
            zigui.row(.{ .cross = .center, .justify = .space_between }, &.{
                zigui.text("Values can't be restored", .{ .size = 16, .weight = .semi_bold }),
                btn.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .on_click = zigui.on(App, cancel) }),
            }),
            zigui.text(tampered_message, .{ .size = 13, .muted = true }),
        }),
        zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{}),
        zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .space_between }, &.{
            btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, cancel) }),
            btn.button("Import Without Values", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, skip) }),
        }),
    });
}

const message = "This bundle carries its variable values, protected by a passphrase. Enter it to " ++
    "fill them in, or skip to import the variable names with empty values.";

fn body(f: *Frame, app: *App) *Node {
    const s = &app.import_values;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.text("Passphrase", .{ .size = 12, .muted = true })) catch {};
    kids.append(f.arena, zigui.text_input(&s.pass, .{
        .id = PASS_ID,
        .size = .default,
        .placeholder = "",
        .focused = s.focused,
        .on_focus = zigui.on(App, focus),
        .ctx = app,
        .kind = .password,
        .reveal = s.reveal,
        .on_reveal_toggle = zigui.on(App, toggle_reveal),
        .invalid = s.err.len > 0,
    })) catch {};
    if (s.err.len > 0) kids.append(f.arena, zigui.text(s.err, .{ .size = 12, .color = f.theme.destructive })) catch {};
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 6 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn focus(app: *App) void {
    app.import_values.focused = true;
    app.import_values.err = "";
}
fn toggle_reveal(app: *App) void {
    app.import_values.reveal = !app.import_values.reveal;
}

fn alert_view(f: *Frame, app: *App) *Node {
    const s = &app.import_values;
    if (s.tampered) return zigui.adaptive.alert(f, .{
        .state = &s.alert,
        .title = "Values can't be restored",
        .message = tampered_message,
        .actions = &.{
            .{ .label = "Cancel", .style = .cancel },
            .{ .label = "Import Without Values", .preferred = true },
        },
        .on_pick = picked,
        .on_close = closed,
        .ctx = app,
    });
    const msg = if (s.err.len > 0)
        std.fmt.allocPrint(f.arena, "{s} {s}", .{ s.err, message }) catch message
    else
        message;
    return zigui.adaptive.alert(f, .{
        .state = &s.alert,
        .title = "Variable values",
        .message = msg,
        .field = .{ .text = &s.pass, .id = PASS_ID, .placeholder = "Passphrase", .secure = true },
        .actions = &.{
            .{ .label = "Skip Values", .style = .cancel },
            .{ .label = "Import", .preferred = true },
        },
        .on_pick = picked,
        .on_close = closed,
        .ctx = app,
    });
}

fn picked(ctx: ?*anyopaque, index: usize) void {
    const s = &@as(*App, @ptrCast(@alignCast(ctx.?))).import_values;
    if (s.tampered) {
        s.choice = if (index == 1) .skip else .cancel;
        return;
    }
    s.choice = if (index == 1) .import else .skip;
}

fn closed(ctx: ?*anyopaque, _: ?usize) void {
    const s = &@as(*App, @ptrCast(@alignCast(ctx.?))).import_values;
    if (s.choice == .none) s.choice = if (s.tampered) .cancel else .skip;
}

// Runs from App.tick, before the body builds on the store: a choice made in the touch alert.
pub fn land(app: *App) void {
    const s = &app.import_values;
    if (!s.open or s.choice == .none) return;
    const choice = s.choice;
    s.choice = .none;
    switch (choice) {
        .import => submit(app),
        .skip => skip(app),
        .cancel => close(app),
        .none => unreachable,
    }
}
