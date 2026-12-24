const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const manifest = @import("manifest.zig");
const version_label = @import("../../core/version_label.zig");

// Where this Dover runs from, whether it can replace itself there, and the checks a staged build
// must pass before it may take its place.
//
// A swap renames inside the install's own folder, so Dover updates in place only where that
// folder is writable by the user. Never through elevation: anywhere else gets a download link.

const log = std.log.scoped(.update);

pub const MAX_PATH = 1024;

// The platforms with an apply step. Windows has none yet; phones update through their stores.
pub const supported = switch (builtin.os.tag) {
    .macos => true,
    .linux => !builtin.abi.isAndroid(),
    else => false,
};

pub const Kind = enum {
    // macOS: Dover.app, swapped whole.
    bundle,
    // Linux: the dover binary.
    binary,
};

pub const kind: Kind = if (builtin.os.tag == .macos) .bundle else .binary;

pub const Where = enum {
    // A place Dover can update itself in.
    writable,
    // Not a platform with an apply step.
    unsupported,
    // Not inside an .app bundle (a development run from zig-out).
    not_bundled,
    // Run from a quarantined download, which macOS starts from a random read-only copy.
    translocated,
    // Run from the mounted .dmg.
    disk_image,
    // The folder belongs to someone else (/Applications owned by an admin, /opt, /usr/local).
    read_only,
    // The executable's path couldn't be read.
    unknown,
};

pub const Install = struct {
    where: Where = .unknown,
    // The bundle (macOS) or the binary (Linux) the swap replaces.
    buf: [MAX_PATH]u8 = undefined,
    len: usize = 0,

    pub fn path(self: *const Install) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn can_update(self: *const Install) bool {
        return self.where == .writable;
    }
};

// This process's install.
pub fn current(io: std.Io) Install {
    if (comptime !supported) return .{ .where = .unsupported };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.executablePath(io, &buf) catch return .{};
    return locate(io, buf[0..n]);
}

// The install an executable at `exe` belongs to, and whether it can update in place.
pub fn locate(io: std.Io, exe: []const u8) Install {
    if (comptime !supported) return .{ .where = .unsupported };
    var out: Install = .{};
    const target = switch (kind) {
        .bundle => bundle_of(exe) orelse return .{ .where = .not_bundled },
        // A binary replaced under a running process reads as "<path> (deleted)" in /proc.
        .binary => if (std.mem.endsWith(u8, exe, " (deleted)")) return out else exe,
    };
    if (target.len == 0 or target.len > MAX_PATH or !std.fs.path.isAbsolute(target)) return out;
    @memcpy(out.buf[0..target.len], target);
    out.len = target.len;
    out.where = where_of(io, target);
    return out;
}

// The bundle of "/x/Dover.app/Contents/MacOS/dover" is "/x/Dover.app".
pub fn bundle_of(exe: []const u8) ?[]const u8 {
    const tail = "/Contents/MacOS/";
    const at = std.mem.lastIndexOf(u8, exe, tail) orelse return null;
    const bundle = exe[0..at];
    if (!std.mem.endsWith(u8, bundle, ".app") or bundle.len <= ".app".len + 1) return null;
    if (std.mem.indexOfScalar(u8, exe[at + tail.len ..], '/') != null) return null;
    return bundle;
}

fn where_of(io: std.Io, target: []const u8) Where {
    if (kind == .bundle and std.mem.indexOf(u8, target, "/AppTranslocation/") != null) return .translocated;
    const parent = std.fs.path.dirname(target) orelse return .unknown;
    const cwd = std.Io.Dir.cwd();
    const parent_ok = if (cwd.access(io, parent, .{ .write = true })) true else |_| false;
    // Renaming a folder to another name also rewrites its "..", which needs write access on it.
    const self_ok = kind == .binary or (if (cwd.access(io, target, .{ .write = true, .follow_symlinks = false })) true else |_| false);
    if (parent_ok and self_ok) return .writable;
    if (kind == .bundle and std.mem.startsWith(u8, target, "/Volumes/")) return .disk_image;
    return .read_only;
}

