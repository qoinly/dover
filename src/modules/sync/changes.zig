const std = @import("std");
pub const Method = @import("../../model/method.zig").Method;

// Uncommitted changes as a person reads them: which request (or collection, folder, file) and
// how it changed. Parsed from `git status --porcelain -z`; git.zig fills in names from the files.

pub const MAX = 2000;
pub const PATH_MAX = 400;
const NAME_MAX = 120;
const ID_MAX = 64;
const CRUMBS_MAX = 200;
// Every change's text (path, old path, name, id, crumbs) shares this pool, so a list of short
// paths costs what they hold, not MAX times the longest. Past it a change still counts in total.
const POOL = 512 << 10;

pub const Status = enum { modified, added, deleted, renamed };
pub const Kind = enum { request, folder, collection, environment, workspace, file };

// Where a piece of a change's text sits in its list's pool.
const Span = struct { at: u32 = 0, len: u16 = 0 };

pub const Change = struct {
    status: Status = .modified,
    kind: Kind = .file,
    method: ?Method = null,
    path_s: Span = .{},
    // A staged rename's old path, which a commit of the rename must take too; empty otherwise.
    orig_s: Span = .{},
    name_s: Span = .{},
    // The entity's id, from its file; empty when it has none.
    id_s: Span = .{},
    // Where it lives, "Collection / Folder"; empty for a top-level file.
    crumbs_s: Span = .{},
};

// Where a list keeps its changes and their text. Declared once per list as a global with no
// initial value, so its half megabyte costs memory only, never bytes in the binary.
pub const Store = struct {
    items: [MAX]Change,
    pool: [POOL]u8,
};

// The changes, read through the list: their text lives in its store's pool.
pub const List = struct {
    store: *Store,
    len: u16 = 0,
    total: u32 = 0,
    used: u32 = 0,

    pub fn slice(self: *const List) []const Change {
        return self.store.items[0..self.len];
    }
    // Take `src`'s changes into this list's own store.
    pub fn copy_from(self: *List, src: *const List) void {
        std.debug.assert(src.used <= POOL);
        if (self.store == src.store) return;
        @memcpy(self.store.items[0..src.len], src.store.items[0..src.len]);
        @memcpy(self.store.pool[0..src.used], src.store.pool[0..src.used]);
        self.len = src.len;
        self.total = src.total;
        self.used = src.used;
    }
    fn text(self: *const List, s: Span) []const u8 {
        std.debug.assert(s.at + s.len <= self.used);
        return self.store.pool[s.at..][0..s.len];
    }
    pub fn path(self: *const List, c: *const Change) []const u8 {
        return self.text(c.path_s);
    }
    pub fn orig(self: *const List, c: *const Change) []const u8 {
        return self.text(c.orig_s);
    }
    pub fn name(self: *const List, c: *const Change) []const u8 {
        if (c.name_s.len > 0) return self.text(c.name_s);
        return std.fs.path.basename(self.path(c));
    }
    pub fn id(self: *const List, c: *const Change) []const u8 {
        return self.text(c.id_s);
    }
    pub fn crumbs(self: *const List, c: *const Change) []const u8 {
        return self.text(c.crumbs_s);
    }
    fn put(self: *List, v: []const u8) ?Span {
        if (v.len > std.math.maxInt(u16) or v.len > POOL - self.used) return null;
        @memcpy(self.store.pool[self.used..][0..v.len], v);
        defer self.used += @intCast(v.len);
        return .{ .at = self.used, .len = @intCast(v.len) };
    }
    pub fn set_name(self: *List, c: *Change, n: []const u8) void {
        c.name_s = self.put(n[0..@min(n.len, NAME_MAX)]) orelse return;
    }
    pub fn set_id(self: *List, c: *Change, v: []const u8) void {
        if (v.len > ID_MAX) return;
        c.id_s = self.put(v) orelse return;
    }
    // Crumbs grow at the pool's end, so they are added one change at a time, outermost first.
    pub fn add_crumb(self: *List, c: *Change, crumb: []const u8) void {
        const sep = if (c.crumbs_s.len > 0) " / " else "";
        if (c.crumbs_s.len + sep.len + crumb.len > CRUMBS_MAX) return;
        if (c.crumbs_s.len > 0 and c.crumbs_s.at + c.crumbs_s.len != self.used) return;
        if (sep.len + crumb.len > POOL - self.used) return;
        const at = if (c.crumbs_s.len > 0) c.crumbs_s.at else self.used;
        _ = self.put(sep).?;
        _ = self.put(crumb).?;
        c.crumbs_s = .{ .at = at, .len = @intCast(self.used - at) };
    }
};

