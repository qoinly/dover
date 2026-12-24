const std = @import("std");
const save_guard = @import("../../core/save_guard.zig");
const builtin = @import("builtin");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const engine = @import("../../engine/root.zig");
const collection_run = @import("../../net/collection_run.zig");
const file_pick = @import("../../core/file_pick.zig");
const tabs = @import("../tabs/tabs.zig");

// The Runner tab: the collection or folder picked from its menu, the options its run takes,
// and which run, filter and rows the tab shows. There is one Runner tab; choosing Run on
// another collection or folder points it there.

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

pub const ROUTE = "runner";
pub const RESULTS_ROUTE = "runner-results";
pub const DETAIL_ROUTE = "runner-detail";
pub const TITLE = "Runner";

pub const NONE = std.math.maxInt(usize);
pub const SLOT_MAX = 512; // rows past this stay closed (a run in the app rarely has more)
pub const MAX_RUNS = 9; // the active run and the app's history of 8
pub const ITERATIONS_MAX = 999;
const ID_MAX = 64;
const NAME_MAX = 128;

// Delay steps: fine near zero, coarse up to a minute.
pub const DELAYS = [_]u32{ 0, 100, 250, 500, 1000, 2000, 5000, 10000, 30000, 60000 };

pub const Filter = enum(u8) { all, failed, passed, no_checks, skipped };

// A phone's pages: pushed on its stack, or shown in turn in the sheet of two panes.
pub const Page = enum { options, results, detail };

pub const RowSlot = struct { app: *App = undefined, index: usize = 0 };
pub const FilterSlot = struct { state: *State = undefined, filter: Filter = .all };
pub const RunSlot = struct { app: *App = undefined, index: usize = 0 };

