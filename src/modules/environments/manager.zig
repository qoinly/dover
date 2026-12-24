const std = @import("std");
const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const modal = @import("../../core/widget/modal.zig");
const ids = @import("../../store/ids.zig");
const environments = @import("environments.zig");
const dvex_dialog = @import("dvex_dialog.zig");
const color = @import("color.zig");
const confirm_dialog = @import("../../core/widget/confirm_dialog.zig");
const undo_toast = @import("undo_toast.zig");

// The Environments manager modal: a rail of environments beside a panel that edits the
// selected one (name, color, variables).

const MAX_ROWS = 48; // variables per environment the editor buffers
const NAME_ID: u32 = 5000; // focus-cell ids, clear of the request editor's range
const KEY_BASE: u32 = 5100;

const var_rows = @import("../variables/var_rows.zig");
const Row = var_rows.Row;

pub const State = struct {
    open: bool = false,
    sel: [ids.SAFE_MAX]u8 = undefined, // selected environment id
    sel_len: usize = 0,
    scroll: zigui.ScrollState = .{}, // variable grid scroll
    // Editing buffer for the selected environment (loaded lazily, flushed on blur /
    // switch / close). `rows` is `undefined` by default so App's zero-init doesn't
    // bake ~25 KB of field buffers into the binary (the editor-pool pattern).
    name: zigui.TextField = .{},
    rows: [MAX_ROWS]Row = undefined,
    row_count: usize = 0,
    loaded: [ids.SAFE_MAX]u8 = undefined, // which env's buffer is loaded
    loaded_len: usize = 0,
    focused: u32 = 0, // focused cell id (0 = none)
    rev: u64 = 0, // app.vars_rev() the buffer was read at
    file: u64 = 0, // the store's file (VarStore.file_id) the buffer was read from
    name_base: u64 = 0, // the name as read, hashed: only an edit of it is written back
    // A stored name longer than the field holds: its length, and the name is shown read-only and
    // never renamed from here (the field would hold it cut). 0 when it fits.
    name_cut: usize = 0,
    tabbing: bool = false, // this dialog asked the focused field to hand Tab over

    pub fn sel_id(self: *const State) []const u8 {
        return self.sel[0..self.sel_len];
    }
    fn loaded_id(self: *const State) []const u8 {
        return self.loaded[0..self.loaded_len];
    }
};

// Tab in a field moves on, as a form does: the name to the first key, a key to its value, a
// value to the next row's key; Shift+Tab goes back the same way. True when it took the key;
// the last value lets Tab go, and the name lets Shift+Tab go.
pub fn field_special(app: *App, k: zigui.FieldKey) bool {
    const s = &app.env_manager;
    // Not while the passphrase dialog sits over the manager: its fields have the keyboard.
    if (!s.open or app.dvex_dialog.open) return false;
    const next = switch (k) {
        .tab => tab_from(s.focused, s.row_count),
        .shift_tab => tab_back(s.focused, s.row_count),
        else => return false,
    } orelse return false;
    s.focused = next;
    return true;
}

// A single-line field keeps Tab to itself unless asked to hand it over: ask while one of
// these fields has focus, and let go once none does or the dialog closes.
// Runs every frame, the dialog closed too, so a close with a field focused lets go at once:
// the flag is zigui's, and left on it would take Tab from every one-line field in the app.
pub fn keep_tab(s: *State) void {
    keep_tab_with(s, zigui.set_field_intercept);
}

fn keep_tab_with(s: *State, comptime set: fn (bool) void) void {
    const want = s.open and (s.focused == NAME_ID or s.focused >= KEY_BASE);
    std.debug.assert(!want or s.focused != 0);
    if (want == s.tabbing) return;
    s.tabbing = want;
    set(want);
}

test "closing the manager with a field focused hands Tab back on the next frame" {
    const Flag = struct {
        var on = false;
        fn set(v: bool) void {
            on = v;
        }
    };
    var s: State = .{ .open = true, .focused = NAME_ID };
    keep_tab_with(&s, Flag.set);
    try std.testing.expect(Flag.on);
    s.open = false; // closed, the name field still marked focused
    keep_tab_with(&s, Flag.set);
    try std.testing.expect(!Flag.on);
    keep_tab_with(&s, Flag.set); // nothing more to say
    try std.testing.expect(!Flag.on);
}

