const std = @import("std");
const builtin = @import("builtin");
const workspace_registry = @import("../../store/workspace_registry.zig");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const Index = @import("../../store/Index.zig");
const modal = @import("../../core/widget/modal.zig");
const menu_kind = @import("../../core/shell/menu_kind.zig");
const confirm_dialog = @import("../../core/widget/confirm_dialog.zig");
const tabs = @import("../tabs/tabs.zig");
const runner = @import("../runner/runner.zig");
const kept = @import("../response/kept.zig");

// CRUD wiring for the collection tree: turns sidebar menu actions into Store
// mutations, and hosts the rename dialog. Every create selects and reveals the
// new node. New items get a default name; the user renames from the context menu.

const MAX_ID = 64;
const RENAME_FIELD_ID: u32 = 30;
pub const RENAME_INLINE_ID: u32 = 31; // the breadcrumb inline rename field (distinct singleton-editor id)
const RENAME_ALERT_ID: u32 = 70; // and 71: the iOS alert's clear swaps its editor to it
const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

pub const State = struct {
    rename_open: bool = false,
    rename_field: zigui.TextField = .{},
    // Touch: the rename alert, and a picked Rename waiting for App.tick to apply it (the pick
    // can come from Return while the overlay builds, before the body reads the store).
    rename_alert: zigui.cupertino.PullDownState = .{},
    rename_commit: bool = false,
    target: [MAX_ID]u8 = undefined, // the entity a rename/delete acts on
    target_len: usize = 0,

    // Inline rename (the breadcrumb leaf): a real single-line text field, so it gets select-all,
    // word/line motion, and selection for free. Enter commits and Esc cancels via handle_inline_keys
    // (a single-line field ignores both). `target` holds the request being renamed.
    inline_open: bool = false,
    name_field: zigui.TextField = .{},

    fn set_target(self: *State, id: []const u8) void {
        const n = @min(id.len, MAX_ID);
        @memcpy(self.target[0..n], id[0..n]);
        self.target_len = n;
    }
    pub fn target_id(self: *const State) []const u8 {
        return self.target[0..self.target_len];
    }
    pub fn inline_name(self: *const State) []const u8 {
        return self.name_field.slice();
    }
};

// Route a menu selection to a Store mutation. `ctx` is the row's context target
// (kind + id) when the action came from a row menu, else null (the "+" add menu).
// Returns true when handled; the caller falls through to other menus otherwise.
pub fn dispatch(app: *App, ctx: ?menu_kind.Sidebar, id: []const u8) bool {
    if (ctx) |c| {
        if (c.kind == .example) {
            if (eql(id, "delete")) ask_delete_example(app, c.id) //
            else if (eql(id, "rename")) open_rename(app, c.id) //
            else if (eql(id, "set-default")) set_default_example(app, c.id) //
            else if (eql(id, "duplicate")) dup(app, c);
            return true;
        }
        if (eql(id, "rename")) {
            open_rename(app, c.id);
            return true;
        }
        if (eql(id, "delete")) {
            ask_delete(app, c.id);
            return true;
        }
        if (eql(id, "duplicate")) {
            dup(app, c);
            return true;
        }
        if (eql(id, "add-request")) {
            _ = new_request(app, c.id, .http);
            return true;
        }
        if (eql(id, "add-request-sse")) {
            _ = new_request(app, c.id, .sse);
            return true;
        }
        if (eql(id, "add-request-grpc")) {
            _ = new_request(app, c.id, .grpc);
            return true;
        }
        if (eql(id, "add-request-ws")) {
            _ = new_request(app, c.id, .websocket);
            return true;
        }
        if (eql(id, "add-request-graphql")) {
            _ = new_request(app, c.id, .graphql);
            return true;
        }
        if (eql(id, "add-folder")) {
            new_folder(app, c.id);
            return true;
        }
        if (eql(id, "open")) {
            if (c.kind == .request) tabs.open(app, c.id);
            return true;
        }
        if (eql(id, "run")) {
            if (c.kind == .collection or c.kind == .folder) runner.open(app, c.id);
            return true;
        }
        if (eql(id, "open-vars")) {
            const level: model.Scope = if (c.kind == .folder) .folder else .collection;
            tabs.open_variables(app, level, c.id);
            app.vars_panel.section = .variables;
            app.nav_open_request = true; // the phone shell drills into the page, as for a request
            return true;
        }
    }
    if (eql(id, "new-collection")) {
        new_collection(app);
        return true;
    }
    if (eql(id, "new-folder")) {
        if (default_parent(app)) |p| new_folder(app, p) else app.toast("Create a collection first", .default);
        return true;
    }
    const quick: ?model.Protocol = if (eql(id, "new-request")) .http //
        else if (eql(id, "new-request-sse")) .sse //
        else if (eql(id, "new-request-grpc")) .grpc //
        else if (eql(id, "new-request-graphql")) .graphql //
        else null;
    if (quick) |protocol| quick_request(app, protocol);
    return quick != null;
}

