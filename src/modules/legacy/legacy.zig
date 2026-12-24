const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const Sys = @import("../../platform/sys.zig").Sys;
const paths = @import("../../platform/paths.zig");
const modal = @import("../../core/widget/modal.zig");
const btn = @import("../../core/widget/button.zig");
const registry = @import("../../store/workspace_registry.zig");
const import = @import("import.zig");

// Bringing Dover Legacy's workspaces into Dover, on the desktop. Found at the first start, it
// is offered once; after that it is in Settings > About and the command palette. Dover Legacy's
// database is encrypted, so its key is read (the keychain may ask) before its workspaces can be
// listed. A workspace copied in is never copied again; one that failed or was left out can be.
// The reading and the writing run on a worker; poll() lands each on a frame.

const log = std.log.scoped(.legacy);

pub const available = !(builtin.abi.isAndroid() or builtin.os.tag == .ios);

const IMPORTED_FILE = "legacy-imported";
const OFFERED_FILE = "legacy-offered";
const SHOWN_MAX = registry.MAX;
const ROW_H: f32 = 52;
const LIST_H_MAX: f32 = 280;

const Step = enum { closed, offer, reading, pick, writing, done, failed };

pub const State = struct {
    step: Step = .closed,
    // Whether Dover Legacy's database is on this computer, looked at once per start.
    present: bool = false,
    checked: bool = false,
    picked: [SHOWN_MAX]bool = @splat(false),
    // Per listed workspace, worked out once when the list lands: in Dover's list now, or copied
    // before and removed since.
    in_dover: [SHOWN_MAX]bool = @splat(false),
    copied_before: [SHOWN_MAX]bool = @splat(false),
    // What the last step said, for the failed and done pages.
    title: []const u8 = "",
    body: [400]u8 = undefined,
    body_len: usize = 0,
    list: zigui.ScrollState = .{},

    fn body_text(self: *const State) []const u8 {
        return self.body[0..self.body_len];
    }

    fn say(self: *State, title: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.title = title;
        const out = std.fmt.bufPrint(&self.body, fmt, args) catch self.body[0..0];
        self.body_len = out.len;
    }
};

const Phase = enum(u8) { idle, running, done };
const Job = enum { read, write };

const Mailbox = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    job: Job = .read,
    sys: Sys = undefined,
    // Holds the decrypted database and the bundles that borrow it, from the read to the write.
    arena: ?std.heap.ArenaAllocator = null,
    bundles: []const import.Bundle = &.{},
    read_err: ?import.ReadError = null,
    // For the write: which bundles, and how each went.
    write_mask: [SHOWN_MAX]bool = @splat(false),
    written: [SHOWN_MAX]bool = @splat(false),
    write_fail: usize = 0,
};

var mail: Mailbox = .{};

pub fn busy() bool {
    return mail.phase.load(.acquire) == @backingInt(Phase.running);
}

pub fn pending() bool {
    return mail.phase.load(.acquire) != @backingInt(Phase.idle);
}

fn worker(m: *Mailbox) void {
    switch (m.job) {
        .read => {
            const a = m.arena.?.allocator();
            if (import.read(m.sys, a, test_master(m.sys))) |b| {
                m.bundles = b;
                m.read_err = null;
            } else |e| {
                m.bundles = &.{};
                m.read_err = e;
            }
        },
        .write => {
            const a = m.arena.?.allocator();
            m.write_fail = 0;
            for (m.bundles, 0..) |*b, i| {
                if (i >= SHOWN_MAX or !m.write_mask[i]) continue;
                if (import.write(m.sys, a, b)) |_| {
                    m.written[i] = true;
                } else |e| {
                    m.write_fail += 1;
                    log.warn("a workspace from Dover Legacy wasn't copied: {s}", .{@errorName(e)});
                }
            }
        },
    }
    m.phase.store(@backingInt(Phase.done), .release);
    zigui.background.nudge();
}

// A development build can take Dover Legacy's key from DOVER_LEGACY_MASTER_FILE (32 raw bytes),
// so a test never reads a real keychain.
fn test_master(sys: Sys) ?[32]u8 {
    if (comptime builtin.mode != .debug) return null;
    const path = sys.env.getAlloc(sys.gpa, "DOVER_LEGACY_MASTER_FILE") catch return null;
    defer sys.gpa.free(path);
    var buf: [33]u8 = undefined;
    const got = std.Io.Dir.cwd().readFile(sys.io, path, &buf) catch return null;
    defer std.crypto.secureZero(u8, &buf);
    if (got.len != 32) return null;
    return got[0..32].*;
}

