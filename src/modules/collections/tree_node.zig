const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const overlay = @import("../../core/shell/overlay.zig");
const tabs = @import("../tabs/tabs.zig");
const ids = @import("../../store/ids.zig");
const ctx_pool = @import("../../core/ctx_pool.zig");
const SidebarKind = @import("../../core/shell/menu_kind.zig").SidebarKind;
const grpc_icon = @import("../request/grpc_icon.zig");

pub var row_h: f32 = 26; // desktop default; the mobile shell bumps it to a touch height
// The mobile shell sets this: the method reads as a tinted badge (touch sizing) rather than
// the dense desktop colored-text label.
pub var mobile_style: bool = false;

// A name/url substring filter for the tree (the mobile Collections search). Empty is the
// default and the only value desktop ever sets, so the unfiltered path stays untouched.
pub var filter_query: []const u8 = "";

fn ci_contains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}
fn req_matches(req: *const model.Request) bool {
    return ci_contains(req.name, filter_query) or ci_contains(req.url, filter_query);
}
fn folder_has_match(fld: *const model.Folder) bool {
    for (fld.folders) |*s| if (folder_has_match(s)) return true;
    for (fld.requests) |*r| if (req_matches(r)) return true;
    return false;
}
fn coll_has_match(c: *const model.Collection) bool {
    for (c.folders) |*fl| if (folder_has_match(fl)) return true;
    for (c.requests) |*r| if (req_matches(r)) return true;
    return false;
}

// True when the current filter matches at least one request (or there is no filter).
// The mobile shell shows an empty state instead of the tree when this is false.
pub fn has_match(app: *App) bool {
    if (filter_query.len == 0) return true;
    for (app.workspace.collections) |*c| if (coll_has_match(c)) return true;
    return false;
}
const INDENT: f32 = 16;
const BASE_PAD: f32 = 8; // + the tree's 4px pad = 12, aligned with the "Collections" header
const CHEVRON: f32 = 12;
const CHEVRON_HALF: f32 = CHEVRON / 2; // guide lines center under the chevron column
const ICON: f32 = 14;
const LABEL_W: f32 = 40; // method / status column, so names align
const GAP: f32 = 4;

const Action = enum { toggle, select, open, select_toggle, open_example };
// Click/drag contexts live in this App-owned pool, not the frame arena: zigui holds the ctx
// pointer from press to release, and frames can render in between (a menu closing, the idle
// poll), freeing arena memory under it. The id is copied in so a store reload can't dangle it.
pub const CtxPool = ctx_pool.CtxPool(Slot);

const Slot = struct {
    app: *App,
    id_buf: [ids.SAFE_MAX]u8,
    id_len: u8,
    action: Action,
    kind: SidebarKind,

    fn id(self: *const Slot) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    fn set_id(self: *Slot, row_id: []const u8) void {
        std.debug.assert(row_id.len <= self.id_buf.len);
        const n: u8 = @intCast(@min(row_id.len, self.id_buf.len));
        @memcpy(self.id_buf[0..n], row_id[0..n]);
        self.id_len = n;
        std.debug.assert(n <= self.id_buf.len);
    }
};

// The row's context, or null when no slot could be had: the row then takes no click.
fn slot(app: *App, row_id: []const u8, action: Action, kind: SidebarKind) ?*Slot {
    const c = app.tree_ctx.next(app.sys.gpa) orelse return null;
    c.app = app;
    c.set_id(row_id);
    c.action = action;
    c.kind = kind;
    return c;
}

fn on_click(ctx: ?*anyopaque) void {
    const c: *Slot = @ptrCast(@alignCast(ctx.?));
    switch (c.action) {
        .toggle => c.app.collections.toggle(c.id()),
        .select => c.app.collections.select(c.id()),
        // A group row both selects (so it can be the add/save destination) and
        // toggles its expansion, like a collection row in Postman.
        .select_toggle => {
            c.app.collections.select(c.id());
            c.app.collections.toggle(c.id());
        },
        .open => {
            c.app.collections.select(c.id());
            tabs.open(c.app, c.id());
        },
        .open_example => tabs.open_example(c.app, c.id()),
    }
}

// A request or folder row can be dragged onto a collection or folder to move it there
// (store.move). A release that never moved past the threshold is a plain click, routed back
// through on_click. The drop target is the container under the pointer (f.hovered_id).
const ID = 64;
const DRAG_TH: f32 = 4;

