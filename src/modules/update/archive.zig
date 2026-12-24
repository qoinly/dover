const std = @import("std");
const builtin = @import("builtin");

// Unpacks a downloaded update into an empty folder. The archive passed its signed size and
// SHA-256 first, but every byte is still read as hostile: an entry may not leave the folder by
// its name or through a link, the total size and the entry count are capped before anything is
// written, and only plain files, folders and in-folder symlinks are made.
//
// Symlinks are made last, after every file and folder, so no entry is ever written through one.
// A link's target is relative and has no ".." at all: with every link pointing at or below its
// own folder, no chain of links can climb out, which a lexical check alone can't promise.

pub const Format = enum { zip, tar_gz };

pub const Limits = struct {
    // The sum of the entries' sizes, as their headers declare them; nothing past it is read.
    max_bytes: u64,
    max_entries: u32,
};

pub const Error = error{
    BadName,
    BadLink,
    LinkInPath,
    TooLarge,
    TooManyEntries,
    Unsupported,
    Truncated,
};

const MAX_NAME = 512;
const MAX_DEPTH = 32;
const MAX_LINK = 256;
const MAX_LINKS = 256;
// The stage only ever holds this user's own files: nothing setuid, setgid, sticky or writable by others.
const FILE_MODE: u32 = 0o644;
const EXEC_MODE: u32 = 0o755;

const S_IFMT: u32 = 0o170000;
const S_IFREG: u32 = 0o100000;
const S_IFDIR: u32 = 0o040000;
const S_IFLNK: u32 = 0o120000;

const Link = struct { name: []const u8, target: []const u8 };

const Unpacker = struct {
    io: std.Io,
    dest: std.Io.Dir,
    limits: Limits,
    arena: std.mem.Allocator,
    bytes: u64 = 0,
    entries: u32 = 0,
    links: std.ArrayList(Link) = .empty,

    fn count(u: *Unpacker, size: u64) Error!void {
        u.entries += 1;
        if (u.entries > u.limits.max_entries) return error.TooManyEntries;
        if (size > u.limits.max_bytes - u.bytes) return error.TooLarge;
        u.bytes += size;
        std.debug.assert(u.bytes <= u.limits.max_bytes);
    }

    fn dir(u: *Unpacker, name: []const u8) !void {
        try u.dest.createDirPath(u.io, name);
    }

    fn open_file(u: *Unpacker, name: []const u8, exec: bool) !std.Io.File {
        if (std.fs.path.dirnamePosix(name)) |parent| try u.dest.createDirPath(u.io, parent);
        const mode: u32 = if (exec) EXEC_MODE else FILE_MODE;
        return u.dest.createFile(u.io, name, .{
            .exclusive = true,
            .permissions = if (comptime builtin.os.tag == .windows) .default_file else .fromMode(@intCast(mode)),
        });
    }

    fn link(u: *Unpacker, name: []const u8, target: []const u8) !void {
        try check_target(target);
        if (u.links.items.len >= MAX_LINKS) return error.TooManyEntries;
        try u.links.append(u.arena, .{ .name = try u.arena.dupe(u8, name), .target = try u.arena.dupe(u8, target) });
    }

    // After every file: a link whose own path runs through another link is refused, so making it
    // can't land outside the folder either.
    fn finish_links(u: *Unpacker) !void {
        for (u.links.items) |l| {
            for (u.links.items) |other| if (proper_prefix(other.name, l.name)) return error.LinkInPath;
            if (std.fs.path.dirnamePosix(l.name)) |parent| try u.dest.createDirPath(u.io, parent);
            try u.dest.symLink(u.io, l.target, l.name, .{});
        }
    }
};

// `a` is a folder on the path of `b`: "x/y" for "x/y/z".
fn proper_prefix(a: []const u8, b: []const u8) bool {
    return b.len > a.len and std.mem.startsWith(u8, b, a) and b[a.len] == '/';
}

// An entry name as a path below the folder: relative, "/"-separated, no "." or ".." part, no
// empty part, nothing a platform would read as a drive or a stream. A leading "./" and a trailing
// "/" are dropped.
pub fn clean_name(raw: []const u8) Error![]const u8 {
    var name = raw;
    while (std.mem.startsWith(u8, name, "./")) name = name[2..];
    while (name.len > 0 and name[name.len - 1] == '/') name = name[0 .. name.len - 1];
    if (name.len == 0 or name.len > MAX_NAME) return error.BadName;
    if (name[0] == '/') return error.BadName;
    for (name) |c| if (c == 0 or c == '\\' or c == ':' or c < 0x20) return error.BadName;
    var depth: usize = 0;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.BadName;
        depth += 1;
    }
    if (depth > MAX_DEPTH) return error.BadName;
    return name;
}