// Fill `out` from `git status --porcelain -z` output: "XY path\0", and for a rename a second
// "\0origpath" field. Untracked files count as added.
pub fn parse(out: *List, text: []const u8) void {
    out.len = 0;
    out.total = 0;
    out.used = 0;
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |entry| {
        if (entry.len < 4 or entry[2] != ' ') continue;
        const x = entry[0];
        const y = entry[1];
        const p = entry[3..];
        const old = if (x == 'R' or x == 'C') (it.next() orelse "") else "";
        out.total += 1;
        if (out.len == MAX or p.len > PATH_MAX or old.len > PATH_MAX) continue;
        if (p.len + old.len > POOL - out.used) continue;
        var c: Change = .{};
        // A copy keeps its source; only a rename's old path goes with it.
        if (x == 'R') c.orig_s = out.put(old).?;
        c.status = if (x == 'R') .renamed else if (x == 'D' or y == 'D') .deleted else if (x == 'A' or x == '?') .added else .modified;
        c.kind = kind_of(p);
        c.path_s = out.put(p).?;
        out.store.items[out.len] = c;
        out.len += 1;
    }
}

// A plain workspace-relative path: no leading dash or slash, no "..", no backslash or control
// character, nothing git would read as an option, a pathspec magic or a path outside.
pub fn plain_path(p: []const u8) bool {
    if (p.len == 0 or p.len > PATH_MAX) return false;
    if (p[0] == '-' or p[0] == '/' or p[0] == ':') return false;
    for (p) |c| if (c < 0x20 or c == 0x7f or c == '\\') return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return false;
    }
    if (p.len >= 2 and p[1] == ':') return false; // a Windows drive
    return true;
}

pub fn kind_of(path: []const u8) Kind {
    if (!std.mem.endsWith(u8, path, ".toml")) return .file;
    const base = std.fs.path.basename(path);
    if (std.mem.eql(u8, base, "workspace.toml")) return .workspace;
    if (std.mem.eql(u8, base, "collection.toml")) return .collection;
    if (std.mem.eql(u8, base, "folder.toml")) return .folder;
    if (std.mem.indexOf(u8, path, "/requests/") != null) return .request;
    if (std.mem.indexOf(u8, path, "environments/") != null) return .environment;
    return .file;
}

// The workspace-relative paths of the collection and folder manifests above `path`, outermost
// first, into `out`; their names make the crumbs.
pub fn parents(path: []const u8, out: [][PATH_MAX]u8, lens: []usize) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    var at: usize = 0;
    var prev: []const u8 = "";
    while (it.next()) |seg| {
        const end = at + seg.len;
        defer at = end + 1;
        defer prev = seg;
        if (it.peek() == null) break; // the file itself
        const manifest = if (std.mem.eql(u8, prev, "collections")) "collection.toml" else if (std.mem.eql(u8, prev, "folders")) "folder.toml" else continue;
        if (n == out.len) break;
        const p = std.fmt.bufPrint(&out[n], "{s}/{s}", .{ path[0..end], manifest }) catch continue;
        lens[n] = p.len;
        n += 1;
    }
    return n;
}

const testing = std.testing;

