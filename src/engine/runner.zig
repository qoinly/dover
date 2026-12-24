// The collection runner: runs each item through run_one once per iteration (data rows or a count),
// reporting through a Sink. Synchronous, on whatever thread the caller picks. Each request runs in
// a scratch arena freed right after; only the kept fields are copied out, and response bodies only
// with cfg.keep_bodies, so a long data-driven CLI run doesn't accumulate them.

const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const model = @import("../model/root.zig");
const VarStore = @import("../store/VarStore.zig");
const script_run = @import("script_run.zig");
const run_one_mod = @import("run_one.zig");
const scripting = @import("../scripting/engine.zig");

const RunItem = run_one_mod.RunItem;
const RequestResult = run_one_mod.RequestResult;
const NetOpts = run_one_mod.NetOpts;
const RR = model.ResponseRecord;

// One name=value pair, for env overrides and data-file rows.
pub const DataKV = struct { name: []const u8, value: []const u8 };
pub const DataRow = []const DataKV;

pub const ScriptToggles = struct {
    enabled: bool = true,
    halt_on_error: bool = false,
    timeout_ms: u32 = 5000,
};

pub const RunConfig = struct {
    items: []const RunItem,
    var_store: ?*VarStore = null, // GUI: the app's open store; CLI: opened via passphrase, or null
    overrides: []const DataKV = &.{}, // $DOVER_VAR_*/$DOVER_SECRET_*, applied over the resolved map
    data: ?[]const DataRow = null, // when set, the run repeats once per row (rows drive the count)
    iterations: u32 = 1, // used only when data == null
    delay_ms: u32 = 0, // between requests
    bail: bool = false, // stop the whole run on the first failure
    keep_bodies: bool = false, // retain each response's body + headers for a drill-down (GUI); off = CLI
    // GUI: the run is off the UI thread, which alone writes the store. Script environment writes
    // go here, in run order, for the UI to persist; the run itself sees them at once (RunEnv).
    env_out: ?script_run.EnvSink = null,
    net: NetOpts = .{},
    scripts: ScriptToggles = .{},
};

pub const RunReport = struct {
    results: []const RequestResult, // flattened across iterations, in run order
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    total: u32 = 0,
    duration_ms: u64 = 0,
};

// Progress, emitted as it happens. One interface, two impls (GUI panel push / CLI stdout).
pub const Event = union(enum) {
    run_started: struct { total_items: u32, iterations: u32 },
    request_started: struct { id: []const u8, name: []const u8, iteration: u32 },
    request_finished: RequestResult,
    run_finished: RunReport,
};

pub const Sink = struct {
    ctx: *anyopaque,
    emit: *const fn (*anyopaque, Event) void,

    pub fn send(self: Sink, e: Event) void {
        self.emit(self.ctx, e);
    }

    // A sink that drops everything (for callers that only want the returned RunReport).
    pub fn ignore() Sink {
        return .{ .ctx = undefined, .emit = drop };
    }
    fn drop(_: *anyopaque, _: Event) void {}
};

const RunFn = *const fn (Sys, std.mem.Allocator, script_run.ScriptCtx, RunItem, VarStore.Map, NetOpts) RequestResult;

// Run the collection. `arena` owns the report; the sink sees events live.
pub fn run(sys: Sys, arena: std.mem.Allocator, cfg: RunConfig, sink: Sink) RunReport {
    // The runner owns its scripting engine for the whole run (created once, usable off any thread),
    // so a background runner never races the send loop's main-thread engine.
    var eng: ?scripting.Runner = if (cfg.scripts.enabled) (scripting.Runner.init(sys.gpa) catch null) else null;
    defer if (eng) |*e| e.deinit();
    return run_with(sys, arena, cfg, sink, run_one_mod.run_one, if (eng) |*e| e else null);
}

