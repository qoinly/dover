const std = @import("std");
const schema = @import("schema.zig");

// A focused proto3 .proto parser: enough of the IDL to drive a gRPC UI: package, message (with
// nested messages/enums, map fields, oneof flattened to singular fields), enum, and service/rpc
// (with client/server streaming). Options, imports, reserved ranges, and extensions are recognised
// and skipped. Everything the schema keeps is arena-allocated; the source may be freed afterwards.

pub const Error = error{ ProtoSyntax, OutOfMemory };

pub fn parse(arena: std.mem.Allocator, source: []const u8) Error!schema.Schema {
    var p: Parser = .{ .lex = .{ .src = source }, .a = arena };
    return p.file();
}

const Token = struct {
    kind: Kind,
    text: []const u8,
    const Kind = enum { ident, int, str, punct, eof };
};

const Lexer = struct {
    src: []const u8,
    i: usize = 0,

    fn skip_trivia(self: *Lexer) void {
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.i += 1;
            } else if (c == '/' and self.i + 1 < self.src.len and self.src[self.i + 1] == '/') {
                while (self.i < self.src.len and self.src[self.i] != '\n') self.i += 1;
            } else if (c == '/' and self.i + 1 < self.src.len and self.src[self.i + 1] == '*') {
                self.i += 2;
                while (self.i + 1 < self.src.len and !(self.src[self.i] == '*' and self.src[self.i + 1] == '/')) self.i += 1;
                self.i += 2;
            } else break;
        }
    }

    fn next(self: *Lexer) Token {
        self.skip_trivia();
        if (self.i >= self.src.len) return .{ .kind = .eof, .text = "" };
        const start = self.i;
        const c = self.src[self.i];
        if (is_ident_start(c)) {
            while (self.i < self.src.len and is_ident(self.src[self.i])) self.i += 1;
            return .{ .kind = .ident, .text = self.src[start..self.i] };
        }
        if (std.ascii.isDigit(c) or (c == '-' and self.i + 1 < self.src.len and std.ascii.isDigit(self.src[self.i + 1]))) {
            self.i += 1; // sign or first digit
            while (self.i < self.src.len and (std.ascii.isHex(self.src[self.i]) or self.src[self.i] == 'x' or self.src[self.i] == '.')) self.i += 1;
            return .{ .kind = .int, .text = self.src[start..self.i] };
        }
        if (c == '"' or c == '\'') {
            self.i += 1;
            while (self.i < self.src.len and self.src[self.i] != c) {
                if (self.src[self.i] == '\\') self.i += 1;
                self.i += 1;
            }
            const body = self.src[start + 1 .. self.i];
            if (self.i < self.src.len) self.i += 1; // closing quote
            return .{ .kind = .str, .text = body };
        }
        self.i += 1;
        return .{ .kind = .punct, .text = self.src[start..self.i] };
    }

    fn peek(self: *Lexer) Token {
        const save = self.i;
        const t = self.next();
        self.i = save;
        return t;
    }
};

fn is_ident_start(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}
fn is_ident(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.';
}

