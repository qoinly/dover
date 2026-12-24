const std = @import("std");
const zigui = @import("zigui");
const Rgba = zigui.Rgba;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const engine = @import("../../engine/root.zig");
const collection_run = @import("../../net/collection_run.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const format = @import("../response/format.zig");
const runner = @import("runner.zig");

// What the Runner's desktop tab and phone pages both show, worked out once: a run's rows with
// their own names and folders, the counts, the words for a run's state, and the requests a
// run would send.

const RunState = collection_run.RunState;
pub const Result = engine.RequestResult;
const Filter = runner.Filter;

pub const Row = struct {
    index: usize, // in the run's results
    r: Result,
    name: []const u8, // the request's own name
    folder: []const u8, // its folder path under the target, "" for the target's own requests
    method: model.Method = .GET,
    protocol: model.Protocol = .http,
};

pub fn rows(a: std.mem.Allocator, rs: *RunState) []Row {
    const n = rs.result_count();
    const out = a.alloc(Row, n) catch return &.{};
    var k: usize = 0;
    for (0..n) |i| {
        const r = rs.nth(i) orelse continue;
        var row: Row = .{ .index = i, .r = r, .name = r.name, .folder = "" };
        if (rs.item_of(r.id)) |it| {
            row.name = it.request.name;
            row.folder = relative(it.path, rs.coll_name);
            row.method = it.request.method;
            row.protocol = it.request.protocol;
        }
        out[k] = row;
        k += 1;
    }
    return out[0..k];
}

// `path` under `base`: "" when it is the base itself.
pub fn relative(path: []const u8, base: []const u8) []const u8 {
    if (std.mem.eql(u8, path, base)) return "";
    if (std.mem.startsWith(u8, path, base) and std.mem.startsWith(u8, path[base.len..], " / "))
        return path[base.len + 3 ..];
    return path;
}

// The last part of a path: a folder run's own name.
pub fn last_part(path: []const u8) []const u8 {
    const i = std.mem.lastIndexOf(u8, path, " / ") orelse return path;
    return path[i + 3 ..];
}

// Everything before the last part, "" for a collection.
pub fn parent_part(path: []const u8) []const u8 {
    const i = std.mem.lastIndexOf(u8, path, " / ") orelse return "";
    return path[0..i];
}

pub fn category(r: Result) Filter {
    if (r.protocol_skipped) return .skipped;
    if (!r.ok()) return .failed;
    if (r.test_counts().ran > 0) return .passed;
    return .no_checks;
}

pub const Counts = struct { finished: u32, passed: u32, failed: u32, no_checks: u32, skipped: u32 };

pub fn counts(s: RunState.Snapshot) Counts {
    return .{
        .finished = s.finished,
        .passed = s.passed,
        .failed = s.failed,
        .skipped = s.skipped,
        .no_checks = s.finished -| s.passed -| s.failed -| s.skipped,
    };
}

pub fn count_of(c: Counts, f: Filter) u32 {
    return switch (f) {
        .all => c.finished,
        .failed => c.failed,
        .passed => c.passed,
        .no_checks => c.no_checks,
        .skipped => c.skipped,
    };
}

pub fn filter_label(f: Filter) []const u8 {
    return switch (f) {
        .all => "All",
        .failed => "Failed",
        .passed => "Passed",
        .no_checks => "No Checks",
        .skipped => "Skipped",
    };
}

// The filters in the order they are offered: what failed first when anything did.
pub fn filter_order(c: Counts) [5]Filter {
    if (c.failed > 0) return .{ .all, .failed, .passed, .no_checks, .skipped };
    return .{ .all, .passed, .no_checks, .skipped, .failed };
}

// The filters that have rows, in that order; All always.
pub fn present_filters(c: Counts, out: *[5]Filter) []const Filter {
    var n: usize = 0;
    for (filter_order(c)) |flt| {
        if (flt != .all and count_of(c, flt) == 0) continue;
        out[n] = flt;
        n += 1;
    }
    return out[0..n];
}

// The status: a 4xx or 5xx never reads as success, a request with no answer shows ERR. The
// theme has no amber, so 4xx and 5xx share the destructive hue.
pub fn status_hue(t: *const zigui.Theme, r: Result) Rgba {
    if (r.protocol_skipped) return t.muted_foreground;
    if (r.err != null or r.status_code == 0) return t.destructive;
    return switch (r.status_code / 100) {
        2 => t.success,
        3 => t.primary,
        else => t.destructive,
    };
}

pub fn status_label(a: std.mem.Allocator, r: Result) []const u8 {
    if (r.protocol_skipped) return "Skip";
    if (r.err != null or r.status_code == 0) return "ERR";
    return std.fmt.allocPrint(a, "{d}", .{r.status_code}) catch "";
}

pub fn method_label(protocol: model.Protocol, method: model.Method) []const u8 {
    return if (protocol == .http) method.label() else protocol.short_label();
}

pub fn method_hue(t: *const zigui.Theme, protocol: model.Protocol, method: model.Method) Rgba {
    return if (protocol == .http) color_maps.method_color(method, t) else t.primary;
}

pub fn fmt_ms(a: std.mem.Allocator, ms: u64) []const u8 {
    if (ms < 1000) return std.fmt.allocPrint(a, "{d} ms", .{ms}) catch "";
    return std.fmt.allocPrint(a, "{d:.2} s", .{@as(f64, @floatFromInt(ms)) / 1000.0}) catch "";
}

pub fn fmt_ns(a: std.mem.Allocator, ns: u64) []const u8 {
    const us = @as(f64, @floatFromInt(ns)) / 1000.0;
    if (us < 1000) return std.fmt.allocPrint(a, "{d:.0} \u{00b5}s", .{us}) catch "";
    const ms = us / 1000.0;
    if (ms < 10) return std.fmt.allocPrint(a, "{d:.2} ms", .{ms}) catch "";
    if (ms < 1000) return std.fmt.allocPrint(a, "{d:.0} ms", .{ms}) catch "";
    return std.fmt.allocPrint(a, "{d:.2} s", .{ms / 1000.0}) catch "";
}

pub fn human_size(a: std.mem.Allocator, n: u64) []const u8 {
    if (n < 1024) return std.fmt.allocPrint(a, "{d} B", .{n}) catch "";
    const kb = @as(f64, @floatFromInt(n)) / 1024.0;
    if (kb < 1024) return std.fmt.allocPrint(a, "{d:.1} KB", .{kb}) catch "";
    return std.fmt.allocPrint(a, "{d:.1} MB", .{kb / 1024.0}) catch "";
}

// "Running Get Post", "Done in 1.99 s", "Stopped after 4 of 7".
pub fn status_line(a: std.mem.Allocator, rs: *RunState, s: RunState.Snapshot) []const u8 {
    if (s.stopped and !s.done) return "Stopping…";
    if (s.stopped) return std.fmt.allocPrint(a, "Stopped after {d} of {d}", .{ s.finished, planned(s) }) catch "Stopped";
    if (!s.done) {
        if (s.current.len == 0) return "Starting…";
        const name = if (current_item(rs, s.current)) |it| it.request.name else last_part(s.current);
        return std.fmt.allocPrint(a, "Running {s}", .{name}) catch "Running";
    }
    return std.fmt.allocPrint(a, "Done in {s}", .{fmt_ms(a, s.total_ms)}) catch "Done";
}

fn current_item(rs: *RunState, name: []const u8) ?*const engine.RunItem {
    for (rs.cfg.items) |*it| if (std.mem.eql(u8, it.name, name)) return it;
    return null;
}

pub fn planned(s: RunState.Snapshot) u32 {
    return s.total_items * @max(s.iterations, 1);
}

pub fn progress(s: RunState.Snapshot) f32 {
    const p = planned(s);
    if (s.done) return 1;
    if (p == 0) return 0;
    return @as(f32, @floatFromInt(s.finished)) / @as(f32, @floatFromInt(p));
}

pub const Outcome = struct { word: []const u8, color: Rgba };

// A past run in a word or two, and its colour.
pub fn outcome(a: std.mem.Allocator, t: *const zigui.Theme, s: RunState.Snapshot) Outcome {
    if (!s.done) return .{ .word = "Running", .color = t.primary };
    if (s.stopped) return .{ .word = "Stopped", .color = t.muted_foreground };
    if (s.failed > 0) return .{ .word = std.fmt.allocPrint(a, "{d} failed", .{s.failed}) catch "Failed", .color = t.destructive };
    if (s.passed > 0) return .{ .word = std.fmt.allocPrint(a, "{d} passed", .{s.passed}) catch "Passed", .color = t.success };
    return .{ .word = "No checks", .color = t.muted_foreground };
}

// When a run started, as the clock read: "16:12".
pub fn clock(a: std.mem.Allocator, ms: i64) []const u8 {
    if (ms <= 0) return "";
    const l = format.local(ms);
    return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ @as(u32, l.hour), @as(u32, l.min) }) catch "";
}

