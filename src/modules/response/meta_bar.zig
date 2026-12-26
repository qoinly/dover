const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Theme = zigui.Theme;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const rs = @import("response_section.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const select_field = @import("../../core/widget/select_field.zig");
const format = @import("format.zig");
const body_type = @import("body_type.zig");
const overlay = @import("../../core/shell/overlay.zig");
const cookies = @import("../../net/http/cookies.zig");
const watch = @import("watch.zig");
const watch_text = @import("watch_text.zig");
const watch_ui = @import("watch_ui.zig");
const watch_pop = @import("watch_pop.zig");

const ResponseSection = rs.ResponseSection;
const ResponseView = rs.ResponseView;
const SECTIONS = std.enums.values(ResponseSection);
const N_TABS = SECTIONS.len;

// The response meta row: the section tabs (left), then Preview/Raw, the body type, the Watch
// controls, the colored status, time and size, and the actions (right), over a border. As the
// pane narrows the right side sheds in a fixed order: the time and size text, then the type
// select, then Preview/Raw (into the actions menu), then the Watch controls (likewise). The
// tabs and the actions are never shed; tabs that still don't fit go under a "More" tab.

pub const Tab = struct {
    label: []const u8,
    badge: ?[]const u8 = null,
    dot: bool = false,
    red: bool = false,
};

// The Watch chip: the first value's name and change, and how many more watch ("+2").
// `unit` follows a number's change; it goes when the name does.
pub const WatchBar = struct { name: []const u8, mark: watch_text.Mark, count: u8, unit: []const u8 = "" };

// The chip's three widths: all of it; without the name; the eye and the count.
pub const ChipForm = enum { full, short, count, none };

// What the bar shows, as plain data, so a layout test can draw it.
pub const Input = struct {
    tabs: [N_TABS]Tab,
    active: usize,
    preview_ok: bool,
    raw: bool,
    type_label: []const u8,
    type_icon: zigui.Icon,
    status: []const u8,
    status_color: zigui.Rgba,
    duration: []const u8,
    size: []const u8,
    watch: ?WatchBar,
};

pub const Plan = struct {
    meta_text: bool = true,
    type_select: bool = true,
    view_toggle: bool = true,
    chip: ChipForm = .full,
    tab: [N_TABS]bool = @splat(true),
    more_tabs: bool = false,
};

// What this frame's bar shows (a false field was shed), for the actions menu to offer the rest.
pub var shown: Plan = .{};

pub const Measure = struct {
    ctx: ?*const anyopaque,
    width: *const fn (ctx: ?*const anyopaque, s: []const u8, size: f32) f32,

    fn of(m: Measure, s: []const u8, size: f32) f32 {
        return m.width(m.ctx, s, size);
    }
};

const PAD: f32 = 12;
const GAP: f32 = 8;
const RIGHT_GAP: f32 = 10;
const TAB_GAP: f32 = 2;
const ICON_W: f32 = 13;
const ACTIONS_W: f32 = 28;
const TYPE_W: f32 = 104;
const SWITCH_W: f32 = 36;
const UNIT_GAP: f32 = 4;

fn tab_width(m: Measure, tab: Tab) f32 {
    var w = 20 + m.of(tab.label, 13);
    if (tab.dot) w += 6 + 6;
    if (tab.badge) |b| w += 6 + @max(20, 16 + m.of(b, 10));
    return w;
}

fn chip_width(m: Measure, w: WatchBar, form: ChipForm) f32 {
    if (form == .none) return 0;
    var width: f32 = 2 * 10 + 14 + 6 + 2; // the padding, the eye and the border
    if (form == .count) return width + m.of("8", 12);
    if (form == .full) width += m.of(w.name, 12) + 6;
    if (w.mark.text.len > 0) width += m.of(w.mark.text, 12) * 1.1 + 14 + 6;
    if (form == .full and w.unit.len > 0) width += m.of(w.unit, 12) + UNIT_GAP;
    if (w.count > 1) width += m.of("+8", 12) + 6;
    return width;
}

// Which items fit in `avail`, shedding in the fixed order until the rest do.
pub fn plan(m: Measure, in: Input, avail: f32) Plan {
    std.debug.assert(in.active < N_TABS);
    var p: Plan = .{};
    var tabs: f32 = 0;
    for (in.tabs) |t| tabs += tab_width(m, t) + TAB_GAP;
    const view_w = m.of("Preview", 12) + m.of("Raw", 12) + 4 * 8 + 6;
    const chip_full: f32 = if (in.watch) |w| chip_width(m, w, .full) + RIGHT_GAP else 0;
    const meta_text = m.of(in.duration, 12) + m.of(in.size, 12) + 2 * 5;
    var right = m.of(in.status, 12) + 2 * (ICON_W + RIGHT_GAP) + ACTIONS_W + RIGHT_GAP;
    right += meta_text + view_w + RIGHT_GAP + TYPE_W + RIGHT_GAP + chip_full;
    const room = avail - 2 * PAD - 2 * GAP;
    if (tabs + right > room) {
        p.meta_text = false;
        right -= meta_text;
    }
    if (tabs + right > room) {
        p.type_select = false;
        right -= TYPE_W + RIGHT_GAP;
    }
    if (tabs + right > room) {
        p.view_toggle = false;
        right -= view_w + RIGHT_GAP;
    }
    if (in.watch) |w| {
        // The chip says less as room runs out; it is never shed.
        for ([_]ChipForm{ .short, .count }) |form| {
            if (tabs + right <= room) break;
            right -= chip_width(m, w, p.chip) - chip_width(m, w, form);
            p.chip = form;
        }
    } else p.chip = .none;
    if (tabs + right > room) fit_tabs(m, in, room - right, &p);
    return p;
}

// The active tab and as many others, in order, as fit beside a "More" tab.
fn fit_tabs(m: Measure, in: Input, room: f32, p: *Plan) void {
    p.more_tabs = true;
    p.tab = @splat(false);
    p.tab[in.active] = true;
    var used = tab_width(m, in.tabs[in.active]) + TAB_GAP + tab_width(m, .{ .label = "More" });
    for (in.tabs, 0..) |t, i| {
        if (i == in.active) continue;
        const w = tab_width(m, t) + TAB_GAP;
        if (used + w > room) break;
        used += w;
        p.tab[i] = true;
    }
    std.debug.assert(p.tab[in.active]);
}

pub fn view(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    const in = input(f, app, resp);
    const avail = f.size.width - (if (app.sidebar_collapsed) @as(f32, 0) else app.sidebar_w);
    const m: Measure = .{ .ctx = f, .width = frame_width };
    const p = plan(m, in, avail);
    shown = p;
    return bar(f.arena, f.theme, in, p, app);
}

fn frame_width(ctx: ?*const anyopaque, s: []const u8, size: f32) f32 {
    const f: *const Frame = @ptrCast(@alignCast(ctx.?));
    return f.text_width(s, .{ .size = size });
}

fn input(f: *Frame, app: *App, resp: *const model.ResponseRecord) Input {
    var passed: usize = 0;
    for (resp.tests) |tr| passed += @intFromBool(tr.passed);
    const failed = resp.tests.len - passed;
    const a = f.arena;
    const n_console = resp.console.len;
    const tests_badge: ?[]const u8 = if (resp.tests.len > 0)
        std.fmt.allocPrint(a, "{d}/{d}", .{ passed, resp.tests.len }) catch null
    else
        null;
    const cur = app.response_body_type orelse body_type.current(resp);
    const preview_ok = body_type.has_preview(cur);
    const status = std.fmt.allocPrint(a, "{d} {s}", .{ resp.status_code, resp.status_text });
    const shown_watch = watch_bar(a, app);
    return .{
        .tabs = .{
            .{ .label = "Body" },
            .{ .label = "Headers", .badge = num(a, resp.headers.len) },
            .{ .label = "Cookies", .badge = num(a, cookies.count_in(resp.headers)) },
            .{
                .label = "Console",
                .badge = if (n_console > 0) num(a, n_console) else null,
                .dot = n_console > 0,
            },
            .{
                .label = "Tests",
                .badge = tests_badge,
                .dot = resp.tests.len > 0,
                .red = failed > 0,
            },
        },
        .active = @backingInt(app.response_section),
        .preview_ok = preview_ok,
        .raw = !preview_ok or app.response_view == .raw,
        .type_label = cur,
        .type_icon = body_type.icon(cur),
        .status = status catch "",
        .status_color = color_maps.status_color(resp.status_code, f.theme),
        .duration = format.duration(a, resp.duration_ms),
        .size = format.size(a, resp.size_bytes),
        .watch = shown_watch,
    };
}

// The chip's words, or null with nothing to show: nothing watched, watching off, or hidden.
fn watch_bar(a: std.mem.Allocator, app: *App) ?WatchBar {
    const s = watch.active(app) orelse return null;
    if (s.count == 0 or s.off or s.hidden) return null;
    const info = watch_text.chip_info(s);
    var m = watch_text.mark_of(a, info.first_step);
    if (m.text.len == 0) if (info.first_step) |st| {
        m = .{ .text = st.entry.state.words(), .tone = .muted };
    };
    const unit = watch_text.mark_unit(m, info.first_unit);
    return .{ .name = info.first, .mark = m, .count = info.count, .unit = unit };
}

fn num(a: std.mem.Allocator, n: usize) []const u8 {
    return std.fmt.allocPrint(a, "{d}", .{n}) catch "";
}

// `app` is null in a layout test: nothing is clicked there.
pub fn bar(a: std.mem.Allocator, t: *const Theme, in: Input, p: Plan, app: ?*App) *Node {
    return zigui.col(.{ .name = "resp-bar" }, &.{
        zigui.row(.{
            .height = 39,
            .cross = .center,
            .pad = .{ .px = PAD },
            .gap = .{ .px = GAP },
        }, &.{
            tabs_row(a, t, in, p, app),
            zigui.spacer(),
            right_cluster(a, t, in, p, app),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

const SecPick = struct { app: *App, section: ResponseSection };
const ViewPick = struct { app: *App, view: ResponseView };

fn select_section(ctx: ?*anyopaque) void {
    const p: *SecPick = @ptrCast(@alignCast(ctx.?));
    p.app.response_section = p.section;
}
fn select_view(ctx: ?*anyopaque) void {
    const p: *ViewPick = @ptrCast(@alignCast(ctx.?));
    p.app.response_view = p.view;
}

// The "More" tab's anchor, for its menu of the tabs that didn't fit.
pub var more_rect: [4]f32 = .{ 0, 0, 0, 0 };

fn tabs_row(a: std.mem.Allocator, t: *const Theme, in: Input, p: Plan, app: ?*App) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    for (in.tabs, 0..) |tab, i| {
        if (!p.tab[i]) continue;
        kids.append(a, pill(a, t, tab, SECTIONS[i], i == in.active, app)) catch {};
    }
    if (p.more_tabs) kids.append(a, zigui.row(.{ .rect_out = &more_rect }, &.{zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 10 },
        .radius = 6,
        .hover_bg = zigui.mix(t.background, t.muted, 0.5),
        .on_click = if (app != null) zigui.on(App, overlay.open_resp_sections) else null,
        .name = "resp-tab",
    }, &.{
        zigui.text("More", .{ .size = 13, .color = t.muted_foreground }),
        zigui.icon(.chevron_down, .{ .size = 12, .color = t.muted_foreground }),
    })})) catch {};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = TAB_GAP }, .shrink = 0 }, kids.items);
}

