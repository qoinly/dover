const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Sys = @import("sys.zig").Sys;
const paths = @import("paths.zig");
const install = @import("../modules/update/install.zig");
const build_options = @import("build_options");
const manifest = @import("../modules/update/manifest.zig");

// macOS, once the window is up: Dover run from its disk image (or from the copy macOS makes of a
// quarantined download) offers to move itself to Applications; Dover run from anywhere else with
// its disk image still mounted offers to eject it and put the downloaded .dmg in the Trash. Both
// ask with the system's own alert. Nothing is ever deleted: a replaced Dover.app and the .dmg go
// to the Trash, where Finder's Put Back restores them.

const log = std.log.scoped(.first_launch);

pub const Outcome = enum { go_on, relaunching };

const RUN_TIMEOUT: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } };
const INFO_MAX = 64 << 10;
const DECLINED_FILE = "dmg-declined";

// The question waits until the window has drawn, and runs from the main queue rather than
// inside a frame: the alert is modal and spins its own run loop.
const ASK_AFTER_NS: i64 = 400 * std.time.ns_per_ms;
var scheduled_sys: Sys = undefined;

pub fn schedule(sys: Sys) void {
    if (comptime builtin.os.tag != .macos) return;
    scheduled_sys = sys;
    dispatch_after_f(dispatch_time(0, ASK_AFTER_NS), @ptrCast(&_dispatch_main_q), null, &asked);
}

fn asked(_: ?*anyopaque) callconv(.c) void {
    // A quit through exit runs the app's own flush (main's atexit handler) before the new copy
    // starts, which waits for this process to be gone.
    if (run(scheduled_sys) == .relaunching) std.process.exit(0);
}

extern "c" var _dispatch_main_q: anyopaque;
extern "c" fn dispatch_time(when: u64, delta: i64) u64;
extern "c" fn dispatch_after_f(when: u64, queue: *anyopaque, ctx: ?*anyopaque, work: *const fn (?*anyopaque) callconv(.c) void) void;

pub fn run(sys: Sys) Outcome {
    if (comptime builtin.os.tag != .macos) return .go_on;
    const here = install.current(sys.io);
    switch (here.where) {
        .disk_image, .translocated => return offer_move(sys, &here),
        .not_bundled, .unsupported, .unknown => return .go_on,
        .writable, .read_only => {
            if (installed(sys, here.path())) offer_eject(sys, here.path());
            return .go_on;
        },
    }
}

fn offer_move(sys: Sys, here: *const install.Install) Outcome {
    const src = here.path();
    var dir_buf: [install.MAX_PATH]u8 = undefined;
    const dir = applications_dir(sys, &dir_buf) orelse {
        log.warn("no Applications folder to move to", .{});
        return .go_on;
    };
    var dest_buf: [install.MAX_PATH]u8 = undefined;
    const dest = std.fmt.bufPrint(&dest_buf, "{s}/{s}", .{ dir, std.fs.path.basename(src) }) catch return .go_on;
    const there = occupant(sys, dest);
    // The same or a newer Dover is installed already: an older disk image never replaces it.
    if (there == .ours and !older_installed(sys, dest)) return .go_on;
    const why = if (here.where == .translocated)
        "Dover is running from a temporary copy macOS made of the download."
    else
        "Dover is running from its disk image.";
    var msg_buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "{s} In Applications it stays after the disk is ejected, and it can update itself.{s}", .{
        why,
        if (there == .ours) " The Dover already there goes to the Trash." else "",
    }) catch why;
    const answer = ask(sys, .{
        .title = "Move Dover to Applications?",
        .message = msg,
        .buttons = &.{ "Move to Applications", "Not Now" },
    });
    if (answer != 0) return .go_on;

    switch (there) {
        .none, .ours => {},
        .legacy => if (ask(sys, .{
            .title = "Replace Dover Legacy?",
            .message = "Dover Legacy is in Applications under the same name. It goes to the Trash and the new Dover takes its place. Its workspaces stay on this Mac.",
            .buttons = &.{ "Replace Dover Legacy", "Not Now" },
        }) != 0) return .go_on,
        .other => {
            tell(sys, "Couldn't move Dover", "Another app named Dover.app is in Applications. Rename or remove it, then open Dover again.");
            return .go_on;
        },
    }
    if (there != .none and !zigui.napi.files.move_to_trash(dest)) {
        tell(sys, "Couldn't move Dover", "The Dover already in Applications couldn't go to the Trash. Quit it if it is open, then open Dover from the disk image again.");
        return .go_on;
    }
    // Something put a new item there since the check: never copy into it.
    if (exists(sys, dest)) {
        tell(sys, "Couldn't move Dover", "Something else appeared in Applications under the same name. Open Dover from the disk image again.");
        return .go_on;
    }
    // --noqtn: this copy already passed Gatekeeper, and a quarantined copy that wasn't moved in
    // Finder would be started from a temporary location again (and asked to move again).
    if (!command(sys, &.{ "/usr/bin/ditto", "--noqtn", src, dest })) {
        tell(sys, "Couldn't move Dover", "The copy didn't finish. Drag Dover to the Applications folder yourself.");
        return .go_on;
    }
    log.info("moved to {s}", .{std.fs.path.basename(dir)});
    if (relaunch_after_exit(sys, dest)) return .relaunching;
    tell(sys, "Dover is in Applications now", "Quit this copy and open Dover from Applications.");
    return .go_on;
}

