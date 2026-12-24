const std = @import("std");
const Value = std.json.Value;
const insomnia = @import("insomnia.zig");
const openapi = @import("openapi.zig");
const bruno = @import("bruno.zig");

// Which source produced a parsed document, sniffed from its content (a .json or .yaml
// can be any of these). One entry per JSON/YAML parser; the .bru text format is sniffed
// separately in import.zig before parsing. Order matters: the specific markers
// (dover/insomnia/openapi/bruno) are checked before Postman's broader info+item shape.
pub const Format = enum { dover, postman, insomnia, openapi, bruno, unknown };

pub fn detect(root: Value) Format {
    if (root != .object) return .unknown;
    const o = root.object;
    if (o.get("dover") != null) return .dover;
    if (insomnia.is_insomnia(root)) return .insomnia;
    if (openapi.is_openapi(root)) return .openapi;
    if (bruno.is_bruno(root)) return .bruno;
    if (o.get("info")) |info| if (info == .object) {
        const io = info.object;
        if (io.get("_postman_id") != null) return .postman;
        if (io.get("schema")) |s| if (s == .string and std.mem.indexOf(u8, s.string, "postman") != null) return .postman;
        if (io.get("name") != null and o.get("item") != null) return .postman;
    };
    return .unknown;
}

const testing = std.testing;

fn detect_str(a: std.mem.Allocator, src: []const u8) Format {
    const root = std.json.parseFromSliceLeaky(Value, a, src, .{}) catch return .unknown;
    return detect(root);
}

test "detect routes each source to its parser without collisions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(Format.dover, detect_str(a, "{\"dover\":\"1\",\"collections\":[]}"));
    try testing.expectEqual(Format.postman, detect_str(a, "{\"info\":{\"name\":\"X\"},\"item\":[]}"));
    try testing.expectEqual(Format.insomnia, detect_str(a, "{\"_type\":\"export\",\"__export_format\":4,\"resources\":[]}"));
    try testing.expectEqual(Format.openapi, detect_str(a, "{\"openapi\":\"3.0.0\",\"info\":{\"title\":\"X\"},\"paths\":{}}"));
    try testing.expectEqual(Format.bruno, detect_str(a, "{\"name\":\"X\",\"version\":\"1\",\"items\":[]}"));
    try testing.expectEqual(Format.unknown, detect_str(a, "{\"random\":true}"));
}