fn start(app: *App, job: Job) void {
    std.debug.assert(!busy());
    mail.sys = app.sys;
    mail.job = job;
    mail.phase.store(@backingInt(Phase.running), .release);
    const t = std.Thread.spawn(.{}, worker, .{&mail}) catch {
        worker(&mail);
        return;
    };
    t.detach();
}

fn drop_read() void {
    std.debug.assert(!busy());
    if (mail.arena) |*ar| ar.deinit();
    mail.arena = null;
    mail.bundles = &.{};
}

// At start: note whether Dover Legacy is here, and offer the import the first time it is.
pub fn at_start(app: *App) void {
    if (comptime !available) return;
    const s = &app.legacy;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    s.present = import.present(app.sys, arena.allocator());
    s.checked = true;
    if (!s.present or marker_exists(app.sys, OFFERED_FILE)) return;
    touch_marker(app.sys, OFFERED_FILE);
    s.step = .offer;
}

pub fn open(app: *App) void {
    if (comptime !available) return;
    const s = &app.legacy;
    if (busy()) return;
    if (!s.present) {
        s.say("Dover Legacy isn't on this computer", "Dover looks for Dover Legacy's database in its data folder and didn't find it there.", .{});
        s.step = .failed;
        return;
    }
    s.step = .offer;
}

fn close(app: *App) void {
    if (busy()) return;
    app.legacy.step = .closed;
    drop_read();
}

fn go_on(app: *App) void {
    if (busy()) return;
    drop_read();
    mail.arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    app.legacy.step = .reading;
    start(app, .read);
}

fn import_picked(app: *App) void {
    const s = &app.legacy;
    if (busy() or s.step != .pick) return;
    var n: usize = 0;
    for (0..@min(mail.bundles.len, SHOWN_MAX)) |i| {
        mail.write_mask[i] = s.picked[i] and !s.in_dover[i] and !s.copied_before[i];
        mail.written[i] = false;
        if (mail.write_mask[i]) n += 1;
    }
    if (n == 0) return;
    if (app.registry.len + n > registry.MAX) {
        s.say("Too many workspaces", "Dover keeps up to {d} workspaces, and {d} more would go past that. Pick fewer, or remove some first.", .{ registry.MAX, n });
        s.step = .failed;
        drop_read();
        return;
    }
    s.step = .writing;
    start(app, .write);
}

fn toggle(ctx: ?*anyopaque) void {
    const b: *bool = @ptrCast(@alignCast(ctx.?));
    b.* = !b.*;
}

pub fn poll(app: *App) void {
    if (comptime !available) return;
    if (mail.phase.load(.acquire) != @backingInt(Phase.done)) return;
    mail.phase.store(@backingInt(Phase.idle), .release);
    const s = &app.legacy;
    switch (mail.job) {
        .read => land_read(app, s),
        .write => land_write(app, s),
    }
}

fn land_read(app: *App, s: *State) void {
    if (mail.read_err) |e| {
        switch (e) {
            error.NoDatabase => s.say("Dover Legacy isn't on this computer", "Its database is no longer in its data folder. Nothing was copied.", .{}),
            error.NoKey => s.say("Dover couldn't read Dover Legacy's key", NO_KEY ++ " Nothing was copied. You can try again from Settings, About.", .{}),
            error.WrongKey => s.say("Dover Legacy's database didn't open", "Its key doesn't open it, or the file is damaged. Nothing was copied.", .{}),
            error.Unreadable, error.OutOfMemory => s.say("Dover Legacy's database couldn't be read", "Nothing was copied. The log has the details.", .{}),
        }
        log.warn("reading Dover Legacy: {s}", .{@errorName(e)});
        s.step = .failed;
        drop_read();
        return;
    }
    for (mail.bundles, 0..) |*b, i| {
        if (i >= SHOWN_MAX) break;
        s.in_dover[i] = app.registry.find(b.id) != null;
        s.copied_before[i] = !s.in_dover[i] and imported(app.sys, b.id);
        s.picked[i] = !s.in_dover[i] and !s.copied_before[i];
    }
    s.step = .pick;
}

