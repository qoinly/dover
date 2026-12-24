const std = @import("std");
const ast = @import("ast.zig");
const reader = @import("reader.zig");
const Writer = @import("writer.zig").Writer;

// A 3-way merge of a Dover TOML file by key rather than by line, so edits to different fields
// of one request merge even when git would see adjacent-line conflicts. Only a same-field clash
// is reported. Array entities (`[[headers]]`) merge by their `id`; config sub-tables (`[body]`,
// `[auth]`) have no `id` and merge field by field.

pub const Conflict = struct {
    scope: []const u8, // "" for the root, "body", or "headers[ch1]" for an entity
    key: []const u8,
    ours: ?ast.Value,
    theirs: ?ast.Value,
};

pub const Result = union(enum) {
    merged: []const u8, // every difference reconciled; canonical TOML text
    conflicts: []const Conflict, // genuine same-field clashes, one per line
};

pub const Choice = enum { mine, theirs };

// A human's decision for one clashing field: keep ours (`mine`) or theirs. Matched
// by the same (scope, key) the Conflict reported, so a second merge pass settles it.
pub const Resolution = struct {
    scope: []const u8,
    key: []const u8,
    choice: Choice,
};

pub const Report = struct { merged: ?[]const u8, conflicts_text: []const u8 };

// merge() with two conveniences for a UI that resolves clashes over a text channel: it parses
// `scope\tkey\tmine|theirs` resolution lines, and on an unresolved clash returns the field conflicts as
// `scope\tkey\tmine\ttheirs` text (one per line) instead of a typed slice. Allocations live in `arena`.
pub fn merge_report(arena: std.mem.Allocator, base: []const u8, ours: []const u8, theirs: []const u8, resolutions_text: []const u8) Report {
    const resolutions = parse_resolutions(arena, resolutions_text);
    const res = merge(arena, base, ours, theirs, resolutions) catch return .{ .merged = null, .conflicts_text = "" };
    switch (res) {
        .merged => |m| return .{ .merged = m, .conflicts_text = "" },
        .conflicts => |cs| {
            var buf: std.ArrayList(u8) = .empty;
            for (cs) |c| {
                const line = std.fmt.allocPrint(arena, "{s}\t{s}\t{s}\t{s}\n", .{ c.scope, c.key, val_str(arena, c.ours), val_str(arena, c.theirs) }) catch continue;
                buf.appendSlice(arena, line) catch {};
            }
            return .{ .merged = null, .conflicts_text = buf.items };
        },
    }
}

// A clashing value as display text.
fn val_str(a: std.mem.Allocator, v: ?ast.Value) []const u8 {
    const val = v orelse return "(absent)";
    return switch (val) {
        .string => |s| s,
        .int => |n| std.fmt.allocPrint(a, "{d}", .{n}) catch "?",
        .boolean => |b| if (b) "true" else "false",
    };
}

// Parses `scope\tkey\tmine|theirs` lines, strings duped into `a`; a malformed line is skipped.
pub fn parse_resolutions(a: std.mem.Allocator, text: []const u8) []const Resolution {
    var out: std.ArrayList(Resolution) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var f = std.mem.splitScalar(u8, line, '\t');
        const scope = f.next() orelse continue;
        const key = f.next() orelse continue;
        const choice_s = f.next() orelse continue;
        const choice: Choice = if (std.mem.eql(u8, choice_s, "theirs")) .theirs else .mine;
        out.append(a, .{ .scope = a.dupe(u8, scope) catch continue, .key = a.dupe(u8, key) catch continue, .choice = choice }) catch continue;
    }
    return out.toOwnedSlice(a) catch &.{};
}

pub fn merge(
    arena: std.mem.Allocator,
    base_text: []const u8,
    ours_text: []const u8,
    theirs_text: []const u8,
    resolutions: []const Resolution,
) !Result {
    const base = try reader.parse(arena, base_text);
    const ours = try reader.parse(arena, ours_text);
    const theirs = try reader.parse(arena, theirs_text);

    var out: std.ArrayList(u8) = .empty;
    var w: Writer = .{ .buf = &out, .gpa = arena };
    var conflicts: std.ArrayList(Conflict) = .empty;

    try merge_table(arena, &w, "", base.root, ours.root, theirs.root, resolutions, &conflicts, .root);

    // Section groups in a stable order: paths as they first appear in ours, then
    // paths only theirs introduced.
    var paths: std.ArrayList([]const u8) = .empty;
    try collect_paths(arena, &paths, ours.sections);
    try collect_paths(arena, &paths, theirs.sections);
    for (paths.items) |path| {
        if (is_array_path(ours.sections, path) or is_array_path(theirs.sections, path) or is_array_path(base.sections, path)) {
            try merge_array(arena, &w, path, base.sections, ours.sections, theirs.sections, resolutions, &conflicts);
        } else {
            try merge_table(arena, &w, path, first_table(base.sections, path), first_table(ours.sections, path), first_table(theirs.sections, path), resolutions, &conflicts, .{ .single = path });
        }
    }

    if (conflicts.items.len > 0) return .{ .conflicts = try conflicts.toOwnedSlice(arena) };
    return .{ .merged = try out.toOwnedSlice(arena) };
}

