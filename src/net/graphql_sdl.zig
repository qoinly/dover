const std = @import("std");
const schema = @import("graphql_schema.zig");

const Schema = schema.Schema;
const Type = schema.Type;
const Field = schema.Field;
const InputValue = schema.InputValue;
const EnumValue = schema.EnumValue;
const TypeRef = schema.TypeRef;
const Kind = schema.Kind;

// Parse a GraphQL schema from a local file, for endpoints that have introspection disabled. Accepts
// either SDL (`type Query { ... }`) or the JSON result of an introspection query: the same shape the
// live introspection path produces, so autocomplete + the docs explorer work identically. The
// discriminator is "does it parse as JSON": introspection results are JSON, SDL is not.
pub fn parse_schema_source(a: std.mem.Allocator, src: []const u8) !Schema {
    if (looks_like_json(src)) return schema.parse_introspection(a, src);
    return parse_sdl(a, src);
}

fn looks_like_json(src: []const u8) bool {
    const t = std.mem.trimStart(u8, src, " \t\r\n\u{feff}");
    return t.len > 0 and t[0] == '{';
}

// A GraphQL SDL document is a sequence of type-system definitions. We build the same named-type table
// the introspection parser produces: objects/interfaces with fields+args, inputs, enums, unions,
// scalars. `possible` mirrors introspection: an object/interface carries the interfaces it implements;
// a union carries its members; and a second pass fills each interface's implementers.

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    const Tag = enum { name, string, punct, eof };
    const Token = struct { tag: Tag, text: []const u8, punct: u8 = 0 };

    fn skip_ignored(l: *Lexer) void {
        while (l.pos < l.src.len) {
            const c = l.src[l.pos];
            switch (c) {
                ' ', '\t', '\r', '\n', ',' => l.pos += 1,
                0xef => { // possible UTF-8 BOM
                    if (l.pos + 3 <= l.src.len and l.src[l.pos + 1] == 0xbb and l.src[l.pos + 2] == 0xbf) {
                        l.pos += 3;
                    } else return;
                },
                '#' => while (l.pos < l.src.len and l.src[l.pos] != '\n') : (l.pos += 1) {},
                else => return,
            }
        }
    }

    fn peek(l: *Lexer) Token {
        var save = l.*;
        const t = save.next();
        return t;
    }

    fn next(l: *Lexer) Token {
        l.skip_ignored();
        if (l.pos >= l.src.len) return .{ .tag = .eof, .text = "" };
        const c = l.src[l.pos];
        if (c == '"') return l.lex_string();
        if (is_name_start(c)) return l.lex_name();
        l.pos += 1;
        return .{ .tag = .punct, .text = l.src[l.pos - 1 .. l.pos], .punct = c };
    }

    fn lex_name(l: *Lexer) Token {
        const start = l.pos;
        while (l.pos < l.src.len and is_name_cont(l.src[l.pos])) l.pos += 1;
        return .{ .tag = .name, .text = l.src[start..l.pos] };
    }

    // A description string: block `"""..."""` or regular `"..."`. Returns the inner text (block strings
    // keep their raw body; a light trim is applied by the caller). Escapes inside regular strings are
    // left as-is: descriptions are display-only.
    fn lex_string(l: *Lexer) Token {
        if (l.pos + 3 <= l.src.len and std.mem.eql(u8, l.src[l.pos .. l.pos + 3], "\"\"\"")) {
            l.pos += 3;
            const start = l.pos;
            while (l.pos + 3 <= l.src.len and !std.mem.eql(u8, l.src[l.pos .. l.pos + 3], "\"\"\"")) l.pos += 1;
            const body = l.src[start..l.pos];
            l.pos = @min(l.pos + 3, l.src.len);
            return .{ .tag = .string, .text = body };
        }
        l.pos += 1;
        const start = l.pos;
        while (l.pos < l.src.len and l.src[l.pos] != '"' and l.src[l.pos] != '\n') {
            if (l.src[l.pos] == '\\' and l.pos + 1 < l.src.len) l.pos += 1;
            l.pos += 1;
        }
        const body = l.src[start..l.pos];
        if (l.pos < l.src.len and l.src[l.pos] == '"') l.pos += 1;
        return .{ .tag = .string, .text = body };
    }
};

