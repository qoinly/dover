// Runs a whole collection on a background thread and exposes live progress the UI tails each
// frame, so a run never blocks the app. The engine (src/engine) does the actual running; this is
// the app-side glue: it enumerates the collection or folder, severs the items from the store
// snapshot (a TOML round-trip clones each request; scope ids are re-duped) so a store reload
// during the run can't dangle them, spawns the worker, and marshals engine events into a
// thread-safe RunState. The Runner tab (modules/runner) starts runs and shows them.

const std = @import("std");
const client_certs_store = @import("../store/client_certs_store.zig");
const App = @import("../app.zig").App;
const Sys = @import("../platform/sys.zig").Sys;
const model = @import("../model/root.zig");
const Store = @import("../store/Store.zig");
const VarStore = @import("../store/VarStore.zig");
const codec = @import("../store/codec.zig");
const reader = @import("../store/toml/reader.zig");
const Writer = @import("../store/toml/writer.zig").Writer;
const engine = @import("../engine/root.zig");
const script_run = @import("../engine/script_run.zig");
const scripting = @import("../scripting/engine.zig");
const variant_picker = @import("../modules/variables/variant_picker.zig");
const conn = @import("http/conn.zig");
const file_gate = @import("file_gate.zig");
const file_consent = @import("../store/file_consent.zig");
const file_prompt = @import("../modules/request/file_prompt.zig");
const git_probe = @import("../modules/request/git_probe.zig");
const build_options = @import("build_options");
const zigui = @import("zigui");

