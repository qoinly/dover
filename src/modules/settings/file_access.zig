const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const c = @import("common.zig");
const btn = @import("../../core/widget/button.zig");
const fonts = @import("../../core/theme/fonts.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const file_consent = @import("../../store/file_consent.zig");
const file_gate = @import("../../net/file_gate.zig");
const file_prompt = @import("../request/file_prompt.zig");
const workspace_registry = @import("../../store/workspace_registry.zig");

// The files requests from outside this device may read, as allowed (store/file_consent.zig):
// each with where it may go and its workspace, and a way to take it back. A revoked file is
// asked about again on the next Send.

const MAX_ROWS = 512; // far above what the store's 32 KiB can hold
const DOT = " \xC2\xB7 "; // U+00B7 MIDDLE DOT, between the host and the workspace

// A row's click context, its fields copied into the frame arena: the store's own bytes move
// when any approval changes.
const Pick = struct { app: *App, approval: file_consent.Approval };

fn revoke(p: *Pick) void {
    const a = p.approval;
    const found = p.app.file_consent.revoke(p.app.sys.io, a.ws, a.scope, a.path);
    p.app.toast(if (found) "Revoked. The next send asks again." else "Already gone.", .default);
}

// The workspaces there now keep asking (what the unreadable record held is unknown); new ones
// start unmarked.
fn reset(app: *App) void {
    var ids: [workspace_registry.MAX][]const u8 = undefined;
    const n = app.registry.len;
    std.debug.assert(n <= ids.len);
    for (app.registry.entries[0..n], 0..) |*e, i| ids[i] = e.id.slice();
    app.file_consent.reset_unreadable(app.sys.io, ids[0..n]);
    app.toast("Reset. Workspaces you add from now on read files as before.", .default);
}

fn revoke_all(app: *App) void {
    app.file_consent.revoke_all(app.sys.io);
    app.toast("Revoked every file. The next send asks again.", .default);
}

fn has_any(app: *App) bool {
    var it = app.file_consent.view().approvals();
    return it.next() != null;
}

// Where the file may go, as a person reads it.
fn scope_label(scope: []const u8) []const u8 {
    const host = file_consent.scope_host(scope) orelse return "Load only";
    return if (host.len == 0) "No host" else file_gate.display_host(host);
}

fn workspace_name(app: *App, ws: []const u8) []const u8 {
    const i = app.registry.find(ws) orelse return "Removed workspace";
    return app.registry.entries[i].name.slice();
}

fn meta(f: *Frame, app: *App, a: file_consent.Approval) []const u8 {
    return std.mem.concat(f.arena, u8, &.{ scope_label(a.scope), DOT, workspace_name(app, a.ws) }) catch
        scope_label(a.scope);
}

fn pick(f: *Frame, app: *App, a: file_consent.Approval) ?*anyopaque {
    const p = f.arena.create(Pick) catch return null;
    const copy: file_consent.Approval = .{
        .ws = f.arena.dupe(u8, a.ws) catch return null,
        .scope = f.arena.dupe(u8, a.scope) catch return null,
        .path = f.arena.dupe(u8, a.path) catch return null,
    };
    p.* = .{ .app = app, .approval = copy };
    std.debug.assert(copy.ws.len == a.ws.len);
    return p;
}

// Desktop: a Settings section.

pub fn view(f: *Frame, app: *App) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    const any = has_any(app);
    kids.append(f.arena, zigui.row(.{ .cross = .flex_start, .justify = .space_between, .gap = .{ .px = 20 } }, &.{
        zigui.col(.{ .grow = 1, .basis = 0 }, &.{c.section_head(
            "File access",
            "Files that requests from outside this device may read. Revoke one and the next Send asks again.",
        )}),
        if (any)
            zigui.button("Revoke All", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, revoke_all) })
        else
            zigui.col(.{}, &.{}),
    })) catch {};
    if (app.file_consent.view().fed_all()) kids.append(f.arena, unreadable_notice(f)) catch {};
    if (!any) {
        kids.append(f.arena, empty(f)) catch {};
    } else {
        kids.append(f.arena, zigui.col(.{ .height = 8 }, &.{})) catch {};
        rows(f, app, &kids);
    }
    return zigui.col(.{ .pad = .{ .px = 24 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn rows(f: *Frame, app: *App, kids: *std.ArrayList(*Node)) void {
    const t = f.theme;
    var it = app.file_consent.view().approvals();
    var n: u32 = 0;
    while (it.next()) |a| : (n += 1) {
        std.debug.assert(n < MAX_ROWS);
        if (n > 0) kids.append(f.arena, c.divider(t)) catch {};
        kids.append(f.arena, row(f, app, a)) catch {};
    }
}

fn row(f: *Frame, app: *App, a: file_consent.Approval) *Node {
    const t = f.theme;
    var lines: std.ArrayList(*Node) = .empty;
    var it: file_prompt.LineIterator = .{ .path = a.path, .max = 60 };
    while (it.next()) |line| {
        lines.append(f.arena, zigui.text(line, .{ .size = 12, .font_family = fonts.mono, .color = t.foreground })) catch {};
    }
    lines.append(f.arena, zigui.text(meta(f, app, a), .{ .size = 12, .muted = true })) catch {};
    const p = pick(f, app, a);
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 12 }, &.{}),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 16 } }, &.{
            zigui.col(.{ .grow = 1, .basis = 0, .gap = .{ .px = 3 } }, lines.toOwnedSlice(f.arena) catch &.{}),
            zigui.button("Revoke", .{
                .variant = .outline,
                .size = .sm,
                .on_click = if (p != null) zigui.on(Pick, revoke) else null,
                .ctx = p,
            }),
        }),
        zigui.col(.{ .height = 12 }, &.{}),
    });
}