// Every Linux build carries its version between these, so a staged binary can be checked without
// running it. Exported, so even a stripped release build keeps the bytes.
const MARKER_HEAD = "\x00dover-build-version=";
const marker = MARKER_HEAD ++ build_options.version ++ "\x00";
const marker_bytes: [marker.len]u8 = marker.*;
comptime {
    if (!builtin.is_test) @export(&marker_bytes, .{ .name = "dover_build_version" });
}

// The versions marked in `bytes`: true when there is at least one and every one is `version`.
pub fn carries_version(bytes: []const u8, version: []const u8) bool {
    var found = false;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, at, MARKER_HEAD)) |i| {
        at = i + MARKER_HEAD.len;
        const end = std.mem.indexOfScalarPos(u8, bytes, at, 0) orelse break;
        const v = bytes[at..end];
        // The needle itself sits somewhere in the binary too, followed by other bytes.
        if (v.len == 0 or v.len > 64 or !manifest.valid_semver(v)) continue;
        if (!std.mem.eql(u8, v, version)) return false;
        found = true;
    }
    return found;
}

// The bundle's own version fields, as build.zig writes them: the short version is `version`
// without its pre-release part, and the bundle version is the build number. The pre-release part
// is bound by the archive's SHA-256 in the signed manifest; the linker strips the version marker
// from a macOS release binary, so there is nothing else to read it from.
pub fn bundle_versions_ok(xml: []const u8, version: []const u8) bool {
    const short = plist_string(xml, "CFBundleShortVersionString") orelse return false;
    const want = version_label.bundle_short(version) orelse return false;
    if (!std.mem.eql(u8, short, want)) return false;
    const build = plist_string(xml, "CFBundleVersion") orelse return false;
    if (build.len == 0 or build.len > 10 or build[0] == '0') return false;
    for (build) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

// A string value of `key` in an XML property list's top dict, the way build/macos/Info.plist is
// written. A binary plist isn't read: Dover's own are XML.
pub fn plist_string(xml: []const u8, key: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, xml, "bplist")) return null;
    var buf: [128]u8 = undefined;
    const open = std.fmt.bufPrint(&buf, "<key>{s}</key>", .{key}) catch return null;
    const at = std.mem.indexOf(u8, xml, open) orelse return null;
    // A key named twice would let two readers see two values.
    if (std.mem.indexOfPos(u8, xml, at + open.len, open) != null) return null;
    const rest = std.mem.trimStart(u8, xml[at + open.len ..], " \t\r\n");
    if (!std.mem.startsWith(u8, rest, "<string>")) return null;
    const v = rest["<string>".len..];
    const end = std.mem.indexOf(u8, v, "</string>") orelse return null;
    const value = v[0..end];
    if (std.mem.indexOfAny(u8, value, "<&") != null) return null;
    return value;
}

pub const CheckError = error{
    Missing,
    NotExecutable,
    WrongVersion,
    WrongBundleId,
    WrongExecutable,
    BadSignature,
    WrongTeam,
} || std.mem.Allocator.Error;

// `payload` is the staged Dover.app or dover binary. `running` is this install's bundle or binary,
// for the code signing team on macOS.
pub fn check_staged(io: std.Io, gpa: std.mem.Allocator, env: std.process.Environ, payload: []const u8, version: []const u8, running: ?[]const u8) CheckError!void {
    switch (kind) {
        .bundle => try check_bundle(io, gpa, env, payload, version, running),
        .binary => try check_binary(io, gpa, payload, version),
    }
}

fn check_binary(io: std.Io, gpa: std.mem.Allocator, payload: []const u8, version: []const u8) CheckError!void {
    const st = std.Io.Dir.cwd().statFile(io, payload, .{ .follow_symlinks = false }) catch return error.Missing;
    if (st.kind != .file) return error.Missing;
    if (comptime builtin.os.tag != .windows) if (st.permissions.toMode() & 0o100 == 0) return error.NotExecutable;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, payload, gpa, .limited(256 << 20)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Missing,
    };
    defer gpa.free(bytes);
    if (!std.mem.startsWith(u8, bytes, "\x7fELF")) return error.NotExecutable;
    if (!carries_version(bytes, version)) return error.WrongVersion;
}

