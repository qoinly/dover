// The mobile Collections browser: a stack of expandable collection cards. A card's header
// toggles it open (the chevron turns); open, it lists its requests as two-line rows (an
// outlined method pill + name + URL), with nested folders shown as light inline group
// captions rather than a tree. Search replaces the stack with a flat global list of every
// matching request. Mobile-only; desktop keeps the tree.
const std = @import("std");
const ctx_pool = @import("../core/ctx_pool.zig");
const zigui = @import("zigui");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const model = @import("../model/root.zig");
const tabs = @import("../modules/tabs/tabs.zig");
const color_maps = @import("../core/theme/color_maps.zig");
const haptic = @import("haptic.zig");
const collections_list = @import("collections_list.zig");
const overlay = @import("../core/shell/overlay.zig");
const menu_kind = @import("../core/shell/menu_kind.zig");
const SidebarKind = menu_kind.SidebarKind;
const crud = @import("../modules/collections/crud.zig");

fn press(t: *const zigui.Theme) zigui.Rgba {
    return zigui.mix(t.background, t.muted, 0.4);
}
const ROW_H: f32 = 60; // a request row / folder caption: the 40dp "⋯" target + 10dp padding
const EMPTY_H: f32 = 48;
const DROP_H: f32 = 6; // the drop line's slot in reorder mode
const BODY_PAD: f32 = 6;
const REVEAL_S: f64 = 0.22;

// The one card mid expand/collapse (a tap animates only the card it hits). t0 < 0 means
// "stamp on the next frame": the tap handler has no clock, the view does.
var rev_id: [64]u8 = undefined; // ids.SAFE_MAX
var rev_len: usize = 0;
var rev_t0: f64 = 0;

fn start_reveal(id: []const u8) void {
    rev_len = @min(id.len, rev_id.len);
    @memcpy(rev_id[0..rev_len], id[0..rev_len]);
    rev_t0 = -1;
}

// How much of the card's body shows, 0..1, eased. Settled cards are 0 or 1.
fn reveal(f: *Frame, id: []const u8, open: bool) f32 {
    const target: f32 = if (open) 1 else 0;
    if (rev_len == 0 or !std.mem.eql(u8, rev_id[0..rev_len], id)) return target;
    if (rev_t0 < 0) rev_t0 = f.time;
    const t: f32 = @floatCast(@min((f.time - rev_t0) / REVEAL_S, 1.0));
    if (t >= 1) {
        rev_len = 0;
        return target;
    }
    zigui.animate_motion();
    const inv = 1 - t;
    const e = 1 - inv * inv * inv; // ease-out cubic, the nav slide's curve
    return if (open) e else 1 - e;
}

fn card_bg(t: *const zigui.Theme) zigui.Rgba {
    return color_maps.raised(t);
}

fn count_requests(folders: []const model.Folder, requests: []const model.Request) usize {
    var n: usize = requests.len;
    for (folders) |*fl| n += count_requests(fl.folders, fl.requests);
    return n;
}

