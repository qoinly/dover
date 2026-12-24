const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const VarStore = @import("../../store/VarStore.zig");
const file_consent = @import("../../store/file_consent.zig");
const file_gate = @import("../../net/file_gate.zig");
const builder = @import("../../net/http/builder.zig");
const modal = @import("../../core/widget/modal.zig");
const fonts = @import("../../core/theme/fonts.zig");
const addon = @import("addon");
const git_probe = @import("git_probe.zig");

// Asking before a request from elsewhere reads a file on this device. A workspace fed from
// outside (a synced copy, a git upstream, an import) can hold a request someone else wrote, naming
// ~/.ssh/id_rsa and a URL they read; Send would upload the key. Each such path is read only once
// the user allows it here for the host it goes to (or picked it here); the answer is kept on this
// device (store/file_consent). Local and git workspaces read files without asking.

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

pub const State = struct {
    open: bool = false,
    asked: file_gate.Refused = .{}, // the file and host the prompt names
    alert: zigui.cupertino.PullDownState = .{}, // the touch alert's animation
    // Set while Allow sends again, and whether that send asked about a second file: the first
    // alert's close then leaves the new prompt open.
    in_allow: bool = false,
    asked_again: bool = false,
    // Allow sent the request: a phone opens its Response screen then, not before the prompt.
    sent: bool = false,
    // The workspace and host an upload pick is for, taken as the picker opened.
    pick_ws: [64]u8 = undefined,
    pick_ws_len: u8 = 0,
    pick_host: [file_consent.HOST_MAX]u8 = undefined,
    pick_host_len: u16 = 0,
};

// The gate for the active workspace: open unless it takes requests from elsewhere. It refuses
// quietly; the prompt comes from ask_first, before any script runs.
// Known limit: a workspace folder that arrives by copy, unzip or a cloud drive, with no git
// remote, carries no sign of where it came from and is not gated.
pub fn gate(app: *App) file_gate.Gate {
    const ws = app.workspace_id();
    if (ws.len == 0) return .{};
    const synced = !app.file_consent.view().fed(ws) and (addon_synced(app, ws) or git_shared(app));
    if (synced) app.file_consent.mark_fed(app.sys.io, ws); // kept even if the sync is left
    const g = file_gate.for_workspace(app.file_consent.view(), ws, synced, null);
    std.debug.assert(g.refused == null);
    return g;
}

// Objects from another device mark a workspace as they land (App.apply_object); one an older
// build synced is known by the addon's own record of it.
fn addon_synced(app: *App, ws: []const u8) bool {
    if (comptime !@hasDecl(addon, "workspace_fed")) return false;
    return addon.workspace_fed(app, ws);
}

// A git workspace with a remote, or a fetch, took commits others pushed, and pulls before this
// build left no mark. One Dover treats as local counts when a repo above it does, a dotfiles
// repo at the home folder aside. Answered off the UI thread (git_probe); until it answers for
// this workspace, it counts as gated.
fn git_shared(app: *App) bool {
    return git_probe.shared(app);
}

// An upload pick: where the request goes is taken as the picker opens, since a phone's pick lands
// frames later, maybe on another tab. The file is then allowed for that host only, so
// another author's request naming the same path with its own URL still asks. With no host yet,
// nothing is kept and Send asks.
pub fn pick_started(app: *App) void {
    const s = &app.file_prompt;
    s.pick_ws_len = 0;
    s.pick_host_len = 0;
    const ws = app.workspace_id();
    if (ws.len == 0 or ws.len > s.pick_ws.len) return;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    var host_buf: [file_consent.HOST_MAX]u8 = undefined;
    const host = active_host(app, arena.allocator(), &host_buf) orelse return;
    @memcpy(s.pick_ws[0..ws.len], ws);
    s.pick_ws_len = @intCast(ws.len);
    @memcpy(s.pick_host[0..host.len], host);
    s.pick_host_len = @intCast(host.len);
    std.debug.assert(s.pick_host_len > 0);
}

pub fn pick_landed(app: *App, path: []const u8) void {
    const s = &app.file_prompt;
    defer s.pick_host_len = 0;
    if (s.pick_host_len == 0) return;
    std.debug.assert(s.pick_ws_len > 0);
    approve_path(app, s.pick_ws[0..s.pick_ws_len], path, .send, s.pick_host[0..s.pick_host_len]);
}

// A .proto picked on this device: allowed to load.
pub fn picked_proto(app: *App, path: []const u8) void {
    const ws = app.workspace_id();
    if (ws.len == 0) return;
    approve_path(app, ws, path, .load, "");
}

