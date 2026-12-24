const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

// The app's log on the device: every std.log line also goes to <data>/logs/dover.log, besides
// stderr. A file that reaches MAX_BYTES becomes dover.1.log, that one dover.2.log, and the
// oldest goes, so the log never takes more than (KEEP_OLD + 1) * MAX_BYTES. A megabyte holds
// several thousand lines, many days of the warnings Dover writes, and the three files together
// still fit in a mail.
pub const MAX_BYTES: u64 = 1 << 20;
pub const KEEP_OLD = 2;
pub const NAME = "dover.log";
pub const DIR_NAME = "logs";

// Lines wait in memory and are written together: at once for a warning or an error, otherwise
// when the buffer fills or the oldest waiting line is a second old.
const BUF_BYTES = 16 * 1024;
pub const LINE_MAX = 2048;
const FLUSH_AFTER_NS: i96 = std.time.ns_per_s;
const DIR_MAX = 1024;
const TRUNCATED = "...";

comptime {
    std.debug.assert(LINE_MAX < BUF_BYTES);
    std.debug.assert(KEEP_OLD >= 1 and KEEP_OLD <= 9);
}

// On Windows the profile's folders are already the user's alone.
const owner_only = builtin.os.tag != .windows;

pub const Sink = struct {
    mu: Io.Mutex = .init,
    // Lines logged before open() wait in the buffer; a failed open turns the sink off and
    // they go, as every later line does. stderr still has them all.
    state: enum { waiting, open, off } = .waiting,
    file: Io.File = undefined,
    dir_buf: [DIR_MAX]u8 = undefined,
    dir_len: usize = 0,
    size: u64 = 0, // bytes in the current file on disk
    buf: [BUF_BYTES]u8 = undefined,
    len: usize = 0,
    oldest_ns: i96 = 0,
    max_bytes: u64 = MAX_BYTES,

    // Open or create <dir>/dover.log for appending. False when it can't (no folder, another
    // Dover holds the file): this run logs to stderr only.
    pub fn open(s: *Sink, io: Io, dir_path: []const u8) bool {
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        if (s.state != .waiting) return s.state == .open;
        if (dir_path.len == 0 or dir_path.len + 1 + "dover.9.log".len > DIR_MAX) return s.turn_off();
        Io.Dir.cwd().createDirPath(io, dir_path) catch return s.turn_off();
        // Kept by its real, absolute path: the file manager gets it, and a relative one could read
        // as an option there.
        // Iterable, so a real descriptor: a plain open is O_PATH on Linux, where fchmod fails
        // (and a Debug build stops on it).
        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return s.turn_off();
        defer dir.close(io);
        if (owner_only) dir.setPermissions(io, .fromMode(0o700)) catch {};
        const n = dir.realPath(io, s.dir_buf[0 .. DIR_MAX - 1 - "dover.9.log".len]) catch
            return s.turn_off();
        s.dir_len = n;
        if (!s.open_current(io, false)) return s.turn_off();
        s.state = .open;
        if (s.size >= s.max_bytes) s.rotate(io);
        if (s.state == .open) s.write_out(io);
        return s.state == .open;
    }

    pub fn append(s: *Sink, io: Io, line: []const u8, urgent: bool, now_ns: i96) void {
        std.debug.assert(line.len <= LINE_MAX);
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        switch (s.state) {
            .off => return,
            .waiting => {
                if (s.len + line.len > s.buf.len) return;
                s.keep(line, now_ns);
                return;
            },
            .open => {},
        }
        if (s.len + line.len > s.buf.len) s.write_out(io);
        if (s.state == .open and s.size + s.len + line.len > s.max_bytes and s.size + s.len > 0) {
            s.write_out(io);
            if (s.state == .open) s.rotate(io);
        }
        if (s.state != .open) return;
        s.keep(line, now_ns);
        if (urgent or now_ns - s.oldest_ns >= FLUSH_AFTER_NS) s.write_out(io);
    }

    pub fn flush(s: *Sink, io: Io) void {
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        if (s.state == .open) s.write_out(io);
    }

    // From the UI loop: lines that waited a second are written even when no new one comes.
    // Never waits for the lock; a writer holding it writes them anyway.
    pub fn flush_stale(s: *Sink, io: Io, now_ns: i96) void {
        if (!s.mu.tryLock()) return;
        defer s.mu.unlock(io);
        if (s.state == .open and s.len > 0 and now_ns - s.oldest_ns >= FLUSH_AFTER_NS) s.write_out(io);
    }

    // For a panic: whatever waits is written if the lock is free, and nothing else is tried.
    pub fn flush_if_free(s: *Sink, io: Io) void {
        if (!s.mu.tryLock()) return;
        defer s.mu.unlock(io);
        if (s.state == .open) s.write_out(io);
    }

    pub fn close(s: *Sink, io: Io) void {
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        if (s.state == .open) {
            s.write_out(io);
            if (s.state == .open) s.file.close(io);
        }
        s.state = .off;
        s.len = 0;
    }

    // The folder the files are in, empty before open() succeeded.
    pub fn folder(s: *Sink) []const u8 {
        return s.dir_buf[0..s.dir_len];
    }

    // The old files then the current one, oldest line first, in one allocation (at most
    // (KEEP_OLD + 1) * MAX_BYTES plus what the buffer held).
    pub fn read_all(s: *Sink, io: Io, gpa: std.mem.Allocator) ![]u8 {
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        if (s.state != .open) return error.NoLog;
        s.write_out(io);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var i: usize = KEEP_OLD + 1;
        while (i > 0) {
            i -= 1;
            var pb: [DIR_MAX]u8 = undefined;
            const p = s.path(&pb, i);
            try append_tail(io, gpa, p, s.max_bytes + LINE_MAX, &out);
        }
        return out.toOwnedSlice(gpa);
    }

    // The file, or its last `limit` bytes from a line start when it is larger (a file a run
    // with a larger size left), onto `out`. A missing file adds nothing.
    fn append_tail(io: Io, gpa: std.mem.Allocator, p: []const u8, limit: u64, out: *std.ArrayList(u8)) !void {
        std.debug.assert(limit > LINE_MAX);
        const file = Io.Dir.cwd().openFile(io, p, .{}) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        defer file.close(io);
        const size = try file.length(io);
        const take: usize = @intCast(@min(size, limit));
        const start = out.items.len;
        try out.resize(gpa, start + take);
        const n = try file.readPositionalAll(io, out.items[start..], size - take);
        out.shrinkRetainingCapacity(start + n);
        if (take == size) return;
        // Cut to the first whole line.
        const got = out.items[start..];
        const nl = std.mem.indexOfScalar(u8, got, '\n') orelse return out.shrinkRetainingCapacity(start);
        std.mem.copyForwards(u8, got, got[nl + 1 ..]);
        out.shrinkRetainingCapacity(start + got.len - nl - 1);
        std.debug.assert(out.items.len <= start + take);
    }

    fn keep(s: *Sink, line: []const u8, now_ns: i96) void {
        std.debug.assert(s.len + line.len <= s.buf.len);
        if (s.len == 0) s.oldest_ns = now_ns;
        @memcpy(s.buf[s.len..][0..line.len], line);
        s.len += line.len;
    }

    fn turn_off(s: *Sink) bool {
        s.state = .off;
        s.len = 0;
        return false;
    }

    // dover.log for 0, dover.<n>.log for an older one.
    fn path(s: *Sink, buf: *[DIR_MAX]u8, n: usize) []const u8 {
        std.debug.assert(n <= KEEP_OLD);
        const d = s.folder();
        return if (n == 0)
            std.fmt.bufPrint(buf, "{s}{c}" ++ NAME, .{ d, std.fs.path.sep }) catch unreachable
        else
            std.fmt.bufPrint(buf, "{s}{c}dover.{d}.log", .{ d, std.fs.path.sep, n }) catch unreachable;
    }

    fn open_current(s: *Sink, io: Io, truncate: bool) bool {
        var pb: [DIR_MAX]u8 = undefined;
        const p = s.path(&pb, 0);
        // A second Dover on this computer finds the file taken and keeps to stderr. Windows
        // locks are mandatory, and one would keep the person from opening the file, so there
        // the lock is left out.
        const file = Io.Dir.cwd().createFile(io, p, .{
            .truncate = truncate,
            .lock = if (builtin.os.tag == .windows) .none else .exclusive,
            .lock_nonblocking = true,
            .permissions = if (owner_only) .fromMode(0o600) else .default_file,
        }) catch return false;
        // A file made before the mode was set keeps the one it had.
        if (owner_only) file.setPermissions(io, .fromMode(0o600)) catch {};
        const size = if (truncate) 0 else file.length(io) catch {
            file.close(io);
            return false;
        };
        s.file = file;
        s.size = size;
        return true;
    }

    fn write_out(s: *Sink, io: Io) void {
        std.debug.assert(s.state == .open);
        if (s.len == 0) return;
        // Windows has no lock on the file: a second Dover may have written since, so the end is
        // read again and its lines are not overwritten.
        if (builtin.os.tag == .windows) s.size = s.file.length(io) catch s.size;
        s.file.writePositionalAll(io, s.buf[0..s.len], s.size) catch {
            s.file.close(io);
            _ = s.turn_off();
            return;
        };
        s.size += s.len;
        s.len = 0;
    }

    fn rotate(s: *Sink, io: Io) void {
        std.debug.assert(s.state == .open);
        s.file.close(io);
        const cwd = Io.Dir.cwd();
        var from: [DIR_MAX]u8 = undefined;
        var to: [DIR_MAX]u8 = undefined;
        cwd.deleteFile(io, s.path(&to, KEEP_OLD)) catch {};
        var n: usize = KEEP_OLD;
        while (n > 0) : (n -= 1) {
            Io.Dir.rename(cwd, s.path(&from, n - 1), cwd, s.path(&to, n), io) catch {};
        }
        if (!s.open_current(io, true)) _ = s.turn_off();
    }
};

