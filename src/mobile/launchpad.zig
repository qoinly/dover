// The work sheet with no request open: a place to start rather than an empty page. One
// primary action (a new HTTP request), the other protocols as tiles, this session's recent
// sends to pick up again, and a pointer back to the list beside it.
const std = @import("std");
const zigui = @import("zigui");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const model = @import("../model/root.zig");
const color_maps = @import("../core/theme/color_maps.zig");
const fonts = @import("../core/theme/fonts.zig");
const logo = @import("../core/logo.zig");
const crud = @import("../modules/collections/crud.zig");
const tabs = @import("../modules/tabs/tabs.zig");

const MAX_W: f32 = 380;
const RECENT = 3;
// How far back the recent list looks for distinct requests.
const RECENT_SCAN = 64;

const Start = struct { app: *App, protocol: model.Protocol };

fn start(ctx: ?*anyopaque) void {
    const s: *Start = @ptrCast(@alignCast(ctx.?));
    crud.quick_request(s.app, s.protocol); // saved at once: no Save button here for a draft
}

const Reopen = struct { app: *App, rid: [64]u8 = undefined, len: usize = 0 };

fn reopen(ctx: ?*anyopaque) void {
    const r: *Reopen = @ptrCast(@alignCast(ctx.?));
    if (r.len == 0) return;
    tabs.open(r.app, r.rid[0..r.len]);
}

const Kind = struct { protocol: model.Protocol, icon: zigui.Icon, name: []const u8, hint: []const u8 };
const others = [_]Kind{
    .{ .protocol = .graphql, .icon = .network, .name = "GraphQL", .hint = "Queries and docs" },
    .{ .protocol = .websocket, .icon = .bolt, .name = "WebSocket", .hint = "Live two-way" },
    .{ .protocol = .grpc, .icon = .code, .name = "gRPC", .hint = "Proto services" },
    .{ .protocol = .sse, .icon = .wifi, .name = "SSE", .hint = "Event streams" },
};

// `wide`: a landscape sheet has room for a 2x2 grid of tiles; a portrait one lists the same
// choices as rows, which reads cleaner than four squeezed cards.
pub fn view(f: *Frame, app: *App, wide: bool) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .grow = 1 }, &.{})) catch {};
    kids.append(f.arena, zigui.col(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        logo.mark(t, logo.MARK_SIZE),
        zigui.col(.{ .height = 6, .shrink = 0 }, &.{}),
        zigui.text("Nothing open yet", .{ .size = 18, .weight = .semi_bold, .color = t.foreground }),
        zigui.text("Start a request, or pick one from the list.", .{ .size = 13, .color = t.muted_foreground }),
    })) catch {};
    kids.append(f.arena, zigui.col(.{ .height = 24, .shrink = 0 }, &.{})) catch {};
    kids.append(f.arena, primary(f, app)) catch {};
    kids.append(f.arena, zigui.col(.{ .height = 10, .shrink = 0 }, &.{})) catch {};
    if (wide) {
        kids.append(f.arena, zigui.row(.{ .gap = .{ .px = 10 } }, &.{ tile(f, app, others[0]), tile(f, app, others[1]) })) catch {};
        kids.append(f.arena, zigui.col(.{ .height = 10, .shrink = 0 }, &.{})) catch {};
        kids.append(f.arena, zigui.row(.{ .gap = .{ .px = 10 } }, &.{ tile(f, app, others[2]), tile(f, app, others[3]) })) catch {};
    } else kids.append(f.arena, list(f, app)) catch {};
    if (recent(f, app)) |r| {
        kids.append(f.arena, zigui.col(.{ .height = 28, .shrink = 0 }, &.{})) catch {};
        kids.append(f.arena, r) catch {};
    }
    kids.append(f.arena, zigui.col(.{ .height = 24, .shrink = 0 }, &.{})) catch {};
    kids.append(f.arena, zigui.row(.{ .justify = .center, .cross = .center, .gap = .{ .px = 4 } }, &.{
        zigui.icon(.chevron_left, .{ .size = 14, .color = t.muted_foreground }),
        zigui.text("Your requests are in the list", .{ .size = 12, .color = t.muted_foreground }),
    })) catch {};
    // The mark's box carries room above its ink; this evens the visible block about the middle.
    kids.append(f.arena, zigui.col(.{ .height = 6, .shrink = 0 }, &.{})) catch {};
    kids.append(f.arena, zigui.col(.{ .grow = 1 }, &.{})) catch {};

    // Centered both ways in the sheet: equal flex above and below, and a column that caps
    // at MAX_W but may shrink on a narrow sheet.
    return zigui.row(.{ .grow = 1, .justify = .center }, &.{
        zigui.col(.{ .width = MAX_W, .min_width = 0, .pad = .{ .px = 16 } }, kids.toOwnedSlice(f.arena) catch &.{}),
    });
}

