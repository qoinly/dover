const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const btn = @import("../widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const history = @import("../../history.zig");
const Index = @import("../../store/Index.zig");
const logo = @import("../logo.zig");
const keymap = @import("../keymap.zig");
const color_maps = @import("../theme/color_maps.zig");
const fonts = @import("../theme/fonts.zig");
const crud = @import("../../modules/collections/crud.zig");
const import_dialog = @import("../../modules/collections/import_dialog.zig");
const cmd_palette = @import("../../modules/command_palette/palette.zig");
const filter = @import("../../modules/history/filter.zig");
const tabs = @import("../../modules/tabs/tabs.zig");
const workspace_menu = @import("../../modules/workspaces/dropdown.zig");

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

const LIST_W: f32 = 380;
const ROW_H: f32 = 34;
const RECENT_MAX = 5;
const AROUND_H: f32 = 420; // all but the recent rows, so a short window shows fewer of them

// The main panel with no tab open: which workspace this is, the requests sent last to go on with,
// and where to go from here, each with its shortcut.
pub fn view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const bare = app.workspace.collections.len == 0;
    const said = if (is_touch)
        "No request open."
    else if (!app.store_ok)
        std.fmt.allocPrint(f.arena, "Couldn't open {s}", .{app.workspace_name}) catch ""
    else if (bare)
        std.fmt.allocPrint(f.arena, "{s} has no requests yet", .{app.workspace_name}) catch ""
    else
        std.fmt.allocPrint(f.arena, "No request open in {s}", .{app.workspace_name}) catch "";
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, logo.lockup(t, logo.LOCKUP_HEIGHT)) catch {};
    kids.append(f.arena, zigui.row(.{ .max_width = LIST_W, .min_width = 0 }, &.{
        zigui.text(said, .{ .size = 13, .muted = true, .truncate = true }),
    })) catch {};
    kids.append(f.arena, btn.button("New Request", .{ .variant = .default, .icon = .plus, .on_click = zigui.on(App, crud.quick_http) })) catch {};
    if (comptime !is_touch) kids.append(f.arena, ways_on(f, app, bare)) catch {};
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .gap = .lg }, kids.items);
}

fn ways_on(f: *Frame, app: *App, bare: bool) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    var buf: [RECENT_MAX]*const model.Request = undefined;
    const fit: usize = @intFromFloat(std.math.clamp((f.body.size.height - AROUND_H) / ROW_H, 0, RECENT_MAX));
    const last = recent(&app.history, app.registry.active_id.slice(), app.workspace, &app.store.index, buf[0..fit]);
    if (last.len > 0) {
        kids.append(f.arena, zigui.row(.{ .height = 26, .cross = .center, .pad = .{ .px = 8 } }, &.{
            zigui.text("Recently sent", .{ .size = 11, .weight = .medium, .color = t.muted_foreground }),
        })) catch {};
        for (last) |r| kids.append(f.arena, recent_row(f, app, r)) catch {};
        kids.append(f.arena, zigui.col(.{ .height = 13, .justify = .center }, &.{
            zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        })) catch {};
    }
    if (!app.store_ok) {
        // Nothing here to search or to import into.
    } else if (bare) {
        kids.append(f.arena, way(f, app, .doc, "Import Collection", .import_collection, import_dialog.open)) catch {};
    } else {
        kids.append(f.arena, way(f, app, .search, "Search Requests", .palette, cmd_palette.open)) catch {};
    }
    if (app.registry.len > 1) {
        kids.append(f.arena, way(f, app, .folder, "Switch Workspace", .switch_workspace, workspace_menu.open_keyboard)) catch {};
    }
    return zigui.col(.{ .width = LIST_W, .gap = .{ .px = 1 } }, kids.items);
}

fn way(f: *Frame, app: *App, icon: zigui.Icon, label: []const u8, action: keymap.Action, comptime run: fn (*App) void) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .gap = .{ .px = 10 },
        .pad = .{ .px = 8 },
        .radius = 6,
        .hover_bg = t.accent,
        .on_click = zigui.on(App, run),
        .click_ctx = app,
        .semantics = &.{ .label = label },
    }, &.{
        zigui.row(.{ .width = BADGE_W, .shrink = 0 }, &.{zigui.icon(icon, .{ .size = 15, .color = t.muted_foreground })}),
        zigui.text(label, .{ .size = 13 }),
        zigui.spacer(),
        zigui.kbd(keymap.chips(app.keymap.get(action), f.arena)),
    });
}

const BADGE_W: f32 = 44;
const PATH_W: f32 = 150;