pub const DragState = struct {
    active: bool = false, // a press is down on a draggable row
    moved: bool = false, // past the threshold: a real drag, not a click
    id: [ID]u8 = undefined,
    id_len: usize = 0,
    action: Action = .select, // fired on a no-move release (the click action)
    press_x: f32 = 0,
    press_y: f32 = 0,
    target: [ID]u8 = undefined, // the drop-target container id under the pointer
    target_len: usize = 0,
    target_ok: bool = false, // the target is a valid drop for the dragged item

    fn drag_id(self: *const DragState) []const u8 {
        return self.id[0..self.id_len];
    }
    fn target_id(self: *const DragState) []const u8 {
        return self.target[0..self.target_len];
    }
    fn begin(self: *DragState, id: []const u8, action: Action, x: f32, y: f32) void {
        self.active = true;
        self.moved = false;
        const n = @min(id.len, ID);
        @memcpy(self.id[0..n], id[0..n]);
        self.id_len = n;
        self.action = action;
        self.press_x = x;
        self.press_y = y;
        self.target_len = 0;
        self.target_ok = false;
    }
    fn set_target(self: *DragState, id: []const u8) void {
        const n = @min(id.len, ID);
        @memcpy(self.target[0..n], id[0..n]);
        self.target_len = n;
    }
    // The valid-drop highlight for row `id` during an active drag.
    fn highlighting(self: *const DragState, id: []const u8) bool {
        return self.active and self.moved and self.target_ok and std.mem.eql(u8, self.target_id(), id);
    }
};

fn on_drag(ctx: ?*anyopaque, x: f32, y: f32) void {
    const c: *Slot = @ptrCast(@alignCast(ctx.?));
    const d = &c.app.tree_drag;
    if (!d.active) {
        d.begin(c.id(), c.action, x, y);
    } else if (!d.moved and (@abs(x - d.press_x) > DRAG_TH or @abs(y - d.press_y) > DRAG_TH)) {
        d.moved = true;
    }
}

fn on_drag_end(ctx: ?*anyopaque) void {
    const c: *Slot = @ptrCast(@alignCast(ctx.?));
    const d = &c.app.tree_drag;
    if (d.moved) {
        if (d.target_ok and d.target_len > 0) do_move(c.app, d.drag_id(), d.target_id());
    } else {
        on_click(ctx); // a plain click after all: select / toggle / open
    }
    d.active = false;
    d.moved = false;
}

fn do_move(app: *App, dragged: []const u8, target: []const u8) void {
    if (!app.store_ok) return;
    app.store.move(dragged, target) catch return app.toast("Couldn't move that item", .destructive);
    app.workspace = app.store.workspace; // the reload swapped the arena
    app.collections.expand(target); // reveal where it landed
    app.toast("Moved", .success);
}

// A valid drop: a container (collection/folder) that is not the item itself, not
// already dragging onto a request/example, and not the dragged folder's own subtree.
fn valid_drop(ws: *const model.Workspace, dragged: []const u8, target: []const u8) bool {
    if (target.len == 0 or std.mem.eql(u8, dragged, target)) return false;
    if (!is_container(ws, target)) return false;
    return !contains(ws, dragged, target); // no folder into its own descendant
}

fn is_container(ws: *const model.Workspace, id: []const u8) bool {
    for (ws.collections) |*c| {
        if (std.mem.eql(u8, c.id, id)) return true;
        if (folder_in(c.folders, id)) return true;
    }
    return false;
}

fn folder_in(folders: []const model.Folder, id: []const u8) bool {
    for (folders) |*fld| {
        if (std.mem.eql(u8, fld.id, id)) return true;
        if (folder_in(fld.folders, id)) return true;
    }
    return false;
}

// Whether `target` lies within the subtree of the folder `ancestor` (or is it).
fn contains(ws: *const model.Workspace, ancestor: []const u8, target: []const u8) bool {
    for (ws.collections) |*c| {
        if (find_folder(c.folders, ancestor)) |fld| return folder_has(fld, target);
    }
    return false;
}

fn find_folder(folders: []const model.Folder, id: []const u8) ?*const model.Folder {
    for (folders) |*fld| {
        if (std.mem.eql(u8, fld.id, id)) return fld;
        if (find_folder(fld.folders, id)) |found| return found;
    }
    return null;
}

fn folder_has(fld: *const model.Folder, id: []const u8) bool {
    if (std.mem.eql(u8, fld.id, id)) return true;
    for (fld.folders) |*sub| if (folder_has(sub, id)) return true;
    return false;
}