fn check_target(target: []const u8) Error!void {
    if (target.len == 0 or target.len > MAX_LINK) return error.BadLink;
    if (target[0] == '/') return error.BadLink;
    for (target) |c| if (c == 0 or c == '\\' or c == ':' or c < 0x20) return error.BadLink;
    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.BadLink;
    }
}

// Unpacks `archive_path` into `dest`, which the caller made empty. On an error part of the
// archive may be on disk: the caller deletes the folder.
pub fn unpack(io: std.Io, gpa: std.mem.Allocator, archive_path: []const u8, dest: std.Io.Dir, format: Format, limits: Limits) !void {
    std.debug.assert(limits.max_entries > 0);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var u: Unpacker = .{ .io = io, .dest = dest, .limits = limits, .arena = arena.allocator() };
    const file = try std.Io.Dir.cwd().openFile(io, archive_path, .{});
    defer file.close(io);
    switch (format) {
        .zip => try unzip(&u, file),
        .tar_gz => try untar(&u, file),
    }
    try u.finish_links();
}

fn unzip(u: *Unpacker, file: std.Io.File) !void {
    var rbuf: [16 * 1024]u8 = undefined;
    var fr = file.reader(u.io, &rbuf);
    var it = std.zip.Iterator.init(&fr) catch return error.Unsupported;
    var name_buf: [MAX_NAME]u8 = undefined;
    while (try it.next()) |e| {
        if (e.filename_len == 0 or e.filename_len > MAX_NAME) return error.BadName;
        try fr.seekTo(e.header_zip_offset);
        const cd = try fr.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
        const raw = e.getFilename(&fr, &name_buf, .{}) catch |err| switch (err) {
            error.ZipBadFilename, error.ZipFilenameHasBackslash => return error.BadName,
            error.UnsupportedCompressionMethod => return error.Unsupported,
            else => return err,
        };
        // ditto's --sequesterRsrc puts extended attributes and resource forks here; the bundle's
        // signature doesn't depend on them.
        if (raw.len == 0) return error.BadName;
        if (std.mem.startsWith(u8, raw, "__MACOSX/")) continue;
        try u.count(e.uncompressed_size);
        const unix = (cd.version_made_by >> 8) == 3;
        const mode: u32 = if (unix) cd.external_file_attributes >> 16 else 0;
        const ifmt = mode & S_IFMT;
        const is_dir = raw[raw.len - 1] == '/' or (unix and ifmt == S_IFDIR);
        const name = try clean_name(raw);
        if (is_dir) {
            if (e.uncompressed_size != 0) return error.Unsupported;
            try u.dir(name);
            continue;
        }
        if (unix and ifmt == S_IFLNK) {
            if (e.uncompressed_size > MAX_LINK) return error.BadLink;
            var tbuf: [MAX_LINK]u8 = undefined;
            var w: std.Io.Writer = .fixed(&tbuf);
            e.extractTo(&fr, &w) catch return error.Truncated;
            try u.link(name, w.buffered());
            continue;
        }
        if (unix and ifmt != 0 and ifmt != S_IFREG) return error.Unsupported;
        const out = try u.open_file(name, mode & 0o111 != 0);
        defer out.close(u.io);
        var wbuf: [16 * 1024]u8 = undefined;
        var fw = out.writer(u.io, &wbuf);
        e.extractTo(&fr, &fw.interface) catch |err| switch (err) {
            error.WriteFailed => return fw.err orelse err,
            error.ZipDecompressTruncated, error.EndOfStream => return error.Truncated,
            else => return err,
        };
        try fw.interface.flush();
    }
}

