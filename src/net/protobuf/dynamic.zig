const std = @import("std");
const schema = @import("schema.zig");
const wire = @import("wire.zig");

// Schema-driven conversion between JSON and protobuf. `encode` turns a JSON object (what the user
// filled in) into the protobuf bytes for a message; `decode` turns a response message back into
// JSON; `template` builds an empty JSON skeleton for a message so the UI can show every field with
// a placeholder value. 64-bit integers are decoded as JSON numbers, not the canonical proto3 JSON
// string form; bytes as raw strings.

const Value = std.json.Value;
const Json = std.json.Value;

pub const Error = error{ OutOfMemory, UnknownType };

pub fn encode(a: std.mem.Allocator, out: *std.ArrayList(u8), sch: *const schema.Schema, msg: *const schema.Message, json: Json) Error!void {
    if (json != .object) return;
    const w: wire.Writer = .{ .out = out, .a = a };
    for (msg.fields) |field| {
        const v = json.object.get(field.name) orelse continue;
        if (v == .null) continue;
        if (field.type == .map) {
            try encode_map(a, w, sch, field, v);
        } else if (field.label == .repeated) {
            if (v == .array) for (v.array.items) |elem| try encode_one(a, w, sch, field, elem);
        } else {
            try encode_one(a, w, sch, field, v);
        }
    }
}

fn encode_one(a: std.mem.Allocator, w: wire.Writer, sch: *const schema.Schema, field: schema.Field, v: Json) Error!void {
    switch (field.type) {
        .scalar => |sc| try encode_scalar(a, w, field.number, sc, v),
        .named => |name| {
            if (sch.find_message(name)) |sub| {
                var tmp: std.ArrayList(u8) = .empty;
                defer tmp.deinit(a);
                try encode(a, &tmp, sch, sub, v);
                try w.bytes_field(field.number, tmp.items);
            } else if (sch.find_enum(name)) |en| {
                try w.varint_field(field.number, @bitCast(enum_number(en, v)));
            } else return error.UnknownType;
        },
        .map => {},
    }
}

fn encode_map(a: std.mem.Allocator, w: wire.Writer, sch: *const schema.Schema, field: schema.Field, v: Json) Error!void {
    if (v != .object) return;
    const m = field.type.map;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        var entry: std.ArrayList(u8) = .empty;
        defer entry.deinit(a);
        const ew: wire.Writer = .{ .out = &entry, .a = a };
        try encode_scalar(a, ew, 1, m.key, .{ .string = kv.key_ptr.* }); // map keys arrive as JSON object keys
        try encode_one(a, ew, sch, .{ .name = "", .number = 2, .type = m.value.* }, kv.value_ptr.*);
        try w.bytes_field(field.number, entry.items);
    }
}

fn encode_scalar(a: std.mem.Allocator, w: wire.Writer, num: u32, sc: schema.Scalar, v: Json) Error!void {
    switch (sc) {
        .double => try w.fixed64_field(num, @bitCast(as_f64(v))),
        .float => try w.fixed32_field(num, @bitCast(@as(f32, @floatCast(as_f64(v))))),
        .int32, .int64, .uint32, .uint64 => try w.varint_field(num, @bitCast(as_i64(v))),
        .sint32, .sint64 => try w.sint_field(num, as_i64(v)),
        .fixed64, .sfixed64 => try w.fixed64_field(num, @bitCast(as_i64(v))),
        .fixed32, .sfixed32 => try w.fixed32_field(num, @truncate(@as(u64, @bitCast(as_i64(v))))),
        .bool => try w.varint_field(num, if (as_bool(v)) 1 else 0),
        .string, .bytes => try w.bytes_field(num, if (v == .string) v.string else ""),
    }
    _ = a;
}

pub fn decode(a: std.mem.Allocator, sch: *const schema.Schema, msg: *const schema.Message, bytes: []const u8) Error!Json {
    var obj: std.json.ObjectMap = .empty;
    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const tag = r.tag() catch break;
        const field = find_field(msg, tag.field) orelse {
            r.skip(tag.wire) catch break;
            continue;
        };
        try decode_field(a, sch, &obj, field, tag.wire, &r);
    }
    return .{ .object = obj };
}

