const std = @import("std");
const model = @import("../model/root.zig");
const ast = @import("toml/ast.zig");
const reader = @import("toml/reader.zig");
const Writer = @import("toml/writer.zig").Writer;

// The plaintext of a workspace's variable store before crypt.zig seals it: one TOML document with
// environments, then variable rows, then variants. The decoder dupes everything into the caller's
// allocator so it outlives the decrypted buffer.

pub const Doc = struct {
    // The store's own: made when the store is, kept across edits and imports, never synced.
    lineage: []const u8 = "",
    active_environment: []const u8 = "",
    environments: []const model.Environment = &.{},
    variables: []const model.Variable = &.{},
    variants: []const model.Variant = &.{},
};

pub fn encode(a: std.mem.Allocator, doc: Doc) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };

    if (doc.lineage.len > 0) try w.string("lineage", doc.lineage);
    if (doc.active_environment.len > 0) try w.string("active_environment", doc.active_environment);

    for (doc.environments) |env| {
        try w.array("environments");
        try w.string("id", env.id);
        try w.string("name", env.name);
        if (env.color.len > 0) try w.string("color", env.color);
    }

    for (doc.variables) |v| {
        try w.array("variables");
        try w.string("id", v.id);
        try w.string("scope_type", @tagName(v.scope_type));
        if (v.scope_id.len > 0) try w.string("scope_id", v.scope_id);
        if (v.variant_id.len > 0) try w.string("variant_id", v.variant_id);
        try w.string("key", v.key);
        try w.string("value", v.value);
        if (!v.enabled) try w.boolean("enabled", false); // default true
        if (v.secret) try w.boolean("secret", true); // default false
        if (v.sort_order > 0) try w.int("sort_order", v.sort_order);
    }

    for (doc.variants) |vt| {
        try w.array("variants");
        try w.string("id", vt.id);
        try w.string("scope_type", @tagName(vt.scope_type));
        try w.string("scope_id", vt.scope_id);
        try w.string("name", vt.name);
        if (vt.sort_order > 0) try w.int("sort_order", vt.sort_order);
        // Environment ids are `env_<base64url>` (no commas), so a comma-joined
        // scalar round trips exactly and keeps each variant to one section.
        if (vt.environment_ids.len > 0) try w.string("env_ids", try join_ids(a, vt.environment_ids));
    }

    return buf.toOwnedSlice(a);
}

pub fn decode(a: std.mem.Allocator, text: []const u8) !Doc {
    const doc = try reader.parse(a, text);
    var environments: std.ArrayList(model.Environment) = .empty;
    var variables: std.ArrayList(model.Variable) = .empty;
    var variants: std.ArrayList(model.Variant) = .empty;

    for (doc.sections) |sec| {
        const t = sec.table;
        if (eql(sec.path, "environments")) {
            try environments.append(a, .{
                .id = try dup(a, t.get_string("id") orelse ""),
                .name = try dup(a, t.get_string("name") orelse ""),
                .color = try dup(a, t.get_string("color") orelse ""),
            });
        } else if (eql(sec.path, "variables")) {
            try variables.append(a, .{
                .id = try dup(a, t.get_string("id") orelse ""),
                .scope_type = std.meta.stringToEnum(model.Scope, t.get_string("scope_type") orelse "") orelse .workspace,
                .scope_id = try dup(a, t.get_string("scope_id") orelse ""),
                .variant_id = try dup(a, t.get_string("variant_id") orelse ""),
                .key = try dup(a, t.get_string("key") orelse ""),
                .value = try dup(a, t.get_string("value") orelse ""),
                .enabled = t.get_bool("enabled") orelse true,
                .secret = t.get_bool("secret") orelse false,
                .sort_order = clamp_u32(t.get_int("sort_order") orelse 0),
            });
        } else if (eql(sec.path, "variants")) {
            try variants.append(a, .{
                .id = try dup(a, t.get_string("id") orelse ""),
                .scope_type = std.meta.stringToEnum(model.Scope, t.get_string("scope_type") orelse "") orelse .collection,
                .scope_id = try dup(a, t.get_string("scope_id") orelse ""),
                .name = try dup(a, t.get_string("name") orelse ""),
                .sort_order = clamp_u32(t.get_int("sort_order") orelse 0),
                .environment_ids = try split_ids(a, t.get_string("env_ids") orelse ""),
            });
        }
    }

    return .{
        .lineage = try dup(a, doc.root.get_string("lineage") orelse ""),
        .active_environment = try dup(a, doc.root.get_string("active_environment") orelse ""),
        .environments = try environments.toOwnedSlice(a),
        .variables = try variables.toOwnedSlice(a),
        .variants = try variants.toOwnedSlice(a),
    };
}

fn join_ids(a: std.mem.Allocator, ids: []const []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (ids, 0..) |id, i| {
        if (i > 0) try buf.append(a, ',');
        try buf.appendSlice(a, id);
    }
    return buf.toOwnedSlice(a);
}

fn split_ids(a: std.mem.Allocator, joined: []const u8) ![]const []const u8 {
    if (joined.len == 0) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, joined, ',');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        try out.append(a, try dup(a, part));
    }
    return out.toOwnedSlice(a);
}

fn dup(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    return a.dupe(u8, s);
}
fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
fn clamp_u32(n: i64) u32 {
    return @intCast(std.math.clamp(n, 0, std.math.maxInt(u32)));
}

const testing = std.testing;

test "vars doc round trips through TOML" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc = Doc{
        .active_environment = "env_prod",
        .environments = &.{
            .{ .id = "env_prod", .name = "Production", .color = "#40a02b" },
            .{ .id = "env_local", .name = "Local" }, // no color
        },
        .variables = &.{
            .{ .id = "kv_1", .scope_type = .environment, .scope_id = "env_prod", .key = "base_url", .value = "https://api" },
            .{ .id = "kv_2", .scope_type = .collection, .scope_id = "col_blog", .variant_id = "vnt_prod", .key = "token", .value = "s3cret", .secret = true, .sort_order = 20 },
            .{ .id = "kv_3", .scope_type = .workspace, .key = "debug", .value = "0", .enabled = false },
        },
        .variants = &.{
            .{ .id = "vnt_prod", .scope_type = .collection, .scope_id = "col_blog", .name = "Prod", .sort_order = 10, .environment_ids = &.{ "env_prod", "env_stg" } },
        },
    };

    const text = try encode(a, doc);
    const back = try decode(a, text);

    try testing.expectEqualStrings("env_prod", back.active_environment);
    try testing.expectEqual(@as(usize, 2), back.environments.len);
    try testing.expectEqualDeep(doc.environments[0], back.environments[0]);
    try testing.expectEqualStrings("", back.environments[1].color);
    try testing.expectEqual(@as(usize, 3), back.variables.len);
    try testing.expectEqualDeep(doc.variables[1], back.variables[1]);
    try testing.expect(!back.variables[2].enabled);
    try testing.expectEqual(@as(usize, 1), back.variants.len);
    try testing.expectEqual(@as(usize, 2), back.variants[0].environment_ids.len);
    try testing.expectEqualStrings("env_stg", back.variants[0].environment_ids[1]);
}

test "empty doc encodes to empty and decodes back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try encode(a, .{});
    const back = try decode(a, text);
    try testing.expectEqualStrings("", back.active_environment);
    try testing.expectEqual(@as(usize, 0), back.environments.len);
    try testing.expectEqual(@as(usize, 0), back.variables.len);
    try testing.expectEqual(@as(usize, 0), back.variants.len);
}