fn tab_from(focused: u32, rows: usize) ?u32 {
    std.debug.assert(rows <= MAX_ROWS);
    const end = KEY_BASE + @as(u32, @intCast(rows)) * 2;
    if (focused == NAME_ID) return if (rows > 0) KEY_BASE else null;
    if (focused < KEY_BASE or focused + 1 >= end) return null;
    std.debug.assert(focused + 1 < end);
    return focused + 1;
}

fn tab_back(focused: u32, rows: usize) ?u32 {
    std.debug.assert(rows <= MAX_ROWS);
    const end = KEY_BASE + @as(u32, @intCast(rows)) * 2;
    if (focused < KEY_BASE or focused >= end) return null; // the name, or nothing focused
    if (focused == KEY_BASE) return NAME_ID;
    std.debug.assert(focused > KEY_BASE);
    return focused - 1;
}

test "shift+tab walks back: a value to its key, a key to the row before, then the name" {
    try std.testing.expectEqual(@as(?u32, KEY_BASE), tab_back(KEY_BASE + 1, 2));
    try std.testing.expectEqual(@as(?u32, KEY_BASE + 1), tab_back(KEY_BASE + 2, 2));
    try std.testing.expectEqual(@as(?u32, NAME_ID), tab_back(KEY_BASE, 2));
    try std.testing.expectEqual(@as(?u32, null), tab_back(NAME_ID, 2)); // the name lets it go
    try std.testing.expectEqual(@as(?u32, null), tab_back(0, 2)); // nothing focused
    try std.testing.expectEqual(@as(?u32, null), tab_back(KEY_BASE + 4, 2)); // past the rows
    // Back is forward undone, over every step of a two-row table.
    var at: u32 = NAME_ID;
    while (tab_from(at, 2)) |next| : (at = next) {
        try std.testing.expectEqual(@as(?u32, at), tab_back(next, 2));
    }
}

test "tab walks the name, then each key and its value, and leaves the last value" {
    try std.testing.expectEqual(@as(?u32, KEY_BASE), tab_from(NAME_ID, 2));
    try std.testing.expectEqual(@as(?u32, null), tab_from(NAME_ID, 0));
    try std.testing.expectEqual(@as(?u32, KEY_BASE + 1), tab_from(KEY_BASE, 2)); // key to value
    try std.testing.expectEqual(@as(?u32, KEY_BASE + 2), tab_from(KEY_BASE + 1, 2)); // to the next key
    try std.testing.expectEqual(@as(?u32, null), tab_from(KEY_BASE + 3, 2)); // the last value
    try std.testing.expectEqual(@as(?u32, null), tab_from(0, 2)); // nothing focused
}

pub fn open(app: *App) void {
    app.env_manager.open = true;
    app.env_manager.loaded_len = 0; // read afresh: the store may have changed while closed
    if (app.vars_ok) {
        const active = app.var_store.active_environment;
        if (active.len > 0) return set_sel(app, active);
        if (app.var_store.environments.items.len > 0) return set_sel(app, app.var_store.environments.items[0].id);
    }
    app.env_manager.sel_len = 0;
}

fn close(app: *App) void {
    commit(app); // persist any pending edit before closing
    prune_empty(app); // drop any never-filled "Add Variable" rows
    app.env_manager.open = false;
}

// Remove the loaded env's variables that still have an empty key (an abandoned
// "Add Variable"): a keyless variable can never be referenced, so it is noise.
fn prune_empty(app: *App) void {
    const s = &app.env_manager;
    if (!app.vars_ok or s.loaded_len == 0) return;
    var again = true;
    while (again) {
        again = false;
        for (app.var_store.variables.items) |v| {
            if (v.scope_type == .environment and std.mem.eql(u8, v.scope_id, s.loaded_id()) and v.key.len == 0) {
                _ = app.var_store.remove_var(v.id) catch {};
                again = true;
                break;
            }
        }
    }
}

fn blur(app: *App) void {
    app.env_manager.focused = 0;
}

fn set_sel(app: *App, id: []const u8) void {
    const n = @min(id.len, app.env_manager.sel.len);
    @memcpy(app.env_manager.sel[0..n], id[0..n]);
    app.env_manager.sel_len = n;
}

