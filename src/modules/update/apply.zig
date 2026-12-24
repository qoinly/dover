const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Sys = @import("../../platform/sys.zig").Sys;
const state = @import("state.zig");
const stage = @import("stage.zig");
const install = @import("install.zig");
const manifest = @import("manifest.zig");
const durable = @import("../../platform/durable.zig");
const paths = @import("../../platform/paths.zig");

// The apply step and the rollback, both run before any window, GPU or keychain work.
//
//   dover --apply-update <stage dir> --wait-pid <pid> [--relaunch]
//
// Dover starts this from its own, current binary as it quits. The current binary is the one known
// to start on this machine; the staged one has never run here, and if its apply code were broken
// there would be nothing left to put the old build back. The step waits for the quitting process,
// checks the stage again, renames the install to <install>.old, moves the staged build in (inside
// the install's own folder, so the renames are atomic) and, after a Restart, starts it.
//
// The new build is on probation until it has drawn a frame and stayed up 10 s (ui.zig). A build
// that starts MAX_STARTS times without that is swapped back for <install>.old at its next start.

const log = std.log.scoped(.update);
const tail = @import("../../platform/log_safe.zig").path_tail;

pub const FLAG = "--apply-update";
// The quitting Dover gets this long to exit before the swap is given up.
const WAIT_MS: u64 = 60_000;
const WAIT_STEP_MS: u64 = 100;

pub const Cli = struct {
    stage_dir: []const u8,
    pid: i32,
    relaunch: bool,
};

pub const CliError = error{BadArguments};

// Null when the arguments aren't an apply step's; an error when they are, but malformed.
pub fn parse_cli(args: []const []const u8) CliError!?Cli {
    if (args.len < 2 or !std.mem.eql(u8, args[1], FLAG)) return null;
    if (args.len != 5 and args.len != 6) return error.BadArguments;
    if (!std.mem.eql(u8, args[3], "--wait-pid")) return error.BadArguments;
    const stage_dir = args[2];
    if (stage_dir.len == 0 or !std.fs.path.isAbsolute(stage_dir) or !std.mem.endsWith(u8, stage_dir, ".stage")) return error.BadArguments;
    const pid = std.fmt.parseInt(i32, args[4], 10) catch return error.BadArguments;
    if (pid <= 1) return error.BadArguments;
    var again = false;
    if (args.len == 6) {
        if (!std.mem.eql(u8, args[5], "--relaunch")) return error.BadArguments;
        again = true;
    }
    return .{ .stage_dir = stage_dir, .pid = pid, .relaunch = again };
}