fn pill(
    a: std.mem.Allocator,
    t: *const Theme,
    tab: Tab,
    section: ResponseSection,
    active: bool,
    app: ?*App,
) *Node {
    const pick: ?*SecPick = if (app) |ap| blk: {
        const pk = a.create(SecPick) catch break :blk null;
        pk.* = .{ .app = ap, .section = section };
        break :blk pk;
    } else null;
    var inner: std.ArrayList(*Node) = .empty;
    // A fixed centering box holds the dot; a bare fixed-size col with no children collapses
    // under the row's flex, so wrap it (same shape as the tab strip's dirty dot).
    if (tab.dot) inner.append(a, zigui.col(.{
        .width = 6,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
    }, &.{zigui.col(.{
        .width = 6,
        .height = 6,
        .radius = 3,
        .bg = if (tab.red) t.destructive else t.primary,
    }, &.{})})) catch {};
    const color = if (active) t.foreground else t.muted_foreground;
    inner.append(a, zigui.text(tab.label, .{ .size = 13, .color = color })) catch {};
    if (tab.badge) |bl| inner.append(a, badge(t, bl)) catch {};
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 10 },
        .radius = 6,
        .bg = if (active) t.muted else null,
        .hover_bg = if (active) null else zigui.mix(t.background, t.muted, 0.5),
        .on_click = if (pick != null) select_section else null,
        .click_ctx = pick,
        .shrink = 0,
        .name = "resp-tab",
    }, inner.items);
}