// Selected environment, or null (nothing selected / it was deleted).
fn selected(app: *App) ?model.Environment {
    if (!app.vars_ok or app.env_manager.sel_len == 0) return null;
    for (app.var_store.environments.items) |env| {
        if (std.mem.eql(u8, env.id, app.env_manager.sel_id())) return env;
    }
    return null;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.env_manager.open) return null;
    const t = f.theme;
    // A stale selection (deleted, or a workspace switch) falls back to the first env.
    if (app.env_manager.sel_len > 0 and selected(app) == null) {
        if (app.vars_ok and app.var_store.environments.items.len > 0)
            set_sel(app, app.var_store.environments.items[0].id)
        else
            app.env_manager.sel_len = 0;
    }
    ensure(app); // load the selected env's edit buffer if the selection or the store changed
    if (app.env_manager.focused == 0) commit(app); // once focus rests, persist blur edits
    app.env_manager.rev = app.vars_rev();
    return modal.centered(f, .{
        // Wide so long values (URLs, UUIDs, tokens) fit their fields; capped, and narrower
        // on a small window.
        .width = @min(@as(f32, 1040), f.size.width * 0.92),
        .height = @min(@as(f32, 560), f.size.height * 0.85),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        header(),
        rule(t),
        zigui.row(.{ .grow = 1 }, &.{
            rail(f, app),
            rule_v(t),
            panel(f, app),
        }),
        rule(t),
        footer(),
    });
}

fn header() *Node {
    return zigui.row(.{ .pad = .{ .px = 20 }, .cross = .flex_start, .justify = .space_between }, &.{
        zigui.col(.{ .gap = .{ .px = 3 } }, &.{
            zigui.text("Environments", .{ .size = 16, .weight = .semi_bold }),
            zigui.text("Values expand {{name}} in the URL, headers, body, and auth.", .{ .size = 13, .muted = true }),
        }),
        btn.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Close environments", .on_click = zigui.on(App, close) }),
    });
}

fn rail(f: *Frame, app: *App) *Node {
    var rows: std.ArrayList(*Node) = .empty;
    if (app.vars_ok) for (app.var_store.environments.items) |env| {
        rows.append(f.arena, env_row(f, app, env)) catch {};
    };
    if (rows.items.len == 0) {
        rows.append(f.arena, zigui.col(.{ .pad = .{ .px = 10 } }, &.{
            zigui.text("No environments yet.", .{ .size = 12, .muted = true }),
        })) catch {};
    }
    // No section label: the modal title already says Environments. The add button is a
    // custom row so it can stretch; the button kit sizes to content.
    return zigui.col(.{ .width = 220, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, &.{
        add_button(f, app),
        zigui.scroll(&app.env_manager.scroll, .{ .grow = 1 }, zigui.col(.{ .gap = .{ .px = 2 } }, rows.toOwnedSlice(f.arena) catch &.{})),
    });
}

fn add_button(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = 34,
        .cross = .center,
        .justify = .center,
        .gap = .{ .px = 6 },
        .radius = 6,
        .border = t.input,
        .border_width = 1,
        .hover_bg = zigui.mix(t.background, t.muted, 0.5),
        .on_click = zigui.on(App, create),
        .click_ctx = app,
    }, &.{
        zigui.icon(.plus, .{ .size = 14, .color = t.foreground }),
        zigui.text("Add Environment", .{ .size = 13 }),
    });
}

const Pick = struct { app: *App, id: []const u8 };
fn pick(ctx: *Pick) void {
    set_sel(ctx.app, ctx.id);
}

fn env_row(f: *Frame, app: *App, env: model.Environment) *Node {
    const t = f.theme;
    const active = std.mem.eql(u8, env.id, app.env_manager.sel_id());
    const p = f.arena.create(Pick) catch unreachable;
    p.* = .{ .app = app, .id = env.id };
    return zigui.row(.{
        .height = 34,
        .pad = .{ .px = 10 },
        .radius = 6,
        .cross = .center,
        .gap = .{ .px = 9 },
        .bg = if (active) zigui.mix(t.background, t.muted, 0.6) else null,
        .hover_bg = if (active) null else zigui.mix(t.background, t.muted, 0.35),
        .on_click = zigui.on(Pick, pick),
        .click_ctx = p,
    }, &.{
        dot(color.resolve(env.color)),
        zigui.row(.{ .grow = 1, .basis = 0, .cross = .center }, &.{
            zigui.text(shown_name(&app.env_manager, env), .{ .size = 13, .color = if (active) t.foreground else t.muted_foreground, .truncate = true }),
        }),
    });
}