const Occupant = enum { none, ours, legacy, other };

// Dover Legacy, the app before 2.0, installed under the same bundle name.
const LEGACY_ID = "io.qoinly.dover";

// What already sits at `dest`: nothing, a Dover of ours (release or development), Dover Legacy,
// or some other app. Read with PlistBuddy, which takes binary and XML plists alike.
fn occupant(sys: Sys, dest: []const u8) Occupant {
    if (!exists(sys, dest)) return .none;
    var plist_buf: [install.MAX_PATH]u8 = undefined;
    const plist = std.fmt.bufPrint(&plist_buf, "{s}/Contents/Info.plist", .{dest}) catch return .other;
    var out_buf: [256]u8 = undefined;
    const out = capture(sys, &.{ "/usr/libexec/PlistBuddy", "-c", "Print :CFBundleIdentifier", plist }, &out_buf) orelse return .other;
    return occupant_of(std.mem.trim(u8, out, " \r\n"));
}

// True when the Dover at `dest` is older than this one, or its version can't be read.
fn older_installed(sys: Sys, dest: []const u8) bool {
    var plist_buf: [install.MAX_PATH]u8 = undefined;
    const plist = std.fmt.bufPrint(&plist_buf, "{s}/Contents/Info.plist", .{dest}) catch return true;
    var out_buf: [128]u8 = undefined;
    const out = capture(sys, &.{ "/usr/libexec/PlistBuddy", "-c", "Print :CFBundleShortVersionString", plist }, &out_buf) orelse return true;
    const v = std.mem.trim(u8, out, " \r\n");
    if (!manifest.valid_semver(v) or !manifest.valid_semver(build_options.version)) return true;
    return manifest.order(v, build_options.version) == .lt;
}

// The release id, whether this build is the release or the development one.
const family = if (std.mem.endsWith(u8, build_options.app_id, ".dev"))
    build_options.app_id[0 .. build_options.app_id.len - ".dev".len]
else
    build_options.app_id;

fn occupant_of(id: []const u8) Occupant {
    if (std.mem.eql(u8, id, LEGACY_ID)) return .legacy;
    if (std.mem.eql(u8, id, family) or (std.mem.startsWith(u8, id, family) and std.mem.eql(u8, id[family.len..], ".dev"))) return .ours;
    return .other;
}

// /Applications when this user may write there (an admin), else ~/Applications, made if needed.
fn applications_dir(sys: Sys, buf: []u8) ?[]const u8 {
    // A development build moves itself only into a folder named for the test, never into the
    // Applications folder of the Mac it is built on.
    if (comptime builtin.mode == .debug) return env(sys, "DOVER_APPLICATIONS_DIR", buf);
    const cwd = std.Io.Dir.cwd();
    if (cwd.access(sys.io, "/Applications", .{ .write = true })) |_| {
        const s = "/Applications";
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    } else |_| {}
    var home_buf: [install.MAX_PATH]u8 = undefined;
    const home = env(sys, "HOME", &home_buf) orelse return null;
    const d = std.fmt.bufPrint(buf, "{s}/Applications", .{home}) catch return null;
    cwd.createDirPath(sys.io, d) catch return null;
    return d;
}

