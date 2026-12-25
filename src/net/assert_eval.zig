const std = @import("std");
const model = @import("../model/root.zig");
const RR = model.ResponseRecord;

// Native evaluation of declarative assertions against a response. No JS engine: each enabled row's
// `expr` is resolved over the response (status / responseTime / size / headers / JSON body path),
// then compared with `op`/`value`. Values are stored as text and coerced per operator + target
// type. Results are the same ResponseRecord.TestResult the Tests tab renders for scripts.
//
// expr grammar (LHS): res.status | res.responseTime | res.size | res.headers.<Name> |
//   res.header.<Name> | res.body | res.body.<path>   where <path> is dotted keys + [n] indices.

pub fn eval(arena: std.mem.Allocator, assertions: []const model.Assert, rec: *const RR) ![]RR.TestResult {
    var out: std.ArrayList(RR.TestResult) = .empty;
    var body = BodyCache{ .rec = rec, .arena = arena };
    for (assertions) |a| {
        if (std.mem.trim(u8, a.expr, " \t").len == 0) continue; // incomplete row, not yet an assertion
        const name = render_name(arena, a);
        if (!a.enabled) {
            try out.append(arena, .{ .name = name, .passed = false, .skipped = true, .stage = STAGE });
            continue;
        }
        const actual = resolve(a.expr, rec, &body);
        const passed = check(a.op, actual, a.value) orelse {
            try out.append(arena, .{ .name = name, .passed = false, .stage = STAGE, .err = try std.fmt.allocPrint(arena, "unsupported operator '{s}'", .{a.op}) });
            continue;
        };
        const err = if (passed) "" else try std.fmt.allocPrint(arena, "expected {s}, got {s}", .{ name, render_val(arena, actual) });
        try out.append(arena, .{ .name = name, .passed = passed, .stage = STAGE, .err = err });
    }
    return out.toOwnedSlice(arena);
}

const STAGE = "Assert";

// The operator vocabulary, in dropdown order (ids match check() above). Exposed for the Assert
// editor's operator picker. `label` is the human phrasing shown next to the id.
pub const op_ids = [_][]const u8{
    "eq",         "neq",         "gt",         "gte",         "lt",       "lte",
    "contains",   "notContains", "startsWith", "endsWith",    "length",   "isEmpty",
    "isNotEmpty", "isNull",      "isDefined",  "isUndefined", "isNumber", "isString",
    "isBoolean",  "isArray",
};

pub fn label_of(op: []const u8) []const u8 {
    return op_label(op);
}

const Val = union(enum) {
    missing, // expr did not resolve (path absent, body not JSON, unknown expr)
    num: f64,
    str: []const u8,
    boolean: bool,
    nul, // JSON null
    arr: []const std.json.Value,
    obj: std.json.ObjectMap,
};

const BodyCache = struct {
    rec: *const RR,
    arena: std.mem.Allocator,
    tried: bool = false,
    parsed: ?std.json.Value = null,

    fn value(self: *BodyCache) ?std.json.Value {
        if (!self.tried) {
            self.tried = true;
            self.parsed = std.json.parseFromSliceLeaky(std.json.Value, self.arena, self.rec.body_text, .{}) catch null;
        }
        return self.parsed;
    }
};

fn resolve(expr: []const u8, rec: *const RR, body: *BodyCache) Val {
    const eql = std.mem.eql;
    if (eql(u8, expr, "res.status")) return .{ .num = @floatFromInt(rec.status_code) };
    if (eql(u8, expr, "res.responseTime")) return .{ .num = @floatFromInt(rec.duration_ms) };
    if (eql(u8, expr, "res.size")) return .{ .num = @floatFromInt(rec.size_bytes) };
    if (strip(expr, "res.headers.")) |name| return header_val(rec, name);
    if (strip(expr, "res.header.")) |name| return header_val(rec, name);
    if (eql(u8, expr, "res.body")) {
        if (body.value()) |v| return from_json(v);
        return .{ .str = rec.body_text }; // non-JSON body: the raw text
    }
    if (strip(expr, "res.body.")) |path| {
        const root = body.value() orelse return .missing;
        const node = navigate(root, path) orelse return .missing;
        return from_json(node);
    }
    return .missing;
}

fn strip(s: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else null;
}

