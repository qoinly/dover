const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const Sys = @import("../../platform/sys.zig").Sys;
const paths = @import("../../platform/paths.zig");
const model = @import("../../model/root.zig");
const assert_eval = @import("../../net/assert_eval.zig");
const watch_set = @import("watch_set.zig");
const watch_file = @import("watch_file.zig");
const Set = watch_set.Set;
const Entry = watch_set.Entry;

// Watch Value: a value picked in a JSON response is read again from every later response of
// the same request, so a balance or a counter shows how it moved since the send before.
// Only on this device; the views are watch_view.zig and watch_history.zig.

// The set on show (the active tab's request), loaded from disk when the request changes.
var set: Set = .{};

var base_buf: [std.fs.max_path_bytes]u8 = undefined;
var base_len: usize = 0;

fn base() []const u8 {
    return base_buf[0..base_len];
}

pub fn init(sys: Sys) void {
    const data = paths.dir(sys, .data) catch |e| {
        std.log.warn("watch: no data folder ({s}); nothing is watched", .{@errorName(e)});
        return;
    };
    defer sys.gpa.free(data);
    if (data.len > base_buf.len) return;
    @memcpy(base_buf[0..data.len], data);
    base_len = data.len;
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = std.fmt.bufPrint(&rb, "{s}/" ++ watch_file.DIR, .{data}) catch return;
    std.Io.Dir.cwd().createDirPath(sys.io, root) catch return;
    // A history of values is this device's alone, not a backup's either.
    const os = builtin.os.tag;
    if (comptime os == .ios or os == .macos) _ = zigui.napi.device.exclude_from_backup(root);
}

fn on(app: *const App) bool {
    return app.settings.watch_values and base().len > 0;
}

// The set for (ws, rid), read from disk when it isn't the one in memory.
fn ensure(app: *App, ws: []const u8, rid: []const u8) *Set {
    std.debug.assert(ws.len > 0);
    std.debug.assert(rid.len > 0);
    if (!set.is(ws, rid)) watch_file.load(app.sys, base(), ws, rid, &set);
    return &set;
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
    return ensure(app, ws, rid);
}

// The response on the active tab, when it is a live one (not a saved example).
fn active_response(app: *App) ?*const model.ResponseRecord {
    if (app.active_tab >= app.open_count) return null;
    const t = &app.open_tabs[app.active_tab];
    if (t.viewing_example != null) return null;
    return t.response;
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

pub fn is_watched(app: *App, pick_path: []const u8) bool {
    const s = active(app) orelse return false;
    if (s.off) return false;
    return s.find(body_path(pick_path) orelse return false) != null;
}

// The menu's Watch Value on a picked value: start watching it, with the response on show as
// its first send; on a value already watched, stop.
pub fn toggle_value(app: *App, pick_path: []const u8) void {
    if (!app.settings.watch_values) return app.toast("Turn on Watch values in Settings", .default);
    const s = active(app) orelse return;
    const path = body_path(pick_path) orelse return;
    const was_off = s.off;
    s.off = false;
    s.hidden = false;
    if (s.find(path)) |i| {
        if (!was_off) s.remove(i);
        watch_file.save(app.sys, base(), s);
        return app.toast(if (was_off) "Watching value" else "Stopped watching", .default);
    }
    if (s.add(path) == .full) {
        s.off = was_off;
        return app.toast("A request can watch up to 8 values", .destructive);
    }
    if (active_response(app)) |rec| record_all(app.sys.gpa, s, rec, now_ms(app), s.count - 1);
    watch_file.save(app.sys, base(), s);
    app.toast("Watching value", .success);
}

// A response landed on `rid`'s tab; its send started in `ws`. Every watched value of the
// request is read from it, unless watching is off here or for the request.
pub fn landed(app: *App, ws: []const u8, rid: []const u8, rec: *const model.ResponseRecord) void {
    if (!on(app)) return;
    if (ws.len == 0 or rid.len == 0) return;
    const s = ensure(app, ws, rid);
    if (land(app.sys.gpa, s, app.settings.watch_values, rec, now_ms(app))) {
        watch_file.save(app.sys, base(), s);
    }
}

// Whether `rec` was read into `s`: not with watching off in Settings or for the request, and
// not for a send that failed (it has no body).
fn land(
    gpa: std.mem.Allocator,
    s: *Set,
    global: bool,
    rec: *const model.ResponseRecord,
    now: i64,
) bool {
    if (!global) return false;
    if (s.off) return false;
    if (s.count == 0) return false;
    if (rec.status_code == 0) return false;
    record_all(gpa, s, rec, now, null);
    return true;
}

// Read the watched values from `rec` (all of them, or `only`) and record each one found.
fn record_all(
    gpa: std.mem.Allocator,
    s: *Set,
    rec: *const model.ResponseRecord,
    now: i64,
    only: ?usize,
) void {
    std.debug.assert(!s.off);
    if (only) |i| std.debug.assert(i < s.count);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Numbers stay text, so 12.50 keeps its trailing zero and a long one its digits.
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, rec.body_text, .{
        .parse_numbers = false,
    }) catch return;
    const at = if (rec.sent_at > 0) rec.sent_at else now;
    for (s.watches[0..s.count], 0..) |*w, i| {
        if (only) |o| if (o != i) continue;
        const raw = scalar(a, root, w.path.slice()) orelse continue;
        w.record(Entry.of(at, raw));
        if (unit_of(root, w.path.slice())) |u| w.unit.set(u);
    }
}