fn check_bundle(io: std.Io, gpa: std.mem.Allocator, env: std.process.Environ, payload: []const u8, version: []const u8, running: ?[]const u8) CheckError!void {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const plist_path = std.fmt.bufPrint(&pbuf, "{s}/Contents/Info.plist", .{payload}) catch return error.Missing;
    const xml = std.Io.Dir.cwd().readFileAlloc(io, plist_path, gpa, .limited(64 << 10)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Missing,
    };
    defer gpa.free(xml);
    if (!bundle_versions_ok(xml, version)) return error.WrongVersion;
    const id = plist_string(xml, "CFBundleIdentifier") orelse return error.WrongBundleId;
    if (!std.mem.eql(u8, id, build_options.app_id)) return error.WrongBundleId;
    const exe = plist_string(xml, "CFBundleExecutable") orelse return error.WrongExecutable;
    if (!std.mem.eql(u8, exe, "dover")) return error.WrongExecutable;
    const exe_path = std.fmt.bufPrint(&pbuf, "{s}/Contents/MacOS/dover", .{payload}) catch return error.Missing;
    const st = std.Io.Dir.cwd().statFile(io, exe_path, .{ .follow_symlinks = false }) catch return error.Missing;
    if (st.kind != .file) return error.Missing;
    if (st.permissions.toMode() & 0o100 == 0) return error.NotExecutable;

    const verified = tool_ok(gpa, env, &.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", payload });
    if (!verified) return error.BadSignature;
    const theirs = team_of(gpa, env, payload);
    const ours = if (running) |r| team_of(gpa, env, r) else null;
    if (ours) |o| {
        const t = theirs orelse return error.WrongTeam;
        if (!std.mem.eql(u8, o.get(), t.get())) return error.WrongTeam;
    } else log.info("this build has no signing team (ad-hoc); the staged build's team isn't compared", .{});
}

const Team = struct {
    buf: [32]u8 = undefined,
    len: usize = 0,
    fn get(t: *const Team) []const u8 {
        return t.buf[0..t.len];
    }
};

// The TeamIdentifier codesign reports, or null for an ad-hoc or unsigned bundle.
fn team_of(gpa: std.mem.Allocator, env: std.process.Environ, bundle: []const u8) ?Team {
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = env });
    defer threaded.deinit();
    const res = std.process.run(gpa, threaded.io(), .{
        .argv = &.{ "/usr/bin/codesign", "-dv", "--verbose=2", bundle },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        .stdout_limit = .limited(16 << 10),
        .stderr_limit = .limited(16 << 10),
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return parse_team(res.stderr);
}

pub fn parse_team(out: []const u8) ?Team {
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const key = "TeamIdentifier=";
        if (!std.mem.startsWith(u8, line, key)) continue;
        const v = std.mem.trim(u8, line[key.len..], " \r");
        if (v.len == 0 or v.len > 32 or std.mem.eql(u8, v, "not set")) return null;
        for (v) |c| if (!std.ascii.isAlphanumeric(c)) return null;
        var t: Team = .{};
        @memcpy(t.buf[0..v.len], v);
        t.len = v.len;
        return t;
    }
    return null;
}

fn tool_ok(gpa: std.mem.Allocator, env: std.process.Environ, argv: []const []const u8) bool {
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = env });
    defer threaded.deinit();
    const res = std.process.run(gpa, threaded.io(), .{
        .argv = argv,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
        .stdout_limit = .limited(64 << 10),
        .stderr_limit = .limited(64 << 10),
    }) catch |err| {
        log.warn("{s}: {s}", .{ argv[0], @errorName(err) });
        return false;
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    // The exit, not the tool's output: that is free text from another program, up to 64 KB.
    var tb: [32]u8 = undefined;
    if (!ok) log.warn("{s} refused the staged build ({s})", .{ argv[0], term_text(&tb, res.term) });
    return ok;
}