// The first thing main does: an apply step runs here and the process ends with its exit code.
pub fn main_hook(sys: Sys, args: std.process.Args) ?u8 {
    if (comptime !install.supported) return null;
    var it = args.iterate();
    var list: [6][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |a| {
        if (n == list.len) return if (n > 1 and std.mem.eql(u8, list[1], FLAG)) 2 else null;
        list[n] = a;
        n += 1;
    }
    const cli = (parse_cli(list[0..n]) catch {
        log.err("usage: dover " ++ FLAG ++ " <stage dir> --wait-pid <pid> [--relaunch]", .{});
        return 2;
    }) orelse return null;
    return run(sys, cli);
}

fn run(sys: Sys, cli: Cli) u8 {
    const io = sys.io;
    if (!wait_exit(cli.pid, WAIT_MS)) {
        log.err("Dover (pid {d}) didn't quit; the update waits for the next quit", .{cli.pid});
        return 1;
    }
    // Only a stage this install made: one in its own update cache, whatever the arguments say.
    const root = paths.file(sys, .cache, "update") catch |err| {
        log.err("cache dir: {s}", .{@errorName(err)});
        return 1;
    };
    defer sys.gpa.free(root);
    if (!stage.under_root(io, root, cli.stage_dir)) {
        log.err("{s} isn't a stage in {s}; refused", .{ tail(cli.stage_dir), tail(root) });
        return 2;
    }
    var rec = state.load(sys);
    const where = install.current(io);
    var vbuf: [stage.MAX_VERSION]u8 = undefined;
    const version = stage.stage_version(io, cli.stage_dir, &vbuf) orelse {
        log.err("{s} is no complete stage", .{tail(cli.stage_dir)});
        return 1;
    };
    // This Community build chose to upgrade: the add-on build of its own version may replace it.
    const same_ok = !build_options.addon and std.mem.eql(u8, rec.upgraded.get(), build_options.version);
    const ok = apply_stage(sys, &where, cli.stage_dir, version, same_ok);
    if (ok) {
        rec.applied.set(version);
        rec.starts = 0;
        rec.healthy = false;
        _ = rec.install.set(where.path());
        std.Io.Dir.cwd().deleteTree(io, cli.stage_dir) catch {};
    } else {
        // Recorded as a failure of this version, with a notice; its stage goes, so the next quit
        // doesn't try the same swap again.
        rec.notice.set(version);
        rec.notice_rollback = false;
        if (!std.mem.eql(u8, rec.fails_version.get(), version)) {
            rec.fails = 0;
            rec.fails_version.set(version);
        }
        rec.fails = @min(rec.fails + 1, state.MAX_FAILS);
        rec.fails_seq = rec.highest_seq;
        std.Io.Dir.cwd().deleteTree(io, cli.stage_dir) catch {};
    }
    state.save(sys, &rec);
    if (cli.relaunch and where.len > 0) relaunch(sys, where.path());
    return if (ok) 0 else 1;
}

fn apply_stage(sys: Sys, where: *const install.Install, stage_dir: []const u8, version: []const u8, same_ok: bool) bool {
    if (!where.can_update()) {
        log.err("this install can't be updated in place ({s})", .{@tagName(where.where)});
        return false;
    }
    const newer = if (manifest.valid_semver(version)) manifest.order(version, build_options.version) else .lt;
    if (newer == .lt or (newer == .eq and !same_ok)) {
        log.err("the stage holds {s}, which isn't newer than {s}", .{ version, build_options.version });
        return false;
    }
    var pbuf: [install.MAX_PATH + 300]u8 = undefined;
    const payload = stage.payload_in(sys.io, stage_dir, version, &pbuf) orelse {
        log.err("{s} is no complete stage", .{tail(stage_dir)});
        return false;
    };
    // Checked again: the stage sat in the cache folder since it was made. A binary must also be
    // the very file whose hash the stage recorded after its checks.
    if (install.kind == .binary and !stage.payload_hash_ok(sys.io, stage_dir, payload)) {
        log.err("the staged binary isn't the one that passed its checks", .{});
        return false;
    }
    install.check_staged(sys.io, sys.gpa, sys.env, payload, version, where.path()) catch |err| {
        log.err("the staged build failed its checks: {s}", .{@errorName(err)});
        return false;
    };
    swap(sys.io, sys.gpa, where.path(), payload, .{}) catch |err| {
        log.err("the swap failed: {s}; the old build stays", .{@errorName(err)});
        return false;
    };
    log.info("Dover {s} is in place", .{version});
    return true;
}

// Test hook: fail the swap at one of its steps.
pub const Inject = struct {
    fail_at: enum { none, move_in, park, place } = .none,
};

// `target` is replaced by `payload`, keeping the replaced build as <target>.old. On any failure
// the install is left as it was.
pub fn swap(io: std.Io, gpa: std.mem.Allocator, target: []const u8, payload: []const u8, inject: Inject) !void {
    std.debug.assert(std.fs.path.isAbsolute(target));
    const cwd = std.Io.Dir.cwd();
    var nbuf: [install.MAX_PATH + 16]u8 = undefined;
    const parent = std.fs.path.dirname(target) orelse return error.BadPath;
    const new = try std.fmt.bufPrint(&nbuf, "{s}/.{s}.new", .{ parent, std.fs.path.basename(target) });
    var obuf: [install.MAX_PATH + 8]u8 = undefined;
    const old = try std.fmt.bufPrint(&obuf, "{s}.old", .{target});

    // First beside the install, so the two renames that matter stay inside one folder.
    cwd.deleteTree(io, new) catch {};
    if (inject.fail_at == .move_in) return error.Injected;
    cwd.rename(payload, cwd, new, io) catch |err| switch (err) {
        error.CrossDevice => try copy_tree(io, gpa, payload, new),
        else => return err,
    };
    errdefer cwd.deleteTree(io, new) catch {};
    cwd.deleteTree(io, old) catch {};
    if (inject.fail_at == .park) return error.Injected;
    try cwd.rename(target, cwd, old, io);
    errdefer cwd.rename(old, cwd, target, io) catch |err| log.err("can't put {s} back: {s}", .{ tail(target), @errorName(err) });
    if (inject.fail_at == .place) return error.Injected;
    try cwd.rename(new, cwd, target, io);
}

// A copy that keeps executable bits and links, for a stage on another volume than the install.
fn copy_tree(io: std.Io, gpa: std.mem.Allocator, src: []const u8, dst: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const st = try cwd.statFile(io, src, .{ .follow_symlinks = false });
    if (st.kind == .file) return cwd.copyFile(src, cwd, dst, io, .{ .replace = false });
    var from = try cwd.openDir(io, src, .{ .iterate = true });
    defer from.close(io);
    try cwd.createDirPath(io, dst);
    var to = try cwd.openDir(io, dst, .{});
    defer to.close(io);
    var walker = try from.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |e| switch (e.kind) {
        .directory => try to.createDirPath(io, e.path),
        .file => try from.copyFile(e.path, to, e.path, io, .{ .replace = false }),
        .sym_link => {
            var lbuf: [std.fs.max_path_bytes]u8 = undefined;
            const n = try from.readLink(io, e.path, &lbuf);
            try to.symLink(io, lbuf[0..n], e.path, .{});
        },
        else => return error.Unsupported,
    };
}

// True once `pid` has exited, false when it outlived `ms`.
fn wait_exit(pid: i32, ms: u64) bool {
    var waited: u64 = 0;
    while (alive(pid)) : (waited += WAIT_STEP_MS) {
        if (waited >= ms) return false;
        std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .fromMilliseconds(WAIT_STEP_MS), .awake) catch {};
    }
    return true;
}