pub fn view(f: *Frame, app: *App) *Node {
    pool.reset();
    rows_n = 0;
    prime(app);
    const shown = app.collections.take_reveal(); // a create landed in this card: open it
    if (shown.len > 0 and !is_open(shown)) {
        set_open(shown, true);
        start_reveal(shown);
    }
    var kids: std.ArrayList(*Node) = .empty;
    const ws = app.workspace.id;
    const order = std.mem.eql(u8, app.reorder_id(), ws); // reordering the collections themselves
    if (order) kids.append(f.arena, order_bar(f)) catch {};
    for (app.workspace.collections) |*c| {
        if (!order) {
            kids.append(f.arena, collection_card(f, app, c)) catch {};
            continue;
        }
        if (drop_before(.collection, ws, c.id)) kids.append(f.arena, drop_line(f)) catch {};
        kids.append(f.arena, order_card(f, app, c, ws)) catch {};
    }
    if (order and drop_at_end(.collection, ws)) kids.append(f.arena, drop_line(f)) catch {};
    if (app.workspace.collections.len == 0)
        kids.append(f.arena, empty(f, if (app.store_ok) "No collections yet" else "Couldn't open this workspace")) catch {};
    return zigui.col(.{ .grow = 1, .pad = .{ .px = 12 }, .gap = .{ .px = 10 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn collection_card(f: *Frame, app: *App, c: *const model.Collection) *Node {
    const t = f.theme;
    const ro = std.mem.eql(u8, app.reorder_id(), c.id); // reorder mode: drag handles, Done
    const open = ro or is_open(c.id);
    const total = count_requests(c.folders, c.requests);
    var inner: std.ArrayList(*Node) = .empty;
    inner.append(f.arena, card_header(f, app, c.id, c.name, total, open, ro)) catch {};
    // A collapsing card keeps drawing its body until the animation reaches 0.
    const p = if (ro) 1 else reveal(f, c.id, open);
    if (p > 0) {
        var body: Body = .{};
        add_children(f, app, &body, c.id, c.folders, c.requests, ro);
        if (total == 0) body.add(f, empty_inline(f, "This collection is empty"), EMPTY_H);
        const natural = 1 + BODY_PAD * 2 + body.h;
        const content = zigui.col(.{ .height = natural, .shrink = 0 }, &.{
            zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
            zigui.col(.{ .pad = .{ .px = BODY_PAD } }, body.list.toOwnedSlice(f.arena) catch &.{}),
        });
        // Mid-animation the body sits in a clip box whose height follows the reveal, so the
        // rows slide out from under the header instead of popping in.
        inner.append(f.arena, if (p < 1) zigui.col(.{ .height = natural * p, .clip = true }, &.{content}) else content) catch {};
    }
    return zigui.col(.{
        .radius = 14,
        .bg = card_bg(t),
        .border = t.border,
        .border_width = 1,
    }, inner.toOwnedSlice(f.arena) catch &.{});
}

// A card body's rows plus their summed height (the reveal clips to it).
const Body = struct {
    list: std.ArrayList(*Node) = .empty,
    h: f32 = 0,
    fn add(self: *Body, f: *Frame, n: *Node, h: f32) void {
        self.list.append(f.arena, n) catch return;
        self.h += h;
    }
};

// One parent's children, requests then folders (each folder followed by its own). In
// reorder mode a drop line marks where the dragged sibling would land.
fn add_children(f: *Frame, app: *App, b: *Body, parent: []const u8, folders: []const model.Folder, requests: []const model.Request, ro: bool) void {
    for (requests) |*req| {
        if (ro and drop_before(.request, parent, req.id)) b.add(f, drop_line(f), DROP_H);
        b.add(f, request_row(f, app, req, parent, ro), ROW_H);
    }
    if (ro and drop_at_end(.request, parent)) b.add(f, drop_line(f), DROP_H);
    for (folders) |*fl| {
        if (ro and drop_before(.folder, parent, fl.id)) b.add(f, drop_line(f), DROP_H);
        b.add(f, caption(f, app, fl.id, fl.name, parent, ro), ROW_H);
        add_children(f, app, b, fl.id, fl.folders, fl.requests, ro);
    }
    if (ro and drop_at_end(.folder, parent)) b.add(f, drop_line(f), DROP_H);
}

fn drop_line(f: *Frame) *Node {
    return zigui.col(.{ .height = DROP_H, .justify = .center }, &.{
        zigui.col(.{ .height = 2, .radius = 1, .bg = f.theme.primary }, &.{}),
    });
}

fn card_header(f: *Frame, app: *App, id: []const u8, name: []const u8, total: usize, open: bool, ro: bool) *Node {
    if (ro) return reorder_header(f, name);
    const t = f.theme;
    // Arena, not a stack buffer: a node holds the slice and draws it later this frame.
    const count_txt = std.fmt.allocPrint(f.arena, "{d}", .{total}) catch "0";
    const head = tap_ctx(app, id, .collection, .toggle);
    return zigui.row(.{
        .height = 58,
        .cross = .center,
        .gap = .{ .px = 12 },
        .pad = .{ .px = 14 },
        .radius = 14,
        .hover_bg = press(t),
        .on_click = if (head != null) on_tap else null,
        .on_long_press = if (head != null) on_long else null,
        .click_ctx = head,
        .rect_out = if (head) |c| &c.rect else null,
        .semantics = &.{
            .key = zigui.semantics.key_of(id),
            .flags = .{ .expanded = if (open) .on else .off },
        },
    }, &.{
        zigui.col(.{
            .width = 32,
            .height = 32,
            .shrink = 0,
            .radius = 9,
            .bg = zigui.mix(card_bg(t), t.foreground, 0.08),
            .cross = .center,
            .justify = .center,
        }, &.{
            zigui.icon(if (open) .folder_open else .folder, .{ .size = 17, .color = t.muted_foreground }),
        }),
        zigui.col(.{ .grow = 1 }, &.{
            zigui.text(if (name.len > 0) name else "Collection", .{ .size = 15, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
        }),
        zigui.row(.{
            .cross = .center,
            .radius = 9,
            .bg = zigui.mix(card_bg(t), t.foreground, 0.07),
            .pad = .{ .px = 7 },
        }, &.{
            zigui.text(count_txt, .{ .size = 11, .weight = .semi_bold, .color = t.muted_foreground }),
        }),
        zigui.icon(if (open) .chevron_down else .chevron_right, .{ .size = 18, .color = t.muted_foreground }),
        more_btn(f, app, id, .collection),
    });
}

fn reorder_header(f: *Frame, name: []const u8) *Node {
    const t = f.theme;
    return zigui.row(.{ .height = 58, .cross = .center, .gap = .{ .px = 12 }, .pad = .{ .px = 14 } }, &.{
        zigui.col(.{ .grow = 1, .gap = .{ .px = 2 } }, &.{
            zigui.text(if (name.len > 0) name else "Collection", .{ .size = 15, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
            zigui.text("Drag the handles to reorder", .{ .size = 12, .color = t.muted_foreground, .truncate = true }),
        }),
        zigui.adaptive.button(.{ .label = "Done", .on_click = zigui.on(App, stop_reorder) }),
    });
}

// Reordering the collections: a bar naming the mode with Done, then each collection as a
// folded card whose handle drags it among the others.
fn order_bar(f: *Frame) *Node {
    const t = f.theme;
    // No inset: the bar's text and Done share the cards' 12dp edges.
    return zigui.row(.{ .height = 44, .cross = .center, .gap = .{ .px = 12 } }, &.{
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text("Drag to reorder", .{ .size = 13, .color = t.muted_foreground, .truncate = true }),
        }),
        zigui.adaptive.button(.{ .label = "Done", .on_click = zigui.on(App, stop_reorder) }),
    });
}

fn order_card(f: *Frame, app: *App, c: *const model.Collection, ws: []const u8) *Node {
    const t = f.theme;
    const total = count_requests(c.folders, c.requests);
    const count_txt = std.fmt.allocPrint(f.arena, "{d}", .{total}) catch "0";
    return zigui.row(.{
        .height = 58,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 6 },
        .radius = 14,
        .bg = if (is_dragged(c.id)) lifted(t) else card_bg(t),
        .border = t.border,
        .border_width = 1,
        .rect_out = track(c.id, ws, .collection),
    }, &.{
        grip(f, app, c.id, .collection),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(if (c.name.len > 0) c.name else "Collection", .{ .size = 15, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
        }),
        zigui.row(.{ .cross = .center, .radius = 9, .bg = zigui.mix(card_bg(t), t.foreground, 0.07), .pad = .{ .px = 7 } }, &.{
            zigui.text(count_txt, .{ .size = 11, .weight = .semi_bold, .color = t.muted_foreground }),
        }),
        zigui.col(.{ .width = 8, .shrink = 0 }, &.{}),
    });
}

fn stop_reorder(app: *App) void {
    app.reorder_len = 0;
}

// The request open beside the list in a two-pane layout; empty in single pane, where the
// request takes the whole screen.
pub var open_id: []const u8 = "";
pub var open_tint: zigui.Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 }; // the work sheet's color
// The request whose page still covers this one, and how much (iOS keeps its row selected
// while that page slides back over or off it); set by the shell before each build.
pub var glow_id: []const u8 = "";
pub var glow: f32 = 0;

fn request_row(f: *Frame, app: *App, req: *const model.Request, parent: []const u8, ro: bool) *Node {
    const t = f.theme;
    const is_open_req = !ro and open_id.len > 0 and std.mem.eql(u8, req.id, open_id);
    var lines: std.ArrayList(*Node) = .empty;
    lines.append(f.arena, zigui.text(if (req.name.len > 0) req.name else "Request", .{ .size = 14, .color = t.foreground, .truncate = true })) catch {};
    if (req.url.len > 0)
        lines.append(f.arena, zigui.text(req.url, .{ .size = 12, .color = t.muted_foreground, .truncate = true })) catch {};
    const text_col = zigui.col(.{ .grow = 1, .gap = .{ .px = 3 } }, lines.toOwnedSlice(f.arena) catch &.{});
    if (ro) return zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .gap = .{ .px = 12 },
        .pad = .{ .px = 10 },
        .radius = 10,
        .bg = if (is_dragged(req.id)) lifted(t) else null,
        .rect_out = track(req.id, parent, .request),
        .semantics = &.{ .key = zigui.semantics.key_of(req.id) },
    }, &.{ method_badge(f, req), text_col, grip(f, app, req.id, .request) });
    const row_tap = tap_ctx(app, req.id, .request, .open);
    return zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .gap = .{ .px = 12 },
        .pad = .{ .px = 10 },
        .radius = 10,
        .bg = if (is_open_req) open_tint else glow_of(t, req.id),
        .hover_bg = if (is_open_req) null else press(t),
        .on_click = if (row_tap != null) on_tap else null,
        .on_long_press = if (row_tap != null) on_long else null,
        .click_ctx = row_tap,
        .rect_out = if (row_tap) |c| &c.rect else null,
        // The row holds its own More button, so it says it is one itself, in one breath.
        .semantics = &.{ .key = zigui.semantics.key_of(req.id), .role = .button, .label = row_label(f, req) },
    }, &.{ method_badge(f, req), text_col, more_btn(f, app, req.id, .request) });
}

