const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Rgba = zigui.Rgba;
const App = @import("../../app.zig").App;
const collection_run = @import("../../net/collection_run.zig");
const fonts = @import("../../core/theme/fonts.zig");
const runner = @import("runner.zig");
const v = @import("view.zig");

// The Runner tab on a computer. On the left, what runs and how: the collection or folder, its
// options, the one button that runs or stops, and the recent runs. On the right, the requests
// a run will send, or the run itself: a summary, filters and a row per request that opens
// onto its timing, checks and response.

const RunState = collection_run.RunState;
const State = runner.State;

const SIDE_W: f32 = 380;
const SIDE_MIN: f32 = 280;
const WIDE_MIN: f32 = 640; // the results' own width for every column of a row
const PAD: f32 = 24;

// How the tab fits the window: the panel takes its width while the results keep room, down to
// its minimum; results narrower than WIDE_MIN drop the method and time columns.
const Fit = struct { side: f32, narrow: bool };

fn fit(f: *Frame, app: *App) Fit {
    const tab = f.size.width - (if (app.sidebar_collapsed) 0 else app.sidebar_w + 1);
    const side_w = std.math.clamp(tab - WIDE_MIN, SIDE_MIN, SIDE_W);
    return .{ .side = side_w, .narrow = tab - side_w - 1 < WIDE_MIN };
}

var layout: Fit = .{ .side = SIDE_W, .narrow = false };

pub fn view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const st = &app.runner;
    layout = fit(f, app);
    const shown = if (st.preview) null else app.shown_run();
    return zigui.row(.{ .grow = 1, .bg = t.background }, &.{
        side(f, app),
        zigui.col(.{ .width = 1, .shrink = 0, .bg = t.border }, &.{}),
        if (shown) |rs| results(f, app, rs) else ready(f, app, st),
    });
}

fn fade(c: Rgba, a: f32) Rgba {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
}

fn gap(h: f32) *Node {
    return zigui.col(.{ .height = h, .shrink = 0 }, &.{});
}

fn heading(f: *Frame, label: []const u8) *Node {
    return zigui.text(label, .{ .size = 12, .weight = .semi_bold, .color = f.theme.muted_foreground, .heading = true });
}

// The left panel.

fn target_block(f: *Frame, app: *App, st: *State) *Node {
    const t = f.theme;
    const id = st.target_id();
    const name = runner.target_name(f.arena, app, id);
    const folder = runner.target_is_folder(app, id);
    var lines: std.ArrayList(*Node) = .empty;
    lines.append(f.arena, zigui.text(if (name) |n| v.last_part(n) else "Gone", .{
        .size = 15,
        .weight = .semi_bold,
        .truncate = true,
        .heading = true,
    })) catch {};
    if (name) |n| if (folder) lines.append(f.arena, zigui.text(v.parent_part(n), .{ .size = 12, .muted = true, .truncate = true })) catch {};
    const count = if (v.preview(f.arena, app, id)) |p| v.request_count(f.arena, p) else "This collection or folder is gone.";
    lines.append(f.arena, zigui.text(count, .{ .size = 12, .muted = true })) catch {};
    return zigui.row(.{ .gap = .{ .px = 12 }, .cross = .center }, &.{
        zigui.col(.{
            .width = 36,
            .height = 36,
            .shrink = 0,
            .radius = 8,
            .bg = fade(t.primary, 0.14),
            .cross = .center,
            .justify = .center,
        }, &.{zigui.icon(if (folder) .folder else .database, .{ .size = 17, .color = t.primary })}),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, lines.toOwnedSlice(f.arena) catch &.{}),
    });
}

fn option_row(f: *Frame, title: []const u8, note: []const u8, control: *Node) *Node {
    return zigui.col(.{ .gap = .{ .px = 4 }, .pad = .{ .px = 0 } }, &.{
        gap(10),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 12 }, .height = 30 }, &.{
            zigui.row(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(title, .{ .size = 13, .weight = .medium })}),
            control,
        }),
        zigui.text(note, .{ .size = 12, .muted = true }),
        gap(10),
        zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{}),
    });
}