fn alive(pid: i32) bool {
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| return err == error.PermissionDenied;
    return true;
}

// Starts the build at `target` and doesn't wait for it. macOS opens the bundle through Launch
// Services, handing over the DOVER_* variables `open` would otherwise drop; Linux replaces this
// process with the binary.
pub fn relaunch(sys: Sys, target: []const u8) void {
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    const io = threaded.io();
    switch (builtin.os.tag) {
        .macos => {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(sys.gpa);
            var envs: std.ArrayList([]u8) = .empty;
            defer {
                for (envs.items) |e| sys.gpa.free(e);
                envs.deinit(sys.gpa);
            }
            // -n: a rollback runs this while the failed build, which Launch Services may still count
            // as the running app, hasn't exited yet.
            argv.appendSlice(sys.gpa, &.{ "/usr/bin/open", "-n" }) catch return;
            var map = sys.env.createMap(sys.gpa) catch return;
            defer map.deinit();
            var mit = map.iterator();
            while (mit.next()) |kv| {
                if (!std.mem.startsWith(u8, kv.key_ptr.*, "DOVER_")) continue;
                const pair = std.fmt.allocPrint(sys.gpa, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }) catch return;
                envs.append(sys.gpa, pair) catch {
                    sys.gpa.free(pair);
                    return;
                };
                argv.appendSlice(sys.gpa, &.{ "--env", pair }) catch return;
            }
            argv.append(sys.gpa, target) catch return;
            const res = std.process.run(sys.gpa, io, .{
                .argv = argv.items,
                .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
                .stdout_limit = .limited(4096),
                .stderr_limit = .limited(4096),
            }) catch |err| return log.err("open {s}: {s}", .{ tail(target), @errorName(err) });
            defer sys.gpa.free(res.stdout);
            defer sys.gpa.free(res.stderr);
            const ok = switch (res.term) {
                .exited => |code| code == 0,
                else => false,
            };
            // The exit, not open's output: that is free text from another program.
            var tb: [32]u8 = undefined;
            if (!ok) log.err("open {s} failed ({s})", .{ std.fs.path.basename(target), install.term_text(&tb, res.term) });
        },
        else => {
            const err = std.process.replace(io, .{ .argv = &.{target} });
            log.err("start {s}: {s}", .{ tail(target), @errorName(err) });
        },
    }
}

