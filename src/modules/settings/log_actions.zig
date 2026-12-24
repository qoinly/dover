const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const Sys = @import("../../platform/sys.zig").Sys;
const log_file = @import("../../platform/log_file.zig");

// Settings > About's way to the log: Show Log opens its folder on a computer, Share Log hands
// it to the phone's share sheet.

const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

const PATH_MAX = 1100;
const ZONE_EVERY_S: f64 = 60;
const EXPORT_NAME = "dover.log";

var g_listening = false;
var g_zone_at: f64 = -ZONE_EVERY_S;

// Each frame: lines that waited are written, the zone offset is read again now and then (a
// trip or a daylight change), and a phone's save lands.
pub fn tick(app: *App, now: f64) void {
    if (now - g_zone_at >= ZONE_EVERY_S) {
        g_zone_at = now;
        const secs = std.Io.Clock.real.now(app.sys.io).toSeconds();
        log_file.set_offset(zigui.napi.time.local(secs).offset_s);
    }
    log_file.flush_stale();
    if (comptime is_mobile) poll(app);
}

// The log's folder in Finder (with the file selected), Explorer or the file manager. The file
// exists from the start of the run, so there is always something to show while the log is open.
pub fn show(app: *App) void {
    if (comptime is_mobile) return;
    log_file.flush();
    const dir = log_file.folder();
    if (dir.len == 0) return app.toast("Dover couldn't open its log file. Start it from a terminal to see the log.", .destructive);
    var pb: [PATH_MAX]u8 = undefined;
    const file = std.fmt.bufPrint(&pb, "{s}{c}{s}", .{ dir, std.fs.path.sep, log_file.NAME }) catch return;
    var argv_buf: [3][]const u8 = undefined;
    const argv = reveal_argv(builtin.os.tag, dir, file, &argv_buf) orelse return;
    // A Debug build can name the opener in the log instead of running it, so a test run reaches
    // this click without a file manager opening on the screen.
    if (comptime builtin.mode == .debug) if (app.sys.env.getAlloc(app.sys.gpa, "DOVER_SHOW_LOG_DRY")) |v| {
        app.sys.gpa.free(v);
        std.log.info("show log: would run {s} with {d} arguments", .{ argv[0], argv.len - 1 });
        return;
    } else |_| {};
    start_opener(app.sys, dir, file);
}

// What opens the folder: `open -R` selects the file in Finder, xdg-open opens the folder in the
// Linux file manager. Windows opens it through the shell, with no command line to parse (Explorer
// reads a comma in a path as the end of an argument). Null for a path that isn't absolute, so
// no value is ever read as an option.
pub fn reveal_argv(os: std.Target.Os.Tag, dir: []const u8, file: []const u8, out: *[3][]const u8) ?[]const []const u8 {
    std.debug.assert(dir.len > 0);
    std.debug.assert(file.len > dir.len);
    if (!absolute(os, dir) or !absolute(os, file)) return null;
    switch (os) {
        .macos => {
            out.* = .{ "open", "-R", file };
            return out[0..3];
        },
        .windows => {
            out.* = .{ "ShellExecuteW", "open", dir };
            return out[0..3];
        },
        else => {
            out[0] = "xdg-open";
            out[1] = dir;
            return out[0..2];
        },
    }
}

fn absolute(os: std.Target.Os.Tag, path: []const u8) bool {
    if (os != .windows) return path.len > 0 and path[0] == '/';
    if (path.len < 3) return false;
    return std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/');
}

// The opener runs on a thread of its own, which waits for it to exit (so it leaves no zombie)
// while the UI goes on.
const Opener = struct {
    sys: Sys,
    dir_buf: [PATH_MAX]u8,
    dir_len: usize,
    file_buf: [PATH_MAX]u8,
    file_len: usize,

    fn run(o: *Opener) void {
        defer o.sys.gpa.destroy(o);
        const dir = o.dir_buf[0..o.dir_len];
        const file = o.file_buf[0..o.file_len];
        std.debug.assert(dir.len > 0);
        std.debug.assert(file.len > dir.len);
        if (comptime builtin.os.tag == .windows) return shell_open(o.sys, dir);
        var argv_buf: [3][]const u8 = undefined;
        const argv = reveal_argv(builtin.os.tag, dir, file, &argv_buf) orelse return;
        var threaded: std.Io.Threaded = .init(o.sys.gpa, .{ .environ = o.sys.env });
        defer threaded.deinit();
        const res = std.process.run(o.sys.gpa, threaded.io(), .{
            .argv = argv,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        }) catch |e| {
            std.log.warn("show log: {s} didn't start: {s}", .{ argv[0], @errorName(e) });
            return;
        };
        o.sys.gpa.free(res.stdout);
        o.sys.gpa.free(res.stderr);
    }
};

const SW_SHOWNORMAL: c_int = 1;
extern "shell32" fn ShellExecuteW(
    hwnd: ?*anyopaque,
    operation: ?[*:0]const u16,
    file: [*:0]const u16,
    parameters: ?[*:0]const u16,
    directory: ?[*:0]const u16,
    show: c_int,
) callconv(.winapi) ?*anyopaque;

