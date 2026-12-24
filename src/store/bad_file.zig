const std = @import("std");
const log_safe = @import("../platform/log_safe.zig");
const Sys = @import("../platform/sys.zig").Sys;

// A hand-edited file that no longer parses falls back to defaults, and the next save would write
// over it, losing the user's edits. So it is moved aside first, as <name>.bad-<ms> (never
// deleted), logged, and the app says so once in a toast. Stores call keep() from whichever thread
// loads (client certificates load on send workers); App.tick lands the notice on the UI thread.

const log = std.log.scoped(.bad_file);

const NOTICE_MAX = 200;

var mu: std.atomic.Mutex = .unlocked;
var notice_buf: [NOTICE_MAX]u8 = undefined;
var notice_len: usize = 0;

// Moves `path` aside as `<path>.bad-<ms>` after `what` failed to parse from it ("Settings",
// "A draft") and queues the notice. If the move fails the file stays where it is (logged).
pub fn keep(sys: Sys, path: []const u8, what: []const u8, err: anyerror) void {
    keep_hinted(sys, path, what, "", err);
}

// keep, with a hint after the notice: what the user has to do about what the defaults lost.
pub fn keep_hinted(
    sys: Sys,
    path: []const u8,
    what: []const u8,
    hint: []const u8,
    err: anyerror,
) void {
    const ns = std.Io.Timestamp.now(sys.io, .real).nanoseconds;
    const ms: i64 = @intCast(@divTrunc(ns, std.time.ns_per_ms));
    keep_at(sys, path, .{ .what = what, .hint = hint }, err, ms);
}

const Note = struct { what: []const u8, hint: []const u8 };

const ATTEMPTS = 9;

// The rename never replaces: an earlier kept copy with the same name (the same millisecond, or a
// clock that stepped back) makes it try <ms>-2, <ms>-3 and so on instead.
fn keep_at(sys: Sys, path: []const u8, note: Note, err: anyerror, ms: i64) void {
    std.debug.assert(path.len > 0);
    std.debug.assert(note.what.len > 0);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    for (1..ATTEMPTS + 1) |n| {
        const dest = (if (n == 1)
            std.fmt.bufPrint(&buf, "{s}.bad-{d}", .{ path, ms })
        else
            std.fmt.bufPrint(&buf, "{s}.bad-{d}-{d}", .{ path, ms, n })) catch return;
        cwd.renamePreserve(path, cwd, dest, sys.io) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            // No no-replace rename here (exFAT, some network shares): a plain rename, but only
            // after checking the name is free, so a kept copy still isn't replaced.
            error.OperationUnsupported => {
                if (cwd.statFile(sys.io, dest, .{})) |_| continue else |_| {}
                cwd.rename(path, cwd, dest, sys.io) catch |e2| return log.warn(
                    "{s} didn't parse ({t}) and couldn't be kept aside: {t}",
                    .{ log_safe.path_tail(path), err, e2 },
                );
            },
            else => return log.warn(
                "{s} didn't parse ({t}) and couldn't be kept aside: {t}",
                .{ log_safe.path_tail(path), err, e },
            ),
        };
        log.warn("{s} didn't parse ({t}); kept as {s}", .{ log_safe.path_tail(path), err, std.fs.path.basename(dest) });
        return queue(note, dest[path.len..]);
    }
    log.warn("{s} didn't parse ({t}); {d} kept copies already exist", .{ log_safe.path_tail(path), err, ATTEMPTS });
}

// The toast names only the suffix: it wraps at spaces, and a whole file name is too wide for one
// line. The log above has the full path.
fn queue(note: Note, suffix: []const u8) void {
    std.debug.assert(std.mem.startsWith(u8, suffix, ".bad-"));
    while (!mu.tryLock()) std.atomic.spinLoopHint();
    defer mu.unlock();
    const text = (if (note.hint.len == 0) std.fmt.bufPrint(
        &notice_buf,
        "{s} couldn't be read; your file was kept, renamed to end in {s}",
        .{ note.what, suffix },
    ) else std.fmt.bufPrint(
        &notice_buf,
        "{s} couldn't be read, kept as {s}; {s}",
        .{ note.what, suffix, note.hint },
    )) catch notice_buf[0..0];
    notice_len = text.len;
    std.debug.assert(notice_len <= NOTICE_MAX);
}

// The queued notice, once: copied into `out` and cleared. Null when there is none.
pub fn take(out: []u8) ?[]const u8 {
    std.debug.assert(out.len >= NOTICE_MAX);
    while (!mu.tryLock()) std.atomic.spinLoopHint();
    defer mu.unlock();
    if (notice_len == 0) return null;
    const n = notice_len;
    @memcpy(out[0..n], notice_buf[0..n]);
    notice_len = 0;
    std.debug.assert(n > 0);
    return out[0..n];
}

const testing = std.testing;

fn test_sys() Sys {
    return .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = .{ .block = .empty },
    };
}

test "keeping a file never replaces an earlier kept copy" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const sys = test_sys();
    const io = sys.io;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/pins.toml", .{dir});
    try tmp.dir.writeFile(io, .{ .sub_path = "pins.toml.bad-7", .data = "first" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pins.toml", .data = "second" });

    keep_at(sys, path, .{ .what = "Pins", .hint = "" }, error.BadEscape, 7);

    var b: [16]u8 = undefined;
    try testing.expectEqualStrings("first", try tmp.dir.readFile(io, "pins.toml.bad-7", &b));
    try testing.expectEqualStrings("second", try tmp.dir.readFile(io, "pins.toml.bad-7-2", &b));
    var out: [NOTICE_MAX]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, take(&out).?, ".bad-7-2"));
}

test "a file that didn't parse is moved aside, never deleted, and noticed once" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const sys = test_sys();
    const io = sys.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.toml", .data = "theme_id = \"\\q\"\n" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/settings.toml", .{dir_buf[0..dir_len]});

    keep(sys, path, "Settings", error.BadEscape);

    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "settings.toml", .{}));
    var it = tmp.dir.iterate();
    var kept: usize = 0;
    while (try it.next(io)) |e| {
        if (!std.mem.startsWith(u8, e.name, "settings.toml.bad-")) continue;
        kept += 1;
        var b: [64]u8 = undefined;
        const kept_text = try tmp.dir.readFile(io, e.name, &b);
        try testing.expectEqualStrings("theme_id = \"\\q\"\n", kept_text);
    }
    try testing.expectEqual(@as(usize, 1), kept);
    var out: [NOTICE_MAX]u8 = undefined;
    const notice = take(&out).?;
    const want = "Settings couldn't be read; your file was kept, renamed to end in .bad-";
    try testing.expect(std.mem.startsWith(u8, notice, want));
    try testing.expectEqual(@as(?[]const u8, null), take(&out));
}
