const std = @import("std");
const model = @import("../../model/root.zig");
const url_path = @import("../../core/url_path.zig");
const Editors = @import("Editors.zig");
const KvSet = Editors.KvSet;
const KvRow = Editors.KvRow;

// A request's path variables while it is open: one row per `:name` in the URL's path, in URL
// order, its key fixed and its value and toggle editable. A row whose name leaves the URL waits
// in `stash` (and so does a stored entry the URL never names), so the name coming back finds
// its value again. What reaches the file is what was stored, in its order and all of it, with
// the rows' edits; a fresh empty row is not written, so opening and saving changes nothing.

const MAX = Editors.MAX_KV;

pub const PathVars = struct {
    set: KvSet = .{},
    // Where `sync` builds the next rows: a table is over 250 KB, too much for a stack.
    next: KvSet = .{},
    stash: [MAX]KvRow = undefined,
    stash_len: usize = 0,
    url_hash: u64 = 0, // the URL the rows were derived from
    emitted: []model.KeyValueEntry = &.{}, // apply_to's output, kept while it is used

    pub fn deinit(self: *PathVars, gpa: std.mem.Allocator) void {
        gpa.free(self.emitted);
        self.emitted = &.{};
        std.debug.assert(self.emitted.len == 0);
    }

    // Load a stored request's entries, then derive the rows from its URL. The entries the URL
    // names load first, so one stored past what the stash holds is never met by an empty row.
    pub fn seed(self: *PathVars, entries: []const model.KeyValueEntry, url: []const u8) void {
        var names_buf: [MAX][]const u8 = undefined;
        const names = path_names(url, &names_buf);
        self.stash_len = 0;
        for (entries) |e| {
            if (self.stash_len < MAX and named(names, e.key)) self.add_stash(e);
        }
        for (entries) |e| {
            if (self.stash_len < MAX and !named(names, e.key)) self.add_stash(e);
        }
        Editors.clear_kv(&self.set); // path variables never run past the table: nothing kept
        self.url_hash = std.hash.Wyhash.hash(1, url) +% 1; // differs from any hash below
        self.sync(url);
        std.debug.assert(self.set.count <= MAX);
        std.debug.assert(self.stash_len <= MAX);
    }

    fn add_stash(self: *PathVars, e: model.KeyValueEntry) void {
        std.debug.assert(self.stash_len < MAX);
        fill(&self.stash[self.stash_len], e);
        self.stash_len += 1;
        std.debug.assert(self.stash_len <= MAX);
    }

    // Rows follow the URL: kept by name, restored from the stash, or new; those whose name is
    // gone move to the stash. A no-op while the URL is unchanged.
    pub fn sync(self: *PathVars, url: []const u8) void {
        const h = std.hash.Wyhash.hash(0, url);
        if (h == self.url_hash) return;
        self.url_hash = h;
        var names_buf: [MAX][]const u8 = undefined;
        const names = path_names(url, &names_buf);
        // Rows move by pointer: one is 8 KB, and a table of them is no local.
        Editors.clear_kv(&self.next); // copied whole into `set` below, its kept count with it
        for (names) |name| {
            const dst = &self.next.rows[self.next.count];
            if (!self.take(name, dst)) fresh(name, dst);
            self.next.count += 1;
        }
        for (self.set.rows[0..self.set.count]) |*row| self.put_aside(row);
        // Only the live rows: a whole set copy would write every unused row (made resident) and,
        // in a Debug build, go through a stack temporary the size of the table.
        for (self.next.rows[0..self.next.count], self.set.rows[0..self.next.count]) |*src, *dst| {
            dst.* = src.*;
        }
        self.set.count = self.next.count;
        self.set.hidden = self.next.hidden;
        self.set.rest = self.next.rest;
        self.set.rest_lost = self.next.rest_lost;
        std.debug.assert(self.set.count == names.len);
        std.debug.assert(self.url_hash == h);
    }

    // The row for `name` from the open rows or the stash, removed from where it was.
    // Written into `out`; false when there is none.
    fn take(self: *PathVars, name: []const u8, out: *KvRow) bool {
        for (self.set.rows[0..self.set.count], 0..) |*row, i| {
            if (!matches(row, name)) continue;
            out.* = row.*;
            row.key.set(""); // taken: not put aside again
            std.debug.assert(i < self.set.count);
            return true;
        }
        for (self.stash[0..self.stash_len], 0..) |*row, i| {
            if (!matches(row, name)) continue;
            out.* = row.*;
            std.debug.assert(i < self.stash_len);
            self.stash[i] = self.stash[self.stash_len - 1];
            self.stash_len -= 1;
            return true;
        }
        return false;
    }

    fn put_aside(self: *PathVars, row: *const KvRow) void {
        if (row.key.len == 0) return; // taken into the new rows
        std.debug.assert(self.stash_len <= MAX);
        if (self.stash_len == MAX) {
            std.mem.copyForwards(KvRow, self.stash[0 .. MAX - 1], self.stash[1..MAX]);
            self.stash_len -= 1; // the oldest goes
        }
        self.stash[self.stash_len] = row.*;
        self.stash_len += 1;
        std.debug.assert(self.stash_len <= MAX);
    }

    // The entries to save: every stored one in its order with its row's current value (a
    // stored name the URL no longer has goes through untouched), then any new row in the URL
    // that holds something. Points into the rows, `stored` and `url`; owned by `self` until
    // the next emit. Out of memory, the stored entries go back as they were.
    pub fn emit(
        self: *PathVars,
        gpa: std.mem.Allocator,
        stored: []const model.KeyValueEntry,
        url: []const u8,
    ) []const model.KeyValueEntry {
        const out = gpa.alloc(model.KeyValueEntry, stored.len + MAX) catch return stored;
        var n: usize = 0;
        for (stored) |e| {
            out[n] = if (self.row_of(e.key)) |r| entry(r, e.id, e.key, e.value) else e;
            n += 1;
        }
        var names_buf: [MAX][]const u8 = undefined;
        for (path_names(url, &names_buf)) |name| {
            const r = find(self.set.rows[0..self.set.count], name) orelse continue;
            if (stored_has(stored, name) or !holds_something(r)) continue;
            out[n] = entry(r, r.id[0..r.id_len], name, r.value.slice());
            n += 1;
        }
        std.debug.assert(n >= stored.len and n <= out.len);
        gpa.free(self.emitted);
        self.emitted = out;
        return out[0..n];
    }

    // Whether saving now would change the stored entries.
    pub fn dirty(self: *const PathVars, stored: []const model.KeyValueEntry) bool {
        std.debug.assert(self.set.count <= MAX);
        for (stored) |e| {
            const r = self.row_of(e.key) orelse continue;
            if (r.enabled != e.enabled) return true;
            if (!r.value_overflow and !std.mem.eql(u8, r.value.slice(), e.value)) return true;
        }
        for (self.set.rows[0..self.set.count]) |*r| {
            if (holds_something(r) and !stored_has_row(stored, r)) return true;
        }
        std.debug.assert(self.stash_len <= MAX);
        return false;
    }

    fn row_of(self: *const PathVars, key: []const u8) ?*const KvRow {
        std.debug.assert(self.set.count <= MAX);
        std.debug.assert(self.stash_len <= MAX);
        const open = self.set.rows[0..self.set.count];
        return find(open, key) orelse find(self.stash[0..self.stash_len], key);
    }

    pub fn hash_into(self: *const PathVars, w: *std.hash.Wyhash) void {
        std.debug.assert(self.set.count <= MAX);
        std.debug.assert(self.stash_len <= MAX);
        w.update(&.{@intCast(self.set.count)});
        for (self.set.rows[0..self.set.count]) |*r| {
            w.update(&.{@intFromBool(r.enabled)});
            w.update(r.key.slice());
            w.update(r.value.slice());
        }
    }

    // Filled path variables, for the Params section's count.
    pub fn filled(self: *const PathVars) usize {
        std.debug.assert(self.set.count <= MAX);
        var n: usize = 0;
        for (self.set.rows[0..self.set.count]) |*r| {
            if (r.value.len > 0) n += 1;
        }
        std.debug.assert(n <= self.set.count);
        return n;
    }
};