// A URL's path: the host is mostly the same from row to row.
fn path_of(url: []const u8) []const u8 {
    const u = filter.short_url(url);
    const at = std.mem.indexOfScalar(u8, u, '/') orelse return u;
    return u[at..];
}

const Open = struct { app: *App, rid: []const u8 };
fn on_open(ctx: ?*anyopaque) void {
    const o: *Open = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(o.rid.len > 0);
    o.app.collections.select(o.rid);
    tabs.open(o.app, o.rid);
}

fn recent_row(f: *Frame, app: *App, r: *const model.Request) *Node {
    const t = f.theme;
    const o = f.arena.create(Open) catch return zigui.row(.{ .height = ROW_H }, &.{});
    o.* = .{ .app = app, .rid = r.id };
    const badge = if (r.protocol == .http) r.method.label() else r.protocol.short_label();
    const color = switch (r.protocol) {
        .http => color_maps.method_color(r.method, t),
        .grpc => color_maps.grpc(t),
        .sse, .websocket, .graphql => t.primary,
    };
    return zigui.row(.{
        .height = ROW_H,
        .cross = .center,
        .gap = .{ .px = 10 },
        .pad = .{ .px = 8 },
        .radius = 6,
        .hover_bg = t.accent,
        .on_click = on_open,
        .click_ctx = o,
        .semantics = &.{ .label = std.fmt.allocPrint(f.arena, "{s} {s}", .{ badge, r.name }) catch r.name },
    }, &.{
        zigui.row(.{ .width = BADGE_W, .shrink = 0 }, &.{
            zigui.text(badge, .{ .size = 11, .weight = .bold, .color = color }),
        }),
        zigui.row(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(r.name, .{ .size = 13, .truncate = true })}),
        zigui.row(.{ .width = PATH_W, .shrink = 0, .justify = .flex_end }, &.{
            zigui.text(path_of(r.url), .{ .size = 11, .muted = true, .font_family = fonts.mono, .truncate = true }),
        }),
    });
}

// The requests sent last in `ws`, each once, newest first; one deleted since is skipped.
fn recent(log: *const history.Log, ws_id: []const u8, ws: *const model.Workspace, index: *const Index, out: []*const model.Request) []*const model.Request {
    if (out.len == 0) return out;
    var buf: [history.CAP]*const history.Entry = undefined;
    var n: usize = 0;
    next: for (log.of_workspace(ws_id, &buf)) |e| {
        for (out[0..n]) |r| if (std.mem.eql(u8, r.id, e.rid())) continue :next;
        if (index.lookup(e.rid()) == null) continue; // cheaper than walking a large tree for it
        out[n] = filter.find_request(ws, e.rid()) orelse continue;
        n += 1;
        if (n == out.len) break;
    }
    return out[0..n];
}

test "a recent row shows the path, or the host when there is none" {
    try std.testing.expectEqualStrings("/v1/users", path_of("https://api.test/v1/users"));
    try std.testing.expectEqualStrings("/users", path_of("{{base}}/users"));
    try std.testing.expectEqualStrings("api.test", path_of("https://api.test"));
    try std.testing.expectEqualStrings("", path_of(""));
}

test "recent requests come once each, newest first, without the deleted ones" {
    const gpa = std.testing.allocator;
    const log = try gpa.create(history.Log);
    defer gpa.destroy(log);
    log.* = .{};
    const reqs = [_]model.Request{ .{ .id = "a", .name = "A", .method = .GET, .url = "" }, .{ .id = "b", .name = "B", .method = .GET, .url = "" } };
    const cols = [_]model.Collection{.{ .id = "c", .name = "C", .requests = &reqs }};
    const ws: model.Workspace = .{ .id = "w", .name = "W", .collections = &cols };
    for ([_][]const u8{ "a", "b", "gone", "a", "a" }) |rid| log.record("w", .GET, "https://x", rid, 200, 1, 1, 0);
    log.record("other", .GET, "https://x", "b", 200, 1, 1, 0);
    var index: Index = .{};
    defer index.map.deinit(gpa);
    for ([_][]const u8{ "a", "b" }) |id| try index.put(gpa, id, .{ .path = "", .parent_id = "c", .kind = .request });
    var out: [5]*const model.Request = undefined;
    const got = recent(log, "w", &ws, &index, &out);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("a", got[0].id);
    try std.testing.expectEqualStrings("b", got[1].id);
    try std.testing.expectEqual(@as(usize, 1), recent(log, "w", &ws, &index, out[0..1]).len);
    try std.testing.expectEqual(@as(usize, 0), recent(log, "w", &ws, &index, out[0..0]).len);
}