fn stepper(
    f: *Frame,
    app: *App,
    comptime what: []const u8,
    value: []const u8,
    can_dec: bool,
    can_inc: bool,
    comptime dec: fn (*App) void,
    comptime inc: fn (*App) void,
) *Node {
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 4 } }, &.{
        zigui.button("", .{
            .variant = .outline,
            .size = .icon_sm,
            .icon = .minus,
            .a11y_label = "Fewer " ++ what,
            .disabled = !can_dec,
            .on_click = zigui.on(App, dec),
            .ctx = app,
        }),
        zigui.row(.{ .width = 64, .justify = .center }, &.{
            zigui.text(value, .{ .size = 12, .font_family = fonts.mono, .color = f.theme.foreground }),
        }),
        zigui.button("", .{
            .variant = .outline,
            .size = .icon_sm,
            .icon = .plus,
            .a11y_label = "More " ++ what,
            .disabled = !can_inc,
            .on_click = zigui.on(App, inc),
            .ctx = app,
        }),
    });
}

fn options(f: *Frame, app: *App, st: *State) *Node {
    const rows = st.data_rows();
    const iter_value = if (rows > 0)
        std.fmt.allocPrint(f.arena, "{d}", .{rows}) catch ""
    else
        std.fmt.allocPrint(f.arena, "{d}", .{st.iterations}) catch "";
    const iter_note = if (rows > 0)
        std.fmt.allocPrint(f.arena, "From the data file, {d} {s}.", .{ rows, if (rows == 1) "row" else "rows" }) catch ""
    else
        "Runs the whole set that many times.";
    const data_control = if (rows == 0)
        zigui.button("Choose", .{ .variant = .outline, .size = .sm, .icon = .file_up, .on_click = zigui.on(App, runner.choose_data), .ctx = app })
    else
        zigui.row(.{ .cross = .center, .gap = .{ .px = 4 } }, &.{
            zigui.icon(.doc, .{ .size = 13, .color = f.theme.muted_foreground }),
            zigui.row(.{ .max_width = 140 }, &.{zigui.text(st.data_file_name(), .{ .size = 12, .truncate = true })}),
            zigui.button("", .{
                .variant = .ghost,
                .size = .icon_sm,
                .icon = .close,
                .a11y_label = "Remove Data File",
                .on_click = zigui.on(App, runner.clear_data),
                .ctx = app,
            }),
        });
    const top = runner.DELAYS[runner.DELAYS.len - 1];
    return zigui.col(.{}, &.{
        option_row(f, "Iterations", iter_note, stepper(
            f,
            app,
            "iterations",
            iter_value,
            rows == 0 and st.iterations > 1,
            rows == 0 and st.iterations < runner.ITERATIONS_MAX,
            runner.iterations_dec,
            runner.iterations_inc,
        )),
        option_row(f, "Data file", "A CSV file, or a JSON array of objects. Each row is a pass with its own variables.", data_control),
        option_row(f, "Delay", "Waits this long between requests.", stepper(
            f,
            app,
            "milliseconds",
            std.fmt.allocPrint(f.arena, "{d} ms", .{st.delay_ms}) catch "",
            st.delay_ms > 0,
            st.delay_ms < top,
            runner.delay_dec,
            runner.delay_inc,
        )),
        option_row(f, "Stop at the first failure", "Ends the run when a request fails or one of its checks does.", zigui.toggle(st.bail, "", .{
            .a11y_label = "Stop at the first failure",
            .on_change = zigui.on(App, runner.toggle_bail),
            .ctx = app,
        })),
    });
}

// The only place a run starts or stops.
fn run_button(f: *Frame, app: *App, st: *State) *Node {
    const id = st.target_id();
    const gone = runner.target_name(f.arena, app, id) == null;
    if (runner.going(app)) return zigui.button("Stop", .{
        .variant = .destructive,
        .icon = .close_circle,
        .fill = true,
        .on_click = zigui.on(App, runner.run),
        .ctx = app,
    });
    var ran = false;
    for (0..app.run_count()) |k| {
        if (app.run_at(k)) |rs| ran = ran or std.mem.eql(u8, rs.target_id, id);
    }
    const label = if (ran) "Run Again" else if (runner.target_is_folder(app, id)) "Run Folder" else "Run Collection";
    return zigui.button(label, .{
        .variant = .default,
        .icon = if (ran) .arrow_clockwise else .square_terminal,
        .fill = true,
        .disabled = gone,
        .on_click = zigui.on(App, runner.run),
        .ctx = app,
    });
}