var sink: Sink = .{};
const phone = builtin.abi.isAndroid() or builtin.os.tag == .ios;
// Seconds east of UTC for the timestamps, set from the UI thread (the zone is read there).
var offset_s: std.atomic.Value(i32) = .init(0);

fn shared_io() Io {
    return std.Options.debug_io;
}

pub fn open(dir_path: []const u8) bool {
    return sink.open(shared_io(), dir_path);
}

pub fn flush() void {
    sink.flush(shared_io());
}

pub fn flush_stale() void {
    sink.flush_stale(shared_io(), clock_ns());
}

pub fn flush_if_free() void {
    sink.flush_if_free(shared_io());
}

pub fn folder() []const u8 {
    return sink.folder();
}

pub fn read_all(gpa: std.mem.Allocator) ![]u8 {
    return sink.read_all(shared_io(), gpa);
}

pub fn set_offset(seconds_east: i32) void {
    std.debug.assert(seconds_east > -24 * 3600 and seconds_east < 24 * 3600);
    offset_s.store(seconds_east, .monotonic);
}

// A Debug build takes a smaller file size from DOVER_LOG_MAX_BYTES, to see a rotation.
pub fn set_max_bytes(n: u64) void {
    std.debug.assert(builtin.mode == .debug);
    if (n < LINE_MAX) return;
    sink.mu.lockUncancelable(shared_io());
    defer sink.mu.unlock(shared_io());
    sink.max_bytes = n;
}

