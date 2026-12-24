const std = @import("std");

// A protobuf schema (services, methods, messages, enums), independent of where it came from
// (a parsed .proto file or server reflection). The gRPC UI reads this to list methods and build a
// message template; the dynamic codec reads it to map between JSON and protobuf. Type references
// are kept as names and resolved against the schema, so nested and forward references work.

pub const Scalar = enum {
    double,
    float,
    int32,
    int64,
    uint32,
    uint64,
    sint32,
    sint64,
    fixed32,
    fixed64,
    sfixed32,
    sfixed64,
    bool,
    string,
    bytes,

    pub fn from_name(s: []const u8) ?Scalar {
        return std.meta.stringToEnum(Scalar, s);
    }
};

pub const FieldType = union(enum) {
    scalar: Scalar,
    named: []const u8, // a message or enum; resolved by name
    map: struct { key: Scalar, value: *const FieldType },
};

pub const Label = enum { singular, optional, repeated };

pub const Field = struct {
    name: []const u8,
    number: u32,
    type: FieldType,
    label: Label = .singular,
};

pub const EnumValue = struct { name: []const u8, number: i32 };
pub const Enum = struct { name: []const u8, values: []const EnumValue };

pub const Message = struct {
    name: []const u8, // fully-qualified within the file (e.g. "Outer.Inner")
    fields: []const Field = &.{},
    messages: []const Message = &.{}, // nested
    enums: []const Enum = &.{},
};

pub const Method = struct {
    name: []const u8,
    input: []const u8, // message type name
    output: []const u8,
    client_streaming: bool = false,
    server_streaming: bool = false,
};

pub const Service = struct {
    name: []const u8,
    package: []const u8 = "", // the service's own proto package (a reflected schema mixes packages)
    methods: []const Method = &.{},

    // The gRPC path for a method: /package.Service/Method .
    pub fn path(self: Service, arena: std.mem.Allocator, method: []const u8) ![]const u8 {
        if (self.package.len == 0) return std.fmt.allocPrint(arena, "/{s}/{s}", .{ self.name, method });
        return std.fmt.allocPrint(arena, "/{s}.{s}/{s}", .{ self.package, self.name, method });
    }
};

pub const Schema = struct {
    package: []const u8 = "",
    messages: []const Message = &.{}, // top-level
    enums: []const Enum = &.{},
    services: []const Service = &.{},

    // Resolve a message by name, searching top-level then nested messages. `name` may be a simple
    // or dotted reference; the last dotted segment is matched leniently so "pkg.Msg" finds "Msg".
    pub fn find_message(self: *const Schema, name: []const u8) ?*const Message {
        const bare = last_segment(name);
        if (find_in(self.messages, bare)) |m| return m;
        return null;
    }
    pub fn find_enum(self: *const Schema, name: []const u8) ?*const Enum {
        const bare = last_segment(name);
        for (self.enums) |*e| if (std.mem.eql(u8, e.name, bare)) return e;
        for (self.messages) |*m| if (find_enum_in(m, bare)) |e| return e;
        return null;
    }
};

fn find_in(messages: []const Message, bare: []const u8) ?*const Message {
    for (messages) |*m| {
        if (std.mem.eql(u8, last_segment(m.name), bare)) return m;
        if (find_in(m.messages, bare)) |nested| return nested;
    }
    return null;
}

fn find_enum_in(m: *const Message, bare: []const u8) ?*const Enum {
    for (m.enums) |*e| if (std.mem.eql(u8, e.name, bare)) return e;
    for (m.messages) |*nested| if (find_enum_in(nested, bare)) |e| return e;
    return null;
}

fn last_segment(name: []const u8) []const u8 {
    var trimmed = name;
    while (trimmed.len > 0 and trimmed[0] == '.') trimmed = trimmed[1..];
    if (std.mem.lastIndexOfScalar(u8, trimmed, '.')) |i| return trimmed[i + 1 ..];
    return trimmed;
}

test "schema resolves nested messages and enums" {
    const inner: Message = .{ .name = "Inner" };
    const en: Enum = .{ .name = "Color", .values = &.{.{ .name = "RED", .number = 0 }} };
    const outer: Message = .{ .name = "Outer", .messages = &.{inner}, .enums = &.{en} };
    const s: Schema = .{ .messages = &.{outer} };
    try std.testing.expect(s.find_message("Inner") != null);
    try std.testing.expect(s.find_message("pkg.Outer") != null);
    try std.testing.expect(s.find_enum("Color") != null);
    try std.testing.expect(s.find_message("Nope") == null);
}