// The name as the person is typing it, for the environment being edited: the store has the
// new name only once the field lets go.
fn shown_name(s: *const State, env: model.Environment) []const u8 {
    std.debug.assert(s.loaded_len <= s.loaded.len);
    const editing = std.mem.eql(u8, env.id, s.loaded_id());
    if (!editing or s.name.len == 0 or s.name_cut > 0) return env.name;
    std.debug.assert(s.name.len <= s.name.buf.len);
    return s.name.slice();
}

test "a name too long for the field shows as stored, never as the field holds it" {
    var s: State = .{};
    const n = s.name.buf.len + 10;
    const name = try std.testing.allocator.alloc(u8, n);
    defer std.testing.allocator.free(name);
    @memset(name, 'n');
    const env: model.Environment = .{ .id = "e1", .name = name };
    @memcpy(s.loaded[0..2], "e1");
    s.loaded_len = 2;
    set_field(&s.name, env.name);
    s.name_cut = n;
    try std.testing.expectEqual(n, shown_name(&s, env).len);
}

test "the list shows the name being typed for the environment being edited" {
    var s: State = .{};
    @memcpy(s.loaded[0..2], "e1");
    s.loaded_len = 2;
    s.name.set("Prod EU");
    const e1: model.Environment = .{ .id = "e1", .name = "Production" };
    const e2: model.Environment = .{ .id = "e2", .name = "Staging" };
    try std.testing.expectEqualStrings("Prod EU", shown_name(&s, e1));
    try std.testing.expectEqualStrings("Staging", shown_name(&s, e2));
    s.name.set(""); // cleared while typing: the stored name until there is one
    try std.testing.expectEqualStrings("Production", shown_name(&s, e1));
}

fn dot(c: zigui.Rgba) *Node {
    return zigui.col(.{ .width = 9, .height = 9, .radius = 5, .bg = c }, &.{});
}

fn create(app: *App) void {
    if (!app.vars_ok) return;
    const key = color.nth_key(app.var_store.environments.items.len);
    const id = app.var_store.add_environment("New Environment", key) catch {
        app.toast("Couldn't create the environment", .destructive);
        return;
    };
    set_sel(app, id);
}

fn panel(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const env = selected(app) orelse return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .gap = .{ .px = 4 } }, &.{
        zigui.text("No environment selected", .{ .size = 14, .weight = .semi_bold }),
        zigui.text("Add one with the button on the left.", .{ .size = 13, .muted = true }),
    });
    // Clicking the panel (not a cell) blurs the focused field, committing its edit.
    return zigui.col(.{ .grow = 1, .pad = .{ .px = 20 }, .gap = .{ .px = 16 }, .on_click = zigui.on(App, blur), .click_ctx = app }, &.{
        zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 12 } }, &.{
            name_cell(f, app),
            btn.button("Delete", .{ .variant = .outline, .size = .sm, .icon = .trash, .on_click = zigui.on(App, ask_delete) }),
        }),
        swatches(f, app, env),
        rule(t),
        grid(f, app),
    });
}

fn swatches(f: *Frame, app: *App, env: model.Environment) *Node {
    const t = f.theme;
    var rowk: std.ArrayList(*Node) = .empty;
    for (color.swatches) |sw| {
        const chosen = std.mem.eql(u8, sw.key, env.color);
        const rc = f.arena.create(Recolor) catch unreachable;
        rc.* = .{ .app = app, .key = sw.key };
        rowk.append(f.arena, zigui.row(.{
            .width = 22,
            .height = 22,
            .radius = 11,
            .cross = .center,
            .justify = .center,
            .border = if (chosen) t.foreground else null,
            .border_width = if (chosen) 2 else 0,
            .on_click = zigui.on(Recolor, do_recolor),
            .click_ctx = rc,
            .semantics = &.{ .role = .radio, .label = sw.key, .flags = .{ .checked = if (chosen) .on else .off } },
        }, &.{
            zigui.col(.{ .width = 14, .height = 14, .radius = 7, .bg = zigui.Rgba.from_hex(sw.hex) }, &.{}),
        })) catch {};
    }
    return zigui.col(.{ .gap = .{ .px = 8 } }, &.{
        zigui.text("Color", .{ .size = 12, .muted = true }),
        zigui.row(.{ .gap = .{ .px = 8 }, .cross = .center }, rowk.toOwnedSlice(f.arena) catch &.{}),
    });
}

