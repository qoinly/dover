const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const meta_bar = @import("meta_bar.zig");
const body_view = @import("body_view.zig");
const image_view = @import("image_view.zig");
const html_view = @import("html_view.zig");
const format = @import("format.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const fonts = @import("../../core/theme/fonts.zig");
const tabs = @import("../tabs/tabs.zig");
const ta = zigui.kit.textarea;
const body_type = @import("body_type.zig");
const headers_view = @import("headers_view.zig");
const cookies_view = @import("cookies_view.zig");
const response_section = @import("response_section.zig");
const console_view = @import("console_view.zig");
const tests_view = @import("tests_view.zig");
const touch_list = @import("touch_list.zig");
const sse_view = @import("sse_view.zig");
const watch = @import("watch.zig");
const watch_text = @import("watch_text.zig");
const watch_ui = @import("watch_ui.zig");
const watch_sheet = @import("watch_sheet.zig");

// The lower response pane: a titleless placeholder until a request has run (the resize
// handle above is the only divider), then the meta bar over the active section.
pub fn view(f: *Frame, app: *App, tab: model.Tab) *Node {
    if (tab.sse) |stream| return sse_view.view(f, app, stream); // a live SSE stream owns the pane
    const resp = tab.response orelse return placeholder(f, app.editors.protocol);
    // A transport/build failure never got a real HTTP response (status 0 comes only from
    // send.zig's error_record), so show the reason on its own surface instead of dropping it into
    // the body editor's Raw view, where it reads like a response.
    if (resp.status_code == 0) return error_view(f, resp);
    var kids: std.ArrayList(*Node) = .empty;
    if (tab.viewing_example) |ve| kids.append(f.arena, example_banner(f, ve)) catch {};
    kids.append(f.arena, meta_bar.view(f, app, resp)) catch {};
    // GraphQL reports failures in an `errors` array even on HTTP 200, so flag them up top rather
    // than leave them inside the body.
    if (app.editors.protocol == .graphql) {
        if (gql_error_banner(f, resp)) |b| kids.append(f.arena, b) catch {};
    }
    kids.append(f.arena, zigui.col(.{ .grow = 1 }, &.{content(f, app, resp)})) catch {};
    return zigui.col(.{ .grow = 1, .bg = f.theme.background }, kids.toOwnedSlice(f.arena) catch &.{});
}

// Attribution banner shown while a saved example is loaded, so it reads as "what I saved
// earlier" rather than a fresh send. Close clears the marker (the body stays visible).
fn example_banner(f: *Frame, ve: model.Tab.ViewingExample) *Node {
    const t = f.theme;
    const accent = color_maps.warn(t);
    const saved = std.fmt.allocPrint(f.arena, "Saved at {s}", .{format.saved_at(f.arena, ve.captured_at)}) catch "";
    return zigui.col(.{}, &.{
        zigui.row(.{ .height = if (touch_list.is_touch) 44 else 30, .cross = .center, .justify = .space_between, .pad = .{ .px = 12 }, .bg = zigui.mix(t.background, accent, 0.12) }, &.{
            // min_width 0: a long example name gives way (and ends in an ellipsis) instead of
            // pushing the button on the right out of the banner; the fixed texts keep their width.
            zigui.row(.{ .cross = .center, .gap = .{ .px = 6 }, .min_width = 0 }, &.{
                zigui.icon(.save, .{ .size = 13, .color = accent }),
                zigui.row(.{ .shrink = 0 }, &.{
                    zigui.text("Viewing saved example", .{ .size = 11, .weight = .medium, .color = accent }),
                }),
                dot(t),
                zigui.text(ve.name, .{ .size = 11, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
                dot(t),
                zigui.row(.{ .shrink = 0 }, &.{
                    zigui.text(saved, .{ .size = 11, .muted = true }),
                }),
            }),
            // A phone's own text button; the desktop keeps its small ghost one.
            if (touch_list.is_touch)
                zigui.adaptive.button(.{ .label = "Close", .style = .plain, .on_click = zigui.on(App, tabs.exit_example) })
            else
                zigui.button("Close", .{ .variant = .ghost, .size = .sm, .icon = .close, .on_click = zigui.on(App, tabs.exit_example) }),
        }),
        zigui.col(.{ .height = 1, .bg = zigui.mix(t.background, accent, 0.3) }, &.{}),
    });
}

fn dot(t: *const zigui.Theme) *Node {
    return zigui.text("·", .{ .size = 11, .color = t.muted_foreground });
}

// A red strip naming the GraphQL `errors` array (count + the first message), shown regardless of
// the HTTP status. Returns null when the body isn't a GraphQL object with a non-empty errors array.
fn gql_error_banner(f: *Frame, resp: *const model.ResponseRecord) ?*Node {
    const v = std.json.parseFromSliceLeaky(std.json.Value, f.arena, resp.body_text, .{}) catch return null;
    if (v != .object) return null;
    const errs = v.object.get("errors") orelse return null;
    if (errs != .array or errs.array.items.len == 0) return null;
    const count = errs.array.items.len;
    var msg: []const u8 = "";
    if (errs.array.items[0] == .object) {
        if (errs.array.items[0].object.get("message")) |m| {
            if (m == .string) msg = if (m.string.len > 160) m.string[0..160] else m.string;
        }
    }
    const t = f.theme;
    const accent = t.destructive;
    const label = if (count == 1) "1 error" else std.fmt.allocPrint(f.arena, "{d} errors", .{count}) catch "errors";
    var row: std.ArrayList(*Node) = .empty;
    row.append(f.arena, zigui.icon(.warning, .{ .size = 14, .color = accent })) catch {};
    row.append(f.arena, zigui.text(label, .{ .size = 11, .weight = .semi_bold, .color = accent })) catch {};
    if (msg.len > 0) {
        row.append(f.arena, dot(t)) catch {};
        row.append(f.arena, zigui.col(.{ .grow = 1, .clip = true }, &.{
            zigui.text(msg, .{ .size = 11, .color = t.foreground }),
        })) catch {};
    }
    return zigui.col(.{}, &.{
        zigui.row(.{ .height = 32, .cross = .center, .gap = .{ .px = 8 }, .pad = .{ .px = 12 }, .bg = zigui.mix(t.background, accent, 0.12) }, row.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .height = 1, .bg = zigui.mix(t.background, accent, 0.3) }, &.{}),
    });
}

fn content(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    return switch (app.response_section) {
        .body => body_content(f, app, resp),
        .headers => headers_view.view(f, app, resp),
        .cookies => cookies_view.view(f, app, resp),
        .console => console_view.view(f, app, resp),
        .tests => tests_view.view(f, app, resp),
    };
}

// The mobile response screen, pushed after Send.
const RSection = response_section.ResponseSection;
const mobile_rsections = [_]RSection{ .body, .headers, .cookies, .console };
const mobile_rsections_tests = [_]RSection{ .body, .headers, .cookies, .console, .tests };

// The phone's sections: the desktop's, but Tests joins them only when the send ran any
// (assertions or test()), so a check that failed is one tap away.
fn phone_sections(resp: *const model.ResponseRecord) []const RSection {
    return if (resp.tests.len > 0) &mobile_rsections_tests else &mobile_rsections;
}
var shown_sections: []const RSection = &mobile_rsections;
var last_section: RSection = .body;
const RPick = struct { app: *App, section: RSection };
fn select_rsection(ctx: ?*anyopaque) void {
    const p: *RPick = @ptrCast(@alignCast(ctx.?));
    p.app.response_section = p.section;
}

// The full-screen mobile response: a row of chips (status / time / size) over the section
// tabs (Body / Headers / Cookies) over the active section.
pub fn mobile_body(f: *Frame, app: *App, tab: model.Tab) *Node {
    const resp = tab.response orelse return placeholder(f, app.editors.protocol);
    if (resp.status_code == 0) return error_view(f, resp);
    shown_sections = phone_sections(resp);
    // The sections share one scroll: a section opened anew starts at its top, not where the
    // last one was left (a tab, the failed chip, or the fall back to Body).
    if (app.response_section != last_section) {
        last_section = app.response_section;
        app.response_scroll.y = 0;
        app.response_scroll.vel = 0;
    }
    return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{
        mobile_stats(f, app, resp),
        mobile_tabs(f, app),
        zigui.col(.{ .grow = 1 }, &.{content(f, app, resp)}),
    });
}

// One row of chips: the status in its own color, then how long it took and how big it was.
// A glance reads the outcome first; the numbers stay beside it, not in a grid of boxes.
fn mobile_stats(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    const t = f.theme;
    const sc = color_maps.status_color(resp.status_code, t);
    const status = std.fmt.allocPrint(f.arena, "{d} {s}", .{ resp.status_code, resp.status_text }) catch "";
    const fill = zigui.adaptive.raised_surface();
    // Material's assist chips are outlined on the surface; iOS fills them raised.
    const plain = if (is_cupertino) fill else t.background;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, chip(f, null, status, sc, zigui.mix(fill, sc, 0.14), true)) catch {};
    if (resp.tests.len > 0) kids.append(f.arena, tests_chip(f, app, resp, fill)) catch {};
    kids.append(f.arena, chip(f, .clock, format.duration(f.arena, resp.duration_ms), t.foreground, plain, false)) catch {};
    kids.append(f.arena, chip(f, .download, format.size(f.arena, resp.size_bytes), t.foreground, plain, false)) catch {};
    const dur = format.duration(f.arena, resp.duration_ms);
    const size = format.size(f.arena, resp.size_bytes);
    var used = text_chip_w(f, status, false, true) + text_chip_w(f, dur, true, false);
    used += text_chip_w(f, size, true, false);
    if (resp.tests.len > 0) used += text_chip_w(f, "8 failed", true, true);
    used += 8 * @as(f32, @floatFromInt(kids.items.len)); // the gaps
    if (watch_chip(f, app, used, fill)) |w| kids.append(f.arena, w) catch {};
    // Wraps: a long status ("204 No Content") beside a failed-checks chip leaves no room on a
    // narrow phone, and a chip cut at the edge would hide the size. Fixed chrome over a growing
    // section: shrink 0, or a tall list's pressure squeezes it.
    return chip_row(kids.toOwnedSlice(f.arena) catch &.{});
}