fn find_resolution(resolutions: []const Resolution, scope: []const u8, key: []const u8) ?Choice {
    for (resolutions) |r| {
        if (std.mem.eql(u8, r.scope, scope) and std.mem.eql(u8, r.key, key)) return r.choice;
    }
    return null;
}

// A root key that belongs to one device and is never shared: never merged, never a clash.
// Older records may still carry the variables document's active environment.
fn device_local(key: []const u8) bool {
    return std.mem.eql(u8, key, "active_environment");
}

const Header = union(enum) {
    root, // no header; root scalars
    single: []const u8, // `[path]`, emitted only if it has surviving pairs
};

// Merge one table's pairs 3-way and emit the survivors under `header`. A key changed
// on only one side takes that side; changed to the same value on both is agreement;
// changed to different values on both is a conflict (tagged with `scope`).
fn merge_table(
    arena: std.mem.Allocator,
    w: *Writer,
    scope: []const u8,
    base: ast.Table,
    ours: ast.Table,
    theirs: ast.Table,
    resolutions: []const Resolution,
    conflicts: *std.ArrayList(Conflict),
    header: Header,
) !void {
    var keys: std.ArrayList([]const u8) = .empty;
    try collect_keys(arena, &keys, ours.pairs);
    try collect_keys(arena, &keys, theirs.pairs);
    try collect_keys(arena, &keys, base.pairs);

    var survivors: std.ArrayList(ast.Pair) = .empty;
    for (keys.items) |key| {
        if (header == .root and device_local(key)) continue;
        const b = base.get(key);
        const o = ours.get(key);
        const t = theirs.get(key);
        if (opt_eq(o, t)) {
            if (o) |v| try survivors.append(arena, .{ .key = key, .value = v });
        } else if (opt_eq(o, b)) {
            if (t) |v| try survivors.append(arena, .{ .key = key, .value = v });
        } else if (opt_eq(t, b)) {
            if (o) |v| try survivors.append(arena, .{ .key = key, .value = v });
        } else if (find_resolution(resolutions, scope, key)) |choice| {
            const picked = if (choice == .mine) o else t;
            if (picked) |v| try survivors.append(arena, .{ .key = key, .value = v });
        } else {
            try conflicts.append(arena, .{ .scope = scope, .key = key, .ours = o, .theirs = t });
        }
    }

    if (survivors.items.len == 0) return;
    switch (header) {
        .root => {},
        .single => |name| try w.table(name),
    }
    for (survivors.items) |p| try emit_pair(w, p);
}

// Merge an array of `[[path]]` entities by their `id`. Each id is reconciled like a
// scalar (added on one side survives; deleted on one and untouched on the other is
// dropped), and an entity present on both sides has its fields merged.
fn merge_array(
    arena: std.mem.Allocator,
    w: *Writer,
    path: []const u8,
    base: []const ast.Section,
    ours: []const ast.Section,
    theirs: []const ast.Section,
    resolutions: []const Resolution,
    conflicts: *std.ArrayList(Conflict),
) !void {
    var ids: std.ArrayList([]const u8) = .empty;
    try collect_ids(arena, &ids, ours, path);
    try collect_ids(arena, &ids, theirs, path);
    try collect_ids(arena, &ids, base, path);

    for (ids.items) |id| {
        const b = find_entity(base, path, id);
        const o = find_entity(ours, path, id);
        const t = find_entity(theirs, path, id);
        if (o != null and t != null) {
            var scope_buf: std.ArrayList(u8) = .empty;
            try scope_buf.appendSlice(arena, path);
            try scope_buf.append(arena, '[');
            try scope_buf.appendSlice(arena, id);
            try scope_buf.append(arena, ']');
            try merge_table(arena, w, try scope_buf.toOwnedSlice(arena), b orelse .{}, o.?, t.?, resolutions, conflicts, .{ .single = path });
            continue;
        }
        // Present on one side only: added here, or removed there.
        const kept: ?ast.Table = blk: {
            if (o) |ot| {
                if (b == null) break :blk ot; // ours added it
                if (table_eq(b.?, ot)) break :blk null; // theirs deleted, ours untouched
                try conflicts.append(arena, .{ .scope = path, .key = id, .ours = ast.Value{ .string = "edited" }, .theirs = ast.Value{ .string = "deleted" } });
                break :blk null;
            }
            if (t) |tt| {
                if (b == null) break :blk tt; // theirs added it
                if (table_eq(b.?, tt)) break :blk null; // ours deleted, theirs untouched
                try conflicts.append(arena, .{ .scope = path, .key = id, .ours = ast.Value{ .string = "deleted" }, .theirs = ast.Value{ .string = "edited" } });
                break :blk null;
            }
            break :blk null;
        };
        if (kept) |tbl| {
            try w.array(path);
            for (tbl.pairs) |p| try emit_pair(w, p);
        }
    }
}

