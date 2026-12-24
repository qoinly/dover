// The callbacks JS makes into the host. The prelude's console/env/cookie/test surfaces hand already-shaped
// data to these; each records against the active run's Context. Only one script runs at a time,
// so the Context is reached through a threadlocal set for the run's duration.

const std = @import("std");
const talas = @import("talas");
const types = @import("types.zig");

// Everything the primitives write during a run. `arena` owns all recorded bytes and outlives the
// engine, so the caller can read the lists after the run returns.
pub const Context = struct {
    arena: std.mem.Allocator,
    stage: types.Stage,
    now_ms: i64,
    console: std.ArrayListUnmanaged(types.ConsoleEntry) = .empty,
    tests: std.ArrayListUnmanaged(types.TestResult) = .empty,
    env_writes: std.ArrayListUnmanaged(types.EnvWrite) = .empty,
    cookie_writes: std.ArrayListUnmanaged(types.CookieWrite) = .empty,
};

pub threadlocal var active: ?*Context = null;

pub fn register(eng: *talas.Engine) !void {
    try eng.define_native("__console_push", console_push);
    try eng.define_native("__env_queue", env_queue);
    try eng.define_native("__cookie_queue", cookie_queue);
    try eng.define_native("__test_push", test_push);
}

// dupe arg `i`'s string bytes into the run arena, or "" when absent/non-string.
fn arg(ctx: *Context, args: []const talas.Value, i: usize) []const u8 {
    if (i >= args.len) return "";
    return ctx.arena.dupe(u8, talas.string_bytes(args[i]) orelse "") catch "";
}

// __console_push(level, args: string[]): args are already stringified in JS.
fn console_push(_: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const ctx = active orelse return talas.Value.undef;
    if (args.len < 2) return talas.Value.undef;
    const n = talas.array_len(args[1]) orelse return talas.Value.undef;
    const list = ctx.arena.alloc([]const u8, n) catch return talas.Value.undef;
    for (list, 0..) |*slot, i| {
        const item = talas.array_at(args[1], @intCast(i)) orelse {
            slot.* = "";
            continue;
        };
        slot.* = ctx.arena.dupe(u8, talas.string_bytes(item) orelse "") catch "";
    }
    ctx.console.append(ctx.arena, .{ .level = level(talas.string_bytes(args[0]) orelse "log"), .args = list, .timestamp_ms = ctx.now_ms }) catch {};
    return talas.Value.undef;
}

// __env_queue(op, key, value): a dover.environment.set/unset the host persists after the stage.
fn env_queue(_: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const ctx = active orelse return talas.Value.undef;
    if (args.len < 2) return talas.Value.undef;
    ctx.env_writes.append(ctx.arena, .{ .op = op(talas.string_bytes(args[0]) orelse "set"), .key = arg(ctx, args, 1), .value = arg(ctx, args, 2) }) catch {};
    return talas.Value.undef;
}

// __cookie_queue(op, name, value, optsJson): a dover.cookies mutation the host applies to the jar.
fn cookie_queue(_: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const ctx = active orelse return talas.Value.undef;
    if (args.len < 1) return talas.Value.undef;
    ctx.cookie_writes.append(ctx.arena, .{ .op = op(talas.string_bytes(args[0]) orelse "set"), .name = arg(ctx, args, 1), .value = arg(ctx, args, 2), .opts_json = arg(ctx, args, 3) }) catch {};
    return talas.Value.undef;
}

// __test_push(name, passed: bool, error): a dover.test outcome.
fn test_push(_: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
    const ctx = active orelse return talas.Value.undef;
    if (args.len < 2) return talas.Value.undef;
    ctx.tests.append(ctx.arena, .{ .name = arg(ctx, args, 0), .passed = args[1].as_bool(), .error_message = arg(ctx, args, 2) }) catch {};
    return talas.Value.undef;
}

// A console line the host writes itself (an unhandled rejection), recorded like a script's own.
pub fn console_line(ctx: *Context, lvl: types.Level, args: []const []const u8) void {
    const list = ctx.arena.alloc([]const u8, args.len) catch return;
    for (list, args) |*slot, a| slot.* = ctx.arena.dupe(u8, a) catch "";
    ctx.console.append(ctx.arena, .{ .level = lvl, .args = list, .timestamp_ms = ctx.now_ms }) catch {};
}

fn level(name: []const u8) types.Level {
    if (std.mem.eql(u8, name, "info")) return .info;
    if (std.mem.eql(u8, name, "warn")) return .warn;
    if (std.mem.eql(u8, name, "error")) return .err;
    return .log;
}

fn op(name: []const u8) types.WriteOp {
    if (std.mem.eql(u8, name, "unset")) return .unset;
    if (std.mem.eql(u8, name, "clear")) return .clear;
    return .set;
}