// The chips' row: the tab bar's 16 margins on both sides, and each line of chips spread to fill
// it with equal gaps, so the row ends where the tabs below it end.
fn chip_row(chips: []const *Node) *Node {
    std.debug.assert(chips.len > 0);
    return zigui.row(.{
        .pad = .{ .px = 16 },
        .gap = .{ .px = 8 },
        .cross = .center,
        .wrap = true,
        .shrink = 0,
        .name = "resp-chips",
    }, chips);
}

// The watched values, after the status chips: the first value's name and its change, or how
// many watch and how many moved. Short of room it says less ("+220k"), and only then wraps to
// a line of its own; the other chips are never cut. A tap opens the sheet.
fn watch_chip(f: *Frame, app: *App, used: f32, fill: zigui.Rgba) ?*Node {
    const s = watch.active(app) orelse return null;
    if (s.count == 0 or s.off or s.hidden) return null;
    const info = watch_text.chip_info(s);
    const a = f.arena;
    const full = chip_words(a, info, false);
    const short = chip_words(a, info, true);
    // The room the row has left on its first line, after the chips before this one.
    const room = f.size.width - 32 - used;
    const m: ChipMeasure = .{ .ctx = f, .width = frame_text_width };
    const words = pick_words(m, full, short, info.count, room);
    return watch_chip_node(f.arena, f.theme, words, fill, app);
}

