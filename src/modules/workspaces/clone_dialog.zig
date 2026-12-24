const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const Sys = @import("../../platform/sys.zig").Sys;
const modal = @import("../../core/widget/modal.zig");
const git = @import("../sync/git.zig");
const remote_url = @import("../sync/remote_url.zig");
const workspace_registry = @import("../../store/workspace_registry.zig");
const fs_name = @import("../../store/fs_name.zig");
const switcher = @import("switcher.zig");
const alert = @import("../../core/widget/alert_dialog.zig");

// Clone an existing workspace repo into the workspaces dir and switch to it. The clone runs
// on a worker with a static mailbox, like sync; poll() lands it at the top of a frame.

const URL_ID: u32 = 8100;

pub const State = struct {
    open: bool = false,
    url: zigui.TextField = .{},
    focused: bool = false,
};

const Phase = enum(u8) { idle, running, done };

const Outcome = enum { ok, auth, not_found, not_workspace, already, failed };

const MAX_IDS = workspace_registry.MAX;

const Mailbox = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    outcome: Outcome = .failed,
    sys: Sys = undefined,
    parent: [512]u8 = undefined,
    parent_len: usize = 0,
    slug: [96]u8 = undefined,
    slug_len: usize = 0,
    url: [remote_url.URL_MAX]u8 = undefined,
    url_len: usize = 0,
    id: [64]u8 = undefined,
    id_len: usize = 0,
    // A snapshot of the registered workspace ids, taken on submit: the worker must
    // not touch the registry, and the duplicate check must run before the real
    // download so a duplicate never costs the whole repo.
    known: [MAX_IDS][workspace_registry.ID_MAX]u8 = undefined,
    known_lens: [MAX_IDS]usize = undefined,
    known_count: usize = 0,

    fn known_id(self: *const Mailbox, i: usize) []const u8 {
        return self.known[i][0..self.known_lens[i]];
    }
};

var mail: Mailbox = .{};

pub fn busy() bool {
    return mail.phase.load(.acquire) == @backingInt(Phase.running);
}

// Running, or finished and not yet landed: the frames that must keep coming, since a loop
// that idles without input (Android, macOS) would otherwise never run poll().
pub fn pending() bool {
    const p = mail.phase.load(.acquire);
    std.debug.assert(p <= @backingInt(Phase.done));
    std.debug.assert(@backingInt(Phase.idle) == 0);
    return p != @backingInt(Phase.idle);
}

fn worker(m: *Mailbox) void {
    m.outcome = job(m);
    m.phase.store(@backingInt(Phase.done), .release);
    zigui.background.nudge(); // poll() lands it on a frame; a hidden window draws none unasked
}

fn job(m: *Mailbox) Outcome {
    const parent = m.parent[0..m.parent_len];
    const url = m.url[0..m.url_len];
    const dest = m.slug[0..m.slug_len];
    switch (git.probe_workspace(m.sys, parent, url, dest, &m.id, &m.id_len)) {
        .ok => {},
        .auth => return .auth,
        .not_found => return .not_found,
        .not_workspace => return .not_workspace,
        .failed => return .failed,
    }
    for (0..m.known_count) |i| {
        if (std.mem.eql(u8, m.known_id(i), m.id[0..m.id_len])) return .already;
    }
    return switch (git.clone(m.sys, parent, url, dest)) {
        .ok => .ok,
        .auth => .auth,
        .not_found => .not_found,
        .not_workspace => .failed,
        .failed => .failed,
    };
}

pub fn open(app: *App) void {
    const s = &app.clone_dialog;
    s.url.set("");
    s.focused = true;
    s.open = true;
}

