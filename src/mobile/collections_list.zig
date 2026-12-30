// The phone's collections as the platform's lists drill, the way Files and Mail do: the root
// lists the collections, and a collection or folder screen lists its folders, then its
// requests. A row opens what it names; a long press lifts it into its context menu (rename,
// duplicate, export, delete), so no row carries its own "..." button. The bar's + adds into
// the open collection or folder, which is selected while its screen is the top one.
// Single pane only: two panes keep the sidebar outline (collections_browser).
const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const model = @import("../model/root.zig");
const tabs = @import("../modules/tabs/tabs.zig");
const color_maps = @import("../core/theme/color_maps.zig");
const haptic = @import("haptic.zig");
const overlay = @import("../core/shell/overlay.zig");
const menu_kind = @import("../core/shell/menu_kind.zig");
const SidebarKind = menu_kind.SidebarKind;
const History = @import("../history.zig");
const history_cap = History.CAP;

pub const ROUTE = "container";

const BADGE_W: f32 = 46;
const BADGE_H: f32 = 20;
const RECENT_MAX = 4;
const is_cupertino = builtin.os.tag == .ios;
// The card edge to a row's leading view, and from it to the label: the list's own metrics (UIKit
// 20 and 14, Material's list item 16 and 16), so a divider inset by them starts at the text.
pub const LEAD_GAP: f32 = if (is_cupertino) 14 else 16;
pub const EDGE: f32 = if (is_cupertino) 20 else 16;

// A row's tap and hold context: the press is held across frames, so it lives here, not in the
// frame arena. Reset once per frame (the root and a container build in one frame mid slide).
const Hit = struct {
    app: *App,
    nav: *zigui.NavStack,
    kind: SidebarKind,
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    in_recent: bool = false, // a Recent row: its detail line is the collection, not the path

    fn id(self: *const Hit) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};
// Room for two screens of rows (a push or pop builds both); a longer folder's rows past it
// would not answer taps.
var pool: [512]Hit = undefined;
var pool_n: usize = 0;
var pool_t: f64 = -1;

fn hit(f: *Frame, app: *App, nav: *zigui.NavStack, kind: SidebarKind, id_s: []const u8) ?*Hit {
    if (f.time != pool_t) {
        pool_t = f.time;
        pool_n = 0;
    }
    if (pool_n >= pool.len) return null;
    const h = &pool[pool_n];
    pool_n += 1;
    h.* = .{ .app = app, .nav = nav, .kind = kind };
    h.id_len = @min(id_s.len, h.id_buf.len);
    @memcpy(h.id_buf[0..h.id_len], id_s[0..h.id_len]);
    return h;
}

// Per depth, the container its screen opened: that row stays selected while the screen it
// opened covers it, at every level back up.
var opened: [8][64]u8 = undefined;
var opened_len: [8]usize = @splat(0);

fn on_open(ctx: ?*anyopaque) void {
    const h: *Hit = @ptrCast(@alignCast(ctx.?));
    if (h.kind == .request) {
        h.app.collections.select(h.id());
        return tabs.open(h.app, h.id());
    }
    const d = @min(h.nav.depth, opened.len - 1);
    opened_len[d] = h.id_len;
    @memcpy(opened[d][0..h.id_len], h.id());
    const name = container_name(h.app.workspace.collections, h.id()) orelse "";
    h.nav.push_with(ROUTE, if (name.len > 0) name else "Untitled", h.id());
}

// A hold lifts the row into its context menu, with a thump: the gesture takes over.
fn on_hold(ctx: ?*anyopaque) void {
    const h: *Hit = @ptrCast(@alignCast(ctx.?));
    haptic.hold();
    h.app.menu_anchor = h.rect;
    overlay.open_sidebar(h.app, h.kind, h.id());
    held = h.*;
    overlay.held_preview = held_preview;
}

var held: ?Hit = null;

// The held row, rebuilt for the menu's preview while the menu is up.
fn held_preview(f: *Frame, app: *App) ?*Node {
    const h = held orelse return null;
    if (h.kind == .request) {
        const found = find_request_in(app.workspace.collections, h.id()) orelse return null;
        const detail = if (h.in_recent) found.collection else path_of(found.req.url);
        return request_row(f, found.req, detail, null, 0);
    }
    const c = find_container(app.workspace.collections, h.id()) orelse return null;
    return container_tile(f, c, color_of(app, h.id()), null, 0);
}

