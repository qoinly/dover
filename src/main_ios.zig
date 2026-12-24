// iOS entry. zigui's iOS backend hands control to UIApplicationMain from App.run, which never
// returns, so state + the boot resources are container-scoped vars that outlive main(), with
// no deinit. Everything else is shared with the desktop entry through main.zig (Session,
// setup, warm_runtime, the editor pool) and with Android through the mobile shell.
const std = @import("std");
const zigui = @import("zigui");
const entry = @import("main.zig");
const App = @import("app.zig").App;
const Sys = @import("platform/sys.zig").Sys;
const theme = @import("core/theme/theme.zig");
const overlay = @import("core/shell/overlay.zig");
const shell = @import("mobile/shell.zig");
const log_file = @import("platform/log_file.zig");

// std.log goes to stderr (the device console) and to the log file in the data folder.
pub const std_options: std.Options = .{ .logFn = log_file.log };
pub const panic = std.debug.FullPanic(on_panic);

fn on_panic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    log_file.flush_if_free();
    std.debug.defaultPanic(msg, first_trace_addr);
}

var state: App = .{};
var session: entry.Session = .{};

// Unlike Android, an iOS app is a normal process: `Init.Minimal` carries its environment, whose
// HOME is the app's sandbox container, so the data paths resolve inside it.
pub fn main(init: std.process.Init.Minimal) !void {
    const sys = Sys{
        .gpa = std.heap.smp_allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = init.environ,
    };

    entry.open_log(sys);
    state.editors = &entry.editor_pool;
    entry.reset_editor_pool();
    state.sys = sys;

    entry.setup(sys, &state, &session);

    var app_theme = theme.resolve(theme.effective_id(state.theme_id, zigui.system_dark()));
    app_theme.font_family = entry.UI_FONT;

    var app = try zigui.App.init(.{
        .title = "Dover",
        .size = .{ 390, 844 },
        .theme = app_theme,
        .feel = .flat,
    });

    entry.warm_runtime(sys, &state);

    try app.run(&state, .{
        .body = shell.body,
        .overlay = overlay.view,
        .hud = shell.hud,
    });
}