// `unit` is spoken after a number's change; the chip doesn't draw it.
const ChipWords = struct { name: []const u8, mark: watch_text.Mark, unit: []const u8 = "" };

fn chip_words(a: std.mem.Allocator, info: watch_text.ChipInfo, short: bool) ChipWords {
    if (info.count > 1) {
        const name = if (short)
            std.fmt.allocPrint(a, "{d} watched", .{info.count}) catch ""
        else
            std.fmt.allocPrint(a, "{d} watched \u{00b7}", .{info.count}) catch "";
        if (short) return .{ .name = name, .mark = .{ .text = "", .tone = .muted } };
        if (info.present == 0) {
            return .{ .name = name, .mark = .{ .text = "none in this response", .tone = .muted } };
        }
        const none: watch_text.Mark = .{ .text = "none changed", .tone = .muted };
        if (info.changed == 0) return .{ .name = name, .mark = none };
        const moved = std.fmt.allocPrint(a, "{d} changed", .{info.changed}) catch "";
        return .{ .name = name, .mark = .{ .text = moved, .tone = .moved } };
    }
    var m = watch_text.mark_of(a, info.first_step);
    if (short) if (info.first_step) |st| if (st.change) |c| if (c.sign() != 0) {
        m.text = watch_text.compact_signed(a, c);
    };
    if (m.text.len == 0) if (info.first_step) |st| {
        m.text = st.entry.state.words(); // a send with no value says so, muted
    };
    const unit = watch_text.mark_unit(m, info.first_unit);
    return .{ .name = if (short) "" else info.first, .mark = m, .unit = unit };
}

// The full words when they fit the room left on the line; else, for one value that moved, the
// short ones ("+220k") when those fit; else the full words, which wrap to a line of their own.
fn pick_words(m: ChipMeasure, full: ChipWords, short: ChipWords, count: u8, room: f32) ChipWords {
    if (watch_chip_width(m, full) <= room) return full;
    const has_short = short.name.len == 0 and short.mark.tone != .muted and count == 1;
    if (has_short and watch_chip_width(m, short) <= room) return short;
    return full;
}

// Text measured as the chips draw it: the frame's metrics, or a test's stand-in.
const ChipMeasure = struct {
    ctx: ?*const anyopaque,
    width: *const fn (ctx: ?*const anyopaque, s: []const u8, o: zigui.TextOpts) f32,
};

fn frame_text_width(ctx: ?*const anyopaque, s: []const u8, o: zigui.TextOpts) f32 {
    const f: *const Frame = @ptrCast(@alignCast(ctx.?));
    return f.text_width(s, o);
}

const MARK_ICON: f32 = 14; // watch_ui.mark's arrow at size 14
const MARK_GAP: f32 = 2; // and the gap after it

// The watch chip's width, from the same parts watch_chip_node lays out: the padding, the eye,
// the name, the change (an arrow and figures in the mono face, or words), and the gaps between.
fn watch_chip_width(m: ChipMeasure, w: ChipWords) f32 {
    var width: f32 = 24 + CHIP_ICON; // the padding and the eye
    if (w.name.len > 0) {
        width += 6 + m.width(m.ctx, w.name, .{ .size = 14, .weight = .semi_bold });
    }
    if (w.mark.text.len > 0) {
        const figure_tone = w.mark.tone == .up or w.mark.tone == .down;
        const font = if (figure_tone) fonts.mono else "";
        width += 6 + m.width(m.ctx, w.mark.text, .{ .size = 14, .font_family = font });
        if (figure_tone) width += MARK_ICON + MARK_GAP;
    }
    return width;
}