// The root screen: the requests sent last (one tap back to them, however deep they sit),
// then the collections, each in its own color.
pub fn root(f: *Frame, app: *App, nav: *zigui.NavStack) *Node {
    _ = app.collections.take_reveal(); // the cards' open request; this list has no cards
    const cols = app.workspace.collections;
    if (!app.store_ok) {
        const said = std.fmt.allocPrint(f.arena, "Couldn't open {s}", .{app.workspace_name}) catch "Couldn't open the workspace";
        return empty(f, said, "Try it again from the list of workspaces.");
    }
    if (cols.len == 0) return empty(f, "No collections yet", "Tap + to make one, or import one.");
    var sections: std.ArrayList(*Node) = .empty;
    const recent = recent_section(f, app, nav);
    if (recent) |r| sections.append(f.arena, r) catch {};
    var tiles: std.ArrayList(*Node) = .empty;
    for (cols) |*c| {
        const h = hit(f, app, nav, .collection, c.id);
        const box: Container = .{ .id = c.id, .name = c.name, .folders = c.folders, .requests = c.requests };
        tiles.append(f.arena, container_tile(f, box, palette_of(c.id), h, glow_for(nav, c.id))) catch {};
    }
    const list = tiles.toOwnedSlice(f.arena) catch &.{};
    const header: ?[]const u8 = if (recent != null) "Collections" else null;
    const first = recent == null;
    sections.append(f.arena, zigui.adaptive.list_section(.{ .header = header, .first = first, .flush = first and !is_cupertino }, list)) catch {};
    return zigui.col(.{}, sections.toOwnedSlice(f.arena) catch &.{});
}

// Up to RECENT_MAX requests from this workspace's history, newest first, one row each, that
// still exist; null when there are none.
fn recent_section(f: *Frame, app: *App, nav: *zigui.NavStack) ?*Node {
    var buf: [history_cap]*const History.Entry = undefined;
    const entries = app.history.of_workspace(app.workspace_id(), &buf);
    var seen: [RECENT_MAX][]const u8 = undefined;
    var n: usize = 0;
    var tiles: std.ArrayList(*Node) = .empty;
    const open_id = active_request_id(app);
    for (entries) |e| {
        if (n >= RECENT_MAX) break;
        const rid = e.rid();
        if (rid.len == 0 or contains(seen[0..n], rid)) continue;
        const found = find_request_in(app.workspace.collections, rid) orelse continue;
        seen[n] = found.req.id;
        n += 1;
        const h = hit(f, app, nav, .request, found.req.id);
        if (h) |x| x.in_recent = true;
        const glow = if (std.mem.eql(u8, found.req.id, open_id)) request_glow(nav) else 0;
        tiles.append(f.arena, request_row(f, found.req, found.collection, h, glow)) catch {};
    }
    if (n == 0) return null;
    const list = tiles.toOwnedSlice(f.arena) catch return null;
    return zigui.adaptive.list_section(.{
        .header = "Recent",
        .first = true,
        .flush = !is_cupertino, // the search bar's own 16 is the gap above
        .divider_inset = EDGE + BADGE_W + LEAD_GAP,
    }, list);
}

