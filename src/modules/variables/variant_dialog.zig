const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const modal = @import("../../core/widget/modal.zig");
const ids = @import("../../store/ids.zig");
const tabs = @import("../tabs/tabs.zig");

// The name dialog for creating or renaming a variant (a small modal over the
// Variables panel). Add creates the variant + selects it; Rename retitles the active one.

const NAME_ID: u32 = 8000;

pub const State = struct {
    open: bool = false,
    renaming: bool = false,
    id: [ids.SAFE_MAX]u8 = undefined,
    id_len: usize = 0,
    name: zigui.TextField = .{},
    focused: bool = false,

    fn variant_id(self: *const State) []const u8 {
        return self.id[0..self.id_len];
    }
};

fn active(app: *App) ?model.Tab {
    if (app.active_tab >= app.tabs.len) return null;
    const t = app.tabs[app.active_tab];
    return if (t.kind == .variables) t else null;
}

pub fn open_add(app: *App) void {
    const s = &app.variant_dialog;
    s.renaming = false;
    s.id_len = 0;
    s.name.set("");
    s.focused = true;
    s.open = true;
}

pub fn open_rename(app: *App) void {
    const tab = active(app) orelse return;
    if (tab.variant_id.len == 0 or !app.vars_ok) return;
    const s = &app.variant_dialog;
    s.renaming = true;
    const n = @min(tab.variant_id.len, s.id.len);
    @memcpy(s.id[0..n], tab.variant_id[0..n]);
    s.id_len = n;
    for (app.var_store.variants.items) |v| if (std.mem.eql(u8, v.id, tab.variant_id)) s.name.set(v.name[0..@min(v.name.len, s.name.buf.len)]);
    s.focused = true;
    s.open = true;
}

fn close(app: *App) void {
    app.variant_dialog.open = false;
    app.variant_dialog.focused = false;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    const s = &app.variant_dialog;
    if (!s.open) return null;
    return modal.centered(f, .{ .width = 360, .on_dismiss = zigui.on(App, close), .ctx = app }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 12 } }, &.{
            zigui.text(if (s.renaming) "Rename variant" else "Add variant", .{ .size = 16, .weight = .semi_bold }),
            zigui.text_input(&s.name, .{
                .id = NAME_ID,
                .size = .default,
                .placeholder = "Variant name",
                .focused = s.focused,
                .on_focus = zigui.on(App, on_focus),
                .ctx = app,
            }),
            zigui.row(.{ .justify = .flex_end, .gap = .{ .px = 8 } }, &.{
                zigui.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) }),
                zigui.button(if (s.renaming) "Rename" else "Add", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, submit) }),
            }),
        }),
    });
}

fn on_focus(app: *App) void {
    app.variant_dialog.focused = true;
}

fn submit(app: *App) void {
    const s = &app.variant_dialog;
    const name = std.mem.trim(u8, s.name.slice(), " ");
    if (name.len == 0 or !app.vars_ok) return;
    if (s.renaming) {
        app.var_store.rename_variant(s.variant_id(), name) catch {
            app.toast("Couldn't rename variant", .destructive);
            return;
        };
    } else {
        const tab = active(app) orelse return close(app);
        const id = app.var_store.add_variant(tab.scope_type, tab.scope_id, name, &.{}) catch {
            app.toast("Couldn't add variant", .destructive);
            return;
        };
        tabs.set_active_variant(app, id);
    }
    close(app);
}
