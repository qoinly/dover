const std = @import("std");
const wire = @import("wire.zig");
const schema = @import("schema.zig");

// Decode binary protobuf descriptors (google/protobuf/descriptor.proto) into a `schema.Schema`, the
// same shape `proto.zig` builds from .proto text. This is what server reflection returns (a
// FileDescriptorProto per file) and what a cached descriptor set holds, so the gRPC UI + dynamic
// codec work identically whether the schema came from a .proto file or the server. Only the fields
// the schema needs are read; everything else is skipped. All strings are copied into `a`, so the
// result outlives the source bytes.

// FieldDescriptorProto.Type
const Type = enum(u64) {
    double = 1,
    float = 2,
    int64 = 3,
    uint64 = 4,
    int32 = 5,
    fixed64 = 6,
    fixed32 = 7,
    bool = 8,
    string = 9,
    group = 10,
    message = 11,
    bytes = 12,
    uint32 = 13,
    @"enum" = 14,
    sfixed32 = 15,
    sfixed64 = 16,
    sint32 = 17,
    sint64 = 18,
    _,

    fn scalar(self: Type) ?schema.Scalar {
        return switch (self) {
            .double => .double,
            .float => .float,
            .int64 => .int64,
            .uint64 => .uint64,
            .int32 => .int32,
            .fixed64 => .fixed64,
            .fixed32 => .fixed32,
            .bool => .bool,
            .string => .string,
            .bytes => .bytes,
            .uint32 => .uint32,
            .sfixed32 => .sfixed32,
            .sfixed64 => .sfixed64,
            .sint32 => .sint32,
            .sint64 => .sint64,
            else => null, // message / enum / group are named references
        };
    }
};

pub const File = struct {
    name: []const u8 = "",
    package: []const u8 = "",
    messages: []const schema.Message = &.{},
    enums: []const schema.Enum = &.{},
    services: []const schema.Service = &.{},
};

// A FileDescriptorSet: `repeated FileDescriptorProto file = 1`. Merges every file's messages, enums,
// and services into one Schema; the package is taken from the first file that declares services (the
// primary file), falling back to the first non-empty package. Cross-file type references resolve by
// bare name (schema.find_message), so merging is enough for the codec.
pub fn decode_set(a: std.mem.Allocator, bytes: []const u8) !schema.Schema {
    var files: std.ArrayList(File) = .empty;
    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const t = try r.tag();
        if (t.field == 1 and t.wire == .len) {
            try files.append(a, try decode_file(a, try r.bytes()));
        } else try r.skip(t.wire);
    }
    return merge(a, files.items);
}

// Decode a single serialized FileDescriptorProto.
pub fn decode_file(a: std.mem.Allocator, bytes: []const u8) !File {
    var f: File = .{};
    var messages: std.ArrayList(schema.Message) = .empty;
    var enums: std.ArrayList(schema.Enum) = .empty;
    var services: std.ArrayList(schema.Service) = .empty;
    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const t = try r.tag();
        switch (t.field) {
            1 => f.name = try a.dupe(u8, try r.bytes()), // name
            2 => f.package = try a.dupe(u8, try r.bytes()), // package
            4 => if (try decode_message(a, try r.bytes())) |m| try messages.append(a, m), // message_type
            5 => try enums.append(a, try decode_enum(a, try r.bytes())), // enum_type
            6 => try services.append(a, try decode_service(a, try r.bytes())), // service
            else => try r.skip(t.wire),
        }
    }
    for (services.items) |*s| s.package = f.package; // each service is called at /f.package.Service/Method
    f.messages = try messages.toOwnedSlice(a);
    f.enums = try enums.toOwnedSlice(a);
    f.services = try services.toOwnedSlice(a);
    return f;
}

pub fn merge(a: std.mem.Allocator, files: []const File) !schema.Schema {
    var messages: std.ArrayList(schema.Message) = .empty;
    var enums: std.ArrayList(schema.Enum) = .empty;
    var services: std.ArrayList(schema.Service) = .empty;
    var package: []const u8 = "";
    for (files) |f| {
        try messages.appendSlice(a, f.messages);
        try enums.appendSlice(a, f.enums);
        try services.appendSlice(a, f.services);
        if (f.services.len > 0 and package.len == 0) package = f.package; // prefer the file with services
    }
    if (package.len == 0) for (files) |f| {
        if (f.package.len > 0) {
            package = f.package;
            break;
        }
    };
    return .{
        .package = package,
        .messages = try messages.toOwnedSlice(a),
        .enums = try enums.toOwnedSlice(a),
        .services = try services.toOwnedSlice(a),
    };
}

