const std = @import("std");
const zigui = @import("zigui");
const addon = @import("addon");
const App = @import("../../app.zig").App;
const Editors = @import("../../modules/request/Editors.zig");
const crud = @import("../../modules/collections/crud.zig");
const tabs = @import("../../modules/tabs/tabs.zig");
const panel = @import("../../modules/variables/panel.zig");
const scope_auth = @import("../../modules/variables/scope_auth.zig");

// The single-line field that had the keyboard before something that reads the keys itself (the
// palette, a menu with a filter) opened over the body. The native field would keep taking them, so
// it lets go for that long and gets them back, its caret where it was, when nothing was chosen.
// Desktop only: focusing a field on a phone raises the on-screen keyboard.
pub const Held = struct {
    at: union(enum) {
        none,
        editor: u32,
        variable: panel.Cell,
        auth: scope_auth.Held,
        addon: u32,
    } = .none,
    caret: usize = 0,
    tab: u64 = 0, // the open tab then: every request tab has the same field ids
};

fn open_tab(app: *const App) u64 {
    if (app.active_tab >= app.open_count) return 0;
    const t = &app.open_tabs[app.active_tab];
    var h = std.hash.Wyhash.init(1);
    h.update(&.{ @backingInt(t.kind), @backingInt(t.scope_type), t.addon_surface });
    h.update(t.request_id());
    return h.final();
}

fn held(app: *App) Held {
    const vars = &app.vars_panel;
    const caret = app.field_caret;
    // A field left by a click on another tab may still be marked: the open tab's own come first.
    if (app.active_tab < app.open_count) switch (app.open_tabs[app.active_tab].kind) {
        .variables => {
            if (panel.focused_cell(app)) |c| return .{ .at = .{ .variable = c }, .caret = caret };
            if (vars.auth.focused != 0) return .{ .at = .{ .auth = scope_auth.hold(app) }, .caret = caret };
        },
        .addon => {
            const id = addon.focused_field(app, app.open_tabs[app.active_tab].addon_surface);
            if (id != 0) return .{ .at = .{ .addon = id }, .caret = caret };
        },
        else => {},
    };
    if (app.editors.focused_input != 0) return .{ .at = .{ .editor = app.editors.focused_input }, .caret = caret };
    return .{};
}

// First thing in a frame: a click that opens a menu runs between frames, where no field can be asked.
pub fn note_caret(app: *App) void {
    if (!app.keyboard_taken()) app.field_caret = zigui.text_field_caret();
}

// Once a frame, before the body is built. An edit is written as on any other blur.
pub fn tick(f: *zigui.Frame, app: *App) void {
    if (!app.keyboard_taken()) {
        app.held_field = .{};
        return;
    }
    // One menu may hand over to another: what the first took is what goes back.
    if (app.held_field.at == .none) {
        app.held_field = held(app);
        app.held_field.tab = open_tab(app);
    }
    app.editors.focused_input = 0;
    app.vars_panel.focused = 0;
    if (app.vars_panel.auth.focused != 0) scope_auth.blur(app);
    addon.focus_field(app, 0);
    if (app.crud.inline_open) {
        crud.commit_inline(app);
        app.tabs = tabs.resolve_all(f, app); // the save read the tree again
    }
}

// What was open over the body closed without a choice.
pub fn give_back(app: *App) void {
    const h = app.held_field;
    app.held_field = .{};
    if (h.tab != open_tab(app)) return; // closed or left from the menu
    const id = switch (h.at) {
        .none => return,
        .editor => |id| blk: {
            app.editors.focus_input(id);
            break :blk id;
        },
        .variable => |c| panel.focus_again(app, c) orelse return,
        .auth => |a| scope_auth.focus_again(app, a) orelse return,
        .addon => |id| blk: {
            addon.focus_field(app, id);
            break :blk id;
        },
    };
    std.debug.assert(id != 0);
    // Reached again, a field has its whole text selected and the next key would replace it: ask for
    // the caret where it was instead.
    zigui.text_field_reach_caret(id, h.caret);
}

test "the open tab's field is held, not one left marked on another tab" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    const editors = try gpa.create(Editors);
    defer gpa.destroy(editors);
    editors.focused_input = 0;
    app.editors = editors;
    try std.testing.expect(held(app).at == .none);
    editors.focused_input = 5;
    app.field_caret = 3;
    try std.testing.expectEqual(@as(u32, 5), held(app).at.editor);
    try std.testing.expectEqual(@as(usize, 3), held(app).caret);

    const s = &app.vars_panel;
    s.row_count = 2;
    for (s.rows[0..2], "ab") |*r, id| {
        r.* = .{ .id_len = 1 };
        r.id[0] = id;
    }
    app.open_tabs[0] = .{ .kind = .variables };
    app.open_count = 1;
    try std.testing.expectEqual(@as(u32, 5), held(app).at.editor);
    s.focused = panel.focus_again(app, panel.Cell.of("a", 1)).?;
    const h = held(app);
    try std.testing.expectEqualStrings("a", h.at.variable.var_id());

    // A row came in above it, then it went away.
    s.rows[1].id[0] = 'a';
    s.rows[0].id[0] = 'c';
    const moved = panel.focus_again(app, h.at.variable).?;
    try std.testing.expectEqual(s.focused, moved);
    try std.testing.expectEqualStrings("a", panel.focused_cell(app).?.var_id());
    s.row_count = 1;
    try std.testing.expectEqual(@as(?u32, null), panel.focus_again(app, h.at.variable));
}
