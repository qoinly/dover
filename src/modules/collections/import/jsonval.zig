const std = @import("std");

// Typed accessors over std.json.Value, shared by the content-based importers. YAML
// sources parse to the same Value tree (see store/yaml.zig), so one set of accessors
// serves both JSON and YAML formats.

pub const Value = std.json.Value;
pub const Obj = std.json.ObjectMap;

pub fn str(o: Obj, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn boolean(o: Obj, key: []const u8) ?bool {
    const v = o.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn int(o: Obj, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

pub fn obj(o: Obj, key: []const u8) ?Obj {
    const v = o.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

pub fn array(v: ?Value) []const Value {
    const x = v orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}

// A Value as text: strings pass through; scalars keep their source text where we have
// it, so an integer/float/bool used as a value renders sensibly.
pub fn as_str(a: std.mem.Allocator, v: Value) []const u8 {
    return switch (v) {
        .string => |s| s,
        .number_string => |s| s,
        .integer => |n| std.fmt.allocPrint(a, "{d}", .{n}) catch "",
        .float => |f| std.fmt.allocPrint(a, "{d}", .{f}) catch "",
        .bool => |b| if (b) "true" else "false",
        else => "",
    };
}