// A descriptor set this device wrote itself (gRPC reflection's cache): loading it needs no ask.
pub fn own_proto(app: *App, path: []const u8) void {
    picked_proto(app, path);
}

fn approve_path(app: *App, ws: []const u8, path: []const u8, use: file_gate.Use, host: []const u8) void {
    std.debug.assert(use == .load or host.len > 0);
    std.debug.assert(ws.len > 0);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = file_gate.resolve(app.sys.io, path, &buf) catch return;
    std.debug.assert(real.len > 0);
    var sb: file_gate.ScopeBuf = undefined;
    app.file_consent.approve(app.sys.io, ws, file_gate.scope_of(use, host, &sb), real) catch {};
}

// The host the active request tab goes to as it stands, or null when it has none yet.
fn active_host(app: *App, a: std.mem.Allocator, buf: *[file_consent.HOST_MAX]u8) ?[]const u8 {
    if (app.active_tab >= app.tabs.len) return null;
    const tab = app.tabs[app.active_tab];
    if (tab.kind != .request) return null;
    const base = tab.request orelse &model.Request.blank;
    const eff = app.editors.apply_to(base);
    const rid = @import("../../net/send.zig").active_rid(app) orelse "";
    const place = app.store.place_of(a, rid) catch &.{};
    const map = if (app.vars_ok) app.var_store.resolve(a, place) catch VarStore.Map{} else VarStore.Map{};
    const url = builder.final_url(app.sys, a, eff, map) catch return null;
    const host = file_gate.host_of(url, buf);
    return if (host.len > 0) host else null;
}

// Open the prompt for the first file `req` would read that isn't allowed for where it goes, and
// say so; the send then waits for the answer. Runs with the send's own variables, before its
// pre-request script, so Allow sends once. A script that points the request at another host is
// caught by the read itself, which then stops the send.
pub fn ask_first(app: *App, req: *const model.Request, map: VarStore.Map) bool {
    git_probe.settle(app);
    const g = gate(app);
    const consent = g.consent orelse return false;
    std.debug.assert(g.workspace_id.len > 0);
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var host_buf: [file_consent.HOST_MAX]u8 = undefined;
    const url = builder.final_url(app.sys, a, req.*, map) catch {
        app.toast("Send stopped: couldn't work out where this request goes.", .destructive);
        return true;
    };
    const host = file_gate.host_of(url, &host_buf);
    var it: file_gate.PathIterator = .{ .req = req };
    var guard: u32 = 0;
    while (it.next()) |item| : (guard += 1) {
        std.debug.assert(guard < 1 << 16);
        // The send substitutes variables in an upload's path, not in a .proto's.
        const path = switch (item.use) {
            .load => item.template,
            .send => builder.resolve_vars(app.sys, a, item.template, map) catch continue,
        };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        // A missing or odd file reads nothing: the send reports it.
        const real = file_gate.resolve(app.sys.io, path, &buf) catch continue;
        var sb: file_gate.ScopeBuf = undefined;
        if (consent.approved(g.workspace_id, file_gate.scope_of(item.use, host, &sb), real)) continue;
        ask(app, item.use, real, host);
        return true;
    }
    return false;
}

fn ask(app: *App, use: file_gate.Use, real: []const u8, host: []const u8) void {
    const s = &app.file_prompt;
    s.asked.set(use, real, host);
    s.open = true;
    s.alert = .{};
    if (s.in_allow) s.asked_again = true;
    std.debug.assert(s.asked.path_len > 0);
}

fn close(app: *App) void {
    app.file_prompt.open = false;
}

fn allow(app: *App) void {
    std.debug.assert(app.file_prompt.open);
    close(app);
    allowed(app);
}

pub fn cancel(app: *App) void {
    std.debug.assert(app.file_prompt.open);
    close(app);
    canceled(app);
}

// The prompt only opens from a send, which waits for it: Allow sends it now.
fn allowed(app: *App) void {
    const s = &app.file_prompt;
    std.debug.assert(s.asked.path_len > 0);
    var sb: file_gate.ScopeBuf = undefined;
    app.file_consent.approve(app.sys.io, app.workspace_id(), s.asked.scope(&sb), s.asked.path()) catch {
        return app.toast("Couldn't allow that file.", .destructive);
    };
    std.debug.assert(!s.in_allow);
    s.in_allow = true;
    defer s.in_allow = false;
    s.asked_again = false;
    @import("../../net/send.zig").start(app);
    // Not when it stopped to ask about another file. `open` can't tell: a phone's alert runs
    // this at the tap and stays open until its fade ends.
    s.sent = !s.asked_again;
}