fn emit_pair(w: *Writer, p: ast.Pair) !void {
    switch (p.value) {
        .string => |s| try w.string(p.key, s),
        .int => |n| try w.int(p.key, n),
        .boolean => |b| try w.boolean(p.key, b),
    }
}

fn val_eq(a: ast.Value, b: ast.Value) bool {
    return switch (a) {
        .string => |s| b == .string and std.mem.eql(u8, s, b.string),
        .int => |n| b == .int and n == b.int,
        .boolean => |x| b == .boolean and x == b.boolean,
    };
}

fn opt_eq(a: ?ast.Value, b: ?ast.Value) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return val_eq(a.?, b.?);
}

fn table_eq(a: ast.Table, b: ast.Table) bool {
    if (a.pairs.len != b.pairs.len) return false;
    for (a.pairs) |p| {
        const other = b.get(p.key) orelse return false;
        if (!val_eq(p.value, other)) return false;
    }
    return true;
}

fn collect_keys(arena: std.mem.Allocator, out: *std.ArrayList([]const u8), pairs: []const ast.Pair) !void {
    for (pairs) |p| {
        if (!contains(out.items, p.key)) try out.append(arena, p.key);
    }
}

fn collect_paths(arena: std.mem.Allocator, out: *std.ArrayList([]const u8), sections: []const ast.Section) !void {
    for (sections) |s| {
        if (!contains(out.items, s.path)) try out.append(arena, s.path);
    }
}

fn collect_ids(arena: std.mem.Allocator, out: *std.ArrayList([]const u8), sections: []const ast.Section, path: []const u8) !void {
    for (sections) |s| {
        if (!std.mem.eql(u8, s.path, path)) continue;
        const id = s.table.get_string("id") orelse continue;
        if (!contains(out.items, id)) try out.append(arena, id);
    }
}

fn contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |h| {
        if (std.mem.eql(u8, h, needle)) return true;
    }
    return false;
}

// A path is an array of tables when any of its sections carries an `id`; Dover's
// entity rows have one, its config sub-tables do not.
fn is_array_path(sections: []const ast.Section, path: []const u8) bool {
    for (sections) |s| {
        if (std.mem.eql(u8, s.path, path) and s.table.get("id") != null) return true;
    }
    return false;
}

fn first_table(sections: []const ast.Section, path: []const u8) ast.Table {
    for (sections) |s| {
        if (std.mem.eql(u8, s.path, path)) return s.table;
    }
    return .{};
}

fn find_entity(sections: []const ast.Section, path: []const u8, id: []const u8) ?ast.Table {
    for (sections) |s| {
        if (!std.mem.eql(u8, s.path, path)) continue;
        const sid = s.table.get_string("id") orelse continue;
        if (std.mem.eql(u8, sid, id)) return s.table;
    }
    return null;
}

const testing = std.testing;

fn expect_merged(base: []const u8, ours: []const u8, theirs: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try merge(arena.allocator(), base, ours, theirs, &.{});
    switch (res) {
        .merged => |text| try testing.expectEqualStrings(want, text),
        .conflicts => return error.UnexpectedConflict,
    }
}

fn expect_conflict(base: []const u8, ours: []const u8, theirs: []const u8, scope: []const u8, key: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try merge(arena.allocator(), base, ours, theirs, &.{});
    switch (res) {
        .merged => return error.ExpectedConflict,
        .conflicts => |cs| {
            for (cs) |c| {
                if (std.mem.eql(u8, c.scope, scope) and std.mem.eql(u8, c.key, key)) return;
            }
            return error.WrongConflict;
        },
    }
}