// A status chip's width, as chip() lays it out: the padding, the icon and its gap, the text.
fn text_chip_w(f: *Frame, text: []const u8, icon: bool, strong: bool) f32 {
    var o: zigui.TextOpts = .{ .size = 14, .weight = if (is_cupertino) .normal else .medium };
    if (strong) o.weight = .semi_bold;
    const w = 24 + f.text_width(text, o);
    return if (icon) w + CHIP_ICON + 6 else w;
}

// "Watched values, amount.value +220,000.00", and no double space when the name is left out.
fn spoken_label(a: std.mem.Allocator, w: ChipWords) []const u8 {
    const lead = "Watched values";
    const sep: []const u8 = if (w.unit.len > 0) " " else "";
    const mark = std.fmt.allocPrint(a, "{s}{s}{s}", .{ w.mark.text, sep, w.unit }) catch w.mark.text;
    if (w.name.len == 0) return std.fmt.allocPrint(a, lead ++ ", {s}", .{mark}) catch lead;
    if (w.mark.text.len == 0) return std.fmt.allocPrint(a, lead ++ ", {s}", .{w.name}) catch lead;
    return std.fmt.allocPrint(a, lead ++ ", {s} {s}", .{ w.name, mark }) catch lead;
}

fn open_watch_sheet(app: *App) void {
    watch_sheet.open(app);
}

fn watch_chip_node(
    a: std.mem.Allocator,
    t: *const zigui.Theme,
    w: ChipWords,
    fill: zigui.Rgba,
    app: ?*App,
) *Node {
    const accent = color_maps.warn(t);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(a, zigui.icon(.eye, .{ .size = CHIP_ICON, .color = accent })) catch {};
    if (w.name.len > 0) kids.append(a, zigui.text(w.name, .{
        .size = 14,
        .weight = .semi_bold,
        .color = t.foreground,
    })) catch {};
    if (w.mark.text.len > 0) kids.append(a, watch_ui.mark(a, t, w.mark, 14)) catch {};
    const spoken = spoken_label(a, w);
    return zigui.row(.{
        .height = CHIP_H,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 12 },
        .radius = CHIP_RADIUS,
        .bg = zigui.mix(fill, accent, 0.08),
        .border = zigui.mix(fill, accent, 0.45),
        .border_width = 1,
        .shrink = 0,
        .grow = 1,
        .justify = .center,
        .on_click = if (app != null) zigui.on(App, open_watch_sheet) else null,
        .click_ctx = app,
        .semantics = if (zigui.semantics.building())
            &.{ .label = spoken, .role = .button }
        else
            null,
        .name = "watch-chip",
    }, kids.items);
}

// The checks' outcome beside the status, in green or red, opening the Tests section.
fn tests_chip(f: *Frame, app: *App, resp: *const model.ResponseRecord, fill: zigui.Rgba) *Node {
    const t = f.theme;
    std.debug.assert(resp.tests.len > 0);
    const c = tests_view.count(resp.tests);
    const ok = c.fail == 0;
    // Every check skipped is no pass: it reads muted, not green.
    const color = if (!ok) t.destructive else if (c.pass == 0) t.muted_foreground else t.success;
    const label = if (ok)
        std.fmt.allocPrint(f.arena, "{d}/{d}", .{ c.pass, c.pass + c.skip }) catch ""
    else
        std.fmt.allocPrint(f.arena, "{d} failed", .{c.fail}) catch "";
    const tint = zigui.mix(fill, color, 0.14);
    const spoken: ?*const zigui.Semantics =
        if (zigui.semantics.building()) &.{ .label = tests_spoken(f.arena, c) } else null;
    return zigui.row(.{
        .height = CHIP_H,
        .cross = .center,
        .gap = .{ .px = 5 },
        .pad = .{ .px = 10 },
        .radius = CHIP_RADIUS,
        .bg = tint,
        .shrink = 0,
        .grow = 1,
        .justify = .center,
        .on_click = zigui.on(App, show_tests),
        .click_ctx = app,
        .semantics = spoken,
    }, &.{
        zigui.icon(if (ok) .check_circle else .close_circle, .{ .size = CHIP_ICON, .color = color }),
        zigui.text(label, .{ .size = 14, .weight = .semi_bold, .color = color }),
    });
}

// The chip shows a fraction or a count; a screen reader gets the sentence it stands for.
fn tests_spoken(a: std.mem.Allocator, c: tests_view.Counts) []const u8 {
    std.debug.assert(c.total() > 0);
    const plain = "Tests";
    const ran = c.pass + c.skip;
    std.debug.assert(ran + c.fail == c.total());
    if (c.fail > 0) return std.fmt.allocPrint(a, "Tests, {d} failed", .{c.fail}) catch plain;
    if (c.pass == 0) {
        return std.fmt.allocPrint(a, "Tests, none run, {d} skipped", .{c.skip}) catch plain;
    }
    if (c.skip == 0) {
        return std.fmt.allocPrint(a, "Tests, {d} of {d} passed", .{ c.pass, ran }) catch plain;
    }
    const words = "Tests, {d} of {d} passed, {d} skipped";
    return std.fmt.allocPrint(a, words, .{ c.pass, ran, c.skip }) catch plain;
}