fn decode_field(a: std.mem.Allocator, sch: *const schema.Schema, obj: *std.json.ObjectMap, field: schema.Field, wt: wire.WireType, r: *wire.Reader) Error!void {
    if (field.type == .map) {
        const m = field.type.map;
        const entry_bytes = r.bytes() catch return;
        var er: wire.Reader = .{ .buf = entry_bytes };
        var key: Json = .{ .string = "" };
        var val: Json = .null;
        while (!er.eof()) {
            const t = er.tag() catch break;
            if (t.field == 1) key = decode_scalar(a, m.key, t.wire, &er) catch .null else if (t.field == 2) {
                val = decode_value(a, sch, .{ .name = "", .number = 2, .type = m.value.* }, t.wire, &er) catch .null;
            } else er.skip(t.wire) catch break;
        }
        const map_obj = try get_or_object(a, obj, field.name);
        const kstr = if (key == .string) key.string else try std.fmt.allocPrint(a, "{s}", .{value_str(key)});
        try map_obj.object.put(a, kstr, val);
        return;
    }
    const v = try decode_value(a, sch, field, wt, r);
    if (field.label == .repeated) {
        const arr = try get_or_array(a, obj, field.name);
        try arr.array.append(v);
    } else {
        try obj.put(a, field.name, v);
    }
}

fn decode_value(a: std.mem.Allocator, sch: *const schema.Schema, field: schema.Field, wt: wire.WireType, r: *wire.Reader) Error!Json {
    return switch (field.type) {
        .scalar => |sc| decode_scalar(a, sc, wt, r) catch .null,
        .named => |name| blk: {
            if (sch.find_message(name)) |sub| {
                const b = r.bytes() catch break :blk .null;
                break :blk try decode(a, sch, sub, b);
            } else if (sch.find_enum(name)) |en| {
                const u = r.varint() catch break :blk .null;
                break :blk .{ .string = enum_name(en, @bitCast(u)) };
            }
            break :blk .null;
        },
        .map => .null,
    };
}

fn decode_scalar(a: std.mem.Allocator, sc: schema.Scalar, wt: wire.WireType, r: *wire.Reader) !Json {
    _ = wt;
    return switch (sc) {
        .double => .{ .float = @bitCast(try r.fixed64()) },
        .float => .{ .float = @as(f64, @as(f32, @bitCast(try r.fixed32()))) },
        .int32, .sfixed32 => .{ .integer = @as(i32, @bitCast(try scalar_u32(sc, r))) },
        .uint32, .fixed32 => .{ .integer = @intCast(try scalar_u32(sc, r)) },
        .int64, .uint64, .fixed64, .sfixed64 => .{ .integer = @bitCast(try scalar_u64(sc, r)) },
        .sint32, .sint64 => .{ .integer = wire.zigzag_decode(try r.varint()) },
        .bool => .{ .bool = (try r.varint()) != 0 },
        .string, .bytes => .{ .string = try a.dupe(u8, try r.bytes()) },
    };
}

fn scalar_u32(sc: schema.Scalar, r: *wire.Reader) !u32 {
    return switch (sc) {
        .fixed32, .sfixed32 => try r.fixed32(),
        else => @truncate(try r.varint()),
    };
}
fn scalar_u64(sc: schema.Scalar, r: *wire.Reader) !u64 {
    return switch (sc) {
        .fixed64, .sfixed64 => try r.fixed64(),
        else => try r.varint(),
    };
}

pub fn template(a: std.mem.Allocator, sch: *const schema.Schema, msg: *const schema.Message) Error!Json {
    var obj: std.json.ObjectMap = .empty;
    for (msg.fields) |field| {
        if (field.type == .map) {
            try obj.put(a, field.name, .{ .object = .empty });
        } else if (field.label == .repeated) {
            try obj.put(a, field.name, .{ .array = std.json.Array.init(a) });
        } else {
            try obj.put(a, field.name, try default_value(a, sch, field));
        }
    }
    return .{ .object = obj };
}

fn default_value(a: std.mem.Allocator, sch: *const schema.Schema, field: schema.Field) Error!Json {
    return switch (field.type) {
        .scalar => |sc| switch (sc) {
            .double, .float => .{ .float = 0 },
            .bool => .{ .bool = false },
            .string, .bytes => .{ .string = "" },
            else => .{ .integer = 0 },
        },
        .named => |name| blk: {
            if (sch.find_message(name)) |sub| break :blk try template(a, sch, sub);
            if (sch.find_enum(name)) |en| break :blk .{ .string = if (en.values.len > 0) en.values[0].name else "" };
            break :blk .null;
        },
        .map => .{ .object = .empty },
    };
}