const Parser = struct {
    lex: Lexer,
    a: std.mem.Allocator,

    fn dupe(self: *Parser, s: []const u8) ![]const u8 {
        return self.a.dupe(u8, s);
    }
    fn expect_punct(self: *Parser, ch: []const u8) !void {
        const t = self.lex.next();
        if (t.kind != .punct or !std.mem.eql(u8, t.text, ch)) return error.ProtoSyntax;
    }
    fn is_kw(t: Token, kw: []const u8) bool {
        return t.kind == .ident and std.mem.eql(u8, t.text, kw);
    }
    // Skip to and past the next top-level ';'.
    fn skip_stmt(self: *Parser) void {
        while (true) {
            const t = self.lex.next();
            if (t.kind == .eof) return;
            if (t.kind == .punct and std.mem.eql(u8, t.text, ";")) return;
            if (t.kind == .punct and std.mem.eql(u8, t.text, "{")) return self.skip_block();
        }
    }
    // Skip a brace-balanced block (the opening '{' already consumed).
    fn skip_block(self: *Parser) void {
        var depth: usize = 1;
        while (depth > 0) {
            const t = self.lex.next();
            if (t.kind == .eof) return;
            if (t.kind == .punct and std.mem.eql(u8, t.text, "{")) depth += 1;
            if (t.kind == .punct and std.mem.eql(u8, t.text, "}")) depth -= 1;
        }
    }

    fn file(self: *Parser) !schema.Schema {
        var s: schema.Schema = .{};
        var messages: std.ArrayList(schema.Message) = .empty;
        var enums: std.ArrayList(schema.Enum) = .empty;
        var services: std.ArrayList(schema.Service) = .empty;
        while (true) {
            const t = self.lex.next();
            if (t.kind == .eof) break;
            if (t.kind == .punct and std.mem.eql(u8, t.text, ";")) continue;
            if (is_kw(t, "package")) {
                s.package = try self.dupe(self.lex.next().text);
                try self.expect_punct(";");
            } else if (is_kw(t, "syntax") or is_kw(t, "import") or is_kw(t, "option")) {
                self.skip_stmt();
            } else if (is_kw(t, "message")) {
                try messages.append(self.a, try self.message());
            } else if (is_kw(t, "enum")) {
                try enums.append(self.a, try self.enum_());
            } else if (is_kw(t, "service")) {
                try services.append(self.a, try self.service());
            } else {
                self.skip_stmt();
            }
        }
        for (services.items) |*svc| svc.package = s.package; // carry the file package onto each service
        s.messages = try messages.toOwnedSlice(self.a);
        s.enums = try enums.toOwnedSlice(self.a);
        s.services = try services.toOwnedSlice(self.a);
        return s;
    }

    fn message(self: *Parser) !schema.Message {
        const name = try self.dupe(self.lex.next().text);
        try self.expect_punct("{");
        var fields: std.ArrayList(schema.Field) = .empty;
        var nested: std.ArrayList(schema.Message) = .empty;
        var enums: std.ArrayList(schema.Enum) = .empty;
        while (true) {
            const t = self.lex.next();
            if (t.kind == .eof) return error.ProtoSyntax;
            if (t.kind == .punct and std.mem.eql(u8, t.text, "}")) break;
            if (t.kind == .punct and std.mem.eql(u8, t.text, ";")) continue;
            if (is_kw(t, "message")) {
                try nested.append(self.a, try self.message());
            } else if (is_kw(t, "enum")) {
                try enums.append(self.a, try self.enum_());
            } else if (is_kw(t, "reserved") or is_kw(t, "option") or is_kw(t, "extensions")) {
                self.skip_stmt();
            } else if (is_kw(t, "oneof")) {
                _ = self.lex.next(); // oneof name
                try self.expect_punct("{");
                while (true) {
                    const ft = self.lex.next();
                    if (ft.kind == .eof or (ft.kind == .punct and std.mem.eql(u8, ft.text, "}"))) break;
                    if (ft.kind == .punct and std.mem.eql(u8, ft.text, ";")) continue;
                    try fields.append(self.a, try self.field(ft, .singular));
                }
            } else if (is_kw(t, "map")) {
                try fields.append(self.a, try self.map_field());
            } else if (is_kw(t, "repeated")) {
                try fields.append(self.a, try self.field(self.lex.next(), .repeated));
            } else if (is_kw(t, "optional")) {
                try fields.append(self.a, try self.field(self.lex.next(), .optional));
            } else {
                try fields.append(self.a, try self.field(t, .singular));
            }
        }
        return .{
            .name = name,
            .fields = try fields.toOwnedSlice(self.a),
            .messages = try nested.toOwnedSlice(self.a),
            .enums = try enums.toOwnedSlice(self.a),
        };
    }

    // `type_tok` is the field type token already consumed. Parses `name = number [ [opts] ] ;`.
    fn field(self: *Parser, type_tok: Token, label: schema.Label) !schema.Field {
        const ftype: schema.FieldType = if (schema.Scalar.from_name(type_tok.text)) |sc|
            .{ .scalar = sc }
        else
            .{ .named = try self.dupe(type_tok.text) };
        const name = try self.dupe(self.lex.next().text);
        try self.expect_punct("=");
        const number = std.fmt.parseInt(u32, self.lex.next().text, 0) catch return error.ProtoSyntax;
        self.skip_field_tail();
        return .{ .name = name, .number = number, .type = ftype, .label = label };
    }

    fn map_field(self: *Parser) !schema.Field {
        try self.expect_punct("<");
        const key = schema.Scalar.from_name(self.lex.next().text) orelse return error.ProtoSyntax;
        try self.expect_punct(",");
        const val_tok = self.lex.next();
        const vt = try self.a.create(schema.FieldType);
        vt.* = if (schema.Scalar.from_name(val_tok.text)) |sc| .{ .scalar = sc } else .{ .named = try self.dupe(val_tok.text) };
        try self.expect_punct(">");
        const name = try self.dupe(self.lex.next().text);
        try self.expect_punct("=");
        const number = std.fmt.parseInt(u32, self.lex.next().text, 0) catch return error.ProtoSyntax;
        self.skip_field_tail();
        return .{ .name = name, .number = number, .type = .{ .map = .{ .key = key, .value = vt } }, .label = .repeated };
    }

    // Consume an optional `[ ... ]` options block then the terminating `;`.
    fn skip_field_tail(self: *Parser) void {
        const pk = self.lex.peek();
        if (pk.kind == .punct and std.mem.eql(u8, pk.text, "[")) {
            _ = self.lex.next(); // '['
            while (true) {
                const b = self.lex.next();
                if (b.kind == .eof or (b.kind == .punct and std.mem.eql(u8, b.text, "]"))) break;
            }
        }
        _ = self.lex.next(); // the ';'
    }

    fn enum_(self: *Parser) !schema.Enum {
        const name = try self.dupe(self.lex.next().text);
        try self.expect_punct("{");
        var values: std.ArrayList(schema.EnumValue) = .empty;
        while (true) {
            const t = self.lex.next();
            if (t.kind == .eof) return error.ProtoSyntax;
            if (t.kind == .punct and std.mem.eql(u8, t.text, "}")) break;
            if (t.kind == .punct and std.mem.eql(u8, t.text, ";")) continue;
            if (is_kw(t, "option") or is_kw(t, "reserved")) {
                self.skip_stmt();
                continue;
            }
            const vname = try self.dupe(t.text);
            try self.expect_punct("=");
            const num = std.fmt.parseInt(i32, self.lex.next().text, 0) catch return error.ProtoSyntax;
            self.skip_field_tail();
            try values.append(self.a, .{ .name = vname, .number = num });
        }
        return .{ .name = name, .values = try values.toOwnedSlice(self.a) };
    }

    fn service(self: *Parser) !schema.Service {
        const name = try self.dupe(self.lex.next().text);
        try self.expect_punct("{");
        var methods: std.ArrayList(schema.Method) = .empty;
        while (true) {
            const t = self.lex.next();
            if (t.kind == .eof) return error.ProtoSyntax;
            if (t.kind == .punct and std.mem.eql(u8, t.text, "}")) break;
            if (t.kind == .punct and std.mem.eql(u8, t.text, ";")) continue;
            if (is_kw(t, "rpc")) {
                try methods.append(self.a, try self.rpc());
            } else self.skip_stmt();
        }
        return .{ .name = name, .methods = try methods.toOwnedSlice(self.a) };
    }

    fn rpc(self: *Parser) !schema.Method {
        const name = try self.dupe(self.lex.next().text);
        const in = try self.stream_type();
        const ret = self.lex.next(); // "returns"
        if (!is_kw(ret, "returns")) return error.ProtoSyntax;
        const out = try self.stream_type();
        // method body: either ';' or '{ options }'
        const t = self.lex.next();
        if (t.kind == .punct and std.mem.eql(u8, t.text, "{")) self.skip_block();
        return .{
            .name = name,
            .input = in.type,
            .output = out.type,
            .client_streaming = in.streaming,
            .server_streaming = out.streaming,
        };
    }

    // Parses `( [stream] Type )` into the type name and whether it streams.
    fn stream_type(self: *Parser) !struct { type: []const u8, streaming: bool } {
        try self.expect_punct("(");
        var t = self.lex.next();
        var streaming = false;
        if (is_kw(t, "stream")) {
            streaming = true;
            t = self.lex.next();
        }
        const name = try self.dupe(t.text);
        try self.expect_punct(")");
        return .{ .type = name, .streaming = streaming };
    }
};