// The download was checked against the signed manifest; Gatekeeper's quarantine prompt would only
// ask the user about a file Dover already verified.
pub fn clear_quarantine(io: std.Io, gpa: std.mem.Allocator, root: []const u8) void {
    if (comptime builtin.os.tag != .macos) return;
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    unquarantine(root);
    var walker = dir.walk(gpa) catch return;
    defer walker.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (walker.next(io) catch null) |e| {
        const p = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ root, e.path }, 0) catch continue;
        unquarantine(p);
    }
}

const XATTR_NOFOLLOW: c_int = 1;
extern "c" fn removexattr(path: [*:0]const u8, name: [*:0]const u8, options: c_int) c_int;

fn unquarantine(path: []const u8) void {
    if (comptime builtin.os.tag != .macos) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return;
    _ = removexattr(z.ptr, "com.apple.quarantine", XATTR_NOFOLLOW);
}

const testing = std.testing;
const test_dir = @import("../../store/test_dir.zig");

test "the bundle of an executable path" {
    try testing.expectEqualStrings("/Applications/Dover.app", bundle_of("/Applications/Dover.app/Contents/MacOS/dover").?);
    try testing.expectEqualStrings("/Users/u/Applications/Dover Beta.app", bundle_of("/Users/u/Applications/Dover Beta.app/Contents/MacOS/dover").?);
    try testing.expect(bundle_of("/x/zig-out/bin/dover") == null);
    try testing.expect(bundle_of("/x/Dover/Contents/MacOS/dover") == null);
    try testing.expect(bundle_of("/x/Dover.app/Contents/MacOS/sub/dover") == null);
    try testing.expect(bundle_of("/.app/Contents/MacOS/dover") == null);
}

test "the version marker: found, and refused when it names another version or none" {
    const v = build_options.version;
    try testing.expect(carries_version("junk" ++ marker ++ "more", v));
    try testing.expect(carries_version(MARKER_HEAD ++ "\x00junk" ++ marker, v));
    try testing.expect(!carries_version("no marker at all", v));
    try testing.expect(!carries_version(MARKER_HEAD ++ "9.9.9\x00", v));
    try testing.expect(!carries_version(marker ++ MARKER_HEAD ++ "9.9.9\x00", v));
    try testing.expect(!carries_version(MARKER_HEAD ++ "../x\x00", "../x"));
}

test "bundle versions: the short version without its pre-release part, and a build number" {
    const plist = struct {
        fn of(comptime short: []const u8, comptime build: []const u8) []const u8 {
            return "<plist><dict><key>CFBundleShortVersionString</key><string>" ++ short ++ "</string><key>CFBundleVersion</key><string>" ++ build ++ "</string></dict></plist>";
        }
    }.of;
    try testing.expect(bundle_versions_ok(plist("2.0.0", "2026122201"), "2.0.0"));
    try testing.expect(bundle_versions_ok(plist("2.1.0", "2026123001"), "2.1.0-beta.3"));
    try testing.expect(bundle_versions_ok(plist("0.0.1", "1"), "0.0.1-e2e.1"));
    try testing.expect(!bundle_versions_ok(plist("2.0.1", "2026122201"), "2.0.0"));
    try testing.expect(!bundle_versions_ok(plist("2.0.0", "2.0.0"), "2.0.0"));
    try testing.expect(!bundle_versions_ok(plist("2.0.0", "0"), "2.0.0"));
    try testing.expect(!bundle_versions_ok(plist("2.0.0", ""), "2.0.0"));
    try testing.expect(!bundle_versions_ok("<plist><dict></dict></plist>", "2.0.0"));
}