// The new copy starts once this process has gone, through Launch Services, carrying the DOVER_*
// variables `open` would drop. The waiting is done by sh with the pid and path as arguments,
// never pasted into the script.
fn relaunch_after_exit(sys: Sys, dest: []const u8) bool {
    var pid_buf: [16]u8 = undefined;
    const pid = std.fmt.bufPrint(&pid_buf, "{d}", .{std.c.getpid()}) catch return false;
    const script = "p=$1; d=$2; shift 2; while /bin/kill -0 \"$p\" 2>/dev/null; do /bin/sleep 0.1; done; exec /usr/bin/open -n \"$@\" \"$d\"";
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(sys.gpa);
    var envs: std.ArrayList([]u8) = .empty;
    defer {
        for (envs.items) |e| sys.gpa.free(e);
        envs.deinit(sys.gpa);
    }
    argv.appendSlice(sys.gpa, &.{ "/bin/sh", "-c", script, "dover-relaunch", pid, dest }) catch return false;
    var map = sys.env.createMap(sys.gpa) catch return false;
    defer map.deinit();
    var it = map.iterator();
    while (it.next()) |kv| {
        if (!std.mem.startsWith(u8, kv.key_ptr.*, "DOVER_")) continue;
        const pair = std.fmt.allocPrint(sys.gpa, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }) catch return false;
        envs.append(sys.gpa, pair) catch {
            sys.gpa.free(pair);
            return false;
        };
        argv.appendSlice(sys.gpa, &.{ "--env", pair }) catch return false;
    }
    if (comptime builtin.mode == .debug) {
        var dry: [8]u8 = undefined;
        if (env(sys, "DOVER_FIRST_LAUNCH_DRY", &dry) != null) {
            log.info("would relaunch {s} with {d} arguments", .{ dest, argv.items.len - 1 });
            return false;
        }
    }
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    _ = std.process.spawn(threaded.io(), .{ .argv = argv.items, .stdin = .ignore, .pgid = 0 }) catch |e| {
        log.err("relaunch didn't start: {s}", .{@errorName(e)});
        return false;
    };
    return true;
}

// Run from an Applications folder (the test folder in a development build): only then has the
// disk image done its job.
fn installed(sys: Sys, bundle: []const u8) bool {
    const parent = std.fs.path.dirname(bundle) orelse return false;
    var buf: [install.MAX_PATH]u8 = undefined;
    if (comptime builtin.mode == .debug) {
        const d = env(sys, "DOVER_APPLICATIONS_DIR", &buf) orelse return false;
        return std.mem.eql(u8, parent, d);
    }
    if (std.mem.eql(u8, parent, "/Applications")) return true;
    const home = env(sys, "HOME", &buf) orelse return false;
    return std.mem.startsWith(u8, parent, home) and std.mem.eql(u8, parent[home.len..], "/Applications");
}

fn offer_eject(sys: Sys, bundle: []const u8) void {
    var info_buf: [INFO_MAX]u8 = undefined;
    const info = capture(sys, &.{ "/usr/bin/hdiutil", "info" }, &info_buf) orelse return;
    const img = find_image(info) orelse return;
    // Never the disk this Dover runs from.
    if (std.mem.startsWith(u8, bundle, img.mount) and bundle.len > img.mount.len and bundle[img.mount.len] == '/') return;
    var app_buf: [install.MAX_PATH]u8 = undefined;
    const app = std.fmt.bufPrint(&app_buf, "{s}/Dover.app", .{img.mount}) catch return;
    // Only an image that holds this Dover, not Dover Legacy's or any other app's.
    if (occupant(sys, app) != .ours) return;
    if (declined(sys, img.path)) return;

    var msg_buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "Dover is installed, and its disk image is still open. The download, {s}, can go to the Trash too.", .{std.fs.path.basename(img.path)}) catch return;
    const answer = ask(sys, .{
        .title = "Eject the Dover disk?",
        .message = msg,
        .buttons = &.{ "Eject and Move to Trash", "Not Now" },
    });
    if (answer != 0) return remember_declined(sys, img.path);
    if (!command(sys, &.{ "/usr/bin/hdiutil", "detach", img.mount })) {
        tell(sys, "Couldn't eject the Dover disk", "Eject it from the Finder sidebar, then drag the .dmg to the Trash.");
        return;
    }
    if (!zigui.napi.files.move_to_trash(img.path)) {
        tell(sys, "The download stayed where it is", "The disk is ejected, but the .dmg couldn't go to the Trash. You can drag it there yourself.");
        return;
    }
    log.info("ejected the disk image and put it in the Trash", .{});
}