// A field as read off the wire, before map entries are resolved.
const RawField = struct {
    name: []const u8 = "",
    number: u32 = 0,
    label: schema.Label = .singular,
    type: Type = .message,
    type_name: []const u8 = "",
};

// Decode a DescriptorProto. Returns null when this message is a synthetic map-entry (options.map_entry
// set): its parent turns the referencing field into a `map` type instead of keeping it as a message.
fn decode_message(a: std.mem.Allocator, bytes: []const u8) !?schema.Message {
    var name: []const u8 = "";
    var raw: std.ArrayList(RawField) = .empty;
    var nested: std.ArrayList(schema.Message) = .empty; // real nested messages (map entries excluded)
    var enums: std.ArrayList(schema.Enum) = .empty;
    var is_map_entry = false;

    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const t = try r.tag();
        switch (t.field) {
            1 => name = try a.dupe(u8, try r.bytes()), // name
            2 => try raw.append(a, try decode_field(a, try r.bytes())), // field
            3 => if (try decode_message(a, try r.bytes())) |m| try nested.append(a, m), // nested_type
            4 => try enums.append(a, try decode_enum(a, try r.bytes())), // enum_type
            7 => is_map_entry = try options_map_entry(try r.bytes()), // options.map_entry
            else => try r.skip(t.wire),
        }
    }
    if (is_map_entry) return null;

    // Resolve fields, turning `repeated <MapEntry>` into a `map` field (re-reading the entry from the
    // parent's raw bytes, since the entry message itself was dropped above).
    var fields: std.ArrayList(schema.Field) = .empty;
    for (raw.items) |rf| try fields.append(a, try resolve_field(a, rf, bytes));
    return .{
        .name = name,
        .fields = try fields.toOwnedSlice(a),
        .messages = try nested.toOwnedSlice(a),
        .enums = try enums.toOwnedSlice(a),
    };
}

fn resolve_field(a: std.mem.Allocator, rf: RawField, parent_bytes: []const u8) !schema.Field {
    if (rf.label == .repeated and rf.type == .message and rf.type_name.len > 0) {
        if (find_map_entry(a, parent_bytes, last_segment(rf.type_name))) |me| {
            return .{ .name = rf.name, .number = rf.number, .label = .repeated, .type = me };
        }
    }
    return .{ .name = rf.name, .number = rf.number, .label = rf.label, .type = field_type(rf) };
}

fn field_type(rf: RawField) schema.FieldType {
    if (rf.type.scalar()) |sc| return .{ .scalar = sc };
    return .{ .named = rf.type_name }; // message / enum (already duped)
}

// Scan the parent DescriptorProto bytes for a nested_type named `want` with options.map_entry set,
// and return a `map` FieldType built from its key(1)/value(2) fields. Null if not a map entry.
fn find_map_entry(a: std.mem.Allocator, parent_bytes: []const u8, want: []const u8) ?schema.FieldType {
    var r: wire.Reader = .{ .buf = parent_bytes };
    while (!r.eof()) {
        const t = r.tag() catch return null;
        if (t.field == 3 and t.wire == .len) {
            const nb = r.bytes() catch return null;
            if (map_entry_of(a, nb, want)) |ft| return ft;
        } else r.skip(t.wire) catch return null;
    }
    return null;
}