fn primary(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const s = f.arena.create(Start) catch return zigui.col(.{}, &.{});
    s.* = .{ .app = app, .protocol = .http };
    return zigui.row(.{
        .height = 56,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 14 },
        .pad = .{ .px = 18 },
        .radius = 16,
        .bg = t.primary,
        .hover_bg = zigui.mix(t.primary, zigui.Rgba.from_hex(0x000000), 0.18),
        .on_click = start,
        .click_ctx = s,
    }, &.{
        zigui.icon(.plus, .{ .size = 22, .color = t.primary_foreground }),
        zigui.col(.{ .grow = 1, .gap = .{ .px = 1 } }, &.{
            zigui.text("New HTTP Request", .{ .size = 15, .weight = .semi_bold, .color = t.primary_foreground }),
            zigui.text("REST, JSON, forms, files", .{ .size = 11, .color = zigui.mix(t.primary_foreground, t.primary, 0.35) }),
        }),
    });
}

fn tile(f: *Frame, app: *App, k: Kind) *Node {
    const t = f.theme;
    const s = f.arena.create(Start) catch return zigui.col(.{}, &.{});
    s.* = .{ .app = app, .protocol = k.protocol };
    return zigui.col(.{
        .grow = 1,
        .basis = 0,
        .min_width = 0,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 14 },
        .radius = 16,
        .bg = color_maps.raised(t),
        .border = t.border,
        .border_width = 1,
        .hover_bg = zigui.mix(color_maps.raised(t), t.foreground, 0.05),
        .on_click = start,
        .click_ctx = s,
    }, &.{
        zigui.icon(k.icon, .{ .size = 22, .color = t.primary }),
        zigui.col(.{ .cross = .center, .gap = .{ .px = 2 }, .min_width = 0 }, &.{
            zigui.text(k.name, .{ .size = 14, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
            zigui.text(k.hint, .{ .size = 11, .color = t.muted_foreground, .truncate = true }),
        }),
    });
}

// The same choices as one grouped list: icon, name over hint, a chevron; hairlines between.
fn list(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    for (others, 0..) |k, i| {
        if (i > 0) rows.append(f.arena, zigui.row(.{ .height = 1, .shrink = 0 }, &.{
            zigui.col(.{ .width = 54, .shrink = 0 }, &.{}),
            zigui.col(.{ .grow = 1, .height = 1, .bg = t.border }, &.{}),
        })) catch {};
        const s = f.arena.create(Start) catch continue;
        s.* = .{ .app = app, .protocol = k.protocol };
        rows.append(f.arena, zigui.row(.{
            .height = 58,
            .cross = .center,
            .gap = .{ .px = 14 },
            .pad = .{ .px = 18 }, // the primary button's inset, so icons and names share columns
            .hover_bg = zigui.mix(color_maps.raised(t), t.foreground, 0.05),
            .on_click = start,
            .click_ctx = s,
        }, &.{
            zigui.icon(k.icon, .{ .size = 22, .color = t.primary }),
            zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{
                zigui.text(k.name, .{ .size = 14, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
                zigui.text(k.hint, .{ .size = 12, .color = t.muted_foreground, .truncate = true }),
            }),
            zigui.icon(.chevron_right, .{ .size = 16, .color = t.muted_foreground }),
        })) catch {};
    }
    return zigui.col(.{
        .radius = 16,
        .clip = true,
        .bg = color_maps.raised(t),
        .border = t.border,
        .border_width = 1,
    }, rows.toOwnedSlice(f.arena) catch &.{});
}

// The last requests sent in this workspace, newest first, each once; null before the first send.
fn recent(f: *Frame, app: *App) ?*Node {
    const t = f.theme;
    var buf: [RECENT_SCAN]*const @import("../history.zig").Entry = undefined;
    const sent = app.history.of_workspace(app.workspace_id(), &buf);
    var picked: [RECENT]*const @import("../history.zig").Entry = undefined;
    const entries = unique_recent(sent, &picked);
    if (entries.len == 0) return null;
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, zigui.text("Recent", .{ .size = 11, .weight = .semi_bold, .color = t.muted_foreground })) catch {};
    for (entries) |e| {
        const r = f.arena.create(Reopen) catch continue;
        r.* = .{ .app = app };
        r.len = @min(e.rid().len, r.rid.len);
        @memcpy(r.rid[0..r.len], e.rid()[0..r.len]);
        const code = std.fmt.allocPrint(f.arena, "{d}", .{e.status}) catch "";
        rows.append(f.arena, zigui.row(.{
            .height = 44,
            .cross = .center,
            .gap = .{ .px = 12 },
            .pad = .{ .px = 6 },
            .radius = 10,
            .hover_bg = zigui.mix(t.background, t.foreground, 0.05),
            .on_click = reopen,
            .click_ctx = r,
        }, &.{
            zigui.col(.{ .width = 52, .shrink = 0 }, &.{
                zigui.text(e.method.label(), .{ .size = 12, .weight = .semi_bold, .font_family = fonts.mono, .color = color_maps.method_color(e.method, t) }),
            }),
            zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
                zigui.text(path_of(e.url()), .{ .size = 13, .font_family = fonts.mono, .color = t.foreground, .truncate = true }),
            }),
            // Red when its checks failed, as the History row and the response say.
            zigui.text(code, .{
                .size = 12,
                .weight = .semi_bold,
                .font_family = fonts.mono,
                .color = if (e.checks_failed > 0) t.destructive else color_maps.status_color(e.status, t),
            }),
        })) catch {};
    }
    return zigui.col(.{ .gap = .{ .px = 4 } }, rows.toOwnedSlice(f.arena) catch &.{});
}

// Newest first, one row per request: a saved request by its id, an unsaved send by method and URL.
fn unique_recent(
    sent: []const *const @import("../history.zig").Entry,
    out: []*const @import("../history.zig").Entry,
) []*const @import("../history.zig").Entry {
    std.debug.assert(out.len <= RECENT);
    var n: usize = 0;
    for (sent) |e| {
        if (n == out.len) break;
        const dup = for (out[0..n]) |o| {
            if (same_request(o, e)) break true;
        } else false;
        if (dup) continue;
        out[n] = e;
        n += 1;
    }
    std.debug.assert(n <= out.len);
    return out[0..n];
}

fn same_request(a: *const @import("../history.zig").Entry, b: *const @import("../history.zig").Entry) bool {
    if (a.rid().len > 0 or b.rid().len > 0) return std.mem.eql(u8, a.rid(), b.rid());
    return a.method == b.method and std.mem.eql(u8, a.url(), b.url());
}

fn path_of(u: []const u8) []const u8 {
    const after = if (std.mem.indexOf(u8, u, "://")) |s| u[s + 3 ..] else u;
    if (std.mem.indexOfScalar(u8, after, '/')) |slash| return after[slash..];
    return u;
}