pub const Image = struct { path: []const u8, mount: []const u8 };

// From `hdiutil info`: the first attached image named dover-*.dmg that is mounted under /Volumes.
pub fn find_image(info: []const u8) ?Image {
    var sections = std.mem.splitSequence(u8, info, "================================================");
    while (sections.next()) |sec| {
        var path: ?[]const u8 = null;
        var mount: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, sec, '\n');
        while (lines.next()) |line| {
            const key = "image-path";
            if (std.mem.startsWith(u8, line, key)) {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                path = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
            } else if (std.mem.startsWith(u8, line, "/dev/")) {
                // device, partition type, mount point: tab separated; a mount may hold spaces.
                const last_tab = std.mem.lastIndexOfScalar(u8, line, '\t') orelse continue;
                const m = std.mem.trimEnd(u8, line[last_tab + 1 ..], " \r");
                if (std.mem.startsWith(u8, m, "/Volumes/")) mount = m;
            }
        }
        const p = path orelse continue;
        const m = mount orelse continue;
        if (!is_dover_dmg(p)) continue;
        return .{ .path = p, .mount = m };
    }
    return null;
}

pub fn is_dover_dmg(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    const name = std.fs.path.basename(path);
    return std.ascii.startsWithIgnoreCase(name, "dover-") and std.ascii.endsWithIgnoreCase(name, ".dmg") and name.len > "dover-.dmg".len;
}

// A Not Now for one image holds for that image; a newer download asks again.
fn declined(sys: Sys, img: []const u8) bool {
    const p = paths.file(sys, .data, DECLINED_FILE) catch return false;
    defer sys.gpa.free(p);
    var buf: [install.MAX_PATH]u8 = undefined;
    const got = std.Io.Dir.cwd().readFile(sys.io, p, &buf) catch return false;
    return std.mem.eql(u8, std.mem.trim(u8, got, " \n"), img);
}

fn remember_declined(sys: Sys, img: []const u8) void {
    const p = paths.file(sys, .data, DECLINED_FILE) catch return;
    defer sys.gpa.free(p);
    std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = p, .data = img }) catch |e| log.warn("can't keep the answer: {s}", .{@errorName(e)});
}

// Development builds can answer from DOVER_FIRST_LAUNCH_ANSWER, a comma list taken in order
// ("0,1": the first question's first button, the next one's second; an empty item shows the
// real alert for that question).
var answered: usize = 0;

fn ask(sys: Sys, opts: zigui.Window.AlertOptions) usize {
    if (comptime builtin.mode == .debug) {
        var b: [128]u8 = undefined;
        if (env(sys, "DOVER_FIRST_LAUNCH_ANSWER", &b)) |list| {
            var it = std.mem.splitScalar(u8, list, ',');
            var i: usize = 0;
            const v = while (it.next()) |a| : (i += 1) {
                if (i == answered) break a;
            } else "1";
            answered += 1;
            if (v.len == 0) return zigui.Window.run_alert(opts);
            log.info("asked \"{s}\", answered {s} by DOVER_FIRST_LAUNCH_ANSWER", .{ opts.title, v });
            return std.fmt.parseInt(usize, v, 10) catch 1;
        }
    }
    return zigui.Window.run_alert(opts);
}

fn tell(sys: Sys, title: []const u8, message: []const u8) void {
    log.warn("{s}", .{title});
    _ = ask(sys, .{ .title = title, .message = message, .buttons = &.{"OK"}, .style = .warning });
}

