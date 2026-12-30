const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const fonts = @import("../../core/theme/fonts.zig");
const refs = @import("refs.zig");
const job = @import("branch_job.zig");
const field_focus = @import("../../core/widget/field_focus.zig");
const flow = @import("branch_flow.zig");

// The branch picker: a card under the chip's branch half. Local branches first, then remote
// ones nobody has checked out here, filtered as you type; Up and Down move, Enter switches,
// Esc closes. The pinned row at the foot starts a new branch from the current one.

const CARD_W: f32 = 340;
const ROW_H: f32 = 34;
const HEAD_H: f32 = 26;
const SEARCH_H: f32 = 40;
const ACTION_H: f32 = 38;
const PAD: f32 = 6;
const LEAD_W: f32 = 22;
const TRIGGER_GAP: f32 = 6;
const EDGE: f32 = 8;
const LIST_ROWS: f32 = 9.5; // a half row peeks out, so the list reads as scrollable
pub const QUERY_MAX = 64;

pub const State = struct {
    rect: [4]f32 = .{ 0, 0, 0, 0 }, // the chip's branch half, where the card hangs from
    list: refs.List = .{},
    loaded: bool = false,
    failed: bool = false, // git couldn't list the branches
    // The uncommitted changes as of the last listing, for the Bring Changes question.
    changes: @import("changes.zig").List = .{ .store = &changes_store },
    list_key: u64 = 0, // which workspace the list belongs to
    query_buf: [QUERY_MAX]u8 = undefined,
    query_len: u32 = 0,
    selected: u16 = 0, // into the shown rows; one past the last is the New branch row
    scroll: zigui.ScrollState = .{},

    pub fn query(self: *const State) []const u8 {
        return self.query_buf[0..self.query_len];
    }
};

pub fn open(app: *App) void {
    const s = &app.branches;
    const key = workspace_key(app);
    if (key != s.list_key) {
        // Another workspace's list must never show here, not even for a frame.
        s.list.len = 0;
        s.list.truncated = false;
        s.loaded = false;
        s.failed = false;
        s.list_key = key;
    }
    s.query_len = 0;
    s.selected = 0;
    s.scroll = .{};
    app.menu = .branches;
    flow.refresh_list(app);
}

fn close(app: *App) void {
    app.close_menu();
}

// Without choosing anything (Escape, a press outside).
fn dismiss(app: *App) void {
    close(app);
    field_focus.give_back(app);
}

fn workspace_key(app: *App) u64 {
    const e = app.registry.active_entry() orelse return 0;
    return std.hash.Wyhash.hash(0, e.path.slice());
}

// The rows in the order they show: the current branch, other local ones, then remote ones.
fn shown(f: *Frame, s: *const State) []u16 {
    const buf = f.arena.alloc(u16, refs.BRANCH_MAX) catch return &.{};
    return order(s, buf);
}

pub fn view(f: *Frame, app: *App) ?*Node {
    const s = &app.branches;
    const rows = shown(f, s);
    handle_keys(app, rows);
    if (app.menu != .branches) return null;
    if (s.selected > rows.len) s.selected = @intCast(rows.len);
    const t = f.theme;

    var list_kids: std.ArrayList(*Node) = .empty;
    var section: ?bool = null; // is_remote of the section being built
    var heads: f32 = 0;
    for (rows, 0..) |bi, ri| {
        const b = &s.list.items[bi];
        if (section == null or section.? != b.is_remote()) {
            list_kids.append(f.arena, heading(f, b.is_remote())) catch {};
            section = b.is_remote();
            heads += 1;
        }
        list_kids.append(f.arena, branch_row(f, app, b, ri)) catch {};
    }
    if (rows.len == 0) list_kids.append(f.arena, empty_row(f, s)) catch {};
    if (s.list.truncated and s.query_len == 0) {
        list_kids.append(f.arena, cut_hint(f, s)) catch {};
        heads += 1;
    }
    // Rows and headings, each with the 1pt gap the list puts after it, inside the list's padding.
    const content_h = @as(f32, @floatFromInt(@max(rows.len, 1))) * (ROW_H + 1) + heads * (HEAD_H + 1) + PAD * 2;

    const trigger = s.rect;
    const top = trigger[1] + trigger[3] + TRIGGER_GAP;
    const bottom = f.body.origin.y + f.body.size.height - EDGE;
    const fixed = SEARCH_H + ACTION_H + 2 + PAD * 2;
    const room = @max(bottom - top - fixed, ROW_H * 2);
    const list_h = @min(content_h, @min(LIST_ROWS * ROW_H, room));
    std.debug.assert(list_h > 0);

    const card = zigui.col(.{
        .width = CARD_W,
        .bg = t.popover,
        .radius = t.radius,
        .border = t.border,
        .backdrop_mask = true,
        .on_click = absorb,
        .name = "branch_picker",
    }, &.{
        search_row(f, s),
        divider(t),
        zigui.col(.{ .height = list_h, .shrink = 0 }, &.{
            zigui.scroll(&s.scroll, .{ .grow = 1, .bar = .auto }, zigui.col(.{ .pad = .{ .px = PAD }, .gap = .{ .px = 1 } }, list_kids.toOwnedSlice(f.arena) catch &.{})),
        }),
        divider(t),
        new_branch_row(f, app, s.selected == rows.len),
    });

    const right = f.body.origin.x + f.body.size.width - EDGE;
    const x = @max(EDGE, @min(trigger[0], right - CARD_W));
    return zigui.col(.{ .grow = 1, .on_click = zigui.on(App, dismiss), .click_ctx = app }, &.{
        zigui.col(.{ .height = top, .shrink = 0 }, &.{}),
        zigui.row(.{}, &.{ zigui.col(.{ .width = x, .shrink = 0 }, &.{}), card }),
    });
}