fn map_entry_of(a: std.mem.Allocator, msg_bytes: []const u8, want: []const u8) ?schema.FieldType {
    var name: []const u8 = "";
    var is_map = false;
    var key: schema.Scalar = .string;
    var val: ?schema.FieldType = null;
    var r: wire.Reader = .{ .buf = msg_bytes };
    while (!r.eof()) {
        const t = r.tag() catch return null;
        switch (t.field) {
            1 => name = r.bytes() catch return null,
            2 => {
                const fb = r.bytes() catch return null;
                const rf = decode_field(a, fb) catch return null;
                if (rf.number == 1) {
                    key = rf.type.scalar() orelse .string;
                } else if (rf.number == 2) {
                    val = field_type(rf);
                }
            },
            7 => is_map = options_map_entry(r.bytes() catch return null) catch false,
            else => r.skip(t.wire) catch return null,
        }
    }
    if (!is_map or !std.mem.eql(u8, name, want)) return null;
    const vt = a.create(schema.FieldType) catch return null;
    vt.* = val orelse .{ .scalar = .string };
    return .{ .map = .{ .key = key, .value = vt } };
}

fn decode_field(a: std.mem.Allocator, bytes: []const u8) !RawField {
    var rf: RawField = .{};
    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const t = try r.tag();
        switch (t.field) {
            1 => rf.name = try a.dupe(u8, try r.bytes()), // name
            3 => rf.number = @intCast(try r.varint()), // number
            4 => rf.label = if ((try r.varint()) == 3) .repeated else .singular, // label
            5 => rf.type = @fromBackingInt(@intCast(try r.varint())), // type
            6 => rf.type_name = try a.dupe(u8, try r.bytes()), // type_name
            else => try r.skip(t.wire),
        }
    }
    return rf;
}

fn options_map_entry(bytes: []const u8) !bool {
    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const t = try r.tag();
        if (t.field == 7 and t.wire == .varint) return (try r.varint()) != 0; // map_entry
        try r.skip(t.wire);
    }
    return false;
}

fn decode_enum(a: std.mem.Allocator, bytes: []const u8) !schema.Enum {
    var name: []const u8 = "";
    var values: std.ArrayList(schema.EnumValue) = .empty;
    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const t = try r.tag();
        switch (t.field) {
            1 => name = try a.dupe(u8, try r.bytes()),
            2 => try values.append(a, try decode_enum_value(a, try r.bytes())),
            else => try r.skip(t.wire),
        }
    }
    return .{ .name = name, .values = try values.toOwnedSlice(a) };
}

fn decode_enum_value(a: std.mem.Allocator, bytes: []const u8) !schema.EnumValue {
    var name: []const u8 = "";
    var number: i32 = 0;
    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const t = try r.tag();
        switch (t.field) {
            1 => name = try a.dupe(u8, try r.bytes()),
            2 => number = @bitCast(@as(u32, @truncate(try r.varint()))),
            else => try r.skip(t.wire),
        }
    }
    return .{ .name = name, .number = number };
}

fn decode_service(a: std.mem.Allocator, bytes: []const u8) !schema.Service {
    var name: []const u8 = "";
    var methods: std.ArrayList(schema.Method) = .empty;
    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const t = try r.tag();
        switch (t.field) {
            1 => name = try a.dupe(u8, try r.bytes()),
            2 => try methods.append(a, try decode_method(a, try r.bytes())),
            else => try r.skip(t.wire),
        }
    }
    return .{ .name = name, .methods = try methods.toOwnedSlice(a) };
}

fn decode_method(a: std.mem.Allocator, bytes: []const u8) !schema.Method {
    var m: schema.Method = .{ .name = "", .input = "", .output = "" };
    var r: wire.Reader = .{ .buf = bytes };
    while (!r.eof()) {
        const t = try r.tag();
        switch (t.field) {
            1 => m.name = try a.dupe(u8, try r.bytes()),
            2 => m.input = try a.dupe(u8, try r.bytes()), // input_type (.pkg.Msg)
            3 => m.output = try a.dupe(u8, try r.bytes()), // output_type
            5 => m.client_streaming = (try r.varint()) != 0,
            6 => m.server_streaming = (try r.varint()) != 0,
            else => try r.skip(t.wire),
        }
    }
    return m;
}

fn last_segment(name: []const u8) []const u8 {
    var trimmed = name;
    while (trimmed.len > 0 and trimmed[0] == '.') trimmed = trimmed[1..];
    if (std.mem.lastIndexOfScalar(u8, trimmed, '.')) |i| return trimmed[i + 1 ..];
    return trimmed;
}

const testing = std.testing;
const proto = @import("proto.zig");