// A header/palette "New request" is an unsaved draft (Save picks a home); only a node's
// "Add request" persists at once. A phone or tablet has no Save button, so there the request
// is saved at once where New Folder would go, and opens.
pub fn quick_request(app: *App, protocol: model.Protocol) void {
    if (!is_touch) return tabs.new_draft_p(app, protocol);
    // Full tabs: the request would be written and then not open (another one would).
    if (app.open_count >= tabs.MAX) return tabs.tab_limit_toast(app);
    const parent = default_parent(app) orelse return app.toast("Create a collection first", .default);
    // Say where it went: there was no dialog to pick a home, so the toast names it.
    var buf: [160]u8 = undefined;
    const where = find_name(app, parent) orelse "the collection";
    const msg = std.fmt.bufPrint(&buf, "Added to {s}", .{where}) catch "Request added";
    if (new_request(app, parent, protocol)) app.toast(msg, .success);
}

pub fn quick_http(app: *App) void {
    quick_request(app, .http);
}

fn new_collection(app: *App) void {
    if (!app.store_ok) return;
    const nid = app.store.create_collection("New Collection") catch return oops(app, "collection");
    sync(app);
    app.collections.select(nid);
    app.collections.expand(nid);
}

fn new_folder(app: *App, parent: []const u8) void {
    if (!app.store_ok) return;
    show_in_tree(app, parent); // reveal the child (copies the ids before the reload)
    const nid = app.store.create_folder(parent, "New Folder") catch return oops(app, "folder");
    sync(app);
    app.collections.select(nid);
    app.collections.expand(nid);
}

// Whether the request was made (the caller's "Added to" toast must not follow a failure).
fn new_request(app: *App, parent: []const u8, protocol: model.Protocol) bool {
    if (!app.store_ok) return false;
    show_in_tree(app, parent); // copies the ids before the reload
    const nid = app.store.create_request(parent, "New Request", .GET, protocol) catch {
        oops(app, "request");
        return false;
    };
    sync(app);
    app.collections.select(nid);
    tabs.open(app, nid);
    return true;
}

// Duplicate a tree node (deep-copy for a folder/collection), select the copy.
fn dup(app: *App, c: menu_kind.Sidebar) void {
    if (!app.store_ok) return;
    const nid = (switch (c.kind) {
        .request => app.store.duplicate_request(c.id),
        .folder => app.store.duplicate_folder(c.id),
        .collection => app.store.duplicate_collection(c.id),
        .example => dup_example(app, c.id),
    }) catch return oops(app, "duplicate");
    sync(app);
    app.collections.select(nid);
}

// A copy of a saved example, next to it under its request.
fn dup_example(app: *App, id: []const u8) ![]const u8 {
    const hit = app.store.find_example(id) orelse return error.NotFound;
    return app.store.duplicate_example(hit.request_id, id);
}

// A mutation reloads the store into a fresh arena, so re-point App.workspace at
// the new snapshot; the old one is freed when the next frame starts. Every mutation must
// call this.
fn sync(app: *App) void {
    app.workspace = app.store.workspace;
}

// Opens every container from `parent` up to its collection, so a child created in it shows
// even when the selection sat in a collapsed part of the tree; on touch, the collection's card
// opens too (the phone browser shows cards, not this tree).
fn show_in_tree(app: *App, parent: []const u8) void {
    var cur = parent;
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) { // folders nest shallowly; the bound guards a bad index
        const e = app.store.index.lookup(cur) orelse return;
        app.collections.expand(cur);
        if (e.kind == .collection) {
            if (is_touch) app.collections.reveal_card(cur);
            return;
        }
        cur = e.parent_id;
    }
}

