// Android entry. The NativeActivity backend exports ANativeActivity_onCreate, which
// (after building the surface) calls @import("root").main, this one, with no args. App.run
// returns immediately on Android (the framework owns the loop), so state + the boot
// resources are container-scoped vars that outlive main(), with no deinit: the render
// loop keeps running after main() returns. Everything else is shared with the desktop
// entry through main.zig (Session, setup, warm_runtime, the editor pool).
const std = @import("std");
const zigui = @import("zigui");
const entry = @import("main.zig");
const App = @import("app.zig").App;
const Sys = @import("platform/sys.zig").Sys;
const theme = @import("core/theme/theme.zig");
const overlay = @import("core/shell/overlay.zig");
const shell = @import("mobile/shell.zig");
const log_file = @import("platform/log_file.zig");

var state: App = .{};
var session: entry.Session = .{};
// The process outlives an activity: Android makes a new one in the same process (a returning
// task, "Don't keep activities", a configuration change the manifest does not take). The app,
// its stores and threads stay as they are; the new activity's surface reaches the same zigui
// App through the surface delegate it registered, so there is nothing to set up again.
var g_started = false;

// Route std.log to Android's logcat (liblog), so warnings/errors are visible under the
// "dover" tag instead of vanishing to a stderr nothing routes. `adb logcat -s dover`. The log
// file in the data folder gets each line too.
extern fn __android_log_write(prio: c_int, tag: [*:0]const u8, text: [*:0]const u8) c_int;
pub const std_options: std.Options = .{
    .logFn = android_log,
    // On in every mode, so a panic logs its callers (log_stack); Zig's default turns it off in a
    // library built without debug info.
    .allow_stack_tracing = true,
};
fn android_log(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime fmt: []const u8,
    args: anytype,
) void {
    const prio: c_int = switch (level) {
        .err => 6, // ANDROID_LOG_ERROR
        .warn => 5,
        .info => 4,
        .debug => 3,
    };
    var buf: [2048]u8 = undefined;
    const prefixed = "[" ++ @tagName(scope) ++ "] " ++ fmt;
    const msg: [:0]const u8 = std.fmt.bufPrintSentinel(&buf, prefixed, args, 0) catch "dover: log line too long";
    _ = __android_log_write(prio, "dover", msg.ptr);
    log_file.file_only(level, scope, fmt, args);
}

// A panic's message goes to stderr, which nothing routes on Android: log it first.
pub const panic = std.debug.FullPanic(android_panic);
// Set by the first panic. A fault while that one walks the stack, or another thread's panic,
// would walk again; a second panic logs its own message, without a walk, and aborts.
var g_panicking = std.atomic.Value(bool).init(false);

fn android_panic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    log_file.flush_if_free();
    if (g_panicking.swap(true, .acq_rel)) {
        var again: [512]u8 = undefined;
        const fallback = "a second panic; aborting without a trace";
        const text: [:0]const u8 = std.fmt.bufPrintSentinel(
            &again,
            "a second panic: {s}; aborting without a trace",
            .{msg},
            0,
        ) catch fallback;
        _ = __android_log_write(7, "dover", text.ptr);
        std.process.abort();
    }
    var buf: [512]u8 = undefined;
    const line: [:0]const u8 = std.fmt.bufPrintSentinel(&buf, "panic: {s} (ret 0x{x})", .{ msg, @returnAddress() }, 0) catch "panic";
    _ = __android_log_write(7, "dover", line.ptr); // ANDROID_LOG_FATAL
    log_stack(first_trace_addr orelse @returnAddress());
    std.debug.defaultPanic(msg, first_trace_addr);
}

const STACK_MAX = 32;

// The panic's callers, after the message, since the tombstone's own unwind stops at the
// panic handler and an assert can't be named from it. Addresses are runtime ones;
// `anchor` is android_panic's, so `addr - anchor + nm(android_panic)` is the link-time
// address addr2line wants. A frame-pointer walk: the app keeps frame pointers in every mode.
// Plain checks, not asserts: an assert here would panic inside the panic.
fn log_stack(first: usize) void {
    if (first == 0) return;
    var addrs: [STACK_MAX]usize = undefined;
    const trace = std.debug.captureCurrentStackTrace(.{
        .first_address = first,
        .allow_unsafe_unwind = true,
    }, &addrs);
    const n = @min(trace.return_addresses.len, STACK_MAX);
    var buf: [64 + STACK_MAX * 19]u8 = undefined;
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    w.print("panic stack: anchor 0x{x}:", .{@intFromPtr(&android_panic)}) catch {};
    for (trace.return_addresses[0..n]) |a| w.print(" 0x{x}", .{a}) catch break;
    buf[w.end] = 0;
    _ = __android_log_write(7, "dover", buf[0..w.end :0].ptr);
}

pub fn main() !void {
    if (g_started) return;
    const sys = Sys{
        .gpa = std.heap.smp_allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        // Android has no process environment; paths resolve from the app-private
        // files dir, not HOME/XDG, so an empty block is all the path code needs.
        .env = std.process.Environ.empty,
    };

    entry.open_log(sys);
    state.editors = &entry.editor_pool;
    std.debug.assert(state.editors == &entry.editor_pool);
    entry.reset_editor_pool();
    state.sys = sys;

    entry.setup(sys, &state, &session);

    var app_theme = theme.resolve(theme.effective_id(state.theme_id, zigui.system_dark()));
    app_theme.font_family = entry.UI_FONT;

    var app = try zigui.App.init(.{
        .title = "Dover",
        .size = .{ 400, 800 },
        .theme = app_theme,
        .feel = .flat,
    });

    entry.warm_runtime(sys, &state);

    // The mobile shell (bottom tabs + single-pane screens) is the body; no OS titlebar
    // on a phone. The overlay (menus, dialogs, toasts) + hud layers ride on top.
    try app.run(&state, .{
        .body = shell.body,
        .overlay = overlay.view,
        .hud = shell.hud,
    });
    g_started = true;
    std.debug.assert(g_started);
}

// The NativeActivity entry export only emits when the root keeps it reachable; a
// comptime reference to zigui.App pulls the backend (its ANativeActivity_onCreate and
// the JNI bridge symbols the shipped ZiguiActivity resolves against) into the .so.
comptime {
    _ = zigui.App;
}