// "GET List Posts, /posts": the verb (or protocol), the name, then where it goes.
fn row_label(f: *Frame, req: *const model.Request) []const u8 {
    const verb = if (req.protocol == .http) req.method.label() else req.protocol.short_label();
    const name = if (req.name.len > 0) req.name else "Request";
    std.debug.assert(verb.len > 0);
    return row_label_of(f.arena, verb, name, spoken_path(req.url));
}

// Where a request goes, as a label may say it: any service that reads the screen reads
// labels, so the userinfo (user:pass@) and the query, where a literal key or token sits, stay out.
fn spoken_path(url: []const u8) []const u8 {
    var p = collections_list.path_of(url);
    const cut = std.mem.indexOfAny(u8, p, "?#") orelse p.len;
    p = p[0..cut];
    const host_end = std.mem.indexOfScalar(u8, p, '/') orelse p.len;
    if (std.mem.lastIndexOfScalar(u8, p[0..host_end], '@')) |at| p = p[at + 1 ..];
    std.debug.assert(p.len <= url.len);
    std.debug.assert(std.mem.indexOfAny(u8, p, "?#") == null);
    return p;
}

test "a request row's label leaves out the userinfo and the query" {
    try std.testing.expectEqualStrings("api.example.com/v1", spoken_path("https://user:pass@api.example.com/v1?token=abc123"));
    try std.testing.expectEqualStrings("api.example.com", spoken_path("https://sk_live_key@api.example.com?api_key=abc"));
    try std.testing.expectEqualStrings("/posts", spoken_path("https://{{BASE_URL}}/posts?api_key=abc#top"));
    try std.testing.expectEqualStrings("/users/@me", spoken_path("{{BASE_URL}}/users/@me"));
    try std.testing.expectEqualStrings("", spoken_path(""));
}

