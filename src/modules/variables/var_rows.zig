const std = @import("std");
const zigui = @import("zigui");
const ids = @import("../../store/ids.zig");
const model = @import("../../model/root.zig");
const VarStore = @import("../../store/VarStore.zig");

// The rows a variables grid edits. A sync, an import or another view can change the store under
// them, so a row goes back to the store only when the person edited it since it was read (its
// text no longer hashes to `base`), never because it differs from what the store now holds.

pub const Row = struct {
    id: [ids.SAFE_MAX]u8 = undefined,
    id_len: usize = 0,
    key: zigui.TextField = .{},
    value: zigui.TextField = .{},
    enabled: bool = true,
    secret: bool = false,
    revealed: bool = false, // password-field reveal state (caller-owned eye toggle, independent of focus)
    val_overflow: bool = false, // stored value exceeded the field; don't write it back truncated
    key_overflow: bool = false, // the same for the key
    stored_len: usize = 0, // the longer of the stored key and value, for the too-long label
    base: u64 = 0, // hash() as read from the store

    pub fn var_id(self: *const Row) []const u8 {
        return self.id[0..self.id_len];
    }
    pub fn dirty(self: *const Row) bool {
        return self.hash() != self.base;
    }
    fn hash(self: *const Row) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(self.key.slice());
        h.update(&.{ 0, @intFromBool(self.enabled), @intFromBool(self.secret) });
        h.update(self.value.slice());
        return h.final();
    }
};

// Which variables a grid shows. A null variant takes every variant.
pub const Scope = struct { scope_type: model.Scope, scope_id: []const u8, variant_id: ?[]const u8 = null };

fn shows(scope: Scope, v: model.Variable) bool {
    if (v.scope_type != scope.scope_type or !std.mem.eql(u8, v.scope_id, scope.scope_id)) return false;
    const want = scope.variant_id orelse return true;
    return std.mem.eql(u8, v.variant_id, want);
}

// Fill `rows` from the store; how many.
pub fn load(rows: []Row, vars: []const model.Variable, scope: Scope) usize {
    var i: usize = 0;
    for (vars) |v| {
        if (!shows(scope, v)) continue;
        if (i == rows.len) break;
        read(&rows[i], v);
        i += 1;
    }
    std.debug.assert(i <= rows.len);
    return i;
}

pub fn read(r: *Row, v: model.Variable) void {
    const n = @min(v.id.len, r.id.len);
    @memcpy(r.id[0..n], v.id[0..n]);
    r.id_len = n;
    r.key_overflow = v.key.len > r.key.buf.len;
    r.stored_len = @max(v.key.len, v.value.len);
    r.key.set(v.key[0..@min(v.key.len, r.key.buf.len)]);
    r.val_overflow = v.value.len > r.value.buf.len;
    r.value.set(v.value[0..@min(v.value.len, r.value.buf.len)]);
    r.enabled = v.enabled;
    r.secret = v.secret;
    r.revealed = false;
    r.base = r.hash();
}

var before: [64]Row = undefined;

pub const Refreshed = struct {
    n: usize,
    // A row the person had edited whose variable is gone from the store; its edit is dropped.
    // Points into a buffer the next refresh reuses.
    lost: ?*const Row = null,
    lost_n: usize = 0, // how many such rows; `lost` is one of them
};