fn search_row(f: *Frame, s: *const State) *Node {
    const t = f.theme;
    const q = s.query();
    const caret = zigui.col(.{ .width = 2, .height = 16, .bg = t.foreground }, &.{});
    const content = if (q.len == 0)
        zigui.row(.{ .cross = .center, .gap = .{ .px = 1 } }, &.{ caret, zigui.text("Find a branch", .{ .size = 13, .muted = true }) })
    else
        zigui.row(.{ .cross = .center, .gap = .{ .px = 1 } }, &.{ zigui.text(q, .{ .size = 13 }), caret });
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.icon(.search, .{ .size = 14, .color = t.muted_foreground })) catch {};
    kids.append(f.arena, zigui.row(.{ .grow = 1, .min_width = 0 }, &.{content})) catch {};
    if (job.busy()) kids.append(f.arena, zigui.spinner(6, t.muted_foreground)) catch {};
    return zigui.row(.{ .height = SEARCH_H, .shrink = 0, .cross = .center, .gap = .{ .px = 8 }, .pad = .{ .px = 12 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn heading(f: *Frame, remote: bool) *Node {
    const t = f.theme;
    return zigui.row(.{ .height = HEAD_H, .shrink = 0, .cross = .center, .gap = .{ .px = 6 }, .pad = .{ .px = 8 } }, &.{
        zigui.icon(if (remote) .cloud else .laptop, .{ .size = 12, .color = t.muted_foreground }),
        zigui.text(if (remote) "Remote" else "Local", .{ .size = 11, .weight = .medium, .color = t.muted_foreground }),
    });
}

const Pick = struct { app: *App, row: u16 };

fn on_pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx orelse return));
    p.app.branches.selected = p.row;
    activate(p.app);
}