pub const Phase = struct { label: []const u8, ns: u64, color: Rgba };

// Phase colours, the same as the response's timeline so the two read alike.
const c_dns = Rgba.init(0.29, 0.72, 0.70, 1);
const c_tcp = Rgba.init(0.95, 0.62, 0.30, 1);
const c_tls = Rgba.init(0.67, 0.51, 0.92, 1);
const c_send = Rgba.init(0.90, 0.80, 0.36, 1);
const c_wait = Rgba.init(0.45, 0.78, 0.48, 1);
const c_dl = Rgba.init(0.40, 0.62, 0.95, 1);
const c_proc = Rgba.init(0.60, 0.60, 0.66, 1);
const c_script = Rgba.init(0.82, 0.48, 0.72, 1);

// A request's time, phase by phase in order. Processing is the total less the six network
// phases, so the phases add up to the total.
pub fn phases(r: Result) [9]Phase {
    const tm = r.timings;
    const net = tm.dns_ns + tm.tcp_ns + tm.tls_ns + tm.send_ns + tm.wait_ns + tm.download_ns;
    return .{
        .{ .label = "Pre-request script", .ns = tm.pre_script_ns, .color = c_script },
        .{ .label = "DNS", .ns = tm.dns_ns, .color = c_dns },
        .{ .label = "TCP", .ns = tm.tcp_ns, .color = c_tcp },
        .{ .label = "TLS", .ns = tm.tls_ns, .color = c_tls },
        .{ .label = "Send", .ns = tm.send_ns, .color = c_send },
        .{ .label = "Wait (TTFB)", .ns = tm.wait_ns, .color = c_wait },
        .{ .label = "Download", .ns = tm.download_ns, .color = c_dl },
        .{ .label = "Processing", .ns = if (tm.total_ns > net) tm.total_ns - net else 0, .color = c_proc },
        .{ .label = "Post-response script", .ns = tm.post_script_ns, .color = c_script },
    };
}