const Recolor = struct { app: *App, key: []const u8 };
fn do_recolor(rc: *Recolor) void {
    rc.app.var_store.recolor_environment(rc.app.env_manager.sel_id(), rc.key) catch {
        rc.app.toast("Couldn't set the color", .destructive);
    };
}

var ask_title: [160]u8 = undefined;
var ask_env: [64]u8 = undefined;
var ask_env_len: usize = 0;
var ask_name: [64]u8 = undefined;
var ask_name_len: usize = 0;

fn ask_delete(app: *App) void {
    const id = app.env_manager.sel_id();
    if (id.len == 0 or id.len > ask_env.len) return;
    @memcpy(ask_env[0..id.len], id);
    ask_env_len = id.len;
    const name = env_name(app, id);
    ask_name_len = @min(name.len, ask_name.len);
    @memcpy(ask_name[0..ask_name_len], name[0..ask_name_len]);
    const title = std.fmt.bufPrint(&ask_title, "Delete \"{s}\"?", .{name}) catch "Delete this environment?";
    confirm_dialog.ask(app, title, "Its variables go with it. You can undo for a few seconds.", do_delete);
    app.confirm.confirm_label = "Delete";
}

fn env_name(app: *App, id: []const u8) []const u8 {
    for (app.var_store.environments.items) |e| if (std.mem.eql(u8, e.id, id)) return e.name;
    return "";
}

fn do_delete(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const id = ask_env[0..ask_env_len];
    if (id.len == 0) return;
    const u = app.var_store.remove_environment_undoable(id) catch {
        app.toast("Couldn't delete the environment", .destructive);
        return;
    };
    std.debug.assert(env_name(app, id).len == 0);
    var toast_buf: [96]u8 = undefined;
    const said = std.fmt.bufPrint(&toast_buf, "\"{s}\" deleted", .{ask_name[0..ask_name_len]}) catch "Environment deleted";
    environments.sync_name(app); // the active env may have been this one
    if (app.var_store.environments.items.len > 0)
        set_sel(app, app.var_store.environments.items[0].id)
    else
        app.env_manager.sel_len = 0;
    undo_toast.offer(app, said, u, id, undone);
}

fn undone(app: *App, id: []const u8) void {
    environments.sync_name(app);
    set_sel(app, id);
}

const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;
const ON_W: f32 = 34;
const SEC_W: f32 = 52; // "Secret" column
const TRASH_W: f32 = 34;
const ROW_H: f32 = 38;

fn name_cell(f: *Frame, app: *App) *Node {
    const s = &app.env_manager;
    if (s.name_cut > 0) {
        var buf: [64]u8 = undefined;
        const text = f.arena.dupe(u8, var_rows.too_long_text(&buf, s.name_cut)) catch "Too long to edit here";
        return zigui.row(.{ .grow = 1, .basis = 0, .min_width = 0, .cross = .center }, &.{zigui.text(text, .{ .size = 12, .muted = true, .truncate = true })});
    }
    return zigui.row(.{ .grow = 1, .basis = 0, .cross = .center }, &.{
        cell(f, app, &app.env_manager.name, NAME_ID, "Environment name", false),
    });
}

fn grid(f: *Frame, app: *App) *Node {
    const s = &app.env_manager;
    var rows: std.ArrayList(*Node) = .empty;
    for (s.rows[0..s.row_count], 0..) |*r, i| rows.append(f.arena, row_view(f, app, r, i)) catch {};
    rows.append(f.arena, add_row(f, app)) catch {};
    return zigui.col(.{ .grow = 1, .gap = .{ .px = 6 } }, &.{
        zigui.text("Variables", .{ .size = 12, .muted = true }),
        grid_header(f),
        zigui.scroll(&s.scroll, .{ .grow = 1 }, zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{})),
    });
}

fn grid_header(f: *Frame) *Node {
    _ = f;
    return zigui.row(.{ .height = 24, .cross = .center, .gap = .{ .px = 8 } }, &.{
        fixed(ON_W, zigui.text("On", .{ .size = 11, .muted = true })),
        grow_cell(zigui.text("Key", .{ .size = 11, .muted = true })),
        grow_cell(zigui.text("Value", .{ .size = 11, .muted = true })),
        fixed(SEC_W, zigui.text("Secret", .{ .size = 11, .muted = true })),
        zigui.col(.{ .width = TRASH_W }, &.{}),
    });
}