fn header_val(rec: *const RR, name: []const u8) Val {
    for (rec.headers) |h| if (std.ascii.eqlIgnoreCase(h.key, name)) return .{ .str = h.value };
    return .missing;
}

fn from_json(v: std.json.Value) Val {
    return switch (v) {
        .null => .nul,
        .bool => |b| .{ .boolean = b },
        .integer => |i| .{ .num = @floatFromInt(i) },
        .float => |f| .{ .num = f },
        .number_string => |s| .{ .num = std.fmt.parseFloat(f64, s) catch return .{ .str = s } },
        .string => |s| .{ .str = s },
        .array => |a| .{ .arr = a.items },
        .object => |o| .{ .obj = o },
    };
}

// Walk a dotted path with optional [n] array indices, e.g. `items[0].name`.
pub fn navigate(root: std.json.Value, path: []const u8) ?std.json.Value {
    var cur = root;
    var it = std.mem.tokenizeScalar(u8, path, '.');
    while (it.next()) |seg| {
        const br = std.mem.indexOfScalar(u8, seg, '[');
        const key = if (br) |b| seg[0..b] else seg;
        if (key.len > 0) {
            if (cur != .object) return null;
            cur = cur.object.get(key) orelse return null;
        }
        var rest = if (br) |b| seg[b..] else "";
        while (rest.len > 0 and rest[0] == '[') {
            const close = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
            const idx = std.fmt.parseInt(usize, rest[1..close], 10) catch return null;
            if (cur != .array) return null;
            if (idx >= cur.array.items.len) return null;
            cur = cur.array.items[idx];
            rest = rest[close + 1 ..];
        }
    }
    return cur;
}

// Returns pass/fail, or null when the operator is unknown.
fn check(op: []const u8, actual: Val, expected: []const u8) ?bool {
    const eql = std.mem.eql;
    if (eql(u8, op, "eq")) return val_eq(actual, expected);
    if (eql(u8, op, "neq")) return !val_eq(actual, expected);
    if (eql(u8, op, "gt")) return num_cmp(actual, expected, .gt);
    if (eql(u8, op, "gte")) return num_cmp(actual, expected, .gte);
    if (eql(u8, op, "lt")) return num_cmp(actual, expected, .lt);
    if (eql(u8, op, "lte")) return num_cmp(actual, expected, .lte);
    if (eql(u8, op, "contains")) return val_contains(actual, expected);
    if (eql(u8, op, "notContains")) return !val_contains(actual, expected);
    if (eql(u8, op, "startsWith")) return switch (actual) {
        .str => |s| std.mem.startsWith(u8, s, expected),
        else => false,
    };
    if (eql(u8, op, "endsWith")) return switch (actual) {
        .str => |s| std.mem.endsWith(u8, s, expected),
        else => false,
    };
    if (eql(u8, op, "length")) {
        const want = std.fmt.parseInt(usize, expected, 10) catch return false;
        return (len_of(actual) orelse return false) == want;
    }
    if (eql(u8, op, "isEmpty")) return is_empty(actual);
    if (eql(u8, op, "isNotEmpty")) return switch (actual) {
        .missing => false,
        else => !is_empty(actual),
    };
    if (eql(u8, op, "isNull")) return actual == .nul;
    if (eql(u8, op, "isDefined")) return actual != .missing;
    if (eql(u8, op, "isUndefined")) return actual == .missing;
    if (eql(u8, op, "isNumber")) return actual == .num;
    if (eql(u8, op, "isString")) return actual == .str;
    if (eql(u8, op, "isBoolean")) return actual == .boolean;
    if (eql(u8, op, "isArray")) return actual == .arr;
    return null;
}

fn val_eq(actual: Val, expected: []const u8) bool {
    return switch (actual) {
        .num => |n| if (std.fmt.parseFloat(f64, expected)) |e| n == e else |_| false,
        .str => |s| std.mem.eql(u8, s, expected),
        .boolean => |b| if (parse_bool(expected)) |e| b == e else false,
        .nul => std.mem.eql(u8, expected, "null"),
        .missing, .arr, .obj => false,
    };
}

const Cmp = enum { gt, gte, lt, lte };
fn num_cmp(actual: Val, expected: []const u8, cmp: Cmp) bool {
    const a = as_num(actual) orelse return false;
    const e = std.fmt.parseFloat(f64, expected) catch return false;
    return switch (cmp) {
        .gt => a > e,
        .gte => a >= e,
        .lt => a < e,
        .lte => a <= e,
    };
}

