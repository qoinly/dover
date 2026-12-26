const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../app.zig").App;
const search = @import("../modules/command_palette/search.zig");
const State = @import("../modules/command_palette/State.zig");
const pins_store = @import("../store/pins_store.zig");
const fonts = @import("../core/theme/fonts.zig");
const collections_browser = @import("collections_browser.zig");
const haptic = @import("haptic.zig");

// The phone's search: the desktop command palette's search (search.zig: every request's name,
// url and fields, ranked, pins first, this workspace or all) under a touch view. Empty, it
// offers the pinned requests and the actions; typing, the hits and the actions that match.
// The shell owns the field and where the screen sits; this draws the list under it.

// A palette command in phone form: the shell lists the ones that make sense on a phone.
pub const Action = struct {
    icon: zigui.Icon,
    label: []const u8,
    run: *const fn (*App) void,
};

const MAX_RESULTS = 50;
const ROW_PAD: f32 = 14; // a row's side inset, as the collection rows'
const LEAD: usize = 14; // bytes kept before a match a line has to scroll to

// Ends the search once a hit or an action has been picked; set by the shell each frame.
var on_done: *const fn (*App) void = undefined;

// Build the index as the screen opens (the scope the user last chose).
pub fn begin(app: *App) void {
    std.debug.assert(!app.palette.open); // the palette would share (and free) this index
    search.rebuild_index(app); // out of memory: no arena, no entries, an empty screen
    std.debug.assert(app.palette.arena != null or app.palette.entries.len == 0);
}

// Free the index as the screen closes; a later begin builds it again.
pub fn end(app: *App) void {
    app.palette.free_index(app.sys.gpa);
    std.debug.assert(app.palette.entries.len == 0);
}

pub fn view(f: *Frame, app: *App, raw: []const u8, actions: []const Action, done: *const fn (*App) void) *Node {
    std.debug.assert(actions.len > 0);
    std.debug.assert(raw.len <= 4096);
    on_done = done;
    var qbuf: [128]u8 = undefined;
    const q = search.lower(raw, &qbuf);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, scope_row(f, app)) catch {};
    if (q.len == 0) {
        var pinned: std.ArrayList(*Node) = .empty;
        for (app.palette.entries) |*e| if (search.is_pinned(app, e)) {
            pinned.append(f.arena, hit_row(f, app, e, null, 0)) catch {};
        };
        section(f, &kids, "Pinned", pinned.items);
        section(f, &kids, "Actions", action_rows(f, app, actions, ""));
        return zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{});
    }
    var hits: std.ArrayList(*Node) = .empty;
    for (search.rank(f.arena, app, q, MAX_RESULTS)) |h| {
        hits.append(f.arena, hit_row(f, app, h.e, h.m, q.len)) catch {};
    }
    const acts = action_rows(f, app, actions, q);
    if (hits.items.len == 0 and acts.len == 0) {
        kids.append(f.arena, no_results(f, raw)) catch {};
    }
    section(f, &kids, "Requests", hits.items);
    section(f, &kids, "Actions", acts);
    return zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{});
}

fn section(f: *Frame, kids: *std.ArrayList(*Node), title: []const u8, rows: []const *Node) void {
    std.debug.assert(title.len > 0);
    if (rows.len == 0) return;
    const t = f.theme;
    kids.append(f.arena, zigui.row(.{ .height = 36, .cross = .center, .shrink = 0 }, &.{
        zigui.col(.{ .width = ROW_PAD + 6, .shrink = 0 }, &.{}),
        zigui.text(title, .{ .size = 13, .weight = .semi_bold, .color = t.muted_foreground }),
    })) catch {};
    kids.append(f.arena, zigui.col(.{ .pad = .{ .px = ROW_PAD - 8 } }, rows)) catch {};
}