fn row_label_of(a: std.mem.Allocator, verb: []const u8, name: []const u8, path: []const u8) []const u8 {
    std.debug.assert(name.len > 0);
    if (path.len == 0) return std.fmt.allocPrint(a, "{s} {s}", .{ verb, name }) catch name;
    return std.fmt.allocPrint(a, "{s} {s}, {s}", .{ verb, name, path }) catch name;
}

test "a request row reads as its verb, its name and its path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("GET List Posts, /posts", row_label_of(arena.allocator(), "GET", "List Posts", "/posts"));
    try std.testing.expectEqualStrings("WS Feed", row_label_of(arena.allocator(), "WS", "Feed", ""));
}

fn glow_of(t: *const zigui.Theme, id: []const u8) ?zigui.Rgba {
    if (glow <= 0 or !std.mem.eql(u8, id, glow_id)) return null;
    var c = press(t);
    c.a = std.math.clamp(glow, 0, 1);
    return c;
}

fn method_badge(f: *Frame, req: *const model.Request) *Node {
    return badge(f, req.protocol, req.method);
}

// The outlined verb (or protocol) a request row leads with; search hits wear it too.
pub fn badge(f: *Frame, protocol: model.Protocol, method: model.Method) *Node {
    const t = f.theme;
    const txt = if (protocol == .http) method.label() else protocol.short_label();
    const color = if (protocol == .http) color_maps.method_color(method, t) else t.primary;
    // shrink 0 (here and on the trailing button): a long name must truncate, not squeeze
    // the badge column and shift the row out of line with its neighbors.
    return zigui.col(.{ .width = 60, .shrink = 0, .cross = .flex_start, .justify = .center }, &.{
        zigui.row(.{
            .cross = .center,
            .radius = 6,
            .border = color,
            .border_width = 1,
            .pad = .{ .px = 5 },
        }, &.{
            zigui.text(txt, .{ .size = 9, .weight = .bold, .color = color }),
        }),
    });
}