fn recent(f: *Frame, app: *App, st: *State) ?*Node {
    const t = f.theme;
    const n = @min(app.run_count(), runner.MAX_RUNS);
    if (n == 0) return null;
    const shown = if (st.preview) null else app.shown_run();
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, heading(f, "Recent runs")) catch {};
    kids.append(f.arena, gap(6)) catch {};
    for (0..n) |k| {
        const rs = app.run_at(k) orelse continue;
        const s = rs.snapshot();
        const o = v.outcome(f.arena, t, s);
        const selected = shown == rs;
        st.runs[k] = .{ .app = app, .index = k };
        const name = if (rs.coll_name.len > 0) v.last_part(rs.coll_name) else "Run";
        const when = v.clock(f.arena, rs.started_ms);
        kids.append(f.arena, zigui.row(.{
            .radius = 6,
            .pad = .{ .px = 10 },
            .height = 46,
            .cross = .center,
            .gap = .{ .px = 10 },
            .bg = if (selected) t.accent else null,
            .hover_bg = if (selected) null else fade(t.muted_foreground, 0.08),
            .on_click = runner.view_run,
            .click_ctx = @as(?*anyopaque, &st.runs[k]),
            .semantics = &.{ .role = .button, .label = name, .value = o.word, .flags = .{ .selected = selected } },
        }, &.{
            zigui.col(.{ .width = 8, .height = 8, .radius = 4, .shrink = 0, .bg = o.color }, &.{}),
            zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{
                zigui.text(name, .{ .size = 13, .truncate = true, .color = if (selected) t.accent_foreground else t.foreground }),
                zigui.text(o.word, .{ .size = 11, .color = t.muted_foreground }),
            }),
            zigui.text(when, .{ .size = 11, .font_family = fonts.mono, .color = t.muted_foreground }),
        })) catch {};
    }
    return zigui.col(.{ .gap = .{ .px = 2 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn side(f: *Frame, app: *App) *Node {
    const st = &app.runner;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, target_block(f, app, st)) catch {};
    kids.append(f.arena, gap(22)) catch {};
    kids.append(f.arena, heading(f, "Options")) catch {};
    kids.append(f.arena, options(f, app, st)) catch {};
    kids.append(f.arena, gap(18)) catch {};
    kids.append(f.arena, run_button(f, app, st)) catch {};
    if (recent(f, app, st)) |r| {
        kids.append(f.arena, gap(28)) catch {};
        kids.append(f.arena, r) catch {};
    }
    kids.append(f.arena, gap(20)) catch {};
    return zigui.col(.{ .width = layout.side, .shrink = 0 }, &.{
        zigui.scroll(&st.side_scroll, .{ .grow = 1 }, zigui.col(.{ .pad = .{ .px = 20 } }, kids.toOwnedSlice(f.arena) catch &.{})),
    });
}

// The right side before a run: what it will send, in order.

fn method_chip(f: *Frame, protocol: anytype, method: anytype) *Node {
    return zigui.row(.{ .width = 52, .shrink = 0 }, &.{
        zigui.text(v.method_label(protocol, method), .{
            .size = 10,
            .weight = .bold,
            .font_family = fonts.mono,
            .color = v.method_hue(f.theme, protocol, method),
        }),
    });
}

fn folder_header(f: *Frame, path: []const u8) *Node {
    const t = f.theme;
    return zigui.row(.{ .height = 32, .cross = .center, .gap = .{ .px = 8 }, .pad = .{ .px = 16 } }, &.{
        zigui.icon(.folder, .{ .size = 13, .color = t.muted_foreground }),
        zigui.text(path, .{ .size = 12, .weight = .semi_bold, .color = t.muted_foreground, .truncate = true }),
    });
}

fn ready(f: *Frame, app: *App, st: *State) *Node {
    const t = f.theme;
    const p = v.preview(f.arena, app, st.target_id()) orelse return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center }, &.{
        zigui.text("This collection or folder is gone.", .{ .size = 13, .muted = true }),
    });
    var list: std.ArrayList(*Node) = .empty;
    var folder: ?[]const u8 = null;
    for (p.items, 0..) |it, i| {
        if (folder == null or !std.mem.eql(u8, folder.?, it.folder)) {
            if (it.folder.len > 0) list.append(f.arena, folder_header(f, it.folder)) catch {};
            folder = it.folder;
        }
        if (i > 0) list.append(f.arena, zigui.col(.{ .height = 1, .bg = fade(t.border, 0.6) }, &.{})) catch {};
        var cells: std.ArrayList(*Node) = .empty;
        cells.append(f.arena, method_chip(f, it.protocol, it.method)) catch {};
        cells.append(f.arena, zigui.row(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(it.name, .{
            .size = 13,
            .truncate = true,
            .color = if (it.skipped) t.muted_foreground else t.foreground,
        })})) catch {};
        if (it.skipped) cells.append(f.arena, zigui.badge("Skipped: stream", .outline)) catch {};
        list.append(f.arena, zigui.row(.{
            .height = 36,
            .cross = .center,
            .gap = .{ .px = 8 },
            .pad = .{ .px = 16 },
        }, cells.toOwnedSlice(f.arena) catch &.{})) catch {};
    }
    const env = if (app.vars_ok and app.env_name.len > 0) app.env_name else "No Environment";
    const lead = std.fmt.allocPrint(f.arena, "{s} run one at a time, in this order, with {s}.", .{ v.request_count(f.arena, p), env }) catch "";
    const body = zigui.col(.{ .grow = 1, .max_width = 680, .gap = .{ .px = 6 } }, &.{
        zigui.text("Ready to run", .{ .size = 18, .weight = .semi_bold, .heading = true }),
        zigui.text(lead, .{ .size = 13, .muted = true }),
        gap(14),
        zigui.col(.{ .bg = t.card, .border = t.border, .border_width = 1, .radius = 8, .pad = .{ .px = 4 } }, list.toOwnedSlice(f.arena) catch &.{}),
    });
    return zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
        zigui.scroll(&st.rows_scroll, .{ .grow = 1 }, zigui.row(.{ .justify = .center, .pad = .{ .px = 40 } }, &.{body})),
    });
}