// The selected container; for a selected request, the folder or collection it sits in; else
// the first collection; else null.
pub fn default_parent(app: *App) ?[]const u8 {
    const sel = app.collections.selected_id();
    if (sel.len > 0 and app.store_ok) {
        if (app.store.index.lookup(sel)) |e| {
            if (e.kind == .collection or e.kind == .folder) return sel;
            // A selected request: beside it, in its folder or collection.
            if (e.kind == .request and e.parent_id.len > 0) return e.parent_id;
        }
    }
    if (app.workspace.collections.len > 0) return app.workspace.collections[0].id;
    return null;
}

// The confirm dialog borrows its title across frames.
var ask_title: [160]u8 = undefined;

fn ask_delete(app: *App, id: []const u8) void {
    app.crud.set_target(id);
    const kind: ?Index.Kind = if (app.store_ok) if (app.store.index.lookup(id)) |e| e.kind else null else null;
    const holds = kind == .collection or kind == .folder;
    const title = delete_title(&ask_title, find_name(app, id) orelse "");
    const why = if (holds) "Everything in it goes too. This can't be undone." else "This can't be undone.";
    confirm_dialog.ask(app, title, why, do_delete);
}

// "Delete "Get posts"?", the name cut to fit on a character boundary.
fn delete_title(buf: []u8, name: []const u8) []const u8 {
    std.debug.assert(buf.len >= 64);
    const room = buf.len - "Delete \"\"?".len - "...".len;
    if (name.len == 0) return "Delete this item?";
    var n = @min(name.len, room);
    while (n < name.len and n > 0 and (name[n] & 0xC0) == 0x80) n -= 1;
    const cut = if (n < name.len) "..." else "";
    const out = std.fmt.bufPrint(buf, "Delete \"{s}{s}\"?", .{ name[0..n], cut }) catch return "Delete this item?";
    std.debug.assert(out.len <= buf.len);
    return out;
}

test "the delete question names the item, cut on a character boundary" {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("Delete \"Get posts\"?", delete_title(&buf, "Get posts"));
    try std.testing.expectEqualStrings("Delete this item?", delete_title(&buf, ""));
    var long: [200]u8 = undefined; // two-byte characters
    for (0..100) |i| @memcpy(long[i * 2 ..][0..2], "\u{00e9}");
    const got = delete_title(&buf, &long);
    try std.testing.expect(std.unicode.utf8ValidateSlice(got));
    try std.testing.expect(std.mem.endsWith(u8, got, "...\"?"));
    try std.testing.expect(got.len <= buf.len);
}

fn do_delete(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (!app.store_ok) return;
    app.store.delete(app.crud.target_id()) catch return oops(app, "delete");
    sync(app);
    tabs.prune(app); // close tabs whose request was just deleted
    kept.sweep(app); // and their kept responses
    app.toast("Deleted", .success);
}

fn ask_delete_example(app: *App, id: []const u8) void {
    app.crud.set_target(id);
    confirm_dialog.ask(app, "Delete this example?", "This can't be undone.", do_delete_example);
}

fn do_delete_example(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (!app.store_ok) return;
    const ex_id = app.crud.target_id();
    const hit = app.store.find_example(ex_id) orelse return oops(app, "delete");
    app.store.delete_example(hit.request_id, ex_id) catch return oops(app, "delete");
    tabs.clear_example_marker(app, ex_id); // drop the banner if a tab is viewing it
    sync(app);
    app.toast("Deleted", .success);
}

// Inline rename of the breadcrumb leaf, seeded with the request's current name.
pub fn begin_inline(app: *App, id: []const u8, name: []const u8) void {
    if (!app.store_ok) return;
    if (name.len > app.crud.name_field.buf.len) return app.toast(NAME_TOO_LONG, .default);
    app.editors.blur(); // drop any native URL/KV field so the inline field owns the singleton editor
    app.crud.set_target(id);
    app.crud.name_field.set(name);
    app.crud.inline_open = true;
}

pub fn cancel_inline(app: *App) void {
    app.crud.inline_open = false;
}