// Read the rows again after the store changed under them. A row the person was editing keeps
// their text, and the focused cell (ids key_base + 2 * row, +1 for the value) follows its row.
pub fn refresh(rows: []Row, count: usize, vars: []const model.Variable, scope: Scope, focused: *u32, key_base: u32) Refreshed {
    std.debug.assert(rows.len <= before.len and count <= rows.len);
    @memcpy(before[0..count], rows[0..count]);
    const in_rows = focused.* >= key_base and focused.* < key_base + count * 2;
    const was: ?*const Row = if (in_rows) &before[(focused.* - key_base) / 2] else null;
    const col = if (in_rows) (focused.* - key_base) % 2 else 0;
    const n = load(rows, vars, scope);
    if (in_rows) focused.* = 0;
    for (rows[0..n], 0..) |*r, i| for (before[0..count]) |*b| {
        if (!std.mem.eql(u8, b.var_id(), r.var_id())) continue;
        r.revealed = b.revealed;
        if (b.dirty()) {
            const base = r.base;
            const overflow = r.val_overflow;
            const key_overflow = r.key_overflow;
            const stored_len = r.stored_len;
            r.* = b.*;
            r.base = base;
            r.val_overflow = overflow;
            r.key_overflow = key_overflow;
            r.stored_len = stored_len;
        }
        if (was == b) focused.* = key_base + @as(u32, @intCast(i)) * 2 + @as(u32, @intCast(col));
        break;
    };
    var lost: ?*const Row = null;
    var lost_n: usize = 0;
    for (before[0..count]) |*b| {
        if (!b.dirty()) continue;
        const kept = for (rows[0..n]) |*r| {
            if (std.mem.eql(u8, r.var_id(), b.var_id())) break true;
        } else false;
        if (kept) continue;
        lost = b;
        lost_n += 1;
    }
    return .{ .n = n, .lost = lost, .lost_n = lost_n };
}

// What the person was told about an edit a sync took away, as a toast's text.
pub fn lost_text(buf: []u8, got: Refreshed) []const u8 {
    const r = got.lost.?;
    std.debug.assert(got.lost_n > 0);
    if (got.lost_n > 1) return std.fmt.bufPrint(buf, "{d} edits weren't kept: a sync removed their variables.", .{got.lost_n}) catch "Some edits weren't kept: a sync removed their variables.";
    const key = if (r.key.len > 0) r.key.slice() else "A variable";
    return std.fmt.bufPrint(buf, "{s} was removed by a sync; your edit wasn't kept.", .{key}) catch "A variable was removed by a sync; your edit wasn't kept.";
}

// What a grid shows in place of a key or value longer than its field holds: the field would cut
// it, so it is shown, never edited, and a commit keeps the stored text.
pub fn too_long_text(buf: []u8, len: usize) []const u8 {
    const kb = @as(f64, @floatFromInt(len)) / 1024.0;
    return std.fmt.bufPrint(buf, "Too long to edit here ({d:.1} KB)", .{kb}) catch "Too long to edit here";
}

pub fn seed(text: []const u8) u64 {
    return std.hash.Wyhash.hash(0, text);
}

// A field still as it opened whose variable a sync has since changed: what it shows is stale.
pub fn synced_under(text: []const u8, seeded: u64, now: []const u8) bool {
    return seed(text) == seeded and seed(now) != seeded;
}

pub const Written = enum { written, unchanged, gone };

// One field edited on its own (the phone's editor): written only when its text moved from what
// it was seeded with, keeping the variable's other fields, its secret flag included, as they are
// now in the store.
pub fn write_field(vs: *VarStore, id: []const u8, is_key: bool, text: []const u8, seeded: u64) Written {
    const v = for (vs.variables.items) |v| {
        if (std.mem.eql(u8, v.id, id)) break v;
    } else return if (seed(text) == seeded) .unchanged else .gone;
    if (seed(text) == seeded) return .unchanged;
    const key = if (is_key) text else v.key;
    const value = if (is_key) v.value else text;
    vs.update_var(v.id, key, value, v.enabled, v.secret) catch return .unchanged;
    return .written;
}

// Write the person's edits back; each written row then counts as read.
pub fn commit(vs: *VarStore, rows: []Row) void {
    for (rows) |*r| persist(vs, r);
}

pub fn persist(vs: *VarStore, r: *Row) void {
    if (r.id_len == 0 or !r.dirty()) return;
    const cur = for (vs.variables.items) |v| {
        if (std.mem.eql(u8, v.id, r.var_id())) break v;
    } else return; // gone from the store meanwhile
    const val = if (r.val_overflow) cur.value else r.value.slice();
    const key = if (r.key_overflow) cur.key else r.key.slice();
    vs.update_var(r.var_id(), key, val, r.enabled, r.secret) catch return;
    r.base = r.hash();
}

