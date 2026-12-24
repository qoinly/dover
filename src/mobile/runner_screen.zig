const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Rgba = zigui.Rgba;
const App = @import("../app.zig").App;
const collection_run = @import("../net/collection_run.zig");
const fonts = @import("../core/theme/fonts.zig");
const color_maps = @import("../core/theme/color_maps.zig");
const button = @import("../core/widget/button.zig").button;
const runner = @import("../modules/runner/runner.zig");
const v = @import("../modules/runner/view.zig");
const haptic = @import("haptic.zig");

// The Runner on a phone, in the platform's own list idiom: the options and recent runs, then
// a run's results as lists by folder, then one request's timing, checks and response on a
// page of its own. On one pane they push on the phone's stack; on two they take turns in the
// sheet, with a way back.

const RunState = collection_run.RunState;
const State = runner.State;
const list = zigui.adaptive;
const is_ios = builtin.os.tag == .ios;

const DATA_HELP = "A CSV file, or a JSON array of objects. The set runs once per row, and each column or key is a variable for that pass.";
const BAIL_HELP = "Ends the run when a request fails or one of its checks does.";

fn gap(h: f32) *Node {
    return zigui.col(.{ .height = h, .shrink = 0 }, &.{});
}

// `content` with `w` of room on each side and none above or below.
fn sides(w: f32, content: *Node) *Node {
    return zigui.row(.{}, &.{
        zigui.col(.{ .width = w, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{content}),
        zigui.col(.{ .width = w, .shrink = 0 }, &.{}),
    });
}

fn fade(c: Rgba, a: f32) Rgba {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
}

// The value beside its stepper: iOS's own stepper, held to repeat; elsewhere two round buttons.
fn stepper(
    f: *Frame,
    app: *App,
    state: *zigui.cupertino.StepperState,
    name: []const u8,
    value: []const u8,
    can_dec: bool,
    can_inc: bool,
    comptime dec: fn (*App) void,
    comptime inc: fn (*App) void,
) *Node {
    const t = f.theme;
    const shown = zigui.text(value, .{ .size = if (is_ios) 17 else 14, .font_family = fonts.mono, .color = t.muted_foreground });
    if (comptime is_ios) return zigui.row(.{ .cross = .center, .gap = .{ .px = 10 }, .shrink = 0 }, &.{
        zigui.col(.{ .semantics = &.{ .hidden = true } }, &.{shown}),
        zigui.cupertino.stepper(f, .{
            .label = name,
            .value = value,
            .state = state,
            .can_dec = can_dec,
            .can_inc = can_inc,
            .on_dec = zigui.on(App, haptic.Select(App, dec)),
            .on_inc = zigui.on(App, haptic.Select(App, inc)),
            .ctx = app,
        }),
    });
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 6 }, .shrink = 0 }, &.{
        round_button(f, app, .minus, "Less", can_dec, dec),
        zigui.row(.{ .min_width = 56, .justify = .center }, &.{shown}),
        round_button(f, app, .plus, "More", can_inc, inc),
    });
}

fn round_button(f: *Frame, app: *App, icon: zigui.Icon, words: []const u8, enabled: bool, comptime on: fn (*App) void) *Node {
    const t = f.theme;
    return zigui.col(.{
        .semantics = &.{ .role = .button, .label = words, .flags = .{ .disabled = !enabled } },
        .width = 40,
        .height = 40,
        .radius = 20,
        .cross = .center,
        .justify = .center,
        .border = t.border,
        .border_width = 1,
        .on_click = if (enabled) zigui.on(App, haptic.Select(App, on)) else null,
        .click_ctx = app,
    }, &.{zigui.icon(icon, .{ .size = 18, .color = if (enabled) t.foreground else t.muted_foreground })});
}

fn dot(color: Rgba) *Node {
    return zigui.col(.{ .width = 28, .height = 28, .cross = .center, .justify = .center }, &.{
        zigui.col(.{ .width = 10, .height = 10, .radius = 5, .bg = color }, &.{}),
    });
}