// The `:name`s in a URL's path, in order, each once. `{{var}}`s are left as written, so a
// variable holding the host does not hide the path.
pub fn path_names(url: []const u8, out: *[MAX][]const u8) []const []const u8 {
    const span = url_path.path_span(url) orelse return out[0..0];
    const path = url[0..span[1]];
    std.debug.assert(span[0] <= path.len);
    var n: usize = 0;
    var i = span[0];
    while (i < path.len and n < MAX) {
        const end = url_path.name_end(path, i);
        if (end == i) {
            i += 1;
            continue;
        }
        const name = path[i + 1 .. end];
        if (!named(out[0..n], name)) {
            out[n] = name;
            n += 1;
        }
        i = end;
    }
    std.debug.assert(n <= MAX);
    return out[0..n];
}

fn named(names: []const []const u8, key: []const u8) bool {
    std.debug.assert(names.len <= MAX);
    for (names) |s| {
        if (std.mem.eql(u8, s, key)) return true;
    }
    return false;
}

// Whether a row is `key`'s: a key longer than a row holds keeps its first part and the flag.
fn matches(r: *const KvRow, key: []const u8) bool {
    const cap = r.key.buf.len;
    std.debug.assert(r.key.len <= cap);
    if (r.key_overflow != (key.len > cap)) return false;
    return std.mem.eql(u8, r.key.slice(), key[0..@min(key.len, cap)]);
}