fn is_name_start(c: u8) bool {
    return c == '_' or (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z');
}
fn is_name_cont(c: u8) bool {
    return is_name_start(c) or (c >= '0' and c <= '9');
}

const Parser = struct {
    lex: Lexer,
    a: std.mem.Allocator,
    types: std.ArrayList(Type) = .empty,
    query_type: []const u8 = "",
    mutation_type: []const u8 = "",
    subscription_type: []const u8 = "",

    fn eat(p: *Parser) Lexer.Token {
        return p.lex.next();
    }
    fn peek(p: *Parser) Lexer.Token {
        return p.lex.peek();
    }
    fn is_punct(t: Lexer.Token, c: u8) bool {
        return t.tag == .punct and t.punct == c;
    }
    fn is_kw(t: Lexer.Token, kw: []const u8) bool {
        return t.tag == .name and std.mem.eql(u8, t.text, kw);
    }
    // Consume a punctuation token if it's next; report whether it was there.
    fn accept_punct(p: *Parser, c: u8) bool {
        if (is_punct(p.peek(), c)) {
            _ = p.eat();
            return true;
        }
        return false;
    }

    fn run(p: *Parser) !void {
        while (true) {
            var desc: []const u8 = "";
            var t = p.peek();
            if (t.tag == .string) {
                desc = trim_desc(p.eat().text);
                t = p.peek();
            }
            if (t.tag == .eof) break;
            if (t.tag != .name) { // stray punctuation: resync
                _ = p.eat();
                continue;
            }
            if (is_kw(t, "extend")) {
                _ = p.eat();
                try p.definition(trim_desc(""), true);
            } else {
                try p.definition(desc, false);
            }
        }
    }

    fn definition(p: *Parser, desc: []const u8, extend: bool) !void {
        const kw = p.eat();
        if (is_kw(kw, "schema")) return p.schema_block();
        if (is_kw(kw, "type")) return p.object_like(.object, desc, extend);
        if (is_kw(kw, "interface")) return p.object_like(.interface, desc, extend);
        if (is_kw(kw, "input")) return p.input_object(desc, extend);
        if (is_kw(kw, "enum")) return p.enum_def(desc, extend);
        if (is_kw(kw, "union")) return p.union_def(desc, extend);
        if (is_kw(kw, "scalar")) return p.scalar_def(desc);
        if (is_kw(kw, "directive")) return p.skip_directive_def();
        // Unknown keyword: skip its name so run() advances.
    }

    fn schema_block(p: *Parser) !void {
        p.skip_directives();
        if (!p.accept_punct('{')) return;
        while (true) {
            const t = p.peek();
            if (t.tag == .eof or is_punct(t, '}')) break;
            const op = p.eat();
            if (!p.accept_punct(':')) continue;
            const name = p.eat();
            if (op.tag != .name or name.tag != .name) continue;
            if (std.mem.eql(u8, op.text, "query")) p.query_type = name.text //
            else if (std.mem.eql(u8, op.text, "mutation")) p.mutation_type = name.text //
            else if (std.mem.eql(u8, op.text, "subscription")) p.subscription_type = name.text;
        }
        _ = p.accept_punct('}');
    }

    fn object_like(p: *Parser, kind: Kind, desc: []const u8, extend: bool) !void {
        const name_tok = p.eat();
        if (name_tok.tag != .name) return;
        var implements: std.ArrayList([]const u8) = .empty;
        if (is_kw(p.peek(), "implements")) {
            _ = p.eat();
            _ = p.accept_punct('&'); // optional leading &
            while (true) {
                const it = p.peek();
                if (it.tag != .name) break;
                _ = p.eat();
                try implements.append(p.a, it.text);
                if (!p.accept_punct('&')) break;
            }
        }
        p.skip_directives();
        var fields: std.ArrayList(Field) = .empty;
        if (p.accept_punct('{')) {
            while (true) {
                const t = p.peek();
                if (t.tag == .eof or is_punct(t, '}')) break;
                if (try p.field_def()) |fl| try fields.append(p.a, fl);
            }
            _ = p.accept_punct('}');
        }
        try p.merge_type(.{
            .kind = kind,
            .name = name_tok.text,
            .description = desc,
            .fields = try fields.toOwnedSlice(p.a),
            .possible = try implements.toOwnedSlice(p.a),
        }, extend);
    }

    fn field_def(p: *Parser) !?Field {
        var desc: []const u8 = "";
        if (p.peek().tag == .string) desc = trim_desc(p.eat().text);
        const name = p.eat();
        if (name.tag != .name) return null;
        var args: std.ArrayList(InputValue) = .empty;
        if (p.accept_punct('(')) {
            while (true) {
                const t = p.peek();
                if (t.tag == .eof or is_punct(t, ')')) break;
                if (try p.input_value_def()) |iv| try args.append(p.a, iv) else _ = p.eat();
            }
            _ = p.accept_punct(')');
        }
        _ = p.accept_punct(':');
        const ty = p.type_ref();
        const dep = p.take_directives_deprecated();
        return .{
            .name = name.text,
            .description = desc,
            .args = try args.toOwnedSlice(p.a),
            .type = ty,
            .deprecated = dep,
        };
    }

    fn input_value_def(p: *Parser) !?InputValue {
        var desc: []const u8 = "";
        if (p.peek().tag == .string) desc = trim_desc(p.eat().text);
        const name = p.eat();
        if (name.tag != .name) return null;
        if (!p.accept_punct(':')) return null;
        const ty = p.type_ref();
        var default: []const u8 = "";
        if (p.accept_punct('=')) default = p.value_raw();
        _ = p.take_directives_deprecated();
        return .{ .name = name.text, .description = desc, .type = ty, .default_value = default };
    }

    fn input_object(p: *Parser, desc: []const u8, extend: bool) !void {
        const name = p.eat();
        if (name.tag != .name) return;
        p.skip_directives();
        var inputs: std.ArrayList(InputValue) = .empty;
        if (p.accept_punct('{')) {
            while (true) {
                const t = p.peek();
                if (t.tag == .eof or is_punct(t, '}')) break;
                if (try p.input_value_def()) |iv| try inputs.append(p.a, iv) else _ = p.eat();
            }
            _ = p.accept_punct('}');
        }
        try p.merge_type(.{
            .kind = .input_object,
            .name = name.text,
            .description = desc,
            .input_fields = try inputs.toOwnedSlice(p.a),
        }, extend);
    }

    fn enum_def(p: *Parser, desc: []const u8, extend: bool) !void {
        const name = p.eat();
        if (name.tag != .name) return;
        p.skip_directives();
        var vals: std.ArrayList(EnumValue) = .empty;
        if (p.accept_punct('{')) {
            while (true) {
                const t = p.peek();
                if (t.tag == .eof or is_punct(t, '}')) break;
                var vdesc: []const u8 = "";
                if (t.tag == .string) vdesc = trim_desc(p.eat().text);
                const v = p.eat();
                if (v.tag != .name) continue;
                const dep = p.take_directives_deprecated();
                try vals.append(p.a, .{ .name = v.text, .description = vdesc, .deprecated = dep });
            }
            _ = p.accept_punct('}');
        }
        try p.merge_type(.{
            .kind = .@"enum",
            .name = name.text,
            .description = desc,
            .enum_values = try vals.toOwnedSlice(p.a),
        }, extend);
    }

    fn union_def(p: *Parser, desc: []const u8, extend: bool) !void {
        const name = p.eat();
        if (name.tag != .name) return;
        p.skip_directives();
        var members: std.ArrayList([]const u8) = .empty;
        if (p.accept_punct('=')) {
            _ = p.accept_punct('|'); // optional leading |
            while (true) {
                const m = p.peek();
                if (m.tag != .name) break;
                _ = p.eat();
                try members.append(p.a, m.text);
                if (!p.accept_punct('|')) break;
            }
        }
        try p.merge_type(.{
            .kind = .@"union",
            .name = name.text,
            .description = desc,
            .possible = try members.toOwnedSlice(p.a),
        }, extend);
    }

    fn scalar_def(p: *Parser, desc: []const u8) !void {
        const name = p.eat();
        if (name.tag != .name) return;
        p.skip_directives();
        try p.merge_type(.{ .kind = .scalar, .name = name.text, .description = desc }, false);
    }

    // `directive @name(args)? repeatable? on Loc (| Loc)*`: consumed, not modeled.
    fn skip_directive_def(p: *Parser) !void {
        _ = p.accept_punct('@');
        _ = p.eat(); // name
        if (is_punct(p.peek(), '(')) p.skip_balanced('(', ')');
        if (is_kw(p.peek(), "repeatable")) _ = p.eat();
        if (is_kw(p.peek(), "on")) {
            _ = p.eat();
            _ = p.accept_punct('|');
            while (true) {
                if (p.peek().tag != .name) break;
                _ = p.eat();
                if (!p.accept_punct('|')) break;
            }
        }
    }

    // A type reference: `Name`, `[Type]`, with trailing `!` for NON_NULL, nested arbitrarily.
    fn type_ref(p: *Parser) TypeRef {
        var ref: TypeRef = blk: {
            if (p.accept_punct('[')) {
                const inner = p.a.create(TypeRef) catch return .{};
                inner.* = p.type_ref();
                _ = p.accept_punct(']');
                break :blk .{ .kind = .list, .of_type = inner };
            }
            const n = p.eat();
            if (n.tag != .name) break :blk .{};
            break :blk .{ .kind = .unknown, .name = n.text };
        };
        if (p.accept_punct('!')) {
            const inner = p.a.create(TypeRef) catch return ref;
            inner.* = ref;
            ref = .{ .kind = .non_null, .of_type = inner };
        }
        return ref;
    }

    // Consume a value after `=` and return its raw text (for a default). Handles scalars, lists, and
    // objects (balanced). Best-effort: enough for the docs default-value display.
    fn value_raw(p: *Parser) []const u8 {
        p.lex.skip_ignored();
        const vstart = p.lex.pos;
        const t = p.peek();
        if (is_punct(t, '[')) {
            p.skip_balanced('[', ']');
        } else if (is_punct(t, '{')) {
            p.skip_balanced('{', '}');
        } else if (t.tag == .string) {
            _ = p.eat();
        } else {
            // A number or bareword (enum/true/false/null): the lexer splits numbers into single-char
            // punct tokens, so scan the raw bytes to the next value delimiter instead.
            while (p.lex.pos < p.lex.src.len) : (p.lex.pos += 1) switch (p.lex.src[p.lex.pos]) {
                ',', ')', '}', ']', ' ', '\t', '\r', '\n', '#', '@' => break,
                else => {},
            };
        }
        return std.mem.trim(u8, p.lex.src[vstart..p.lex.pos], " \t\r\n,");
    }

    fn skip_balanced(p: *Parser, open: u8, close: u8) void {
        if (!p.accept_punct(open)) return;
        var depth: usize = 1;
        while (depth > 0) {
            const t = p.eat();
            if (t.tag == .eof) return;
            if (is_punct(t, open)) depth += 1 //
            else if (is_punct(t, close)) depth -= 1;
        }
    }

    fn skip_directives(p: *Parser) void {
        _ = p.take_directives_deprecated();
    }

    // Consume a run of `@name(args)?` directives, returning whether `@deprecated` was among them.
    fn take_directives_deprecated(p: *Parser) bool {
        var deprecated = false;
        while (is_punct(p.peek(), '@')) {
            _ = p.eat();
            const name = p.eat();
            if (name.tag == .name and std.mem.eql(u8, name.text, "deprecated")) deprecated = true;
            if (is_punct(p.peek(), '(')) p.skip_balanced('(', ')');
        }
        return deprecated;
    }

    // Add a type, or merge into an existing one (for `extend` and repeated definitions).
    fn merge_type(p: *Parser, ty: Type, extend: bool) !void {
        if (extend or find_existing(p.types.items, ty.name) != null) {
            if (find_existing(p.types.items, ty.name)) |dst| {
                if (ty.fields.len > 0) dst.fields = try cat(p.a, Field, dst.fields, ty.fields);
                if (ty.input_fields.len > 0) dst.input_fields = try cat(p.a, InputValue, dst.input_fields, ty.input_fields);
                if (ty.enum_values.len > 0) dst.enum_values = try cat(p.a, EnumValue, dst.enum_values, ty.enum_values);
                if (ty.possible.len > 0) dst.possible = try cat(p.a, []const u8, dst.possible, ty.possible);
                if (dst.kind == .unknown) dst.kind = ty.kind;
                if (dst.description.len == 0) dst.description = ty.description;
                return;
            }
        }
        try p.types.append(p.a, ty);
    }
};

fn find_existing(types: []Type, name: []const u8) ?*Type {
    for (types) |*t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

fn cat(a: std.mem.Allocator, comptime T: type, x: []const T, y: []const T) ![]const T {
    const out = try a.alloc(T, x.len + y.len);
    @memcpy(out[0..x.len], x);
    @memcpy(out[x.len..], y);
    return out;
}

// Block strings arrive with surrounding whitespace/newlines; trim to a single readable line-ish blob.
fn trim_desc(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn parse_sdl(a: std.mem.Allocator, src: []const u8) !Schema {
    var p: Parser = .{ .lex = .{ .src = src }, .a = a };
    try p.run();

    // Default operation roots when no explicit `schema {}` block named them.
    if (p.query_type.len == 0 and has_type(p.types.items, "Query")) p.query_type = "Query";
    if (p.mutation_type.len == 0 and has_type(p.types.items, "Mutation")) p.mutation_type = "Mutation";
    if (p.subscription_type.len == 0 and has_type(p.types.items, "Subscription")) p.subscription_type = "Subscription";

    const types = try p.types.toOwnedSlice(a);
    try fill_implementers(a, types);
    if (types.len == 0) return error.NoSchema;
    return .{
        .query_type = p.query_type,
        .mutation_type = p.mutation_type,
        .subscription_type = p.subscription_type,
        .types = types,
    };
}

fn has_type(types: []const Type, name: []const u8) bool {
    for (types) |t| if (std.mem.eql(u8, t.name, name)) return true;
    return false;
}

// Introspection reports, on each interface, the object/interface types that implement it (`possible`).
// SDL states the reverse (each object lists the interfaces it implements), so invert it in a pass.
fn fill_implementers(a: std.mem.Allocator, types: []Type) !void {
    for (types) |*iface| {
        if (iface.kind != .interface) continue;
        var impls: std.ArrayList([]const u8) = .empty;
        for (types) |*obj| {
            if (obj.kind != .object and obj.kind != .interface) continue;
            for (obj.possible) |i| {
                if (std.mem.eql(u8, i, iface.name)) {
                    try impls.append(a, obj.name);
                    break;
                }
            }
        }
        if (impls.items.len > 0) iface.possible = try impls.toOwnedSlice(a);
    }
}

const testing = std.testing;

const sdl_fixture =
    \\# A country lookup API.
    \\schema { query: Query }
    \\
    \\"""The root query."""
    \\type Query {
    \\  "one country by code"
    \\  country(code: ID!): Country
    \\  countries(filter: Filter = {}): [Country!]!
    \\  continent: Continent
    \\}
    \\
    \\type Country implements Node {
    \\  name: String!
    \\  capital: String
    \\  old: String @deprecated(reason: "use name")
    \\}
    \\
    \\interface Node { id: ID! }
    \\
    \\input Filter { code: String, limit: Int = 10 }
    \\
    \\enum Continent { AF AS "Europe" EU }
    \\
    \\union SearchResult = Country | Continent
    \\
    \\scalar DateTime
;

test "parse_sdl: roots, object, args, type wrappers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try parse_schema_source(a, sdl_fixture);
    try testing.expectEqualStrings("Query", s.query_type);
    try testing.expectEqualStrings("", s.mutation_type);

    const q = s.root(.query).?;
    try testing.expectEqual(Kind.object, q.kind);
    try testing.expectEqual(@as(usize, 3), q.fields.len);
    try testing.expectEqualStrings("country", q.fields[0].name);
    try testing.expectEqualStrings("one country by code", q.fields[0].description);
    try testing.expectEqual(@as(usize, 1), q.fields[0].args.len);
    try testing.expectEqualStrings("code", q.fields[0].args[0].name);
    try testing.expectEqualStrings("Country", q.fields[0].type.named());
    // countries: [Country!]!
    try testing.expectEqualStrings("[Country!]!", q.fields[1].type.display(a));
    try testing.expectEqualStrings("Country", q.fields[1].type.named());
}

test "parse_sdl: interface, input, enum, union, scalar, deprecated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try parse_schema_source(a, sdl_fixture);

    const country = s.find("Country").?;
    try testing.expectEqual(@as(usize, 3), country.fields.len);
    try testing.expect(country.fields[2].deprecated); // old @deprecated
    // Country implements Node, so `possible` carries the interface.
    try testing.expectEqual(@as(usize, 1), country.possible.len);
    try testing.expectEqualStrings("Node", country.possible[0]);

    const node = s.find("Node").?;
    try testing.expectEqual(Kind.interface, node.kind);
    // Inverted implementers: Country implements Node.
    try testing.expectEqual(@as(usize, 1), node.possible.len);
    try testing.expectEqualStrings("Country", node.possible[0]);

    const filter = s.find("Filter").?;
    try testing.expectEqual(Kind.input_object, filter.kind);
    try testing.expectEqual(@as(usize, 2), filter.input_fields.len);
    try testing.expectEqualStrings("limit", filter.input_fields[1].name);
    try testing.expectEqualStrings("10", filter.input_fields[1].default_value);

    const cont = s.find("Continent").?;
    try testing.expectEqual(Kind.@"enum", cont.kind);
    try testing.expectEqual(@as(usize, 3), cont.enum_values.len);
    try testing.expectEqualStrings("EU", cont.enum_values[2].name);
    try testing.expectEqualStrings("Europe", cont.enum_values[2].description);

    const sr = s.find("SearchResult").?;
    try testing.expectEqual(Kind.@"union", sr.kind);
    try testing.expectEqual(@as(usize, 2), sr.possible.len);
    try testing.expectEqualStrings("Country", sr.possible[0]);

    const dt = s.find("DateTime").?;
    try testing.expectEqual(Kind.scalar, dt.kind);
}

test "parse_sdl: default roots without schema block, and extend" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\type Query { a: String }
        \\extend type Query { b: Int }
        \\type Mutation { go: Boolean }
    ;
    const s = try parse_schema_source(a, src);
    try testing.expectEqualStrings("Query", s.query_type);
    try testing.expectEqualStrings("Mutation", s.mutation_type);
    const q = s.root(.query).?;
    try testing.expectEqual(@as(usize, 2), q.fields.len); // a + extended b
    try testing.expectEqualStrings("b", q.fields[1].name);
}

test "parse_schema_source: JSON introspection routes to the JSON parser" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = "{\"data\":{\"__schema\":{\"queryType\":{\"name\":\"Q\"},\"types\":[{\"kind\":\"OBJECT\",\"name\":\"Q\",\"fields\":[]}]}}}";
    const s = try parse_schema_source(a, json);
    try testing.expectEqualStrings("Q", s.query_type);
}

test "parse_sdl: empty document errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.NoSchema, parse_schema_source(arena.allocator(), "# just a comment\n"));
}
