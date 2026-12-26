const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const Sys = @import("../../platform/sys.zig").Sys;
const paths = @import("../../platform/paths.zig");
const kept = @import("kept.zig");
const confirm_dialog = @import("../../core/widget/confirm_dialog.zig");
const sealed = @import("../../store/sealed.zig");
const watch_set = @import("watch_set.zig");
const watch_file = @import("watch_file.zig");
const watch_extract = @import("watch_extract.zig");
const watch_text = @import("watch_text.zig");
const Set = watch_set.Set;
const Entry = watch_set.Entry;
pub const Job = watch_extract.Job;

// Watch Value: a value picked in a JSON response is read again from every later response of
// the same request, so a balance or a counter shows how it moved since the send before.
// Only on this device, sealed. The views: the bar's chip and its popover and panel on the
// desktop (watch_pop.zig, watch_modal.zig), the status chip and its sheet on a phone
// (watch_sheet.zig).

// The set on show (the active tab's request), loaded from disk when the request changes, and
// the one a file is read into when the key arrives after watching began in memory.
var set: Set = .{};
var scratch: Set = .{};
// A hash of the key a file last failed to open under: retried only under another key. The key
// itself is not kept around for it.
var tried: ?u64 = null;

var base_buf: [std.fs.max_path_bytes]u8 = undefined;
var base_len: usize = 0;

fn base() []const u8 {
    return base_buf[0..base_len];
}

pub fn init(sys: Sys) void {
    const data = paths.dir(sys, .data) catch |e| {
        std.log.warn("watch: no data folder ({s}); nothing is kept", .{@errorName(e)});
        return;
    };
    defer sys.gpa.free(data);
    if (data.len > base_buf.len) return;
    @memcpy(base_buf[0..data.len], data);
    base_len = data.len;
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = std.fmt.bufPrint(&rb, "{s}/" ++ watch_file.DIR, .{data}) catch return;
    std.Io.Dir.cwd().createDirPath(sys.io, root) catch return;
    // A history of values is this device's alone, not a backup's either (Android's backup
    // rules leave data/watch/ out).
    const os = builtin.os.tag;
    if (comptime os == .ios or os == .macos) _ = zigui.napi.device.exclude_from_backup(root);
}

fn on(app: *const App) bool {
    return app.settings.watch_values;
}

// The sealing key, as a kept response's: this device's key and the workspace's variables
// key. Without either, watching goes on in memory only.
fn key(app: *App) ?watch_file.Key {
    if (base().len == 0) return null;
    if (!app.vars_ok) return null;
    const vars = app.var_store.key;
    if (std.mem.allEqual(u8, &vars, 0)) return null; // a placeholder store: the key is elsewhere
    return sealed.derive(kept.device_key(app) orelse return null, vars, watch_file.INFO);
}

// The set for (ws, rid), read from disk when it isn't the one in memory. A set kept in memory
// for want of the key takes in the file once the key is here.
fn ensure(app: *App, ws: []const u8, rid: []const u8) *Set {
    std.debug.assert(ws.len > 0);
    std.debug.assert(rid.len > 0);
    if (!set.is(ws, rid)) {
        tried = null;
        watch_file.load(app.sys, base(), key(app), ws, rid, &set);
        return &set;
    }
    if (set.persist) return &set;
    const k = key(app) orelse return &set;
    // A file this key didn't open is tried again only under another key, not every frame.
    const fingerprint = std.hash.Wyhash.hash(0x7472_6965_64, &k);
    if (tried) |t| if (t == fingerprint) return &set;
    tried = fingerprint;
    watch_file.load(app.sys, base(), k, ws, rid, &scratch);
    if (!scratch.persist) return &set; // a file this key doesn't open: still memory only
    scratch.merge(&set);
    set = scratch;
    watch_file.save(app.sys, base(), k, &set);
    return &set;
}

fn save(app: *App, s: *const Set) void {
    watch_file.save(app.sys, base(), key(app), s);
}