// Starts the apply step for this process's quit, from this binary. False when it couldn't start.
pub fn spawn(sys: Sys, stage_dir: []const u8, relaunch_after: bool) bool {
    if (comptime !install.supported) return false;
    var ebuf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.executablePath(sys.io, &ebuf) catch |err| {
        log.err("own path: {s}", .{@errorName(err)});
        return false;
    };
    var pbuf: [16]u8 = undefined;
    const pid = std.fmt.bufPrint(&pbuf, "{d}", .{durable.pid()}) catch return false;
    const base = [_][]const u8{ ebuf[0..n], FLAG, stage_dir, "--wait-pid", pid };
    const argv: []const []const u8 = if (relaunch_after) &(base ++ [_][]const u8{"--relaunch"}) else &base;
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    // Its own process group: a Ctrl-C to the terminal that started Dover doesn't stop the swap.
    _ = std.process.spawn(threaded.io(), .{ .argv = argv, .stdin = .ignore, .pgid = 0 }) catch |err| {
        log.err("can't start the update: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

// Restart to Update, once nothing is running: the apply step starts first, and only then is
// the quit's flush done and the process ended. A spawn that fails leaves the app exactly as it was,
// so a later quit still flushes. `ctx` provides spawn, flush, shutdown and exit; false when the
// spawn failed (exit doesn't return otherwise).
pub fn hand_off(ctx: anytype) bool {
    // The apply step waits for this process to exit, so it can't swap anything mid-flush.
    if (!ctx.spawn()) return false;
    ctx.flush();
    ctx.shutdown();
    ctx.exit();
    return true;
}

pub const Verdict = enum {
    // Not on probation.
    normal,
    // On probation: one more start counted.
    count,
    // Started MAX_STARTS times without reaching healthy: back to the old build.
    rollback,
};

pub fn decide(rec: *const state.Record, running_version: []const u8) Verdict {
    if (rec.healthy or rec.applied.len == 0) return .normal;
    if (!std.mem.eql(u8, rec.applied.get(), running_version)) return .normal;
    return if (rec.starts >= state.MAX_STARTS) .rollback else .count;
}

pub const Boot = enum { run, exit };

// The very first thing main does after the apply step: count a start on probation, and roll a
// build that keeps failing back to the one before it.
pub fn boot(sys: Sys) Boot {
    if (comptime !install.supported) return .run;
    var rec = state.load(sys);
    switch (decide(&rec, build_options.version)) {
        .normal => return .run,
        .count => {
            rec.starts += 1;
            state.save(sys, &rec);
            return .run;
        },
        .rollback => {},
    }
    // Copied out: the record's own copy is cleared before the relaunch.
    var tbuf: [install.MAX_PATH]u8 = undefined;
    const target = tbuf[0..rec.install.len];
    @memcpy(target, rec.install.get());
    // Only the install this process runs from is put back.
    const where = install.current(sys.io);
    if (!std.mem.eql(u8, where.path(), target)) {
        log.warn("{s} was updated, but this Dover runs from {s}; no rollback", .{ tail(target), tail(where.path()) });
        clear_probation(&rec);
        state.save(sys, &rec);
        return .run;
    }
    roll_back(sys.io, target) catch |err| {
        log.err("can't roll back to {s}.old: {s}", .{ tail(target), @errorName(err) });
        clear_probation(&rec);
        state.save(sys, &rec);
        return .run;
    };
    rec.bad.set(build_options.version);
    rec.notice.set(build_options.version);
    rec.notice_rollback = true;
    clear_probation(&rec);
    state.save(sys, &rec);
    log.warn("Dover {s} failed to start {d} times; the build before it is back", .{ build_options.version, state.MAX_STARTS });
    relaunch(sys, target);
    return .exit;
}

fn clear_probation(rec: *state.Record) void {
    rec.applied = .{};
    rec.starts = 0;
    rec.healthy = true;
    rec.install = .{};
}

// <target>.old back in place. The failed build is deleted; a running process keeps its open files.
pub fn roll_back(io: std.Io, target: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var obuf: [install.MAX_PATH + 8]u8 = undefined;
    const old = try std.fmt.bufPrint(&obuf, "{s}.old", .{target});
    var bbuf: [install.MAX_PATH + 8]u8 = undefined;
    const bad = try std.fmt.bufPrint(&bbuf, "{s}.bad", .{target});
    _ = try cwd.statFile(io, old, .{ .follow_symlinks = false });
    cwd.deleteTree(io, bad) catch {};
    try cwd.rename(target, cwd, bad, io);
    cwd.rename(old, cwd, target, io) catch |err| {
        cwd.rename(bad, cwd, target, io) catch {};
        return err;
    };
    cwd.deleteTree(io, bad) catch {};
}

const testing = std.testing;
const test_dir = @import("../../store/test_dir.zig");

test "cli: the apply step's arguments, and nothing else taken for them" {
    const c = (try parse_cli(&.{ "dover", FLAG, "/c/update/2.1.0.stage", "--wait-pid", "4242", "--relaunch" })).?;
    try testing.expectEqualStrings("/c/update/2.1.0.stage", c.stage_dir);
    try testing.expectEqual(@as(i32, 4242), c.pid);
    try testing.expect(c.relaunch);
    try testing.expect(!(try parse_cli(&.{ "dover", FLAG, "/c/2.1.0.stage", "--wait-pid", "7" })).?.relaunch);
    try testing.expect((try parse_cli(&.{"dover"})) == null);
    try testing.expect((try parse_cli(&.{ "dover", "--version" })) == null);
    for ([_][]const []const u8{
        &.{ "dover", FLAG },
        &.{ "dover", FLAG, "relative.stage", "--wait-pid", "7" },
        &.{ "dover", FLAG, "/c/2.1.0", "--wait-pid", "7" },
        &.{ "dover", FLAG, "/c/2.1.0.stage", "--pid", "7" },
        &.{ "dover", FLAG, "/c/2.1.0.stage", "--wait-pid", "1" },
        &.{ "dover", FLAG, "/c/2.1.0.stage", "--wait-pid", "x" },
        &.{ "dover", FLAG, "/c/2.1.0.stage", "--wait-pid", "7", "--other" },
    }) |bad| try testing.expectError(error.BadArguments, parse_cli(bad));
}

const SwapFixture = struct {
    buf: [128]u8 = undefined,
    abs: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    target: [std.fs.max_path_bytes]u8 = undefined,
    target_len: usize = 0,
    payload: [std.fs.max_path_bytes]u8 = undefined,
    payload_len: usize = 0,

    fn init(f: *SwapFixture) !void {
        const io = testing.io;
        const rel = test_dir.path(io, "swap", &f.buf);
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, rel);
        f.root = f.abs[0..try cwd.realPathFile(io, rel, &f.abs)];
        f.target_len = (try std.fmt.bufPrint(&f.target, "{s}/apps/Dover.app", .{f.root})).len;
        f.payload_len = (try std.fmt.bufPrint(&f.payload, "{s}/cache/2.1.0.stage/Dover.app", .{f.root})).len;
        try write(f.t(), "old");
        try write(f.p(), "new");
    }

    fn write(dir: []const u8, what: []const u8) !void {
        const io = testing.io;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        try std.Io.Dir.cwd().createDirPath(io, try std.fmt.bufPrint(&b, "{s}/Contents/MacOS", .{dir}));
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&b, "{s}/Contents/MacOS/dover", .{dir}), .data = what });
    }

    fn read(dir: []const u8, out: []u8) ![]const u8 {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        return std.Io.Dir.cwd().readFile(testing.io, try std.fmt.bufPrint(&b, "{s}/Contents/MacOS/dover", .{dir}), out);
    }

    fn t(f: *const SwapFixture) []const u8 {
        return f.target[0..f.target_len];
    }
    fn p(f: *const SwapFixture) []const u8 {
        return f.payload[0..f.payload_len];
    }
    fn deinit(f: *SwapFixture) void {
        std.Io.Dir.cwd().deleteTree(testing.io, f.root) catch {};
    }
};