// Live, thread-safe progress for one run. The worker mutates it under `mu`; the UI snapshots under
// `mu` each frame. Strings live in `arena` (allocated by the worker/setup, never freed mid-run, so
// UI-held pointers stay valid). `alive` is false once the worker has fully exited (safe to free).
pub const RunState = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    mu: std.atomic.Mutex = .unlocked, // brief spinlock, like SseStream
    alive: std.atomic.Value(bool) = .init(true),

    // set once before spawn:
    sys: Sys = undefined,
    cfg: engine.RunConfig = undefined,
    env_name: []const u8 = "", // the active environment's display name, for the header
    ws_id: []const u8 = "", // the workspace it runs in: its scripts' writes land there or nowhere
    env_id: []const u8 = "", // the environment it runs under, which its scripts write to
    coll_name: []const u8 = "", // the collection's name or the folder's path, for the header and report
    target_id: []const u8 = "", // the collection or folder it ran
    opts: Options = .{}, // what it ran with, so it can run again the same way
    seq: u32 = 0, // the app's count of runs started, which tells one run from the next
    started_ms: i64 = 0, // wall clock
    cancel: conn.Cancel = .{}, // Stop: the UI aborts the in-flight request + the runner halts

    // guarded by mu:
    total_items: u32 = 0,
    iterations: u32 = 0,
    finished: u32 = 0,
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    current: []const u8 = "", // the running request's display name
    done: bool = false,
    report: ?engine.RunReport = null, // final, for export
    results: std.ArrayList(engine.RequestResult) = .empty, // accrued live (guarded by mu)

    pub const Snapshot = struct {
        total_items: u32,
        iterations: u32,
        finished: u32,
        passed: u32,
        failed: u32,
        skipped: u32,
        current: []const u8,
        done: bool,
        total_ms: u64, // wall-clock of the whole run (0 until done)
        avg_ms: u32, // mean response time over non-skipped results
        env_name: []const u8, // the active environment's display name
        stopped: bool, // the run was canceled via Stop
    };

    fn create(gpa: std.mem.Allocator) !*RunState {
        const rs = try gpa.create(RunState);
        rs.* = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
        return rs;
    }

    pub fn destroy(self: *RunState) void {
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn lock(self: *RunState) void {
        while (!self.mu.tryLock()) std.atomic.spinLoopHint();
    }
    fn unlock(self: *RunState) void {
        self.mu.unlock();
    }

    pub fn snapshot(self: *RunState) Snapshot {
        self.lock();
        defer self.unlock();
        var sum: u64 = 0;
        var cnt: u32 = 0;
        for (self.results.items) |r| {
            if (r.protocol_skipped) continue;
            sum += r.duration_ms;
            cnt += 1;
        }
        return .{
            .total_items = self.total_items,
            .iterations = self.iterations,
            .finished = self.finished,
            .passed = self.passed,
            .failed = self.failed,
            .skipped = self.skipped,
            .current = self.current,
            .done = self.done,
            .total_ms = if (self.report) |rep| rep.duration_ms else 0,
            .avg_ms = if (cnt > 0) @intCast(sum / cnt) else 0,
            .env_name = self.env_name,
            .stopped = self.cancel.canceled(),
        };
    }

    // Stop the run: aborts the in-flight request and halts the runner before the next one.
    pub fn request_stop(self: *RunState) void {
        self.cancel.request();
    }

    pub fn result_count(self: *RunState) usize {
        self.lock();
        defer self.unlock();
        return self.results.items.len;
    }

    // A copy of the i-th finished result (its slices point into the run arena, stable while the
    // run lives). Null if out of range.
    pub fn nth(self: *RunState, i: usize) ?engine.RequestResult {
        self.lock();
        defer self.unlock();
        return if (i < self.results.items.len) self.results.items[i] else null;
    }

    // The item a result came from, for its request's own name, method and folder.
    pub fn item_of(self: *const RunState, id: []const u8) ?*const engine.RunItem {
        for (self.cfg.items) |*it| if (std.mem.eql(u8, it.id, id)) return it;
        return null;
    }

    // Render the finished report into `a` (junit/json/cli by name), or null if the run isn't done.
    pub fn render(self: *RunState, a: std.mem.Allocator, fmt_name: []const u8) ?[]const u8 {
        self.lock();
        defer self.unlock();
        const rep = self.report orelse return null;
        const fmt: engine.Format = if (std.mem.eql(u8, fmt_name, "junit")) .junit else if (std.mem.eql(u8, fmt_name, "json")) .json else if (std.mem.eql(u8, fmt_name, "html")) .html else .cli;
        const now_s: u64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.sys.io, .real).nanoseconds, std.time.ns_per_s));
        const meta: engine.ReportMeta = .{
            .generated_at = engine.fmt_epoch(a, now_s),
            .environment = self.env_name,
            .collection = self.coll_name,
            .version = build_options.version,
        };
        return engine.render_report(a, fmt, rep, meta) catch null;
    }

    fn on_event(self: *RunState, e: engine.Event) void {
        self.lock();
        defer self.unlock();
        switch (e) {
            .run_started => |s| {
                self.total_items = s.total_items;
                self.iterations = s.iterations;
            },
            .request_started => |s| self.current = s.name,
            .request_finished => |r| {
                self.finished += 1;
                // "passed" means it actually asserted something and all of it held; a request that
                // ran with no assertions is neither passed nor failed (finished - the three).
                if (r.protocol_skipped) {
                    self.skipped += 1;
                } else if (!r.ok()) {
                    self.failed += 1;
                } else if (r.test_counts().ran > 0) {
                    self.passed += 1;
                }
                self.results.append(self.arena.allocator(), r) catch {};
            },
            .run_finished => |rep| {
                self.report = rep;
                self.done = true;
                self.current = "";
            },
        }
    }

    fn emit(ctx: *anyopaque, e: engine.Event) void {
        on_event(@ptrCast(@alignCast(ctx)), e);
    }
};

// The run's file gate, its consent copied into the run arena: the worker must not read the
// UI thread's store, which an approval rewrites. A refused file fails that request.
fn run_files(app: *App, a: std.mem.Allocator) file_gate.Gate {
    git_probe.settle(app);
    const g = file_prompt.gate(app);
    if (g.consent == null) return .{};
    return .{
        .revokes = &app.file_consent.revokes,
        .revokes_at = app.file_consent.revokes.load(.acquire),
        .consent = app.file_consent.snapshot(a),
        .workspace_id = a.dupe(u8, g.workspace_id) catch
            return .{ .consent = file_consent.nothing_allowed, .workspace_id = "-" },
    };
}

// How a run goes. A data file's rows, read when it was picked, drive one iteration each in
// place of `iterations`; `data_name` is the file's name, to show.
pub const Options = struct {
    data: ?[]const engine.DataRow = null,
    data_name: []const u8 = "",
    iterations: u32 = 1,
    delay_ms: u32 = 0, // between requests
    bail: bool = false, // end the run at the first request that fails or whose check fails
};