fn exists(sys: Sys, path: []const u8) bool {
    std.Io.Dir.cwd().access(sys.io, path, .{}) catch return false;
    return true;
}

fn env(sys: Sys, key: []const u8, buf: []u8) ?[]const u8 {
    const v = sys.env.getAlloc(sys.gpa, key) catch return null;
    defer sys.gpa.free(v);
    if (v.len == 0 or v.len > buf.len) return null;
    @memcpy(buf[0..v.len], v);
    return buf[0..v.len];
}

// Runs `argv` and waits; true when it exited 0. The exit is logged, never the tool's own words.
fn command(sys: Sys, argv: []const []const u8) bool {
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    const res = std.process.run(sys.gpa, threaded.io(), .{
        .argv = argv,
        .timeout = RUN_TIMEOUT,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |e| {
        log.warn("{s} didn't start: {s}", .{ std.fs.path.basename(argv[0]), @errorName(e) });
        return false;
    };
    defer sys.gpa.free(res.stdout);
    defer sys.gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    var tb: [32]u8 = undefined;
    if (!ok) log.warn("{s} failed ({s})", .{ std.fs.path.basename(argv[0]), install.term_text(&tb, res.term) });
    return ok;
}

fn capture(sys: Sys, argv: []const []const u8, buf: []u8) ?[]const u8 {
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    const res = std.process.run(sys.gpa, threaded.io(), .{
        .argv = argv,
        .timeout = RUN_TIMEOUT,
        .stdout_limit = .limited(buf.len),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer sys.gpa.free(res.stdout);
    defer sys.gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    const n = @min(res.stdout.len, buf.len);
    @memcpy(buf[0..n], res.stdout[0..n]);
    return buf[0..n];
}

test "the Dover image is found in hdiutil info, mount points with spaces included" {
    const info = "framework       : 671\n" ++
        "================================================\n" ++
        "image-path      : /Users/a/Downloads/other.dmg\n" ++
        "/dev/disk4\tGUID_partition_scheme\t\n" ++
        "/dev/disk4s1\tApple_HFS\t/Volumes/Other\n" ++
        "================================================\n" ++
        "image-path      : /Users/a/Downloads/dover-2.0.0-macos-arm64.dmg\n" ++
        "shadow-path     : <none>\n" ++
        "/dev/disk5\tGUID_partition_scheme\t\n" ++
        "/dev/disk5s1\tApple_HFS\t/Volumes/Dover 2.0.0\n";
    const img = find_image(info).?;
    try std.testing.expectEqualStrings("/Users/a/Downloads/dover-2.0.0-macos-arm64.dmg", img.path);
    try std.testing.expectEqualStrings("/Volumes/Dover 2.0.0", img.mount);
}

test "what sits in Applications is told apart by its bundle id" {
    try std.testing.expectEqual(Occupant.ours, occupant_of(family));
    try std.testing.expectEqual(Occupant.ours, occupant_of(family ++ ".dev"));
    try std.testing.expectEqual(Occupant.legacy, occupant_of("io.qoinly.dover"));
    try std.testing.expectEqual(Occupant.other, occupant_of("com.example.dover"));
    try std.testing.expectEqual(Occupant.other, occupant_of(family ++ ".devx"));
}

test "only a file named dover-*.dmg counts as Dover's download" {
    try std.testing.expect(is_dover_dmg("/Users/a/Downloads/dover-2.0.0.dmg"));
    try std.testing.expect(is_dover_dmg("/Users/a/Downloads/Dover-2.0.0.DMG"));
    try std.testing.expect(!is_dover_dmg("/Users/a/Downloads/dover-.dmg"));
    try std.testing.expect(!is_dover_dmg("/Users/a/Downloads/other.dmg"));
    try std.testing.expect(!is_dover_dmg("/Users/a/Downloads/dover-2.0.0.zip"));
    try std.testing.expect(!is_dover_dmg("dover-2.0.0.dmg"));
    try std.testing.expect(find_image("image-path : /x/dover-1.dmg\n") == null); // not mounted
}