fn ran_before(app: *App, id: []const u8) bool {
    for (0..app.run_count()) |k| {
        if (app.run_at(k)) |rs| if (std.mem.eql(u8, rs.target_id, id)) return true;
    }
    return false;
}

// The options, the button that runs, and the recent runs.
pub fn options_page(f: *Frame, app: *App, inset: f32) *Node {
    const t = f.theme;
    const st = &app.runner;
    const id = st.target_id();
    const name = runner.target_name(f.arena, app, id);
    const folder = runner.target_is_folder(app, id);
    const p = v.preview(f.arena, app, id);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, gap(inset)) catch {};

    const count = if (p) |pv| v.request_count(f.arena, pv) else "Gone";
    const sub = if (name) |n| (if (folder) std.fmt.allocPrint(f.arena, "{s}, {s}", .{ v.parent_part(n), count }) catch count else count) else count;
    kids.append(f.arena, list.list_section(.{ .header = if (folder) "Folder" else "Collection", .first = true }, &.{
        list.list_tile(.{
            .title = if (name) |n| v.last_part(n) else "Gone",
            .subtitle = sub,
            .icon = if (folder) .folder else .database,
            .icon_color = color_maps.hue(t, .blue),
        }),
    })) catch {};

    const rows = st.data_rows();
    const top = runner.DELAYS[runner.DELAYS.len - 1];
    var opts: std.ArrayList(*Node) = .empty;
    if (rows > 0) {
        const value = std.fmt.allocPrint(f.arena, "{d}, one per row", .{rows}) catch "";
        opts.append(f.arena, list.list_tile(.{ .title = "Iterations", .value = value })) catch {};
    } else {
        const value = std.fmt.allocPrint(f.arena, "{d}", .{st.iterations}) catch "";
        opts.append(f.arena, list.list_tile(.{ .title = "Iterations", .trailing = stepper(
            f,
            app,
            &st.iter_stepper,
            "Iterations",
            value,
            st.iterations > 1,
            st.iterations < runner.ITERATIONS_MAX,
            runner.iterations_dec,
            runner.iterations_inc,
        ) })) catch {};
    }
    opts.append(f.arena, list.list_tile(.{
        .title = "Data file",
        .value = if (rows > 0) st.data_file_name() else "None",
        .navigates = true,
        .on_click = zigui.on(App, runner.choose_data),
        .ctx = app,
    })) catch {};
    if (rows > 0) opts.append(f.arena, list.list_tile(.{
        .title = "Remove Data File",
        .on_click = zigui.on(App, runner.clear_data),
        .ctx = app,
    })) catch {};
    opts.append(f.arena, list.list_tile(.{ .title = "Delay", .trailing = stepper(
        f,
        app,
        &st.delay_stepper,
        "Delay",
        std.fmt.allocPrint(f.arena, "{d} ms", .{st.delay_ms}) catch "",
        st.delay_ms > 0,
        st.delay_ms < top,
        runner.delay_dec,
        runner.delay_inc,
    ) })) catch {};
    opts.append(f.arena, list.list_tile(.{
        .title = "Stop at the first failure",
        .summary = BAIL_HELP,
        .switch_state = &st.bail_switch,
        .switch_on = st.bail,
        .on_click = zigui.on(App, haptic.Select(App, runner.toggle_bail)),
        .ctx = app,
    })) catch {};
    kids.append(f.arena, list.list_section(.{ .header = "Options", .divider_inset = 20 }, opts.toOwnedSlice(f.arena) catch &.{})) catch {};
    kids.append(f.arena, list.section_note(DATA_HELP)) catch {};

    const going = runner.going(app);
    const label = if (going) "Show Run" else if (ran_before(app, id)) "Run Again" else if (folder) "Run Folder" else "Run Collection";
    kids.append(f.arena, zigui.col(.{ .pad = .{ .px = 20 } }, &.{
        gap(8),
        button(label, .{
            .variant = if (going) .secondary else .default,
            .size = .lg,
            .fill = true,
            .disabled = name == null and !going,
            .on_click = if (going) zigui.on(App, runner.show_results) else zigui.on(App, runner.run),
            .ctx = app,
        }),
    })) catch {};

    const n = @min(app.run_count(), runner.MAX_RUNS);
    if (n > 0) {
        var runs: std.ArrayList(*Node) = .empty;
        for (0..n) |k| {
            const rs = app.run_at(k) orelse continue;
            const o = v.outcome(f.arena, t, rs.snapshot());
            st.runs[k] = .{ .app = app, .index = k };
            runs.append(f.arena, list.list_tile(.{
                .title = if (rs.coll_name.len > 0) v.last_part(rs.coll_name) else "Run",
                .subtitle = std.fmt.allocPrint(f.arena, "{s}, {s}", .{ v.clock(f.arena, rs.started_ms), o.word }) catch o.word,
                .leading = dot(o.color),
                .navigates = true,
                .on_click = runner.view_run,
                .ctx = &st.runs[k],
            })) catch {};
        }
        kids.append(f.arena, list.list_section(.{ .header = "Recent runs" }, runs.toOwnedSlice(f.arena) catch &.{})) catch {};
    }
    kids.append(f.arena, gap(40)) catch {};
    return zigui.col(.{ .grow = 1, .bg = list.list_background() }, &.{
        zigui.scroll(&st.options_scroll, .{ .grow = 1 }, zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{})),
    });
}

