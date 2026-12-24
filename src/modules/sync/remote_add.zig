const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const modal = @import("../../core/widget/modal.zig");
const btn = @import("../../core/widget/button.zig");
const fonts = @import("../../core/theme/fonts.zig");
const remote_url = @import("remote_url.zig");
const git_job = @import("git_job.zig");
const sync_mod = @import("sync.zig");

// Add a remote to a Git workspace made on this computer, so its first sync has somewhere to push.
// The command runs on the git worker (git_job), which holds the git lock while it does.

const NAME_ID: u32 = 8240;
const URL_ID: u32 = 8241;

pub const State = struct {
    open: bool = false,
    name: zigui.TextField = .{},
    url: zigui.TextField = .{},
    focus: u32 = 0,
    err: []const u8 = "",
    // This dialog started the job on the git worker and waits for its outcome.
    waiting: bool = false,
    // The added remote's name, for the toast once the dialog is gone.
    added_buf: [remote_url.NAME_MAX]u8 = undefined,
    added_len: usize = 0,
};

pub fn open(app: *App) void {
    if (app.sync_method != .git) return;
    const s = &app.remote_add;
    s.name.set("origin");
    s.url.set("");
    s.err = "";
    s.waiting = false;
    s.focus = URL_ID;
    s.open = true;
}

fn close(app: *App) void {
    const s = &app.remote_add;
    if (s.waiting) return; // the outcome still has to land here
    s.open = false;
    s.focus = 0;
}

fn typed(field: *const zigui.TextField) []const u8 {
    return std.mem.trim(u8, field.slice(), " ");
}

// Why the form can't be sent yet, judged once both fields hold something.
fn problem(name: []const u8, url: []const u8) ?[]const u8 {
    return remote_url.name_problem(name) orelse remote_url.url_problem(url);
}

fn submit(app: *App) void {
    const s = &app.remote_add;
    if (s.waiting) return;
    const name = typed(&s.name);
    const url = typed(&s.url);
    if (problem(name, url)) |why| {
        s.err = why;
        return;
    }
    switch (git_job.start(app, .remote_add, &.{ name, url })) {
        .started => {
            s.err = "";
            s.waiting = true;
            @memcpy(s.added_buf[0..name.len], name);
            s.added_len = name.len;
        },
        .busy => s.err = "Git is busy. Try again in a moment.",
        .not_git => s.err = "This workspace isn't a Git repository anymore.",
        .failed => s.err = "Git couldn't add the remote.",
    }
}

// Top of frame, after git_job.poll: the outcome of the job this dialog started.
pub fn poll(app: *App) void {
    const s = &app.remote_add;
    if (!s.waiting or git_job.busy()) return;
    const r = git_job.take() orelse return;
    s.waiting = false;
    if (r.op != .remote_add) {
        s.err = "Git couldn't add the remote.";
        return;
    }
    const name = s.added_buf[0..s.added_len];
    switch (r.outcome) {
        .ok => {
            s.open = false;
            s.focus = 0;
            if (r.here) sync_mod.refresh(app);
            var buf: [160]u8 = undefined;
            const said = std.fmt.bufPrint(&buf, "Added {s}. Sync now pushes this workspace to it.", .{name}) catch "Remote added.";
            app.toast(said, .success);
        },
        .exists => s.err = "This workspace already has a remote by that name.",
        .invalid => s.err = problem(typed(&s.name), typed(&s.url)) orelse "Git couldn't add the remote.",
        else => s.err = "Git couldn't add the remote.",
    }
}

// The focused field keeps Enter, Escape and Tab for itself and hands them on here: Enter is
// Add Remote, Escape is Cancel, Tab and Shift+Tab move between the two fields.
pub fn field_special(app: *App, k: zigui.FieldKey) bool {
    const s = &app.remote_add;
    if (!s.open) return false;
    switch (k) {
        .enter => submit(app),
        .escape => close(app),
        .tab, .shift_tab => s.focus = if (s.focus == NAME_ID) URL_ID else NAME_ID,
        else => return false,
    }
    return true;
}

fn focus_name(app: *App) void {
    app.remote_add.focus = NAME_ID;
    app.remote_add.err = "";
}

fn focus_url(app: *App) void {
    app.remote_add.focus = URL_ID;
    app.remote_add.err = "";
}