fn row_view(f: *Frame, app: *App, r: *Row, i: usize) *Node {
    const t = f.theme;
    const key_id = KEY_BASE + @as(u32, @intCast(i)) * 2;
    const val_id = key_id + 1;
    const on_rr = f.arena.create(RowRef) catch unreachable;
    on_rr.* = .{ .app = app, .i = i };
    const sec_rr = f.arena.create(RowRef) catch unreachable;
    sec_rr.* = .{ .app = app, .i = i };
    const del_rr = f.arena.create(RowRef) catch unreachable;
    del_rr.* = .{ .app = app, .i = i };
    return zigui.row(.{ .height = ROW_H, .cross = .center, .gap = .{ .px = 8 } }, &.{
        fixed(ON_W, check_box(f, named(f, "Enable", r), r.enabled, zigui.on(RowRef, toggle_on), on_rr)),
        if (r.key_overflow) too_long_cell(f, r) else cell(f, app, &r.key, key_id, "key", true),
        if (r.val_overflow) too_long_cell(f, r) else value_cell(f, app, r, val_id, i),
        fixed(SEC_W, check_box(f, named(f, "Secret", r), r.secret, zigui.on(RowRef, toggle_secret), sec_rr)),
        fixed(TRASH_W, icon_btn(f, .trash, named(f, "Delete", r), t.muted_foreground, zigui.on(RowRef, del_row), del_rr)),
    });
}

// A key or value longer than its field holds: shown as a note, never put in a field to edit.
fn too_long_cell(f: *Frame, r: *const Row) *Node {
    var buf: [64]u8 = undefined;
    const text = f.arena.dupe(u8, var_rows.too_long_text(&buf, r.stored_len)) catch "Too long to edit here";
    return zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{zigui.text(text, .{ .size = 12, .muted = true, .truncate = true })});
}

// A secret value is a password field: masked even while editing, with an eye toggle to
// reveal it (zigui's `.password` kind keeps its focused editor secure unless revealed).
fn value_cell(f: *Frame, app: *App, r: *Row, val_id: u32, i: usize) *Node {
    if (!r.secret) return cell(f, app, &r.value, val_id, "value", true);
    const vc = f.arena.create(ValCtx) catch return zigui.col(.{ .grow = 1, .basis = 0 }, &.{});
    vc.* = .{ .app = app, .id = val_id, .i = i };
    return zigui.col(.{ .grow = 1, .basis = 0 }, &.{
        zigui.text_input(&r.value, .{
            .id = val_id,
            .size = .sm,
            .placeholder = "value",
            .focused = app.env_manager.focused == val_id,
            .on_focus = zigui.on(ValCtx, val_focus),
            .ctx = vc,
            .font_family = MONO,
            .kind = .password,
            .reveal = r.revealed,
            .on_reveal_toggle = zigui.on(ValCtx, val_reveal),
        }),
    });
}

// Shared ctx for a secret value field: on_focus and on_reveal_toggle receive the
// same pointer, so one struct carries both the cell id and the row index.
const ValCtx = struct { app: *App, id: u32, i: usize };
fn val_focus(vc: *ValCtx) void {
    vc.app.env_manager.focused = vc.id;
}
fn val_reveal(vc: *ValCtx) void {
    const r = &vc.app.env_manager.rows[vc.i];
    r.revealed = !r.revealed;
}

// A row's control for a screen reader: the word and the variable's key ("Delete TOKEN").
fn named(f: *Frame, comptime word: []const u8, r: *const Row) []const u8 {
    const key = r.key.slice();
    if (key.len == 0) return word ++ " row";
    return std.fmt.allocPrint(f.arena, word ++ " {s}", .{key}) catch word;
}

fn icon_btn(f: *Frame, ic: zigui.Icon, name: []const u8, col: zigui.Rgba, cb: zigui.ClickFn, ctx: *RowRef) *Node {
    const t = f.theme;
    return zigui.row(.{
        .width = 26,
        .height = 26,
        .cross = .center,
        .justify = .center,
        .radius = 6,
        .hover_bg = zigui.mix(t.background, t.muted, 0.6),
        .on_click = cb,
        .click_ctx = ctx,
        .semantics = &.{ .label = name },
    }, &.{zigui.icon(ic, .{ .size = 14, .color = col })});
}