pub const State = struct {
    target: [ID_MAX]u8 = undefined,
    target_len: usize = 0,
    // The target a data file was asked for: a phone's pick lands later, maybe for another one.
    pick_target: [ID_MAX]u8 = undefined,
    pick_target_len: usize = 0,
    // A data file's rows, read when it was picked, so the run never reads the file again.
    data_arena: ?std.heap.ArenaAllocator = null,
    data: ?[]const engine.DataRow = null,
    data_name: [NAME_MAX]u8 = undefined,
    data_name_len: usize = 0,
    iterations: u32 = 1,
    delay_ms: u32 = 0,
    bail: bool = false,
    // The desktop shows what will run instead of a run's results.
    preview: bool = true,

    filter: Filter = .all,
    // The filters a phone's segments showed when they were built; a tap is an index into these,
    // and the run's counts can change before it lands.
    shown_filters: [5]Filter = undefined,
    shown_filters_len: usize = 0,
    expanded: usize = NONE, // the row whose detail is open
    all_headers: bool = false, // that row shows every response header
    seen_seq: u32 = 0, // the run shown last frame: another one starts closed and unfiltered
    detail: usize = NONE, // the row a phone's detail page shows
    want: ?Page = null, // a page the phone shell is to open on its next frame
    pane_page: Page = .options, // the page in the sheet of two panes

    side_scroll: zigui.ScrollState = .{},
    rows_scroll: zigui.ScrollState = .{},
    body_scroll: zigui.ScrollState = .{},
    options_scroll: zigui.ScrollState = .{},
    results_scroll: zigui.ScrollState = .{},
    detail_scroll: zigui.ScrollState = .{},
    rows: [SLOT_MAX]RowSlot = undefined,
    filters: [5]FilterSlot = undefined,
    runs: [MAX_RUNS]RunSlot = undefined,
    bail_switch: zigui.adaptive.SwitchState = .{},
    iter_stepper: zigui.cupertino.StepperState = .{},
    delay_stepper: zigui.cupertino.StepperState = .{},
    segments: zigui.adaptive.SegmentedState = .{},
    export_pending: bool = false,

    pub fn target_id(self: *const State) []const u8 {
        return self.target[0..self.target_len];
    }

    pub fn data_file_name(self: *const State) []const u8 {
        return self.data_name[0..self.data_name_len];
    }

    pub fn data_rows(self: *const State) usize {
        return if (self.data) |d| d.len else 0;
    }

    fn set_target(self: *State, id: []const u8) void {
        std.debug.assert(id.len <= ID_MAX);
        const n = @min(id.len, ID_MAX);
        @memcpy(self.target[0..n], id[0..n]);
        self.target_len = n;
    }

    fn note_pick(self: *State) void {
        @memcpy(self.pick_target[0..self.target_len], self.target[0..self.target_len]);
        self.pick_target_len = self.target_len;
    }

    fn pick_is_current(self: *const State) bool {
        return std.mem.eql(u8, self.pick_target[0..self.pick_target_len], self.target_id());
    }

    // Keep a copy of `rows` and the file's name; the rows they replace are freed.
    fn keep_data(self: *State, gpa: std.mem.Allocator, rows: []const engine.DataRow, name: []const u8) error{OutOfMemory}!void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const copy = try collection_run.copy_rows(arena.allocator(), rows);
        self.drop_data();
        self.data_arena = arena;
        self.data = copy;
        const n = @min(name.len, NAME_MAX);
        @memcpy(self.data_name[0..n], name[0..n]);
        self.data_name_len = n;
    }

    fn drop_data(self: *State) void {
        if (self.data_arena) |*a| a.deinit();
        self.data_arena = null;
        self.data = null;
        self.data_name_len = 0;
    }

    pub fn options(self: *const State) collection_run.Options {
        return .{
            .data = self.data,
            .data_name = self.data_file_name(),
            .iterations = self.iterations,
            .delay_ms = self.delay_ms,
            .bail = self.bail,
        };
    }

    // The target and options a past run went with, to run it again or change them.
    fn take(self: *State, gpa: std.mem.Allocator, rs: *const collection_run.RunState) void {
        self.set_target(rs.target_id);
        if (rs.opts.data) |rows| {
            self.keep_data(gpa, rows, rs.opts.data_name) catch self.drop_data();
        } else self.drop_data();
        self.iterations = rs.opts.iterations;
        self.delay_ms = rs.opts.delay_ms;
        self.bail = rs.opts.bail;
    }

    // A run another than the one shown last frame starts closed, unfiltered and at the top.
    pub fn follow(self: *State, rs: *const collection_run.RunState) void {
        if (self.seen_seq == rs.seq) return;
        self.seen_seq = rs.seq;
        self.expanded = NONE;
        self.all_headers = false;
        self.filter = .all;
        self.rows_scroll = .{};
        self.results_scroll = .{};
    }
};

// Open the Runner on a collection or folder, at what will run.
pub fn open(app: *App, target_id: []const u8) void {
    const st = &app.runner;
    if (target_id.len == 0 or target_id.len > ID_MAX) return;
    if (!std.mem.eql(u8, st.target_id(), target_id)) st.drop_data(); // made for other requests
    st.set_target(target_id);
    st.preview = true;
    st.pane_page = .options;
    st.want = null;
    st.export_pending = false; // a save picker that never answered does not hold the next one
    st.options_scroll = .{};
    tabs.open_runner(app);
}

// The Runner tab closed.
pub fn closed(app: *App) void {
    app.runner.export_pending = false;
    app.runner.want = null;
    app.runner.pane_page = .options;
}

// The command palette's Run collection: the collection of the request in front.
pub fn open_active(app: *App) void {
    const id = app.active_collection_id() orelse
        return app.toast("Open a request in the collection you want to run first.", .default);
    open(app, id);
}

// The collection's name, or the folder's path from its collection; null once it is gone.
pub fn target_name(a: std.mem.Allocator, app: *const App, id: []const u8) ?[]const u8 {
    return engine.target_name(a, app.workspace.collections, id) catch null;
}

pub fn target_is_folder(app: *const App, id: []const u8) bool {
    for (app.workspace.collections) |c| if (std.mem.eql(u8, c.id, id)) return false;
    return true;
}