pub const StartError = error{ NotFound, NoRequests, OutOfMemory };
pub const DataError = error{ DataUnreadable, DataInvalid, NoDataRows, OutOfMemory };

// Start running the collection or folder `target_id` on a worker thread. Returns the live
// RunState (the caller owns it: free via retire() once done, which reap() reclaims after the
// worker exits).
pub fn start(app: *App, target_id: []const u8, opts: Options) StartError!*RunState {
    const rs = try RunState.create(app.sys.gpa);
    errdefer rs.destroy();
    const a = rs.arena.allocator();

    const items = engine.walk(a, app.store, target_id) catch |e| return switch (e) {
        error.TargetNotFound => error.NotFound,
        error.OutOfMemory => error.OutOfMemory,
    };
    if (items.len == 0) return error.NoRequests;
    // Sever every item from the store snapshot so a reload mid-run can't dangle it.
    for (items) |*it| {
        it.request = dup_request(a, it.request) catch it.request;
        it.place = dup_place(a, it.place);
        it.path = try a.dupe(u8, it.path);
        // The worker never reads UI memory; with variables off there is nothing to pick.
        if (app.vars_ok) it.picks = variant_picker.run_picks(app, a, it.place);
    }

    // Copied into the run arena, so the caller may drop or replace its rows while it runs.
    const data: ?[]const engine.DataRow = if (opts.data) |rows| try copy_rows(a, rows) else null;

    rs.sys = app.sys;
    rs.env_name = a.dupe(u8, app.env_name) catch "";
    rs.ws_id = a.dupe(u8, app.workspace_id()) catch "";
    if (app.vars_ok) rs.env_id = a.dupe(u8, app.var_store.active_environment) catch "";
    rs.coll_name = try engine.target_name(a, app.store.workspace.collections, target_id) orelse "";
    rs.target_id = try a.dupe(u8, target_id);
    rs.started_ms = std.Io.Timestamp.now(app.sys.io, .real).toMilliseconds();
    rs.opts = .{
        .data = data,
        .data_name = try a.dupe(u8, opts.data_name),
        .iterations = @max(opts.iterations, 1),
        .delay_ms = opts.delay_ms,
        .bail = opts.bail,
    };
    rs.cfg = .{
        .items = items,
        .var_store = if (app.vars_ok) app.var_store else null,
        .env_out = .{ .ctx = rs, .put = queue_env },
        .keep_bodies = true, // the panel drill-down shows each response + its latency waterfall
        .data = data,
        .iterations = rs.opts.iterations,
        .delay_ms = rs.opts.delay_ms,
        .bail = rs.opts.bail,
        .net = .{
            .follow_redirects = app.settings.follow_redirects,
            .max_redirects = app.settings.max_redirects,
            .timeout_ms = app.settings.request_timeout_ms,
            .verify_tls = app.settings.ssl_verify,
            .send_cookies = app.settings.send_cookies,
            .json_comments = app.settings.json_comments,
            .client_certs = client_certs_store.load(app.sys, a),
            .files = run_files(app, a),
        },
        .scripts = .{
            .enabled = app.settings.scripts_enabled,
            .halt_on_error = app.settings.scripts_halt_on_error,
            .timeout_ms = app.settings.scripts_timeout_ms,
        },
    };
    rs.cfg.net.cancel = &rs.cancel; // heap-stable: the UI thread aborts the in-flight request through it

    const th = std.Thread.spawn(.{}, worker, .{rs}) catch {
        worker(rs); // no thread: run inline (briefly frozen, still correct)
        return rs;
    };
    th.detach();
    return rs;
}

// A deep copy of data rows into `a`.
pub fn copy_rows(a: std.mem.Allocator, rows: []const engine.DataRow) error{OutOfMemory}![]const engine.DataRow {
    const out = try a.alloc(engine.DataRow, rows.len);
    for (rows, out) |row, *o| {
        const kvs = try a.alloc(engine.DataKV, row.len);
        for (row, kvs) |kv, *c| c.* = .{ .name = try a.dupe(u8, kv.name), .value = try a.dupe(u8, kv.value) };
        o.* = kvs;
    }
    return out;
}