fn check_box(f: *Frame, name: []const u8, checked: bool, cb: zigui.ClickFn, ctx: *RowRef) *Node {
    const t = f.theme;
    return zigui.row(.{
        .width = 16,
        .height = 16,
        .cross = .center,
        .justify = .center,
        .radius = 4,
        .border = if (checked) null else t.input,
        .border_width = 1,
        .bg = if (checked) t.primary else null,
        .on_click = cb,
        .click_ctx = ctx,
        .semantics = &.{ .role = .checkbox, .label = name, .flags = .{ .checked = if (checked) .on else .off } },
    }, &.{
        if (checked) zigui.icon(.check, .{ .size = 11, .color = t.primary_foreground }) else zigui.col(.{}, &.{}),
    });
}

fn add_row(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{ .height = 42, .cross = .center }, &.{
        zigui.row(.{
            .height = 30,
            .cross = .center,
            .gap = .{ .px = 6 },
            .pad = .{ .px = 10 },
            .radius = 6,
            .border = t.input,
            .border_width = 1,
            .hover_bg = zigui.mix(t.background, t.muted, 0.5),
            .on_click = zigui.on(App, add_variable),
            .click_ctx = app,
        }, &.{
            zigui.icon(.plus, .{ .size = 13, .color = t.foreground }),
            zigui.text("Add Variable", .{ .size = 13 }),
        }),
    });
}

const CellFocus = struct { app: *App, id: u32 };
fn focus_cell(cf: *CellFocus) void {
    cf.app.env_manager.focused = cf.id;
}

fn cell(f: *Frame, app: *App, field: *zigui.TextField, id: u32, placeholder: []const u8, mono: bool) *Node {
    const cf = f.arena.create(CellFocus) catch return zigui.col(.{ .grow = 1, .basis = 0 }, &.{});
    cf.* = .{ .app = app, .id = id };
    // A real input focused or not: the kit clips a long value at the field edge. Env values
    // are rarely {{var}} references, so they get no {{var}} highlight.
    return zigui.col(.{ .grow = 1, .basis = 0 }, &.{
        zigui.text_input(field, .{
            .id = id,
            .size = .sm,
            .placeholder = placeholder,
            .focused = app.env_manager.focused == id,
            .on_focus = zigui.on(CellFocus, focus_cell),
            .ctx = cf,
            .font_family = if (mono) MONO else null,
        }),
    });
}

const RowRef = struct { app: *App, i: usize };

// Load the selected env's name + variables into the buffer when the selection
// changes; the outgoing env's edits are flushed first.
fn ensure(app: *App) void {
    const s = &app.env_manager;
    const env = selected(app) orelse {
        s.loaded_len = 0;
        s.row_count = 0;
        return;
    };
    // Another workspace's store: read afresh, no edit goes into it.
    if (s.loaded_len > 0 and s.file != app.var_store.file_id()) return load(app, env);
    if (std.mem.eql(u8, s.loaded_id(), env.id)) {
        if (s.rev != app.vars_rev()) refresh(app, env);
        return;
    }
    if (s.loaded_len > 0) {
        commit(app);
        prune_empty(app);
    }
    load(app, env);
}

fn scope_of(env: model.Environment) var_rows.Scope {
    return .{ .scope_type = .environment, .scope_id = env.id };
}

fn load(app: *App, env: model.Environment) void {
    const s = &app.env_manager;
    set_field(&s.name, env.name);
    s.name_cut = if (env.name.len > s.name.buf.len) env.name.len else 0;
    s.name_base = std.hash.Wyhash.hash(0, s.name.slice());
    s.row_count = var_rows.load(&s.rows, app.var_store.variables.items, scope_of(env));
    const n = @min(env.id.len, s.loaded.len);
    @memcpy(s.loaded[0..n], env.id[0..n]);
    s.loaded_len = n;
    s.focused = 0;
    s.rev = app.vars_rev();
    s.file = app.var_store.file_id();
}