const testing = std.testing;

test "rows read again keep only what the person edited, and the focus follows its row" {
    const scope: Scope = .{ .scope_type = .environment, .scope_id = "e" };
    const vars = [_]model.Variable{
        .{ .id = "a", .scope_type = .environment, .scope_id = "e", .key = "A", .value = "1" },
        .{ .id = "b", .scope_type = .environment, .scope_id = "e", .key = "B", .value = "2" },
    };
    var rows: [4]Row = undefined;
    var n = load(&rows, &vars, scope);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expect(!rows[0].dirty() and !rows[1].dirty());
    rows[1].value.set("mine"); // the person is typing in B's value
    var focused: u32 = 100 + 1 * 2 + 1;

    // A teammate changed A and added a row above B.
    const synced = [_]model.Variable{
        .{ .id = "a", .scope_type = .environment, .scope_id = "e", .key = "A", .value = "theirs" },
        .{ .id = "c", .scope_type = .environment, .scope_id = "e", .key = "C", .value = "3" },
        vars[1],
    };
    const got = refresh(&rows, n, &synced, scope, &focused, 100);
    try testing.expect(got.lost == null);
    n = got.n;
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualStrings("theirs", rows[0].value.slice());
    try testing.expect(!rows[0].dirty());
    try testing.expectEqualStrings("mine", rows[2].value.slice());
    try testing.expect(rows[2].dirty());
    try testing.expectEqual(@as(u32, 100 + 2 * 2 + 1), focused);
}

test "a commit writes only what the person edited, never a row the store changed under it" {
    const keychain = @import("../../platform/keychain.zig");
    const Sys = @import("../../platform/sys.zig").Sys;
    const test_dir = @import("../../store/test_dir.zig");
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-var-rows", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, dir, "ws_r", .{ .fake = &fake });
    defer vs.deinit();
    const a = try testing.allocator.dupe(u8, try vs.add_var(.workspace, "", "", "A", "1", false));
    defer testing.allocator.free(a);
    const b = try testing.allocator.dupe(u8, try vs.add_var(.workspace, "", "", "B", "2", false));
    defer testing.allocator.free(b);
    var rows: [4]Row = undefined;
    const n = load(&rows, vs.variables.items, .{ .scope_type = .workspace, .scope_id = "" });
    try vs.update_var(a, "A", "synced", true, false); // a teammate's change lands
    rows[1].value.set("typed");
    const rev = vs.rev;
    commit(&vs, rows[0..n]);
    try testing.expectEqual(rev + 1, vs.rev); // one write, B's
    for (vs.variables.items) |v| {
        if (std.mem.eql(u8, v.key, "A")) try testing.expectEqualStrings("synced", v.value);
        if (std.mem.eql(u8, v.key, "B")) try testing.expectEqualStrings("typed", v.value);
    }
    try testing.expect(!rows[1].dirty());
}

test "an edited row a sync removed is reported, and an untouched one is not" {
    const scope: Scope = .{ .scope_type = .workspace, .scope_id = "" };
    const vars = [_]model.Variable{
        .{ .id = "a", .scope_type = .workspace, .scope_id = "", .key = "HOST", .value = "1" },
        .{ .id = "b", .scope_type = .workspace, .scope_id = "", .key = "PORT", .value = "2" },
    };
    var rows: [4]Row = undefined;
    const n = load(&rows, &vars, scope);
    var focused: u32 = 0;
    const untouched = refresh(&rows, n, vars[1..], scope, &focused, 100);
    try testing.expect(untouched.lost == null);
    const m = load(&rows, &vars, scope);
    rows[0].value.set("mine");
    const got = refresh(&rows, m, vars[1..], scope, &focused, 100);
    try testing.expectEqual(@as(usize, 1), got.n);
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("HOST was removed by a sync; your edit wasn't kept.", lost_text(&buf, got));
}