// The rows of a data file, parsed into `a`, when the file is picked.
pub fn read_data(io: std.Io, a: std.mem.Allocator, path: []const u8) DataError![]const engine.DataRow {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20)) catch
        return error.DataUnreadable;
    const rows = engine.parse_data(a, path, text) catch return error.DataInvalid;
    if (rows.len == 0) return error.NoDataRows;
    return rows;
}

fn worker(rs: *RunState) void {
    const sink: engine.Sink = .{ .ctx = rs, .emit = RunState.emit };
    _ = engine.run(rs.sys, rs.arena.allocator(), rs.cfg, sink);
    rs.alive.store(false, .release); // worker done touching rs; safe to reap
    // land_env and reap run on a frame; a hidden window draws none until asked.
    zigui.background.nudge();
}

// Clone a request through a TOML round-trip into `a` (reuses the tested codec, so every field is
// copied correctly), severing the store snapshot's slices.
fn dup_request(a: std.mem.Allocator, req: model.Request) !model.Request {
    var buf: std.ArrayList(u8) = .empty;
    var w = Writer{ .buf = &buf, .gpa = a };
    try codec.encode_request(&w, req, 0);
    const doc = try reader.parse(a, buf.items);
    return codec.decode_request(a, doc);
}

fn dup_place(a: std.mem.Allocator, place: []const VarStore.ScopeRef) []const VarStore.ScopeRef {
    const out = a.alloc(VarStore.ScopeRef, place.len) catch return &.{};
    for (place, 0..) |s, i| out[i] = .{ .scope_type = s.scope_type, .scope_id = a.dupe(u8, s.scope_id) catch "" };
    return out;
}

// Script environment writes are made on a worker and persisted on the UI thread. They are queued in
// run order, across runs, and applied by land_env (UI thread, once per frame, and before anything
// opens another workspace), the one writer of the variable store. Each carries the workspace its
// run started in and lands only there. Strings are copied, so a run freed before they land is fine.
// Writes still queued when the app quits are lost, as the run itself is.

const QueuedWrite = struct { op: scripting.WriteOp, ws: []u8, env: []u8, key: []u8, value: []u8 };
var env_mu: std.atomic.Mutex = .unlocked;
var env_queue: std.ArrayList(QueuedWrite) = .empty;

fn queue_env(ctx: *anyopaque, writes: []const scripting.EnvWrite) void {
    const rs: *RunState = @ptrCast(@alignCast(ctx));
    const gpa = rs.gpa;
    // Copied before the lock, which is then held only to append.
    var batch: std.ArrayList(QueuedWrite) = .empty;
    defer batch.deinit(gpa);
    for (writes) |w| {
        const q = copy_write(gpa, rs, w) catch continue;
        batch.append(gpa, q) catch free_write(gpa, q);
    }
    while (!env_mu.tryLock()) std.atomic.spinLoopHint();
    defer env_mu.unlock();
    env_queue.appendSlice(gpa, batch.items) catch for (batch.items) |q| free_write(gpa, q);
    zigui.background.nudge(); // land_env persists them on the next frame
}

fn copy_write(gpa: std.mem.Allocator, rs: *const RunState, w: scripting.EnvWrite) !QueuedWrite {
    const ws = try gpa.dupe(u8, rs.ws_id);
    errdefer gpa.free(ws);
    const env = try gpa.dupe(u8, rs.env_id);
    errdefer gpa.free(env);
    const key = try gpa.dupe(u8, w.key);
    errdefer gpa.free(key);
    return .{ .op = w.op, .ws = ws, .env = env, .key = key, .value = try gpa.dupe(u8, w.value) };
}

fn free_write(gpa: std.mem.Allocator, q: QueuedWrite) void {
    gpa.free(q.ws);
    gpa.free(q.env);
    gpa.free(q.key);
    gpa.free(q.value);
}