// The store changed under the buffer (a sync, an import, an undo, another view): read it again,
// keeping what the person is in the middle of editing.
fn refresh(app: *App, env: model.Environment) void {
    const s = &app.env_manager;
    if (std.hash.Wyhash.hash(0, s.name.slice()) == s.name_base) {
        set_field(&s.name, env.name);
        s.name_cut = if (env.name.len > s.name.buf.len) env.name.len else 0;
        s.name_base = std.hash.Wyhash.hash(0, s.name.slice());
    }
    const got = var_rows.refresh(&s.rows, s.row_count, app.var_store.variables.items, scope_of(env), &s.focused, KEY_BASE);
    s.row_count = got.n;
    if (got.lost != null) {
        var buf: [128]u8 = undefined;
        app.toast(var_rows.lost_text(&buf, got), .default);
    }
    s.rev = app.vars_rev();
}

// Before an edit made elsewhere (an import): the person's pending edits go in first.
pub fn settle(app: *App) void {
    commit(app);
    std.debug.assert(app.env_manager.row_count <= MAX_ROWS);
}

// Write what the person edited back to the store (each mutation re-seals the file).
fn commit(app: *App) void {
    const s = &app.env_manager;
    if (!app.vars_ok or s.loaded_len == 0) return;
    if (s.name_cut == 0 and std.hash.Wyhash.hash(0, s.name.slice()) != s.name_base) {
        app.var_store.rename_environment(s.loaded_id(), s.name.slice()) catch {};
        s.name_base = std.hash.Wyhash.hash(0, s.name.slice());
    }
    var_rows.commit(app.var_store, s.rows[0..s.row_count]);
}

fn add_variable(app: *App) void {
    const s = &app.env_manager;
    if (!app.vars_ok or s.row_count >= MAX_ROWS or s.sel_len == 0) return;
    const id = app.var_store.add_var(.environment, s.sel_id(), "", "", "", false) catch {
        app.toast("Couldn't add variable", .destructive);
        return;
    };
    var_rows.read(&s.rows[s.row_count], .{ .id = id, .scope_type = .environment, .scope_id = s.sel_id(), .key = "", .value = "" });
    s.row_count += 1;
    s.focused = KEY_BASE + @as(u32, @intCast(s.row_count - 1)) * 2; // focus the new key
}

fn toggle_on(rr: *RowRef) void {
    const r = &rr.app.env_manager.rows[rr.i];
    r.enabled = !r.enabled;
    var_rows.persist(rr.app.var_store, r);
}

fn toggle_secret(rr: *RowRef) void {
    const r = &rr.app.env_manager.rows[rr.i];
    r.secret = !r.secret;
    var_rows.persist(rr.app.var_store, r);
}

fn del_row(rr: *RowRef) void {
    const s = &rr.app.env_manager;
    if (rr.i >= s.row_count) return;
    _ = rr.app.var_store.remove_var(s.rows[rr.i].var_id()) catch {};
    var j = rr.i;
    while (j + 1 < s.row_count) : (j += 1) s.rows[j] = s.rows[j + 1];
    s.row_count -= 1;
    s.focused = 0;
}

fn find_env(app: *App, id: []const u8) ?model.Environment {
    for (app.var_store.environments.items) |e| if (std.mem.eql(u8, e.id, id)) return e;
    return null;
}
fn set_field(field: *zigui.TextField, text: []const u8) void {
    field.set(text[0..@min(text.len, field.buf.len)]);
}
fn fixed(w: f32, child: *Node) *Node {
    return zigui.row(.{ .width = w, .cross = .center, .justify = .center }, &.{child});
}
fn grow_cell(child: *Node) *Node {
    return zigui.row(.{ .grow = 1, .basis = 0, .cross = .center }, &.{child});
}

// Export/Import (DVEX) on the left, Done on the right. Variables only leave the
// machine through this passphrase-encrypted flow, never a collection/workspace bundle.
fn footer() *Node {
    return zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .space_between }, &.{
        zigui.row(.{ .gap = .{ .px = 8 } }, &.{
            btn.button("Export", .{ .variant = .outline, .size = .sm, .icon = .arrow_down_to_line, .on_click = zigui.on(App, do_export) }),
            btn.button("Import", .{ .variant = .outline, .size = .sm, .icon = .file_up, .on_click = zigui.on(App, do_import) }),
        }),
        btn.button("Done", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, close) }),
    });
}

fn do_export(app: *App) void {
    commit(app); // flush any pending edit so the export sees current values
    dvex_dialog.open_export(app);
}
fn do_import(app: *App) void {
    dvex_dialog.open_import(app);
}

fn rule(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .bg = t.border }, &.{});
}
fn rule_v(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .width = 1, .bg = t.border }, &.{});
}