// The active tab's request and its watch set; null with watching off in Settings or no
// request on show.
pub fn active(app: *App) ?*Set {
    if (!on(app)) return null;
    if (app.active_tab >= app.open_count) return null;
    const t = &app.open_tabs[app.active_tab];
    if (t.kind != .request) return null;
    const ws = app.workspace_id();
    const rid = t.request_id();
    if (ws.len == 0 or rid.len == 0) return null;
    if (ws.len > watch_set.ID_MAX or rid.len > watch_set.ID_MAX) return null;
    return ensure(app, ws, rid);
}

fn now_ms(app: *App) i64 {
    const ns = std.Io.Timestamp.now(app.sys.io, .real).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

// The body path a picked value's assertion path names: "res.body.a[0].b" is "a[0].b".
pub fn body_path(pick_path: []const u8) ?[]const u8 {
    const root = "res.body";
    if (!std.mem.startsWith(u8, pick_path, root)) return null;
    const rest = pick_path[root.len..];
    if (rest.len == 0) return "";
    if (rest[0] == '.') return rest[1..];
    if (rest[0] == '[') return rest;
    return null;
}

// Without the variables key, watching goes on in memory only: a switch to another request or
// a restart drops it.
pub const UNSAVED = "Not saved: unlock variables to keep history";

pub fn is_watched(app: *App, pick_path: []const u8) bool {
    const s = active(app) orelse return false;
    if (s.off) return false;
    return s.find(body_path(pick_path) orelse return false) != null;
}

// A picked value as the menu hands it over: its text (a string's contents) and whether the
// body sent it as a JSON number.
pub const Picked = struct { path: []const u8, value: []const u8, number: bool };

// The menu's Watch Value on a picked value: start watching it, with the value on show as its
// first send; on a value already watched, stop.
pub fn toggle_value(app: *App, picked: Picked) void {
    if (!on(app)) return app.toast("Turn on Watch values in Settings", .default);
    const s = active(app) orelse return;
    const path = body_path(picked.path) orelse return;
    const was_off = s.off;
    s.off = false;
    s.hidden = false;
    if (s.find(path)) |i| {
        if (!was_off) return ask_stop(app, i); // the history goes with it: asked first
        save(app, s);
        return app.toast("Watching value", .default);
    }
    if (s.add(path) == .full) {
        s.off = was_off;
        return app.toast("A request can watch up to 8 values", .destructive);
    }
    var e = Entry.of(sent_at(app), picked.value);
    e.number = picked.number;
    s.watches[s.count - 1].record(e);
    save(app, s);
    if (!s.persist) return app.toast(UNSAVED, .default);
    app.toast("Watching value", .success);
}

// When the response on show was sent, or now.
fn sent_at(app: *App) i64 {
    if (app.active_tab < app.open_count) {
        if (app.open_tabs[app.active_tab].response) |r| if (r.sent_at > 0) return r.sent_at;
    }
    return now_ms(app);
}

// At a send's start: the paths its worker is to read, or none.
pub fn capture(app: *App, rid: []const u8, job: *Job) void {
    job.* = .{};
    if (!on(app)) return;
    const ws = app.workspace_id();
    if (ws.len == 0 or rid.len == 0) return;
    if (ws.len > watch_set.ID_MAX or rid.len > watch_set.ID_MAX) return;
    const s = ensure(app, ws, rid);
    if (s.off) return;
    job.capture(s);
}

// A response landed on `rid`'s tab; its send started in `ws`, and its worker read `job`.
pub fn landed(app: *App, ws: []const u8, rid: []const u8, job: *const Job, at: i64) void {
    if (job.count == 0) return;
    if (ws.len == 0 or rid.len == 0) return;
    // A send that started in another workspace lands after a switch: this workspace's key must
    // not seal a file for that one. Dropped, as kept.landed drops it.
    if (!std.mem.eql(u8, ws, app.workspace_id())) return;
    const s = ensure(app, ws, rid);
    if (land(s, on(app), job, if (at > 0) at else now_ms(app))) save(app, s);
}

// Whether `job` was read into `s`: not with watching off in Settings or for the request.
fn land(s: *Set, global: bool, job: *const Job, at: i64) bool {
    if (!global) return false;
    if (s.off) return false;
    if (s.count == 0) return false;
    var any = false;
    for (s.watches[0..s.count]) |*w| {
        const got = job.get(w.path.slice()) orelse continue;
        var e = got.entry;
        e.at_ms = at;
        w.record(e);
        if (got.unit) |u| w.unit.set(u);
        any = true;
    }
    std.debug.assert(s.count <= watch_set.MAX_WATCHES);
    return any;
}

// A unit menu item on a picked value: one per watch it applies to.
pub const UnitItem = struct { watch: u8, kind: enum { use, clear } };

// The unit items for a picked value at `path` (a body path), `unit` its text when it would
// pass as a unit: Use for each other watch not already reading its unit there, Clear for a
// watch with a picked unit when the value is that watch's own or its unit's. None with
// watching off, in Settings (`global`) or for the request.
pub fn unit_items(
    s: *const Set,
    global: bool,
    path: []const u8,
    unit: ?[]const u8,
    out: []UnitItem,
) []UnitItem {
    std.debug.assert(out.len >= 2 * watch_set.MAX_WATCHES);
    var n: usize = 0;
    if (!global or s.off) return out[0..0];
    if (unit) |u| for (s.active(), 0..) |*w, i| {
        if (std.mem.eql(u8, w.path.slice(), path)) continue;
        if (std.mem.eql(u8, w.unit_path.slice(), path)) continue;
        // The sibling it already reads its unit from: nothing to change.
        const auto = w.unit_path.n == 0 and std.mem.eql(u8, w.unit.slice(), u);
        if (auto and watch_extract.is_sibling_path(w.path.slice(), path)) continue;
        out[n] = .{ .watch = @intCast(i), .kind = .use };
        n += 1;
    };
    for (s.active(), 0..) |*w, i| if (w.unit_path.n > 0) {
        const own = std.mem.eql(u8, w.path.slice(), path);
        if (!own and !std.mem.eql(u8, w.unit_path.slice(), path)) continue;
        out[n] = .{ .watch = @intCast(i), .kind = .clear };
        n += 1;
    };
    return out[0..n];
}

// The unit items of the menu on a picked value, for the request on show.
pub fn menu_unit_items(app: *App, pick_path: []const u8, unit: ?[]const u8, out: []UnitItem) []UnitItem {
    const s = active(app) orelse return out[0..0];
    return unit_items(s, on(app), body_path(pick_path) orelse return out[0..0], unit, out);
}

// The name a watch goes by in the menu: the chip's.
pub fn short_name(app: *App, i: usize) []const u8 {
    const s = active(app) orelse return "";
    if (i >= s.count) return "";
    return watch_text.short_path(s.watches[i].path.slice());
}

// Watch `i` reads its unit at `path` from now on, starting with `unit`, the value there now.
fn set_unit_path(w: *watch_set.Watch, path: []const u8, unit: []const u8) bool {
    if (path.len > watch_set.PATH_MAX) return false;
    if (std.mem.eql(u8, w.path.slice(), path)) return false;
    const u = watch_set.unit_text(unit) orelse return false;
    w.unit_path.set(path);
    w.unit.set(u);
    return true;
}

// The menu's Use as Unit: the picked string becomes watch `i`'s unit at once, and is read
// from the same path on every later send.
pub fn use_unit(app: *App, i: usize, pick_path: []const u8, unit: []const u8) void {
    const s = active(app) orelse return;
    if (i >= s.count) return;
    const path = body_path(pick_path) orelse return;
    if (!set_unit_path(&s.watches[i], path, unit)) return;
    save(app, s);
    app.toast("Unit set", .success);
}

// Clear Unit: back to the sibling rule, from the next send.
pub fn clear_unit(app: *App, i: usize) void {
    const s = active(app) orelse return;
    if (i >= s.count) return;
    s.watches[i].unit_path = .{};
    s.watches[i].unit = .{};
    save(app, s);
    app.toast("Unit cleared", .default);
}

fn save_active(app: *App) void {
    const s = active(app) orelse return;
    save(app, s);
}

// The Watch switch in the response bar: off, the request records nothing and shows nothing.
pub fn toggle_request(app: *App) void {
    const s = active(app) orelse return;
    s.off = !s.off;
    save_active(app);
}

pub fn hide(app: *App) void {
    const s = active(app) orelse return;
    s.hidden = true;
    save_active(app);
}

pub fn show(app: *App) void {
    const s = active(app) orelse return;
    s.hidden = false;
    save_active(app);
}

pub fn toggle_cards(app: *App) void {
    const s = active(app) orelse return;
    s.cards = !s.cards;
    save_active(app);
}

// A card's Clear History asks first; the watch is found again by its path when confirmed.
var clearing: watch_set.Text(watch_set.PATH_MAX) = .{};

pub fn ask_clear(app: *App, i: usize) void {
    const s = active(app) orelse return;
    if (i >= s.count) return;
    clearing = s.watches[i].path;
    confirm_dialog.ask(
        app,
        "Clear this value's history?",
        "Its earlier sends go; it is still watched from the next one.",
        zigui.on(App, clear_confirmed),
    );
    app.confirm.confirm_label = "Clear History";
}

fn clear_confirmed(app: *App) void {
    const s = active(app) orelse return;
    const i = s.find(clearing.slice()) orelse return;
    s.watches[i].count = 0;
    s.watches[i].trimmed = false;
    save_active(app);
    app.toast("History cleared", .default);
}

// Stop Watching asks first too: the value's history goes with it.
var stopping: watch_set.Text(watch_set.PATH_MAX) = .{};

pub fn ask_stop(app: *App, i: usize) void {
    const s = active(app) orelse return;
    if (i >= s.count) return;
    stopping = s.watches[i].path;
    confirm_dialog.ask(
        app,
        "Stop watching this value?",
        "Its history goes with it. You can watch it again from the response.",
        zigui.on(App, stop_confirmed),
    );
    app.confirm.confirm_label = "Stop Watching";
}

fn stop_confirmed(app: *App) void {
    const s = active(app) orelse return;
    const i = s.find(stopping.slice()) orelse return;
    stop(app, i);
}

pub fn stop(app: *App, i: usize) void {
    const s = active(app) orelse return;
    if (i >= s.count) return;
    s.remove(i);
    save_active(app);
    app.toast("Stopped watching", .default);
}

// Settings, Watch values. Off, nothing is recorded and nothing shows; what was kept stays
// for when it is turned on again.
pub fn toggle_global(app: *App) void {
    app.settings.watch_values = !app.settings.watch_values;
    app.save_settings();
}

pub fn forget_workspace(app: *App, ws: []const u8) void {
    if (set.is(ws, set.rid.slice())) set = .{};
    watch_file.forget_workspace(app.sys, base(), ws);
}

const testing = std.testing;

test "a picked value's path reads as a body path" {
    try testing.expectEqualStrings("a[0].b", body_path("res.body.a[0].b").?);
    try testing.expectEqualStrings("", body_path("res.body").?);
    try testing.expectEqualStrings("[2].id", body_path("res.body[2].id").?);
    try testing.expect(body_path("res.bodyx") == null);
    try testing.expect(body_path("res.status") == null);
}

fn found_job(s: *const Set, body: []const u8) Job {
    var job: Job = .{};
    job.capture(s);
    watch_extract.run(&job, testing.allocator, body);
    return job;
}

test "a landed send records what its worker found, at the send's time" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    _ = s.add("a.value");
    _ = s.add("gone");
    const job = found_job(s, "{\"a\": {\"value\": \"9.90\", \"currency\": \"EUR\"}}");
    try testing.expect(land(s, true, &job, 77));
    try testing.expectEqualStrings("9.90", s.watches[0].entries[0].value());
    try testing.expectEqual(@as(i64, 77), s.watches[0].entries[0].at_ms);
    try testing.expectEqualStrings("EUR", s.watches[0].unit.slice());
    try testing.expectEqual(watch_set.State.missing, s.watches[1].entries[0].state);
}