// Persist what runs' scripts wrote, in the order they wrote it. Dropped when variables are off.
pub fn land_env(app: *App) void {
    const gpa = app.sys.gpa;
    while (!env_mu.tryLock()) std.atomic.spinLoopHint();
    var taken = env_queue;
    env_queue = .empty;
    env_mu.unlock();
    defer {
        for (taken.items) |q| free_write(gpa, q);
        taken.deinit(gpa);
    }
    if (taken.items.len == 0 or !app.vars_ok) return;
    var writes = gpa.alloc(scripting.EnvWrite, taken.items.len) catch return;
    defer gpa.free(writes);
    // One pass per environment the runs wrote under (one, nearly always), each in run order.
    for (taken.items, 0..) |first, i| {
        if (!std.mem.eql(u8, first.ws, app.workspace_id())) continue; // its workspace is closed
        if (seen_env(taken.items[0..i], first.env, app.workspace_id())) continue;
        var n: usize = 0;
        for (taken.items[i..]) |q| {
            if (!std.mem.eql(u8, q.ws, first.ws) or !std.mem.eql(u8, q.env, first.env)) continue;
            writes[n] = .{ .op = q.op, .key = q.key, .value = q.value };
            n += 1;
        }
        // The run's own environment, even if another is active now; gone, the writes are dropped.
        script_run.persist_env_to(app.var_store, first.env, writes[0..n]);
    }
    app.vars_epoch +%= 1; // the panel shows what the run set
}

fn seen_env(before: []const QueuedWrite, env: []const u8, ws: []const u8) bool {
    for (before) |q| {
        if (std.mem.eql(u8, q.ws, ws) and std.mem.eql(u8, q.env, env)) return true;
    }
    return false;
}

// A detached run (panel closed) may still have a live worker: retire() marks it for freeing;
// reap() (called each frame) frees the ones whose worker has exited.

var retired: std.ArrayList(*RunState) = .empty;

pub fn retire(rs: *RunState) void {
    retired.append(std.heap.page_allocator, rs) catch rs.destroy();
}

// A worker that may still read or write the app's variable store, the active run's or a
// retired one's. While one does, the store must not be replaced under it.
pub fn any_alive(active: ?*RunState) bool {
    if (active) |rs| if (rs.alive.load(.acquire)) return true;
    for (retired.items) |rs| if (rs.alive.load(.acquire)) return true;
    return false;
}