// A run of the target is going now.
pub fn going(app: *App) bool {
    return app.run_going();
}

fn show(app: *App, page: Page) void {
    const st = &app.runner;
    st.pane_page = page;
    if (comptime is_touch) st.want = page;
}

// The run button: start a run, or stop the one going.
pub fn run(app: *App) void {
    const st = &app.runner;
    if (app.run_going()) return app.run_stop();
    if (st.target_len == 0) return;
    if (!app.start_collection_run(st.target_id(), st.options())) return;
    st.preview = false;
    show(app, .results);
}

// The run shown, again, with what it ran with.
pub fn run_again(app: *App) void {
    const rs = app.shown_run() orelse return;
    app.runner.take(app.sys.gpa, rs);
    run(app);
}

pub fn stop(app: *App) void {
    app.run_stop();
}

// A phone's options page while a run goes: back to its results.
pub fn show_results(app: *App) void {
    if (app.shown_run() == null) return;
    app.runner.preview = false;
    show(app, .results);
}

// A recent run: show it, with its target and options in the panel to run it again.
pub fn view_run(ctx: ?*anyopaque) void {
    const slot: *RunSlot = @ptrCast(@alignCast(ctx orelse return));
    const app = slot.app;
    app.select_run(slot.index);
    const rs = app.shown_run() orelse return;
    app.runner.take(app.sys.gpa, rs);
    app.runner.preview = false;
    show(app, .results);
}

// A row on a phone: its own page.
pub fn view_row(ctx: ?*anyopaque) void {
    const slot: *RowSlot = @ptrCast(@alignCast(ctx orelse return));
    slot.app.runner.detail = slot.index;
    slot.app.runner.detail_scroll = .{};
    slot.app.runner.body_scroll = .{};
    slot.app.runner.all_headers = false;
    show(slot.app, .detail);
}

// A row on a computer: open or close it in place.
pub fn toggle_row(ctx: ?*anyopaque) void {
    const slot: *RowSlot = @ptrCast(@alignCast(ctx orelse return));
    const st = &slot.app.runner;
    st.expanded = if (st.expanded == slot.index) NONE else slot.index;
    st.all_headers = false;
    st.body_scroll = .{};
}

pub fn toggle_headers(app: *App) void {
    app.runner.all_headers = !app.runner.all_headers;
}

// Back in the sheet of two panes: the detail to the results, the results to the options.
pub fn pane_back(app: *App) void {
    const st = &app.runner;
    st.pane_page = switch (st.pane_page) {
        .detail => .results,
        .results, .options => .options,
    };
}

pub fn set_filter(ctx: ?*anyopaque) void {
    const slot: *FilterSlot = @ptrCast(@alignCast(ctx orelse return));
    slot.state.filter = slot.filter;
    slot.state.expanded = NONE;
}

pub fn iterations_dec(app: *App) void {
    const st = &app.runner;
    if (st.iterations > 1) st.iterations -= 1;
}

pub fn iterations_inc(app: *App) void {
    const st = &app.runner;
    if (st.iterations < ITERATIONS_MAX) st.iterations += 1;
}

pub fn delay_dec(app: *App) void {
    app.runner.delay_ms = delay_step(app.runner.delay_ms, false);
}

pub fn delay_inc(app: *App) void {
    app.runner.delay_ms = delay_step(app.runner.delay_ms, true);
}

// The next delay step up or down from `ms`, staying at the ends.
pub fn delay_step(ms: u32, up: bool) u32 {
    if (up) {
        for (DELAYS) |d| if (d > ms) return d;
        return DELAYS[DELAYS.len - 1];
    }
    var i: usize = DELAYS.len;
    while (i > 0) {
        i -= 1;
        if (DELAYS[i] < ms) return DELAYS[i];
    }
    return 0;
}

pub fn toggle_bail(app: *App) void {
    app.runner.bail = !app.runner.bail;
}