// This workspace or all of them, as the palette's footer chip; two chips so both read at once.
fn scope_row(f: *Frame, app: *App) *Node {
    std.debug.assert(ROW_PAD > 0);
    const all = app.palette.scope == .all_workspaces;
    const gap: f32 = 8; // between the chips, and above and below them
    std.debug.assert(ROW_PAD > gap);
    // A narrow pane (two panes in landscape) wraps the second chip under the first rather than
    // squeezing both until their labels break.
    return zigui.row(.{ .shrink = 0 }, &.{
        zigui.col(.{ .width = ROW_PAD - gap, .shrink = 0 }, &.{}),
        zigui.grid(.{ .grow = 1, .min_width = 0, .pad = .{ .px = gap }, .gap = .{ .px = gap } }, &.{
            chip(f, app, "This workspace", .folder, !all),
            chip(f, app, "All workspaces", .database, all),
        }),
    });
}

fn chip(f: *Frame, app: *App, label: []const u8, icon: zigui.Icon, on: bool) *Node {
    std.debug.assert(label.len > 0);
    const t = f.theme;
    const fg = if (on) t.primary_foreground else t.foreground;
    return zigui.row(.{
        .height = 32,
        .shrink = 0, // its label stays on one line; the row wraps instead
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 12 },
        .radius = 16,
        .bg = if (on) t.primary else zigui.mix(t.background, t.foreground, 0.07),
        .on_click = if (on) null else zigui.on(App, flip_scope),
        .click_ctx = app,
    }, &.{
        zigui.icon(icon, .{ .size = 14, .color = fg }),
        zigui.text(label, .{ .size = 13, .weight = .medium, .color = fg }),
    });
}

fn flip_scope(app: *App) void {
    const was = app.palette.scope;
    haptic.select();
    app.palette.scope = if (was == .all_workspaces) .this_workspace else .all_workspaces;
    search.rebuild_index(app);
    std.debug.assert(app.palette.scope != was);
}

const Hit = struct { app: *App, entry: *const State.Entry };
const Pin = struct { app: *App, ws: []const u8, rid: []const u8 };

fn hit_row(f: *Frame, app: *App, e: *const State.Entry, m: ?search.Match, qlen: usize) *Node {
    std.debug.assert(e.rid.len > 0);
    std.debug.assert(m == null or qlen > 0);
    const t = f.theme;
    const hit = f.arena.create(Hit) catch unreachable;
    hit.* = .{ .app = app, .entry = e };
    const name = if (e.name.len > 0) e.name else "Request";
    const name_pos: ?usize = if (m) |x| (if (x.where == .name) x.pos else null) else null;
    const url_pos: ?usize = if (m) |x| (if (x.where == .url) x.pos else null) else null;
    var lines: std.ArrayList(*Node) = .empty;
    lines.append(f.arena, marked(f, name, name_pos, qlen, 15, t.foreground, false)) catch {};
    if (e.url.len > 0) lines.append(f.arena, marked(f, e.url, url_pos, qlen, 12, t.muted_foreground, true)) catch {};
    if (m) |x| switch (x.where) {
        .content => lines.append(f.arena, context_line(f, x, qlen)) catch {},
        .folder => lines.append(f.arena, marked(f, e.folder, x.pos, qlen, 12, t.muted_foreground, false)) catch {},
        .collection => lines.append(f.arena, marked(f, e.collection, x.pos, qlen, 12, t.muted_foreground, false)) catch {},
        .name, .url => {},
    };
    if (app.palette.scope == .all_workspaces and e.ws_name.len > 0) {
        lines.append(f.arena, zigui.text(e.ws_name, .{ .size = 11, .color = t.muted_foreground, .truncate = true })) catch {};
    }
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 12 },
        .pad = .{ .px = 8 },
        .radius = 10,
        .hover_bg = zigui.mix(t.background, t.foreground, 0.08),
        .on_click = on_hit,
        .click_ctx = hit,
    }, &.{
        collections_browser.badge(f, e.protocol, e.method),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 3 } }, lines.toOwnedSlice(f.arena) catch &.{}),
        pin_button(f, app, e),
    });
}