// The results page's bar: its title, its status under it, and Export once the run is done.
pub fn results_title(app: *App) []const u8 {
    const rs = app.shown_run() orelse return runner.TITLE;
    return if (rs.coll_name.len > 0) v.last_part(rs.coll_name) else runner.TITLE;
}

pub fn results_subtitle(f: *Frame, app: *App) []const u8 {
    const rs = app.shown_run() orelse return "";
    return v.status_line(f.arena, rs, rs.snapshot());
}

pub fn results_actions(f: *Frame, app: *App) []const list.BarAction {
    const rs = app.shown_run() orelse return &.{};
    if (!rs.snapshot().done) return &.{};
    const out = f.arena.alloc(list.BarAction, 1) catch return &.{};
    out[0] = .{ .icon = .share, .label = "Export Report", .on_click = zigui.on(App, runner.export_report), .ctx = app };
    return out;
}

fn select_filter(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx orelse return));
    const st = &app.runner;
    if (index < st.shown_filters_len) st.filter = st.shown_filters[index];
    haptic.select();
}

fn stat_tile(f: *Frame, label: []const u8, value: []const u8, live: bool, color: Rgba) *Node {
    const t = f.theme;
    return list.list_tile(.{
        .title = label,
        .trailing = zigui.text(value, .{
            .size = if (is_ios) 17 else 14,
            .weight = .medium,
            .font_family = fonts.mono,
            .color = if (live) color else t.muted_foreground,
        }),
    });
}

fn keep(f: *Frame, sem: zigui.semantics.Semantics) ?*const zigui.semantics.Semantics {
    const p = f.arena.create(zigui.semantics.Semantics) catch return null;
    p.* = sem;
    return p;
}