// Fully-rounded count pill. A fixed height with radius = height/2 gives round ends;
// `min_width` keeps a single digit near-circular; the flanking spacers are the horizontal
// padding (Cfg.pad is uniform-only, which would also inflate the height).
fn badge(t: *const Theme, label: []const u8) *Node {
    return zigui.row(.{
        .bg = t.muted,
        .height = 20,
        .min_width = 20,
        .radius = 10,
        .cross = .center,
        .justify = .center,
    }, &.{
        zigui.col(.{ .width = 8 }, &.{}),
        zigui.text(label, .{ .size = 10, .muted = true }),
        zigui.col(.{ .width = 8 }, &.{}),
    });
}

fn right_cluster(a: std.mem.Allocator, t: *const Theme, in: Input, p: Plan, app: ?*App) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    if (p.view_toggle) kids.append(a, view_toggle(a, t, in, app)) catch {};
    if (p.type_select) kids.append(a, type_select(t, in, app)) catch {};
    if (in.watch) |w| if (p.chip != .none) {
        kids.append(a, watch_chip(a, t, w, p.chip, app)) catch {};
    };
    kids.append(a, zigui.text(in.status, .{
        .size = 12,
        .weight = .semi_bold,
        .color = in.status_color,
    })) catch {};
    // Latency + size stay put (hover reveals the timeline / size breakdown HUDs); they shed
    // their text and collapse to a bare icon when the pane is narrow.
    const lat: ?*[4]f32 = if (app) |ap| &ap.resp_latency_rect else null;
    const siz: ?*[4]f32 = if (app) |ap| &ap.resp_size_rect else null;
    kids.append(a, meta_chip(a, t, .clock, in.duration, p.meta_text, lat)) catch {};
    kids.append(a, meta_chip(a, t, .hard_drive, in.size, p.meta_text, siz)) catch {};
    // The ... actions menu. A row wraps the button so its bounds anchor the menu.
    kids.append(a, zigui.row(.{
        .rect_out = if (app) |ap| &ap.resp_actions_rect else null,
        .name = "resp-actions",
    }, &.{zigui.button("", .{
        .variant = .ghost,
        .size = .icon_sm,
        .icon = .ellipsis,
        .a11y_label = "More actions",
        .on_click = if (app != null) zigui.on(App, overlay.open_resp_actions) else null,
    })})) catch {};
    // shrink=0: the cluster keeps its natural width; plan() decided what fits.
    return zigui.row(.{ .cross = .center, .gap = .{ .px = RIGHT_GAP }, .shrink = 0 }, kids.items);
}

