const std = @import("std");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const Sys = @import("../../platform/sys.zig").Sys;
const paths = @import("../../platform/paths.zig");
const model = @import("../../model/root.zig");
const store = @import("../../store/response_store.zig");
const tabs = @import("../tabs/tabs.zig");

// Each request's last response, kept on this device across a restart (Settings, Keep last
// responses). Sealed with a key that needs this device's key and the variables key: while
// variables are locked or off, nothing is kept.

const DROPPED_NOTE = "This body was larger than 1 MB, so Dover didn't keep it. Send the request again to see it.";

// The cache folder they live in: it roams and backs up nowhere. Empty when it couldn't be made.
var base_buf: [std.fs.max_path_bytes]u8 = undefined;
var base_len: usize = 0;

pub fn init(sys: Sys) void {
    const cache = paths.dir(sys, .cache) catch |e| {
        std.log.warn("responses: no cache folder ({s}); none are kept", .{@errorName(e)});
        return;
    };
    defer sys.gpa.free(cache);
    if (cache.len > base_buf.len) return;
    @memcpy(base_buf[0..cache.len], cache);
    base_len = cache.len;
    drop_previous(sys);
    // Apple backs up Library/Caches nowhere already; the mark makes it certain.
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = std.fmt.bufPrint(&rb, "{s}/" ++ store.DIR, .{cache}) catch return;
    std.Io.Dir.cwd().createDirPath(sys.io, root) catch return;
    const os = @import("builtin").os.tag;
    if (comptime os == .ios or os == .macos) _ = zigui.napi.device.exclude_from_backup(root);
}

// Older builds kept responses under the data folder, sealed with a key this build doesn't
// use: nothing there can open, so it goes.
fn drop_previous(sys: Sys) void {
    const data = paths.existing(sys, .data) catch return;
    defer sys.gpa.free(data);
    std.debug.assert(data.len > 0);
    if (!apart(sys.io, data, base())) return;
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const old = std.fmt.bufPrint(&ob, "{s}/" ++ store.DIR, .{data}) catch return;
    std.debug.assert(std.mem.endsWith(u8, old, store.DIR));
    std.Io.Dir.cwd().deleteTree(sys.io, old) catch {};
}

// Two folders known to be different ones. Resolved first, so a link from one to the other is
// seen as the same folder; one that doesn't resolve is not known to be apart.
fn apart(io: std.Io, a: []const u8, b: []const u8) bool {
    std.debug.assert(a.len > 0);
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    const ra = ab[0 .. cwd.realPathFile(io, a, &ab) catch return false];
    const rb = bb[0 .. cwd.realPathFile(io, b, &bb) catch return false];
    std.debug.assert(ra.len > 0 and rb.len > 0);
    return !std.mem.eql(u8, ra, rb);
}

test "the old folder's delete tells a linked data folder from a separate one" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [64]u8 = undefined;
    const dir = @import("../../store/test_dir.zig").path(io, "dover-kept-apart", &buf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};
    var pa: [128]u8 = undefined;
    var pb: [128]u8 = undefined;
    var pl: [128]u8 = undefined;
    const a = try std.fmt.bufPrint(&pa, "{s}/cache", .{dir});
    const b = try std.fmt.bufPrint(&pb, "{s}/data", .{dir});
    const link = try std.fmt.bufPrint(&pl, "{s}/linked", .{dir});
    try cwd.createDirPath(io, a);
    try cwd.createDirPath(io, b);
    try cwd.symLink(io, "cache", link, .{});
    try std.testing.expect(apart(io, a, b));
    try std.testing.expect(!apart(io, link, a)); // the same folder by another name
    try std.testing.expect(!apart(io, a, a));
    try std.testing.expect(!apart(io, "/no/such/dover/folder", a));
}

fn base() []const u8 {
    return base_buf[0..base_len];
}

var device: ?store.Key = null;
var device_asked = false;

// Asked of the keychain once a run, on the UI thread.
pub fn device_key(app: *App) ?store.Key {
    if (!device_asked) {
        device_asked = true;
        device = app.keychain_key();
    }
    return device;
}

fn key(app: *App) ?store.Key {
    if (!app.vars_ok) return null;
    const vars = app.var_store.key;
    if (std.mem.allEqual(u8, &vars, 0)) return null; // a placeholder store: the key is elsewhere
    return store.derive(device_key(app) orelse return null, vars);
}

fn on(app: *const App) bool {
    return app.settings.keep_responses and base().len > 0 and app.store_ok;
}