// The right side once a run is shown.

fn stat_tile(f: *Frame, label: []const u8, value: []const u8, live: bool, color: Rgba) *Node {
    const t = f.theme;
    // A width of 1 to grow from, so the tiles share the row evenly whatever their numbers, and a
    // set height, as that width would otherwise be measured for the text.
    return zigui.col(.{
        .grow = 1,
        .width = 1,
        .height = 74,
        .min_width = 0,
        .gap = .{ .px = 4 },
        .pad = .{ .px = 14 },
        .radius = 8,
        .bg = t.card,
        .border = t.border,
        .border_width = 1,
        .semantics = &.{ .label = label, .value = value },
    }, &.{
        zigui.text(value, .{ .size = 18, .weight = .semi_bold, .font_family = fonts.mono, .color = if (live) color else t.muted_foreground }),
        zigui.text(label, .{ .size = 12, .muted = true }),
    });
}

fn summary(f: *Frame, app: *App, rs: *RunState, s: RunState.Snapshot, c: v.Counts) *Node {
    const t = f.theme;
    const num = struct {
        fn of(a: std.mem.Allocator, n: u32) []const u8 {
            return std.fmt.allocPrint(a, "{d}", .{n}) catch "";
        }
    }.of;
    const name = if (rs.coll_name.len > 0) rs.coll_name else "Run";
    // Narrow results keep the tiles that matter most.
    var tiles: std.ArrayList(*Node) = .empty;
    tiles.append(f.arena, stat_tile(f, "Passed", num(f.arena, c.passed), c.passed > 0, t.success)) catch {};
    tiles.append(f.arena, stat_tile(f, "Failed", num(f.arena, c.failed), c.failed > 0, t.destructive)) catch {};
    if (!layout.narrow) {
        tiles.append(f.arena, stat_tile(f, "No checks", num(f.arena, c.no_checks), c.no_checks > 0, t.foreground)) catch {};
        tiles.append(f.arena, stat_tile(f, "Skipped", num(f.arena, c.skipped), c.skipped > 0, t.foreground)) catch {};
    }
    const avg = if (s.avg_ms > 0) v.fmt_ms(f.arena, s.avg_ms) else "-";
    // Beside Export when there is room, else on a line of its own so the name keeps its width.
    const note = zigui.text("The report includes response headers and bodies.", .{ .size = 11, .muted = true });
    tiles.append(f.arena, stat_tile(f, "Average time", avg, s.avg_ms > 0, t.foreground)) catch {};
    const export_button = zigui.button("Export Report", .{
        .variant = .outline,
        .size = .sm,
        .icon = .download,
        .disabled = !s.done,
        .on_click = zigui.on(App, runner.export_report),
        .ctx = app,
    });
    const head = zigui.row(.{ .cross = .flex_start, .gap = .{ .px = 16 } }, &.{
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 4 } }, &.{
            zigui.text(name, .{ .size = 18, .weight = .semi_bold, .truncate = true, .heading = true }),
            zigui.text(v.status_line(f.arena, rs, s), .{ .size = 13, .muted = true, .truncate = true }),
        }),
        zigui.col(
            .{ .cross = .flex_end, .gap = .{ .px = 6 }, .shrink = 0 },
            if (layout.narrow) &.{export_button} else &.{ export_button, note },
        ),
    });
    const progress = zigui.progress(v.progress(s), 4);
    const row = zigui.row(.{ .gap = .{ .px = 12 } }, tiles.toOwnedSlice(f.arena) catch &.{});
    return zigui.col(.{ .pad = .{ .px = PAD }, .gap = .{ .px = 14 } }, if (layout.narrow) &.{ head, note, progress, row } else &.{ head, progress, row });
}