test "a hidden line stays hidden when a watched value moves; only Show brings it back" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    _ = s.add("n");
    const one = found_job(s, "{\"n\": 1}");
    const two = found_job(s, "{\"n\": 2}");
    try testing.expect(land(s, true, &one, 1));
    s.hidden = true;
    try testing.expect(land(s, true, &one, 2));
    try testing.expect(s.hidden);
    try testing.expect(land(s, true, &two, 3));
    try testing.expect(s.hidden);
}

test "with watching off, for the request or in Settings, a send records nothing" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    _ = s.add("n");
    const job = found_job(s, "{\"n\": 1}");
    s.off = true;
    try testing.expect(!land(s, true, &job, 1));
    try testing.expectEqual(@as(u16, 0), s.watches[0].count);
    s.off = false;
    try testing.expect(!land(s, false, &job, 1));
    try testing.expectEqual(@as(u16, 0), s.watches[0].count);
    const none: Job = .{};
    try testing.expect(!land(s, true, &none, 1)); // a send that captured nothing
    try testing.expect(land(s, true, &job, 1));
    try testing.expectEqual(@as(u16, 1), s.watches[0].count);
}

test "a picked unit path keeps the unit it reads, and takes it away when a send lacks it" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    _ = s.add("t");
    try testing.expect(!set_unit_path(&s.watches[0], "t", "x")); // its own path
    try testing.expect(!set_unit_path(&s.watches[0], "u", "a\nb"));
    try testing.expect(set_unit_path(&s.watches[0], "meta.u", " °C "));
    try testing.expectEqualStrings("°C", s.watches[0].unit.slice());
    const with = found_job(s, "{\"t\": 1, \"unit\": \"K\", \"meta\": {\"u\": \"°F\"}}");
    try testing.expect(land(s, true, &with, 1));
    try testing.expectEqualStrings("°F", s.watches[0].unit.slice());
    const without = found_job(s, "{\"t\": 2, \"unit\": \"K\"}");
    try testing.expect(land(s, true, &without, 2));
    try testing.expectEqualStrings("", s.watches[0].unit.slice());
}