const COINIT_APARTMENTTHREADED: u32 = 0x2;
const COINIT_DISABLE_OLE1DDE: u32 = 0x4;
const S_OK: i32 = 0;
const S_FALSE: i32 = 1;
extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;

fn shell_open(sys: Sys, dir: []const u8) void {
    std.debug.assert(dir.len > 0);
    std.debug.assert(builtin.os.tag == .windows);
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(sys.gpa, dir) catch return;
    defer sys.gpa.free(wide);
    // The shell may hand the open to a COM handler; the opener's thread joins COM first.
    const hr = CoInitializeEx(null, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    defer if (hr == S_OK or hr == S_FALSE) CoUninitialize();
    const verb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    // Above 32 is success; the folder opens in Explorer.
    const r = @intFromPtr(ShellExecuteW(null, verb, wide.ptr, null, null, SW_SHOWNORMAL));
    if (r <= 32) std.log.warn("show log: the shell couldn't open the folder ({d})", .{r});
}

fn start_opener(sys: Sys, dir: []const u8, file: []const u8) void {
    std.debug.assert(dir.len > 0 and dir.len <= PATH_MAX);
    std.debug.assert(file.len > dir.len and file.len <= PATH_MAX);
    const o = sys.gpa.create(Opener) catch return;
    o.sys = sys;
    @memcpy(o.dir_buf[0..dir.len], dir);
    o.dir_len = dir.len;
    @memcpy(o.file_buf[0..file.len], file);
    o.file_len = file.len;
    const t = std.Thread.spawn(.{}, Opener.run, .{o}) catch {
        sys.gpa.destroy(o);
        return;
    };
    t.detach();
}

// The old files and the current one as one file, oldest line first, through the share sheet
// (mail, Save to Files, another app). zigui keeps the shared copy only as long as the share
// needs it.
pub fn share(app: *App) void {
    if (comptime !is_mobile) return;
    const bytes = log_file.read_all(app.sys.gpa) catch |e| {
        std.log.warn("share log: {s}", .{@errorName(e)});
        return app.toast("Couldn't read the log.", .destructive);
    };
    defer app.sys.gpa.free(bytes);
    if (bytes.len == 0) return app.toast("The log is empty.", .default);
    if (bytes.len > zigui.napi.links.share_bytes_max) return app.toast("The log is too large to share.", .destructive);
    // zigui ignores a call while its sheet is up.
    zigui.napi.links.share_file(EXPORT_NAME, "text/plain", bytes);
    g_listening = true;
}

// The sheet's outcome. A share the user backs out of says nothing, and the poll keeps
// listening: the sheet can stay up for another pick (iOS), or the pick can be reported just
// after the cancel (Android).
fn poll(app: *App) void {
    if (!g_listening) return;
    const out = zigui.napi.links.share_outcome() orelse return;
    switch (out) {
        .shared => {
            g_listening = false;
            app.toast("Log shared", .success);
        },
        .cancelled => {},
        .failed => {
            g_listening = false;
            app.toast("Couldn't share the log.", .destructive);
        },
    }
}

const testing = std.testing;

test "show log: Finder selects the file, the Linux file manager opens the folder, Windows the shell" {
    var argv: [3][]const u8 = undefined;
    const mac = reveal_argv(.macos, "/Users/a/Library/Application Support/app.usedover.dover/logs", "/Users/a/Library/Application Support/app.usedover.dover/logs/dover.log", &argv).?;
    try testing.expectEqual(@as(usize, 3), mac.len);
    try testing.expectEqualStrings("open", mac[0]);
    try testing.expectEqualStrings("-R", mac[1]);
    try testing.expectEqualStrings("/Users/a/Library/Application Support/app.usedover.dover/logs/dover.log", mac[2]);
    const win = reveal_argv(.windows, "C:\\Users\\a,b\\AppData\\Roaming\\app.usedover.dover\\logs", "C:\\Users\\a,b\\AppData\\Roaming\\app.usedover.dover\\logs\\dover.log", &argv).?;
    try testing.expectEqualStrings("ShellExecuteW", win[0]);
    try testing.expectEqualStrings("C:\\Users\\a,b\\AppData\\Roaming\\app.usedover.dover\\logs", win[2]);
    const lin = reveal_argv(.linux, "/home/a/.local/share/app.usedover.dover/logs", "/home/a/.local/share/app.usedover.dover/logs/dover.log", &argv).?;
    try testing.expectEqual(@as(usize, 2), lin.len);
    try testing.expectEqualStrings("xdg-open", lin[0]);
    try testing.expectEqualStrings("/home/a/.local/share/app.usedover.dover/logs", lin[1]);
}

test "show log: a path that isn't absolute is never handed to the opener" {
    var argv: [3][]const u8 = undefined;
    try testing.expect(reveal_argv(.linux, "-x/logs", "-x/logs/dover.log", &argv) == null);
    try testing.expect(reveal_argv(.macos, "logs", "logs/dover.log", &argv) == null);
    try testing.expect(reveal_argv(.windows, "-C\\logs", "-C\\logs\\dover.log", &argv) == null);
}