// Shown while an unreadable record keeps every workspace asking; Reset is the user's call.
fn unreadable_notice(f: *Frame) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 12 }, &.{}),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 16 }, .pad = .{ .px = 12 }, .radius = 6, .bg = t.muted }, &.{
            zigui.col(.{ .grow = 1, .basis = 0, .gap = .{ .px = 3 } }, &.{
                zigui.text("Every workspace asks", .{ .size = 13, .weight = .medium }),
                zigui.text(UNREADABLE, .{ .size = 12, .muted = true }),
            }),
            zigui.button("Reset", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, reset) }),
        }),
    });
}

const UNREADABLE = "This device's file access record couldn't be read, so every workspace asks. Reset keeps that for the workspaces here now.";

fn empty(f: *Frame) *Node {
    const t = f.theme;
    return zigui.col(.{ .cross = .center, .gap = .{ .px = 8 }, .pad = .{ .px = 40 } }, &.{
        zigui.icon(.lock, .{ .size = 22, .color = t.muted_foreground }),
        zigui.text("No files allowed", .{ .size = 13, .weight = .medium }),
        zigui.text("When a request from outside this device wants a file, Send asks first.", .{ .size = 12, .muted = true }),
    });
}

// Phone: a section of the Settings tab.

const list = zigui.adaptive;

pub fn mobile_section(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var tiles: std.ArrayList(*Node) = .empty;
    var it = app.file_consent.view().approvals();
    var n: u32 = 0;
    while (it.next()) |a| : (n += 1) {
        std.debug.assert(n < MAX_ROWS);
        const p = pick(f, app, a);
        tiles.append(f.arena, list.list_tile(.{
            // A path has no spaces to wrap at: the name and its folder are each cut to fit, so
            // the row's glyph keeps its inset however long the path.
            .title = elide(f.arena, std.fs.path.basename(a.path), NAME_CHARS),
            .subtitle = std.mem.concat(f.arena, u8, &.{
                elide(f.arena, std.fs.path.dirname(a.path) orelse "", DIR_CHARS),
                DOT,
                meta(f, app, a),
            }) catch meta(f, app, a),
            // A glyph, not a word: a row's text keeps the width a phone has.
            .trailing = btn.button("", .{
                .variant = .ghost,
                .size = .icon_sm,
                .icon = .trash,
                .on_click = if (p != null) zigui.on(Pick, revoke) else null,
                .ctx = p,
            }),
        })) catch {};
    }
    if (app.file_consent.view().fed_all()) {
        tiles.append(f.arena, list.list_tile(.{
            .title = "Reset: every workspace asks",
            .subtitle = UNREADABLE,
            .icon = .lock,
            .icon_color = color_maps.hue(t, .peach),
            .on_click = zigui.on(App, reset),
            .ctx = app,
        })) catch {};
    }
    if (n == 0) {
        tiles.append(f.arena, list.list_tile(.{
            .title = "No files allowed",
            .subtitle = "Send asks first when a request from outside wants a file.",
            .icon = .lock,
            .icon_color = color_maps.hue(t, .green),
        })) catch {};
    } else {
        tiles.append(f.arena, list.list_tile(.{
            .title = "Revoke all",
            .icon = .lock,
            .icon_color = color_maps.hue(t, .red),
            .on_click = zigui.on(App, revoke_all),
            .ctx = app,
        })) catch {};
    }
    return list.list_section(.{ .header = "File access" }, tiles.toOwnedSlice(f.arena) catch &.{});
}

const ELLIPSIS = "\xE2\x80\xA6"; // U+2026 HORIZONTAL ELLIPSIS
const NAME_CHARS = 18; // a phone row's title, beside its glyph, even in a folded list pane
const DIR_CHARS = 16;

// `text` in at most `max` bytes: its start and its end, the middle given up, never inside a
// UTF-8 sequence.
fn elide(a: std.mem.Allocator, text: []const u8, max: usize) []const u8 {
    std.debug.assert(max >= 8);
    if (text.len <= max) return text;
    var head: usize = max / 3;
    while (head > 1 and text[head] & 0xC0 == 0x80) head -= 1;
    var tail_start = text.len - (max - head - 1);
    while (tail_start < text.len and text[tail_start] & 0xC0 == 0x80) tail_start += 1;
    std.debug.assert(tail_start > head);
    return std.mem.concat(a, u8, &.{ text[0..head], ELLIPSIS, text[tail_start..] }) catch text;
}

test "a phone line keeps a path's start and its file name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("x.pem", elide(a, "x.pem", NAME_CHARS));
    const name = elide(a, "production-signing-key-for-the-billing-service.pem", NAME_CHARS);
    try std.testing.expect(std.mem.startsWith(u8, name, "produ"));
    try std.testing.expect(std.mem.endsWith(u8, name, "service.pem"));
    try std.testing.expect(name.len <= NAME_CHARS + ELLIPSIS.len);
    const dir = elide(a, "/Users/someone/Projects/acme/config/secrets", DIR_CHARS);
    try std.testing.expect(std.mem.endsWith(u8, dir, "secrets"));
    try std.testing.expectEqualStrings("Load only", scope_label(file_consent.SCOPE_LOAD));
    try std.testing.expectEqualStrings("api.example.com", scope_label("send:api.example.com:443"));
}
