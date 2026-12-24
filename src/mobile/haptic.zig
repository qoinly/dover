// Haptic feedback, by what the touch did, as the platform's own apps use it: a value
// changing ticks, a commit or a gesture taking over thumps, and plain navigation (opening a
// page, a sheet, a row) stays silent. The napi facade plays the system pattern for each and
// honors the user's haptics setting, so callers never need to guard.
const zigui = @import("zigui");
const haptics = zigui.napi.haptics;

// A value changed: a switch, a pick from a list, a filter, a stepper's step.
pub fn select() void {
    haptics.feedback(.selection);
}

// A small physical action: an add, a delete, a dragged row landing.
pub fn tap() void {
    haptics.feedback(.light);
}

// A firm commit (Send, clearing history) or a gesture taking over: a long press opening
// its menu, a row lifting to be dragged.
pub fn hold() void {
    haptics.feedback(.medium);
}

// Wrap a `fn (*T) void` handler so it ticks before running, for a value-changing handler
// passed straight to zigui.on: `zigui.on(App, haptic.Select(App, App.net_toggle_ssl))`.
pub fn Select(comptime T: type, comptime f: fn (*T) void) fn (*T) void {
    return struct {
        fn run(x: *T) void {
            select();
            f(x);
        }
    }.run;
}