fn contains(ids: []const []const u8, id: []const u8) bool {
    for (ids) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

// A collection or folder screen: its folders, then its requests. While it is the top page, its
// container is the selection, so the bar's + adds here.
pub fn container(f: *Frame, app: *App, nav: *zigui.NavStack, id: []const u8) *Node {
    const found = find_container(app.workspace.collections, id) orelse
        return empty(f, "This folder is gone", "It was deleted or moved.");
    if (nav.above() == null and !app.collections.is_selected(id)) app.collections.select(id);
    var sections: std.ArrayList(*Node) = .empty;
    if (found.folders.len > 0) {
        var tiles: std.ArrayList(*Node) = .empty;
        const color = color_of(app, id); // the folders here all belong to its collection
        for (found.folders) |*fl| {
            const h = hit(f, app, nav, .folder, fl.id);
            const box: Container = .{ .id = fl.id, .name = fl.name, .folders = fl.folders, .requests = fl.requests };
            tiles.append(f.arena, container_tile(f, box, color, h, glow_for(nav, fl.id))) catch {};
        }
        sections.append(f.arena, zigui.adaptive.list_section(.{ .first = true }, tiles.toOwnedSlice(f.arena) catch &.{})) catch {};
    }
    if (found.requests.len > 0) {
        var tiles: std.ArrayList(*Node) = .empty;
        const open_id = active_request_id(app);
        for (found.requests) |*r| {
            const h = hit(f, app, nav, .request, r.id);
            const glow = if (std.mem.eql(u8, r.id, open_id)) request_glow(nav) else 0;
            tiles.append(f.arena, request_row(f, r, path_of(r.url), h, glow)) catch {};
        }
        sections.append(f.arena, zigui.adaptive.list_section(.{ .first = found.folders.len == 0, .divider_inset = EDGE + BADGE_W + LEAD_GAP }, tiles.toOwnedSlice(f.arena) catch &.{})) catch {};
    }
    if (sections.items.len == 0) return empty(f, "Nothing here yet", "Tap + to add a request or a folder.");
    return zigui.col(.{}, sections.toOwnedSlice(f.arena) catch &.{});
}

// A collection or folder: its color's tile, its name over what it holds, a chevron.
fn container_tile(f: *Frame, c: Container, color: zigui.Rgba, h: ?*Hit, glow: f32) *Node {
    return zigui.adaptive.list_tile(.{
        .title = if (c.name.len > 0) c.name else "Untitled",
        .subtitle = summary(f, c),
        .icon = .folder,
        .icon_color = color,
        .navigates = true,
        .key = zigui.semantics.key_of(c.id),
        .highlight = glow,
        .on_click = if (h != null) on_open else null,
        .on_long_press = if (h != null) on_hold else null,
        .rect_out = if (h) |x| &x.rect else null,
        .ctx = h,
    });
}

// "10 requests, 2 folders" as words beside the name: every request and every folder inside it,
// at any depth, so the two counts read alike.
fn summary(f: *Frame, c: Container) []const u8 {
    const reqs = count_requests(c.folders, c.requests);
    const dirs = count_folders(c.folders);
    const r_word = if (reqs == 1) "request" else "requests";
    if (dirs == 0) return std.fmt.allocPrint(f.arena, "{d} {s}", .{ reqs, r_word }) catch "";
    const f_word = if (dirs == 1) "folder" else "folders";
    return std.fmt.allocPrint(f.arena, "{d} {s} \u{00b7} {d} {s}", .{ reqs, r_word, dirs, f_word }) catch "";
}

fn count_folders(folders: []const model.Folder) usize {
    var n: usize = folders.len;
    for (folders) |*fl| n += count_folders(fl.folders);
    return n;
}

// A request: its method badge, its name over `detail` (its path, or its collection in Recent).
fn request_row(f: *Frame, req: *const model.Request, detail: []const u8, h: ?*Hit, glow: f32) *Node {
    return zigui.adaptive.list_tile(.{
        .title = if (req.name.len > 0) req.name else "Request",
        .subtitle = detail,
        .key = zigui.semantics.key_of(req.id),
        .leading = method_badge(f, req),
        .highlight = glow,
        .on_click = if (h != null) on_open else null,
        .on_long_press = if (h != null) on_hold else null,
        .rect_out = if (h) |x| &x.rect else null,
        .ctx = h,
    });
}

// A collection's color: picked from iOS's system palette by its id, so it holds across renames
// and every device draws it the same; a folder takes its collection's.
const palette = [_]zigui.Rgba{
    .{ .r = 0.0, .g = 0.478, .b = 1.0, .a = 1 }, // blue
    .{ .r = 0.345, .g = 0.337, .b = 0.839, .a = 1 }, // indigo
    .{ .r = 0.686, .g = 0.322, .b = 0.871, .a = 1 }, // purple
    .{ .r = 1.0, .g = 0.176, .b = 0.333, .a = 1 }, // pink
    .{ .r = 1.0, .g = 0.231, .b = 0.188, .a = 1 }, // red
    .{ .r = 1.0, .g = 0.584, .b = 0.0, .a = 1 }, // orange
    .{ .r = 0.204, .g = 0.78, .b = 0.349, .a = 1 }, // green
    .{ .r = 0.188, .g = 0.69, .b = 0.78, .a = 1 }, // teal
    .{ .r = 0.196, .g = 0.678, .b = 0.902, .a = 1 }, // cyan
    .{ .r = 0.635, .g = 0.518, .b = 0.369, .a = 1 }, // brown
};

fn palette_of(collection_id: []const u8) zigui.Rgba {
    return palette[std.hash.Fnv1a_32.hash(collection_id) % palette.len];
}

fn color_of(app: *App, id: []const u8) zigui.Rgba {
    const cols = app.workspace.collections;
    for (cols) |*c| {
        if (std.mem.eql(u8, c.id, id) or find_folder(c.folders, id) != null) return palette_of(c.id);
    }
    return palette[0];
}

fn method_badge(f: *Frame, req: *const model.Request) *Node {
    const t = f.theme;
    const txt = if (req.protocol == .http) req.method.label() else req.protocol.short_label();
    const color = if (req.protocol == .http) color_maps.method_color(req.method, t) else t.primary;
    return badge(f, txt, color);
}

// A phone list row's leading width: the badge, then the gap to the row's text.
pub const BADGE_LEAD: f32 = BADGE_W + LEAD_GAP;

// The method in its color on a tint of it, a fixed width so the names line up (the phone's
// lists all lead with it: recent, folders, history).
pub fn badge(f: *Frame, txt: []const u8, color: zigui.Rgba) *Node {
    const t = f.theme;
    std.debug.assert(txt.len > 0);
    return zigui.row(.{
        .width = BADGE_W,
        .height = BADGE_H,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .radius = 5,
        .bg = zigui.mix(t.card, color, 0.13),
    }, &.{zigui.text(txt, .{ .size = 10.5, .weight = .semi_bold, .color = color })});
}

// A request's URL as a phone has room for it: the path after a {{variable}} host (the host is
// the environment's business), or the URL without its scheme.
pub fn path_of(url: []const u8) []const u8 {
    var u = url;
    if (std.mem.startsWith(u8, u, "https://")) u = u["https://".len..] else if (std.mem.startsWith(u8, u, "http://")) u = u["http://".len..];
    if (std.mem.startsWith(u8, u, "{{")) {
        if (std.mem.indexOf(u8, u, "}}")) |end| {
            const rest = u[end + 2 ..];
            return if (rest.len > 0) rest else "/";
        }
    }
    return u;
}

test "a request's path drops the scheme and a variable host" {
    try std.testing.expectEqualStrings("/posts", path_of("https://{{BASE_URL}}/posts"));
    try std.testing.expectEqualStrings("/", path_of("https://{{BASE_URL}}"));
    try std.testing.expectEqualStrings("api.example.com/v1", path_of("https://api.example.com/v1"));
    try std.testing.expectEqualStrings("", path_of(""));
}

fn empty(f: *Frame, title: []const u8, hint: []const u8) *Node {
    const t = f.theme;
    return zigui.col(.{ .cross = .center, .pad = .{ .px = 32 }, .gap = .{ .px = 6 } }, &.{
        zigui.text(title, .{ .size = 17, .weight = .semi_bold, .color = t.foreground }),
        zigui.text(hint, .{ .size = 15, .color = t.muted_foreground }),
    });
}

// How much of the row's screen still covers it (0 when none): the row stays selected under it.
fn glow_for(nav: *zigui.NavStack, id: []const u8) f32 {
    const ab = nav.above() orelse return 0;
    if (!std.mem.eql(u8, ab.route, ROUTE)) return 0;
    const d = @min(nav.current_depth(), opened.len - 1);
    if (!std.mem.eql(u8, opened[d][0..opened_len[d]], id)) return 0;
    return ab.shown;
}

fn request_glow(nav: *zigui.NavStack) f32 {
    const ab = nav.above() orelse return 0;
    if (!std.mem.eql(u8, ab.route, "request") and !std.mem.eql(u8, ab.route, "response")) return 0;
    return ab.shown;
}

fn active_request_id(app: *App) []const u8 {
    if (app.active_tab >= app.tabs.len) return "";
    const r = app.tabs[app.active_tab].request orelse return "";
    return r.id;
}

// `id` keys its row for screen readers: an action held on a row keeps its target on an insert.
const Container = struct { id: []const u8, name: []const u8, folders: []const model.Folder, requests: []const model.Request };

fn container_name(cols: []const model.Collection, id: []const u8) ?[]const u8 {
    const c = find_container(cols, id) orelse return null;
    return c.name;
}

// A container page is titled by its item as it is now, not as it was when the page opened: a
// rename shows without leaving the page. `pushed` stands in while the item is gone.
pub fn page_title(cols: []const model.Collection, id: []const u8, pushed: []const u8) []const u8 {
    std.debug.assert(id.len > 0);
    std.debug.assert(pushed.len > 0);
    const name = container_name(cols, id) orelse return pushed;
    return if (name.len > 0) name else "Untitled";
}

test "a container page takes its item's name as it is now, a nameless one is Untitled" {
    const folders = [_]model.Folder{.{ .id = "f1", .name = "Users" }};
    var cols = [_]model.Collection{.{ .id = "c1", .name = "API", .folders = &folders }};
    try std.testing.expectEqualStrings("API", page_title(&cols, "c1", "Old"));
    try std.testing.expectEqualStrings("Users", page_title(&cols, "f1", "Old"));
    cols[0].name = "Renamed";
    try std.testing.expectEqualStrings("Renamed", page_title(&cols, "c1", "API"));
    cols[0].name = "";
    try std.testing.expectEqualStrings("Untitled", page_title(&cols, "c1", "API"));
    try std.testing.expectEqualStrings("Gone", page_title(&cols, "x9", "Gone"));
}

// A request page is titled by its request as it is now, as a container page is: a rename made
// here or synced in shows without leaving the page. `pushed` stands in while none is open.
pub fn request_title(name: ?[]const u8, pushed: []const u8) []const u8 {
    std.debug.assert(pushed.len > 0);
    const now = name orelse return pushed;
    std.debug.assert(now.len <= 4096);
    return if (now.len > 0) now else "Request";
}

test "a request page takes its request's name as it is now, a nameless one is Request" {
    try std.testing.expectEqualStrings("Health Check", request_title("Health Check", "Old"));
    try std.testing.expectEqualStrings("Request", request_title("", "Old"));
    try std.testing.expectEqualStrings("Old", request_title(null, "Old"));
}

// Whether a container screen's collection or folder still exists (the shell pops one that
// was deleted, from its own menu or by a sync).
pub fn exists(app: *App, id: []const u8) bool {
    return find_container(app.workspace.collections, id) != null;
}

fn find_container(cols: []const model.Collection, id: []const u8) ?Container {
    for (cols) |*c| {
        if (std.mem.eql(u8, c.id, id)) return .{ .id = c.id, .name = c.name, .folders = c.folders, .requests = c.requests };
        if (find_folder(c.folders, id)) |fl| return .{ .id = fl.id, .name = fl.name, .folders = fl.folders, .requests = fl.requests };
    }
    return null;
}

fn find_folder(folders: []const model.Folder, id: []const u8) ?*const model.Folder {
    for (folders) |*fl| {
        if (std.mem.eql(u8, fl.id, id)) return fl;
        if (find_folder(fl.folders, id)) |x| return x;
    }
    return null;
}

const Found = struct { req: *const model.Request, collection: []const u8 };

fn find_request_in(cols: []const model.Collection, id: []const u8) ?Found {
    for (cols) |*c| if (request_in(c.folders, c.requests, id)) |r| return .{ .req = r, .collection = c.name };
    return null;
}

fn request_in(folders: []const model.Folder, requests: []const model.Request, id: []const u8) ?*const model.Request {
    for (requests) |*r| if (std.mem.eql(u8, r.id, id)) return r;
    for (folders) |*fl| if (request_in(fl.folders, fl.requests, id)) |r| return r;
    return null;
}

fn count_requests(folders: []const model.Folder, requests: []const model.Request) usize {
    var n: usize = requests.len;
    for (folders) |*fl| n += count_requests(fl.folders, fl.requests);
    return n;
}