fn untar(u: *Unpacker, file: std.Io.File) !void {
    var rbuf: [16 * 1024]u8 = undefined;
    var fr = file.reader(u.io, &rbuf);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var gz = std.compress.flate.Decompress.init(&fr.interface, .gzip, &window);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(&gz.reader, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    while (true) {
        const next = it.next() catch |err| return switch (err) {
            error.TarUnsupportedHeader => error.Unsupported,
            error.EndOfStream, error.UnexpectedEndOfStream => error.Truncated,
            else => if (gz.err != null) error.Truncated else err,
        };
        const entry = next orelse break;
        try u.count(entry.size);
        const name = try clean_name(entry.name);
        switch (entry.kind) {
            .directory => {
                if (entry.size != 0) return error.Unsupported;
                try u.dir(name);
            },
            .sym_link => try u.link(name, entry.link_name),
            .file => {
                const out = try u.open_file(name, entry.mode & 0o111 != 0);
                defer out.close(u.io);
                var wbuf: [16 * 1024]u8 = undefined;
                var fw = out.writer(u.io, &wbuf);
                it.streamRemaining(entry, &fw.interface) catch |err| switch (err) {
                    error.WriteFailed => return fw.err orelse err,
                    error.EndOfStream => return error.Truncated,
                    error.ReadFailed => return error.Truncated,
                };
                try fw.interface.flush();
            },
        }
    }
}

const testing = std.testing;
const test_dir = @import("../../store/test_dir.zig");

const ZipEntry = struct { name: []const u8, data: []const u8 = "", mode: u32 = S_IFREG | 0o644 };

// A stored (uncompressed) zip with Unix modes, the way ditto and zip -y write them.
fn make_zip(a: std.mem.Allocator, entries: []const ZipEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var cd: std.ArrayList(u8) = .empty;
    for (entries) |e| {
        const off: u32 = @intCast(out.items.len);
        const crc = std.hash.Crc32.hash(e.data);
        var lh: std.zip.LocalFileHeader = .{
            .signature = std.zip.local_file_header_sig,
            .version_needed_to_extract = 20,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = crc,
            .compressed_size = @intCast(e.data.len),
            .uncompressed_size = @intCast(e.data.len),
            .filename_len = @intCast(e.name.len),
            .extra_len = 0,
        };
        try out.appendSlice(a, std.mem.asBytes(&lh));
        try out.appendSlice(a, e.name);
        try out.appendSlice(a, e.data);
        _ = &lh;
        const ch: std.zip.CentralDirectoryFileHeader = .{
            .signature = std.zip.central_file_header_sig,
            .version_made_by = (3 << 8) | 20,
            .version_needed_to_extract = 20,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = crc,
            .compressed_size = @intCast(e.data.len),
            .uncompressed_size = @intCast(e.data.len),
            .filename_len = @intCast(e.name.len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = e.mode << 16,
            .local_file_header_offset = off,
        };
        try cd.appendSlice(a, std.mem.asBytes(&ch));
        try cd.appendSlice(a, e.name);
    }
    const cd_off: u32 = @intCast(out.items.len);
    try out.appendSlice(a, cd.items);
    const end: std.zip.EndRecord = .{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(entries.len),
        .record_count_total = @intCast(entries.len),
        .central_directory_size = @intCast(cd.items.len),
        .central_directory_offset = cd_off,
        .comment_len = 0,
    };
    try out.appendSlice(a, std.mem.asBytes(&end));
    return out.toOwnedSlice(a);
}

const TarEntry = struct { name: []const u8, data: []const u8 = "", mode: u32 = 0o644, link: ?[]const u8 = null, dir: bool = false };

pub fn make_tar_gz(a: std.mem.Allocator, entries: []const TarEntry) ![]u8 {
    var tar_out: std.Io.Writer.Allocating = .init(a);
    var tw: std.tar.Writer = .{ .underlying_writer = &tar_out.writer };
    for (entries) |e| {
        if (e.dir) {
            try tw.writeDir(e.name, .{ .mode = 0o755 });
        } else if (e.link) |l| {
            try tw.writeLink(e.name, l, .{});
        } else try tw.writeFileBytes(e.name, e.data, .{ .mode = e.mode });
    }
    try tw.finishPedantically();
    var gz_out: std.Io.Writer.Allocating = .init(a);
    var buf: [std.compress.flate.max_window_len]u8 = undefined;
    var raw = try std.compress.flate.Compress.Raw.init(&gz_out.writer, &buf, .gzip);
    try raw.writer.writeAll(tar_out.written());
    try raw.finish();
    return gz_out.written();
}

const Fixture = struct {
    root: []const u8,
    archive: []const u8,
    dest: std.Io.Dir,
    buf: [128]u8 = undefined,
    pbuf: [256]u8 = undefined,

    fn init(f: *Fixture, comptime tag: []const u8, bytes: []const u8) !void {
        const io = testing.io;
        f.root = test_dir.path(io, tag, &f.buf);
        try std.Io.Dir.cwd().createDirPath(io, f.root);
        f.archive = try std.fmt.bufPrint(&f.pbuf, "{s}/archive", .{f.root});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f.archive, .data = bytes });
        var root = try std.Io.Dir.cwd().openDir(io, f.root, .{});
        defer root.close(io);
        try root.createDirPath(io, "out");
        f.dest = try root.openDir(io, "out", .{});
    }

    fn deinit(f: *Fixture) void {
        f.dest.close(testing.io);
        std.Io.Dir.cwd().deleteTree(testing.io, f.root) catch {};
    }

    fn run(f: *Fixture, format: Format, limits: Limits) !void {
        return unpack(testing.io, testing.allocator, f.archive, f.dest, format, limits);
    }
};