test "Info.plist values, and a plist that names a key twice or hides markup" {
    const xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<plist version="1.0">
        \\<dict>
        \\  <key>CFBundleIdentifier</key><string>app.usedover.dover</string>
        \\  <key>CFBundleVersion</key>
        \\  <string>2.1.0</string>
        \\  <key>CFBundleExecutable</key><string>dover</string>
        \\  <key>NSHighResolutionCapable</key><true/>
        \\</dict>
        \\</plist>
    ;
    try testing.expectEqualStrings("2.1.0", plist_string(xml, "CFBundleVersion").?);
    try testing.expectEqualStrings("dover", plist_string(xml, "CFBundleExecutable").?);
    try testing.expect(plist_string(xml, "NSHighResolutionCapable") == null);
    try testing.expect(plist_string(xml, "Missing") == null);
    try testing.expect(plist_string("<key>A</key><string>1</string><key>A</key><string>2</string>", "A") == null);
    try testing.expect(plist_string("<key>A</key><string>1<!-- x --></string>", "A") == null);
    try testing.expect(plist_string("bplist00<key>A</key><string>1</string>", "A") == null);
}

test "codesign's team line" {
    try testing.expectEqualStrings("ABCDE12345", parse_team("Executable=/x\nTeamIdentifier=ABCDE12345\nSealed Resources=none\n").?.get());
    try testing.expect(parse_team("TeamIdentifier=not set\n") == null);
    try testing.expect(parse_team("Signature=adhoc\n") == null);
    try testing.expect(parse_team("TeamIdentifier=AB/CD\n") == null);
}

test "no apply from an install whose folder can't be written" {
    if (comptime !supported) return error.SkipZigTest;
    const io = testing.io;
    var b: [128]u8 = undefined;
    const root = test_dir.path(io, "install-where", &b);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(io, root);
    const abs_len = try std.Io.Dir.cwd().realPathFile(io, root, &abs_buf);
    const abs = abs_buf[0..abs_len];
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = switch (kind) {
        .bundle => try std.fmt.bufPrint(&pbuf, "{s}/apps/Dover.app/Contents/MacOS/dover", .{abs}),
        .binary => try std.fmt.bufPrint(&pbuf, "{s}/apps/dover", .{abs}),
    };
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(exe).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "x" });
    const ok = locate(io, exe);
    try testing.expectEqual(Where.writable, ok.where);
    try testing.expect(std.mem.endsWith(u8, ok.path(), if (kind == .bundle) "/apps/Dover.app" else "/apps/dover"));

    var apps_buf: [std.fs.max_path_bytes]u8 = undefined;
    const apps = try std.fmt.bufPrint(&apps_buf, "{s}/apps", .{abs});
    // Iterable, so a real descriptor: a plain open is O_PATH on Linux, where fchmod fails.
    var apps_dir = try std.Io.Dir.cwd().openDir(io, apps, .{ .iterate = true });
    defer apps_dir.close(io);
    try apps_dir.setPermissions(io, .fromMode(0o555));
    defer apps_dir.setPermissions(io, .fromMode(0o755)) catch {};
    const locked = locate(io, exe);
    // Root writes anywhere, so the refusal is only visible to a normal user.
    if (locked.where == .writable) return error.SkipZigTest;
    try testing.expectEqual(Where.read_only, locked.where);
    try testing.expect(!locked.can_update());
    if (kind == .bundle) {
        try testing.expectEqual(Where.translocated, locate(io, "/private/var/folders/x/AppTranslocation/ABC/d/Dover.app/Contents/MacOS/dover").where);
        try testing.expectEqual(Where.not_bundled, locate(io, "/x/zig-out/bin/dover").where);
    }
}

// How a child process ended, for the log.
pub fn term_text(buf: *[32]u8, term: std.process.Child.Term) []const u8 {
    return switch (term) {
        .exited => |code| std.fmt.bufPrint(buf, "exit code {d}", .{code}) catch unreachable,
        .signal, .stopped => |sig| std.fmt.bufPrint(buf, "signal {d}", .{@backingInt(sig)}) catch unreachable,
        .unknown => |n| std.fmt.bufPrint(buf, "status {d}", .{n}) catch unreachable,
    };
}