fn type_select(t: *const Theme, in: Input, app: ?*App) *Node {
    return select_field.view_in(t, in.type_label, .{
        .width = TYPE_W,
        .height = 28,
        .icon = in.type_icon,
        .rect_out = if (app) |ap| &ap.resp_body_rect else null,
        .on_click = if (app != null) zigui.on(App, overlay.open_resp_body) else null,
        .click_ctx = app,
    });
}

// The Watch chip: "amount.value +220,000.00 +2", shorter as the bar narrows. A click opens the
// popover of watched values under it.
fn watch_chip(
    a: std.mem.Allocator,
    t: *const Theme,
    w: WatchBar,
    form: ChipForm,
    app: ?*App,
) *Node {
    std.debug.assert(form != .none);
    const accent = color_maps.warn(t);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(a, zigui.icon(.eye, .{ .size = 14, .color = accent })) catch {};
    if (form == .count) {
        const n = std.fmt.allocPrint(a, "{d}", .{w.count}) catch "";
        kids.append(a, zigui.text(n, .{ .size = 12, .color = t.foreground })) catch {};
    } else {
        if (form == .full) kids.append(a, zigui.text(w.name, .{
            .size = 12,
            .color = t.foreground,
        })) catch {};
        if (w.mark.text.len > 0) kids.append(a, chip_mark(a, t, w, form)) catch {};
        if (w.count > 1) {
            const more = std.fmt.allocPrint(a, "+{d}", .{w.count - 1}) catch "";
            const n = zigui.text(more, .{ .size = 12, .color = t.muted_foreground });
            kids.append(a, n) catch {};
        }
    }
    return zigui.row(.{
        .height = 26,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 10 },
        .radius = 13,
        .bg = zigui.mix(t.background, accent, 0.08),
        .hover_bg = zigui.mix(t.background, accent, 0.16),
        .border = zigui.mix(t.background, accent, 0.5),
        .border_width = 1,
        .shrink = 0,
        .rect_out = if (app != null) &watch_pop.chip_rect else null,
        .on_click = if (app != null) zigui.on(App, overlay.open_watch_pop) else null,
        .name = "watch-chip",
    }, kids.items);
}