test "a device's own active environment in an older record is no clash and is not merged" {
    const base = "active_environment = \"env_a\"\n\n[[variables]]\nid = \"v1\"\nkey = \"k\"\nvalue = \"1\"\n";
    const ours = "[[variables]]\nid = \"v1\"\nkey = \"k\"\nvalue = \"2\"\n";
    const theirs = "active_environment = \"env_b\"\n\n[[variables]]\nid = \"v1\"\nkey = \"k\"\nvalue = \"1\"\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Both sides from older builds, each with its own pick: still nothing to ask.
    const older = "active_environment = \"env_c\"\n\n" ++ ours;
    for ([_][]const u8{ ours, older }) |mine| {
        const text = switch (try merge(arena.allocator(), base, mine, theirs, &.{})) {
            .merged => |m| m,
            .conflicts => return error.UnexpectedConflict,
        };
        try testing.expect(std.mem.indexOf(u8, text, "active_environment") == null);
        try testing.expect(std.mem.indexOf(u8, text, "value = \"2\"") != null);
    }
}

test "disjoint field edits merge without a human" {
    // ours changes name, theirs changes method; both survive.
    try expect_merged(
        "id = \"r1\"\nname = \"old\"\nmethod = \"GET\"\n",
        "id = \"r1\"\nname = \"new\"\nmethod = \"GET\"\n",
        "id = \"r1\"\nname = \"old\"\nmethod = \"POST\"\n",
        "id = \"r1\"\nname = \"new\"\nmethod = \"POST\"\n",
    );
}

test "same field changed to different values conflicts" {
    try expect_conflict(
        "id = \"r1\"\nurl = \"base\"\n",
        "id = \"r1\"\nurl = \"from-a\"\n",
        "id = \"r1\"\nurl = \"from-b\"\n",
        "",
        "url",
    );
}

test "same field changed to the same value agrees" {
    try expect_merged(
        "id = \"r1\"\nurl = \"base\"\n",
        "id = \"r1\"\nurl = \"same\"\n",
        "id = \"r1\"\nurl = \"same\"\n",
        "id = \"r1\"\nurl = \"same\"\n",
    );
}

test "a key added on one side only survives" {
    try expect_merged(
        "id = \"r1\"\n",
        "id = \"r1\"\nname = \"x\"\n",
        "id = \"r1\"\n",
        "id = \"r1\"\nname = \"x\"\n",
    );
}

test "a key deleted on one side and untouched on the other is dropped" {
    try expect_merged(
        "id = \"r1\"\nname = \"x\"\n",
        "id = \"r1\"\n",
        "id = \"r1\"\nname = \"x\"\n",
        "id = \"r1\"\n",
    );
}

test "distinct entities added to an array both survive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try merge(
        arena.allocator(),
        "id = \"r1\"\n",
        "id = \"r1\"\n\n[[headers]]\nid = \"h1\"\nkey = \"A\"\nvalue = \"1\"\n",
        "id = \"r1\"\n\n[[headers]]\nid = \"h2\"\nkey = \"B\"\nvalue = \"2\"\n",
        &.{},
    );
    switch (res) {
        .merged => |text| {
            try testing.expect(std.mem.indexOf(u8, text, "\"h1\"") != null);
            try testing.expect(std.mem.indexOf(u8, text, "\"h2\"") != null);
        },
        .conflicts => return error.UnexpectedConflict,
    }
}

test "same entity's same field changed both ways conflicts under the entity scope" {
    try expect_conflict(
        "id = \"r1\"\n\n[[headers]]\nid = \"h1\"\nkey = \"A\"\nvalue = \"1\"\n",
        "id = \"r1\"\n\n[[headers]]\nid = \"h1\"\nkey = \"A\"\nvalue = \"ours\"\n",
        "id = \"r1\"\n\n[[headers]]\nid = \"h1\"\nkey = \"A\"\nvalue = \"theirs\"\n",
        "headers[h1]",
        "value",
    );
}

test "config sub-table fields merge by key, not by identity" {
    try expect_merged(
        "id = \"r1\"\n\n[body]\nkind = \"json\"\nraw_text = \"old\"\n",
        "id = \"r1\"\n\n[body]\nkind = \"json\"\nraw_text = \"new\"\n",
        "id = \"r1\"\n\n[body]\nkind = \"text\"\nraw_text = \"old\"\n",
        "id = \"r1\"\n\n[body]\nkind = \"text\"\nraw_text = \"new\"\n",
    );
}