fn fill(row: *KvRow, e: model.KeyValueEntry) void {
    row.* = .{};
    const kn = @min(e.key.len, row.key.buf.len);
    row.key.set(e.key[0..kn]);
    row.key_overflow = e.key.len > kn;
    const vn = @min(e.value.len, row.value.buf.len);
    row.value.set(e.value[0..vn]);
    row.value_overflow = e.value.len > vn;
    row.key_len = e.key.len;
    row.value_len = e.value.len;
    row.enabled = e.enabled;
    const idn = @min(e.id.len, row.id.len);
    @memcpy(row.id[0..idn], e.id[0..idn]);
    row.id_len = idn;
    std.debug.assert(row.key.len == kn);
    std.debug.assert(row.value.len == vn);
}

// A new row for `name`: id `pv_<name>`, or `pv_<hash of name>` when that does not fit.
fn fresh(name: []const u8, row: *KvRow) void {
    // Field by field: a whole row built here first would be 8 KB of stack for nothing.
    row.key.len = 0;
    row.value.len = 0;
    row.enabled = true;
    row.file = false;
    row.id_len = 0;
    row.value_overflow = false;
    const kn = @min(name.len, row.key.buf.len);
    row.key.set(name[0..kn]);
    row.key_overflow = name.len > kn;
    row.key_len = name.len;
    row.value_len = 0;
    const h = std.hash.Wyhash.hash(0, name);
    const id = std.fmt.bufPrint(&row.id, "pv_{s}", .{name}) catch
        std.fmt.bufPrint(&row.id, "pv_{x:0>16}", .{h}) catch unreachable;
    row.id_len = id.len;
    std.debug.assert(row.enabled and row.value.len == 0);
    std.debug.assert(row.id_len > 3);
}

fn find(rows: []const KvRow, key: []const u8) ?*const KvRow {
    std.debug.assert(rows.len <= MAX);
    for (rows) |*r| {
        if (!matches(r, key)) continue;
        std.debug.assert(r.key.len <= key.len);
        return r;
    }
    return null;
}

fn stored_has(stored: []const model.KeyValueEntry, key: []const u8) bool {
    for (stored) |e| {
        if (!std.mem.eql(u8, e.key, key)) continue;
        std.debug.assert(e.key.len == key.len);
        return true;
    }
    return false;
}

fn stored_has_row(stored: []const model.KeyValueEntry, r: *const KvRow) bool {
    std.debug.assert(r.key.len <= r.key.buf.len);
    for (stored) |e| {
        if (!matches(r, e.key)) continue;
        std.debug.assert(r.key.len <= e.key.len);
        return true;
    }
    return false;
}