fn row_tile(f: *Frame, app: *App, st: *State, row: v.Row) *Node {
    const t = f.theme;
    const r = row.r;
    const hue = v.status_hue(t, r);
    const sub = if (r.protocol_skipped)
        "Skipped: stream"
    else if (r.err != null)
        std.fmt.allocPrint(f.arena, "{s}, no answer", .{v.method_label(row.protocol, row.method)}) catch ""
    else
        std.fmt.allocPrint(f.arena, "{s}, {s}", .{ v.method_label(row.protocol, row.method), v.fmt_ms(f.arena, r.duration_ms) }) catch "";
    const tc = r.test_counts();
    var marks: std.ArrayList(*Node) = .empty;
    marks.append(f.arena, zigui.text(v.status_label(f.arena, r), .{
        .size = 14,
        .weight = .semi_bold,
        .font_family = fonts.mono,
        .color = hue,
    })) catch {};
    if (r.err == null and tc.ran > 0) marks.append(f.arena, zigui.icon(
        if (tc.failed > 0) .close_circle else .check_circle,
        .{ .size = 16, .color = if (tc.failed > 0) t.destructive else t.success },
    )) catch {};
    const openable = !r.protocol_skipped and row.index < runner.SLOT_MAX;
    if (openable) {
        st.rows[row.index] = .{ .app = app, .index = row.index };
        marks.append(f.arena, zigui.icon(.chevron_right, .{ .size = 14, .color = t.muted_foreground })) catch {};
    }
    const ctx: ?*anyopaque = if (openable) &st.rows[row.index] else null;
    const tile = list.list_tile(.{
        .title = row.name,
        .subtitle = sub,
        .trailing = zigui.row(.{ .cross = .center, .gap = .{ .px = 6 } }, marks.toOwnedSlice(f.arena) catch &.{}),
        .on_click = if (openable) runner.view_row else null,
        .ctx = ctx,
    });
    // Read as the request's name, with its status and time as the value.
    const sem: zigui.semantics.Semantics = .{
        .role = .button,
        .label = row.name,
        .value = std.fmt.allocPrint(f.arena, "{s}, {s}", .{ v.status_label(f.arena, r), sub }) catch sub,
        .merge = false,
    };
    return zigui.col(.{
        .on_click = if (openable) runner.view_row else null,
        .click_ctx = ctx,
        .semantics = keep(f, sem),
    }, &.{zigui.col(.{ .semantics = &.{ .hidden = true } }, &.{tile})});
}