test "parse reads porcelain -z entries" {
    const store = try testing.allocator.create(Store);
    defer testing.allocator.destroy(store);
    var list: List = .{ .store = store };
    parse(&list, " M collections/api/requests/a.toml\x00?? collections/api/requests/b.toml\x00D  notes.md\x00R  collections/api/requests/c.toml\x00collections/api/requests/old.toml\x00A  collections/api/collection.toml\x00");
    try testing.expectEqual(@as(u16, 5), list.len);
    const s = list.slice();
    try testing.expectEqual(Status.modified, s[0].status);
    try testing.expectEqual(Kind.request, s[0].kind);
    try testing.expectEqual(Status.added, s[1].status);
    try testing.expectEqual(Status.deleted, s[2].status);
    try testing.expectEqual(Kind.file, s[2].kind);
    try testing.expectEqual(Status.renamed, s[3].status);
    try testing.expectEqualStrings("collections/api/requests/c.toml", list.path(&s[3]));
    try testing.expectEqualStrings("collections/api/requests/old.toml", list.orig(&s[3]));
    try testing.expectEqualStrings("", list.orig(&s[0]));
    try testing.expectEqual(Kind.collection, s[4].kind);
    try testing.expectEqualStrings("a.toml", list.name(&s[0]));
}

test "parse counts past its room" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..MAX + 5) |i| try text.print(testing.allocator, " M f{d}.toml\x00", .{i});
    const store = try testing.allocator.create(Store);
    defer testing.allocator.destroy(store);
    var list: List = .{ .store = store };
    parse(&list, text.items);
    try testing.expectEqual(@as(u16, MAX), list.len);
    try testing.expectEqual(@as(u32, MAX + 5), list.total);
}

test "parents names the collection and folder manifests above a request" {
    var out: [8][PATH_MAX]u8 = undefined;
    var lens: [8]usize = undefined;
    const n = parents("collections/api/folders/posts/folders/drafts/requests/r.toml", &out, &lens);
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualStrings("collections/api/collection.toml", out[0][0..lens[0]]);
    try testing.expectEqualStrings("collections/api/folders/posts/folder.toml", out[1][0..lens[1]]);
    try testing.expectEqualStrings("collections/api/folders/posts/folders/drafts/folder.toml", out[2][0..lens[2]]);
    try testing.expectEqual(@as(usize, 0), parents("workspace.toml", &out, &lens));
}

test "crumbs join with a slash and stop at their room" {
    const store = try testing.allocator.create(Store);
    defer testing.allocator.destroy(store);
    var list: List = .{ .store = store };
    var c: Change = .{};
    list.add_crumb(&c, "API");
    list.add_crumb(&c, "Posts");
    try testing.expectEqualStrings("API / Posts", list.crumbs(&c));
    const long: [CRUMBS_MAX]u8 = @splat('x');
    list.add_crumb(&c, &long);
    try testing.expectEqualStrings("API / Posts", list.crumbs(&c));
    // Another change's text after them: these crumbs no longer grow, rather than run into it.
    var d: Change = .{};
    list.set_name(&d, "Other");
    list.add_crumb(&c, "Drafts");
    try testing.expectEqualStrings("API / Posts", list.crumbs(&c));
}

test "plain_path keeps commits to workspace files" {
    for ([_][]const u8{ "a.toml", "collections/api/requests/r.toml", ".gitignore", "x y.toml" }) |p| try testing.expect(plain_path(p));
    for ([_][]const u8{ "", "-a", "--all", "/etc/passwd", "../x", "a/../../x", "a//b", "a/./b", ":(glob)*", "C:/x", "a\\b", "a\nb" }) |p| try testing.expect(!plain_path(p));
}

test "long paths that outgrow the pool still count, and the ones listed read back whole" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    const long: [PATH_MAX - 8]u8 = @splat('p');
    for (0..MAX) |i| try text.print(testing.allocator, " M {d:0>4}{s}\x00", .{ i, long });
    const store = try testing.allocator.create(Store);
    defer testing.allocator.destroy(store);
    var l: List = .{ .store = store };
    const list = &l;
    parse(list, text.items);
    try testing.expectEqual(@as(u32, MAX), list.total);
    try testing.expect(list.len > 1000 and list.len < MAX);
    try testing.expect(list.used <= POOL);
    const last = &list.slice()[list.len - 1];
    try testing.expectEqual(@as(usize, 4 + long.len), list.path(last).len);
    try testing.expect(std.mem.endsWith(u8, list.path(last), &long));
}