fn canceled(app: *App) void {
    app.toast("Send canceled. The file stays on this device.", .default);
}

pub fn view(f: *Frame, app: *App) ?*Node {
    const s = &app.file_prompt;
    if (!s.open) return null;
    if (comptime is_touch) return touch_alert(f, app);
    const t = f.theme;
    const w = @min(@as(f32, 480), f.size.width - 32);
    const send = s.asked.use == .send;
    var col: std.ArrayList(*Node) = .empty;
    col.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 10 } }, &.{
        zigui.icon(if (send) .file_up else .file_code, .{ .size = 18, .color = t.foreground }),
        zigui.text(if (send) "Send this file?" else "Load this file?", .{ .size = 16, .weight = .semi_bold }),
    })) catch {};
    col.append(f.arena, zigui.text(lead(f.arena, &s.asked), .{ .size = 13, .muted = true })) catch {};
    col.append(f.arena, path_box(f, s.asked.path(), w - 40)) catch {};
    col.append(f.arena, zigui.text(remembered(s.asked.use), .{ .size = 12, .muted = true })) catch {};
    col.append(f.arena, zigui.row(.{ .justify = .flex_end, .gap = .{ .px = 8 } }, &.{
        zigui.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, cancel) }),
        zigui.button("Allow", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, allow) }),
    })) catch {};
    return modal.centered(f, .{ .width = w, .on_dismiss = zigui.on(App, cancel), .ctx = app }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 12 } }, col.toOwnedSlice(f.arena) catch &.{}),
    });
}

fn remembered(use: file_gate.Use) []const u8 {
    return switch (use) {
        .send => "Allowing it is remembered on this device, for this workspace and this host.",
        .load => "Allowing it is remembered on this device, for this workspace.",
    };
}

fn lead(a: std.mem.Allocator, asked: *const file_gate.Refused) []const u8 {
    const host = file_gate.display_host(asked.host());
    const nowhere = "A request that came from outside this device wants to send this file.";
    return switch (asked.use) {
        .load => "A request that came from outside this device wants to load this file.",
        .send => if (host.len == 0)
            nowhere
        else
            std.fmt.allocPrint(a, "A request that came from outside this device wants to send this file to {s}.", .{host}) catch nowhere,
    };
}

const MONO_SIZE: f32 = 12;
const MONO_ADVANCE: f32 = 0.62; // the mono face's advance, in ems, with a little room

// The path in full, in a quiet mono box. Text wraps only at spaces and a path has none, so it is
// cut into lines that fit, after a separator where one is near.
fn path_box(f: *Frame, path: []const u8, width: f32) *Node {
    const t = f.theme;
    const inner = width - 24;
    const per_line: usize = @intFromFloat(@max(8, @floor(inner / (MONO_SIZE * MONO_ADVANCE))));
    var lines: std.ArrayList(*Node) = .empty;
    var it: LineIterator = .{ .path = path, .max = per_line };
    std.debug.assert(path.len <= file_consent.PATH_MAX); // so at most PATH_MAX / 8 lines
    while (it.next()) |line| {
        const mono: zigui.TextOpts = .{ .size = MONO_SIZE, .font_family = fonts.mono, .color = t.foreground };
        lines.append(f.arena, zigui.text(line, mono)) catch {};
    }
    const kids = lines.toOwnedSlice(f.arena) catch &.{};
    return zigui.col(.{ .bg = t.muted, .radius = 6, .pad = .{ .px = 12 }, .gap = .{ .px = 2 } }, kids);
}

// A phone: the platform's alert, the path a line at a time under the question. A path too long
// for the alert keeps its start and its file name.
fn touch_alert(f: *Frame, app: *App) *Node {
    const s = &app.file_prompt;
    const send = s.asked.use == .send;
    var msg: std.ArrayList(u8) = .empty;
    msg.appendSlice(f.arena, lead(f.arena, &s.asked)) catch {};
    msg.appendSlice(f.arena, "\n") catch {};
    var it: LineIterator = .{ .path = s.asked.path(), .max = 26 };
    const total = it.count();
    std.debug.assert(total <= file_consent.PATH_MAX);
    var index: usize = 0;
    while (it.next()) |line| : (index += 1) {
        if (total > TOUCH_LINES and index >= 4 and index < total - 5) {
            if (index == 4) msg.appendSlice(f.arena, "\n" ++ ELLIPSIS) catch {};
            continue;
        }
        msg.append(f.arena, '\n') catch {};
        msg.appendSlice(f.arena, line) catch {};
    }
    msg.appendSlice(f.arena, "\n\n") catch {};
    msg.appendSlice(f.arena, remembered(s.asked.use)) catch {};
    return zigui.adaptive.alert(f, .{
        .state = &s.alert,
        .title = if (send) "Send this file?" else "Load this file?",
        .message = msg.items,
        .actions = &.{
            .{ .label = "Cancel", .style = .cancel },
            .{ .label = "Allow", .style = .destructive },
        },
        .on_pick = touch_picked,
        .on_close = touch_closed,
        .ctx = app,
    });
}