// Persist the edited name (Enter / blur). A store rename reloads, so the caller
// (App.view / the blur handler) runs between frames or re-resolves after.
pub fn commit_inline(app: *App) void {
    const name = app.crud.inline_name();
    app.crud.inline_open = false;
    if (name.len == 0 or !app.store_ok) return;
    if (std.mem.eql(u8, name, find_name(app, app.crud.target_id()) orelse "")) return;
    app.store.rename(app.crud.target_id(), name) catch return oops(app, "rename");
    sync(app);
}

// Enter commits, Esc cancels. Runs in App.view before the body, so a commit's store reload
// can re-resolve app.tabs cleanly.
pub fn handle_inline_keys(f: *Frame, app: *App) void {
    // The focused native field swallows Enter/Esc and re-surfaces them as a text_field_special,
    // not a key_press.
    if (zigui.text_field_special()) |k| switch (k) {
        .escape => cancel_inline(app),
        .enter, .shift_enter => {
            commit_inline(app);
            app.tabs = tabs.resolve_all(f, app);
        },
        else => {},
    };
}

// A name longer than the field holds would be cut by a rename that only meant to touch it.
const NAME_TOO_LONG = "This name is too long to rename here.";

fn open_rename(app: *App, id: []const u8) void {
    const name = find_name(app, id) orelse "";
    if (name.len > app.crud.rename_field.buf.len) return app.toast(NAME_TOO_LONG, .default);
    app.crud.set_target(id);
    app.crud.rename_field.set(name);
    app.crud.rename_open = true;
    app.crud.rename_alert = .{};
    app.crud.rename_commit = false;
}

// Rename the active workspace (from the workspace menu).
pub fn rename_workspace(app: *App) void {
    open_rename(app, app.registry.active_id.slice());
}

fn close_rename(app: *App) void {
    app.crud.rename_open = false;
}

fn confirm_rename(app: *App) void {
    app.crud.rename_open = false;
    commit_rename(app);
}

// Applies the rename to the store; the dialog closes on its own.
fn commit_rename(app: *App) void {
    const name = app.crud.rename_field.slice();
    if (name.len == 0 or !app.store_ok) return;
    const target = app.crud.target_id();
    if (app.store.find_example(target)) |hit| {
        app.store.rename_example(hit.request_id, target, name) catch |err| return app.toast(
            if (err == error.NameTaken) "An example with that name already exists" else "Couldn't rename",
            .destructive,
        );
        tabs.rename_example_marker(app, target, name);
        sync(app);
        return;
    }
    app.store.rename(target, name) catch return oops(app, "rename");
    // A workspace is also listed by name in the registry (the switcher reads it from there).
    if (app.registry.find(target)) |i| {
        app.registry.entries[i].name.set(name);
        // workspace_name slices that same buffer, so take the new length too.
        if (app.registry.active_id.eql(target)) app.workspace_name = app.registry.entries[i].name.slice();
        workspace_registry.save(app.sys, app.registry);
    }
    sync(app);
}

fn set_default_example(app: *App, id: []const u8) void {
    if (!app.store_ok) return;
    const hit = app.store.find_example(id) orelse return;
    app.store.set_default_example(hit.request_id, id) catch return app.toast("Couldn't set the default", .destructive);
    sync(app);
    app.toast("Set as default", .success);
}

// Another workspace already goes by `name` (ignoring case and outer spaces). Names may repeat,
// since ids tell workspaces apart, but the rename says so before it happens.
fn workspace_name_taken(app: *App, self_id: []const u8, name: []const u8) bool {
    const want = std.mem.trim(u8, name, " ");
    if (want.len == 0) return false;
    for (app.registry.entries[0..app.registry.len]) |*e| {
        if (e.id.eql(self_id)) continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, e.name.slice(), " "), want)) return true;
    }
    return false;
}