// The text of the scalar at `path`: a string's contents, a number as written, true, false
// or null. Objects, arrays and a missing path have none.
fn scalar(a: std.mem.Allocator, root: std.json.Value, path: []const u8) ?[]const u8 {
    const v = if (path.len == 0) root else assert_eval.navigate(root, path) orelse return null;
    return switch (v) {
        .string, .number_string => |s| s,
        .bool => |b| if (b) "true" else "false",
        .null => "null",
        .integer => |n| std.fmt.allocPrint(a, "{d}", .{n}) catch null,
        .float, .array, .object => null,
    };
}

// A "currency" beside the value, as {"value": "10.00", "currency": "IDR"} sends it: a short
// code of letters, or nothing.
fn unit_of(root: std.json.Value, path: []const u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.');
    const leaf = if (dot) |d| path[d + 1 ..] else path;
    if (leaf.len == 0 or std.mem.indexOfScalar(u8, leaf, '[') != null) return null;
    if (std.mem.eql(u8, leaf, "currency")) return null;
    const up = if (dot) |d| path[0..d] else "";
    const parent = if (up.len > 0) assert_eval.navigate(root, up) orelse return null else root;
    if (parent != .object) return null;
    const c = parent.object.get("currency") orelse return null;
    if (c != .string) return null;
    if (c.string.len == 0 or c.string.len > watch_set.UNIT_MAX) return null;
    for (c.string) |ch| if (!std.ascii.isAlphabetic(ch)) return null;
    return c.string;
}

fn save_active(app: *App) void {
    const s = active(app) orelse return;
    watch_file.save(app.sys, base(), s);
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

// A card's menu: its history starts over, or the value is no longer watched.
pub fn reset(app: *App, i: usize) void {
    const s = active(app) orelse return;
    if (i >= s.count) return;
    s.watches[i].count = 0;
    save_active(app);
    app.toast("History cleared", .default);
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

fn response(status: u16, body: []const u8, sent_at: i64) model.ResponseRecord {
    return .{
        .status_code = status,
        .status_text = "",
        .duration_ms = 1,
        .size_bytes = body.len,
        .body_text = body,
        .sent_at = sent_at,
    };
}

fn test_set() !*Set {
    const s = try testing.allocator.create(Set);
    s.reset("ws", "r1");
    return s;
}

test "each landed response records what it says at every watched path" {
    const s = try test_set();
    defer testing.allocator.destroy(s);
    _ = s.add("data.amount.value");
    _ = s.add("data.code");
    _ = s.add("data.gone");
    const body =
        \\{"data": {"amount": {"value": 12.50, "currency": "IDR"}, "code": "A1"}}
    ;
    const rec = response(200, body, 5);
    record_all(testing.allocator, s, &rec, 99, null);
    try testing.expectEqualStrings("12.50", s.watches[0].entries[0].value());
    try testing.expectEqualStrings("IDR", s.watches[0].unit.slice());
    try testing.expectEqual(@as(i64, 5), s.watches[0].entries[0].at_ms);
    try testing.expectEqualStrings("A1", s.watches[1].entries[0].value());
    try testing.expectEqual(@as(u16, 0), s.watches[2].count); // not in this body
    record_all(testing.allocator, s, &rec, 99, 1);
    try testing.expectEqual(@as(u16, 1), s.watches[0].count);
    try testing.expectEqual(@as(u16, 2), s.watches[1].count);
}

test "with watching off, for the request or in Settings, a send records nothing" {
    const s = try test_set();
    defer testing.allocator.destroy(s);
    _ = s.add("n");
    const rec = response(200, "{\"n\": 1}", 0);
    s.off = true;
    try testing.expect(!land(testing.allocator, s, true, &rec, 1));
    try testing.expectEqual(@as(u16, 0), s.watches[0].count);
    s.off = false;
    try testing.expect(!land(testing.allocator, s, false, &rec, 1));
    try testing.expectEqual(@as(u16, 0), s.watches[0].count);
    const failed = response(0, "{\"n\": 2}", 0);
    try testing.expect(!land(testing.allocator, s, true, &failed, 1));
    try testing.expect(land(testing.allocator, s, true, &rec, 1));
    try testing.expectEqual(@as(u16, 1), s.watches[0].count);
}