const roomy: Limits = .{ .max_bytes = 1 << 20, .max_entries = 64 };

fn expect_unpack_error(tag: []const u8, format: Format, bytes: []const u8, limits: Limits, want: anyerror) !void {
    var f: Fixture = .{ .root = undefined, .archive = undefined, .dest = undefined };
    try f.init("unpack", bytes);
    defer f.deinit();
    if (f.run(format, limits)) |_| {
        std.debug.print("{s}: unpacked, wanted {s}\n", .{ tag, @errorName(want) });
        return error.TestUnexpectedResult;
    } else |err| if (err != want) {
        // An account on Windows may lack the privilege to make a link: the unpack ends there,
        // refused all the same.
        const no_link = builtin.os.tag == .windows and want == error.LinkInPath and err == error.PermissionDenied;
        if (!no_link) {
            std.debug.print("{s}: {s}, wanted {s}\n", .{ tag, @errorName(err), @errorName(want) });
            return error.TestUnexpectedResult;
        }
    }
    // Nothing escaped beside the folder.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fmt.bufPrint(&f.pbuf, "{s}/evil", .{f.root}), .{}));
}

test "names: relative, no dot parts, no drive or backslash" {
    try testing.expectEqualStrings("Dover.app/Contents/Info.plist", try clean_name("Dover.app/Contents/Info.plist"));
    try testing.expectEqualStrings("dover", try clean_name("./dover"));
    try testing.expectEqualStrings("dir", try clean_name("dir/"));
    for ([_][]const u8{ "", "/", "/etc/passwd", "../x", "a/../../x", "a/./b", "a//b", "C:\\x", "c:x", "a\\..\\x", "a\x00b", "." }) |bad| {
        try testing.expectError(error.BadName, clean_name(bad));
    }
    try check_target("Versions/Current/Foo");
    for ([_][]const u8{ "", "/etc", "../x", "a/../b", "..", "x\\y" }) |bad| try testing.expectError(error.BadLink, check_target(bad));
}

test "zip: a bundle unpacks with its exec bit, and __MACOSX is skipped" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no mode bits or links on Windows
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try make_zip(a, &.{
        .{ .name = "Dover.app/", .mode = S_IFDIR | 0o755 },
        .{ .name = "Dover.app/Contents/MacOS/dover", .data = "binary", .mode = S_IFREG | 0o755 },
        .{ .name = "Dover.app/Contents/Info.plist", .data = "<plist/>" },
        .{ .name = "Dover.app/Contents/Current", .data = "MacOS", .mode = S_IFLNK | 0o755 },
        .{ .name = "__MACOSX/Dover.app/._Info.plist", .data = "xattr" },
    });
    var f: Fixture = .{ .root = undefined, .archive = undefined, .dest = undefined };
    try f.init("zip-ok", bytes);
    defer f.deinit();
    try f.run(.zip, roomy);
    const io = testing.io;
    const st = try f.dest.statFile(io, "Dover.app/Contents/MacOS/dover", .{});
    try testing.expect(st.permissions.toMode() & 0o100 != 0);
    const plist = try f.dest.statFile(io, "Dover.app/Contents/Info.plist", .{});
    try testing.expect(plist.permissions.toMode() & 0o111 == 0);
    var lbuf: [64]u8 = undefined;
    try testing.expectEqualStrings("MacOS", lbuf[0..try f.dest.readLink(io, "Dover.app/Contents/Current", &lbuf)]);
    try testing.expectError(error.FileNotFound, f.dest.statFile(io, "__MACOSX", .{}));
}