// As run(), but with an injectable per-request function + script engine (tests pass a fake and
// null to exercise the sequencing without a network or engine warmup).
pub fn run_with(sys: Sys, arena: std.mem.Allocator, cfg: RunConfig, sink: Sink, run_fn: RunFn, script_engine: ?*scripting.Runner) RunReport {
    const t0 = now_ms(sys);
    const iters: u32 = if (cfg.data) |d| @intCast(d.len) else cfg.iterations;
    sink.send(.{ .run_started = .{ .total_items = @intCast(cfg.items.len), .iterations = iters } });

    var run_env: RunEnv = .{ .arena = arena, .out = cfg.env_out };
    const sc: script_run.ScriptCtx = .{
        .sys = sys,
        .var_store = cfg.var_store,
        .env_sink = if (cfg.env_out != null) .{ .ctx = &run_env, .put = RunEnv.put } else null,
        .engine = script_engine,
        .enabled = cfg.scripts.enabled,
        .halt_on_error = cfg.scripts.halt_on_error,
        .timeout_ms = cfg.scripts.timeout_ms,
    };

    var results: std.ArrayList(RequestResult) = .empty;
    var first = true;
    var it: u32 = 0;
    outer: while (it < iters) : (it += 1) {
        const row: ?DataRow = if (cfg.data) |d| d[it] else null;
        for (cfg.items) |item| {
            if (cfg.net.cancel) |c| if (c.canceled()) break :outer; // stopped before this request
            sink.send(.{ .request_started = .{ .id = item.id, .name = item.name, .iteration = it } });
            if (cfg.delay_ms > 0 and !first) sleep_ms(sys, cfg.delay_ms);
            first = false;

            var scratch = std.heap.ArenaAllocator.init(sys.gpa);
            defer scratch.deinit();
            const map = assemble_map(scratch.allocator(), cfg.var_store, item.place, item.picks, run_env.over.items, cfg.overrides, row);
            var r = run_fn(sys, scratch.allocator(), sc, item, map, cfg.net);
            r.iteration = it;
            // Stopped mid-flight (the send was aborted): drop the interrupted result, don't record it.
            if (cfg.net.cancel) |c| if (c.canceled()) break :outer;
            const kept = dup_result(arena, r, cfg.keep_bodies); // survives the scratch free
            results.append(arena, kept) catch {};
            sink.send(.{ .request_finished = kept });

            if (cfg.bail and !kept.ok() and !kept.protocol_skipped) break :outer;
        }
    }

    var report: RunReport = .{ .results = results.items, .duration_ms = now_ms(sys) - t0 };
    for (results.items) |r| {
        report.total += 1;
        if (r.protocol_skipped) report.skipped += 1 else if (r.ok()) report.passed += 1 else report.failed += 1;
    }
    sink.send(.{ .run_finished = report });
    return report;
}

// A run's own view of the environment writes its scripts made: later requests in the run resolve
// over them (last write wins, in run order), while env_out carries them to the UI to persist.
const RunEnv = struct {
    arena: std.mem.Allocator,
    over: std.ArrayList(VarStore.EnvOver) = .empty, // one entry per key, its latest write
    out: ?script_run.EnvSink = null,

    fn put(ctx: *anyopaque, writes: []const scripting.EnvWrite) void {
        const self: *RunEnv = @ptrCast(@alignCast(ctx));
        std.debug.assert(writes.len > 0);
        for (writes) |w| {
            // Out of memory here, the run's own view misses the write; the UI still persists it.
            const value: ?[]const u8 = switch (w.op) {
                .set => self.arena.dupe(u8, w.value) catch continue,
                .unset => null,
                .clear => continue,
            };
            const slot = for (self.over.items) |*o| {
                if (std.mem.eql(u8, o.key, w.key)) break o;
            } else blk: {
                const key = self.arena.dupe(u8, w.key) catch continue;
                self.over.append(self.arena, .{ .key = key, .value = null }) catch continue;
                break :blk &self.over.items[self.over.items.len - 1];
            };
            slot.value = value;
        }
        const out = self.out orelse unreachable; // only installed as a sink when there is one
        out.put(out.ctx, writes);
    }
};

// The variable map for one iteration, last wins: resolved scope vars, then env overrides, then the
// data row. Keys borrow their source (all valid for the iteration); the map lives in `a` (scratch).
fn assemble_map(
    a: std.mem.Allocator,
    var_store: ?*VarStore,
    place: []const VarStore.ScopeRef,
    picks: []const VarStore.Pick,
    over: []const VarStore.EnvOver,
    overrides: []const DataKV,
    row: ?DataRow,
) VarStore.Map {
    var map: VarStore.Map = if (var_store) |vs|
        (vs.resolve_copy(a, place, picks, over) catch VarStore.Map{})
    else
        VarStore.Map{};
    for (overrides) |kv| map.put(a, kv.name, .{ .value = kv.value, .secret = false }) catch {};
    if (row) |r| for (r) |kv| map.put(a, kv.name, .{ .value = kv.value, .secret = false }) catch {};
    return map;
}