fn show_tests(app: *App) void {
    app.response_section = .tests;
}

// The chips: iOS capsules, or M3 assist chips (32dp, an 8dp corner, a 1dp outline, an 18dp
// icon and a 14sp medium label). The section tabs: iOS's segmented control, or M3's fixed
// primary tabs (48dp, equal widths, a 14sp medium label over a 3dp indicator its width).
const is_cupertino = builtin.os.tag == .ios;
const CHIP_H: f32 = 32;
const CHIP_RADIUS: f32 = if (is_cupertino) CHIP_H / 2 else 8;
const CHIP_ICON: f32 = if (is_cupertino) 14 else 18;
const CHIP_OUTLINE: f32 = if (is_cupertino) 0 else 1;
const TAB_H: f32 = 48;
const TAB_INDICATOR: f32 = 3;

fn chip(f: *Frame, ic: ?zigui.Icon, s: []const u8, fg: zigui.Rgba, bg: zigui.Rgba, strong: bool) *Node {
    std.debug.assert(s.len > 0);
    std.debug.assert(bg.a >= 0);
    var kids: [2]*Node = undefined;
    var n: usize = 0;
    if (ic) |i| {
        kids[n] = zigui.icon(i, .{ .size = CHIP_ICON, .color = f.theme.muted_foreground });
        n += 1;
    }
    const plain_weight = if (is_cupertino) .normal else .medium;
    kids[n] = zigui.text(s, .{ .size = 14, .weight = if (strong) .semi_bold else plain_weight, .color = fg });
    n += 1;
    return zigui.row(.{
        .height = CHIP_H,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 12 },
        .radius = CHIP_RADIUS,
        .bg = bg,
        .border = if (strong) bg else f.theme.border,
        .border_width = CHIP_OUTLINE,
        .shrink = 0,
        .grow = 1,
        .justify = .center,
    }, f.arena.dupe(*Node, kids[0..n]) catch &.{});
}

// iOS: the native segmented control over the sections.
var ios_tabs: zigui.cupertino.SegmentedState = .{};

fn ios_select(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (index < shown_sections.len) app.response_section = shown_sections[index];
}

fn mobile_tabs(f: *Frame, app: *App) *Node {
    if (builtin.os.tag == .ios) {
        var segs: [mobile_rsections_tests.len]zigui.cupertino.Segment = undefined;
        // A section the phone does not offer (Tests with none run) reads as Body.
        var selected: ?usize = null;
        for (shown_sections, 0..) |s, i| {
            segs[i] = .{ .label = s.label() };
            if (app.response_section == s) selected = i;
        }
        if (selected == null) app.response_section = .body;
        return zigui.col(.{ .pad = .{ .px = 16 } }, &.{zigui.cupertino.segmented(f, .{
            .state = &ios_tabs,
            .items = segs[0..shown_sections.len],
            .selected = selected orelse 0,
            .on_select = ios_select,
            .ctx = app,
        })});
    }
    var kids: std.ArrayList(*Node) = .empty;
    var any = false;
    for (shown_sections) |s| any = any or app.response_section == s;
    if (!any) app.response_section = .body;
    for (shown_sections, 0..) |s, i| {
        const p = f.arena.create(RPick) catch continue;
        p.* = .{ .app = app, .section = s };
        const active = app.response_section == s;
        kids.append(f.arena, section_tab(f.theme, s.label(), i, active, p)) catch {};
    }
    return section_tabs(f.theme, kids.toOwnedSlice(f.arena) catch &.{});
}

fn section_tab(
    t: *const zigui.Theme,
    label: []const u8,
    index: usize,
    active: bool,
    p: *RPick,
) *Node {
    std.debug.assert(label.len > 0);
    std.debug.assert(index < mobile_rsections_tests.len);
    const fg = if (active) t.primary else t.muted_foreground;
    // The label over its indicator, the pair as wide as the label, centered in its tab.
    const marked = zigui.col(.{ .height = TAB_H }, &.{
        zigui.col(.{ .grow = 1, .justify = .center }, &.{
            zigui.text(label, .{ .size = 14, .weight = .medium, .color = fg }),
        }),
        zigui.col(.{
            .height = TAB_INDICATOR,
            .radii = .{ TAB_INDICATOR, TAB_INDICATOR, 0, 0 }, // M3: the top corners only
            .bg = if (active) t.primary else t.background,
        }, &.{}),
    });
    return zigui.row(.{
        .grow = 1,
        .basis = 0,
        .height = TAB_H,
        .justify = .center,
        .on_click = select_rsection,
        .click_ctx = p,
        .semantics = &.{
            .role = .tab,
            .key = @as(u64, index) + 1,
            .key_derived = true,
            .flags = .{ .selected = active },
        },
    }, &.{marked});
}