test "swap: the staged build takes the install's place and the old one is kept beside it" {
    var f: SwapFixture = .{};
    try f.init();
    defer f.deinit();
    try swap(testing.io, testing.allocator, f.t(), f.p(), .{});
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("new", try SwapFixture.read(f.t(), &out));
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const old = try std.fmt.bufPrint(&ob, "{s}.old", .{f.t()});
    try testing.expectEqualStrings("old", try SwapFixture.read(old, &out));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, f.p(), .{}));
    // And a rollback puts the old one back.
    try roll_back(testing.io, f.t());
    try testing.expectEqualStrings("old", try SwapFixture.read(f.t(), &out));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, old, .{}));
}

test "swap: a failure at any step leaves the install as it was" {
    inline for (.{ .move_in, .park, .place }) |step| {
        var f: SwapFixture = .{};
        try f.init();
        defer f.deinit();
        try testing.expectError(error.Injected, swap(testing.io, testing.allocator, f.t(), f.p(), .{ .fail_at = step }));
        var out: [16]u8 = undefined;
        try testing.expectEqualStrings("old", try SwapFixture.read(f.t(), &out));
        var nb: [std.fs.max_path_bytes]u8 = undefined;
        const new = try std.fmt.bufPrint(&nb, "{s}/apps/.Dover.app.new", .{f.root});
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, new, .{}));
        var ob: [std.fs.max_path_bytes]u8 = undefined;
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fmt.bufPrint(&ob, "{s}.old", .{f.t()}), .{}));
    }
}