fn now_ms(sys: Sys) u64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(sys.io, .awake).nanoseconds, std.time.ns_per_ms));
}

fn sleep_ms(sys: Sys, ms: u32) void {
    std.Io.sleep(sys.io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

// Deep-copies a result out of the per-iteration scratch into the run arena. A `stage` is always
// a static literal ("Assert", "Post", ...) and is not copied; name, err and args are.
fn dup_result(a: std.mem.Allocator, r: RequestResult, keep_bodies: bool) RequestResult {
    return .{
        .id = a.dupe(u8, r.id) catch r.id,
        .name = a.dupe(u8, r.name) catch r.name,
        .iteration = r.iteration,
        .status_code = r.status_code,
        .duration_ms = r.duration_ms,
        .size_bytes = r.size_bytes,
        .tests = dup_tests(a, r.tests),
        .console = dup_console(a, r.console),
        .protocol_skipped = r.protocol_skipped,
        .err = if (r.err) |e| (a.dupe(u8, e) catch e) else null,
        .status_text = a.dupe(u8, r.status_text) catch r.status_text,
        .url = a.dupe(u8, r.url) catch r.url,
        .body_format = a.dupe(u8, r.body_format) catch r.body_format,
        .timings = r.timings,
        // The big ones: only the GUI drill-down needs them.
        .headers = if (keep_bodies) dup_headers(a, r.headers) else &.{},
        .body = if (keep_bodies) (a.dupe(u8, r.body) catch "") else "",
        .body_truncated = keep_bodies and r.body_truncated,
    };
}

fn dup_headers(a: std.mem.Allocator, headers: []const RR.Header) []const RR.Header {
    const out = a.alloc(RR.Header, headers.len) catch return &.{};
    for (headers, 0..) |h, i| out[i] = .{ .key = a.dupe(u8, h.key) catch "", .value = a.dupe(u8, h.value) catch "" };
    return out;
}

fn dup_tests(a: std.mem.Allocator, tests: []const RR.TestResult) []const RR.TestResult {
    const out = a.alloc(RR.TestResult, tests.len) catch return &.{};
    for (tests, 0..) |t, i| out[i] = .{ .name = a.dupe(u8, t.name) catch "", .passed = t.passed, .stage = t.stage, .err = a.dupe(u8, t.err) catch "", .skipped = t.skipped };
    return out;
}

fn dup_console(a: std.mem.Allocator, entries: []const RR.ConsoleEntry) []const RR.ConsoleEntry {
    const out = a.alloc(RR.ConsoleEntry, entries.len) catch return &.{};
    for (entries, 0..) |e, i| {
        const args = a.alloc([]const u8, e.args.len) catch {
            out[i] = .{ .level = e.level, .stage = e.stage, .timestamp_ms = e.timestamp_ms, .args = &.{} };
            continue;
        };
        for (e.args, 0..) |s, j| args[j] = a.dupe(u8, s) catch "";
        out[i] = .{ .level = e.level, .stage = e.stage, .timestamp_ms = e.timestamp_ms, .args = args };
    }
    return out;
}

const testing = std.testing;

test "assemble_map: overrides then data row overlay, last wins, no store" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const overrides = [_]DataKV{ .{ .name = "host", .value = "base" }, .{ .name = "token", .value = "T0" } };
    const row = [_]DataKV{.{ .name = "token", .value = "row-tok" }};
    var map = assemble_map(a, null, &.{}, &.{}, &.{}, &overrides, &row);
    try testing.expectEqualStrings("base", map.get("host").?.value);
    try testing.expectEqualStrings("row-tok", map.get("token").?.value); // row beats override
    try testing.expect(map.get("missing") == null);
}

// A fake per-request fn: id "skip" -> skipped, "fail" -> error, else a passing test. Echoes the
// map's "token" into the first result's console so the overlay is observable.
fn fake_run(sys: Sys, a: std.mem.Allocator, sc: script_run.ScriptCtx, item: RunItem, map: VarStore.Map, net: NetOpts) RequestResult {
    _ = sys;
    _ = sc;
    _ = net;
    if (std.mem.eql(u8, item.id, "skip")) return .{ .id = item.id, .name = item.name, .protocol_skipped = true };
    if (std.mem.eql(u8, item.id, "fail")) return .{ .id = item.id, .name = item.name, .status_code = 500, .err = "boom" };
    const tok = if (map.get("token")) |v| v.value else "none";
    const args = a.alloc([]const u8, 1) catch return .{ .id = item.id, .name = item.name, .status_code = 200 };
    args[0] = a.dupe(u8, tok) catch "";
    const con = a.alloc(RR.ConsoleEntry, 1) catch return .{ .id = item.id, .name = item.name, .status_code = 200 };
    con[0] = .{ .level = .log, .stage = "Post", .timestamp_ms = 0, .args = args };
    return .{ .id = item.id, .name = item.name, .status_code = 200, .console = con };
}

const Collector = struct {
    started: u32 = 0,
    finished: u32 = 0,
    runs: u32 = 0,

    fn emit(ctx: *anyopaque, e: Event) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        switch (e) {
            .request_started => self.started += 1,
            .request_finished => self.finished += 1,
            .run_started, .run_finished => self.runs += 1,
        }
    }
    fn sink(self: *Collector) Sink {
        return .{ .ctx = self, .emit = emit };
    }
};