fn filters(f: *Frame, st: *State, c: v.Counts) *Node {
    var items: [5]zigui.kit.toggle_group.ToggleGroupItem = undefined;
    var buf: [5]runner.Filter = undefined;
    const all_five = v.filter_order(c);
    const shown = if (layout.narrow) v.present_filters(c, &buf) else &all_five;
    if (std.mem.indexOfScalar(runner.Filter, shown, st.filter) == null) st.filter = .all;
    for (shown, 0..) |flt, k| {
        st.filters[k] = .{ .state = st, .filter = flt };
        items[k] = .{
            .label = std.fmt.allocPrint(f.arena, "{s}  {d}", .{ v.filter_label(flt), v.count_of(c, flt) }) catch v.filter_label(flt),
            .on = st.filter == flt,
            .on_toggle = runner.set_filter,
            .ctx = &st.filters[k],
        };
    }
    return zigui.row(.{ .pad = .{ .px = PAD }, .cross = .center }, &.{
        zigui.toggle_group(items[0..shown.len], .{ .variant = .outline, .size = .sm, .connected = true }),
    });
}

fn checks_cell(f: *Frame, r: v.Result) *Node {
    const t = f.theme;
    if (r.protocol_skipped) return zigui.text("Skipped", .{ .size = 12, .color = t.muted_foreground });
    if (r.err != null) return zigui.row(.{ .cross = .center, .gap = .{ .px = 4 } }, &.{
        zigui.icon(.warning, .{ .size = 13, .color = t.destructive }),
        zigui.text("Error", .{ .size = 12, .color = t.destructive }),
    });
    const tc = r.test_counts();
    if (tc.ran == 0) return zigui.text("No checks", .{ .size = 12, .color = t.muted_foreground });
    const held = tc.ran - tc.failed;
    const col = if (tc.failed > 0) t.destructive else t.success;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 4 } }, &.{
        zigui.icon(if (tc.failed > 0) .close_circle else .check_circle, .{ .size = 13, .color = col }),
        zigui.text(std.fmt.allocPrint(f.arena, "{d}/{d}", .{ held, tc.ran }) catch "", .{
            .size = 12,
            .weight = .medium,
            .font_family = fonts.mono,
            .color = col,
        }),
    });
}

// A bar for the request's time against the slowest of the run.
fn time_bar(f: *Frame, ms: u32, slowest: u32) *Node {
    const t = f.theme;
    const frac: f32 = if (slowest > 0) @as(f32, @floatFromInt(ms)) / @as(f32, @floatFromInt(slowest)) else 0;
    const fill = std.math.clamp(frac, 0.02, 1);
    return zigui.row(.{ .width = 96, .height = 4, .shrink = 0, .radius = 2, .bg = fade(t.muted_foreground, 0.14) }, &.{
        zigui.col(.{ .grow = fill, .radius = 2, .bg = fade(t.muted_foreground, 0.6) }, &.{}),
        zigui.col(.{ .grow = 1 - fill }, &.{}),
    });
}

fn result_row(f: *Frame, app: *App, st: *State, row: v.Row, slowest: u32) *Node {
    const t = f.theme;
    const r = row.r;
    const openable = !r.protocol_skipped and row.index < runner.SLOT_MAX;
    const open = st.expanded == row.index;
    const timed = !r.protocol_skipped and r.err == null; // no answer, no time to show
    if (openable) st.rows[row.index] = .{ .app = app, .index = row.index };
    var cells = row_cells(f, row, slowest, openable, open, timed);
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 12 },
        .height = 40,
        .pad = .{ .px = PAD },
        .bg = if (open) fade(t.muted_foreground, 0.06) else null,
        .hover_bg = if (openable) fade(t.muted_foreground, 0.06) else null,
        .on_click = if (openable) runner.toggle_row else null,
        .click_ctx = if (openable) @as(?*anyopaque, &st.rows[row.index]) else null,
        .semantics = &.{
            .role = .button,
            .label = row.name,
            .flags = .{ .expanded = if (!openable) .none else if (open) .on else .off },
        },
    }, cells.toOwnedSlice(f.arena) catch &.{});
}

