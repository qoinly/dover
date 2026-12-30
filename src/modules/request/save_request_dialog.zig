const std = @import("std");
const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const modal = @import("../../core/widget/modal.zig");
const crud = @import("../../modules/collections/crud.zig");
const tabs = @import("../tabs/tabs.zig");

const NAME_ID: u32 = 20;
const SEARCH_ID: u32 = 21;
const MAX_ID = 64;
const MAX_PATH = 128;

// The "Save Request" modal: name field + a collection/folder destination tree.
// The name and search inputs have distinct ids so the single native editor reseeds when focus
// moves between them.
pub const State = struct {
    open: bool = false,
    // Set when the dialog was opened by a close-dirty confirm for a draft: after the
    // save commits, close the tab. Cleared on any close so a later plain save can't
    // inherit it.
    close_after: bool = false,
    name: zigui.TextField = .{},
    search: zigui.TextField = .{},
    // Which of the two fields has the keyboard: a press on one, or Tab, moves it.
    focus: u32 = NAME_ID,
    // Enter in a field is Save, the dialog's default button, a moment after the key: when
    // the Enter that is waiting came (ms, 0 for none), and when the last Enter of any kind did.
    // A key held down sends Enter over and over; such a run saves nothing, so an Enter still
    // held from what opened the dialog cannot save before a name was looked at.
    enter_ms: i64 = 0,
    last_enter_ms: i64 = 0,
    tree_scroll: zigui.ScrollState = .{},
    sel_id: [MAX_ID]u8 = undefined,
    sel_id_len: usize = 0,
    sel_path: [MAX_PATH]u8 = undefined,
    sel_path_len: usize = 0,

    fn set_sel(self: *State, id: []const u8, path: []const u8) void {
        const n = @min(id.len, self.sel_id.len);
        @memcpy(self.sel_id[0..n], id[0..n]);
        self.sel_id_len = n;
        const pn = @min(path.len, self.sel_path.len);
        @memcpy(self.sel_path[0..pn], path[0..pn]);
        self.sel_path_len = pn;
    }
    // Another workspace is open: the destination picked in the last one means nothing here.
    pub fn reset(self: *State) void {
        self.open = false;
        self.close_after = false;
        self.clear_sel();
    }
    fn clear_sel(self: *State) void {
        self.sel_id_len = 0;
        self.sel_path_len = 0;
    }
    fn sel_id_slice(self: *const State) []const u8 {
        return self.sel_id[0..self.sel_id_len];
    }
    fn sel_path_slice(self: *const State) []const u8 {
        return self.sel_path[0..self.sel_path_len];
    }
};

fn close(app: *App) void {
    app.save_dialog.open = false;
    app.save_dialog.close_after = false; // abandoning the save abandons the pending close
}

// Create the named request in the chosen destination and open it. Kept open with a
// toast when there is no name or destination.
fn commit(app: *App) void {
    const s = &app.save_dialog;
    if (!app.store_ok) return;
    const name = s.name.slice();
    if (name.len == 0) return app.toast("Name the request first", .destructive);
    const dest_slice = if (s.sel_id_len > 0) s.sel_id_slice() else (crud.default_parent(app) orelse
        return app.toast("Create a collection first", .default));
    // Copy the destination: create reloads the store and frees the arena the slice
    // (a picked node or default_parent's collection) points into.
    var dest_buf: [MAX_ID]u8 = undefined;
    const dn = @min(dest_slice.len, dest_buf.len);
    @memcpy(dest_buf[0..dn], dest_slice[0..dn]);

    // Create the request at the destination with the draft's method, then overlay
    // the draft's edited content (url/body/kv/auth/scripts) onto it and persist.
    const nid = app.store.create_request(dest_buf[0..dn], name, app.editors.method, app.editors.protocol) catch
        return app.toast("Couldn't save the request", .destructive);
    var id_buf: [MAX_ID]u8 = undefined; // the returned id lives in id_scratch; copy it
    const in = @min(nid.len, id_buf.len);
    @memcpy(id_buf[0..in], nid[0..in]);
    app.workspace = app.store.workspace;

    const base = model.Request{ .id = id_buf[0..in], .name = name, .method = app.editors.method, .url = "" };
    app.store.update_request(app.editors.apply_to(&base)) catch {};
    app.workspace = app.store.workspace;

    // Turn the active draft into this saved request in place (don't spawn another
    // tab); if the dialog was opened without an active draft, open it.
    const converted = tabs.active_is_draft(app);
    if (converted) tabs.convert_draft(app, app.active_tab, id_buf[0..in]) else tabs.open(app, id_buf[0..in]);
    app.collections.select(id_buf[0..in]);
    app.collections.expand(dest_buf[0..dn]);
    s.open = false;
    s.clear_sel();
    // Opened from a close-dirty confirm: the draft is saved now, so close its tab.
    if (s.close_after and converted) tabs.close(app, app.active_tab);
    s.close_after = false;
    app.toast("Request saved", .success);
}