const TOUCH_LINES = 10; // the iOS alert keeps 16 message lines
const ELLIPSIS = "\xE2\x80\xA6"; // U+2026 HORIZONTAL ELLIPSIS

// The action runs at the tap; the alert then fades and closes itself.
fn touch_picked(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (index == 1) allowed(app) else canceled(app);
}

// Only the alert on screen reports its close: a second ask replaces the state, so the first
// alert's fade never ends here. Keeping the prompt open on a stale re-ask mark would leave an
// invisible modal over the page after a Cancel on the second file.
fn touch_closed(ctx: ?*anyopaque, picked_index: ?usize) void {
    _ = picked_index;
    std.debug.assert(ctx != null);
    const app: *App = @ptrCast(@alignCast(ctx.?));
    close(app);
    std.debug.assert(!app.file_prompt.open);
}

// A path cut into lines of at most `max` bytes, each ending after a separator when one falls
// in its second half, never inside a UTF-8 sequence.
pub const LineIterator = struct {
    path: []const u8,
    max: usize,
    at: usize = 0,

    pub fn next(self: *LineIterator) ?[]const u8 {
        std.debug.assert(self.max >= 4);
        if (self.at >= self.path.len) return null;
        const rest = self.path[self.at..];
        var end = @min(rest.len, self.max);
        if (end < rest.len) {
            if (std.mem.lastIndexOfAny(u8, rest[0..end], "/\\")) |sep| {
                if (sep + 1 > end / 2) end = sep + 1;
            }
            // At most three continuation bytes to back over.
            while (end > 1 and rest[end] & 0xC0 == 0x80) end -= 1;
        }
        std.debug.assert(end > 0); // each turn advances, so a path of n bytes ends in n turns
        std.debug.assert(end <= self.max);
        self.at += end;
        return rest[0..end];
    }

    pub fn count(self: LineIterator) usize {
        var copy = self;
        var n: usize = 0;
        while (copy.next()) |_| n += 1; // bounded: next advances every turn
        std.debug.assert(n <= self.path.len);
        return n;
    }
};

test "Cancel on a second file's alert, after Allow on the first, closes the prompt" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    const s = &app.file_prompt;
    ask(app, .send, "/home/me/a.pem", "api.example.com");
    // Allow's send stopping on a second file, as net/send.start does through ask_first.
    s.in_allow = true;
    s.asked_again = false;
    ask(app, .send, "/home/me/b.pem", "api.example.com");
    s.in_allow = false;
    s.sent = !s.asked_again;
    try std.testing.expect(s.open and !s.sent);
    touch_picked(app, 0); // Cancel on the second alert
    touch_closed(app, 0);
    try std.testing.expect(!s.open);
    try std.testing.expect(!s.sent);
}

test "a long path is cut after separators, short lines kept whole" {
    var it: LineIterator = .{ .path = "/Users/me/.ssh/id_rsa", .max = 40 };
    try std.testing.expectEqualStrings("/Users/me/.ssh/id_rsa", it.next().?);
    try std.testing.expect(it.next() == null);

    it = .{ .path = "/Users/someone/Projects/acme/secrets/prod.key", .max = 20 };
    try std.testing.expectEqualStrings("/Users/someone/", it.next().?);
    try std.testing.expectEqualStrings("Projects/acme/", it.next().?);
    try std.testing.expectEqualStrings("secrets/prod.key", it.next().?);
    try std.testing.expect(it.next() == null);

    it = .{ .path = "/aaaaaaaaaaaaaaaaaaaaaaaaa", .max = 10 }; // no separator to break at
    try std.testing.expectEqualStrings("/aaaaaaaaa", it.next().?);
    try std.testing.expectEqual(@as(usize, 2), it.count());

    it = .{ .path = "/caf\xC3\xA9caf\xC3\xA9", .max = 5 }; // never inside a UTF-8 sequence
    var joined: [32]u8 = undefined;
    var n: usize = 0;
    while (it.next()) |line| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        @memcpy(joined[n..][0..line.len], line);
        n += line.len;
    }
    try std.testing.expectEqualStrings("/caf\xC3\xA9caf\xC3\xA9", joined[0..n]);
}
