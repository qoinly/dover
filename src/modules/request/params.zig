const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const kv_editor = @import("../../core/widget/kv_editor.zig");

// The set index that keeps the path variables' cell ids apart from the other tables'.
pub const PATH_SET: u32 = 4;

// Query params, then the URL's path variables while it has any: one row per `:name` in the
// path, its value filled in where the name stands when the request goes out.
pub fn view(f: *Frame, app: *App, req: *const model.Request) *Node {
    _ = req; // the editable rows live on app.editors (seeded per tab)
    const t = f.theme;
    const vars = &app.editors.path_vars.set;
    std.debug.assert(vars.count <= vars.rows.len);
    std.debug.assert(vars.rows.len * 2 < 100); // a set's cell ids stay inside its block of 100
    const query = &app.editors.params_set;
    if (vars.count == 0) return kv_editor.view(f, app, query, .{ .set_index = 0 });
    const label = zigui.text("Path Variables", .{
        .size = 12,
        .weight = .semi_bold,
        .color = t.foreground,
    });
    // Both tables in one scroll: the request pane is short, and two would squeeze each other.
    return zigui.scroll(&app.kv_scroll, .{ .grow = 1 }, zigui.col(.{}, &.{
        kv_editor.view(f, app, query, .{ .set_index = 0, .scroll = false }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .height = 36, .cross = .center, .pad = .{ .px = 12 } }, &.{label}),
        kv_editor.view(f, app, vars, .{
            .set_index = PATH_SET,
            .fixed_keys = true,
            .scroll = false,
        }),
    }));
}