fn caption(f: *Frame, app: *App, id: []const u8, name: []const u8, parent: []const u8, ro: bool) *Node {
    const t = f.theme;
    const held: ?*Tap = if (ro) null else tap_ctx(app, id, .folder, .more);
    return zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .gap = .{ .px = 7 },
        .pad = .{ .px = 10 },
        .radius = 10,
        .bg = if (ro and is_dragged(id)) lifted(t) else null,
        .on_long_press = if (held != null) on_long else null,
        .click_ctx = held,
        .rect_out = if (held) |h| &h.rect else track(id, parent, .folder),
        .semantics = &.{ .key = zigui.semantics.key_of(id) },
    }, &.{
        zigui.icon(.folder, .{ .size = 13, .color = t.muted_foreground }),
        zigui.text(if (name.len > 0) name else "Folder", .{ .size = 11, .weight = .bold, .color = t.muted_foreground }),
        zigui.col(.{ .grow = 1 }, &.{}),
        if (ro) grip(f, app, id, .folder) else more_btn(f, app, id, .folder),
    });
}

fn empty(f: *Frame, msg: []const u8) *Node {
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .pad = .{ .px = 28 }, .gap = .{ .px = 8 } }, &.{
        zigui.icon(.folder, .{ .size = 32, .color = f.theme.muted_foreground }),
        zigui.text(msg, .{ .size = 13, .color = f.theme.muted_foreground }),
    });
}
fn empty_inline(f: *Frame, msg: []const u8) *Node {
    return zigui.row(.{ .height = EMPTY_H, .cross = .center, .justify = .center }, &.{
        zigui.text(msg, .{ .size = 12, .color = f.theme.muted_foreground }),
    });
}

// Which collection cards are expanded (a small set of ids; session-lived).
var open_ids: [32][48]u8 = undefined;
var open_lens: [32]usize = undefined;
var open_n: usize = 0;
var primed: bool = false;