fn land_write(app: *App, s: *State) void {
    var done: usize = 0;
    var c: import.Counts = .{};
    for (mail.bundles, 0..) |*b, i| {
        if (i >= SHOWN_MAX or !mail.written[i]) continue;
        done += 1;
        remember_imported(app.sys, b.id);
        const bc = import.counts(b);
        c.collections += bc.collections;
        c.requests += bc.requests;
        c.environments += bc.environments;
    }
    registry.discover(app.sys, app.registry.repo.slice(), app.registry);
    registry.save(app.sys, app.registry);
    const failed = mail.write_fail;
    drop_read();
    if (done == 0) {
        s.say("Nothing was copied", "Dover couldn't write the workspaces. The log has the details. You can try again from Settings, About.", .{});
        s.step = .failed;
        return;
    }
    const tail = if (failed > 0) " Some couldn't be copied; try them again from Settings, About." else "";
    s.say(
        "Workspaces migrated",
        "{d} {s}, with {d} {s}, {d} {s} and {d} {s}, {s} in Dover now.{s} You can uninstall Dover Legacy. Dover didn't change or remove any of its files.",
        .{ done, plural(done, "workspace", "workspaces"), c.collections, plural(c.collections, "collection", "collections"), c.requests, plural(c.requests, "request", "requests"), c.environments, plural(c.environments, "environment", "environments"), plural(done, "is", "are"), tail },
    );
    s.step = .done;
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

fn imported(sys: Sys, id: []const u8) bool {
    var buf: [registry.MAX * (registry.ID_MAX + 1)]u8 = undefined;
    const p = paths.file(sys, .data, IMPORTED_FILE) catch return false;
    defer sys.gpa.free(p);
    const got = std.Io.Dir.cwd().readFile(sys.io, p, &buf) catch return false;
    var lines = std.mem.splitScalar(u8, got, '\n');
    while (lines.next()) |l| if (std.mem.eql(u8, std.mem.trim(u8, l, " \r"), id)) return true;
    return false;
}

fn remember_imported(sys: Sys, id: []const u8) void {
    if (imported(sys, id)) return;
    var buf: [registry.MAX * (registry.ID_MAX + 1)]u8 = undefined;
    const p = paths.file(sys, .data, IMPORTED_FILE) catch return;
    defer sys.gpa.free(p);
    const got = std.Io.Dir.cwd().readFile(sys.io, p, &buf) catch buf[0..0];
    if (got.len + id.len + 1 > buf.len) return;
    @memcpy(buf[got.len..][0..id.len], id);
    buf[got.len + id.len] = '\n';
    std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = p, .data = buf[0 .. got.len + id.len + 1] }) catch |e|
        log.warn("can't keep the list of copied workspaces: {s}", .{@errorName(e)});
}

fn marker_exists(sys: Sys, name: []const u8) bool {
    const p = paths.file(sys, .data, name) catch return false;
    defer sys.gpa.free(p);
    std.Io.Dir.cwd().access(sys.io, p, .{}) catch return false;
    return true;
}

fn touch_marker(sys: Sys, name: []const u8) void {
    const p = paths.file(sys, .data, name) catch return;
    defer sys.gpa.free(p);
    std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = p, .data = "" }) catch {};
}

const NO_KEY = switch (builtin.os.tag) {
    .macos => "Your keychain didn't hand over Dover Legacy's key, or the key is gone.",
    .windows => "Windows Credential Manager didn't have Dover Legacy's key.",
    else => "Your keyring didn't hand over Dover Legacy's key, or the key is gone.",
};

const KEY_NOTE = switch (builtin.os.tag) {
    .macos => "To open them, Dover reads Dover Legacy's key from your keychain, so macOS may ask for your password.",
    .windows => "To open them, Dover reads Dover Legacy's key from Windows Credential Manager.",
    else => "To open them, Dover reads Dover Legacy's key from your keyring, which may ask you to unlock it.",
};