// The run shown: its summary, a filter, and a list per folder; Stop or Run again at the foot.
// `own_status`: no page bar says how the run goes (the sheet of two panes), so the page does.
pub fn results_page(f: *Frame, app: *App, inset: f32, bottom: f32, own_status: bool) *Node {
    const t = f.theme;
    const st = &app.runner;
    const rs = app.shown_run() orelse return options_page(f, app, inset);
    st.follow(rs);
    const s = rs.snapshot();
    if (!s.done) zigui.request_redraw_after(0.1);
    const c = v.counts(s);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, gap(inset)) catch {};

    var top: std.ArrayList(*Node) = .empty;
    top.append(f.arena, gap(8)) catch {};
    if (own_status) top.append(f.arena, zigui.text(v.status_line(f.arena, rs, s), .{
        .size = if (is_ios) 15 else 14,
        .color = t.muted_foreground,
    })) catch {};
    top.append(f.arena, zigui.progress(v.progress(s), 4)) catch {};
    kids.append(f.arena, sides(20, zigui.col(.{ .gap = .{ .px = 10 } }, top.toOwnedSlice(f.arena) catch &.{}))) catch {};
    const num = struct {
        fn of(a: std.mem.Allocator, n: u32) []const u8 {
            return std.fmt.allocPrint(a, "{d}", .{n}) catch "";
        }
    }.of;
    kids.append(f.arena, list.list_section(.{ .header = "Summary", .divider_inset = 20 }, &.{
        stat_tile(f, "Passed", num(f.arena, c.passed), c.passed > 0, t.success),
        stat_tile(f, "Failed", num(f.arena, c.failed), c.failed > 0, t.destructive),
        stat_tile(f, "No checks", num(f.arena, c.no_checks), c.no_checks > 0, t.foreground),
        stat_tile(f, "Skipped", num(f.arena, c.skipped), c.skipped > 0, t.foreground),
        stat_tile(f, "Average time", if (s.avg_ms > 0) v.fmt_ms(f.arena, s.avg_ms) else "-", s.avg_ms > 0, t.foreground),
    })) catch {};

    // A segment for each kind of outcome the run has; one kind leaves nothing to filter.
    var buf: [5]runner.Filter = undefined;
    const shown_filters = v.present_filters(c, &buf);
    if (std.mem.indexOfScalar(runner.Filter, shown_filters, st.filter) == null) st.filter = .all;
    st.shown_filters_len = 0;
    if (shown_filters.len > 2) {
        @memcpy(st.shown_filters[0..shown_filters.len], shown_filters);
        st.shown_filters_len = shown_filters.len;
        var segs: [5]zigui.adaptive.Segment = undefined;
        var selected: usize = 0;
        for (shown_filters, 0..) |flt, k| {
            segs[k] = .{ .label = v.filter_label(flt) };
            if (flt == st.filter) selected = k;
        }
        kids.append(f.arena, zigui.col(.{ .pad = .{ .px = 16 } }, &.{
            gap(6),
            list.segmented(f, .{
                .state = &st.segments,
                .items = segs[0..shown_filters.len],
                .selected = selected,
                .on_select = select_filter,
                .ctx = app,
            }),
        })) catch {};
    }

    // One section per folder, and per pass when it ran more than once.
    const all = v.rows(f.arena, rs);
    var group: std.ArrayList(*Node) = .empty;
    var head: []const u8 = "";
    var key_iter: ?u32 = null;
    var key_folder: []const u8 = "";
    var shown: usize = 0;
    for (all) |row| {
        if (st.filter != .all and v.category(row.r) != st.filter) continue;
        const new_group = key_iter == null or key_iter.? != row.r.iteration or !std.mem.eql(u8, key_folder, row.folder);
        if (new_group and group.items.len > 0) {
            kids.append(f.arena, list.list_section(.{ .header = head }, group.toOwnedSlice(f.arena) catch &.{})) catch {};
        }
        if (new_group) {
            key_iter = row.r.iteration;
            key_folder = row.folder;
            const place = if (row.folder.len > 0) row.folder else v.last_part(rs.coll_name);
            head = if (s.iterations > 1)
                std.fmt.allocPrint(f.arena, "Iteration {d}, {s}", .{ row.r.iteration + 1, place }) catch place
            else
                place;
        }
        group.append(f.arena, row_tile(f, app, st, row)) catch {};
        shown += 1;
    }
    if (group.items.len > 0) kids.append(f.arena, list.list_section(.{
        .header = if (head.len > 0) head else "Requests",
    }, group.toOwnedSlice(f.arena) catch &.{})) catch {};
    if (shown == 0) {
        const none_yet = if (s.done) "The run ended before any request finished." else "Waiting for the first answer…";
        const empty = if (all.len == 0) none_yet else "Nothing here for this filter.";
        kids.append(f.arena, list.section_note(empty)) catch {};
    }
    kids.append(f.arena, gap(24)) catch {};

    const foot = if (!s.done)
        button("Stop", .{
            .variant = .destructive,
            .size = .lg,
            .fill = true,
            .disabled = s.stopped,
            .on_click = zigui.on(App, runner.stop),
            .ctx = app,
        })
    else
        button("Run Again", .{
            .variant = .default,
            .size = .lg,
            .fill = true,
            .disabled = runner.going(app) or runner.target_name(f.arena, app, rs.target_id) == null,
            .on_click = zigui.on(App, runner.run_again),
            .ctx = app,
        });
    return zigui.col(.{ .grow = 1, .bg = list.list_background() }, &.{
        zigui.scroll(&st.results_scroll, .{ .grow = 1 }, zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{})),
        zigui.col(.{ .pad = .{ .px = 16 }, .shrink = 0, .bg = list.list_background() }, &.{ foot, gap(bottom) }),
    });
}

pub fn detail_title(app: *App) []const u8 {
    const rs = app.shown_run() orelse return "Request";
    const r = rs.nth(app.runner.detail) orelse return "Request";
    if (rs.item_of(r.id)) |it| if (it.request.name.len > 0) return it.request.name;
    return v.last_part(r.name);
}