// Stop every run still going, the active one and retired ones, and wait up to `ms` for their
// workers to finish what they write to the variable store. False when one is still running.
pub fn stop_and_wait(active: ?*RunState, ms: u64) bool {
    if (active) |rs| if (rs.alive.load(.acquire)) rs.request_stop();
    for (retired.items) |rs| if (rs.alive.load(.acquire)) rs.request_stop();
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    var waited: u64 = 0;
    while (any_alive(active)) : (waited += 10) {
        if (waited >= ms) return false;
        std.Io.sleep(threaded.io(), std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    return true;
}

pub fn reap() void {
    var i: usize = 0;
    while (i < retired.items.len) {
        const rs = retired.items[i];
        if (rs.alive.load(.acquire)) {
            i += 1;
        } else {
            _ = retired.swapRemove(i);
            rs.destroy();
        }
    }
}

const testing = std.testing;
const seed_fixture = @import("../store/seed_fixture.zig");
const test_dir = @import("../store/test_dir.zig");

// Two SSE requests at the top and one in a folder: the runner skips streaming protocols, so a
// worker completes with no network and no scripting engine (scripts default on, but skipped
// requests never run them).
fn sse(id: []const u8, name: []const u8) model.Request {
    return .{ .id = id, .name = name, .protocol = .sse, .method = .GET, .url = "https://example.com" };
}

const fixture_ws: model.Workspace = .{ .id = "ws", .name = "WS", .collections = &.{.{
    .id = "c1",
    .name = "Skips",
    .requests = &.{ sse("a", "A"), sse("b", "B") },
    .folders = &.{
        .{ .id = "f1", .name = "Sub", .requests = &.{sse("c", "C")} },
        .{ .id = "f2", .name = "Empty" },
    },
}} };

// A minimal App is heavy to construct; set the fields start() reads directly.
fn fixture_app(app: *App, sys: Sys, store: *Store) void {
    app.sys = sys;
    app.store = store;
    app.workspace = store.workspace;
    app.vars_ok = false;
    app.settings = .{};
    app.env_name = "";
    app.file_consent = .{}; // the run copies what it allows
    // The git probe already answered: a local workspace, nothing to ask git here.
    app.git_probe = .{ .answer = false, .stale = false };
    app.git_probe.ws_len = @intCast(store.workspace.id.len);
    @memcpy(app.git_probe.ws_buf[0..store.workspace.id.len], store.workspace.id);
    app.git_probe.at_ns = std.Io.Timestamp.now(sys.io, .awake).nanoseconds;
}

// Wait for the worker to finish before anything it uses goes: it warms its own scripting
// engine (register_std, ~ms) then skips the requests, but under load (several builds at
// once) that can take seconds. Destroying the run under a live worker would kill the test
// process without a word, so a worker still running after a minute is reported as a hang.
fn wait_done(io: std.Io, rs: *RunState) void {
    var waited: usize = 0;
    while (rs.alive.load(.acquire)) : (waited += 1) {
        if (waited == 6000) @panic("collection run worker still running after 60s");
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
}

test "run a collection of skip-only requests on the worker, progress lands in RunState" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const sys: Sys = .{ .gpa = testing.allocator, .io = threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [256]u8 = undefined;
    const dir = test_dir.path(sys.io, "dov-runcol-test", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    try seed_fixture.write(sys, dir, fixture_ws);
    var store = try Store.open(sys, dir);
    defer store.deinit();
    var app: App = undefined;
    fixture_app(&app, sys, &store);

    const rs = try start(&app, "c1", .{ .delay_ms = 1, .bail = true });
    wait_done(threaded.io(), rs);
    defer rs.destroy();

    try testing.expectEqual(@as(u32, 1), rs.cfg.delay_ms);
    try testing.expect(rs.cfg.bail);
    try testing.expectEqualStrings("Skips", rs.coll_name);
    try testing.expectEqualStrings("c1", rs.target_id);
    const snap = rs.snapshot();
    try testing.expect(snap.done);
    // A skipped stream is no failure, so bail lets the run go on to the end.
    try testing.expectEqual(@as(u32, 3), snap.finished);
    try testing.expectEqual(@as(u32, 3), snap.skipped);
    try testing.expectEqual(@as(u32, 0), snap.passed);
    try testing.expectEqual(@as(u32, 0), snap.failed);
}

test "a folder runs only its own requests and is named by its path" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const sys: Sys = .{ .gpa = testing.allocator, .io = threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [256]u8 = undefined;
    const dir = test_dir.path(sys.io, "dov-runcol-folder", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    try seed_fixture.write(sys, dir, fixture_ws);
    var store = try Store.open(sys, dir);
    defer store.deinit();
    var app: App = undefined;
    fixture_app(&app, sys, &store);

    const rs = try start(&app, "f1", .{ .iterations = 2 });
    wait_done(threaded.io(), rs);
    defer rs.destroy();

    try testing.expectEqualStrings("Skips / Sub", rs.coll_name);
    try testing.expectEqual(@as(u32, 0), rs.cfg.delay_ms);
    try testing.expect(!rs.cfg.bail);
    try testing.expectEqual(@as(u32, 2), rs.opts.iterations);
    const snap = rs.snapshot();
    try testing.expectEqual(@as(u32, 2), snap.finished); // its one request, twice
    try testing.expectEqualStrings("Skips / Sub / C", rs.nth(0).?.name);

    try testing.expectError(error.NotFound, start(&app, "gone", .{}));
    try testing.expectError(error.NoRequests, start(&app, "f2", .{}));

    // Data rows drive the iterations and are the run's own copy.
    var row_a = [_]engine.DataKV{.{ .name = "id", .value = "1" }};
    var row_b = [_]engine.DataKV{.{ .name = "id", .value = "2" }};
    const rows = [_]engine.DataRow{ &row_a, &row_b };
    const rd = try start(&app, "f1", .{ .data = &rows, .data_name = "ids.csv" });
    row_a[0].value = "changed";
    wait_done(threaded.io(), rd);
    defer rd.destroy();
    try testing.expectEqual(@as(usize, 2), rd.cfg.data.?.len);
    try testing.expectEqualStrings("1", rd.cfg.data.?[0][0].value);
    try testing.expectEqualStrings("ids.csv", rd.opts.data_name);
    try testing.expectEqual(@as(u32, 2), rd.snapshot().finished);
    try testing.expectEqualStrings("Skips / Sub", rd.item_of(rd.nth(0).?.id).?.path);
}

test "stop_and_wait: nothing running is stopped at once" {
    try testing.expect(stop_and_wait(null, 0));
}