fn hint(url: []const u8) []const u8 {
    const k = if (url.len > 0) remote_url.kind(url) else null;
    return if (k) |kk| switch (kk) {
        .https => "HTTPS. Git's credential helper asks for your sign-in the first time.",
        .ssh => "SSH. Signs in with your SSH key.",
        .local => "A folder on this computer. Use one you trust: its Git hooks run when you sync.",
    } else "HTTPS, SSH (git@host:team/repo.git) or a folder on this computer.";
}

pub fn view(f: *Frame, app: *App) ?*Node {
    const s = &app.remote_add;
    if (!s.open) return null;
    for (zigui.key_presses()) |ev| switch (ev.code) {
        .escape => close(app),
        .enter => submit(app),
        .char, .backspace => s.err = "",
        else => {},
    };
    const t = f.theme;
    const name = typed(&s.name);
    const url = typed(&s.url);
    const live = if (name.len == 0 or url.len == 0) null else problem(name, url);
    const err = if (s.err.len > 0) s.err else live orelse "";
    const known = url.len > 0 and remote_url.kind(url) != null;

    var body: std.ArrayList(*Node) = .empty;
    body.append(f.arena, zigui.row(.{ .gap = .{ .px = 8 } }, &.{
        zigui.col(.{ .width = 120, .shrink = 0, .gap = .{ .px = 4 } }, &.{
            zigui.text("Name", .{ .size = 12, .muted = true }),
            zigui.text_input(&s.name, .{
                .id = NAME_ID,
                .placeholder = "origin",
                .focused = s.focus == NAME_ID,
                .on_focus = zigui.on(App, focus_name),
                .ctx = app,
                .invalid = name.len > 0 and remote_url.name_problem(name) != null,
            }),
        }),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 4 } }, &.{
            zigui.text("URL", .{ .size = 12, .muted = true }),
            zigui.text_input(&s.url, .{
                .id = URL_ID,
                .placeholder = "https://github.com/team/api.git",
                .focused = s.focus == URL_ID,
                .on_focus = zigui.on(App, focus_url),
                .ctx = app,
                .font_family = fonts.mono,
                .invalid = url.len > 0 and remote_url.url_problem(url) != null,
            }),
        }),
    })) catch {};
    if (err.len > 0) {
        body.append(f.arena, zigui.text(err, .{ .size = 12, .color = t.destructive })) catch {};
    } else if (known) {
        body.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 6 } }, &.{
            zigui.icon(.check, .{ .size = 12, .color = t.success }),
            zigui.text(hint(url), .{ .size = 12, .muted = true }),
        })) catch {};
    } else {
        body.append(f.arena, zigui.text(hint(url), .{ .size = 12, .muted = true })) catch {};
    }

    return modal.centered(f, .{ .width = 520, .on_dismiss = zigui.on(App, close), .ctx = app, .escape = false }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, &.{
            zigui.row(.{ .cross = .center, .justify = .space_between }, &.{
                zigui.text("Add a remote", .{ .size = 16, .weight = .semi_bold }),
                btn.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Close", .on_click = zigui.on(App, close) }),
            }),
            zigui.text("Where this workspace pushes its commits. Dover never stores a password.", .{ .size = 13, .muted = true }),
        }),
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 8 } }, body.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{}, &.{
            zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
            zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .flex_end, .gap = .{ .px = 8 } }, &.{
                btn.button("Cancel", .{ .variant = .outline, .size = .sm, .disabled = s.waiting, .on_click = zigui.on(App, close) }),
                btn.button(if (s.waiting) "Adding" else "Add Remote", .{
                    .variant = .default,
                    .size = .sm,
                    .icon = if (s.waiting) .loader_pinwheel else .plus,
                    .disabled = s.waiting or name.len == 0 or url.len == 0 or live != null,
                    .on_click = zigui.on(App, submit),
                }),
            }),
        }),
    });
}

test "the form names what is wrong with the name first, then the URL" {
    try std.testing.expectEqualStrings("A remote name can't start with a dash.", problem("-x", "https://h/r.git").?);
    try std.testing.expectEqualStrings("Use https:// so nothing you send travels unencrypted.", problem("origin", "http://h/r.git").?);
    try std.testing.expect(problem("origin", "git@github.com:team/api.git") == null);
}

test "the hint follows the kind of URL typed" {
    try std.testing.expect(std.mem.startsWith(u8, hint("https://h/r.git"), "HTTPS."));
    try std.testing.expect(std.mem.startsWith(u8, hint("git@h:t/r.git"), "SSH."));
    try std.testing.expect(std.mem.startsWith(u8, hint(""), "HTTPS, SSH"));
}