// One request: its timing, its checks, its response.
pub fn detail_page(f: *Frame, app: *App, inset: f32) *Node {
    const t = f.theme;
    const st = &app.runner;
    const rs = app.shown_run() orelse return options_page(f, app, inset);
    const r = rs.nth(st.detail) orelse return results_page(f, app, inset, 0, false);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, gap(inset)) catch {};

    const status = if (r.err != null)
        "No answer"
    else
        std.fmt.allocPrint(f.arena, "{d} {s}", .{ r.status_code, r.status_text }) catch "";
    const value_size: f32 = if (is_ios) 17 else 14;
    var facts: std.ArrayList(*Node) = .empty;
    facts.append(f.arena, list.list_tile(.{
        .title = "Status",
        .trailing = zigui.text(status, .{ .size = value_size, .weight = .medium, .font_family = fonts.mono, .color = v.status_hue(t, r) }),
    })) catch {};
    if (r.err == null) {
        facts.append(f.arena, list.list_tile(.{ .title = "Time", .value = v.fmt_ms(f.arena, r.duration_ms) })) catch {};
        facts.append(f.arena, list.list_tile(.{ .title = "Size", .value = v.human_size(f.arena, r.size_bytes) })) catch {};
    }
    kids.append(f.arena, list.list_section(.{
        .header = "Response",
        .first = true,
        .divider_inset = 20,
    }, facts.toOwnedSlice(f.arena) catch &.{})) catch {};

    var timing: std.ArrayList(*Node) = .empty;
    for (v.phases(r)) |p| {
        if (p.ns == 0) continue;
        timing.append(f.arena, list.list_tile(.{
            .title = p.label,
            .leading = zigui.col(.{ .width = 28, .height = 28, .cross = .center, .justify = .center }, &.{
                zigui.col(.{ .width = 10, .height = 10, .radius = 3, .bg = p.color }, &.{}),
            }),
            .value = v.fmt_ns(f.arena, p.ns),
        })) catch {};
    }
    if (timing.items.len > 0) kids.append(f.arena, list.list_section(.{ .header = "Timing" }, timing.toOwnedSlice(f.arena) catch &.{})) catch {};

    if (r.tests.len > 0) {
        var checks: std.ArrayList(*Node) = .empty;
        for (r.tests) |tst| {
            const ic: zigui.Icon = if (tst.skipped) .minus else if (tst.passed) .check_circle else .close_circle;
            const col = if (tst.skipped) t.muted_foreground else if (tst.passed) t.success else t.destructive;
            checks.append(f.arena, list.list_tile(.{
                .title = if (tst.name.len > 0) tst.name else "Check",
                .subtitle = if (!tst.passed and !tst.skipped) tst.err else "",
                .leading = zigui.col(.{ .width = 28, .height = 28, .cross = .center, .justify = .center }, &.{zigui.icon(ic, .{
                    .size = 18,
                    .color = col,
                })}),
            })) catch {};
        }
        kids.append(f.arena, list.list_section(.{ .header = "Checks" }, checks.toOwnedSlice(f.arena) catch &.{})) catch {};
    } else {
        kids.append(f.arena, list.list_section(.{ .header = "Checks", .divider_inset = 20 }, &.{list.list_tile(.{
            .title = "No checks ran",
        })})) catch {};
    }

    if (r.err) |msg| {
        kids.append(f.arena, list.list_section(.{ .header = "Error", .divider_inset = 20 }, &.{list.list_tile(.{
            .title = "The request got no answer",
            .subtitle = msg,
        })})) catch {};
    } else {
        if (r.headers.len > 0) {
            var hs: std.ArrayList(*Node) = .empty;
            const n = if (st.all_headers) r.headers.len else @min(r.headers.len, v.HEADERS_SHOWN);
            for (r.headers[0..n]) |h| hs.append(f.arena, list.list_tile(.{
                .title = if (h.key.len > 0) h.key else "-",
                .subtitle = h.value,
            })) catch {};
            if (r.headers.len > v.HEADERS_SHOWN) hs.append(f.arena, list.list_tile(.{
                .title = if (st.all_headers)
                    "Show Fewer Headers"
                else
                    std.fmt.allocPrint(f.arena, "Show All {d} Headers", .{r.headers.len}) catch "Show All Headers",
                .on_click = zigui.on(App, runner.toggle_headers),
                .ctx = app,
            })) catch {};
            kids.append(f.arena, list.list_section(.{
                .header = "Response headers",
                .divider_inset = 20,
            }, hs.toOwnedSlice(f.arena) catch &.{})) catch {};
        }
        if (r.body.len > 0) {
            const shown = r.body[0..@min(r.body.len, v.BODY_SHOWN)];
            const block = zigui.col(.{ .pad = .{ .px = 14 } }, &.{zigui.text(shown, .{
                .size = 12,
                .font_family = fonts.mono,
                .color = t.foreground,
            })});
            const lines = std.mem.count(u8, shown, "\n") + shown.len / 48;
            const boxed = if (lines > 16) zigui.scroll(&st.body_scroll, .{ .height = 320 }, block) else block;
            kids.append(f.arena, zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 8 } }, &.{
                gap(14),
                zigui.text("Response body", .{ .size = 13, .weight = .semi_bold, .color = t.muted_foreground, .heading = true }),
                zigui.col(.{ .radius = 12, .bg = list.raised_surface() }, &.{boxed}),
            })) catch {};
            if (r.body.len > v.BODY_SHOWN or r.body_truncated) kids.append(f.arena, list.section_note("Preview cut at 4,000 characters.")) catch {};
        }
    }
    kids.append(f.arena, gap(40)) catch {};
    return zigui.col(.{ .grow = 1, .bg = list.list_background() }, &.{
        zigui.scroll(&st.detail_scroll, .{ .grow = 1 }, zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{})),
    });
}