fn clock_ns() i96 {
    return Io.Clock.real.now(shared_io()).nanoseconds;
}

// Scopes zigui's development tools log under: layout and semantics dumps, typed keys, frame
// times. A dump holds what is on screen, so these stay on stderr.
fn to_file(comptime scope: @EnumLiteral()) bool {
    return comptime !std.mem.startsWith(u8, @tagName(scope), "zigui_");
}

// The std_options.logFn of the app: stderr as before, and the file.
pub fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    std.log.defaultLog(level, scope, fmt, args);
    file_only(level, scope, fmt, args);
}

// The file half alone, for an entry that has its own place for the line (Android's logcat).
pub fn file_only(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (comptime !to_file(scope)) return;
    const t = clock_ns();
    var buf: [LINE_MAX]u8 = undefined;
    const line = format_line(&buf, t, offset_s.load(.monotonic), level.asText(), @tagName(scope), fmt, args);
    // A phone app can be ended in the background without notice, so there each line is
    // written at once; a computer waits for a warning, a second or the quit.
    const urgent = phone or @backingInt(level) <= @backingInt(std.log.Level.warn);
    sink.append(shared_io(), line, urgent, t);
}

// "2026-12-18T14:03:22.123+07:00 warning default message\n". The message is one line of
// UTF-8: line breaks and other control bytes become spaces, a byte that isn't UTF-8 a '?',
// and a message too long for the line is cut and ends in "...".
pub fn format_line(
    buf: *[LINE_MAX]u8,
    t_ns: i96,
    off_s: i32,
    level: []const u8,
    scope: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) []const u8 {
    var w: Io.Writer = .fixed(buf[0 .. LINE_MAX - 1]);
    timestamp(&w, t_ns, off_s) catch unreachable;
    w.print(" {s} {s} ", .{ level, scope }) catch unreachable;
    const start = w.end;
    const cut = if (w.print(fmt, args)) false else |_| true;
    var end = clean(buf[start..w.end]) + start;
    if (cut) {
        end = @min(end, LINE_MAX - 1 - TRUNCATED.len);
        while (end > start and buf[end] & 0xC0 == 0x80) end -= 1;
        @memcpy(buf[end..][0..TRUNCATED.len], TRUNCATED);
        end += TRUNCATED.len;
    }
    buf[end] = '\n';
    std.debug.assert(end + 1 <= LINE_MAX);
    return buf[0 .. end + 1];
}