pub fn rename_view(f: *Frame, app: *App) ?*Node {
    if (!app.crud.rename_open) return null;
    if (comptime is_touch) return touch_rename(f, app);
    // The focused field reports Enter and Esc instead of typing them.
    if (zigui.text_field_special()) |k| switch (k) {
        .enter, .shift_enter => confirm_rename(app),
        .escape => close_rename(app),
        else => {},
    };
    if (!app.crud.rename_open) return null;
    const t = f.theme;
    const target = app.crud.target_id();
    const taken = app.registry.find(target) != null and workspace_name_taken(app, target, app.crud.rename_field.slice());
    var field_kids: std.ArrayList(*Node) = .empty;
    field_kids.append(f.arena, zigui.text_input(&app.crud.rename_field, .{ .placeholder = "Name", .id = RENAME_FIELD_ID, .focused = true })) catch {};
    if (taken) field_kids.append(f.arena, zigui.text("Another workspace already has this name.", .{ .size = 12, .muted = true })) catch {};
    return modal.centered(f, .{
        .width = 420,
        .height = if (taken) 198 else 176,
        .on_dismiss = zigui.on(App, close_rename),
        .escape = false, // the field's Escape is read above
        .ctx = app,
    }, &.{
        zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 3 } }, &.{
            zigui.text("Rename", .{ .size = 15, .weight = .semi_bold }),
            zigui.text("Give this item a new name.", .{ .size = 12, .muted = true }),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.col(.{ .pad = .{ .px = 16 }, .grow = 1, .justify = .center, .gap = .{ .px = 6 } }, field_kids.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .height = 52, .cross = .center, .pad = .{ .px = 16 }, .justify = .flex_end, .gap = .{ .px = 8 } }, &.{
            zigui.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close_rename) }),
            zigui.button("Rename", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, confirm_rename) }),
        }),
    });
}

// Touch: the platform's own alert with a text field (iOS's, or Android's dialog), Rename off
// while the name is empty.
fn touch_rename(f: *Frame, app: *App) *Node {
    const c = &app.crud;
    const target = c.target_id();
    const name = c.rename_field.slice();
    const taken = app.registry.find(target) != null and workspace_name_taken(app, target, name);
    const empty = std.mem.trim(u8, name, " ").len == 0;
    return zigui.adaptive.alert(f, .{
        .state = &c.rename_alert,
        .title = "Rename",
        .message = if (taken) "Another workspace already has this name." else "Give this item a new name.",
        .actions = &.{
            .{ .label = "Cancel", .style = .cancel },
            .{ .label = "Rename", .preferred = true, .disabled = empty },
        },
        .field = .{ .text = &c.rename_field, .id = RENAME_ALERT_ID, .placeholder = "Name" },
        .on_pick = touch_rename_picked,
        .on_close = touch_rename_closed,
        .ctx = app,
    });
}

fn touch_rename_picked(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (index == 1) app.crud.rename_commit = true;
}

fn touch_rename_closed(ctx: ?*anyopaque, picked: ?usize) void {
    _ = picked;
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.crud.rename_open = false;
}

// Runs from App.tick, before the body builds on the store: a Rename picked on touch.
pub fn land_rename(app: *App) void {
    if (!app.crud.rename_commit) return;
    app.crud.rename_commit = false;
    commit_rename(app);
}

pub fn find_name(app: *App, id: []const u8) ?[]const u8 {
    if (app.registry.find(id)) |i| return app.registry.entries[i].name.slice();
    for (app.workspace.collections) |c| {
        if (eql(c.id, id)) return c.name;
        if (find_name_in(c.folders, c.requests, id)) |n| return n;
    }
    return null;
}

fn find_name_in(folders: []const model.Folder, requests: []const model.Request, id: []const u8) ?[]const u8 {
    for (requests) |r| {
        if (eql(r.id, id)) return r.name;
        for (r.examples) |ex| if (eql(ex.id, id)) return ex.name;
    }
    for (folders) |folder| {
        if (eql(folder.id, id)) return folder.name;
        if (find_name_in(folder.folders, folder.requests, id)) |n| return n;
    }
    return null;
}

fn oops(app: *App, what: []const u8) void {
    // one static message per kind (toast borrows the slice across frames)
    app.toast(if (eql(what, "collection")) "Couldn't create the collection" else if (eql(what, "folder")) "Couldn't create the folder" else if (eql(what, "request")) "Couldn't create the request" else if (eql(what, "duplicate")) "Couldn't duplicate" else if (eql(what, "delete")) "Couldn't delete" else "Couldn't rename", .destructive);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