// The responses folder must never sit inside the workspace, where a sync or git would take it.
fn outside_workspace(app: *const App) bool {
    const root = app.store.root;
    if (root.len == 0) return true;
    return !std.mem.startsWith(u8, base(), root);
}

// A send that started in another workspace lands after a switch: its tab is gone with that
// workspace, and this one's key must not seal it. Dropped.
fn keeps(sent_ws: []const u8, active_ws: []const u8, rid: []const u8) bool {
    return rid.len > 0 and sent_ws.len > 0 and std.mem.eql(u8, sent_ws, active_ws);
}

// A response just landed on `rid`'s tab; `sent_ws` is where its send started. With the
// variables key not here yet, the tab owes it: tick keeps it once the key arrives.
pub fn landed(app: *App, sent_ws: []const u8, rid: []const u8, rec: *const model.ResponseRecord) void {
    if (!on(app) or !keeps(sent_ws, app.workspace_id(), rid)) return;
    if (!outside_workspace(app)) return;
    const k = key(app) orelse return owe(app, rid, rec);
    store.save(app.sys, base(), k, sent_ws, rid, rec);
}

fn owe(app: *App, rid: []const u8, rec: *const model.ResponseRecord) void {
    for (app.open_tabs[0..app.open_count]) |*t| {
        const shown = if (t.response) |r| r == rec else false;
        if (t.kind == .request and shown and std.mem.eql(u8, t.request_id(), rid)) t.kept_owed = true;
    }
}

// Keep what landed before the key did. The tabs are this workspace's: a switch frees their
// responses, and the debt with them.
fn pay(app: *App) void {
    var owed = false;
    for (app.open_tabs[0..app.open_count]) |*t| owed = owed or t.kept_owed;
    if (!owed) return;
    const kept_on = on(app) and outside_workspace(app);
    const k: ?store.Key = if (kept_on) key(app) else null;
    for (app.open_tabs[0..app.open_count]) |*t| {
        const rec = settle(t, kept_on, k != null) orelse continue;
        store.save(app.sys, base(), k.?, app.workspace_id(), t.request_id(), rec);
    }
}

// The response `t` owes that can be kept now; the debt is dropped once it is paid or void.
fn settle(t: *tabs.OpenTab, kept_on: bool, has_key: bool) ?*const model.ResponseRecord {
    if (!t.kept_owed) return null;
    std.debug.assert(t.kind == .request);
    const rec = t.response orelse {
        t.kept_owed = false;
        return null;
    };
    if (kept_on and !has_key) return null; // still waiting
    t.kept_owed = false;
    return if (kept_on) rec else null;
}

// The response menu's Clear: off the screen and off the disk, so no later look brings it back.
pub fn clear_active(app: *App) void {
    if (app.active_tab >= app.open_count) return;
    const t = &app.open_tabs[app.active_tab];
    const example = t.viewing_example != null; // a saved example on show is not what is kept
    t.free_response(app.sys.gpa);
    if (t.kind != .request) return;
    t.kept_checked = true; // cleared is cleared: the kept one doesn't take its place
    if (example) return;
    store.forget(app.sys, base(), app.workspace_id(), t.request_id());
}

var swept = false;

// Each frame: the first one drops what a delete while Dover was closed left behind.
pub fn tick(app: *App) void {
    if (!swept) {
        swept = true;
        sweep(app);
    }
    pay(app);
    fill_active(app);
}

const Look = enum { done, wait, load };

// What the active tab's look for its kept response does this frame, marking the tab looked at
// once the answer is final. The variables key can arrive after the tab is shown (a synced
// workspace's comes with the first sync, a locked one's with the unlock): the look waits for
// it, and a response landing meanwhile ends it.
fn look(t: *tabs.OpenTab, kept_on: bool, has_key: bool) Look {
    std.debug.assert(t.kind == .request and !t.kept_checked);
    const filled = t.response != null or t.sse != null;
    if (!filled and kept_on and !has_key) return .wait;
    t.kept_checked = true;
    return if (filled or !kept_on) .done else .load;
}

// Give the active tab its kept response, the first time it is shown since it opened.
fn fill_active(app: *App) void {
    if (app.active_tab >= app.open_count) return;
    const t = &app.open_tabs[app.active_tab];
    if (t.kind != .request or t.kept_checked) return;
    // The key is asked for only when a kept response could be read with it.
    const wanted = on(app) and t.response == null and t.sse == null;
    const k: ?store.Key = if (wanted) key(app) else null;
    if (look(t, on(app), k != null) != .load) return;
    const got = store.load(app.sys, base(), k.?, app.workspace_id(), t.request_id()) orelse return;
    if (got.body_dropped) {
        got.rec.body_text = DROPPED_NOTE;
        got.rec.body_format = "Text";
    }
    std.debug.assert(t.response_arena == null);
    t.response = got.rec;
    t.response_arena = got.arena;
}