// The change, and with the name shown, its unit after it: read out as one, "-0.4 \u{b0}C".
fn chip_mark(a: std.mem.Allocator, t: *const Theme, w: WatchBar, form: ChipForm) *Node {
    const m = watch_ui.mark(a, t, w.mark, 12);
    if (form != .full or w.unit.len == 0) return m;
    const sem = a.create(zigui.Semantics) catch return m;
    sem.* = .{ .label = std.fmt.allocPrint(a, "{s} {s}", .{ w.mark.text, w.unit }) catch "" };
    const unit = zigui.text(w.unit, .{ .size = 11, .color = t.muted_foreground });
    return zigui.row(.{ .cross = .center, .gap = .{ .px = UNIT_GAP }, .shrink = 0, .semantics = sem }, &.{ m, unit });
}

// A latency/size readout that anchors a hover HUD. Wide: leading icon + value. Narrow: just
// the icon. `rect` records the bounds so the hud layer can hover-test it.
fn meta_chip(
    a: std.mem.Allocator,
    t: *const Theme,
    icon: zigui.Icon,
    value: []const u8,
    wide: bool,
    rect: ?*[4]f32,
) *Node {
    var inner: std.ArrayList(*Node) = .empty;
    inner.append(a, zigui.icon(icon, .{ .size = ICON_W, .color = t.muted_foreground })) catch {};
    if (wide) inner.append(a, zigui.text(value, .{ .size = 12, .muted = true })) catch {};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 5 }, .rect_out = rect }, inner.items);
}

fn view_toggle(a: std.mem.Allocator, t: *const Theme, in: Input, app: ?*App) *Node {
    // Without a preview renderer for this format, Preview is disabled and Raw reads as active.
    return zigui.row(.{
        .bg = zigui.mix(t.background, t.muted, 0.5),
        .radius = 6,
        .pad = .{ .px = 2 },
        .gap = .{ .px = 2 },
        .cross = .center,
        .shrink = 0,
    }, &.{
        seg(a, t, app, .preview, "Preview", in.preview_ok and !in.raw, !in.preview_ok),
        seg(a, t, app, .raw, "Raw", in.raw, false),
    });
}

fn seg(
    a: std.mem.Allocator,
    t: *const Theme,
    app: ?*App,
    v: ResponseView,
    label: []const u8,
    active: bool,
    disabled: bool,
) *Node {
    const pick: ?*ViewPick = if (app) |ap| blk: {
        const pk = a.create(ViewPick) catch break :blk null;
        pk.* = .{ .app = ap, .view = v };
        break :blk pk;
    } else null;
    const dim = zigui.mix(t.muted_foreground, t.background, 0.5);
    const color = if (disabled) dim else if (active) t.foreground else t.muted_foreground;
    const live = !disabled and pick != null;
    return zigui.row(.{
        .pad = .{ .px = 8 },
        .radius = 4,
        .cross = .center,
        .bg = if (active) t.background else null,
        .on_click = if (live) select_view else null,
        .click_ctx = if (live) pick else null,
    }, &.{zigui.text(label, .{ .size = 12, .color = color })});
}

const testing = std.testing;

// A test's stand-in for the frame's text metrics: Inter at about 0.56 em per character.
fn approx(_: ?*const anyopaque, s: []const u8, size: f32) f32 {
    return @as(f32, @floatFromInt(s.len)) * size * 0.56;
}

const sample_chip: WatchBar = .{
    .name = "amount.value",
    .mark = .{ .text = "+220,000.00", .tone = .up },
    .count = 3,
};