pub fn choose_data(app: *App) void {
    app.runner.note_pick();
    app.pick_file(.{ .title = "Data file", .allowed_extensions = &.{ "csv", "json" }, .filter_name = "CSV or JSON" }, app, on_data);
}

// On a phone the pick lands frames later, as a copy of the file in the app's temporary
// folder; `ctx` is the app, which outlives it. The rows are read now and kept, and that copy
// deleted, so nothing that happens to the file later changes the run.
fn on_data(ctx: *anyopaque, path: []const u8, name: []const u8) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (path.len == 0) return;
    defer if (comptime is_touch) std.Io.Dir.cwd().deleteFile(app.sys.io, path) catch {};
    if (!app.runner.pick_is_current()) return; // picked for a target the tab has left
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const rows = collection_run.read_data(app.sys.io, arena.allocator(), path) catch |e| return app.toast(switch (e) {
        error.DataInvalid => "Couldn't read the data file as CSV or a JSON array of objects.",
        error.NoDataRows => "The data file has no rows.",
        else => "Couldn't read the data file.",
    }, .destructive);
    app.runner.keep_data(app.sys.gpa, rows, if (name.len > 0) name else std.fs.path.basename(path)) catch
        app.toast("Couldn't read the data file.", .destructive);
}

pub fn clear_data(app: *App) void {
    app.runner.drop_data();
}

// Save the run shown as an HTML report where the user picks: the desktop's save dialog, or the
// system's on a phone, whose outcome poll() lands.
pub fn export_report(app: *App) void {
    const rs = app.shown_run() orelse return;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const html = rs.render(arena.allocator(), "html") orelse
        return app.toast("The run hasn't finished yet.", .default);
    var nb: [REPORT_NAME_MAX]u8 = undefined;
    const name = report_filename(&nb, rs.coll_name);
    if (comptime is_touch) {
        if (save_guard.busy(app)) return app.toast(save_guard.BUSY_TEXT, .default);
        zigui.napi.picker.save_bytes(name, "text/html", html);
        app.runner.export_pending = true;
        return;
    }
    var buf: [1024]u8 = undefined;
    const path = file_pick.save_path(.{
        .title = "Export Report",
        .default_filename = name,
        .allowed_extensions = &.{"html"},
        .filter_name = "HTML report",
    }, &buf);
    if (path.len == 0) return; // cancelled
    std.Io.Dir.cwd().writeFile(app.sys.io, .{ .sub_path = path, .data = html }) catch
        return app.toast("Couldn't save the report.", .destructive);
    app.toast("Report saved", .success);
}

// A phone's report save, once the system picker answers.
pub fn poll(app: *App) void {
    if (comptime !is_touch) return;
    if (!app.runner.export_pending) return;
    const out = zigui.napi.picker.save_outcome() orelse return;
    app.runner.export_pending = false;
    switch (out) {
        .saved => app.toast("Report saved", .success),
        .cancelled => {},
        .failed => app.toast("Couldn't save the report.", .destructive),
    }
}

pub const REPORT_NAME_MAX = 120;
const REPORT_SUFFIX = " run.html";

// "<name> run.html", with what a file name can't hold (path separators, the characters Windows
// refuses, control bytes) turned into '-', runs of them and spaces folded, and the name cut to
// fit on a character boundary.
pub fn report_filename(buf: *[REPORT_NAME_MAX]u8, name: []const u8) []const u8 {
    const room = REPORT_NAME_MAX - REPORT_SUFFIX.len;
    var n: usize = 0;
    var i: usize = 0;
    while (i < name.len) {
        const len = std.unicode.utf8ByteSequenceLength(name[i]) catch 1;
        if (i + len > name.len) break;
        const ch = name[i .. i + len];
        i += len;
        const bad = len == 1 and (ch[0] < 0x20 or ch[0] == 0x7f or std.mem.indexOfScalar(u8, "/\\:*?\"<>|", ch[0]) != null);
        if (bad) {
            n = fold_dash(buf, n);
            continue;
        }
        if (ch[0] == ' ' and (n == 0 or buf[n - 1] == ' ')) continue;
        if (n + len > room) break;
        @memcpy(buf[n .. n + len], ch);
        n += len;
    }
    // A name made only of what was dropped, or ending on a dot or space, reads badly.
    var s = std.mem.trim(u8, buf[0..n], " .-");
    if (s.len == 0) s = "Collection";
    std.mem.copyForwards(u8, buf[0..s.len], s);
    @memcpy(buf[s.len .. s.len + REPORT_SUFFIX.len], REPORT_SUFFIX);
    return buf[0 .. s.len + REPORT_SUFFIX.len];
}

