// Exposes the template functions (template.zig) to scripts as `dover.template.<fn>(...args)`, the
// imperative form of the `{{$fn(...)}}` tokens. One native per catalogue name; each stringifies its
// args and calls template.call with the run's injected time + the app Io.

const std = @import("std");
const talas = @import("talas");
const c = @import("lib/common.zig");
const template = @import("template.zig");

pub fn register(eng: *talas.Engine) !void {
    const obj = try eng.make_object();
    inline for (template.names) |name| {
        try eng.set_property(obj, name, talas.Value.from_native(native(name)));
    }
    try eng.define_global("__template", obj);
}

fn native(comptime name: []const u8) talas.NativeFn {
    return struct {
        fn f(ctx: *anyopaque, _: talas.Value, args: []const talas.Value) talas.Value {
            const h = c.host(ctx);
            var argv: [8][]const u8 = undefined;
            var n: usize = 0;
            for (args) |a| {
                if (n >= argv.len) break;
                argv[n] = talas.string_bytes(a) orelse "";
                n += 1;
            }
            const io = std.Io.Threaded.global_single_threaded.io();
            const val = template.call(h.arena, .{ .io = io, .now_ms = h.time_ms }, name, argv[0..n]) orelse
                return c.type_err(h, "dover.template." ++ name ++ ": unknown function");
            return h.make_string(val) orelse talas.Value.undef;
        }
    }.f;
}