fn sample_input(chip: ?WatchBar) Input {
    return .{
        .tabs = .{
            .{ .label = "Body" },
            .{ .label = "Headers", .badge = "4" },
            .{ .label = "Cookies", .badge = "0" },
            .{ .label = "Console", .badge = "2", .dot = true },
            .{ .label = "Tests", .badge = "3/3", .dot = true },
        },
        .active = 0,
        .preview_ok = true,
        .raw = false,
        .type_label = "JSON",
        .type_icon = .braces,
        .status = "200 OK",
        .status_color = .{ .r = 0, .g = 1, .b = 0, .a = 1 },
        .duration = "120 ms",
        .size = "281 B",
        .watch = chip,
    };
}

test "the bar sheds in its fixed order and never sheds a tab or the actions" {
    const m: Measure = .{ .ctx = null, .width = approx };
    const in = sample_input(sample_chip);
    const wide = plan(m, in, 2000);
    try testing.expect(wide.meta_text);
    try testing.expectEqual(ChipForm.full, wide.chip);
    var last: u8 = 4;
    var avail: f32 = 2000;
    while (avail > 300) : (avail -= 10) {
        const p = plan(m, in, avail);
        // Each item goes only after the one before it in the order.
        const full: u8 = @intFromBool(p.chip == .full);
        const kept: u8 = @as(u8, @intFromBool(p.meta_text)) + @intFromBool(p.type_select) +
            @intFromBool(p.view_toggle) + full;
        try testing.expect(kept <= last);
        last = kept;
        if (!p.type_select) try testing.expect(!p.meta_text);
        if (!p.view_toggle) try testing.expect(!p.type_select);
        if (p.chip != .full) try testing.expect(!p.view_toggle);
        try testing.expect(p.chip != .none); // shortened, never shed
        try testing.expect(p.tab[in.active]);
    }
}

test "at 900 and 1100 every tab and the actions sit inside the bar" {
    for ([_]f32{ 900, 1100 }) |window| {
        for ([_]?WatchBar{ null, sample_chip }) |wb| {
            const pane = window - 260;
            var l = zigui.testing.Layout.init(testing.allocator, pane, 60);
            defer l.deinit();
            l.begin(null);
            const in = sample_input(wb);
            const m: Measure = .{ .ctx = null, .width = approx };
            try l.layout(bar(l.fc.arena, l.fc.theme, in, plan(m, in, pane), null));
            const b = try l.get("resp-bar");
            const actions = try l.get("resp-actions");
            try testing.expect(actions.x >= b.x);
            try testing.expect(actions.x + actions.w <= b.x + b.w);
            var tabs: usize = 0;
            for (l.rects.items) |r| {
                if (!std.mem.eql(u8, r.name, "resp-tab")) continue;
                tabs += 1;
                try testing.expect(r.x >= b.x);
                try testing.expect(r.x + r.w <= actions.x);
            }
            try testing.expect(tabs >= 2); // the active one, and the rest or "More"
        }
    }
}

fn spoken(l: *zigui.testing.Layout, want: []const u8) !bool {
    _ = try l.collect_semantics();
    const s = l.semantics_state.snapshot().?;
    for (s.elements[0..s.count]) |e| if (std.mem.indexOf(u8, s.string(e.label), want) != null) return true;
    return false;
}

test "the chip names the unit after a number's change, and drops it with the name" {
    const m: Measure = .{ .ctx = null, .width = approx };
    var wb: WatchBar = .{ .name = "temperature", .mark = .{ .text = "-0.4", .tone = .down }, .count = 2 };
    const bare = chip_width(m, wb, .full);
    wb.unit = "\u{b0}C";
    try testing.expect(chip_width(m, wb, .full) > bare);
    try testing.expectEqual(chip_width(m, wb, .short), chip_width(m, .{
        .name = wb.name,
        .mark = wb.mark,
        .count = wb.count,
    }, .short));
    for ([_]ChipForm{ .full, .short }) |form| {
        var l = zigui.testing.Layout.init(testing.allocator, 400, 60);
        defer l.deinit();
        l.begin(null);
        try l.layout(watch_chip(l.fc.arena, l.fc.theme, wb, form, null));
        var drawn = false;
        for (l.rects.items) |r| drawn = drawn or std.mem.eql(u8, r.text, "\u{b0}C");
        try testing.expectEqual(form == .full, drawn);
        try testing.expectEqual(form == .full, try spoken(&l, "-0.4 \u{b0}C"));
    }
    try testing.expectEqualStrings("", watch_text.mark_unit(.{ .text = "same", .tone = .muted }, "K"));
}