fn new_folder_clicked(app: *App) void {
    const s = &app.save_dialog;
    if (!app.store_ok) return;
    const dest_slice = if (s.sel_id_len > 0) s.sel_id_slice() else (crud.default_parent(app) orelse
        return app.toast("Create a collection first", .default));
    var dest_buf: [MAX_ID]u8 = undefined;
    const dn = @min(dest_slice.len, dest_buf.len);
    @memcpy(dest_buf[0..dn], dest_slice[0..dn]);
    const nid = app.store.create_folder(dest_buf[0..dn], "New Folder") catch
        return app.toast("Couldn't create the folder", .destructive);
    app.workspace = app.store.workspace;
    s.set_sel(nid, "New Folder"); // nid is id_scratch: copy into the owned buffer now
}

// Cmd+S opens the save dialog; called only while no modal owns the keyboard.
pub fn open_shortcut(app: *App) void {
    for (zigui.key_presses()) |ev| {
        if (ev.mods.cmd and ev.code == .char and (ev.ch == 's' or ev.ch == 'S')) open(app);
    }
}

const NOT_OPEN = "Not saved: this workspace couldn't be opened. Switch to or create another before closing Dover to keep the draft.";

// Open + seed the name to "Untitled Request", and default the destination to the
// tree's selected container (or the first collection) so Save works without a pick.
pub fn open(app: *App) void {
    if (!app.store_ok) {
        app.save_dialog.close_after = false; // the draft's tab stays
        return app.toast(NOT_OPEN, .destructive);
    }
    app.save_dialog.open = true;
    app.save_dialog.focus = NAME_ID;
    app.save_dialog.enter_ms = 0;
    app.save_dialog.last_enter_ms = 0;
    app.save_dialog.name.set("Untitled Request");
    if (app.save_dialog.sel_id_len == 0) {
        if (crud.default_parent(app)) |p| app.save_dialog.set_sel(p, crud.find_name(app, p) orelse "");
    }
}

fn focus_name(app: *App) void {
    app.save_dialog.focus = NAME_ID;
}

fn focus_search(app: *App) void {
    app.save_dialog.focus = SEARCH_ID;
}

// Tab and Shift+Tab move between the dialog's two fields, and Enter is Save, the default
// button. True when it took the key.
pub fn field_special(app: *App, k: zigui.FieldKey) bool {
    const s = &app.save_dialog;
    if (!s.open) return false;
    switch (k) {
        .tab, .shift_tab => s.focus = other_field(s.focus),
        .enter => {
            // Saved by enter_save, which can put the frame's tabs right.
            const now = now_ms(app);
            s.enter_ms = waiting_enter(s.last_enter_ms, now);
            s.last_enter_ms = now;
            zigui.request_redraw_after(@as(f64, @floatFromInt(ENTER_WAIT_MS + 10)) / 1000.0);
        },
        else => return false,
    }
    return true;
}

// Save for an Enter a field reported. The save changes the store and the tabs in the middle
// of a frame, so the frame's tabs are resolved again, as after any save a key starts.
pub fn enter_save(f: *Frame, app: *App) void {
    const s = &app.save_dialog;
    if (s.enter_ms == 0) return;
    if (!s.open) {
        s.enter_ms = 0;
        return;
    }
    if (!enter_due(s.enter_ms, now_ms(app))) return zigui.request_redraw_after(0.02);
    s.enter_ms = 0;
    commit(app);
    app.tabs = tabs.resolve_all(f, app);
}