fn timestamp(w: *Io.Writer, t_ns: i96, off_s: i32) !void {
    const ms_total: i64 = @intCast(@divFloor(t_ns, std.time.ns_per_ms));
    const local_ms = ms_total + @as(i64, off_s) * 1000;
    const secs = @divFloor(local_ms, 1000);
    const ms: u64 = @intCast(local_ms - secs * 1000);
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const off_abs: u32 = @abs(off_s);
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}{c}{d:0>2}:{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        @as(u8, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
        ms,
        @as(u8, if (off_s < 0) '-' else '+'),
        off_abs / 3600,
        off_abs / 60 % 60,
    });
}

// Make `text` one line of valid UTF-8 in place; returns its length, which only shrinks when a
// cut multi-byte character at the end is dropped.
fn clean(text: []u8) usize {
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0x80) {
            if (b < 0x20 or b == 0x7F) text[i] = ' ';
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            text[i] = '?';
            i += 1;
            continue;
        };
        if (i + n > text.len) return i;
        if (!std.unicode.utf8ValidateSlice(text[i..][0..n])) {
            text[i] = '?';
            i += 1;
            continue;
        }
        i += n;
    }
    return text.len;
}

const testing = std.testing;

const Tmp = struct {
    tmp: testing.TmpDir,
    buf: [DIR_MAX]u8 = undefined,
    path: []const u8 = "",

    // In place: `path` points into the struct's own buffer.
    fn init(t: *Tmp) void {
        t.* = .{ .tmp = testing.tmpDir(.{}) };
        const n = t.tmp.dir.realPath(testing.io, &t.buf) catch unreachable;
        t.path = t.buf[0..n];
    }

    fn size(t: *Tmp, name: []const u8) ?u64 {
        const st = t.tmp.dir.statFile(testing.io, name, .{}) catch return null;
        return st.size;
    }

    fn read(t: *Tmp, name: []const u8, out: []u8) []const u8 {
        return t.tmp.dir.readFile(testing.io, name, out) catch "";
    }
};

fn test_line(buf: *[LINE_MAX]u8, n: usize, fill: u8) []const u8 {
    std.debug.assert(n >= 2 and n <= LINE_MAX);
    @memset(buf[0 .. n - 1], fill);
    buf[n - 1] = '\n';
    return buf[0..n];
}

test "log file: a line is a local timestamp with its offset, level, scope and message" {
    var buf: [LINE_MAX]u8 = undefined;
    // 2026-12-18T07:03:22.123Z, seen seven hours east.
    const t: i96 = 1_797_577_402_123 * std.time.ns_per_ms;
    const line = format_line(&buf, t, 7 * 3600, "warning", "default", "store: skipping {s}: {s}", .{ "a.toml", "Bad" });
    try testing.expectEqualStrings("2026-12-18T14:03:22.123+07:00 warning default store: skipping a.toml: Bad\n", line);
    const west = format_line(&buf, t, -(3 * 3600 + 30 * 60), "error", "update", "x", .{});
    try testing.expectEqualStrings("2026-12-18T03:33:22.123-03:30 error update x\n", west);
}