fn on_hit(ctx: ?*anyopaque) void {
    const h: *Hit = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(h.entry.rid.len > 0);
    // The hit lives in the index, which the close frees: open first, then end the search.
    switch (search.open_entry(h.app, h.entry)) {
        .switched => on_done(h.app),
        // The switch waits on a save and lands by itself; the request is then a tap away.
        .deferred => {
            h.app.toast("Switching workspace. Open the request once it's there.", .default);
            on_done(h.app);
        },
        .refused => {}, // switch_to said why (a run holds this workspace) or the entry is gone
    }
}

// A 44pt target round the pin glyph, filled while pinned (pins lead the empty screen).
fn pin_button(f: *Frame, app: *App, e: *const State.Entry) *Node {
    const t = f.theme;
    const pc = f.arena.create(Pin) catch unreachable;
    pc.* = .{ .app = app, .ws = e.ws, .rid = e.rid };
    const pinned = search.is_pinned(app, e);
    return zigui.col(.{
        .width = 44,
        .height = 44,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .radius = 22,
        .hover_bg = zigui.mix(t.background, t.foreground, 0.1),
        .on_click = on_pin,
        .click_ctx = pc,
        .semantics = &pin_semantics(pinned),
    }, &.{zigui.icon(.pin, .{ .size = 17, .color = if (pinned) t.primary else t.muted_foreground })});
}

// A switch, so VoiceOver and TalkBack both say on or off.
fn pin_semantics(pinned: bool) zigui.semantics.Semantics {
    const sem: zigui.semantics.Semantics = .{
        .role = .switch_,
        .label = "Pin",
        .flags = .{ .checked = if (pinned) .on else .off },
    };
    std.debug.assert(sem.role == .switch_);
    std.debug.assert((sem.flags.checked == .on) == pinned);
    return sem;
}

test "a search result's pin is a switch that reads on while pinned" {
    const on = pin_semantics(true);
    try std.testing.expectEqual(zigui.semantics.Role.switch_, on.role);
    try std.testing.expectEqualStrings("Pin", on.label);
    try std.testing.expectEqual(.on, on.flags.checked);
    try std.testing.expectEqual(.off, pin_semantics(false).flags.checked);
}

fn on_pin(ctx: ?*anyopaque) void {
    const p: *Pin = @ptrCast(@alignCast(ctx.?));
    haptic.select();
    _ = p.app.pins.toggle(p.ws, p.rid);
    pins_store.save(p.app.sys, &p.app.pins);
}

// One line with the matched span in the primary color. A match far along the line starts the
// line just before it, so a narrow phone still shows the part that matched.
fn marked(f: *Frame, text: []const u8, pos: ?usize, qlen: usize, size: f32, color: zigui.Rgba, mono: bool) *Node {
    const fam: []const u8 = if (mono) fonts.mono else "";
    const p = pos orelse return zigui.text(text, .{ .size = size, .color = color, .font_family = fam, .truncate = true });
    std.debug.assert(p <= text.len);
    const t = f.theme;
    const from = if (p > LEAD) search.char_ceil(text, p - LEAD) else 0;
    const stop = @min(p + qlen, text.len);
    std.debug.assert(from <= p and p <= stop);
    const lead = if (from > 0)
        std.fmt.allocPrint(f.arena, "\u{2026}{s}", .{text[from..p]}) catch text[from..p]
    else
        text[0..p];
    return zigui.row(.{ .cross = .center, .min_width = 0 }, &.{
        // The lead and the match keep their width (LEAD bytes at most before the match); only
        // the tail gives way, or a narrow pane breaks the lead over two lines.
        zigui.col(.{ .shrink = 0 }, &.{
            zigui.text(lead, .{ .size = size, .color = color, .font_family = fam }),
        }),
        zigui.col(.{ .shrink = 0 }, &.{zigui.text(text[p..stop], .{
            .size = size,
            .color = t.primary,
            .weight = .bold,
            .font_family = fam,
        })}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(text[stop..], .{ .size = size, .color = color, .font_family = fam, .truncate = true }),
        }),
    });
}

