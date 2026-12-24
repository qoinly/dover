const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const kv_editor = @import("../../core/widget/kv_editor.zig");

pub fn view(f: *Frame, app: *App, req: *const model.Request) *Node {
    _ = req; // the editable rows live on app.editors.header_set (seeded per tab)
    const rows = kv_editor.view(f, app, &app.editors.header_set, .{
        .set_index = 1,
        .key_placeholder = "Header name",
        .value_placeholder = "Header value",
    });
    return with_note(app, rows, 12);
}

// The rows under a note when the body decides the Content-Type over a row here, as send does
// (builder.body_owns_content_type): the row stays, but it isn't what goes out.
pub fn with_note(app: *App, rows: *Node, pad: f32) *Node {
    const note = content_type_note(app);
    if (note.len == 0) return rows;
    return zigui.col(.{ .grow = 1, .gap = .{ .px = 4 } }, &.{
        zigui.col(.{ .pad = .{ .px = pad } }, &.{zigui.text(note, .{ .size = 12, .muted = true })}),
        rows,
    });
}

fn content_type_note(app: *App) []const u8 {
    const ed = app.editors;
    const body_tab = ed.protocol == .http or ed.protocol == .sse;
    const multipart = if (ed.protocol == .graphql) filled(&ed.uploads_set) else body_tab and ed.body_kind == .multipart;
    const form = body_tab and ed.body_kind == .form and filled(&ed.form_set);
    if (!multipart and !form) return "";
    for (ed.header_set.rows[0..ed.header_set.count]) |*r| {
        if (!r.enabled) continue;
        // A {{var}} is only known at send; the note claims nothing it can't see.
        if (std.mem.indexOf(u8, r.key.slice(), "{{") != null or std.mem.indexOf(u8, r.value.slice(), "{{") != null) continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, r.key.slice(), " \t"), "content-type")) continue;
        if (multipart) return "This body sends its own Content-Type with its boundary, so the Content-Type row here isn't sent.";
        const v = std.mem.trimStart(u8, r.value.slice(), " \t");
        if (!std.ascii.startsWithIgnoreCase(v, "application/x-www-form-urlencoded"))
            return "A URL-encoded body is sent as application/x-www-form-urlencoded, so the Content-Type row here isn't sent.";
    }
    return "";
}

fn filled(set: anytype) bool {
    for (set.rows[0..set.count]) |*r| if (r.enabled and r.key.slice().len > 0) return true;
    return false;
}