// "A / B" becomes "A - B": a dash for the dropped character, one for a run of them.
fn fold_dash(buf: *[REPORT_NAME_MAX]u8, n: usize) usize {
    if (n > 0 and buf[n - 1] == '-') return n;
    if (n + 1 > REPORT_NAME_MAX - REPORT_SUFFIX.len) return n;
    buf[n] = '-';
    return n + 1;
}

const testing = std.testing;

test "the report's file name keeps the run's name and drops what a file name can't hold" {
    var b: [REPORT_NAME_MAX]u8 = undefined;
    try testing.expectEqualStrings("Shop run.html", report_filename(&b, "Shop"));
    try testing.expectEqualStrings("Shop - Orders run.html", report_filename(&b, "Shop / Orders"));
    try testing.expectEqualStrings("a-b-c run.html", report_filename(&b, "a:b*?c"));
    try testing.expectEqualStrings("Caf\u{e9} run.html", report_filename(&b, "  Caf\u{e9}  "));
    try testing.expectEqualStrings("Collection run.html", report_filename(&b, "///"));
    try testing.expectEqualStrings("Collection run.html", report_filename(&b, ""));
    try testing.expectEqualStrings("x run.html", report_filename(&b, "x\n"));

    var long: [200]u8 = undefined; // two-byte characters, past the room for a name
    for (0..100) |k| @memcpy(long[k * 2 ..][0..2], "\u{e9}");
    const got = report_filename(&b, &long);
    try testing.expect(got.len <= REPORT_NAME_MAX);
    try testing.expect(std.unicode.utf8ValidateSlice(got));
    try testing.expect(std.mem.endsWith(u8, got, REPORT_SUFFIX));
}

test "the delay steps up and down its ladder and stays at the ends" {
    try testing.expectEqual(@as(u32, 100), delay_step(0, true));
    try testing.expectEqual(@as(u32, 0), delay_step(0, false));
    try testing.expectEqual(@as(u32, 250), delay_step(100, true));
    try testing.expectEqual(@as(u32, 100), delay_step(250, false));
    try testing.expectEqual(@as(u32, 60000), delay_step(60000, true));
    try testing.expectEqual(@as(u32, 500), delay_step(700, false)); // off the ladder: the step below
    try testing.expectEqual(@as(u32, 1000), delay_step(700, true));
}

test "a run's options carry the delay, stop at the first failure and the data rows" {
    var st: State = .{};
    st.iterations = 3;
    st.delay_ms = 250;
    st.bail = true;
    var o = st.options();
    try testing.expectEqual(@as(u32, 3), o.iterations);
    try testing.expectEqual(@as(u32, 250), o.delay_ms);
    try testing.expect(o.bail);
    try testing.expect(o.data == null);

    const row = [_]engine.DataKV{.{ .name = "id", .value = "7" }};
    try st.keep_data(testing.allocator, &.{&row}, "ids.csv");
    defer st.drop_data();
    o = st.options();
    try testing.expectEqual(@as(usize, 1), o.data.?.len);
    try testing.expectEqualStrings("7", o.data.?[0][0].value);
    try testing.expectEqualStrings("ids.csv", o.data_name);
}

test "a data file picked for one target is not taken by another" {
    var st: State = .{};
    st.set_target("c1");
    st.note_pick();
    try testing.expect(st.pick_is_current());
    st.set_target("c2");
    try testing.expect(!st.pick_is_current());
}