test "log file: a message stays one line of UTF-8, and a long one is cut" {
    var buf: [LINE_MAX]u8 = undefined;
    const line = format_line(&buf, 0, 0, "info", "default", "a\nb\r\tc {s} \xff d é", .{"x\x1by"});
    try testing.expectEqualStrings("1970-01-01T00:00:00.000+00:00 info default a b  c x y ? d é\n", line);
    var long: [3000]u8 = undefined;
    @memset(&long, 'z');
    long[LINE_MAX - 60] = 0xC3; // a two-byte character right where the cut lands nearby
    long[LINE_MAX - 59] = 0xA9;
    const cut = format_line(&buf, 0, 0, "info", "default", "{s}", .{long[0..]});
    try testing.expect(cut.len <= LINE_MAX);
    try testing.expect(std.mem.endsWith(u8, cut, TRUNCATED ++ "\n"));
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "log file: a full file moves to dover.1.log and the oldest goes" {
    var t: Tmp = undefined;
    t.init();
    defer t.tmp.cleanup();
    var s: Sink = .{ .max_bytes = 4096 };
    try testing.expect(s.open(testing.io, t.path));
    var lb: [LINE_MAX]u8 = undefined;
    // 1000-byte lines: four fit in a 4096-byte file, the fifth starts the next one.
    const fills = "abcdefghijklmnopqrstu";
    for (fills) |c| s.append(testing.io, test_line(&lb, 1000, c), false, 0);
    s.close(testing.io);
    try testing.expectEqual(@as(?u64, 1000), t.size(NAME));
    try testing.expectEqual(@as(?u64, 4000), t.size("dover.1.log"));
    try testing.expectEqual(@as(?u64, 4000), t.size("dover.2.log"));
    try testing.expectEqual(@as(?u64, null), t.size("dover.3.log"));
    var rb: [4096]u8 = undefined;
    // 21 lines: 'a' to 'l' went with the dropped files, 'u' is the current one.
    try testing.expectEqual(@as(u8, 'u'), t.read(NAME, &rb)[0]);
    try testing.expectEqual(@as(u8, 'q'), t.read("dover.1.log", &rb)[0]);
    try testing.expectEqual(@as(u8, 'm'), t.read("dover.2.log", &rb)[0]);
}

test "log file: open appends to what is there, and rotates a file already full" {
    var t: Tmp = undefined;
    t.init();
    defer t.tmp.cleanup();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = NAME, .data = "earlier\n" });
    var s: Sink = .{ .max_bytes = 4096 };
    s.append(testing.io, "before open\n", false, 0);
    try testing.expect(s.open(testing.io, t.path));
    s.append(testing.io, "after\n", true, 0);
    s.close(testing.io);
    var rb: [256]u8 = undefined;
    try testing.expectEqualStrings("earlier\nbefore open\nafter\n", t.read(NAME, &rb));

    var big: [5000]u8 = undefined;
    @memset(&big, 'x');
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = NAME, .data = &big });
    var s2: Sink = .{ .max_bytes = 4096 };
    try testing.expect(s2.open(testing.io, t.path));
    s2.close(testing.io);
    try testing.expectEqual(@as(?u64, 0), t.size(NAME));
    try testing.expectEqual(@as(?u64, 5000), t.size("dover.1.log"));
}

test "log file: lines wait until a warning, a second, or a flush" {
    var t: Tmp = undefined;
    t.init();
    defer t.tmp.cleanup();
    var s: Sink = .{};
    try testing.expect(s.open(testing.io, t.path));
    defer s.close(testing.io);
    s.append(testing.io, "info\n", false, 0);
    try testing.expectEqual(@as(?u64, 0), t.size(NAME));
    s.flush_stale(testing.io, FLUSH_AFTER_NS - 1);
    try testing.expectEqual(@as(?u64, 0), t.size(NAME));
    s.flush_stale(testing.io, FLUSH_AFTER_NS);
    try testing.expectEqual(@as(?u64, 5), t.size(NAME));
    s.append(testing.io, "warn\n", true, FLUSH_AFTER_NS);
    try testing.expectEqual(@as(?u64, 10), t.size(NAME));
}