// Decode the real descriptor bytes protoc/jhump produced for echo.proto and check the result matches
// what parsing the .proto text would give. The fixture is the bare FileDescriptorProto for echo.proto.
test "descriptor: decode real FileDescriptorProto matches proto.parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = @embedFile("testdata/echo.fdp");

    const f = try decode_file(a, bytes);
    try testing.expectEqualStrings("dover", f.package);
    try testing.expectEqual(@as(usize, 1), f.services.len);
    const svc = f.services[0];
    try testing.expectEqualStrings("Echo", svc.name);
    try testing.expectEqualStrings("dover", svc.package); // each service carries its own package
    try testing.expectEqualStrings("/dover.Echo/Unary", try svc.path(a, "Unary"));
    try testing.expectEqual(@as(usize, 4), svc.methods.len);

    // Find BidiStream: input/output EchoRequest/EchoReply, both streaming.
    var bidi: ?schema.Method = null;
    for (svc.methods) |m| if (std.mem.eql(u8, m.name, "BidiStream")) {
        bidi = m;
    };
    try testing.expect(bidi != null);
    try testing.expect(bidi.?.client_streaming and bidi.?.server_streaming);
    try testing.expectEqualStrings("EchoRequest", last_segment(bidi.?.input));

    // Messages: EchoRequest { string text = 1 } resolves and its field is a string scalar.
    const s: schema.Schema = .{ .package = f.package, .messages = f.messages, .services = f.services };
    const req = s.find_message("EchoRequest") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), req.fields.len);
    try testing.expectEqualStrings("text", req.fields[0].name);
    try testing.expectEqual(schema.Scalar.string, req.fields[0].type.scalar);
}

test "descriptor: hand-built FileDescriptorProto with a map field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Build: message M { map<string,int64> totals = 1; } as a FileDescriptorProto.
    // map entry nested message:
    var entry: std.ArrayList(u8) = .empty;
    const ew: wire.Writer = .{ .out = &entry, .a = a };
    try ew.bytes_field(1, "TotalsEntry"); // name
    try ew.bytes_field(2, try field_desc(a, "key", 1, 1, 9, "")); // key string
    try ew.bytes_field(2, try field_desc(a, "value", 2, 1, 3, "")); // value int64
    var opts: std.ArrayList(u8) = .empty;
    const ow: wire.Writer = .{ .out = &opts, .a = a };
    try ow.varint_field(7, 1); // map_entry = true
    try ew.bytes_field(7, opts.items); // options

    var msg: std.ArrayList(u8) = .empty;
    const mw: wire.Writer = .{ .out = &msg, .a = a };
    try mw.bytes_field(1, "M"); // name
    try mw.bytes_field(2, try field_desc(a, "totals", 1, 3, 11, ".M.TotalsEntry")); // repeated message
    try mw.bytes_field(3, entry.items); // nested_type = TotalsEntry

    var file: std.ArrayList(u8) = .empty;
    const fw: wire.Writer = .{ .out = &file, .a = a };
    try fw.bytes_field(2, "p"); // package
    try fw.bytes_field(4, msg.items); // message_type M

    const f = try decode_file(a, file.items);
    try testing.expectEqualStrings("p", f.package);
    try testing.expectEqual(@as(usize, 1), f.messages.len);
    const m = f.messages[0];
    try testing.expectEqualStrings("M", m.name);
    try testing.expectEqual(@as(usize, 0), m.messages.len); // the map entry was dropped
    try testing.expectEqual(@as(usize, 1), m.fields.len);
    try testing.expect(m.fields[0].type == .map);
    try testing.expectEqual(schema.Scalar.string, m.fields[0].type.map.key);
    try testing.expectEqual(schema.Scalar.int64, m.fields[0].type.map.value.scalar);
}

fn field_desc(a: std.mem.Allocator, name: []const u8, number: u32, label: u64, ftype: u64, type_name: []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    const w: wire.Writer = .{ .out = &b, .a = a };
    try w.bytes_field(1, name);
    try w.varint_field(3, number);
    try w.varint_field(4, label);
    try w.varint_field(5, ftype);
    if (type_name.len > 0) try w.bytes_field(6, type_name);
    return b.items;
}
