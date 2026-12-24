const std = @import("std");

// Ids and slugs that name a file or a directory. Windows keeps device names (CON, NUL, COM1,
// ...) in every directory, with any extension and in any case, and drops a trailing dot or
// space, so such a name can't be written there; one from another device would make a
// workspace sync differently on Windows. Every platform writes such a stem as "~<stem>~".
// No id or slug holds '~', so the escape never touches an ordinary name and reads back
// unambiguously.

pub const MARK = '~';

// Whether Windows can't hold `name` as a plain file or directory name.
pub fn reserved(name: []const u8) bool {
    return reserved_name(name, "");
}

// Whether Windows can't hold the file name `stem` ++ `ext` (ext is "" or starts with '.').
pub fn reserved_name(stem: []const u8, ext: []const u8) bool {
    std.debug.assert(ext.len == 0 or ext[0] == '.');
    const name_end = if (ext.len > 0) ext else stem;
    if (name_end.len == 0) return false;
    const last = name_end[name_end.len - 1];
    if (last == '.' or last == ' ') return true;
    const dot = std.mem.indexOfScalar(u8, stem, '.') orelse stem.len;
    // "CON .txt" names the device as well: the stem's trailing spaces are dropped.
    return device(std.mem.trimEnd(u8, stem[0..dot], " "));
}