// How close two Enters are when the second is the key repeating, and how long one waits to
// be sure it is not the first of such a run. A repeat comes every 30 ms or so at the usual
// rates; a person pressing twice is slower than the first and faster than no desktop's delay
// before repeating.
const ENTER_RUN_MS: i64 = 150;
const ENTER_WAIT_MS: i64 = 120;

// The Enter that now waits to save: this one, unless it follows the last so closely that the
// key is held down, which waits for nothing. Never 0 for a real Enter (0 means none).
fn waiting_enter(last: i64, now: i64) i64 {
    if (last != 0 and now - last >= 0 and now - last < ENTER_RUN_MS) return 0;
    return @max(now, 1);
}

fn enter_due(waiting: i64, now: i64) bool {
    std.debug.assert(waiting != 0);
    return now - waiting >= ENTER_WAIT_MS or now < waiting; // a clock set back does not hold it
}

test "one enter saves after a moment; a held key's run of them saves nothing" {
    // A press on its own: waits, then is due.
    const one = waiting_enter(0, 5000);
    try std.testing.expectEqual(@as(i64, 5000), one);
    try std.testing.expect(!enter_due(one, 5000 + ENTER_WAIT_MS - 1));
    try std.testing.expect(enter_due(one, 5000 + ENTER_WAIT_MS));
    // A key held from before the dialog opened: its first repeat waits, the next one, 30 ms
    // on, takes it back, and so does every one after.
    const first = waiting_enter(0, 9000);
    try std.testing.expect(first != 0 and !enter_due(first, 9030));
    try std.testing.expectEqual(@as(i64, 0), waiting_enter(9000, 9030));
    try std.testing.expectEqual(@as(i64, 0), waiting_enter(9030, 9060));
    // Released, then pressed again a while later: a press on its own.
    try std.testing.expect(waiting_enter(9060, 9400) != 0);
    // The clock at zero is still a real Enter.
    try std.testing.expect(waiting_enter(0, 0) != 0);
}

fn now_ms(app: *App) i64 {
    const ns = std.Io.Timestamp.now(app.sys.io, .awake).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

fn other_field(focus: u32) u32 {
    std.debug.assert(focus == NAME_ID or focus == SEARCH_ID);
    return if (focus == NAME_ID) SEARCH_ID else NAME_ID;
}

test "tab moves between the name and the search field, either way" {
    try std.testing.expectEqual(SEARCH_ID, other_field(NAME_ID));
    try std.testing.expectEqual(NAME_ID, other_field(SEARCH_ID));
}

const Pick = struct { app: *App, id: []const u8, path: []const u8 };

fn on_pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    p.app.save_dialog.set_sel(p.id, p.path);
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.save_dialog.open) return null;
    const t = f.theme;
    return modal.centered(f, .{
        .width = 768, // max-w-3xl
        .height = @min(@as(f32, 560), f.size.height * 0.8),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        header(f),
        divider(t),
        name_section(f, app),
        divider(t),
        search_row(f, app),
        tree(f, app),
        divider(t),
        footer(f, app),
    });
}

fn header(f: *Frame) *Node {
    _ = f;
    return zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 3 } }, &.{
        zigui.text("Save Request", .{ .size = 16, .weight = .semi_bold }),
        zigui.text("Pick a collection or folder to save this request.", .{ .size = 12, .muted = true }),
    });
}

fn name_section(f: *Frame, app: *App) *Node {
    const s = &app.save_dialog;
    return zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 8 } }, &.{
        zigui.text("Request name", .{ .size = 12, .muted = true }),
        zigui.text_input(&s.name, .{
            .placeholder = "Untitled Request",
            .id = NAME_ID,
            .focused = s.focus == NAME_ID,
            .on_focus = zigui.on(App, focus_name),
        }),
        save_to(f, app),
    });
}