fn close(app: *App) void {
    app.clone_dialog.open = false;
    app.clone_dialog.focused = false;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    const s = &app.clone_dialog;
    if (!s.open) return null;
    const cloning = busy();
    return modal.centered(f, .{ .width = 440, .on_dismiss = zigui.on(App, close), .ctx = app }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 12 } }, &.{
            zigui.text("Clone from Git", .{ .size = 16, .weight = .semi_bold }),
            zigui.text("Add a workspace someone already shares as a Git repository.", .{ .size = 13, .muted = true }),
            zigui.text_input(&s.url, .{
                .id = URL_ID,
                .size = .default,
                .placeholder = "git@github.com:team/workspace.git",
                .focused = s.focused,
                .on_focus = zigui.on(App, on_focus),
                .ctx = app,
            }),
            zigui.row(.{ .justify = .flex_end, .gap = .{ .px = 8 } }, &.{
                zigui.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) }),
                zigui.button(if (cloning) "Cloning" else "Clone", .{
                    .variant = .default,
                    .size = .sm,
                    .disabled = cloning,
                    .on_click = zigui.on(App, submit),
                }),
            }),
        }),
    });
}

fn on_focus(app: *App) void {
    app.clone_dialog.focused = true;
}

fn submit(app: *App) void {
    if (busy()) return;
    std.debug.assert(app.registry.len <= workspace_registry.MAX);
    // Before any download: a full list could not register what it brings.
    if (app.registry.len >= workspace_registry.MAX) return app.toast(switcher.FULL_MSG, .destructive);
    const url = std.mem.trim(u8, app.clone_dialog.url.slice(), " ");
    if (url.len == 0) return;
    const parent = app.registry.repo.slice();
    if (url.len > mail.url.len) return app.toast("That URL is too long.", .destructive);
    if (parent.len == 0 or parent.len > mail.parent.len) return;

    var slug_buf: [96]u8 = undefined;
    const slug = slug_from_url(url, &slug_buf);
    if (slug.len == 0) {
        app.toast("That doesn't look like a Git URL.", .destructive);
        return;
    }
    if (exists(app.sys, parent, slug)) {
        app.toast("A workspace folder with that name already exists.", .destructive);
        return;
    }

    mail.sys = app.sys;
    mail.known_count = @min(app.registry.len, MAX_IDS);
    for (0..mail.known_count) |i| {
        const rid = app.registry.entries[i].id.slice();
        const n = @min(rid.len, mail.known[i].len);
        @memcpy(mail.known[i][0..n], rid[0..n]);
        mail.known_lens[i] = n;
    }
    @memcpy(mail.parent[0..parent.len], parent);
    mail.parent_len = parent.len;
    @memcpy(mail.url[0..url.len], url);
    mail.url_len = url.len;
    @memcpy(mail.slug[0..slug.len], slug);
    mail.slug_len = slug.len;
    mail.phase.store(@backingInt(Phase.running), .release);
    const t = std.Thread.spawn(.{}, worker, .{&mail}) catch {
        worker(&mail);
        return;
    };
    t.detach();
}

// Top-of-frame: land a finished clone once. Validate, register, switch.
pub fn poll(app: *App) void {
    if (mail.phase.load(.acquire) != @backingInt(Phase.done)) return;
    const outcome = mail.outcome;
    mail.phase.store(@backingInt(Phase.idle), .release);
    switch (outcome) {
        .ok => land(app),
        .not_workspace => alert.show(
            app,
            "Not a Dover workspace",
            "That repository is reachable, but there is no Dover workspace inside it. Nothing was downloaded beyond a quick look.",
            "Point the URL at a repository created by Dover's own git sync.",
        ),
        .already => alert.show(
            app,
            "Already on this machine",
            "That exact workspace is already registered here, so cloning it again was skipped before any download.",
            "Switch to it from the workspace menu.",
        ),
        .auth => alert.show(
            app,
            "Git couldn't authenticate",
            "The remote refused this machine's credentials, so nothing was cloned.",
            "Check your access in a terminal (for example, run git ls-remote with that URL), then try again.",
        ),
        .not_found => alert.show(
            app,
            "Repository not reachable",
            "Nothing answered at that address, or this machine doesn't have access to it. Nothing was cloned.",
            "Check the URL and your access, then try again.",
        ),
        .failed => alert.show(
            app,
            "Clone didn't finish",
            "Git reported a problem while cloning. Nothing was added.",
            "Details are in the log.",
        ),
    }
}