fn holds_something(r: *const KvRow) bool {
    std.debug.assert(r.value.len <= r.value.buf.len);
    return r.value.len > 0 or !r.enabled;
}

// A row as an entry under `id` and `key` (the full ones, which a row may not hold), with
// `value` when the row could not hold it.
fn entry(r: *const KvRow, id: []const u8, key: []const u8, value: []const u8) model.KeyValueEntry {
    std.debug.assert(matches(r, key));
    std.debug.assert(r.id_len <= r.id.len);
    return .{
        .id = if (id.len > 0) id else r.id[0..r.id_len],
        .key = key,
        .value = if (r.value_overflow) value else r.value.slice(),
        .enabled = r.enabled,
    };
}

const testing = std.testing;

fn keys_of(pv: *const PathVars, buf: [][]const u8) []const []const u8 {
    for (pv.set.rows[0..pv.set.count], 0..) |*r, i| buf[i] = r.key.slice();
    return buf[0..pv.set.count];
}

test "path names: the path only, in order, once each; a port, the query and {{vars}} aside" {
    var buf: [MAX][]const u8 = undefined;
    const names = path_names("{{BASE}}:8080/v1/:org/items/:id/:org?x=:q#:frag", &buf);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("org", names[0]);
    try testing.expectEqualStrings("id", names[1]);
    try testing.expectEqual(@as(usize, 0), path_names("https://api.test:443", &buf).len);
}

test "rows follow the URL and a name that comes back gets its value again" {
    var pv: PathVars = .{};
    pv.seed(&.{.{ .id = "a", .key = "id", .value = "42" }}, "https://api/v1/items/:id");
    var kb: [MAX][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 1), keys_of(&pv, &kb).len);
    try testing.expectEqualStrings("42", pv.set.rows[0].value.slice());
    pv.set.rows[0].value.set("43");
    pv.sync("https://api/v1/items/:sku"); // id leaves, sku arrives empty
    try testing.expectEqualStrings("sku", keys_of(&pv, &kb)[0]);
    try testing.expectEqual(@as(usize, 0), pv.set.rows[0].value.len);
    pv.set.rows[0].value.set("S-1");
    pv.sync("https://api/v1/:sku/items/:id"); // both, in the URL's order, values kept
    const keys = keys_of(&pv, &kb);
    try testing.expectEqualStrings("sku", keys[0]);
    try testing.expectEqualStrings("id", keys[1]);
    try testing.expectEqualStrings("S-1", pv.set.rows[0].value.slice());
    try testing.expectEqualStrings("43", pv.set.rows[1].value.slice());
}

test "saving keeps the stored order, passes stale names through and skips empty new rows" {
    const stored = [_]model.KeyValueEntry{
        .{ .id = "a", .key = "gone", .value = "old" },
        .{ .id = "b", .key = "id", .value = "42" },
    };
    const url = "https://api/:id/:new";
    var pv: PathVars = .{};
    defer pv.deinit(testing.allocator);
    pv.seed(&stored, url);
    try testing.expect(!pv.dirty(&stored)); // opening changes nothing
    const same = pv.emit(testing.allocator, &stored, url);
    try testing.expectEqual(@as(usize, 2), same.len);
    try testing.expectEqualStrings("gone", same[0].key);
    try testing.expectEqualStrings("old", same[0].value);
    pv.set.rows[1].value.set("n1"); // the new name now holds something
    try testing.expect(pv.dirty(&stored));
    const edited = pv.emit(testing.allocator, &stored, url);
    try testing.expectEqual(@as(usize, 3), edited.len);
    try testing.expectEqualStrings("new", edited[2].key);
    try testing.expectEqualStrings("pv_new", edited[2].id);
}