fn save_to(f: *Frame, app: *App) *Node {
    _ = f;
    const s = &app.save_dialog;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 6 } }, &.{
        zigui.text("Save to:", .{ .size = 12, .muted = true }),
        if (s.sel_path_len > 0)
            zigui.text(s.sel_path_slice(), .{ .size = 12, .weight = .medium })
        else
            zigui.text("No destination selected", .{ .size = 12, .muted = true }),
    });
}

fn search_row(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const s = &app.save_dialog;
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .height = 42, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, &.{
            zigui.icon(.search, .{ .size = 14, .color = t.muted_foreground }),
            zigui.col(.{ .grow = 1 }, &.{
                zigui.text_input(&s.search, .{
                    .placeholder = "Search collection or folder",
                    .id = SEARCH_ID,
                    .focused = s.focus == SEARCH_ID,
                    .on_focus = zigui.on(App, focus_search),
                }),
            }),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn tree(f: *Frame, app: *App) *Node {
    const q = app.save_dialog.search.slice();
    var rows: std.ArrayList(*Node) = .empty;
    for (app.workspace.collections) |*c| {
        if (matches(c.name, q)) rows.append(f.arena, tree_row(f, app, c.id, c.name, 0)) catch {};
        for (c.folders) |*fld| {
            if (matches(fld.name, q)) rows.append(f.arena, tree_row(f, app, fld.id, fld.name, 1)) catch {};
        }
    }
    const body = zigui.col(.{ .pad = .{ .px = 6 }, .gap = .{ .px = 1 } }, rows.toOwnedSlice(f.arena) catch &.{});
    return zigui.scroll(&app.save_dialog.tree_scroll, .{ .grow = 1, .bar = .auto }, body);
}

// Case-insensitive substring; an empty query matches everything.
fn matches(name: []const u8, q: []const u8) bool {
    if (q.len == 0) return true;
    if (q.len > name.len) return false;
    var i: usize = 0;
    while (i + q.len <= name.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(name[i .. i + q.len], q)) return true;
    }
    return false;
}

fn tree_row(f: *Frame, app: *App, id: []const u8, name: []const u8, depth: usize) *Node {
    const t = f.theme;
    const sel = std.mem.eql(u8, app.save_dialog.sel_id_slice(), id);
    const p = f.arena.create(Pick) catch unreachable;
    p.* = .{ .app = app, .id = id, .path = name };
    return zigui.row(.{
        .height = 30,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 8 },
        .radius = 6,
        .bg = if (sel) t.accent else null,
        .hover_bg = if (sel) null else zigui.mix(t.background, t.muted, 0.4),
        .on_click = on_pick,
        .click_ctx = p,
    }, &.{
        zigui.col(.{ .width = @as(f32, @floatFromInt(depth)) * 16, .shrink = 0 }, &.{}),
        zigui.col(.{ .shrink = 0 }, &.{zigui.icon(.folder, .{ .size = 14, .color = t.muted_foreground })}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(name, .{ .size = 13, .color = if (sel) t.accent_foreground else t.foreground, .truncate = true })}),
    });
}

fn footer(f: *Frame, app: *App) *Node {
    _ = f;
    _ = app;
    return zigui.row(.{ .height = 52, .cross = .center, .pad = .{ .px = 16 }, .justify = .space_between }, &.{
        btn.button("New Folder", .{ .variant = .ghost, .size = .sm, .icon = .folder, .on_click = zigui.on(App, new_folder_clicked) }),
        zigui.row(.{ .gap = .{ .px = 8 } }, &.{
            btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) }),
            btn.button("Save", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, commit) }),
        }),
    });
}

fn divider(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .bg = t.border }, &.{});
}

test "a draft in a workspace that couldn't be opened stays, and Save says why" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    app.tabs = &.{.{ .id = "draft-1", .kind = .request, .title = "", .draft = true }};
    app.save_dialog.close_after = true;
    @import("save.zig").save_active(app);
    try std.testing.expect(!app.save_dialog.open and !app.save_dialog.close_after);
    try std.testing.expectEqualStrings(NOT_OPEN, app.toasts[0].text);
}