// Under a content hit: the field's name (body, header, param) and the line around the match,
// so the user sees why the request came up.
fn context_line(f: *Frame, m: search.Match, qlen: usize) *Node {
    const t = f.theme;
    std.debug.assert(m.where == .content);
    std.debug.assert(m.pos <= m.text.len);
    const stop = search.char_floor(m.text, @min(m.pos + qlen + 64, m.text.len));
    const from = if (m.pos > LEAD) search.char_ceil(m.text, m.pos - LEAD) else 0;
    std.debug.assert(from <= m.pos and m.pos + qlen <= stop);
    // A window that starts inside the field opens on an ellipsis, as marked()'s own cut does.
    const dots: []const u8 = if (from > 0) "\u{2026}" else "";
    const buf = f.arena.alloc(u8, dots.len + stop - from) catch return zigui.spacer();
    @memcpy(buf[0..dots.len], dots);
    // Line breaks and indents read as one space each run (a pretty JSON body is mostly
    // indent); the matched span itself stays byte for byte, so its length still holds.
    var n: usize = dots.len;
    var at: usize = dots.len;
    var gap = false;
    for (m.text[from..stop], from..) |ch, k| {
        const in_match = k >= m.pos and k < m.pos + qlen;
        if (k == m.pos) at = n;
        const blank = ch == ' ' or ch == '\n' or ch == '\r' or ch == '\t';
        if (blank and gap and !in_match) continue;
        buf[n] = if (blank and !in_match) ' ' else ch;
        n += 1;
        gap = blank and !in_match;
    }
    std.debug.assert(at + qlen <= n);
    const clean = buf[0..n];
    // The match sits at most LEAD (plus the ellipsis) in, so marked() keeps the line whole or
    // cuts it once more behind a single ellipsis of its own.
    const line = marked(f, clean, at, qlen, 12, t.muted_foreground, false);
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 6 }, .min_width = 0 }, &.{
        zigui.row(.{ .radius = 4, .pad = .{ .px = 5 }, .bg = zigui.mix(t.background, t.foreground, 0.08), .shrink = 0 }, &.{
            zigui.text(m.label, .{ .size = 11, .weight = .medium, .color = t.muted_foreground }),
        }),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{line}),
    });
}

const Act = struct { app: *App, run: *const fn (*App) void };

// The actions whose label holds `q` (all of them for an empty query), one row each.
fn action_rows(f: *Frame, app: *App, actions: []const Action, q: []const u8) []const *Node {
    std.debug.assert(actions.len > 0);
    std.debug.assert(q.len <= 128);
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    for (actions) |it| {
        if (q.len > 0 and !search.matches(it.label, q)) continue;
        const c = f.arena.create(Act) catch unreachable;
        c.* = .{ .app = app, .run = it.run };
        rows.append(f.arena, zigui.row(.{
            .height = 48,
            .cross = .center,
            .gap = .{ .px = 14 },
            .pad = .{ .px = 12 },
            .radius = 10,
            .hover_bg = zigui.mix(t.background, t.foreground, 0.08),
            .on_click = on_action,
            .click_ctx = c,
        }, &.{
            zigui.icon(it.icon, .{ .size = 20, .color = t.primary }),
            zigui.text(it.label, .{ .size = 15, .color = t.foreground }),
        })) catch {};
    }
    return rows.toOwnedSlice(f.arena) catch &.{};
}

fn on_action(ctx: ?*anyopaque) void {
    const c: *Act = @ptrCast(@alignCast(ctx.?));
    on_done(c.app); // the action may open a sheet or switch tabs: the search goes first
    c.run(c.app);
}

fn no_results(f: *Frame, raw: []const u8) *Node {
    const t = f.theme;
    const sub = std.fmt.allocPrint(f.arena, "Nothing matches \u{201c}{s}\u{201d}", .{raw}) catch "No matches.";
    return zigui.col(.{ .cross = .center, .pad = .{ .px = 28 }, .gap = .{ .px = 8 } }, &.{
        zigui.col(.{ .height = 36 }, &.{}),
        zigui.icon(.search, .{ .size = 34, .color = t.muted_foreground }),
        zigui.text("No matches", .{ .size = 15, .weight = .semi_bold, .color = t.foreground }),
        zigui.text(sub, .{ .size = 13, .color = t.muted_foreground }),
    });
}