fn device(stem: []const u8) bool {
    const plain = [_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" };
    for (plain) |p| {
        if (std.ascii.eqlIgnoreCase(stem, p)) return true;
    }
    if (stem.len < 4) return false;
    const com = std.ascii.eqlIgnoreCase(stem[0..3], "COM");
    if (!com and !std.ascii.eqlIgnoreCase(stem[0..3], "LPT")) return false;
    const digit = stem[3..];
    if (digit.len == 1) return std.ascii.isDigit(digit[0]);
    // Superscript one, two and three (U+00B9, U+00B2, U+00B3) count as digits there too.
    const superscripts = [_][]const u8{ "\xC2\xB9", "\xC2\xB2", "\xC2\xB3" };
    for (superscripts) |s| {
        if (std.mem.eql(u8, digit, s)) return true;
    }
    return false;
}

pub fn file_name_len(stem: []const u8, ext: []const u8) usize {
    const marks: usize = if (reserved_name(stem, ext)) 2 else 0;
    return stem.len + marks + ext.len;
}

// The name `stem` ++ `ext` is written under, into `buf`: the stem as "~<stem>~" when Windows
// can't hold the plain name, else unchanged.
pub fn file_name(buf: []u8, stem: []const u8, ext: []const u8) error{NameTooLong}![]const u8 {
    std.debug.assert(stem.len > 0);
    // Escaping the stem can't save a name whose extension ends in a dot or a space.
    std.debug.assert(ext.len == 0 or (ext[ext.len - 1] != '.' and ext[ext.len - 1] != ' '));
    const n = file_name_len(stem, ext);
    if (n > std.fs.max_name_bytes or n > buf.len) return error.NameTooLong;
    const marked = n != stem.len + ext.len;
    var at: usize = 0;
    if (marked) {
        buf[at] = MARK;
        at += 1;
    }
    @memcpy(buf[at..][0..stem.len], stem);
    at += stem.len;
    if (marked) {
        buf[at] = MARK;
        at += 1;
    }
    @memcpy(buf[at..][0..ext.len], ext);
    std.debug.assert(at + ext.len == n);
    const out = buf[0..n];
    std.debug.assert(!reserved(out));
    return out;
}

// As file_name, allocated in `a`.
pub const AllocError = error{ NameTooLong, OutOfMemory };

pub fn file_name_alloc(a: std.mem.Allocator, stem: []const u8, ext: []const u8) AllocError![]u8 {
    const out = try a.alloc(u8, file_name_len(stem, ext));
    errdefer a.free(out);
    const written = try file_name(out, stem, ext);
    std.debug.assert(written.ptr == out.ptr);
    std.debug.assert(written.len == out.len);
    return out;
}

// The id or slug a file or directory name without an extension stands for.
pub fn unescape(name: []const u8) []const u8 {
    if (name.len < 3) return name;
    if (name[0] != MARK or name[name.len - 1] != MARK) return name;
    const inner = name[1 .. name.len - 1];
    if (!reserved(inner)) return name;
    std.debug.assert(inner.len + 2 == name.len);
    return inner;
}

const testing = std.testing;

test "device names, in any case, with any extension, are reserved" {
    const names = [_][]const u8{
        "CON",         "con",           "Nul",    "aux",     "prn",
        "nul.txt",     "NUL.tar.gz",    "com1",   "COM9",    "lpt0",
        "LPT5.log",    "con .txt",      "conin$", "CONOUT$", "COM\xC2\xB9",
        "lpt\xC2\xB3", "com\xC2\xB2.x",
    };
    for (names) |n| try testing.expect(reserved(n));
    try testing.expect(reserved_name("nul", ".vars.enc"));
    try testing.expect(reserved_name("x", "."));
}

test "a trailing dot or space is reserved; ordinary names are not" {
    try testing.expect(reserved("req_a."));
    try testing.expect(reserved("x "));
    const ordinary = [_][]const u8{
        "console", "com10",  "lpt",   "com",   "nul_x", "auxiliary",   "req_0123456789abcdefABCDEF",
        "ws_a.b",  "my-api", "con-2", "x.con", "comA",  "com\xC2\xB4",
    };
    for (ordinary) |n| try testing.expect(!reserved(n));
    try testing.expect(!reserved_name("x.", ".base")); // "x..base" is an ordinary name
    try testing.expect(!reserved_name("ws_a", ".vars.enc"));
}

test "an ordinary name is written as is, a reserved one is marked and reads back" {
    var buf: [std.fs.max_name_bytes]u8 = undefined;
    try testing.expectEqualStrings("req_abc", try file_name(&buf, "req_abc", ""));
    try testing.expectEqualStrings("ws_a.vars.enc", try file_name(&buf, "ws_a", ".vars.enc"));
    try testing.expectEqualStrings("x..base", try file_name(&buf, "x.", ".base"));
    try testing.expectEqualStrings("~nul~", try file_name(&buf, "nul", ""));
    try testing.expectEqualStrings("~nul~.vars.enc", try file_name(&buf, "nul", ".vars.enc"));
    try testing.expectEqualStrings("~CON.toml~", try file_name(&buf, "CON.toml", ""));
    try testing.expectEqualStrings("~x.~", try file_name(&buf, "x.", ""));
    const names = [_][]const u8{ "nul", "Com3.base", "x.", "aux ", "lpt\xC2\xB9", "plain", "ws_1" };
    for (names) |n| try testing.expectEqualStrings(n, unescape(try file_name(&buf, n, "")));
    try testing.expectEqualStrings("plain", unescape("plain"));
    try testing.expectEqualStrings("~a~", unescape("~a~")); // not an escaped name
    try testing.expectEqualStrings("~", unescape("~"));
}

test "file_name_alloc copies, and a name too long to escape is refused" {
    const a = testing.allocator;
    const e = try file_name_alloc(a, "com1", ".zon");
    defer a.free(e);
    try testing.expectEqualStrings("~com1~.zon", e);
    const p = try file_name_alloc(a, "plain", "");
    defer a.free(p);
    try testing.expectEqualStrings("plain", p);
    var small: [4]u8 = undefined;
    try testing.expectError(error.NameTooLong, file_name(&small, "nul", ""));
    var long: [std.fs.max_name_bytes]u8 = undefined;
    @memset(&long, 'a');
    long[0..4].* = "nul.".*;
    var out: [std.fs.max_name_bytes + 2]u8 = undefined;
    try testing.expectError(error.NameTooLong, file_name(&out, &long, ""));
}

test "the addon's copy of this escape agrees with it" {
    const addon = @import("addon");
    if (!@hasDecl(addon, "fs_name")) return error.SkipZigTest;
    const other = addon.fs_name;
    const stems = [_][]const u8{
        "CON",    "nul.txt",    "Com3.base", "lpt\xC2\xB9", "conin$", "x.",    "aux ", "plain",
        "ws_1",   "console",    "com10",     "com\xC2\xB4", "~a~",    "~nul~", "~",    "x.con",
        "req_a.", "NUL.tar.gz", "CONOUT$",
    };
    const exts = [_][]const u8{ "", ".base", ".vars.enc", ".zon" };
    var buf_a: [std.fs.max_name_bytes + 2]u8 = undefined;
    var buf_b: [std.fs.max_name_bytes + 2]u8 = undefined;
    for (stems) |stem| {
        try testing.expectEqual(reserved(stem), other.reserved(stem));
        try testing.expectEqualStrings(unescape(stem), other.unescape(stem));
        for (exts) |ext| {
            try testing.expectEqual(reserved_name(stem, ext), other.reserved_name(stem, ext));
            try testing.expectEqual(file_name_len(stem, ext), other.file_name_len(stem, ext));
            const mine = try file_name(&buf_a, stem, ext);
            const theirs = try other.file_name(&buf_b, stem, ext);
            try testing.expectEqualStrings(mine, theirs);
        }
    }
}