fn mkitem(id: []const u8) RunItem {
    return .{ .id = id, .name = id, .request = .{ .id = id, .name = id, .method = .GET, .url = "" } };
}

test "run_with: tallies pass/fail/skip and emits per-request events" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var col: Collector = .{};
    const items = [_]RunItem{ mkitem("a"), mkitem("skip"), mkitem("fail") };
    const rep = run_with(sys, arena.allocator(), .{ .items = &items }, col.sink(), fake_run, null);
    try testing.expectEqual(@as(u32, 3), rep.total);
    try testing.expectEqual(@as(u32, 1), rep.passed);
    try testing.expectEqual(@as(u32, 1), rep.skipped);
    try testing.expectEqual(@as(u32, 1), rep.failed);
    try testing.expectEqual(@as(u32, 3), col.started);
    try testing.expectEqual(@as(u32, 3), col.finished);
    try testing.expectEqual(@as(u32, 2), col.runs); // run_started + run_finished
}

test "run_with: bail stops at the first failure" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const items = [_]RunItem{ mkitem("a"), mkitem("fail"), mkitem("b") };
    const rep = run_with(sys, arena.allocator(), .{ .items = &items, .bail = true }, Sink.ignore(), fake_run, null);
    try testing.expectEqual(@as(u32, 2), rep.total); // stopped after "fail"; "b" never ran
    try testing.expectEqual(@as(u32, 1), rep.failed);
}

test "run_with: data rows drive the iteration count and overlay vars" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const items = [_]RunItem{mkitem("a")};
    const rows = [_]DataRow{
        &.{.{ .name = "token", .value = "one" }},
        &.{.{ .name = "token", .value = "two" }},
    };
    const rep = run_with(sys, arena.allocator(), .{ .items = &items, .data = &rows }, Sink.ignore(), fake_run, null);
    try testing.expectEqual(@as(u32, 2), rep.total); // one item x two rows
    try testing.expectEqual(@as(u32, 0), rep.results[0].iteration);
    try testing.expectEqual(@as(u32, 1), rep.results[1].iteration);
    try testing.expectEqualStrings("one", rep.results[0].console[0].args[0]);
    try testing.expectEqualStrings("two", rep.results[1].console[0].args[0]);
}

test "a run's environment writes reach the UI and its own overlay in the order its scripts made them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Out = struct {
        keys: [8][]const u8 = undefined,
        n: usize = 0,
        fn put(ctx: *anyopaque, writes: []const scripting.EnvWrite) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            for (writes) |w| {
                self.keys[self.n] = w.value;
                self.n += 1;
            }
        }
    };
    var out: Out = .{};
    var env: RunEnv = .{ .arena = arena.allocator(), .out = .{ .ctx = &out, .put = Out.put } };
    RunEnv.put(&env, &.{.{ .op = .set, .key = "token", .value = "one" }}); // request 1
    RunEnv.put(&env, &.{ // request 2
        .{ .op = .set, .key = "token", .value = "two" },
        .{ .op = .unset, .key = "old" },
        .{ .op = .clear, .key = "" },
    });
    try std.testing.expectEqual(@as(usize, 4), out.n); // everything goes to the UI, clear included
    try std.testing.expectEqualStrings("one", out.keys[0]);
    try std.testing.expectEqualStrings("two", out.keys[1]);
    try std.testing.expectEqual(@as(usize, 2), env.over.items.len); // one per key; clear is none
    try std.testing.expectEqualStrings("two", env.over.items[0].value.?);
    try std.testing.expect(env.over.items[1].value == null);
}