pub fn view(f: *Frame, app: *App) ?*Node {
    if (comptime !available) return null;
    const s = &app.legacy;
    if (s.step == .closed) return null;
    return switch (s.step) {
        .closed => unreachable,
        .offer => page(f, app, "Bring over your Dover Legacy workspaces?", &.{
            para(f, "Dover Legacy's workspaces are on this computer. Dover can copy them in, with their collections, requests and environments. Dover Legacy's own files stay as they are."),
            para(f, KEY_NOTE),
        }, &.{
            btn.button("Not Now", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) }),
            btn.button("Continue", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, go_on) }),
        }),
        .reading => page(f, app, "Reading Dover Legacy's workspaces", &.{working(f)}, &.{}),
        .writing => page(f, app, "Copying workspaces", &.{working(f)}, &.{}),
        .pick => pick_page(f, app),
        .done, .failed => page(f, app, s.title, &.{para(f, s.body_text())}, &.{
            btn.button("Done", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, close) }),
        }),
    };
}

fn pick_page(f: *Frame, app: *App) *Node {
    const s = &app.legacy;
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    var open_count: usize = 0;
    var chosen: usize = 0;
    for (mail.bundles, 0..) |*b, i| {
        if (i >= SHOWN_MAX) break;
        const c = import.counts(b);
        const sub = std.fmt.allocPrint(f.arena, "{d} {s}, {d} {s}, {d} {s}", .{
            c.collections,  plural(c.collections, "collection", "collections"),
            c.requests,     plural(c.requests, "request", "requests"),
            c.environments, plural(c.environments, "environment", "environments"),
        }) catch "";
        const done_before = s.in_dover[i] or s.copied_before[i];
        if (!done_before) open_count += 1;
        if (!done_before and s.picked[i]) chosen += 1;
        const lead = if (done_before)
            zigui.icon(.check, .{ .size = 16, .color = t.success })
        else
            zigui.checkbox(s.picked[i], "", .{ .on_change = toggle, .ctx = &s.picked[i], .a11y_label = b.name });
        rows.append(f.arena, zigui.row(.{ .height = ROW_H, .cross = .center, .gap = .{ .px = 10 }, .pad = .{ .px = 8 } }, &.{
            zigui.col(.{ .width = 20, .shrink = 0, .cross = .center }, &.{lead}),
            zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{
                zigui.text(b.name, .{ .size = 13, .color = t.foreground, .truncate = true }),
                zigui.text(if (s.in_dover[i]) "Already in Dover" else if (s.copied_before[i]) "Copied before" else sub, .{ .size = 12, .muted = true, .truncate = true }),
            }),
        })) catch {};
    }
    const intro = if (mail.bundles.len == 0)
        "Dover Legacy has no workspaces to copy."
    else if (open_count == 0)
        "Every workspace from Dover Legacy is in Dover already."
    else
        "Pick the workspaces to copy into Dover.";
    var body: std.ArrayList(*Node) = .empty;
    body.append(f.arena, para(f, intro)) catch {};
    if (rows.items.len > 0) {
        const h: f32 = @min(@as(f32, @floatFromInt(rows.items.len)) * ROW_H, LIST_H_MAX);
        body.append(f.arena, zigui.scroll(&s.list, .{ .height = h, .bar = .auto }, zigui.col(.{}, rows.items))) catch {};
    }
    return page(f, app, "Dover Legacy's workspaces", body.items, &.{
        btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) }),
        btn.button("Migrate", .{ .variant = .default, .size = .sm, .disabled = chosen == 0, .on_click = zigui.on(App, import_picked) }),
    });
}

fn para(f: *Frame, text: []const u8) *Node {
    _ = f;
    return zigui.text(text, .{ .size = 13, .muted = true });
}

fn working(f: *Frame) *Node {
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 10 } }, &.{
        zigui.spinner(8, f.theme.muted_foreground),
        zigui.text("This takes a moment.", .{ .size = 13, .muted = true }),
    });
}

fn page(f: *Frame, app: *App, title: []const u8, body: []const *Node, buttons: []const *Node) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 10 } }, &.{
        zigui.text(title, .{ .size = 16, .weight = .semi_bold, .heading = true }),
        zigui.col(.{ .gap = .{ .px = 10 } }, body),
    })) catch {};
    if (buttons.len > 0) kids.append(f.arena, zigui.col(.{}, &.{
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .flex_end, .gap = .{ .px = 8 } }, buttons),
    })) catch {};
    return modal.centered(f, .{ .width = 480, .on_dismiss = zigui.on(App, close), .ctx = app, .escape = !busy() }, kids.items);
}