fn branch_row(f: *Frame, app: *App, b: *const refs.Branch, row: usize) *Node {
    const t = f.theme;
    const s = &app.branches;
    const sel = s.selected == row;
    const fg = t.popover_foreground;
    var age_buf: [16]u8 = undefined;
    const when = refs.age(now_s(app), b.committed_s, &age_buf);
    const switching = job.busy() and flow.switching_to(b);

    var kids: std.ArrayList(*Node) = .empty;
    const lead: *Node = if (switching)
        zigui.spinner(6, t.muted_foreground)
    else if (b.current)
        zigui.icon(.check, .{ .size = 13, .color = t.primary })
    else
        zigui.icon(.git_branch, .{ .size = 13, .color = t.muted_foreground });
    kids.append(f.arena, zigui.col(.{ .width = LEAD_W, .shrink = 0, .cross = .center, .justify = .center }, &.{lead})) catch {};
    kids.append(f.arena, zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
        zigui.text(if (b.is_remote()) b.short() else b.name(), .{
            .size = 13,
            .weight = if (b.current) .medium else .normal,
            .color = fg,
            .truncate = true,
        }),
    })) catch {};
    if (b.is_remote()) {
        kids.append(f.arena, pill(f, b.remote(), t.muted_foreground)) catch {};
    } else {
        if (b.ahead > 0) kids.append(f.arena, count(f, .arrow_up_to_line, b.ahead, "ahead")) catch {};
        if (b.behind > 0) kids.append(f.arena, count(f, .arrow_down_to_line, b.behind, "behind")) catch {};
        if (b.gone) kids.append(f.arena, pill(f, "remote deleted", t.muted_foreground)) catch {};
    }
    if (when.len > 0) kids.append(f.arena, zigui.col(.{ .width = 58, .shrink = 0, .cross = .flex_end }, &.{
        zigui.text(f.arena.dupe(u8, when) catch "", .{ .size = 11, .color = t.muted_foreground }),
    })) catch {};
    const p = f.arena.create(Pick) catch return zigui.row(.{ .height = ROW_H }, kids.items);
    p.* = .{ .app = app, .row = @intCast(row) };
    return zigui.row(.{
        .height = ROW_H,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 6 },
        .radius = @max(t.radius - 3, 0),
        .bg = if (sel) t.accent else null,
        .hover_bg = if (sel) null else zigui.mix(t.popover, t.accent, 0.5),
        .on_click = on_pick,
        .click_ctx = p,
        .semantics = &.{ .label = b.name() },
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn now_s(app: *App) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(app.sys.io, .real).nanoseconds, std.time.ns_per_s));
}

fn pill(f: *Frame, text: []const u8, color: zigui.Rgba) *Node {
    const t = f.theme;
    return zigui.row(.{ .height = 18, .shrink = 0, .cross = .center, .radius = 4, .bg = zigui.mix(t.popover, t.muted, 0.9) }, &.{
        zigui.col(.{ .width = 6 }, &.{}),
        zigui.text(text, .{ .size = 11, .color = color, .font_family = fonts.mono }),
        zigui.col(.{ .width = 6 }, &.{}),
    });
}

// A small "2 ahead" mark: the arrow and the number, for how far a branch is from its upstream.
fn count(f: *Frame, icon: zigui.Icon, n: u32, what: []const u8) *Node {
    const t = f.theme;
    const label = std.fmt.allocPrint(f.arena, "{d}", .{n}) catch "";
    const said = std.fmt.allocPrint(f.arena, "{d} {s}", .{ n, what }) catch "";
    return zigui.row(.{ .shrink = 0, .cross = .center, .gap = .{ .px = 2 }, .semantics = &.{ .label = said } }, &.{
        zigui.icon(icon, .{ .size = 11, .color = t.muted_foreground }),
        zigui.text(label, .{ .size = 11, .color = t.muted_foreground, .font_family = fonts.mono }),
    });
}

fn cut_hint(f: *Frame, s: *const State) *Node {
    const t = f.theme;
    const text = std.fmt.allocPrint(f.arena, "Showing {d} of {d}. Type to search them all.", .{ s.list.len, s.list.total }) catch "";
    return zigui.row(.{ .height = HEAD_H, .shrink = 0, .cross = .center, .gap = .{ .px = 6 }, .pad = .{ .px = 8 } }, &.{
        zigui.icon(.info, .{ .size = 12, .color = t.muted_foreground }),
        zigui.text(text, .{ .size = 11, .color = t.muted_foreground }),
    });
}

fn empty_row(f: *Frame, s: *const State) *Node {
    const t = f.theme;
    const text = if (s.failed)
        "Couldn't list branches. Git didn't answer."
    else if (!s.loaded)
        "Loading branches"
    else if (s.query_len > 0)
        "No branch matches. Press Enter to start one with this name."
    else
        "No branches yet. Sync once to make the first commit.";
    return zigui.row(.{ .height = ROW_H, .cross = .center, .pad = .{ .px = 8 } }, &.{
        zigui.text(text, .{ .size = 12, .color = t.muted_foreground, .truncate = true }),
    });
}