fn is_open(id: []const u8) bool {
    var i: usize = 0;
    while (i < open_n) : (i += 1) {
        if (std.mem.eql(u8, open_ids[i][0..open_lens[i]], id)) return true;
    }
    return false;
}
fn set_open(id: []const u8, on: bool) void {
    var i: usize = 0;
    while (i < open_n) : (i += 1) {
        if (std.mem.eql(u8, open_ids[i][0..open_lens[i]], id)) {
            if (!on) { // swap-remove (skip the move when i is already the last slot: no aliasing)
                open_n -= 1;
                if (i != open_n) {
                    open_lens[i] = open_lens[open_n];
                    @memcpy(open_ids[i][0..open_lens[i]], open_ids[open_n][0..open_lens[i]]);
                }
            }
            return;
        }
    }
    if (on and open_n < open_ids.len and id.len <= open_ids[0].len) {
        open_lens[open_n] = id.len;
        @memcpy(open_ids[open_n][0..id.len], id);
        open_n += 1;
    }
}
// Open the first collection by default so content shows without a tap; once only.
fn prime(app: *App) void {
    if (primed) return;
    if (app.workspace.collections.len == 0) return;
    primed = true;
    set_open(app.workspace.collections[0].id, true);
}

// Stable click context, not in the frame arena: a press is held from press to release across
// frames.
const Op = enum { toggle, open, more };
const Tap = struct {
    app: *App,
    op: Op,
    skind: SidebarKind,
    id_buf: [96]u8 = undefined,
    id_len: usize = 0,
    rect: [4]f32 = .{ 0, 0, 0, 0 }, // the control as drawn: the iOS menu grows out of it
    fn id(self: *const Tap) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};
// Stable across frames (zigui holds a ctx from press to release), one slot a row however
// many rows, so no two rows share a slot.
var pool: ctx_pool.CtxPool(Tap) = .{};

// The row's tap context, or null when no slot could be had: the row then takes no tap.
fn tap_ctx(app: *App, id_s: []const u8, skind: SidebarKind, op: Op) ?*Tap {
    const c = pool.next(app.sys.gpa) orelse return null;
    c.app = app;
    c.op = op;
    c.rect = .{ 0, 0, 0, 0 };
    c.skind = skind;
    c.id_len = @min(id_s.len, c.id_buf.len);
    @memcpy(c.id_buf[0..c.id_len], id_s[0..c.id_len]);
    std.debug.assert(c.id_len <= c.id_buf.len);
    std.debug.assert(pool.n > 0);
    return c;
}

fn on_tap(ctx: ?*anyopaque) void {
    const c: *Tap = @ptrCast(@alignCast(ctx.?));
    switch (c.op) {
        .toggle => {
            const opening = !is_open(c.id());
            set_open(c.id(), opening);
            start_reveal(c.id());
            // An opened card is where the + menu's New Folder and requests go.
            if (opening) c.app.collections.select(c.id());
        },
        .open => {
            c.app.collections.select(c.id());
            tabs.open(c.app, c.id());
        },
        .more => {
            c.app.menu_anchor = c.rect;
            overlay.open_sidebar(c.app, c.skind, c.id());
        },
    }
}

// Long-press anywhere on a row = its "⋯": the same actions, with a thump so the hold reads
// as a gesture taking over (a plain tap is silent). On iOS the row lifts into a context menu.
fn on_long(ctx: ?*anyopaque) void {
    const c: *Tap = @ptrCast(@alignCast(ctx.?));
    haptic.hold();
    c.app.menu_anchor = c.rect;
    overlay.open_sidebar(c.app, c.skind, c.id());
    held_kind = c.skind;
    held_len = c.id_len;
    @memcpy(held_buf[0..held_len], c.id_buf[0..c.id_len]);
    overlay.held_preview = held_preview;
}

// The row the last long press lifted, by id: the preview rebuilds it while the menu is up.
var held_kind: SidebarKind = .request;
var held_buf: [96]u8 = undefined;
var held_len: usize = 0;