test "a tab shown before the variables key arrives is looked at again once it does, and a response landing first ends the wait" {
    var t: tabs.OpenTab = .{ .kind = .request };
    try std.testing.expectEqual(Look.wait, look(&t, true, false));
    try std.testing.expect(!t.kept_checked); // the next frame asks again
    try std.testing.expectEqual(Look.load, look(&t, true, true));
    try std.testing.expect(t.kept_checked);

    var rec: model.ResponseRecord = undefined;
    var sent: tabs.OpenTab = .{ .kind = .request, .response = &rec };
    try std.testing.expectEqual(Look.done, look(&sent, true, false)); // sent while it waited
    try std.testing.expect(sent.kept_checked);

    var off: tabs.OpenTab = .{ .kind = .request };
    try std.testing.expectEqual(Look.done, look(&off, false, false)); // keeping is off
    try std.testing.expect(off.kept_checked);
}

// Drop what is kept for requests this workspace no longer has (a delete here, or a sync's).
pub fn sweep(app: *App) void {
    if (!app.store_ok or base().len == 0) return;
    store.sweep(app.sys, base(), app.workspace_id(), app, has);
}

fn has(app: *App, name: []const u8) bool {
    var found = false;
    for (app.workspace.collections) |*c| {
        if (in_tree(c.requests, c.folders, name)) found = true;
    }
    // A draft tab's response is kept under its draft id until it is saved or closed.
    for (app.open_tabs[0..app.open_count]) |*t| {
        if (t.kind == .request and t.draft and named(t.request_id(), name)) found = true;
    }
    return found;
}

fn in_tree(requests: []const model.Request, folders: []const model.Folder, name: []const u8) bool {
    for (requests) |*r| if (named(r.id, name)) return true;
    for (folders) |*f| if (in_tree(f.requests, f.folders, name)) return true;
    return false;
}

fn named(rid: []const u8, name: []const u8) bool {
    if (rid.len == 0) return false;
    var b: [16]u8 = undefined;
    return std.mem.eql(u8, store.name_of(&b, rid), name);
}

pub fn forget_workspace(app: *App, ws: []const u8) void {
    store.forget_workspace(app.sys, base(), ws);
}

// Settings, Clear saved responses: every kept file on this device goes; what is on screen stays.
pub fn clear(app: *App) void {
    store.clear_all(app.sys, base());
    app.toast("Saved responses cleared", .success);
}

// Settings, Keep last responses. Turned off, what was kept goes at once.
pub fn toggle(app: *App) void {
    app.settings.keep_responses = !app.settings.keep_responses;
    app.save_settings();
    if (!app.settings.keep_responses) store.clear_all(app.sys, base());
}

test "a response that landed before the variables key is kept when the key arrives, and not after it is gone or keeping is off" {
    var rec: model.ResponseRecord = undefined;
    var t: tabs.OpenTab = .{ .kind = .request, .response = &rec, .kept_owed = true };
    try std.testing.expect(settle(&t, true, false) == null);
    try std.testing.expect(t.kept_owed); // asked again next frame
    try std.testing.expectEqual(@as(?*const model.ResponseRecord, &rec), settle(&t, true, true));
    try std.testing.expect(!t.kept_owed);
    try std.testing.expect(settle(&t, true, true) == null); // paid once

    var gone: tabs.OpenTab = .{ .kind = .request, .kept_owed = true };
    try std.testing.expect(settle(&gone, true, true) == null); // cleared, or replaced by a send
    try std.testing.expect(!gone.kept_owed);

    var off: tabs.OpenTab = .{ .kind = .request, .response = &rec, .kept_owed = true };
    try std.testing.expect(settle(&off, false, true) == null); // turned off meanwhile
    try std.testing.expect(!off.kept_owed);

    var freed: tabs.OpenTab = .{ .kind = .request, .kept_owed = true };
    freed.free_response(std.testing.allocator);
    try std.testing.expect(!freed.kept_owed);
}

test "a response is kept under the workspace its send started in, and dropped after a switch" {
    try std.testing.expect(keeps("ws_a", "ws_a", "r1"));
    try std.testing.expect(!keeps("ws_a", "ws_b", "r1")); // switched while in flight
    try std.testing.expect(!keeps("", "ws_b", "r1"));
    try std.testing.expect(!keeps("ws_a", "ws_a", ""));
}