// The tree windows itself to the scroll viewport: every row is row_h tall, so only the
// visible slice (plus overscan) is built and two spacers stand in for the rest. That keeps a
// node under zigui's 128-children layout bound at any tree size, and frame cost O(visible).
const OVERSCAN = 4;
// First frame (viewport not yet measured) and backstop: 122 rows + 2 spacers
// stays under the 128 cap even on a display taller than any shipping panel.
const MAX_BUILT = 122;

const Rows = struct {
    list: std.ArrayList(*Node) = .empty,
    idx: usize = 0, // running visible-row index over the whole tree
    first: usize = 0, // window start (inclusive)
    last: usize = 0, // window end (exclusive)
    built_first: usize = 0,
    built_last: usize = 0,

    // Claim the next row index; true when it falls inside the window, so the
    // caller builds the node. Outside, the row costs one counter bump.
    fn slot(self: *Rows) bool {
        const i = self.idx;
        self.idx += 1;
        if (i < self.first or i >= self.last) return false;
        if (self.list.items.len == 0) self.built_first = i;
        self.built_last = i + 1;
        return true;
    }

    fn put(self: *Rows, f: *Frame, n: *Node) void {
        self.list.append(f.arena, n) catch {};
    }
};

pub fn view(f: *Frame, app: *App) *Node {
    app.tree_ctx.reset();
    // While a row is being dragged, the container under the pointer (f.hovered_id) is
    // the drop target; validate it so the highlight + the drop only accept a real move.
    if (app.tree_drag.active and app.tree_drag.moved) {
        app.tree_drag.set_target(f.hovered_id);
        app.tree_drag.target_ok = valid_drop(app.workspace, app.tree_drag.drag_id(), f.hovered_id);
    }
    const st = &app.tree_scroll;
    const from_y: usize = @intFromFloat(@max(st.y, 0) / row_h);
    const first = from_y -| OVERSCAN;
    const span: usize = if (st.viewport_h > 0)
        @min(@as(usize, @intFromFloat(st.viewport_h / row_h)) + 1 + 2 * OVERSCAN, MAX_BUILT)
    else
        MAX_BUILT;

    var rows: Rows = .{ .first = first, .last = first + span };
    for (app.workspace.collections) |*c| collection_rows(f, app, c, &rows);

    const total = rows.idx;
    var kids: std.ArrayList(*Node) = .empty;
    const top = @as(f32, @floatFromInt(rows.built_first)) * row_h;
    if (top > 0) kids.append(f.arena, zigui.col(.{ .height = top }, &.{})) catch {};
    for (rows.list.items) |n| kids.append(f.arena, n) catch {};
    const bottom = @as(f32, @floatFromInt(total - rows.built_last)) * row_h;
    if (bottom > 0) kids.append(f.arena, zigui.col(.{ .height = bottom }, &.{})) catch {};
    return zigui.col(.{ .pad = .{ .px = 4 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn collection_rows(f: *Frame, app: *App, c: *const model.Collection, rows: *Rows) void {
    const filtering = filter_query.len > 0;
    if (filtering and !coll_has_match(c)) return;
    const open = if (filtering) true else app.collections.is_expanded(c.id);
    if (rows.slot()) rows.put(f, group_row(f, app, c.id, 0, open, c.name, true));
    if (!open) return;
    for (c.folders) |*fld| folder_rows(f, app, fld, 1, rows);
    for (c.requests) |*req| request_rows(f, app, req, 1, rows);
    if (!filtering and c.folders.len == 0 and c.requests.len == 0) {
        if (rows.slot()) rows.put(f, empty_row(f, 1));
    }
}

fn folder_rows(f: *Frame, app: *App, fld: *const model.Folder, depth: usize, rows: *Rows) void {
    const filtering = filter_query.len > 0;
    if (filtering and !folder_has_match(fld)) return;
    const open = if (filtering) true else app.collections.is_expanded(fld.id);
    if (rows.slot()) rows.put(f, group_row(f, app, fld.id, depth, open, fld.name, false));
    if (!open) return;
    for (fld.folders) |*sub| folder_rows(f, app, sub, depth + 1, rows);
    for (fld.requests) |*req| request_rows(f, app, req, depth + 1, rows);
    if (!filtering and fld.folders.len == 0 and fld.requests.len == 0) {
        if (rows.slot()) rows.put(f, empty_row(f, depth + 1));
    }
}

fn request_rows(f: *Frame, app: *App, req: *const model.Request, depth: usize, rows: *Rows) void {
    if (filter_query.len > 0 and !req_matches(req)) return;
    const has_ex = req.examples.len > 0;
    const open = has_ex and app.collections.is_expanded(req.id);
    if (rows.slot()) rows.put(f, request_row(f, app, req, depth, open, has_ex));
    if (open) for (req.examples) |*ex| {
        if (rows.slot()) rows.put(f, example_row(f, app, ex, depth + 1));
    };
}

// A group (collection / folder): [chevron | folder icon | name]. The whole row
// toggles, so the chevron is only the indicator.
fn group_row(f: *Frame, app: *App, id: []const u8, depth: usize, open: bool, name: []const u8, bold: bool) *Node {
    const t = f.theme;
    // Folders drag (to reparent); a collection is a fixed root, so it doesn't.
    return wrap_row(f, app, id, depth, .select_toggle, !bold, if (bold) .collection else .folder, &.{
        chevron_slot(f, chevron_icon(t, open)),
        sp(GAP),
        zigui.icon(group_icon(bold, open), .{ .size = ICON, .color = t.muted_foreground }),
        sp(GAP),
        name_cell(name, bold, t.foreground),
        ellipsis(f, app, if (bold) .collection else .folder, id),
    });
}

// A collection carries the dot variant; a folder is plain. Both open when expanded.
fn group_icon(is_collection: bool, open: bool) zigui.Icon {
    if (is_collection) return if (open) .folder_open_dot else .folder_dot;
    return if (open) .folder_open else .folder;
}

fn request_row(f: *Frame, app: *App, req: *const model.Request, depth: usize, open: bool, has_ex: bool) *Node {
    const t = f.theme;
    // The chevron toggles examples on its own; the row selects.
    const chev_ctx = if (has_ex) slot(app, req.id, .toggle, .request) else null;
    const chev = if (has_ex)
        zigui.col(.{
            .width = CHEVRON,
            .shrink = 0,
            .cross = .center,
            .justify = .center,
            .on_click = if (chev_ctx != null) on_click else null,
            .click_ctx = chev_ctx,
            .semantics = &.{ .label = "Examples", .flags = .{ .expanded = if (open) .on else .off } },
        }, &.{
            chevron_icon(t, open),
        })
    else
        sp(CHEVRON);
    return wrap_row(f, app, req.id, depth, .open, true, .request, &.{
        chev,
        sp(GAP),
        if (req.protocol == .grpc)
            grpc_cell(f, req)
        else if (req.protocol.streaming() or req.protocol == .graphql)
            method_cell(f.theme, req.protocol.short_label(), f.theme.primary)
        else
            method_cell(f.theme, req.method.label(), color_maps.method_color(req.method, f.theme)),
        sp(GAP),
        name_cell(req.name, false, t.foreground),
        ellipsis(f, app, .request, req.id),
    });
}

fn example_row(f: *Frame, app: *App, ex: *const model.SavedResponse, depth: usize) *Node {
    const t = f.theme;
    const status_txt = std.fmt.allocPrint(f.arena, "{d}", .{ex.status}) catch "";
    // No chevron slot: the example's extra indent level (INDENT == CHEVRON + GAP)
    // lands its status column exactly under the parent request's method column, so
    // the status right-aligns with the method and the name left-aligns with the title.
    return wrap_row(f, app, ex.id, depth, .open_example, false, .example, &.{
        status_cell(f, status_txt, color_maps.status_color(ex.status, f.theme)),
        sp(GAP),
        name_cell(ex.name, false, t.muted_foreground),
        if (ex.is_default)
            zigui.col(.{ .width = 7, .height = 7, .radius = 4, .bg = color_maps.warn(f.theme) }, &.{})
        else
            sp(0),
        ellipsis(f, app, .example, ex.id),
    });
}

fn empty_row(f: *Frame, depth: usize) *Node {
    return zigui.col(.{ .height = row_h, .justify = .center }, &.{
        zigui.row(.{ .cross = .center }, &.{
            indent(f.arena, f.theme, depth),
            sp(CHEVRON + GAP),
            zigui.text("Empty", .{ .size = 12, .muted = true }),
        }),
    });
}

// Method: left-aligned in its column. Status: centered in the same column (so it
// reads as centered under the parent request's method).
fn method_cell(t: *const zigui.Theme, txt: []const u8, color: zigui.Rgba) *Node {
    if (mobile_style) return zigui.col(.{ .width = LABEL_W, .shrink = 0, .cross = .flex_start, .justify = .center }, &.{
        zigui.row(.{ .cross = .center, .radius = 5, .bg = zigui.mix(t.background, color, 0.18), .pad = .{ .px = 4 } }, &.{
            zigui.text(txt, .{ .size = 9, .weight = .bold, .color = color }),
        }),
    });
    return zigui.col(.{ .width = LABEL_W, .shrink = 0, .cross = .flex_start, .name = "tree-method" }, &.{
        zigui.text(txt, .{ .size = 10, .weight = .bold, .color = color }),
    });
}

// gRPC's method column: the "gRPC" word mark + a call-type icon (Unary/Server/Client/Bidi), both in
// the gRPC accent. No trademarked logo: the word mark is descriptive use, the icon shows the type.
fn grpc_cell(f: *Frame, req: *const model.Request) *Node {
    const color = color_maps.grpc(f.theme);
    return zigui.row(.{ .width = LABEL_W, .shrink = 0, .cross = .center, .gap = .{ .px = 2 } }, &.{
        zigui.icon(grpc_icon.call_type_icon(req.grpc.client_streaming, req.grpc.server_streaming), .{ .size = 11, .color = color }),
        zigui.text("gRPC", .{ .size = 10, .weight = .bold, .color = color }),
    });
}

fn status_cell(f: *Frame, txt: []const u8, color: zigui.Rgba) *Node {
    _ = f;
    return zigui.col(.{ .width = LABEL_W, .shrink = 0, .cross = .center }, &.{
        zigui.text(txt, .{ .size = 10, .weight = .bold, .color = color }),
    });
}

fn chevron_slot(f: *Frame, glyph: *Node) *Node {
    _ = f;
    return zigui.col(.{ .width = CHEVRON, .shrink = 0, .cross = .center, .justify = .center }, &.{glyph});
}

fn chevron_icon(t: *const zigui.Theme, open: bool) *Node {
    return zigui.icon(if (open) .chevron_down else .chevron_right, .{ .size = CHEVRON, .color = t.muted_foreground });
}

// The truncating, growing name: fills the remaining width and clips to one line
// with an ellipsis when the sidebar is too narrow.
fn name_cell(name: []const u8, bold: bool, color: zigui.Rgba) *Node {
    return zigui.col(.{ .grow = 1, .min_width = 0, .name = "tree-name" }, &.{
        zigui.text(name, .{ .size = 12, .weight = if (bold) .semi_bold else .normal, .color = color, .truncate = true }),
    });
}

// A right click opens the row's menu where the pointer is, as the ellipsis does beside it.
fn on_context(ctx: ?*anyopaque, x: f32, y: f32) void {
    const c: *Slot = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(c.id_len > 0);
    std.debug.assert(x >= 0 and y >= 0);
    if (c.app.dialog_covers()) return;
    c.app.menu_anchor = .{ x, y, 0, 0 };
    overlay.open_sidebar(c.app, c.kind, c.id());
}

fn open_ctx(ctx: ?*anyopaque) void {
    const c: *Slot = @ptrCast(@alignCast(ctx.?));
    overlay.open_sidebar(c.app, c.kind, c.id());
}

// Hover-reveal actions button: the slot is always reserved (so the name doesn't
// reflow) but the glyph shows while the row is hovered or its menu is open. Clicking it opens the
// row's context menu, anchored to this ellipsis (only the hovered row writes the
// shared anchor + hitbox, so the click always targets the right row).
fn ellipsis(f: *Frame, app: *App, kind: SidebarKind, id: []const u8) *Node {
    const t = f.theme;
    const show = std.mem.eql(u8, f.hovered_id, id) or menu_row(app, kind, id);
    const c = slot(app, id, .select, kind);
    const live = show and c != null;
    // Freeze the shared anchor while a menu is open: otherwise, as the pointer
    // moves to a different row, that row's ellipsis would overwrite `menu_anchor`
    // and the open menu would jump to follow the cursor.
    return zigui.col(.{
        .width = 22,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .on_click = if (live) open_ctx else null,
        .click_ctx = if (live) c else null,
        .rect_out = if (show and !app.menu_open()) &app.menu_anchor else null,
    }, &.{
        if (show) zigui.icon(.ellipsis, .{ .size = 14, .color = t.muted_foreground }) else sp(0),
    });
}

// The menu is a modal, so the row under it is no longer hovered; its glyph stays with the menu.
fn menu_row(app: *const App, kind: SidebarKind, id: []const u8) bool {
    return switch (app.menu) {
        .sidebar => |m| m.kind == kind and std.mem.eql(u8, m.id, id),
        else => false,
    };
}

// A row's clickable shell: indent guides + selected/hover background + cells (no
// row gap, so the explicit spacers give precise column x positions). The row also
// tracks hover so its ellipsis can reveal.

// `draggable` rows (requests + folders) capture a press as a drag: on_drag/on_drag_end
// supersede on_click, so the click action runs from on_drag_end on a no-move release.
fn wrap_row(f: *Frame, app: *App, id: []const u8, depth: usize, action: Action, draggable: bool, kind: SidebarKind, cells: []const *Node) *Node {
    const t = f.theme;
    const selected = app.collections.is_selected(id);
    const drop = app.tree_drag.highlighting(id);
    var kids: std.ArrayList(*Node) = .empty;
    append(&kids, f, indent(f.arena, f.theme, depth));
    for (cells) |n| append(&kids, f, n);
    const ctx = slot(app, id, action, kind);
    const clicks = !draggable and ctx != null;
    const drags = draggable and ctx != null;
    return zigui.col(.{
        .height = row_h,
        .justify = .center,
        .radius = 4,
        .bg = if (selected) t.accent else if (drop) zigui.mix(t.background, t.accent, 0.4) else null,
        .border = if (drop) t.accent else null,
        .hover_bg = if (selected or drop) null else zigui.mix(t.background, t.accent, 0.5),
        .on_click = if (clicks) on_click else null,
        .on_drag = if (drags) on_drag else null,
        .on_drag_end = if (drags) on_drag_end else null,
        .on_context = if (ctx != null) on_context else null,
        .click_ctx = ctx,
        .hover_id = id,
    }, &.{
        zigui.row(.{ .cross = .center }, kids.toOwnedSlice(f.arena) catch &.{}),
    });
}

// One 1px vertical guide per ancestor depth, centered under that ancestor's chevron.
fn indent(arena: std.mem.Allocator, t: *const zigui.Theme, depth: usize) *Node {
    const guide = zigui.mix(t.background, t.border, 0.6);
    var cells: std.ArrayList(*Node) = .empty;
    cells.append(arena, sp(BASE_PAD)) catch {};
    var k: usize = 0;
    while (k < depth) : (k += 1) {
        cells.append(arena, zigui.row(.{ .width = INDENT, .shrink = 0 }, &.{
            sp(CHEVRON_HALF),
            zigui.col(.{ .width = 1, .shrink = 0, .height = row_h, .bg = guide }, &.{}),
        })) catch {};
    }
    return zigui.row(.{ .shrink = 0, .cross = .center }, cells.toOwnedSlice(arena) catch &.{});
}

fn sp(w: f32) *Node {
    return zigui.col(.{ .width = w, .shrink = 0 }, &.{});
}

fn append(list: *std.ArrayList(*Node), f: *Frame, n: *Node) void {
    list.append(f.arena, n) catch {};
}

test "a row keeps a Dover Legacy id whole, so its collection still opens" {
    const legacy = "019e2eef-fcd1-741e-b5d8-32857f9ec584";
    var c: Slot = undefined;
    c.set_id(legacy);
    try std.testing.expectEqualStrings(legacy, c.id());
}

test "a long request name never shifts the method or name columns" {
    var l = zigui.testing.Layout.init(std.testing.allocator, 240, 80);
    defer l.deinit();
    const names = [_][]const u8{ "Inquiry - W", "Inquiry - Disbursement Status With A Long Tail That Overflows" };
    var method_x: [2]f32 = undefined;
    var name_x: [2]f32 = undefined;
    for (names, 0..) |name, i| {
        l.begin(null);
        try l.layout(zigui.row(.{ .width = 240, .cross = .center }, &.{
            indent(l.arena.allocator(), &l.theme, 2),
            sp(CHEVRON),
            sp(GAP),
            method_cell(&l.theme, "POST", l.theme.foreground),
            sp(GAP),
            name_cell(name, false, l.theme.foreground),
            sp(22),
        }));
        method_x[i] = (try l.get("tree-method")).x;
        name_x[i] = (try l.get("tree-name")).x;
    }
    try std.testing.expectEqual(method_x[0], method_x[1]);
    try std.testing.expectEqual(name_x[0], name_x[1]);
}