fn row_cells(f: *Frame, row: v.Row, slowest: u32, openable: bool, open: bool, timed: bool) std.ArrayList(*Node) {
    const t = f.theme;
    const r = row.r;
    const hue = v.status_hue(t, r);
    var cells: std.ArrayList(*Node) = .empty;
    const all = [_]?*Node{
        zigui.row(.{ .width = 14, .shrink = 0, .justify = .center }, &.{
            if (openable)
                zigui.icon(if (open) .chevron_down else .chevron_right, .{ .size = 14, .color = t.muted_foreground })
            else
                zigui.col(.{}, &.{}),
        }),
        zigui.row(.{ .width = 48, .height = 22, .shrink = 0, .radius = 5, .bg = fade(hue, 0.14), .cross = .center, .justify = .center }, &.{
            zigui.text(v.status_label(f.arena, r), .{ .size = 11, .weight = .semi_bold, .font_family = fonts.mono, .color = hue }),
        }),
        if (layout.narrow) null else method_chip(f, row.protocol, row.method),
        zigui.row(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(row.name, .{ .size = 13, .truncate = true })}),
        zigui.row(.{ .width = 84, .shrink = 0, .justify = .flex_end }, &.{checks_cell(f, r)}),
        if (layout.narrow) null else if (timed) time_bar(f, r.duration_ms, slowest) else zigui.col(.{ .width = 96, .shrink = 0 }, &.{}),
        zigui.row(.{ .width = 64, .shrink = 0, .justify = .flex_end }, &.{
            zigui.text(if (timed) v.fmt_ms(f.arena, r.duration_ms) else "-", .{ .size = 12, .muted = true, .font_family = fonts.mono }),
        }),
    };
    for (all) |c| if (c) |n| cells.append(f.arena, n) catch {};
    return cells;
}

fn section(f: *Frame, title: []const u8, content: *Node) *Node {
    return zigui.col(.{ .gap = .{ .px = 10 } }, &.{
        zigui.text(title, .{ .size = 13, .weight = .semi_bold, .heading = true, .color = f.theme.foreground }),
        content,
    });
}

// Every phase on one time axis: room for the time before it, its bar, then the rest.
fn waterfall(f: *Frame, r: v.Result) ?*Node {
    const t = f.theme;
    const ps = v.phases(r);
    var total: u64 = 0;
    for (ps) |p| total += p.ns;
    if (total == 0) return null;
    var lanes: std.ArrayList(*Node) = .empty;
    var offset: u64 = 0;
    for (ps) |p| {
        defer offset += p.ns;
        if (p.ns == 0) continue;
        var lane: std.ArrayList(*Node) = .empty;
        if (offset > 0) lane.append(f.arena, zigui.col(.{ .grow = @floatFromInt(offset) }, &.{})) catch {};
        lane.append(f.arena, zigui.col(.{ .grow = @floatFromInt(p.ns), .height = 8, .radius = 3, .bg = p.color }, &.{})) catch {};
        const rest = total - offset - p.ns;
        if (rest > 0) lane.append(f.arena, zigui.col(.{ .grow = @floatFromInt(rest) }, &.{})) catch {};
        lanes.append(f.arena, zigui.row(.{ .height = 20, .cross = .center, .gap = .{ .px = 12 } }, &.{
            zigui.row(.{ .width = 150, .shrink = 0, .cross = .center, .gap = .{ .px = 8 } }, &.{
                zigui.col(.{ .width = 8, .height = 8, .radius = 2, .bg = p.color }, &.{}),
                zigui.text(p.label, .{ .size = 12, .color = t.foreground }),
            }),
            zigui.row(.{ .grow = 1, .min_width = 0, .cross = .center }, lane.toOwnedSlice(f.arena) catch &.{}),
            zigui.row(.{ .width = 72, .shrink = 0, .justify = .flex_end }, &.{
                zigui.text(v.fmt_ns(f.arena, p.ns), .{ .size = 12, .muted = true, .font_family = fonts.mono }),
            }),
        })) catch {};
    }
    return zigui.col(.{ .gap = .{ .px = 2 } }, lanes.toOwnedSlice(f.arena) catch &.{});
}

