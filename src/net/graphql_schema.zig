const std = @import("std");

// A parsed GraphQL schema, from an introspection response or a local SDL/JSON file
// (graphql_sdl.zig). Enough shape to drive field/argument/enum autocomplete and a docs explorer:
// named types with their fields, input fields, enum values, and (for interfaces/unions) their
// members. Everything is arena-owned.

pub const Kind = enum {
    scalar,
    object,
    interface,
    @"union",
    @"enum",
    input_object,
    list,
    non_null,
    unknown,

    pub fn parse(s: []const u8) Kind {
        return std.meta.stringToEnum(Kind, lower(s)) orelse .unknown;
    }
    // Introspection kinds are SCREAMING_CASE; our enum is snake_case, so map by lowercasing.
    fn lower(s: []const u8) []const u8 {
        return switch (s.len) {
            6 => if (eq(s, "SCALAR")) "scalar" else if (eq(s, "OBJECT")) "object" else "",
            4 => if (eq(s, "ENUM")) "enum" else if (eq(s, "LIST")) "list" else "",
            5 => if (eq(s, "UNION")) "union" else "",
            8 => if (eq(s, "NON_NULL")) "non_null" else "",
            9 => if (eq(s, "INTERFACE")) "interface" else "",
            12 => if (eq(s, "INPUT_OBJECT")) "input_object" else "",
            else => "",
        };
    }
    fn eq(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

// A type reference, possibly wrapped in LIST / NON_NULL. `name` is set for named kinds; the wrappers
// carry `of_type`.
pub const TypeRef = struct {
    kind: Kind = .unknown,
    name: []const u8 = "",
    of_type: ?*const TypeRef = null,

    // The underlying named type, unwrapping every LIST / NON_NULL layer.
    pub fn named(self: *const TypeRef) []const u8 {
        var t: *const TypeRef = self;
        while (t.name.len == 0) t = t.of_type orelse return "";
        return t.name;
    }

    // A GraphQL type expression like "[Country!]!".
    pub fn display(self: *const TypeRef, a: std.mem.Allocator) []const u8 {
        return switch (self.kind) {
            .non_null => std.fmt.allocPrint(a, "{s}!", .{if (self.of_type) |o| o.display(a) else ""}) catch self.name,
            .list => std.fmt.allocPrint(a, "[{s}]", .{if (self.of_type) |o| o.display(a) else ""}) catch self.name,
            else => self.name,
        };
    }
};

pub const InputValue = struct {
    name: []const u8,
    description: []const u8 = "",
    type: TypeRef = .{},
    default_value: []const u8 = "",
};

pub const Field = struct {
    name: []const u8,
    description: []const u8 = "",
    args: []const InputValue = &.{},
    type: TypeRef = .{},
    deprecated: bool = false,
};

pub const EnumValue = struct {
    name: []const u8,
    description: []const u8 = "",
    deprecated: bool = false,
};

pub const Type = struct {
    kind: Kind = .unknown,
    name: []const u8 = "",
    description: []const u8 = "",
    fields: []const Field = &.{},
    input_fields: []const InputValue = &.{},
    enum_values: []const EnumValue = &.{},
    possible: []const []const u8 = &.{}, // interface implementers / union members (type names)
};

pub const Schema = struct {
    query_type: []const u8 = "",
    mutation_type: []const u8 = "",
    subscription_type: []const u8 = "",
    types: []const Type = &.{},

    pub fn find(self: *const Schema, name: []const u8) ?*const Type {
        for (self.types) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }
    // The object type backing an operation root (query/mutation/subscription), for seeding completion.
    pub fn root(self: *const Schema, which: enum { query, mutation, subscription }) ?*const Type {
        const name = switch (which) {
            .query => self.query_type,
            .mutation => self.mutation_type,
            .subscription => self.subscription_type,
        };
        return if (name.len > 0) self.find(name) else null;
    }
};

// Parse an introspection response into a Schema. Accepts the full response ({"data":{"__schema":...}}),
// a bare {"__schema":...}, or the __schema object itself. Returns error.NoSchema when none is found.
pub fn parse_introspection(a: std.mem.Allocator, body: []const u8) !Schema {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const sch = locate_schema(v) orelse return error.NoSchema;
    if (sch != .object) return error.NoSchema;
    const o = sch.object;

    var types: std.ArrayList(Type) = .empty;
    if (get_array(o, "types")) |arr| {
        for (arr) |tv| if (tv == .object) try types.append(a, parse_type(a, tv.object));
    }
    return .{
        .query_type = root_name(o, "queryType"),
        .mutation_type = root_name(o, "mutationType"),
        .subscription_type = root_name(o, "subscriptionType"),
        .types = try types.toOwnedSlice(a),
    };
}

fn locate_schema(v: std.json.Value) ?std.json.Value {
    if (v != .object) return null;
    if (v.object.get("data")) |d| if (d == .object) {
        if (d.object.get("__schema")) |s| return s;
    };
    if (v.object.get("__schema")) |s| return s;
    if (v.object.get("types") != null) return v; // already the __schema object
    return null;
}

fn parse_type(a: std.mem.Allocator, o: std.json.ObjectMap) Type {
    var fields: std.ArrayList(Field) = .empty;
    if (get_array(o, "fields")) |arr| {
        for (arr) |fv| if (fv == .object) fields.append(a, parse_field(a, fv.object)) catch {};
    }
    var inputs: std.ArrayList(InputValue) = .empty;
    if (get_array(o, "inputFields")) |arr| {
        for (arr) |iv| if (iv == .object) inputs.append(a, parse_input(a, iv.object)) catch {};
    }
    var evals: std.ArrayList(EnumValue) = .empty;
    if (get_array(o, "enumValues")) |arr| {
        for (arr) |ev| if (ev == .object) evals.append(a, .{
            .name = str(ev.object, "name"),
            .description = str(ev.object, "description"),
            .deprecated = boolean(ev.object, "isDeprecated"),
        }) catch {};
    }
    var possible: std.ArrayList([]const u8) = .empty;
    inline for (.{ "possibleTypes", "interfaces" }) |key| {
        if (get_array(o, key)) |arr| {
            for (arr) |pv| if (pv == .object) {
                const n = str(pv.object, "name");
                if (n.len > 0) possible.append(a, n) catch {};
            };
        }
    }
    return .{
        .kind = Kind.parse(str(o, "kind")),
        .name = str(o, "name"),
        .description = str(o, "description"),
        .fields = fields.toOwnedSlice(a) catch &.{},
        .input_fields = inputs.toOwnedSlice(a) catch &.{},
        .enum_values = evals.toOwnedSlice(a) catch &.{},
        .possible = possible.toOwnedSlice(a) catch &.{},
    };
}

fn parse_field(a: std.mem.Allocator, o: std.json.ObjectMap) Field {
    var args: std.ArrayList(InputValue) = .empty;
    if (get_array(o, "args")) |arr| {
        for (arr) |av| if (av == .object) args.append(a, parse_input(a, av.object)) catch {};
    }
    return .{
        .name = str(o, "name"),
        .description = str(o, "description"),
        .args = args.toOwnedSlice(a) catch &.{},
        .type = if (o.get("type")) |t| parse_type_ref(a, t) else .{},
        .deprecated = boolean(o, "isDeprecated"),
    };
}

fn parse_input(a: std.mem.Allocator, o: std.json.ObjectMap) InputValue {
    return .{
        .name = str(o, "name"),
        .description = str(o, "description"),
        .type = if (o.get("type")) |t| parse_type_ref(a, t) else .{},
        .default_value = str(o, "defaultValue"),
    };
}

fn parse_type_ref(a: std.mem.Allocator, v: std.json.Value) TypeRef {
    if (v != .object) return .{};
    const o = v.object;
    var ref: TypeRef = .{ .kind = Kind.parse(str(o, "kind")), .name = str(o, "name") };
    if (o.get("ofType")) |ot| if (ot == .object) {
        const inner = a.create(TypeRef) catch return ref;
        inner.* = parse_type_ref(a, ot);
        ref.of_type = inner;
    };
    return ref;
}

// A `{ name: "X" }` object under `key`, returning "X" (the operation root type name), or "".
fn root_name(o: std.json.ObjectMap, key: []const u8) []const u8 {
    if (o.get(key)) |v| if (v == .object) return str(v.object, "name");
    return "";
}

fn get_array(o: std.json.ObjectMap, key: []const u8) ?[]std.json.Value {
    if (o.get(key)) |v| if (v == .array) return v.array.items;
    return null;
}
fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    if (o.get(key)) |v| if (v == .string) return v.string;
    return "";
}
fn boolean(o: std.json.ObjectMap, key: []const u8) bool {
    if (o.get(key)) |v| if (v == .bool) return v.bool;
    return false;
}

const testing = std.testing;

const fixture =
    \\{"data":{"__schema":{
    \\  "queryType":{"name":"Query"},
    \\  "mutationType":null,
    \\  "subscriptionType":null,
    \\  "types":[
    \\    {"kind":"OBJECT","name":"Query","fields":[
    \\      {"name":"country","description":"one country","args":[
    \\        {"name":"code","type":{"kind":"NON_NULL","name":null,"ofType":{"kind":"SCALAR","name":"ID","ofType":null}},"defaultValue":null}
    \\      ],"type":{"kind":"OBJECT","name":"Country","ofType":null},"isDeprecated":false},
    \\      {"name":"countries","args":[],"type":{"kind":"LIST","name":null,"ofType":{"kind":"NON_NULL","name":null,"ofType":{"kind":"OBJECT","name":"Country","ofType":null}}},"isDeprecated":false}
    \\    ],"inputFields":null,"enumValues":null},
    \\    {"kind":"OBJECT","name":"Country","fields":[
    \\      {"name":"name","args":[],"type":{"kind":"NON_NULL","name":null,"ofType":{"kind":"SCALAR","name":"String","ofType":null}},"isDeprecated":false},
    \\      {"name":"capital","args":[],"type":{"kind":"SCALAR","name":"String","ofType":null},"isDeprecated":false}
    \\    ]},
    \\    {"kind":"ENUM","name":"Continent","enumValues":[
    \\      {"name":"AF","isDeprecated":false},{"name":"AS","isDeprecated":false}
    \\    ]}
    \\  ]
    \\}}}
;

test "parse_introspection: roots, types, fields, args, enum" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try parse_introspection(a, fixture);
    try testing.expectEqualStrings("Query", s.query_type);
    try testing.expectEqualStrings("", s.mutation_type);
    try testing.expectEqual(@as(usize, 3), s.types.len);

    const q = s.root(.query).?;
    try testing.expectEqual(Kind.object, q.kind);
    try testing.expectEqual(@as(usize, 2), q.fields.len);
    try testing.expectEqualStrings("country", q.fields[0].name);
    try testing.expectEqual(@as(usize, 1), q.fields[0].args.len);
    try testing.expectEqualStrings("code", q.fields[0].args[0].name);
    // country returns Country (unwrap none), countries returns [Country!] (unwrap list+non_null)
    try testing.expectEqualStrings("Country", q.fields[0].type.named());
    try testing.expectEqualStrings("Country", q.fields[1].type.named());

    const c = s.find("Country").?;
    try testing.expectEqual(@as(usize, 2), c.fields.len);
    // name is String! (non_null wrapping)
    try testing.expectEqualStrings("String", c.fields[0].type.named());

    const e = s.find("Continent").?;
    try testing.expectEqual(Kind.@"enum", e.kind);
    try testing.expectEqual(@as(usize, 2), e.enum_values.len);
    try testing.expectEqualStrings("AF", e.enum_values[0].name);
}

test "TypeRef.display renders wrappers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try parse_introspection(a, fixture);
    const q = s.root(.query).?;
    try testing.expectEqualStrings("[Country!]", q.fields[1].type.display(a)); // LIST of NON_NULL Country
}

test "parse_introspection: bare __schema and missing schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bare = try parse_introspection(a, "{\"__schema\":{\"queryType\":{\"name\":\"Q\"},\"types\":[]}}");
    try testing.expectEqualStrings("Q", bare.query_type);
    try testing.expectError(error.NoSchema, parse_introspection(a, "{\"data\":{\"country\":null}}"));
}
