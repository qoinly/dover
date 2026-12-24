const std = @import("std");
const fs_name = @import("fs_name.zig");

// On-disk layout names. A workspace directory holds workspace.toml plus a
// collections/ dir; each collection and folder is a directory with its own
// <kind>.toml, a requests/ dir (one <slug>.toml per request), and a folders/ dir
// (nested, same shape). The filesystem is the child list; ordering is carried by
// the seq field inside each file.

pub const workspace_file = "workspace.toml";
pub const collection_file = "collection.toml";
pub const folder_file = "folder.toml";
pub const collections_dir = "collections";
pub const requests_dir = "requests";
pub const folders_dir = "folders";
pub const toml_ext = ".toml";

// The longest slug a name gives. A file name holds 255 bytes on the systems Dover runs on, and
// a slug still takes a "-12" for a twin, the ".toml" and the ".tmp" of a write in progress;
// short of that limit by far, so a deep folder tree stays inside a path too.
pub const SLUG_MAX = 100;

// A filesystem-safe slug from a display name: lowercased, each run of characters
// outside [a-z0-9] collapsed to a single '-', no leading or trailing '-'. A name
// with no alphanumerics falls back to the slug of `fallback` (the entity id), and
// then to "untitled": never to the raw id, which may come from a remote copy and could
// hold "../". A Windows device name ("con", "com1") is escaped, as fs_name does.
// Deterministic, so the same name always yields the same slug.
pub fn slug(alloc: std.mem.Allocator, name: []const u8, fallback: []const u8) ![]const u8 {
    const s = try slug_or_empty(alloc, name);
    const plain = if (s.len > 0) s else blk: {
        const f = try slug_or_empty(alloc, fallback);
        break :blk if (f.len > 0) f else try alloc.dupe(u8, "untitled");
    };
    const out = if (fs_name.reserved(plain)) blk: {
        defer alloc.free(plain);
        break :blk try fs_name.file_name_alloc(alloc, plain, "");
    } else plain;
    std.debug.assert(out.len > 0);
    std.debug.assert(out.len <= SLUG_MAX + 2); // the escape adds a character at each end
    std.debug.assert(std.mem.indexOfAny(u8, out, "/\\.") == null); // one plain path component
    std.debug.assert(!fs_name.reserved(out));
    return out;
}

fn slug_or_empty(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pending_dash = false;
    for (name) |c| {
        const lc = std.ascii.toLower(c);
        if ((lc >= 'a' and lc <= 'z') or (lc >= '0' and lc <= '9')) {
            if (pending_dash and out.items.len > 0) try out.append(alloc, '-');
            pending_dash = false;
            try out.append(alloc, lc);
        } else {
            pending_dash = true;
        }
    }
    std.debug.assert(out.items.len <= 2 * name.len); // a char, or a dash before one
    if (out.items.len > SLUG_MAX) {
        out.shrinkRetainingCapacity(SLUG_MAX);
        while (out.items.len > 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    }
    std.debug.assert(out.items.len == 0 or out.items[out.items.len - 1] != '-'); // no trailing dash
    return out.toOwnedSlice(alloc);
}

test "a name with no letters falls back to the id's slug, never to the raw id" {
    const a = std.testing.allocator;
    const named = try slug(a, "My API!", "ws_x");
    defer a.free(named);
    try std.testing.expectEqualStrings("my-api", named);
    const climbing = try slug(a, "!!!", "../../.config/fish");
    defer a.free(climbing);
    try std.testing.expectEqualStrings("config-fish", climbing); // no '.', no '/'
    const nothing = try slug(a, "!!!", "../..");
    defer a.free(nothing);
    try std.testing.expectEqualStrings("untitled", nothing);
}

test "a name longer than a file name can be gives a slug cut to fit, with no dash at the cut" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try a.alloc(u8, 4096);
    @memset(long, 'n');
    try std.testing.expectEqual(@as(usize, SLUG_MAX), (try slug(a, long, "req_x")).len);
    // "ab " repeated: the cut falls right after a dash, which is dropped.
    for (long, 0..) |*c, i| c.* = if (i % 3 == 2) ' ' else 'b';
    const cut = try slug(a, long, "req_x");
    try std.testing.expect(cut.len <= SLUG_MAX and cut.len >= SLUG_MAX - 1);
    try std.testing.expect(cut[cut.len - 1] != '-');
    // The same long name gives the same slug each time.
    try std.testing.expectEqualStrings(cut, try slug(a, long, "req_y"));
    // A short name is unchanged.
    try std.testing.expectEqualStrings("get-users", try slug(a, "Get Users", "req_x"));
}

test "a name that is a Windows device name gets an escaped slug" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("~con~", try slug(a, "CON", "req_x"));
    try std.testing.expectEqualStrings("~com1~", try slug(a, "COM1!", "req_x"));
    try std.testing.expectEqualStrings("com-1", try slug(a, "com 1", "req_x"));
    try std.testing.expectEqualStrings("~nul~", try slug(a, "...", "NUL"));
    try std.testing.expectEqualStrings("console", try slug(a, "Console", "req_x"));
    try std.testing.expectEqualStrings("con-2", try slug(a, "con 2", "req_x"));
}