test "log file: a folder that can't be made leaves the sink off, and logging goes on" {
    var t: Tmp = undefined;
    t.init();
    defer t.tmp.cleanup();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "taken", .data = "a file, not a folder" });
    var pb: [DIR_MAX]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "{s}{c}taken{c}logs", .{ t.path, std.fs.path.sep, std.fs.path.sep });
    var s: Sink = .{};
    s.append(testing.io, "waiting\n", false, 0);
    try testing.expect(!s.open(testing.io, p));
    s.append(testing.io, "after\n", true, 0);
    s.flush(testing.io);
    try testing.expectEqual(@as(usize, 0), s.len);
    try testing.expectError(error.NoLog, s.read_all(testing.io, testing.allocator));
}

test "log file: a second sink on the same file stays off" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: Tmp = undefined;
    t.init();
    defer t.tmp.cleanup();
    var a: Sink = .{};
    try testing.expect(a.open(testing.io, t.path));
    defer a.close(testing.io);
    var b: Sink = .{};
    try testing.expect(!b.open(testing.io, t.path));
}

test "log file: lines from several threads land whole" {
    var t: Tmp = undefined;
    t.init();
    defer t.tmp.cleanup();
    var s: Sink = .{ .max_bytes = 64 * 1024 };
    try testing.expect(s.open(testing.io, t.path));
    const per = 400;
    const Worker = struct {
        fn run(sk: *Sink, c: u8) void {
            var lb: [LINE_MAX]u8 = undefined;
            for (0..per) |i| sk.append(testing.io, test_line(&lb, 40 + i % 50, c), i % 37 == 0, 0);
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*th, i| th.* = try std.Thread.spawn(.{}, Worker.run, .{ &s, @as(u8, 'a') + @as(u8, @intCast(i)) });
    for (threads) |th| th.join();
    const all = try s.read_all(testing.io, testing.allocator);
    defer testing.allocator.free(all);
    s.close(testing.io);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, all, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        lines += 1;
        for (l) |c| try testing.expectEqual(l[0], c);
    }
    try testing.expectEqual(@as(usize, 4 * per), lines);
}

test "log file: read_all joins the old files before the current one" {
    var t: Tmp = undefined;
    t.init();
    defer t.tmp.cleanup();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "dover.2.log", .data = "two\n" });
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "dover.1.log", .data = "one\n" });
    var s: Sink = .{};
    try testing.expect(s.open(testing.io, t.path));
    defer s.close(testing.io);
    s.append(testing.io, "now\n", false, 0);
    const all = try s.read_all(testing.io, testing.allocator);
    defer testing.allocator.free(all);
    try testing.expectEqualStrings("two\none\nnow\n", all);
}

test "log file: an older file larger than the size is read from its last lines" {
    var t: Tmp = undefined;
    t.init();
    defer t.tmp.cleanup();
    var big: [12 * 1024]u8 = undefined;
    for (&big, 0..) |*c, i| c.* = if (i % 100 == 99) '\n' else 'a' + @as(u8, @intCast(i / 100 % 26));
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "dover.1.log", .data = &big });
    var s: Sink = .{ .max_bytes = 4096 };
    try testing.expect(s.open(testing.io, t.path));
    defer s.close(testing.io);
    s.append(testing.io, "now\n", false, 0);
    const all = try s.read_all(testing.io, testing.allocator);
    defer testing.allocator.free(all);
    try testing.expect(all.len <= 4096 + LINE_MAX + 4);
    try testing.expect(std.mem.endsWith(u8, all, big[big.len - 100 ..] ++ "now\n"));
    try testing.expect(all[99] == '\n'); // starts on a whole line
}

test "log file: zigui's development scopes stay off the file" {
    try testing.expect(to_file(.default));
    try testing.expect(to_file(.update));
    try testing.expect(!to_file(.zigui_semantics));
    try testing.expect(!to_file(.zigui_dbg));
}

test "log file: the folder and the files are the owner's alone" {
    if (!owner_only) return error.SkipZigTest;
    var t: Tmp = undefined;
    t.init();
    defer t.tmp.cleanup();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = NAME, .data = "open to all\n" });
    var s: Sink = .{};
    try testing.expect(s.open(testing.io, t.path));
    s.close(testing.io);
    const file = try t.tmp.dir.statFile(testing.io, NAME, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), file.permissions.toMode() & 0o777);
    const dir = try t.tmp.dir.stat(testing.io);
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), dir.permissions.toMode() & 0o777);
}
