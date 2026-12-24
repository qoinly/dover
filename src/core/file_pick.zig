const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");

// The one entry point for letting the user pick a file. Desktop: the native dialog blocks
// and on_pick fires inline. Mobile (Android's SAF, iOS's document picker): the system picker
// is async, so poll() (run each frame from App.tick) fires on_pick once the pick lands - with
// a readable copy of the file that keeps its own name. One pick is in flight at a time; a
// cancel drops the wait.
pub const OnPick = *const fn (ctx: *anyopaque, path: []const u8, name: []const u8) void;

const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

const Sys = @import("../platform/sys.zig").Sys;
const paths = @import("../platform/paths.zig");

var g_ctx: ?*anyopaque = null;
var g_cb: ?OnPick = null;
var g_once = false;
var g_swept = false;

// A phone's pick is a copy the picker made for the app. A flow that only reads it (an import,
// a theme, a schema) lists it here, and the copy goes at the next pick or the next start, when
// that flow is surely done (an import may read it again after a passphrase). A flow that keeps
// the path (an upload, a .proto, a client certificate) uses open and its copy stays.
const DONE_FILE = "picked-done";
const DONE_MAX = 16;

// `ctx` must outlive the pick (stable state, not a frame arena): on mobile it is used
// frames later, after the user returns from the system picker.
pub fn open(opts: zigui.Window.FilePickerOptions, ctx: *anyopaque, on_pick: OnPick) void {
    if (is_mobile) {
        zigui.napi.picker.open_file();
        g_ctx = ctx;
        g_cb = on_pick;
        return;
    }
    var buf: [1024]u8 = undefined;
    const path = zigui.Window.open_file(opts, &buf);
    if (path.len > 0) on_pick(ctx, path, std.fs.path.basename(path));
}

// open for a flow that reads the file and keeps no path to it: on a phone its copy is removed
// later (see DONE_FILE). On a desktop the path is the person's own file and is never touched.
pub fn open_once(opts: zigui.Window.FilePickerOptions, ctx: *anyopaque, on_pick: OnPick) void {
    open(opts, ctx, on_pick);
    g_once = is_mobile;
}

// The path the user chose in the desktop save dialog, or "" when cancelled. Mobile has no
// blocking save dialog, so it answers "" too; a caller that saves on mobile goes through the
// system's async picker instead (see the collection export).
pub fn save_path(opts: zigui.Window.FilePickerOptions, buf: []u8) []const u8 {
    if (is_mobile) return "";
    return zigui.Window.save_file(opts, buf);
}

pub fn poll(sys: Sys) void {
    if (!is_mobile) return;
    if (!g_swept) {
        g_swept = true;
        sweep(sys);
    }
    const cb = g_cb orelse return;
    if (zigui.napi.picker.pending()) return;
    const ctx = g_ctx.?;
    const once = g_once;
    g_cb = null;
    g_ctx = null;
    g_once = false;
    if (zigui.napi.picker.take_file()) |pf| {
        sweep(sys);
        cb(ctx, pf.path, pf.name);
        if (once) note(sys, pf.path);
        // The pick lands in tick, after this frame's overlay was built, and the loop is idle:
        // one more frame shows what the pick opened (the import confirm).
        zigui.animate();
    }
}

// Lists a one-shot copy for removal. Only the picker's own copies (under a picked/ folder) and
// at most DONE_MAX of them; past that the copy waits for the OS to clear it.
fn note(sys: Sys, path: []const u8) void {
    if (!is_picked_copy(path)) return;
    const p = paths.file(sys, .data, DONE_FILE) catch return;
    defer sys.gpa.free(p);
    var buf: [DONE_MAX * 1024]u8 = undefined;
    const had = std.Io.Dir.cwd().readFile(sys.io, p, &buf) catch "";
    if (std.mem.count(u8, had, "\n") >= DONE_MAX) return;
    if (had.len + path.len + 1 > buf.len) return;
    @memcpy(buf[had.len..][0..path.len], path);
    buf[had.len + path.len] = '\n';
    std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = p, .data = buf[0 .. had.len + path.len + 1] }) catch {};
}

// Removes the listed copies, then the list.
fn sweep(sys: Sys) void {
    const p = paths.file(sys, .data, DONE_FILE) catch return;
    defer sys.gpa.free(p);
    var buf: [DONE_MAX * 1024]u8 = undefined;
    const had = std.Io.Dir.cwd().readFile(sys.io, p, &buf) catch return;
    var it = std.mem.tokenizeScalar(u8, had, '\n');
    while (it.next()) |line| {
        if (is_picked_copy(line)) std.Io.Dir.cwd().deleteFile(sys.io, line) catch {};
    }
    std.Io.Dir.cwd().deleteFile(sys.io, p) catch {};
}

// A copy the phone's picker made: an absolute path in zigui's picker folder (Android's
// cache/picked/, iOS's tmp/picked/), no ".." and no line break. Anything else is never deleted.
fn is_picked_copy(path: []const u8) bool {
    if (path.len == 0 or path.len > 1023 or path[0] != '/') return false;
    if (std.mem.indexOfScalar(u8, path, '\n') != null) return false;
    const folder = if (builtin.os.tag == .ios) "/tmp/picked/" else "/cache/picked/";
    if (std.mem.indexOf(u8, path, folder) == null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

test "only the picker's own copies are ever listed for removal" {
    const t = std.testing;
    const own = if (builtin.os.tag == .ios)
        "/private/var/mobile/Containers/Data/Application/X/tmp/picked/U/c.json"
    else
        "/data/user/0/app.usedover.dover/cache/picked/123/c.json";
    try t.expect(is_picked_copy(own));
    try t.expect(!is_picked_copy("/data/user/0/app.usedover.dover/files/picked/1/c.json"));
    try t.expect(!is_picked_copy("/Users/me/Documents/c.json"));
    try t.expect(!is_picked_copy("cache/picked/1/c.json"));
    try t.expect(!is_picked_copy("/data/cache/picked/../../files/workspace.toml"));
    try t.expect(!is_picked_copy("/data/cache/picked/1/a\n/etc/passwd"));
    try t.expect(!is_picked_copy("/var/tmp/picked/../cache/picked/1/c.json"));
    try t.expect(!is_picked_copy(""));
}