pub const HEADERS_SHOWN = 10;
pub const BODY_SHOWN = 4000;

// The requests a run of the target would send, in order, before it runs.
pub const PreviewItem = struct {
    folder: []const u8, // under the target, "" for its own requests
    name: []const u8,
    method: model.Method,
    protocol: model.Protocol,
    skipped: bool, // a stream, which the run skips
};

pub const Preview = struct {
    items: []const PreviewItem,
    sent: usize, // the requests the run sends
    skipped: usize, // the streams it skips
};

pub fn preview(a: std.mem.Allocator, app: *const App, id: []const u8) ?Preview {
    var out: std.ArrayList(PreviewItem) = .empty;
    const found = for (app.workspace.collections) |*c| {
        if (std.mem.eql(u8, c.id, id)) {
            add_level(a, &out, "", c.requests, c.folders);
            break true;
        }
        if (find_folder(c.folders, id)) |f| {
            add_level(a, &out, "", f.requests, f.folders);
            break true;
        }
    } else false;
    if (!found) return null;
    var skipped: usize = 0;
    for (out.items) |it| skipped += @intFromBool(it.skipped);
    return .{ .items = out.items, .sent = out.items.len - skipped, .skipped = skipped };
}

fn find_folder(folders: []const model.Folder, id: []const u8) ?*const model.Folder {
    for (folders) |*f| {
        if (std.mem.eql(u8, f.id, id)) return f;
        if (find_folder(f.folders, id)) |x| return x;
    }
    return null;
}

