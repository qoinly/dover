const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const tabs = @import("tabs.zig");
const save = @import("../request/save.zig");
const save_request_dialog = @import("../request/save_request_dialog.zig");

// The "Save changes?" confirm for closing a tab with unsaved work. request_close activates
// the tab first, so Save and Don't Save act on the editor pool. The title is derived each
// frame from app.tabs: a stored frame-arena slice would dangle.
pub const State = struct {
    open: bool = false,
    index: usize = 0,
};

fn dismiss(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.tab_close.open = false;
}

// Discard: close the tab without saving (drops its working copy).
fn dont_save(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const i = app.tab_close.index;
    app.tab_close.open = false;
    tabs.close(app, i);
}

// Save: a saved tab persists in place and closes; a draft needs a destination, so
// open the picker with close_after set (it closes the tab once it commits).
fn do_save(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const i = app.tab_close.index;
    app.tab_close.open = false;
    if (i >= app.open_count) return;
    app.active_tab = i; // already active (request_close activated it), but be explicit
    if (app.open_tabs[i].draft) {
        app.save_dialog.close_after = true;
        save_request_dialog.open(app);
    } else {
        save.save_active(app);
        tabs.close(app, i);
    }
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.tab_close.open) return null;
    // Escape is Cancel, as it closes every other dialog; the key is spent. The dialog is still
    // this frame's, so no dialog under it sees the same key; the next frame is drawn without it.
    for (zigui.key_presses()) |ev| if (ev.code == .escape) {
        dismiss(app);
        app.escape_spent = true;
        zigui.request_redraw_after(0);
        break;
    } else if (ev.code == .enter and !ev.mods.cmd) {
        // Enter is Save Changes, the default button. The save changes the store and the
        // tabs in the middle of the frame (the tab this dialog names may be gone), so the
        // frame's tabs are resolved again and the dialog is not built.
        do_save(app);
        app.tabs = tabs.resolve_all(f, app);
        app.escape_spent = true;
        zigui.request_redraw_after(0);
        return null;
    };
    const i = app.tab_close.index;
    // Resolve the title fresh against the current tree.
    const raw = tabs.resolve_title(f, app, i);
    const title = if (raw.len > 0) raw else "Untitled Request";
    const desc = std.fmt.allocPrint(f.arena, "{s} has unsaved changes that will be lost if you don't save.", .{title}) catch
        "This tab has unsaved changes that will be lost if you don't save.";
    return zigui.dialog(.{
        .title = "Save changes?",
        .description = desc,
        .width = 512,
        // The kit right-aligns actions (Save Changes = primary, rightmost).
        .actions = &.{
            .{ .label = "Cancel", .variant = .outline, .on_click = dismiss },
            .{ .label = "Don't Save", .variant = .ghost, .on_click = dont_save },
            .{ .label = "Save Changes", .variant = .default, .on_click = do_save },
        },
        .on_dismiss = dismiss,
    });
}