const testing = std.testing;

test "parse a Greeter service" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\syntax = "proto3";
        \\package helloworld;
        \\// the request
        \\message HelloRequest { string name = 1; }
        \\message HelloReply { string message = 1; }
        \\service Greeter {
        \\  rpc SayHello (HelloRequest) returns (HelloReply);
        \\}
    ;
    const s = try parse(arena.allocator(), src);
    try testing.expectEqualStrings("helloworld", s.package);
    try testing.expectEqual(@as(usize, 2), s.messages.len);
    try testing.expectEqual(@as(usize, 1), s.services.len);
    try testing.expectEqualStrings("Greeter", s.services[0].name);
    try testing.expectEqual(@as(usize, 1), s.services[0].methods.len);
    const m = s.services[0].methods[0];
    try testing.expectEqualStrings("SayHello", m.name);
    try testing.expectEqualStrings("HelloRequest", m.input);
    try testing.expectEqualStrings("HelloReply", m.output);
    try testing.expect(!m.client_streaming and !m.server_streaming);
    const req = s.find_message("HelloRequest").?;
    try testing.expectEqual(@as(usize, 1), req.fields.len);
    try testing.expectEqualStrings("name", req.fields[0].name);
    try testing.expectEqual(schema.Scalar.string, req.fields[0].type.scalar);
}

test "parse nested messages, enum, repeated, map, oneof, streaming" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\syntax = "proto3";
        \\message Order {
        \\  enum Status { NEW = 0; PAID = 1; }
        \\  message Line { string sku = 1; int32 qty = 2 [deprecated = true]; }
        \\  repeated Line lines = 1;
        \\  map<string, int64> totals = 2;
        \\  Status status = 3;
        \\  oneof payment { string card = 4; string cash = 5; }
        \\}
        \\service Store {
        \\  rpc Watch (stream Order) returns (stream Order);
        \\}
    ;
    const s = try parse(arena.allocator(), src);
    const order = s.find_message("Order").?;
    try testing.expectEqual(@as(usize, 5), order.fields.len); // lines, totals, status, card, cash
    try testing.expectEqual(schema.Label.repeated, order.fields[0].label);
    try testing.expect(order.fields[1].type == .map);
    try testing.expectEqualStrings("Status", order.fields[2].type.named);
    try testing.expect(s.find_message("Line") != null); // nested
    try testing.expect(s.find_enum("Status") != null);
    const m = s.services[0].methods[0];
    try testing.expect(m.client_streaming and m.server_streaming);
}