test "several edits a sync removed are counted in one toast" {
    const scope: Scope = .{ .scope_type = .workspace, .scope_id = "" };
    const vars = [_]model.Variable{
        .{ .id = "a", .scope_type = .workspace, .scope_id = "", .key = "HOST", .value = "1" },
        .{ .id = "b", .scope_type = .workspace, .scope_id = "", .key = "PORT", .value = "2" },
        .{ .id = "c", .scope_type = .workspace, .scope_id = "", .key = "USER", .value = "3" },
    };
    var rows: [4]Row = undefined;
    const n = load(&rows, &vars, scope);
    for (rows[0..n]) |*r| r.value.set("mine");
    var focused: u32 = 0;
    const got = refresh(&rows, n, &.{}, scope, &focused, 100);
    try testing.expectEqual(@as(usize, 3), got.lost_n);
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("3 edits weren't kept: a sync removed their variables.", lost_text(&buf, got));
}

test "a field is stale only while untouched and its variable moved" {
    const seeded = seed("old");
    try testing.expect(!synced_under("old", seeded, "old"));
    try testing.expect(synced_under("old", seeded, "theirs"));
    try testing.expect(!synced_under("mine", seeded, "theirs")); // the person's edit wins on write
}

test "a field edited alone writes only a change, with the store's current secret flag" {
    const keychain = @import("../../platform/keychain.zig");
    const Sys = @import("../../platform/sys.zig").Sys;
    const test_dir = @import("../../store/test_dir.zig");
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-var-field", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, dir, "ws_f", .{ .fake = &fake });
    defer vs.deinit();
    const id = try testing.allocator.dupe(u8, try vs.add_var(.workspace, "", "", "TOKEN", "old", false));
    defer testing.allocator.free(id);
    const seeded = seed("old");
    // A sync lands while the field is open: a new value, now secret.
    try vs.update_var(id, "TOKEN", "theirs", true, true);
    const rev = vs.rev;
    try testing.expectEqual(Written.unchanged, write_field(&vs, id, false, "old", seeded));
    try testing.expectEqual(rev, vs.rev);
    try testing.expectEqualStrings("theirs", vs.variables.items[0].value);
    try testing.expectEqual(Written.written, write_field(&vs, id, false, "mine", seeded));
    try testing.expectEqualStrings("mine", vs.variables.items[0].value);
    try testing.expect(vs.variables.items[0].secret);
    try testing.expectEqual(Written.gone, write_field(&vs, "nope", false, "typed", seeded));
}

test "a key and a value longer than a field survive a commit of their row whole" {
    const keychain = @import("../../platform/keychain.zig");
    const Sys = @import("../../platform/sys.zig").Sys;
    const test_dir = @import("../../store/test_dir.zig");
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-var-rows-long", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, dir, "ws_l", .{ .fake = &fake });
    defer vs.deinit();
    const long_key = try testing.allocator.alloc(u8, 5 * 1024);
    defer testing.allocator.free(long_key);
    @memset(long_key, 'K');
    const long_value = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(long_value);
    @memset(long_value, 'v');
    _ = try vs.add_var(.workspace, "", "", long_key, "short", false);
    _ = try vs.add_var(.workspace, "", "", "JWT", long_value, true);
    var rows: [4]Row = undefined;
    const n = load(&rows, vs.variables.items, .{ .scope_type = .workspace, .scope_id = "" });
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expect(rows[0].key_overflow and !rows[0].val_overflow);
    try testing.expect(rows[1].val_overflow and !rows[1].key_overflow);
    try testing.expectEqual(@as(usize, 64 * 1024), rows[1].stored_len);
    // Toggles on both rows make them dirty; the commit must keep the long text as stored.
    rows[0].enabled = false;
    rows[1].secret = false;
    commit(&vs, rows[0..n]);
    for (vs.variables.items) |v| {
        if (std.mem.eql(u8, v.value, "short")) {
            try testing.expectEqualSlices(u8, long_key, v.key);
            try testing.expect(!v.enabled);
        } else {
            try testing.expectEqualStrings("JWT", v.key);
            try testing.expectEqualSlices(u8, long_value, v.value);
            try testing.expect(!v.secret);
        }
    }
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Too long to edit here (64.0 KB)", too_long_text(&buf, 64 * 1024));
}