test "no common ancestor: agreeing adds merge, clashing adds conflict" {
    try expect_merged(
        "",
        "id = \"r1\"\nname = \"x\"\n",
        "id = \"r1\"\nname = \"x\"\n",
        "id = \"r1\"\nname = \"x\"\n",
    );
    try expect_conflict(
        "",
        "id = \"r1\"\nname = \"a\"\n",
        "id = \"r1\"\nname = \"b\"\n",
        "",
        "name",
    );
}

fn resolved_value(base: []const u8, ours: []const u8, theirs: []const u8, res: []const Resolution, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try merge(arena.allocator(), base, ours, theirs, res);
    switch (result) {
        .merged => |text| try testing.expect(std.mem.indexOf(u8, text, want) != null),
        .conflicts => return error.UnexpectedConflict,
    }
}

test "a resolution settles a root-field clash by keeping the chosen side" {
    const base = "id = \"r1\"\nname = \"base\"\n";
    const ours = "id = \"r1\"\nname = \"mine\"\n";
    const theirs = "id = \"r1\"\nname = \"theirs\"\n";
    try resolved_value(base, ours, theirs, &.{.{ .scope = "", .key = "name", .choice = .mine }}, "\"mine\"");
    try resolved_value(base, ours, theirs, &.{.{ .scope = "", .key = "name", .choice = .theirs }}, "\"theirs\"");
}

test "a resolution settles a clash scoped to an array entity" {
    const base = "id = \"r1\"\n\n[[headers]]\nid = \"h1\"\nkey = \"A\"\nvalue = \"base\"\n";
    const ours = "id = \"r1\"\n\n[[headers]]\nid = \"h1\"\nkey = \"A\"\nvalue = \"mine\"\n";
    const theirs = "id = \"r1\"\n\n[[headers]]\nid = \"h1\"\nkey = \"A\"\nvalue = \"theirs\"\n";
    try resolved_value(base, ours, theirs, &.{.{ .scope = "headers[h1]", .key = "value", .choice = .theirs }}, "\"theirs\"");
}

test "a resolution for one field leaves another clash unsettled" {
    const base = "id = \"r1\"\nname = \"base\"\nurl = \"base\"\n";
    const ours = "id = \"r1\"\nname = \"mine\"\nurl = \"mine\"\n";
    const theirs = "id = \"r1\"\nname = \"theirs\"\nurl = \"theirs\"\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try merge(arena.allocator(), base, ours, theirs, &.{.{ .scope = "", .key = "name", .choice = .mine }});
    switch (result) {
        .merged => return error.ExpectedConflict,
        .conflicts => |cs| {
            for (cs) |c| try testing.expect(!std.mem.eql(u8, c.key, "name")); // name was settled
            var saw_url = false;
            for (cs) |c| {
                if (std.mem.eql(u8, c.key, "url")) saw_url = true;
            }
            try testing.expect(saw_url);
        },
    }
}

test "merge_report surfaces the clash as text, then a pick resolves it" {
    const base = "id = \"r1\"\nname = \"base\"\nmethod = \"GET\"\n";
    const ours = "id = \"r1\"\nname = \"mine\"\nmethod = \"POST\"\n"; // name clashes; method only ours changed
    const theirs = "id = \"r1\"\nname = \"theirs\"\nmethod = \"GET\"\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // No resolutions: no merge, and the report names only the clashing field.
    const r1 = merge_report(a, base, ours, theirs, "");
    try testing.expect(r1.merged == null);
    try testing.expect(std.mem.indexOf(u8, r1.conflicts_text, "\tname\tmine\ttheirs") != null);
    try testing.expect(std.mem.indexOf(u8, r1.conflicts_text, "method") == null); // auto-merged, not a clash

    // keep-mine settles the clash to ours and keeps the non-clashing method edit
    const r2 = merge_report(a, base, ours, theirs, "\tname\tmine\n");
    try testing.expect(r2.merged != null);
    try testing.expect(std.mem.indexOf(u8, r2.merged.?, "name = \"mine\"") != null);
    try testing.expect(std.mem.indexOf(u8, r2.merged.?, "method = \"POST\"") != null);

    // keep-theirs settles it to theirs
    const r3 = merge_report(a, base, ours, theirs, "\tname\ttheirs\n");
    try testing.expect(r3.merged != null);
    try testing.expect(std.mem.indexOf(u8, r3.merged.?, "name = \"theirs\"") != null);
}