// The held row's content without its controls, drawn in the context menu's preview.
fn held_preview(f: *Frame, app: *App) ?*Node {
    const t = f.theme;
    const id = held_buf[0..held_len];
    switch (held_kind) {
        .request => {
            const req = find_request(app, id) orelse return null;
            return zigui.row(.{
                .height = ROW_H,
                .cross = .center,
                .gap = .{ .px = 12 },
                .pad = .{ .px = 10 },
            }, &.{ method_badge(f, req), zigui.col(.{ .grow = 1, .gap = .{ .px = 3 } }, &.{
                zigui.text(if (req.name.len > 0) req.name else "Request", .{ .size = 14, .color = t.foreground, .truncate = true }),
                zigui.text(req.url, .{ .size = 12, .color = t.muted_foreground, .truncate = true }),
            }) });
        },
        .folder => {
            const name = crud.find_name(app, id) orelse return null;
            return zigui.row(.{ .height = ROW_H, .cross = .center, .gap = .{ .px = 7 }, .pad = .{ .px = 10 } }, &.{
                zigui.icon(.folder, .{ .size = 13, .color = t.muted_foreground }),
                zigui.text(if (name.len > 0) name else "Folder", .{ .size = 11, .weight = .bold, .color = t.muted_foreground }),
            });
        },
        .collection => {
            const name = crud.find_name(app, id) orelse return null;
            return zigui.row(.{ .height = 58, .cross = .center, .gap = .{ .px = 12 }, .pad = .{ .px = 14 } }, &.{
                zigui.icon(.folder, .{ .size = 17, .color = t.muted_foreground }),
                zigui.text(if (name.len > 0) name else "Collection", .{ .size = 15, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
            });
        },
        .example => return null,
    }
}

fn find_request(app: *App, id: []const u8) ?*const model.Request {
    for (app.workspace.collections) |*c| if (request_in(c.folders, c.requests, id)) |r| return r;
    return null;
}
fn request_in(folders: []const model.Folder, requests: []const model.Request, id: []const u8) ?*const model.Request {
    for (requests) |*r| if (std.mem.eql(u8, r.id, id)) return r;
    for (folders) |*fl| if (request_in(fl.folders, fl.requests, id)) |r| return r;
    return null;
}

// The trailing "⋯" that opens a row's action sheet (rename / add / duplicate / delete).
fn more_btn(f: *Frame, app: *App, id: []const u8, skind: SidebarKind) *Node {
    const more = tap_ctx(app, id, skind, .more);
    return zigui.col(.{
        .width = 40,
        .height = 40,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .radius = 20,
        .hover_bg = press(f.theme),
        .on_click = if (more != null) on_tap else null,
        .click_ctx = more,
        .rect_out = if (more) |c| &c.rect else null,
        .semantics = &.{ .label = "More actions" },
    }, &.{
        zigui.icon(.ellipsis, .{ .size = 18, .color = f.theme.muted_foreground }),
    });
}

// Reorder mode: the card's rows record their on-screen rect each frame (rect_out) so a handle drag can
// map the finger's y to a drop slot among the dragged row's siblings (same kind, same
// parent). The drop commits through Store.reorder.

const IdBuf = struct {
    b: [96]u8 = undefined,
    n: usize = 0,
    fn set(self: *IdBuf, s: []const u8) void {
        self.n = @min(s.len, self.b.len);
        @memcpy(self.b[0..self.n], s[0..self.n]);
    }
    fn get(self: *const IdBuf) []const u8 {
        return self.b[0..self.n];
    }
};

const Row = struct { id: IdBuf = .{}, parent: IdBuf = .{}, kind: SidebarKind = .request, rect: [4]f32 = .{ 0, 0, 0, 0 } };
var rows: [256]Row = undefined;
var rows_n: usize = 0;

fn track(id: []const u8, parent: []const u8, kind: SidebarKind) ?*[4]f32 {
    if (rows_n >= rows.len) return null;
    const r = &rows[rows_n];
    rows_n += 1;
    r.* = .{ .kind = kind };
    r.id.set(id);
    r.parent.set(parent);
    return &r.rect;
}

const Target = enum { none, before, end };
var drag: struct {
    active: bool = false,
    moved: bool = false,
    app: ?*App = null,
    id: IdBuf = .{},
    parent: IdBuf = .{},
    kind: SidebarKind = .request,
    y0: f32 = 0,
    target: Target = .none,
    before: IdBuf = .{},
} = .{};

fn is_dragged(id: []const u8) bool {
    return drag.active and drag.moved and std.mem.eql(u8, drag.id.get(), id);
}
fn in_group(kind: SidebarKind, parent: []const u8) bool {
    return drag.active and drag.moved and drag.kind == kind and std.mem.eql(u8, drag.parent.get(), parent);
}
fn drop_before(kind: SidebarKind, parent: []const u8, id: []const u8) bool {
    return in_group(kind, parent) and drag.target == .before and std.mem.eql(u8, drag.before.get(), id);
}
fn drop_at_end(kind: SidebarKind, parent: []const u8) bool {
    return in_group(kind, parent) and drag.target == .end;
}

fn lifted(t: *const zigui.Theme) zigui.Rgba {
    return zigui.mix(card_bg(t), t.primary, 0.14);
}

// The drag handle. It captures the press (on_drag), so the finger drags the row instead
// of scrolling the list.
fn grip(f: *Frame, app: *App, id: []const u8, skind: SidebarKind) *Node {
    const handle = tap_ctx(app, id, skind, .more);
    return zigui.col(.{
        .width = 40,
        .height = 40,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .on_drag = if (handle != null) on_handle_drag else null,
        .on_drag_end = if (handle != null) on_handle_drop else null,
        .click_ctx = handle,
    }, &.{zigui.icon(.grip_vertical, .{ .size = 18, .color = f.theme.muted_foreground })});
}

fn on_handle_drag(ctx: ?*anyopaque, _: f32, y: f32) void {
    if (!drag.active) {
        // The press: copy what the drag needs now, as the ctx slot is reused next frame.
        const c: *Tap = @ptrCast(@alignCast(ctx.?));
        const row = find_row(c.id()) orelse return;
        drag = .{ .active = true, .app = c.app, .kind = c.skind, .y0 = y };
        drag.id.set(c.id());
        drag.parent.set(row.parent.get());
        haptic.hold();
        return;
    }
    if (@abs(y - drag.y0) > 6) drag.moved = true;
    if (drag.moved) retarget(y);
}

fn on_handle_drop(_: ?*anyopaque) void {
    defer drag = .{};
    if (!drag.active or drag.target == .none) return;
    const app = drag.app orelse return;
    if (!app.store_ok) return;
    const before: ?[]const u8 = if (drag.target == .before) drag.before.get() else null;
    app.store.reorder(drag.id.get(), before) catch return app.toast("Couldn't reorder", .destructive);
    app.workspace = app.store.workspace; // a store mutation reloads into a fresh snapshot
    haptic.tap();
}

fn find_row(id: []const u8) ?*const Row {
    for (rows[0..rows_n]) |*r| if (std.mem.eql(u8, r.id.get(), id)) return r;
    return null;
}

// The drop slot for a finger at y: before the first sibling whose middle is below it, else
// the end. A slot that would leave the order unchanged shows nothing.
fn retarget(y: f32) void {
    var seen_self = false;
    var next_after_self: ?[]const u8 = null;
    var first_below: ?[]const u8 = null;
    for (rows[0..rows_n]) |*r| {
        if (r.kind != drag.kind or !std.mem.eql(u8, r.parent.get(), drag.parent.get())) continue;
        if (std.mem.eql(u8, r.id.get(), drag.id.get())) {
            seen_self = true;
            continue;
        }
        if (seen_self and next_after_self == null) next_after_self = r.id.get();
        if (first_below == null and r.rect[1] + r.rect[3] / 2 > y) first_below = r.id.get();
    }
    if (first_below) |b| {
        if (next_after_self != null and std.mem.eql(u8, b, next_after_self.?)) {
            drag.target = .none;
        } else {
            drag.target = .before;
            drag.before.set(b);
        }
    } else {
        drag.target = if (next_after_self == null) .none else .end;
    }
}