test "zip: slip by name or by link is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const ZipEntry, anyerror }{
        .{ "zip-dotdot", &.{.{ .name = "../evil", .data = "x" }}, error.BadName },
        .{ "zip-abs", &.{.{ .name = "/tmp/evil", .data = "x" }}, error.BadName },
        .{ "zip-backslash", &.{.{ .name = "..\\evil", .data = "x" }}, error.BadName },
        .{ "zip-empty-name", &.{.{ .name = "", .data = "x" }}, error.BadName },
        .{ "zip-empty-dir-name", &.{.{ .name = "", .mode = S_IFDIR | 0o755 }}, error.BadName },
        .{ "zip-link-out", &.{.{ .name = "l", .data = "../evil", .mode = S_IFLNK | 0o777 }}, error.BadLink },
        .{ "zip-link-abs", &.{.{ .name = "l", .data = "/tmp", .mode = S_IFLNK | 0o777 }}, error.BadLink },
        .{ "zip-through-link", &.{
            .{ .name = "a", .data = ".", .mode = S_IFLNK | 0o777 },
            .{ .name = "a/l", .data = "x", .mode = S_IFLNK | 0o777 },
        }, error.LinkInPath },
        .{ "zip-fifo", &.{.{ .name = "p", .mode = 0o010000 | 0o644 }}, error.Unsupported },
    };
    for (cases) |c| {
        const bytes = try make_zip(a, c[1]);
        expect_unpack_error(c[0], .zip, bytes, roomy, c[2]) catch |err| {
            std.debug.print("case {s}\n", .{c[0]});
            return err;
        };
    }
}

test "zip: the size and entry caps stop an archive before it's written past them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big: [2048]u8 = @splat('z');
    const bytes = try make_zip(a, &.{ .{ .name = "a", .data = &big }, .{ .name = "b", .data = &big } });
    try expect_unpack_error("zip-cap", .zip, bytes, .{ .max_bytes = 3000, .max_entries = 64 }, error.TooLarge);
    try expect_unpack_error("zip-count", .zip, bytes, .{ .max_bytes = 1 << 20, .max_entries = 1 }, error.TooManyEntries);
    const dup = try make_zip(a, &.{ .{ .name = "a", .data = "1" }, .{ .name = "a", .data = "2" } });
    try expect_unpack_error("zip-dup", .zip, dup, roomy, error.PathAlreadyExists);
}

test "tar.gz: a release folder unpacks with its exec bit and links" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no mode bits or links on Windows
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try make_tar_gz(a, &.{
        .{ .name = "dover-2.1.0-linux-x86_64", .dir = true },
        .{ .name = "dover-2.1.0-linux-x86_64/dover", .data = "\x7fELF", .mode = 0o755 },
        .{ .name = "dover-2.1.0-linux-x86_64/app.usedover.dover.desktop", .data = "[Desktop Entry]\n" },
        .{ .name = "dover-2.1.0-linux-x86_64/current", .link = "dover" },
    });
    var f: Fixture = .{ .root = undefined, .archive = undefined, .dest = undefined };
    try f.init("tar-ok", bytes);
    defer f.deinit();
    try f.run(.tar_gz, roomy);
    const st = try f.dest.statFile(testing.io, "dover-2.1.0-linux-x86_64/dover", .{});
    try testing.expect(st.permissions.toMode() & 0o100 != 0);
    try testing.expectEqual(@as(u64, 4), st.size);
}

test "tar.gz: slip, links out and through links, oversize and truncation are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const TarEntry, anyerror }{
        .{ "tar-dotdot", &.{.{ .name = "../evil", .data = "x" }}, error.BadName },
        .{ "tar-abs", &.{.{ .name = "/tmp/evil", .data = "x" }}, error.BadName },
        .{ "tar-link-out", &.{.{ .name = "l", .link = "../../evil" }}, error.BadLink },
        .{ "tar-link-abs", &.{.{ .name = "l", .link = "/etc" }}, error.BadLink },
        .{ "tar-through-link", &.{ .{ .name = "a", .link = "." }, .{ .name = "a/b", .link = "x" } }, error.LinkInPath },
    };
    for (cases) |c| {
        const bytes = try make_tar_gz(a, c[1]);
        expect_unpack_error(c[0], .tar_gz, bytes, roomy, c[2]) catch |err| {
            std.debug.print("case {s}\n", .{c[0]});
            return err;
        };
    }
    const big: [4096]u8 = @splat('t');
    const bytes = try make_tar_gz(a, &.{ .{ .name = "a", .data = &big }, .{ .name = "b", .data = &big } });
    try expect_unpack_error("tar-cap", .tar_gz, bytes, .{ .max_bytes = 5000, .max_entries = 64 }, error.TooLarge);
    try expect_unpack_error("tar-count", .tar_gz, bytes, .{ .max_bytes = 1 << 20, .max_entries = 1 }, error.TooManyEntries);
    try expect_unpack_error("tar-cut", .tar_gz, bytes[0 .. bytes.len / 2], roomy, error.Truncated);
}