fn new_branch_row(f: *Frame, app: *App, sel: bool) *Node {
    const t = f.theme;
    const from = flow.current_name(app);
    const label = std.fmt.allocPrint(f.arena, "New branch from {s}", .{if (from.len > 0) from else "here"}) catch "New branch";
    return zigui.col(.{ .pad = .{ .px = PAD } }, &.{zigui.row(.{
        .height = ACTION_H - PAD * 2 + 8,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 6 },
        .radius = @max(t.radius - 3, 0),
        .bg = if (sel) t.accent else null,
        .hover_bg = if (sel) null else zigui.mix(t.popover, t.accent, 0.5),
        .on_click = zigui.on(App, new_branch),
        .click_ctx = app,
        .semantics = &.{ .label = "New branch" },
    }, &.{
        zigui.col(.{ .width = LEAD_W, .shrink = 0, .cross = .center, .justify = .center }, &.{
            zigui.icon(.plus, .{ .size = 14, .color = t.popover_foreground }),
        }),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(label, .{ .size = 13, .color = t.popover_foreground, .truncate = true })}),
        if (sel) zigui.kbd(&.{"Enter"}) else zigui.col(.{}, &.{}),
    })});
}

fn new_branch(app: *App) void {
    const q = app.branches.query();
    close(app);
    flow.open_create(app, q);
}

fn divider(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .shrink = 0, .bg = t.border }, &.{});
}

// Enter on the selected row: a branch switches (asking first when changes would come along),
// the last row starts a new branch.
fn activate(app: *App) void {
    const s = &app.branches;
    var buf: [refs.BRANCH_MAX]u16 = undefined;
    const rows = order(s, &buf);
    if (s.selected >= rows.len) return new_branch(app);
    const b = s.list.items[rows[s.selected]];
    flow.pick(app, &b);
}

// The rows by group, query applied; a pick between frames calls it with its own buffer.
fn order(s: *const State, out: []u16) []u16 {
    std.debug.assert(out.len >= refs.BRANCH_MAX);
    var buf: [refs.BRANCH_MAX]u16 = undefined;
    const hits = refs.filter(&s.list, s.query(), &buf);
    var n: usize = 0;
    for ([_]u2{ 0, 1, 2 }) |pass| {
        for (hits) |i| {
            const b = &s.list.items[i];
            if (b.shadowed) continue;
            const group: u2 = if (b.current) 0 else if (!b.is_remote()) 1 else 2;
            if (group != pass) continue;
            out[n] = i;
            n += 1;
        }
    }
    return out[0..n];
}

fn handle_keys(app: *App, rows: []const u16) void {
    const s = &app.branches;
    const before = s.query_len;
    defer if (s.query_len != before and app.menu == .branches) flow.search(app, s.query());
    for (zigui.key_presses()) |ev| {
        if (app.menu != .branches) return;
        switch (ev.code) {
            .escape => return dismiss(app),
            .up => if (s.selected > 0) {
                s.selected -= 1;
            },
            .down => if (s.selected < rows.len) {
                s.selected += 1;
            },
            .enter => return activate(app),
            .backspace => pop(s),
            .char => if (!ev.mods.cmd and !ev.mods.ctrl) push(s, ev.ch),
            else => {},
        }
    }
}

fn push(s: *State, ch: u21) void {
    var buf: [4]u8 = undefined;
    const n: u32 = std.unicode.utf8Encode(ch, &buf) catch return;
    if (s.query_len + n > QUERY_MAX) return;
    @memcpy(s.query_buf[s.query_len..][0..n], buf[0..n]);
    s.query_len += n;
    s.selected = 0;
    s.scroll = .{};
}

fn pop(s: *State) void {
    if (s.query_len == 0) return;
    var i = s.query_len - 1;
    while (i > 0 and (s.query_buf[i] & 0xC0) == 0x80) i -= 1;
    s.query_len = i;
    s.selected = 0;
    s.scroll = .{};
}

fn absorb(_: ?*anyopaque) void {}

test "order puts the current branch first, then local, then remote" {
    var s: State = .{};
    refs.parse(&s.list, " \trefs/heads/a\t\t\n \trefs/remotes/origin/r\t\t\n \trefs/remotes/origin/main\t\t\n*\trefs/heads/main\t\t\n \trefs/heads/b\t\t\n", "origin\n");
    var buf: [refs.BRANCH_MAX]u16 = undefined;
    const rows = order(&s, &buf);
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqualStrings("main", s.list.items[rows[0]].name());
    try std.testing.expectEqualStrings("a", s.list.items[rows[1]].name());
    try std.testing.expectEqualStrings("b", s.list.items[rows[2]].name());
    try std.testing.expectEqualStrings("origin/r", s.list.items[rows[3]].name());
    push(&s, 'r');
    const hits = order(&s, &buf);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    pop(&s);
    try std.testing.expectEqual(@as(u32, 0), s.query_len);
}

var changes_store: @import("changes.zig").Store = undefined;
