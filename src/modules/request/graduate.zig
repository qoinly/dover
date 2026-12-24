const std = @import("std");
const assert_eval = @import("../../net/assert_eval.zig");

// Convert a declarative assertion (expr, op, value) into a chai test() block the script engine can
// run, so a row can "graduate" to code when it needs logic the table can't express. The expr is
// translated to the script API: res.status -> res.code, res.body.<path> -> res.json().<path>,
// res.headers.<name> -> res.headers.get('<name>').

pub fn to_test(a: std.mem.Allocator, expr: []const u8, op: []const u8, value: []const u8) []const u8 {
    const ejs = expr_to_js(a, expr);
    const assertion = assertion_js(a, ejs, op, value);
    const raw_name = if (needs_value(op))
        std.fmt.allocPrint(a, "{s} {s} {s}", .{ expr, assert_eval.label_of(op), value }) catch expr
    else
        std.fmt.allocPrint(a, "{s} {s}", .{ expr, assert_eval.label_of(op) }) catch expr;
    return std.fmt.allocPrint(a, "test({s}, function () {{\n  {s};\n}});", .{ js_str(a, raw_name), assertion }) catch "";
}

fn expr_to_js(a: std.mem.Allocator, expr: []const u8) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, expr, "res.status")) return "res.code";
    if (strip(expr, "res.headers.")) |name| return std.fmt.allocPrint(a, "res.headers.get('{s}')", .{name}) catch expr;
    if (strip(expr, "res.header.")) |name| return std.fmt.allocPrint(a, "res.headers.get('{s}')", .{name}) catch expr;
    if (eql(u8, expr, "res.body")) return "res.json()";
    if (std.mem.startsWith(u8, expr, "res.body")) return std.fmt.allocPrint(a, "res.json(){s}", .{expr["res.body".len..]}) catch expr;
    return expr; // res.responseTime, res.size, or anything the user typed
}

fn assertion_js(a: std.mem.Allocator, e: []const u8, op: []const u8, value: []const u8) []const u8 {
    const eql = std.mem.eql;
    const v = value_js(a, value);
    if (eql(u8, op, "eq")) return fmt(a, "expect({s}).to.equal({s})", e, v);
    if (eql(u8, op, "neq")) return fmt(a, "expect({s}).to.not.equal({s})", e, v);
    if (eql(u8, op, "gt")) return fmt(a, "expect({s}).to.be.above({s})", e, v);
    if (eql(u8, op, "lt")) return fmt(a, "expect({s}).to.be.below({s})", e, v);
    if (eql(u8, op, "gte")) return fmt(a, "expect({s} >= {s}).to.be.true", e, v);
    if (eql(u8, op, "lte")) return fmt(a, "expect({s} <= {s}).to.be.true", e, v);
    if (eql(u8, op, "contains")) return fmt(a, "expect({s}).to.include({s})", e, v);
    if (eql(u8, op, "notContains")) return fmt(a, "expect({s}).to.not.include({s})", e, v);
    if (eql(u8, op, "startsWith")) return fmt(a, "expect(String({s}).startsWith({s})).to.be.true", e, v);
    if (eql(u8, op, "endsWith")) return fmt(a, "expect(String({s}).endsWith({s})).to.be.true", e, v);
    if (eql(u8, op, "length")) return fmt(a, "expect({s}.length).to.equal({s})", e, v);
    if (eql(u8, op, "isEmpty")) return fmt1(a, "expect({s}).to.be.empty", e);
    if (eql(u8, op, "isNotEmpty")) return fmt1(a, "expect({s}).to.not.be.empty", e);
    if (eql(u8, op, "isNull")) return fmt1(a, "expect({s}).to.be.null", e);
    if (eql(u8, op, "isDefined")) return fmt1(a, "expect({s}).to.not.be.undefined", e);
    if (eql(u8, op, "isUndefined")) return fmt1(a, "expect({s}).to.be.undefined", e);
    if (eql(u8, op, "isNumber")) return fmt1(a, "expect({s}).to.be.a('number')", e);
    if (eql(u8, op, "isString")) return fmt1(a, "expect({s}).to.be.a('string')", e);
    if (eql(u8, op, "isBoolean")) return fmt1(a, "expect({s}).to.be.a('boolean')", e);
    if (eql(u8, op, "isArray")) return fmt1(a, "expect({s}).to.be.an('array')", e);
    return fmt(a, "expect({s}).to.equal({s})", e, v);
}

fn fmt(a: std.mem.Allocator, comptime f: []const u8, e: []const u8, v: []const u8) []const u8 {
    return std.fmt.allocPrint(a, f, .{ e, v }) catch e;
}
fn fmt1(a: std.mem.Allocator, comptime f: []const u8, e: []const u8) []const u8 {
    return std.fmt.allocPrint(a, f, .{e}) catch e;
}

// A JS literal for the value: numbers/booleans/null bare, everything else a single-quoted string.
fn value_js(a: std.mem.Allocator, value: []const u8) []const u8 {
    if (value.len == 0) return "''";
    if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "null")) return value;
    if (std.fmt.parseFloat(f64, value)) |_| return value else |_| {}
    return js_str(a, value);
}

// Single-quoted JS string literal with ' and \ escaped.
fn js_str(a: std.mem.Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.append(a, '\'') catch {};
    for (s) |ch| {
        if (ch == '\'' or ch == '\\') out.append(a, '\\') catch {};
        out.append(a, ch) catch {};
    }
    out.append(a, '\'') catch {};
    return out.toOwnedSlice(a) catch s;
}

fn strip(s: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else null;
}

fn needs_value(op: []const u8) bool {
    const set = [_][]const u8{ "eq", "neq", "gt", "gte", "lt", "lte", "contains", "notContains", "startsWith", "endsWith", "length" };
    for (set) |o| if (std.mem.eql(u8, op, o)) return true;
    return false;
}

const testing = std.testing;

test "graduate: declarative row -> chai test()" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings(
        "test('res.body.id == 1', function () {\n  expect(res.json().id).to.equal(1);\n});",
        to_test(a, "res.body.id", "eq", "1"),
    );
    try testing.expectEqualStrings(
        "test('res.status == 200', function () {\n  expect(res.code).to.equal(200);\n});",
        to_test(a, "res.status", "eq", "200"),
    );
    // string value gets quoted
    try testing.expectEqualStrings(
        "test('res.body.name == Jane', function () {\n  expect(res.json().name).to.equal('Jane');\n});",
        to_test(a, "res.body.name", "eq", "Jane"),
    );
    // header + include
    try testing.expectEqualStrings(
        "test('res.headers.Content-Type contains json', function () {\n  expect(res.headers.get('Content-Type')).to.include('json');\n});",
        to_test(a, "res.headers.Content-Type", "contains", "json"),
    );
    // no-value op (type check)
    try testing.expectEqualStrings(
        "test('res.body.tags is an array', function () {\n  expect(res.json().tags).to.be.an('array');\n});",
        to_test(a, "res.body.tags", "isArray", ""),
    );
    // an op without a direct chai matcher falls back to a boolean expect
    try testing.expectEqualStrings(
        "test('res.body.age >= 18', function () {\n  expect(res.json().age >= 18).to.be.true;\n});",
        to_test(a, "res.body.age", "gte", "18"),
    );
}