pub const SheetParts = struct { head: *Node, body: *Node };

fn sheet_button(f: *Frame, app: *App, icon: zigui.Icon, label: []const u8, on_click: zigui.ClickFn) *Node {
    const t = f.theme;
    return zigui.col(.{
        .width = 44,
        .height = 44,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .on_click = on_click,
        .click_ctx = app,
        .semantics = &.{ .role = .button, .label = label },
    }, &.{zigui.icon(icon, .{ .size = 20, .color = if (is_ios) t.primary else t.foreground })});
}

// Two panes: the pages take turns in the sheet under one header row, which carries the page's
// title, a back control on the results and the detail, and Export once the run is done.
pub fn pane(f: *Frame, app: *App, title_edge: f32, bottom: f32) SheetParts {
    const t = f.theme;
    const st = &app.runner;
    if (st.pane_page != .options and app.shown_run() == null) st.pane_page = .options;
    const title = switch (st.pane_page) {
        .options => runner.TITLE,
        .results => results_title(app),
        .detail => detail_title(app),
    };
    var head: std.ArrayList(*Node) = .empty;
    if (st.pane_page == .options) {
        head.append(f.arena, zigui.col(.{ .width = title_edge, .shrink = 0 }, &.{})) catch {};
    } else {
        head.append(f.arena, zigui.col(.{ .width = 8, .shrink = 0 }, &.{})) catch {};
        const back: zigui.Icon = if (is_ios) .chevron_left else .arrow_left;
        head.append(f.arena, sheet_button(f, app, back, "Back", zigui.on(App, runner.pane_back))) catch {};
    }
    head.append(f.arena, zigui.row(.{ .grow = 1, .min_width = 0 }, &.{
        zigui.text(title, .{ .size = 15, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
    })) catch {};
    if (st.pane_page == .results) for (results_actions(f, app)) |a| {
        head.append(f.arena, sheet_button(f, app, a.icon, a.label, a.on_click)) catch {};
    };
    head.append(f.arena, zigui.col(.{ .width = 12, .shrink = 0 }, &.{})) catch {};
    return .{
        .head = zigui.row(.{ .grow = 1, .cross = .center }, head.toOwnedSlice(f.arena) catch &.{}),
        .body = switch (st.pane_page) {
            .options => options_page(f, app, 0),
            .results => results_page(f, app, 0, bottom, true),
            .detail => detail_page(f, app, 0),
        },
    };
}