fn section_tabs(t: *const zigui.Theme, cells: []const *Node) *Node {
    std.debug.assert(cells.len > 0);
    std.debug.assert(cells.len <= mobile_rsections_tests.len);
    return zigui.col(.{ .shrink = 0 }, &.{ // fixed chrome: never squeezed by the section
        zigui.row(.{ .semantics = &.{ .role = .tab_bar, .merge = false } }, cells),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

// Whether the Body section shows the body as text (what find searches): every body but a
// failed send's (an error note) and an image's (the picture, or a note on Raw).
pub fn body_searchable(app: *App, resp: *const model.ResponseRecord) bool {
    if (resp.status_code == 0) return false;
    if (resp.body_text.len == 0) return false; // the "No body" note, nothing to find
    const label = app.response_body_type orelse body_type.current(resp);
    return !std.mem.eql(u8, label, "Image");
}

// Body sub-tab: Preview renders the image, or re-indented + highlighted JSON/XML; Raw (and any
// format without a preview renderer) shows the plain body text.
fn body_content(f: *Frame, app: *App, resp: *const model.ResponseRecord) *Node {
    const label = app.response_body_type orelse body_type.current(resp);
    const is_image = std.mem.eql(u8, label, "Image");
    const is_json = std.mem.eql(u8, label, "JSON");
    const is_xml = std.mem.eql(u8, label, "XML");
    const is_html = std.mem.eql(u8, label, "HTML");
    const previewing = body_type.has_preview(label) and app.response_view == .preview;

    // A phone says an empty body is empty (a 204, a HEAD), not an editor holding line 1.
    if (touch_list.is_touch and resp.body_text.len == 0 and !is_image)
        return touch_list.note(f, "No body", "The response came back without one.");
    if (is_image) {
        if (app.editors.resp_image == null) return no_image_note(); // forced Image on a non-image body
        if (previewing) return image_view.view(f, app);
        return binary_note(f, resp); // Raw of an image = binary, show a note not the bytes
    }
    // HTML is highlighted but not re-indented: void elements (<br>, <img>) break a strict
    // re-indenter, so pass is_json/is_xml=false and keep the raw bytes.
    app.editors.apply_resp_view(resp, is_json, is_xml, previewing);
    const spans: ?ta.SpanFn = if (previewing and is_json)
        app.editors.highlight(.resp, .json, f.theme)
    else if (previewing and (is_xml or is_html))
        app.editors.highlight(.resp, .xml, f.theme)
    else
        null;
    if (is_html) return html_view.view(f, app, spans);
    // JSON Preview soft-wraps like a code editor and stays click-to-assert: clicking a value
    // appends `res.body.<path> == value`.
    return body_view.view(f, app, spans, previewing and is_json);
}

fn binary_note(f: *Frame, resp: *const model.ResponseRecord) *Node {
    const size = std.fmt.allocPrint(f.arena, "Binary image data, {d} bytes.", .{resp.size_bytes}) catch "Binary image data.";
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .gap = .{ .px = 4 } }, &.{
        zigui.text(size, .{ .size = 13, .muted = true }),
        zigui.text("Switch to Preview to view the image.", .{ .size = 12, .muted = true }),
    });
}

fn no_image_note() *Node {
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center }, &.{
        zigui.text("No image data in response.", .{ .size = 13, .muted = true }),
    });
}

fn placeholder(f: *Frame, protocol: model.Protocol) *Node {
    const streaming = protocol.streaming();
    const hint = if (protocol == .websocket) "Hit Connect to open the WebSocket." else if (streaming) "Hit Connect to start the event stream." else "Hit Send to make a request.";
    return zigui.col(.{ .grow = 1, .bg = f.theme.background, .cross = .center, .justify = .center, .gap = .{ .px = 4 }, .pad = .{ .px = 16 } }, &.{
        zigui.text(if (streaming) "Not connected." else "No response yet.", .{ .size = 13, .muted = true }),
        zigui.text(hint, .{ .size = 12, .muted = true }),
    });
}