fn val_contains(actual: Val, expected: []const u8) bool {
    return switch (actual) {
        .str => |s| std.mem.indexOf(u8, s, expected) != null,
        .arr => |items| for (items) |it| {
            if (json_eq_str(it, expected)) break true;
        } else false,
        .obj => |o| o.contains(expected),
        else => false,
    };
}

// Compare a JSON array element to the expected text (numbers coerced, strings exact).
fn json_eq_str(v: std.json.Value, expected: []const u8) bool {
    return switch (from_json(v)) {
        .str => |s| std.mem.eql(u8, s, expected),
        .num => |n| if (std.fmt.parseFloat(f64, expected)) |e| n == e else |_| false,
        .boolean => |b| if (parse_bool(expected)) |e| b == e else false,
        .nul => std.mem.eql(u8, expected, "null"),
        else => false,
    };
}

fn is_empty(actual: Val) bool {
    return switch (actual) {
        .str => |s| s.len == 0,
        .arr => |a| a.len == 0,
        .obj => |o| o.count() == 0,
        .nul => true,
        else => false,
    };
}

fn len_of(actual: Val) ?usize {
    return switch (actual) {
        .str => |s| s.len,
        .arr => |a| a.len,
        .obj => |o| o.count(),
        else => null,
    };
}

fn as_num(actual: Val) ?f64 {
    return switch (actual) {
        .num => |n| n,
        .str => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn parse_bool(s: []const u8) ?bool {
    if (std.mem.eql(u8, s, "true")) return true;
    if (std.mem.eql(u8, s, "false")) return false;
    return null;
}

fn render_name(arena: std.mem.Allocator, a: model.Assert) []const u8 {
    const label = op_label(a.op);
    if (needs_value(a.op)) return std.fmt.allocPrint(arena, "{s} {s} {s}", .{ a.expr, label, a.value }) catch a.expr;
    return std.fmt.allocPrint(arena, "{s} {s}", .{ a.expr, label }) catch a.expr;
}

fn render_val(arena: std.mem.Allocator, v: Val) []const u8 {
    return switch (v) {
        .missing => "undefined",
        .nul => "null",
        .boolean => |b| if (b) "true" else "false",
        .str => |s| std.fmt.allocPrint(arena, "\"{s}\"", .{s}) catch s,
        .num => |n| if (n == @floor(n) and @abs(n) < 1e15)
            std.fmt.allocPrint(arena, "{d}", .{@as(i64, @intFromFloat(n))}) catch "?"
        else
            std.fmt.allocPrint(arena, "{d}", .{n}) catch "?",
        .arr => |a| std.fmt.allocPrint(arena, "[{d} items]", .{a.len}) catch "[array]",
        .obj => |o| std.fmt.allocPrint(arena, "{{{d} keys}}", .{o.count()}) catch "{object}",
    };
}

fn needs_value(op: []const u8) bool {
    const set = [_][]const u8{ "eq", "neq", "gt", "gte", "lt", "lte", "contains", "notContains", "startsWith", "endsWith", "length" };
    for (set) |o| if (std.mem.eql(u8, op, o)) return true;
    return false;
}

fn op_label(op: []const u8) []const u8 {
    const Pair = struct { []const u8, []const u8 };
    const table = [_]Pair{
        .{ "eq", "==" },                    .{ "neq", "!=" },                   .{ "gt", ">" },
        .{ "gte", ">=" },                   .{ "lt", "<" },                     .{ "lte", "<=" },
        .{ "contains", "contains" },        .{ "notContains", "not contains" }, .{ "startsWith", "starts with" },
        .{ "endsWith", "ends with" },       .{ "length", "length ==" },         .{ "isEmpty", "is empty" },
        .{ "isNotEmpty", "is not empty" },  .{ "isNull", "is null" },           .{ "isDefined", "is defined" },
        .{ "isUndefined", "is undefined" }, .{ "isNumber", "is a number" },     .{ "isString", "is a string" },
        .{ "isBoolean", "is a boolean" },   .{ "isArray", "is an array" },
    };
    for (table) |p| if (std.mem.eql(u8, op, p[0])) return p[1];
    return op;
}

const testing = std.testing;

fn one(arena: std.mem.Allocator, rec: *const RR, expr: []const u8, op: []const u8, value: []const u8) !bool {
    const rs = try eval(arena, &.{.{ .id = "t", .expr = expr, .op = op, .value = value }}, rec);
    try testing.expectEqual(@as(usize, 1), rs.len);
    return rs[0].passed;
}

test "assert_eval: operators over a JSON response" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const rec = RR{
        .status_code = 200,
        .status_text = "OK",
        .duration_ms = 12,
        .size_bytes = 100,
        .headers = &.{.{ .key = "Content-Type", .value = "application/json" }},
        .body_text =
        \\{"id":42,"name":"Jane","active":true,"tags":["a","b"],"nested":{"x":1},"empty":"","nothing":null}
        ,
    };

    // scalars off the record
    try testing.expect(try one(ar, &rec, "res.status", "eq", "200"));
    try testing.expect(!try one(ar, &rec, "res.status", "eq", "404"));
    try testing.expect(try one(ar, &rec, "res.status", "gt", "100"));
    try testing.expect(try one(ar, &rec, "res.responseTime", "lt", "500"));
    // headers, case-insensitive name
    try testing.expect(try one(ar, &rec, "res.headers.content-type", "contains", "json"));
    // body paths + coercion
    try testing.expect(try one(ar, &rec, "res.body.id", "eq", "42"));
    try testing.expect(try one(ar, &rec, "res.body.name", "eq", "Jane"));
    try testing.expect(!try one(ar, &rec, "res.body.name", "eq", "John"));
    try testing.expect(try one(ar, &rec, "res.body.active", "eq", "true"));
    try testing.expect(try one(ar, &rec, "res.body.active", "isBoolean", ""));
    try testing.expect(try one(ar, &rec, "res.body.nested.x", "eq", "1"));
    // arrays
    try testing.expect(try one(ar, &rec, "res.body.tags", "isArray", ""));
    try testing.expect(try one(ar, &rec, "res.body.tags", "length", "2"));
    try testing.expect(try one(ar, &rec, "res.body.tags", "contains", "a"));
    try testing.expect(!try one(ar, &rec, "res.body.tags", "contains", "z"));
    try testing.expect(try one(ar, &rec, "res.body.tags[0]", "eq", "a"));
    // presence / emptiness
    try testing.expect(try one(ar, &rec, "res.body.empty", "isEmpty", ""));
    try testing.expect(try one(ar, &rec, "res.body.name", "isNotEmpty", ""));
    try testing.expect(try one(ar, &rec, "res.body.nothing", "isNull", ""));
    try testing.expect(try one(ar, &rec, "res.body.absent", "isUndefined", ""));
    try testing.expect(!try one(ar, &rec, "res.body.absent", "isDefined", ""));
}

test "assert_eval: disabled rows skipped, unknown op fails, non-JSON body" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const rec = RR{ .status_code = 200, .status_text = "OK", .duration_ms = 5, .size_bytes = 5, .body_text = "hello world" };

    // a disabled row is reported as skipped, not evaluated
    const rs = try eval(ar, &.{
        .{ .id = "1", .expr = "res.status", .op = "eq", .value = "200" },
        .{ .id = "2", .expr = "res.status", .op = "eq", .value = "500", .enabled = false },
    }, &rec);
    try testing.expectEqual(@as(usize, 2), rs.len);
    try testing.expect(rs[0].passed and !rs[0].skipped);
    try testing.expect(rs[1].skipped and !rs[1].passed);

    // an unknown operator is a failed test, not a crash
    const bad = try eval(ar, &.{.{ .id = "x", .expr = "res.status", .op = "wat", .value = "1" }}, &rec);
    try testing.expect(!bad[0].passed);
    try testing.expect(std.mem.indexOf(u8, bad[0].err, "unsupported") != null);

    // non-JSON body: res.body is the raw string
    try testing.expect(try one(ar, &rec, "res.body", "contains", "world"));
    // a body path on a non-JSON body is missing
    try testing.expect(try one(ar, &rec, "res.body.foo", "isUndefined", ""));

    // failure message carries the got value
    const fail = try eval(ar, &.{.{ .id = "f", .expr = "res.status", .op = "eq", .value = "404" }}, &rec);
    try testing.expect(std.mem.indexOf(u8, fail[0].err, "got 200") != null);
}
