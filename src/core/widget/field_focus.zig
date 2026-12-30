const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const Editors = @import("../../modules/request/Editors.zig");
const scope_auth = @import("../../modules/variables/scope_auth.zig");

// The single-line field with the keyboard while something that reads the keys itself (the palette,
// the workspace menu) is over the body. The native field would keep taking them, so it lets go for
// that long and gets them back, its caret where it was, when nothing was chosen.
pub const Held = struct {
    at: union(enum) { none, editor: u32, variable: u32, auth: u32 } = .none,
    caret: usize = 0,
};

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// `caret` as last noted by note_caret: a click runs between frames, where no field can be asked.
pub fn held(app: *const App) Held {
    const vars = &app.vars_panel;
    const caret = app.field_caret;
    if (app.editors.focused_input != 0) return .{ .at = .{ .editor = app.editors.focused_input }, .caret = caret };
    if (vars.focused != 0) return .{ .at = .{ .variable = vars.focused }, .caret = caret };
    if (vars.auth.focused != 0) return .{ .at = .{ .auth = vars.auth.focused }, .caret = caret };
    return .{};
}

// Each frame, before anything opens over the body.
pub fn note_caret(app: *App) void {
    if (held(app).at != .none) app.field_caret = zigui.text_field_caret();
}

// The variable fields let go, and their panel writes the edit as on any blur. The request's own
// field is let go by App.tick under every overlay.
pub fn let_go(app: *App) void {
    app.vars_panel.focused = 0;
    if (app.vars_panel.auth.focused != 0) scope_auth.blur(app);
}

// Not on a phone or tablet, where focusing a field raises the on-screen keyboard.
pub fn give_back(app: *App, h: Held) void {
    if (is_touch or h.at == .none) return;
    const id = switch (h.at) {
        .none => unreachable,
        .editor => |id| blk: {
            app.editors.focus_input(id);
            break :blk id;
        },
        .variable => |id| blk: {
            app.vars_panel.focused = id;
            break :blk id;
        },
        .auth => |id| blk: {
            app.vars_panel.auth.focused = id;
            break :blk id;
        },
    };
    std.debug.assert(id != 0);
    // Reached again, a field has its whole text selected and the next key would replace it: ask for
    // the caret where it was instead.
    zigui.text_field_reach_caret(id, h.caret);
}

test "the field with the keyboard is found wherever it is" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    const editors = try gpa.create(Editors);
    defer gpa.destroy(editors);
    editors.focused_input = 0;
    app.editors = editors;
    app.field_caret = 3;
    try std.testing.expect(held(app).at == .none);
    app.vars_panel.focused = 7;
    try std.testing.expectEqual(@as(u32, 7), held(app).at.variable);
    try std.testing.expectEqual(@as(usize, 3), held(app).caret);
    let_go(app);
    try std.testing.expect(held(app).at == .none);
    app.editors.focused_input = 5;
    try std.testing.expectEqual(@as(u32, 5), held(app).at.editor);
}