test "the unit items: Use for a unit string on other watches, Clear only on its own or its unit" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    var buf: [2 * watch_set.MAX_WATCHES]UnitItem = undefined;
    try testing.expectEqual(@as(usize, 0), unit_items(s, true, "meta.u", "kg", &buf).len); // none
    _ = s.add("a");
    _ = s.add("meta.u");
    const uses = unit_items(s, true, "meta.u", "kg", &buf);
    try testing.expectEqual(@as(usize, 1), uses.len); // never a watch's own path
    try testing.expectEqual(UnitItem{ .watch = 0, .kind = .use }, uses[0]);
    try testing.expectEqual(@as(usize, 0), unit_items(s, true, "n", null, &buf).len); // a number
    try testing.expectEqual(@as(usize, 0), unit_items(s, false, "meta.u", "kg", &buf).len);
    s.off = true;
    try testing.expectEqual(@as(usize, 0), unit_items(s, true, "meta.u", "kg", &buf).len);
    s.off = false;
    try testing.expect(set_unit_path(&s.watches[0], "meta.u", "kg"));
    const set_now = unit_items(s, true, "meta.u", "kg", &buf);
    try testing.expectEqual(@as(usize, 1), set_now.len); // already its unit: Clear only
    try testing.expectEqual(UnitItem{ .watch = 0, .kind = .clear }, set_now[0]);
    const own = unit_items(s, true, "a", null, &buf);
    try testing.expectEqual(@as(usize, 1), own.len); // the watched value itself
    try testing.expectEqual(UnitItem{ .watch = 0, .kind = .clear }, own[0]);
    try testing.expectEqual(@as(usize, 0), unit_items(s, true, "meta.v", null, &buf).len);
    // A sibling the other watch already reads its unit from offers no Use for it.
    _ = s.add("meta.temp");
    s.watches[2].unit.set("K");
    const auto = unit_items(s, true, "meta.unit", "K", &buf);
    try testing.expectEqual(@as(usize, 2), auto.len); // Use for "a" and "meta.u" only
    try testing.expectEqual(UnitItem{ .watch = 0, .kind = .use }, auto[0]);
    try testing.expectEqual(UnitItem{ .watch = 1, .kind = .use }, auto[1]);
    const differs = unit_items(s, true, "meta.unit", "C", &buf);
    try testing.expectEqual(@as(usize, 3), differs.len); // not what it reads now: offered
    s.count = 2;
    const other = unit_items(s, true, "meta.v", "g", &buf);
    try testing.expectEqual(@as(usize, 2), other.len); // elsewhere: Use for both, no Clear
    try testing.expectEqual(UnitItem{ .watch = 0, .kind = .use }, other[0]);
    try testing.expectEqual(UnitItem{ .watch = 1, .kind = .use }, other[1]);
}