test "every stored entry is saved, however many, and one past the stash is not blanked" {
    const n = 40;
    var stored: [n]model.KeyValueEntry = undefined;
    var keys: [n][8]u8 = undefined;
    for (&stored, 0..) |*e, i| {
        const key = std.fmt.bufPrint(&keys[i], "k{d}", .{i}) catch unreachable;
        e.* = .{ .id = "i", .key = key, .value = "v" };
    }
    stored[0].id = "an-id-longer-than-the-thirty-two-a-row-keeps";
    const url = "https://api/:k0/:k39";
    var pv: PathVars = .{};
    defer pv.deinit(testing.allocator);
    pv.seed(&stored, url);
    try testing.expect(!pv.dirty(&stored));
    const same = pv.emit(testing.allocator, &stored, url);
    try testing.expectEqual(@as(usize, n), same.len);
    try testing.expectEqualStrings(stored[0].id, same[0].id);
    try testing.expectEqualStrings("v", same[39].value); // named, stored 40th: loaded, kept
    pv.set.rows[0].value.set("edited");
    try testing.expect(pv.dirty(&stored));
    const edited = pv.emit(testing.allocator, &stored, url);
    try testing.expectEqual(@as(usize, n), edited.len);
    try testing.expectEqualStrings("edited", edited[0].value);
    for (edited[1..], stored[1..]) |got, want| {
        try testing.expectEqualStrings(want.key, got.key);
        try testing.expectEqualStrings(want.value, got.value);
    }
}

test "a name longer than a row holds still matches its entry, and a long name gets an id" {
    const cap = @as(KvRow, .{}).key.buf.len;
    const long_buf: [cap + 20]u8 = @splat('n');
    const long: []const u8 = &long_buf;
    const stored = [_]model.KeyValueEntry{.{ .id = "a", .key = long, .value = "x" }};
    var url_buf: [cap + 40]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://api/:{s}", .{long});
    var pv: PathVars = .{};
    defer pv.deinit(testing.allocator);
    pv.seed(&stored, url);
    try testing.expect(!pv.dirty(&stored)); // the cut key still finds its entry
    try testing.expectEqualStrings("x", pv.set.rows[0].value.slice());
    pv.set.rows[0].value.set("y");
    try testing.expect(pv.dirty(&stored));
    try testing.expectEqualStrings("y", pv.emit(testing.allocator, &stored, url)[0].value);
    pv.set.rows[0].value.set("x");
    const out = pv.emit(testing.allocator, &stored, url);
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqualStrings(long, out[0].key);
    const a_name: [40]u8 = @splat('a');
    const b_name: [40]u8 = @splat('b');
    const made = try testing.allocator.alloc(KvRow, 3); // off the stack: a row is 8 KB
    defer testing.allocator.free(made);
    fresh(&a_name, &made[0]);
    fresh(&b_name, &made[1]);
    fresh(&a_name, &made[2]);
    const a = &made[0];
    const b = &made[1];
    const again = &made[2];
    try testing.expect(a.id_len > 3 and b.id_len > 3);
    try testing.expect(!std.mem.eql(u8, a.id[0..a.id_len], b.id[0..b.id_len]));
    try testing.expectEqualStrings(a.id[0..a.id_len], again.id[0..again.id_len]); // stable
}

test "a table built in undefined memory says no rows are kept past it" {
    // The editors' pool is undefined until reset_editor_pool writes it: fill one with the byte
    // the screen showed (0x1111111111111111 rows), set only what that reset sets for the path
    // variables' tables, and the note under them must read nothing.
    const gpa = std.testing.allocator;
    const pv = try gpa.create(PathVars);
    defer gpa.destroy(pv);
    @memset(std.mem.asBytes(pv), 0x11);
    pv.stash_len = 0;
    pv.url_hash = 0;
    pv.emitted = &.{};
    pv.set.count = 0;
    const stored = [_]model.KeyValueEntry{.{ .id = "a", .key = "id", .value = "7" }};
    pv.seed(&stored, "https://h/posts/:id");
    try std.testing.expectEqual(@as(usize, 1), pv.set.count);
    try std.testing.expectEqual(@as(usize, 0), pv.set.hidden);
    try std.testing.expectEqual(@as(usize, 0), pv.set.rest.len);
    pv.sync("https://h/posts/:id/:part"); // a later URL edit copies the next table in whole
    try std.testing.expectEqual(@as(usize, 2), pv.set.count);
    try std.testing.expectEqual(@as(usize, 0), pv.set.hidden);
}