// A transport/build failure surface: the request never reached a response, so show the reason (and
// the URL it tried) plainly, not as a fake body. Fed by send.zig's error_record: status_text is
// "Request failed: <reason>" and body_text is "<reason>\nURL: <url>".
fn error_view(f: *Frame, resp: *const model.ResponseRecord) *Node {
    const t = f.theme;
    const accent = t.destructive;
    const prefix = "Request failed: ";
    const reason = if (std.mem.startsWith(u8, resp.status_text, prefix)) resp.status_text[prefix.len..] else resp.status_text;
    const url = if (std.mem.indexOf(u8, resp.body_text, "URL: ")) |i|
        std.mem.trimEnd(u8, resp.body_text[i + 5 ..], " \r\n\t")
    else
        "";
    const hint = error_hint(reason);

    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.icon(.warning, .{ .size = 34, .color = accent })) catch {};
    kids.append(f.arena, zigui.text("Request failed", .{ .size = 16, .weight = .semi_bold })) catch {};
    if (reason.len > 0) kids.append(f.arena, zigui.text(reason, .{ .size = 13, .weight = .medium, .color = accent })) catch {};
    if (hint.len > 0) kids.append(f.arena, zigui.col(.{ .max_width = 420, .cross = .center }, &.{
        zigui.text(hint, .{ .size = 12, .muted = true }),
    })) catch {};
    if (url.len > 0) kids.append(f.arena, zigui.col(.{ .max_width = 520, .cross = .center }, &.{
        zigui.text(url, .{ .size = 12, .color = t.muted_foreground, .font_family = fonts.mono }),
    })) catch {};

    return zigui.col(.{ .grow = 1, .bg = t.background, .cross = .center, .justify = .center, .gap = .{ .px = 8 }, .pad = .{ .px = 40 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

// A plain-language nudge for the common failures, keyed off the Zig error name. "" = no hint.
pub fn error_hint(reason: []const u8) []const u8 {
    const has = struct {
        fn f(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.f;
    // A failed lookup first: offline it is UnknownHostName, which the invalid-host check below
    // would otherwise catch by its "HostName".
    if (has(reason, "NameServer") or has(reason, "UnknownHost") or has(reason, "TemporaryName") or
        has(reason, "NameResolution") or has(reason, "DetectingNetworkConfiguration") or has(reason, "NoAddress"))
        return "Couldn't find the host. Check the domain and that you're online.";
    if (has(reason, "HostUnreachable"))
        return "Couldn't reach the host. Check that you're online and the address is right.";
    if (has(reason, "Network"))
        return "Couldn't reach the network. Check that you're online.";
    if (has(reason, "InvalidHostName") or has(reason, "MissingHost") or has(reason, "NameTooLong"))
        return "The host is empty or invalid. Check the URL and any {{variables}} it uses.";
    if (has(reason, "UnsupportedScheme") or has(reason, "UnexpectedCharacter") or has(reason, "InvalidFormat") or has(reason, "InvalidPort"))
        return "The URL isn't valid. Check its scheme, port and any {{variables}} it uses.";
    if (has(reason, "LineBreakInHead"))
        return "A header or the URL holds a line break, often a {{variable}} ending in a newline.";
    if (has(reason, "Refused"))
        return "Nothing is listening at that host and port.";
    if (has(reason, "Timeout") or has(reason, "Timed"))
        return "The request took too long. Adjust the timeout in Settings > Network.";
    if (has(reason, "Tls") or has(reason, "Certificate") or has(reason, "Handshake"))
        return "The TLS handshake failed. Check the certificate, host, or protocol.";
    return "";
}

test "the phone's response tabs are tabs in a tab bar, the shown section selected" {
    var l = zigui.testing.Layout.init(std.testing.allocator, 400, 100);
    defer l.deinit();
    l.begin(null);
    var picks: [2]RPick = undefined;
    try l.layout(section_tabs(l.fc.theme, &.{
        section_tab(l.fc.theme, "Body", 0, false, &picks[0]),
        section_tab(l.fc.theme, "Headers", 1, true, &picks[1]),
    }));
    _ = try l.collect_semantics();
    const s = l.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 3), s.count);
    try std.testing.expect(s.elements[0].role == .tab_bar);
    try std.testing.expect(s.elements[1].role == .tab);
    try std.testing.expectEqualStrings("Body", s.string(s.elements[1].label));
    try std.testing.expect(!s.elements[1].flags.selected);
    try std.testing.expect(s.elements[2].role == .tab);
    try std.testing.expectEqual(@as(u16, 0), s.elements[2].parent);
    try std.testing.expect(s.elements[2].flags.selected);
}

// The layout test's own text width (0.55 of the size per byte), to compare with what it lays out.
fn approx_width(_: ?*const anyopaque, s: []const u8, o: zigui.TextOpts) f32 {
    return @as(f32, @floatFromInt(s.len)) * o.size * 0.55;
}

test "the watch chip's width is the width the row lays it out at" {
    const m: ChipMeasure = .{ .ctx = null, .width = approx_width };
    const cases = [_]ChipWords{
        .{ .name = "amount.value", .mark = .{ .text = "-400,000.00", .tone = .down } },
        .{ .name = "", .mark = .{ .text = "-400k", .tone = .down } },
        .{ .name = "5 watched \u{00b7}", .mark = .{ .text = "1 changed", .tone = .moved } },
        .{ .name = "status", .mark = .{ .text = "same", .tone = .muted } },
    };
    for (cases) |w| {
        var l = zigui.testing.Layout.init(std.testing.allocator, 1000, 100);
        defer l.deinit();
        l.begin(null);
        const t = l.fc.theme;
        // In a column it keeps its natural width (in the row it grows into the spare room).
        const chip_n = watch_chip_node(l.fc.arena, t, w, t.background, null);
        try l.layout(zigui.col(.{ .cross = .flex_start }, &.{chip_n}));
        const r = try l.get("watch-chip");
        // The layout test sizes icons at zero; the app draws the eye and the arrow at theirs.
        const arrow = w.mark.tone == .up or w.mark.tone == .down;
        const icons = CHIP_ICON + if (arrow) MARK_ICON else 0;
        try std.testing.expectApproxEqAbs(watch_chip_width(m, w) - icons, r.w, 1);
    }
}

test "a short chip is picked only when the full one doesn't fit and the short one does" {
    const m: ChipMeasure = .{ .ctx = null, .width = approx_width };
    const down: watch_text.Mark = .{ .text = "-400,000.00", .tone = .down };
    const full: ChipWords = .{ .name = "amount.value", .mark = down };
    const short: ChipWords = .{ .name = "", .mark = .{ .text = "-400k", .tone = .down } };
    const fw = watch_chip_width(m, full);
    const sw = watch_chip_width(m, short);
    try std.testing.expectEqualStrings("amount.value", pick_words(m, full, short, 1, fw).name);
    try std.testing.expectEqualStrings("", pick_words(m, full, short, 1, fw - 1).name);
    // No room for the short one either: the full words, on a line of their own.
    try std.testing.expectEqualStrings("amount.value", pick_words(m, full, short, 1, sw - 1).name);
}

test "the chip's spoken label has no double space" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const short: ChipWords = .{ .name = "", .mark = .{ .text = "-400k", .tone = .down } };
    try std.testing.expectEqualStrings("Watched values, -400k", spoken_label(a, short));
    const temp: ChipWords = .{ .name = "temperature", .mark = .{ .text = "-0.4", .tone = .down }, .unit = "\u{b0}C" };
    try std.testing.expectEqualStrings("Watched values, temperature -0.4 \u{b0}C", spoken_label(a, temp));
}

test "the chips' row has the same margin on the left as on the right" {
    var l = zigui.testing.Layout.init(std.testing.allocator, 390, 200);
    defer l.deinit();
    l.begin(null);
    const c = [_]*Node{
        zigui.row(.{ .height = 32, .width = 80, .grow = 1, .name = "c" }, &.{}),
        zigui.row(.{ .height = 32, .width = 70, .grow = 1, .name = "c" }, &.{}),
        zigui.row(.{ .height = 32, .width = 70, .grow = 1, .name = "c" }, &.{}),
    };
    try l.layout(chip_row(&c));
    const row = try l.get("resp-chips");
    var first: ?zigui.testing.Rect = null;
    var last: zigui.testing.Rect = undefined;
    for (l.rects.items) |r| if (std.mem.eql(u8, r.name, "c")) {
        if (first == null) first = r;
        last = r;
    };
    const lead = first.?.x - row.x;
    const trail = row.x + row.w - (last.x + last.w);
    try std.testing.expectApproxEqAbs(lead, trail, 0.5);
    try std.testing.expectEqual(@as(f32, 16), lead);
}

test "the tests chip is spoken as a sentence in each state it shows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eq = std.testing.expectEqualStrings;
    try eq("Tests, 1 of 1 passed", tests_spoken(a, .{ .pass = 1 }));
    try eq("Tests, 2 of 5 passed, 3 skipped", tests_spoken(a, .{ .pass = 2, .skip = 3 }));
    try eq("Tests, none run, 4 skipped", tests_spoken(a, .{ .skip = 4 }));
    try eq("Tests, 2 failed", tests_spoken(a, .{ .pass = 1, .fail = 2, .skip = 1 }));
    try eq("Tests, 3 failed", tests_spoken(a, .{ .fail = 3 }));
    try eq("Tests, 1 failed", tests_spoken(a, .{ .pass = 3, .fail = 1 }));
}

test "a lookup that fails offline is not blamed on the URL" {
    const t = std.testing;
    try t.expectEqualStrings("Couldn't find the host. Check the domain and that you're online.", error_hint("UnknownHostName"));
    try t.expectEqualStrings("Couldn't find the host. Check the domain and that you're online.", error_hint("NameServerFailure"));
    try t.expectEqualStrings("Couldn't reach the network. Check that you're online.", error_hint("NetworkDown"));
    try t.expectEqualStrings("A header or the URL holds a line break, often a {{variable}} ending in a newline.", error_hint("LineBreakInHead"));
    try t.expectEqualStrings("Couldn't reach the network. Check that you're online.", error_hint("NetworkUnreachable"));
    try t.expectEqualStrings("Couldn't reach the host. Check that you're online and the address is right.", error_hint("HostUnreachable"));
    try t.expectEqualStrings("Couldn't find the host. Check the domain and that you're online.", error_hint("NoAddressReturned"));
    try t.expectEqualStrings("The host is empty or invalid. Check the URL and any {{variables}} it uses.", error_hint("MissingHost"));
    try t.expectEqualStrings("The URL isn't valid. Check its scheme, port and any {{variables}} it uses.", error_hint("UnsupportedScheme"));
    try t.expectEqualStrings("The host is empty or invalid. Check the URL and any {{variables}} it uses.", error_hint("InvalidHostName"));
    try t.expectEqualStrings("Nothing is listening at that host and port.", error_hint("ConnectionRefused"));
}