fn find_field(msg: *const schema.Message, number: u32) ?schema.Field {
    for (msg.fields) |f| if (f.number == number) return f;
    return null;
}

fn get_or_array(a: std.mem.Allocator, obj: *std.json.ObjectMap, name: []const u8) !*Json {
    if (obj.getPtr(name)) |p| return p;
    try obj.put(a, name, .{ .array = std.json.Array.init(a) });
    return obj.getPtr(name).?;
}
fn get_or_object(a: std.mem.Allocator, obj: *std.json.ObjectMap, name: []const u8) !*Json {
    if (obj.getPtr(name)) |p| return p;
    try obj.put(a, name, .{ .object = .empty });
    return obj.getPtr(name).?;
}

fn enum_number(en: *const schema.Enum, v: Json) i64 {
    if (v == .string) {
        for (en.values) |ev| if (std.mem.eql(u8, ev.name, v.string)) return ev.number;
    }
    return as_i64(v);
}
fn enum_name(en: *const schema.Enum, number: i64) []const u8 {
    for (en.values) |ev| if (@as(i64, ev.number) == number) return ev.name;
    return "";
}

fn as_i64(v: Json) i64 {
    return switch (v) {
        .integer => |n| n,
        .float => |x| @intFromFloat(x),
        .number_string, .string => |s| std.fmt.parseInt(i64, s, 10) catch 0,
        .bool => |b| @intFromBool(b),
        else => 0,
    };
}
fn as_f64(v: Json) f64 {
    return switch (v) {
        .float => |x| x,
        .integer => |n| @floatFromInt(n),
        .number_string, .string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}
fn as_bool(v: Json) bool {
    return switch (v) {
        .bool => |b| b,
        .integer => |n| n != 0,
        else => false,
    };
}
fn value_str(v: Json) []const u8 {
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

const testing = std.testing;
const proto = @import("proto.zig");

test "encode/decode round-trips scalars, nested, enum, repeated, map" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\syntax = "proto3";
        \\enum Color { RED = 0; GREEN = 1; }
        \\message Inner { string label = 1; }
        \\message M {
        \\  int32 n = 1;
        \\  string s = 2;
        \\  bool b = 3;
        \\  Inner inner = 4;
        \\  Color color = 5;
        \\  repeated int32 nums = 6;
        \\  map<string, string> attrs = 7;
        \\}
    ;
    const sch = try proto.parse(a, src);
    const m = sch.find_message("M").?;

    const json_src =
        \\{"n":42,"s":"hi","b":true,"inner":{"label":"x"},"color":"GREEN","nums":[1,2,3],"attrs":{"k":"v"}}
    ;
    const parsed = try std.json.parseFromSliceLeaky(Json, a, json_src, .{});

    var buf: std.ArrayList(u8) = .empty;
    try encode(a, &buf, &sch, m, parsed);
    const back = try decode(a, &sch, m, buf.items);

    try testing.expectEqual(@as(i64, 42), back.object.get("n").?.integer);
    try testing.expectEqualStrings("hi", back.object.get("s").?.string);
    try testing.expectEqual(true, back.object.get("b").?.bool);
    try testing.expectEqualStrings("x", back.object.get("inner").?.object.get("label").?.string);
    try testing.expectEqualStrings("GREEN", back.object.get("color").?.string);
    const nums = back.object.get("nums").?.array;
    try testing.expectEqual(@as(usize, 3), nums.items.len);
    try testing.expectEqual(@as(i64, 2), nums.items[1].integer);
    try testing.expectEqualStrings("v", back.object.get("attrs").?.object.get("k").?.string);
}

test "template builds a filled-in skeleton" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sch = try proto.parse(a,
        \\message R { string name = 1; int32 age = 2; repeated string tags = 3; }
    );
    const t = try template(a, &sch, sch.find_message("R").?);
    try testing.expectEqualStrings("", t.object.get("name").?.string);
    try testing.expectEqual(@as(i64, 0), t.object.get("age").?.integer);
    try testing.expectEqual(@as(usize, 0), t.object.get("tags").?.array.items.len);
}