fn checks_list(f: *Frame, r: v.Result) *Node {
    const t = f.theme;
    if (r.tests.len == 0) return zigui.text("No checks ran for this request.", .{ .size = 12, .muted = true });
    var rows: std.ArrayList(*Node) = .empty;
    for (r.tests) |tst| {
        const ic: zigui.Icon = if (tst.skipped) .minus else if (tst.passed) .check_circle else .close_circle;
        const col = if (tst.skipped) t.muted_foreground else if (tst.passed) t.success else t.destructive;
        var cells: std.ArrayList(*Node) = .empty;
        cells.append(f.arena, zigui.icon(ic, .{ .size = 14, .color = col })) catch {};
        cells.append(f.arena, zigui.text(tst.name, .{ .size = 12, .color = t.foreground })) catch {};
        if (!tst.passed and !tst.skipped and tst.err.len > 0) cells.append(f.arena, zigui.row(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(tst.err, .{ .size = 12, .color = t.muted_foreground, .truncate = true }),
        })) catch {};
        rows.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 8 }, .height = 22 }, cells.toOwnedSlice(f.arena) catch &.{})) catch {};
    }
    return zigui.col(.{ .gap = .{ .px = 2 } }, rows.toOwnedSlice(f.arena) catch &.{});
}

fn response(f: *Frame, app: *App, st: *State, r: v.Result) *Node {
    const t = f.theme;
    if (r.err) |msg| return zigui.row(.{
        .radius = 6,
        .bg = fade(t.destructive, 0.1),
        .border = fade(t.destructive, 0.3),
        .border_width = 1,
        .pad = .{ .px = 12 },
        .gap = .{ .px = 8 },
    }, &.{
        zigui.icon(.warning, .{ .size = 14, .color = t.destructive }),
        zigui.row(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(if (msg.len > 0) msg else "The request failed before an answer came back.", .{ .size = 12, .color = t.destructive }),
        }),
    });
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.text(std.fmt.allocPrint(f.arena, "{d} {s}", .{ r.status_code, r.status_text }) catch "", .{
            .size = 12,
            .weight = .semi_bold,
            .font_family = fonts.mono,
            .color = v.status_hue(t, r),
        }),
        zigui.spacer(),
        zigui.text(v.human_size(f.arena, r.size_bytes), .{ .size = 12, .muted = true }),
    })) catch {};
    if (r.headers.len > 0) {
        const shown = if (st.all_headers) r.headers.len else @min(r.headers.len, v.HEADERS_SHOWN);
        var rows: std.ArrayList(*Node) = .empty;
        for (r.headers[0..shown], 0..) |h, i| {
            rows.append(f.arena, zigui.row(.{
                .gap = .{ .px = 12 },
                .pad = .{ .px = 8 },
                .height = 24,
                .cross = .center,
                .bg = if (i % 2 == 0) fade(t.muted_foreground, 0.05) else null,
            }, &.{
                zigui.row(.{ .width = 200, .shrink = 0 }, &.{zigui.text(h.key, .{
                    .size = 11,
                    .muted = true,
                    .font_family = fonts.mono,
                    .truncate = true,
                })}),
                zigui.row(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(h.value, .{
                    .size = 11,
                    .font_family = fonts.mono,
                    .truncate = true,
                    .color = t.foreground,
                })}),
            })) catch {};
        }
        kids.append(f.arena, zigui.col(.{
            .radius = 6,
            .border = t.border,
            .border_width = 1,
            .pad = .{ .px = 0 },
        }, rows.toOwnedSlice(f.arena) catch &.{})) catch {};
        if (r.headers.len > v.HEADERS_SHOWN) {
            const label = if (st.all_headers)
                "Show Fewer Headers"
            else
                std.fmt.allocPrint(f.arena, "Show All {d} Headers", .{r.headers.len}) catch "";
            kids.append(f.arena, zigui.row(.{}, &.{zigui.button(label, .{
                .variant = .ghost,
                .size = .sm,
                .on_click = zigui.on(App, runner.toggle_headers),
                .ctx = app,
            })})) catch {};
        }
    }
    if (r.body.len > 0) {
        const cut = r.body.len > v.BODY_SHOWN;
        const text = zigui.text(r.body[0..@min(r.body.len, v.BODY_SHOWN)], .{ .size = 11, .font_family = fonts.mono, .color = t.foreground });
        const lines = std.mem.count(u8, r.body[0..@min(r.body.len, v.BODY_SHOWN)], "\n") + r.body.len / 140;
        const block = zigui.col(.{ .pad = .{ .px = 12 } }, &.{text});
        const boxed = if (lines > 14) zigui.scroll(&st.body_scroll, .{ .height = 260, .bar = .auto }, block) else block;
        kids.append(f.arena, zigui.col(.{ .radius = 6, .bg = t.background, .border = t.border, .border_width = 1 }, &.{boxed})) catch {};
        if (cut or r.body_truncated) kids.append(f.arena, zigui.text("Preview cut at 4,000 characters.", .{ .size = 11, .muted = true })) catch {};
    }
    return zigui.col(.{ .gap = .{ .px = 10 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn detail(f: *Frame, app: *App, st: *State, r: v.Result) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    if (waterfall(f, r)) |wf| kids.append(f.arena, section(f, "Timing", wf)) catch {};
    kids.append(f.arena, section(f, "Checks", checks_list(f, r))) catch {};
    kids.append(f.arena, section(f, "Response", response(f, app, st, r))) catch {};
    return zigui.col(.{ .pad = .{ .px = PAD } }, &.{
        zigui.col(.{
            .bg = t.card,
            .border = t.border,
            .border_width = 1,
            .radius = 8,
            .pad = .{ .px = 18 },
            .gap = .{ .px = 20 },
        }, kids.toOwnedSlice(f.arena) catch &.{}),
        gap(10),
    });
}

fn list_header(f: *Frame, label: []const u8, icon: ?zigui.Icon) *Node {
    const t = f.theme;
    var cells: std.ArrayList(*Node) = .empty;
    if (icon) |ic| cells.append(f.arena, zigui.icon(ic, .{ .size = 13, .color = t.muted_foreground })) catch {};
    cells.append(f.arena, zigui.text(label, .{ .size = 12, .weight = .semi_bold, .color = t.muted_foreground, .truncate = true })) catch {};
    return zigui.row(.{ .height = 34, .cross = .center, .gap = .{ .px = 8 }, .pad = .{ .px = PAD } }, cells.toOwnedSlice(f.arena) catch &.{});
}

fn results(f: *Frame, app: *App, rs: *RunState) *Node {
    const t = f.theme;
    const st = &app.runner;
    st.follow(rs);
    const s = rs.snapshot();
    if (!s.done) zigui.request_redraw_after(0.1); // the live progress
    const c = v.counts(s);
    const all = v.rows(f.arena, rs);
    var slowest: u32 = 0;
    for (all) |row| if (!row.r.protocol_skipped) {
        slowest = @max(slowest, row.r.duration_ms);
    };

    var list: std.ArrayList(*Node) = .empty;
    var iter: ?u32 = null;
    var folder: ?[]const u8 = null;
    var shown: usize = 0;
    for (all) |row| {
        if (st.filter != .all and v.category(row.r) != st.filter) continue;
        if (s.iterations > 1 and iter != row.r.iteration) {
            const label = std.fmt.allocPrint(f.arena, "Iteration {d} of {d}", .{ row.r.iteration + 1, s.iterations }) catch "";
            list.append(f.arena, list_header(f, label, .arrow_clockwise)) catch {};
            iter = row.r.iteration;
            folder = null;
        }
        if (folder == null or !std.mem.eql(u8, folder.?, row.folder)) {
            if (row.folder.len > 0) list.append(f.arena, list_header(f, row.folder, .folder)) catch {};
            folder = row.folder;
        }
        list.append(f.arena, zigui.col(.{ .height = 1, .bg = fade(t.border, 0.7) }, &.{})) catch {};
        list.append(f.arena, result_row(f, app, st, row, slowest)) catch {};
        if (st.expanded == row.index) list.append(f.arena, detail(f, app, st, row.r)) catch {};
        shown += 1;
    }
    if (shown == 0) {
        const none_yet = if (s.done) "The run ended before any request finished." else "Waiting for the first answer…";
        const empty = if (all.len == 0) none_yet else "Nothing here for this filter.";
        list.append(f.arena, zigui.row(.{ .pad = .{ .px = PAD }, .height = 48, .cross = .center }, &.{zigui.text(empty, .{
            .size = 13,
            .muted = true,
        })})) catch {};
    }
    list.append(f.arena, gap(24)) catch {};

    return zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
        summary(f, app, rs, s, c),
        filters(f, st, c),
        gap(12),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.scroll(&st.rows_scroll, .{ .grow = 1, .bar = .auto }, zigui.col(.{}, list.toOwnedSlice(f.arena) catch &.{})),
    });
}