fn land(app: *App) void {
    var pathbuf: [640]u8 = undefined;
    const dest = std.fmt.bufPrint(&pathbuf, "{s}/{s}", .{ mail.parent[0..mail.parent_len], mail.slug[0..mail.slug_len] }) catch return;
    const id = mail.id[0..mail.id_len];

    // The probe validated + dedup'd before the download, but a workspace could have
    // been added while the clone ran; the invariant (one dir per id) stays guarded.
    if (id.len == 0 or app.registry.find(id) != null) {
        std.Io.Dir.cwd().deleteTree(app.sys.io, dest) catch {};
        app.toast("That workspace is already added here.", .destructive);
        return;
    }
    // The list can fill while the clone runs; discover would skip the folder and leave it behind.
    if (app.registry.len >= workspace_registry.MAX) {
        std.Io.Dir.cwd().deleteTree(app.sys.io, dest) catch {};
        app.toast(switcher.FULL_MSG, .destructive);
        return;
    }

    workspace_registry.discover(app.sys, app.registry.repo.slice(), app.registry);
    workspace_registry.save(app.sys, app.registry);
    close(app);
    if (switcher.switch_to(app, id) == .refused) {
        app.toast("Cloned, but couldn't open the workspace.", .destructive);
        return;
    }
    app.toast("Workspace cloned", .success);
}

fn exists(sys: Sys, parent: []const u8, slug: []const u8) bool {
    var buf: [640]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ parent, slug }) catch return true;
    var dir = std.Io.Dir.cwd().openDir(sys.io, p, .{}) catch return false;
    dir.close(sys.io);
    return true;
}

// The repo's basename, minus a .git suffix, sanitized to the on-disk slug alphabet.
fn slug_from_url(url: []const u8, buf: []u8) []const u8 {
    var tail = std.mem.trimEnd(u8, url, "/");
    if (std.mem.endsWith(u8, tail, ".git")) tail = tail[0 .. tail.len - 4];
    var start: usize = 0;
    for (tail, 0..) |c, i| {
        if (c == '/' or c == ':') start = i + 1;
    }
    const base = tail[start..];
    var n: usize = 0;
    var dash = false;
    for (base) |c| {
        if (n >= buf.len) break;
        if (std.ascii.isAlphanumeric(c)) {
            buf[n] = std.ascii.toLower(c);
            n += 1;
            dash = false;
        } else if (!dash and n > 0) {
            buf[n] = '-';
            n += 1;
            dash = true;
        }
    }
    while (n > 0 and buf[n - 1] == '-') n -= 1;
    if (n == 0 or !fs_name.reserved(buf[0..n])) return buf[0..n];
    // A device name on Windows ("con", "nul"): escaped the way the store names its files.
    var marked: [16]u8 = undefined;
    const out = fs_name.file_name(&marked, buf[0..n], "") catch return buf[0..0];
    if (out.len > buf.len) return buf[0..0];
    @memcpy(buf[0..out.len], out);
    std.debug.assert(!fs_name.reserved(buf[0..out.len]));
    return buf[0..out.len];
}

const testing = std.testing;

test "slug_from_url handles ssh, https, and trailing forms" {
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("team-api", slug_from_url("git@github.com:org/Team_API.git", &buf));
    try testing.expectEqualStrings("workspace", slug_from_url("https://gitlab.com/group/workspace", &buf));
    try testing.expectEqualStrings("repo", slug_from_url("https://host/x/repo.git/", &buf));
    try testing.expectEqualStrings("", slug_from_url("", &buf));
}

test "slug_from_url never names a Windows device" {
    var buf: [96]u8 = undefined;
    for ([_][]const u8{ "https://host/x/con.git", "git@host:x/NUL.git", "https://host/com1/", "https://host/aux" }) |url| {
        const slug = slug_from_url(url, &buf);
        try testing.expect(slug.len > 0);
        try testing.expect(!fs_name.reserved(slug));
    }
    try testing.expectEqualStrings("console", slug_from_url("https://host/x/console.git", &buf));
}