// A level's own requests before its subfolders, as the run goes.
fn add_level(
    a: std.mem.Allocator,
    out: *std.ArrayList(PreviewItem),
    folder: []const u8,
    requests: []const model.Request,
    folders: []const model.Folder,
) void {
    for (requests) |*r| out.append(a, .{
        .folder = folder,
        .name = r.name,
        .method = r.method,
        .protocol = r.protocol,
        .skipped = engine.skips(r),
    }) catch return;
    for (folders) |*f| {
        const sub = if (folder.len == 0) f.name else std.fmt.allocPrint(a, "{s} / {s}", .{ folder, f.name }) catch f.name;
        add_level(a, out, sub, f.requests, f.folders);
    }
}

// "5 requests", with the streams it skips when there are any.
pub fn request_count(a: std.mem.Allocator, p: Preview) []const u8 {
    const word = if (p.sent == 1) "request" else "requests";
    if (p.skipped == 0) return std.fmt.allocPrint(a, "{d} {s}", .{ p.sent, word }) catch "";
    return std.fmt.allocPrint(a, "{d} {s}, {d} skipped: streams", .{ p.sent, word, p.skipped }) catch "";
}

const testing = std.testing;

test "a row's folder is its path under the run's target" {
    try testing.expectEqualStrings("", relative("Shop", "Shop"));
    try testing.expectEqualStrings("Orders", relative("Shop / Orders", "Shop"));
    try testing.expectEqualStrings("Refunds", relative("Shop / Orders / Refunds", "Shop / Orders"));
    try testing.expectEqualStrings("Shopping", relative("Shopping", "Shop"));
    try testing.expectEqualStrings("Users", last_part("Shop / Users"));
    try testing.expectEqualStrings("Shop", parent_part("Shop / Users"));
    try testing.expectEqualStrings("", parent_part("Shop"));
}

test "a row's filter: skipped, failed, passed only with checks that held, else no checks" {
    const TestResult = model.ResponseRecord.TestResult;
    const ok = [_]TestResult{.{ .name = "status", .passed = true }};
    const bad = [_]TestResult{.{ .name = "status", .passed = false }};
    const at = Result{ .id = "r", .name = "R" };
    var r = at;
    r.protocol_skipped = true;
    try testing.expectEqual(Filter.skipped, category(r));
    r = at;
    r.err = "refused";
    try testing.expectEqual(Filter.failed, category(r));
    r = at;
    r.status_code = 200;
    r.tests = &bad;
    try testing.expectEqual(Filter.failed, category(r));
    r.tests = &ok;
    try testing.expectEqual(Filter.passed, category(r));
    r = at;
    r.status_code = 404;
    try testing.expectEqual(Filter.no_checks, category(r));
}

test "what failed comes first among the filters when anything did" {
    const none: Counts = .{ .finished = 3, .passed = 3, .failed = 0, .no_checks = 0, .skipped = 0 };
    try testing.expectEqual(Filter.passed, filter_order(none)[1]);
    var some = none;
    some.failed = 1;
    try testing.expectEqual(Filter.failed, filter_order(some)[1]);
    var buf: [5]Filter = undefined;
    const shown = present_filters(some, &buf);
    try testing.expectEqual(@as(usize, 3), shown.len);
    try testing.expectEqual(Filter.all, shown[0]);
    try testing.expectEqual(Filter.failed, shown[1]);
    try testing.expectEqual(Filter.passed, shown[2]);
}

test "phases add up to the request's total" {
    var r = Result{ .id = "r", .name = "R" };
    r.timings = .{ .dns_ns = 5, .wait_ns = 50, .download_ns = 10, .total_ns = 100 };
    var sum: u64 = 0;
    for (phases(r)) |p| sum += p.ns;
    try testing.expectEqual(@as(u64, 100), sum);
}