test "swap: a stage on another volume is copied in with its exec bit and links" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no mode bits or links on Windows
    var f: SwapFixture = .{};
    try f.init();
    defer f.deinit();
    const io = testing.io;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try std.fmt.bufPrint(&b, "{s}/Contents/MacOS/dover", .{f.p()});
    // Iterable, so a real descriptor: a plain open is O_PATH on Linux, where fchmod fails.
    var d = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(exe).?, .{ .iterate = true });
    defer d.close(io);
    try d.setPermissions(io, .fromMode(0o755));
    const file = try d.openFile(io, "dover", .{});
    try file.setPermissions(io, .fromMode(0o755));
    file.close(io);
    try d.symLink(io, "dover", "current", .{});
    var nb: [std.fs.max_path_bytes]u8 = undefined;
    const dst = try std.fmt.bufPrint(&nb, "{s}/copy/Dover.app", .{f.root});
    try copy_tree(io, testing.allocator, f.p(), dst);
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("new", try SwapFixture.read(dst, &out));
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    const copied = try std.fmt.bufPrint(&lb, "{s}/Contents/MacOS/dover", .{dst});
    try testing.expect((try std.Io.Dir.cwd().statFile(io, copied, .{})).permissions.toMode() & 0o100 != 0);
    var rl: [32]u8 = undefined;
    var cd = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(copied).?, .{});
    defer cd.close(io);
    try testing.expectEqualStrings("dover", rl[0..try cd.readLink(io, "current", &rl)]);
}

test "rollback: a build that keeps failing to start goes back on its third start" {
    var rec: state.Record = .{};
    try testing.expectEqual(Verdict.normal, decide(&rec, "2.1.0"));
    rec.applied.set("2.1.0");
    rec.healthy = false;
    _ = rec.install.set("/Applications/Dover.app");
    try testing.expectEqual(Verdict.count, decide(&rec, "2.1.0"));
    rec.starts = 1;
    try testing.expectEqual(Verdict.count, decide(&rec, "2.1.0"));
    rec.starts = state.MAX_STARTS;
    try testing.expectEqual(Verdict.rollback, decide(&rec, "2.1.0"));
    // Another build than the one on probation (the user installed one by hand), or a healthy one.
    try testing.expectEqual(Verdict.normal, decide(&rec, "2.0.0"));
    rec.healthy = true;
    try testing.expectEqual(Verdict.normal, decide(&rec, "2.1.0"));
}

test "rollback: the probation fields survive the record's file, and a record without an install has none" {
    var rec: state.Record = .{ .highest_seq = 3, .bucket = 1 };
    rec.applied.set("2.1.0");
    rec.healthy = false;
    rec.starts = 2;
    _ = rec.install.set("/Users/u/Applications/Dover.app");
    rec.bad.set("2.0.9");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try state.encode(&rec, testing.allocator, &out);
    const back = state.decode(out.items, testing.allocator);
    try testing.expectEqual(Verdict.rollback, decide(&back, "2.1.0"));
    try testing.expectEqualStrings("/Users/u/Applications/Dover.app", back.install.get());
    try testing.expectEqualStrings("2.0.9", back.bad.get());
    const loose = state.decode("highest_seq = 1\napplied = \"2.1.0\"\nhealthy = false\nstarts = 5\ninstall = \"relative/Dover.app\"\n", testing.allocator);
    try testing.expectEqual(Verdict.normal, decide(&loose, "2.1.0"));
}

const FakeQuit = struct {
    spawn_ok: bool,
    log: [4]u8 = undefined,
    n: usize = 0,

    fn note(f: *FakeQuit, c: u8) void {
        f.log[f.n] = c;
        f.n += 1;
    }
    pub fn spawn(f: *FakeQuit) bool {
        f.note('s');
        return f.spawn_ok;
    }
    pub fn flush(f: *FakeQuit) void {
        f.note('f');
    }
    pub fn shutdown(f: *FakeQuit) void {
        f.note('d');
    }
    pub fn exit(f: *FakeQuit) void {
        f.note('x');
    }
};

test "restart: the apply step starts before the quit's flush, and a failed start flushes nothing" {
    var ok: FakeQuit = .{ .spawn_ok = true };
    try testing.expect(hand_off(&ok));
    try testing.expectEqualStrings("sfdx", ok.log[0..ok.n]);
    var failed: FakeQuit = .{ .spawn_ok = false };
    try testing.expect(!hand_off(&failed));
    try testing.expectEqualStrings("s", failed.log[0..failed.n]);
}

test "rollback: without a kept old build nothing is moved" {
    var f: SwapFixture = .{};
    try f.init();
    defer f.deinit();
    try testing.expectError(error.FileNotFound, roll_back(testing.io, f.t()));
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("old", try SwapFixture.read(f.t(), &out));
}
