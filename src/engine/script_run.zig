// Bridges the send loop to the script engine: converts a model.Request/ResponseRecord into the
// scripting Input, runs the pre/post script, applies a pre-script's request mutations back onto
// the effective request, and shapes the console/tests into the response's sub-tab types. Runs
// headless off a ScriptCtx, so both the send loop and the collection runner drive it.

const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const model = @import("../model/root.zig");
const url_query = @import("../model/url_query.zig");
const VarStore = @import("../store/VarStore.zig");
const cookies = @import("../net/http/cookies.zig");
const scripting = @import("../scripting/engine.zig");

const RR = model.ResponseRecord;

pub const EnvSink = struct {
    ctx: *anyopaque,
    put: *const fn (*anyopaque, []const scripting.EnvWrite) void,
};

// The app state the bridge needs, by value so it runs without *App. Without a var_store (a CLI run
// with no encrypted store) env writes are no-ops. Without an engine it uses the warm main-thread
// one; a background caller passes its own Runner so it never races the main thread's.
pub const ScriptCtx = struct {
    sys: Sys,
    var_store: ?*VarStore = null,
    // Set off the UI thread (a collection run): environment writes go here instead of the store,
    // which only the UI thread writes.
    env_sink: ?EnvSink = null,
    engine: ?*scripting.Runner = null,
    enabled: bool,
    halt_on_error: bool,
    timeout_ms: u32,
};

// Console + test lines a script produced, in the response's sub-tab shape.
pub const Output = struct {
    console: []const RR.ConsoleEntry = &.{},
    tests: []const RR.TestResult = &.{},
    failed: bool = false, // pre-request script threw or exhausted its budget (halt-on-error check)
    err: []const u8 = "", // its message, for the abort toast
    // A pre-request script's variables and environment writes, which fill this request's
    // {{name}}s (overlay); duped into the output arena.
    vars: []const scripting.VarData = &.{},
    env: []const scripting.EnvWrite = &.{},
};

// A post-script's inputs, captured on the main thread at send time so poll() can run the
// post-script against the delivered response. Self-contained (all bytes duped into its arena).
pub const PostInput = struct {
    src: []const u8 = "",
    request: scripting.ReqData = .{},
    variables: []const scripting.VarData = &.{},
    cookies: []const scripting.CookieIn = &.{},
};

// One warm engine for the whole process, reused across sends (register_std runs once, not per
// send). Main-thread only: both pre (start) and post (poll) run here. Lazily created; the engine
// heap is reclaimed at process exit.
var g_runner: ?scripting.Runner = null;

fn runner(gpa: std.mem.Allocator) ?*scripting.Runner {
    if (g_runner == null) g_runner = scripting.Runner.init(gpa) catch return null;
    return &(g_runner.?);
}

// The Script-timeout setting is a per-stage instruction budget; 5,000 ms maps to the engine's
// default (50M). A runaway loop exhausts this and the run reports `.timeout`.
const budget_per_ms: u64 = 10_000;
fn script_budget(sc: ScriptCtx) u64 {
    return @as(u64, sc.timeout_ms) * budget_per_ms;
}

// Pre-create the engine at boot (from the main thread) so the first scripted send skips the
// register_std warmup. Best-effort: a failure leaves the lazy path to retry.
pub fn warm(gpa: std.mem.Allocator) void {
    _ = runner(gpa);
}

// Run the pre-request script (if any). Mutates `eff` in place with url/method/headers/body the
// script set (allocated in `arena`, which must outlive the send's build step). Returns the
// console/tests (also in `arena`) to attach to the eventual response. Env/cookie writes are
// applied through apply_writes.
pub fn run_pre(sc: ScriptCtx, eff: *model.Request, map: VarStore.Map, arena: std.mem.Allocator) Output {
    if (blank(eff.script.pre_request)) return .{};
    const rn = sc.engine orelse (runner(sc.sys.gpa) orelse return .{});
    var scratch = std.heap.ArenaAllocator.init(sc.sys.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const r = rn.run(sa, .{
        .source = eff.script.pre_request,
        .stage = .pre,
        .now_ms = now_ms(sc.sys),
        .budget = script_budget(sc),
        .request = req_to_data(sa, eff),
        .variables = vars_from_map(sa, map),
        .environment = vars_from_map(sa, map),
        .cookies = cookies_snapshot(sa),
    });
    if (r.request_out) |out| apply_request(arena, eff, out);
    apply_writes(sc, r);
    var out = shape(arena, r, "Pre");
    // The pre-request stage is setup, before any response: its test()s don't count, and say so.
    if (out.tests.len > 0) out.console = with_line(arena, out.console, .{
        .level = .warn,
        .stage = "Pre",
        .timestamp_ms = now_ms(sc.sys),
        .args = &.{PRE_TESTS_NOTE},
    });
    out.tests = &.{};
    out.failed = r.outcome != .ok;
    if (out.failed) out.err = arena.dupe(u8, r.err_message) catch "";
    out.vars = dupe_vars(arena, r.variables_out orelse &.{});
    out.env = dupe_env(arena, r.env_writes);
    return out;
}

fn dupe_vars(a: std.mem.Allocator, vars: []const scripting.VarData) []const scripting.VarData {
    const out = a.alloc(scripting.VarData, vars.len) catch return &.{};
    for (vars, out) |v, *o| o.* = .{
        .name = a.dupe(u8, v.name) catch "",
        .value = a.dupe(u8, v.value) catch "",
    };
    std.debug.assert(out.len == vars.len);
    return out;
}

fn dupe_env(a: std.mem.Allocator, writes: []const scripting.EnvWrite) []const scripting.EnvWrite {
    const out = a.alloc(scripting.EnvWrite, writes.len) catch return &.{};
    for (writes, out) |w, *o| o.* = .{
        .op = w.op,
        .key = a.dupe(u8, w.key) catch "",
        .value = a.dupe(u8, w.value) catch "",
    };
    std.debug.assert(out.len == writes.len);
    return out;
}

// The variables this request substitutes with, after its pre-request script: `map` with the
// environment the script set (or unset), then the dover.variables it changed. A key keeps its
// secret flag. Out of memory, `map`.
pub fn overlay(a: std.mem.Allocator, map: VarStore.Map, pre: Output) VarStore.Map {
    if (pre.vars.len == 0 and pre.env.len == 0) return map;
    var out = map.clone(a) catch return map;
    for (pre.env) |w| switch (w.op) {
        .set => put(a, &out, w.key, w.value),
        .unset => _ = out.remove(w.key),
        .clear => {},
    };
    // dover.variables starts as the resolved map: only what the script changed goes over.
    for (pre.vars) |v| {
        if (map.get(v.name)) |orig| if (std.mem.eql(u8, orig.value, v.value)) continue;
        put(a, &out, v.name, v.value);
    }
    std.debug.assert(pre.vars.len > 0 or pre.env.len > 0);
    return out;
}

fn put(a: std.mem.Allocator, map: *VarStore.Map, key: []const u8, value: []const u8) void {
    std.debug.assert(map.count() < std.math.maxInt(u32));
    if (map.get(key)) |cur| if (std.mem.eql(u8, cur.value, value)) return;
    const secret = if (map.get(key)) |cur| cur.secret else false;
    map.put(a, key, .{ .value = value, .secret = secret }) catch return;
    std.debug.assert(map.contains(key));
}

// Snapshot the post-script inputs at send time (into `arena` = the request arena) so the worker
// can run it against the response without touching main-thread state. No-op src when empty.
pub fn capture_post(eff: *const model.Request, map: VarStore.Map, arena: std.mem.Allocator) PostInput {
    return capture_src(eff.script.post_response, eff, map, arena);
}

// Snapshot an arbitrary response-stage script's inputs (used by gRPC for its On Message / After
// Response hooks, which share the post machinery but come from different Script fields).
pub fn capture_src(src: []const u8, eff: *const model.Request, map: VarStore.Map, arena: std.mem.Allocator) PostInput {
    if (blank(src)) return .{};
    return .{
        .src = arena.dupe(u8, src) catch "",
        .request = req_to_data(arena, eff),
        .variables = vars_from_map(arena, map),
        .cookies = cookies_snapshot(arena),
    };
}

// Run the captured post-script against the delivered response (on the main thread, in poll, via
// the warm engine). Returns its console/tests (allocated in `arena`, the response arena).
pub fn run_post(sc: ScriptCtx, p: PostInput, rec: *const RR, arena: std.mem.Allocator) Output {
    return run_post_stage(sc, p, rec, arena, "Post");
}

// As run_post, but with a caller-chosen stage label for the console/test rows (gRPC uses "Message"
// for its On Message hook and "Response" for After Response).
pub fn run_post_stage(sc: ScriptCtx, p: PostInput, rec: *const RR, arena: std.mem.Allocator, stage: []const u8) Output {
    if (blank(p.src)) return .{};
    const rn = sc.engine orelse (runner(sc.sys.gpa) orelse return .{});
    var scratch = std.heap.ArenaAllocator.init(sc.sys.gpa);
    defer scratch.deinit();
    const r = rn.run(scratch.allocator(), .{
        .source = p.src,
        .stage = .post,
        .now_ms = now_ms(sc.sys),
        .budget = script_budget(sc),
        .request = p.request,
        .response = resp_to_data(scratch.allocator(), rec),
        .variables = p.variables,
        .environment = p.variables,
        .cookies = p.cookies,
    });
    apply_writes(sc, r);
    return shape(arena, r, stage);
}

// Concatenate two runs' console/tests into `a` (pre first, then post), deep-copying each line so
// the result is self-contained: pre's strings live in a slot arena freed right after.
pub fn merge(a: std.mem.Allocator, pre: Output, post: Output) Output {
    const con = a.alloc(RR.ConsoleEntry, pre.console.len + post.console.len) catch return .{};
    for (pre.console, 0..) |e, i| con[i] = dup_console(a, e);
    for (post.console, 0..) |e, i| con[pre.console.len + i] = dup_console(a, e);
    const tst = a.alloc(RR.TestResult, pre.tests.len + post.tests.len) catch return .{ .console = con };
    for (pre.tests, 0..) |t, i| tst[i] = dup_test(a, t);
    for (post.tests, 0..) |t, i| tst[pre.tests.len + i] = dup_test(a, t);
    return .{ .console = con, .tests = tst };
}

fn dup_console(a: std.mem.Allocator, e: RR.ConsoleEntry) RR.ConsoleEntry {
    return .{ .level = e.level, .stage = e.stage, .timestamp_ms = e.timestamp_ms, .args = dup_args(a, e.args) };
}

fn dup_args(a: std.mem.Allocator, args: []const []const u8) []const []const u8 {
    const out = a.alloc([]const u8, args.len) catch return &.{};
    for (args, 0..) |s, i| out[i] = a.dupe(u8, s) catch "";
    return out;
}
fn dup_test(a: std.mem.Allocator, t: RR.TestResult) RR.TestResult {
    return .{ .name = a.dupe(u8, t.name) catch "", .passed = t.passed, .stage = t.stage, .err = a.dupe(u8, t.err) catch "", .skipped = t.skipped };
}

// Persist a run's queued writes: dover.environment.set/unset -> the active environment's vars in
// VarStore (saved to disk); dover.cookies.* -> the in-memory jar (process-lived, never on disk, by
// design). The send loop runs both on the main thread; a collection run's worker
// passes env_sink, so its environment writes reach the store through the UI thread.
fn apply_writes(sc: ScriptCtx, r: scripting.Result) void {
    apply_env(sc, r.env_writes);
    apply_cookies(sc, r.cookie_writes);
}

fn apply_env(sc: ScriptCtx, writes: []const scripting.EnvWrite) void {
    if (writes.len == 0) return;
    if (sc.env_sink) |s| return s.put(s.ctx, writes);
    const vs = sc.var_store orelse return; // no store: env writes are no-ops
    persist_env(vs, writes);
}

// Write script environment writes into the active environment and save. UI thread (or a CLI run).
pub fn persist_env(vs: *VarStore, writes: []const scripting.EnvWrite) void {
    persist_env_to(vs, vs.active_environment, writes);
}

// As persist_env, into a given environment; dropped if it is gone ("" = none: nowhere to persist).
pub fn persist_env_to(vs: *VarStore, env: []const u8, writes: []const scripting.EnvWrite) void {
    if (env.len == 0) return;
    for (vs.environments.items) |e| {
        if (std.mem.eql(u8, e.id, env)) break;
    } else return;
    const gpa = vs.sys.gpa;
    var last = coalesce(gpa, writes) catch return;
    defer last.deinit(gpa);
    if (last.count() == 0) return;
    const over = gpa.alloc(VarStore.EnvOver, last.count()) catch return;
    defer gpa.free(over);
    for (last.keys(), last.values(), over) |k, v, *o| o.* = .{ .key = k, .value = v };
    vs.set_env_values(env, over) catch {}; // one edit, one save, however many writes
}

// The last write per key (null: unset), in the order keys were first written. Borrows `writes`.
pub fn coalesce(gpa: std.mem.Allocator, writes: []const scripting.EnvWrite) !std.StringArrayHashMapUnmanaged(?[]const u8) {
    var last: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
    errdefer last.deinit(gpa);
    for (writes) |w| switch (w.op) {
        .set => try last.put(gpa, w.key, w.value),
        .unset => try last.put(gpa, w.key, null),
        .clear => {},
    };
    std.debug.assert(last.count() <= writes.len);
    return last;
}

fn apply_cookies(sc: ScriptCtx, writes: []const scripting.CookieWrite) void {
    if (writes.len == 0) return;
    const jar = cookies.jar();
    const gpa = sc.sys.gpa;
    const now = now_ms(sc.sys);
    for (writes) |w| switch (w.op) {
        .clear => jar.clear(gpa),
        .unset => remove_cookie(sc, jar, w.name),
        .set => set_cookie(sc, jar, w, now),
    };
}

// Set a cookie via the jar's Set-Cookie path so parsing/duping/ownership match a real response.
// A script cookie must name its domain (opts.domain): the jar keys cookies by host.
fn set_cookie(sc: ScriptCtx, jar: *cookies.Jar, w: scripting.CookieWrite, now: i64) void {
    var scratch = std.heap.ArenaAllocator.init(sc.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const Opts = struct { domain: []const u8 = "", path: []const u8 = "/", secure: bool = false };
    const o = std.json.parseFromSliceLeaky(Opts, a, if (w.opts_json.len > 0) w.opts_json else "{}", .{ .ignore_unknown_fields = true }) catch Opts{};
    if (o.domain.len == 0) return; // can't place a cookie without a domain
    const path = if (o.path.len > 0) o.path else "/";
    const line = std.fmt.allocPrint(a, "{s}={s}; Path={s}{s}", .{ w.name, w.value, path, if (o.secure) "; Secure" else "" }) catch return;
    const headers = [_]RR.Header{.{ .key = "Set-Cookie", .value = line }};
    jar.set_from_response(sc.sys.gpa, o.domain, path, &headers, now);
}

fn remove_cookie(sc: ScriptCtx, jar: *cookies.Jar, name: []const u8) void {
    var scratch = std.heap.ArenaAllocator.init(sc.sys.gpa);
    defer scratch.deinit();
    for (jar.snapshot(scratch.allocator())) |c| {
        if (std.mem.eql(u8, c.name, name)) jar.remove(sc.sys.gpa, c.name, c.domain, c.path);
    }
}

fn blank(s: []const u8) bool {
    return std.mem.trim(u8, s, " \t\r\n").len == 0;
}

// Whether a request carries any pre/post script. The send loop skips the whole script path (arena,
// engine, timing rows) when it doesn't.
pub fn has_scripts(req: *const model.Request) bool {
    return !blank(req.script.pre_request) or !blank(req.script.post_response);
}

// gRPC additionally has the On Message hook.
pub fn has_grpc_scripts(req: *const model.Request) bool {
    return has_scripts(req) or !blank(req.script.on_message);
}

fn now_ms(sys: Sys) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(sys.io, .real).nanoseconds, 1_000_000));
}

// Dupes strings into `a` (method/kind labels are static @tagName, no dupe) so the result can be
// captured for the worker after the request struct is gone.
fn req_to_data(a: std.mem.Allocator, req: *const model.Request) scripting.ReqData {
    var hs: std.ArrayListUnmanaged(scripting.KV) = .empty;
    for (req.headers) |h| if (h.enabled and h.key.len > 0) {
        hs.append(a, .{ .key = a.dupe(u8, h.key) catch "", .value = a.dupe(u8, h.value) catch "" }) catch {};
    };
    return .{
        .url = full_url(a, req),
        .method = req.method.label(),
        .headers = hs.items,
        .body_raw = a.dupe(u8, req.body.raw_text) catch "",
        .body_kind = model.Body.kind_label(req.body.kind),
    };
}

fn resp_to_data(a: std.mem.Allocator, rec: *const RR) scripting.RespData {
    var hs: std.ArrayListUnmanaged(scripting.KV) = .empty;
    for (rec.headers) |h| hs.append(a, .{ .key = h.key, .value = h.value }) catch {};
    return .{
        .code = rec.status_code,
        .status_text = rec.status_text,
        .duration_ms = rec.duration_ms,
        .size = rec.size_bytes,
        .headers = hs.items,
        .body = rec.body_text,
    };
}

// The URL a script sees: the base with the table's enabled rows as its query, as it goes out.
fn full_url(a: std.mem.Allocator, req: *const model.Request) []const u8 {
    if (req.protocol == .grpc) return a.dupe(u8, req.url) catch "";
    return url_query.full(a, req.url, req.params) catch (a.dupe(u8, req.url) catch "");
}

// Apply a pre-script's read-back request onto `eff`. Strings are duped into `a`. A URL the script
// changed is the query's word: the table's enabled rows were in it, so only the disabled stay.
fn apply_request(a: std.mem.Allocator, eff: *model.Request, out: scripting.ReqData) void {
    if (!std.mem.eql(u8, out.url, full_url(a, eff))) {
        eff.url = a.dupe(u8, out.url) catch eff.url;
        var kept: std.ArrayList(model.KeyValueEntry) = .empty;
        for (eff.params) |r| if (!r.enabled) kept.append(a, r) catch {};
        eff.params = kept.items;
    }
    if (std.meta.stringToEnum(model.Method, out.method)) |m| eff.method = m;
    eff.body.raw_text = a.dupe(u8, out.body_raw) catch eff.body.raw_text;
    const hs = a.alloc(model.KeyValueEntry, out.headers.len) catch return;
    for (out.headers, 0..) |h, i| hs[i] = .{ .id = "", .key = a.dupe(u8, h.key) catch "", .value = a.dupe(u8, h.value) catch "", .enabled = true };
    eff.headers = hs;
}

fn vars_from_map(a: std.mem.Allocator, map: VarStore.Map) []const scripting.VarData {
    var out: std.ArrayListUnmanaged(scripting.VarData) = .empty;
    var it = map.iterator();
    while (it.next()) |e| out.append(a, .{ .name = a.dupe(u8, e.key_ptr.*) catch "", .value = a.dupe(u8, e.value_ptr.value) catch "" }) catch {};
    return out.items;
}

fn cookies_snapshot(a: std.mem.Allocator) []const scripting.CookieIn {
    const snap = cookies.jar().snapshot(a);
    const out = a.alloc(scripting.CookieIn, snap.len) catch return &.{};
    for (snap, 0..) |c, i| out[i] = .{ .name = c.name, .value = c.value, .domain = c.domain, .path = c.path };
    return out;
}

pub const PRE_TESTS_NOTE =
    "test() in a pre-request script isn't counted. Move it to Post-response.";

// `console` with `line` after it; as it was when there is no memory for the longer list.
fn with_line(
    a: std.mem.Allocator,
    console: []const RR.ConsoleEntry,
    line: RR.ConsoleEntry,
) []const RR.ConsoleEntry {
    std.debug.assert(line.args.len > 0);
    const out = a.alloc(RR.ConsoleEntry, console.len + 1) catch return console;
    @memcpy(out[0..console.len], console);
    out[console.len] = line;
    std.debug.assert(out.len == console.len + 1);
    return out;
}

fn shape(a: std.mem.Allocator, r: scripting.Result, stage: []const u8) Output {
    const con = a.alloc(RR.ConsoleEntry, r.console.len) catch return .{};
    for (r.console, 0..) |e, i| con[i] = .{
        .level = switch (e.level) {
            .log => .log,
            .info => .info,
            .warn => .warn,
            .err => .err,
        },
        .stage = stage,
        .timestamp_ms = e.timestamp_ms,
        .args = dup_args(a, e.args),
    };
    const tst = a.alloc(RR.TestResult, r.tests.len) catch return .{ .console = con };
    for (r.tests, 0..) |t, i| tst[i] = .{
        .name = a.dupe(u8, t.name) catch "",
        .passed = t.passed,
        .stage = stage,
        .err = a.dupe(u8, t.error_message) catch "",
    };
    return .{ .console = con, .tests = tst };
}

test "a post-response test() counts; a pre-request one is dropped with a console note" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rn = try scripting.Runner.init(t.allocator);
    defer rn.deinit();
    const sys: Sys = .{
        .gpa = t.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    const sc: ScriptCtx = .{
        .sys = sys,
        .engine = &rn,
        .enabled = true,
        .halt_on_error = false,
        .timeout_ms = 5000,
    };
    const map: VarStore.Map = .empty;
    var eff: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://x" };
    eff.script.pre_request = "test('pre', function () { expect(1).to.equal(1); });";
    const pre = run_pre(sc, &eff, map, a);
    try t.expectEqual(@as(usize, 0), pre.tests.len);
    try t.expectEqual(@as(usize, 1), pre.console.len);
    try t.expectEqualStrings(PRE_TESTS_NOTE, pre.console[0].args[0]);

    const src = "test('ok', function () { expect(1).to.equal(1); });";
    const rec: RR = .{ .status_code = 200, .status_text = "OK", .duration_ms = 1, .size_bytes = 0 };
    const post = run_post(sc, capture_src(src, &eff, map, a), &rec, a);
    try t.expectEqual(@as(usize, 1), post.tests.len);
    try t.expect(post.tests[0].passed);
    const both = merge(a, pre, post);
    try t.expectEqual(@as(usize, 1), both.tests.len); // what send and the runner show
}

test "what a pre-request script sets fills this request's variables" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rn = try scripting.Runner.init(t.allocator);
    defer rn.deinit();
    const sys: Sys = .{
        .gpa = t.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    const sc: ScriptCtx = .{
        .sys = sys,
        .engine = &rn,
        .enabled = true,
        .halt_on_error = false,
        .timeout_ms = 5000,
    };
    var map: VarStore.Map = .empty;
    try map.put(a, "TOKEN", .{ .value = "t1", .secret = true });
    try map.put(a, "NAME", .{ .value = "kept", .secret = false });
    try map.put(a, "GONE", .{ .value = "old", .secret = false });
    var eff: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://x" };
    eff.script.pre_request =
        \\dover.variables.set("orderRef", "ord_" + 7);
        \\dover.variables.set("count", 3);
        \\dover.environment.set("TOKEN", "t2");
        \\dover.environment.unset("GONE");
    ;
    const pre = run_pre(sc, &eff, map, a);
    try t.expect(!pre.failed);
    const send = overlay(a, map, pre);
    try t.expectEqualStrings("ord_7", send.get("orderRef").?.value);
    try t.expectEqualStrings("3", send.get("count").?.value); // as its string
    try t.expectEqualStrings("t2", send.get("TOKEN").?.value);
    try t.expect(send.get("TOKEN").?.secret); // a secret stays one
    try t.expectEqualStrings("kept", send.get("NAME").?.value);
    try t.expect(send.get("GONE") == null);
    try t.expect(map.get("orderRef") == null); // the resolved map itself is untouched
    const none = overlay(a, map, .{});
    try t.expectEqual(map.count(), none.count());
}

test "a script sees the URL with its query; one it rewrites carries the query, the table's off rows stay" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_]model.KeyValueEntry{
        .{ .id = "1", .key = "a", .value = "1" },
        .{ .id = "2", .key = "off", .value = "x", .enabled = false },
    };
    var eff: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://h/p#f", .params = &rows };
    try t.expectEqualStrings("https://h/p?a=1#f", full_url(a, &eff));
    // Left as it was: the table stays whole.
    apply_request(a, &eff, .{ .url = "https://h/p?a=1#f", .method = "GET" });
    try t.expectEqualStrings("https://h/p#f", eff.url);
    try t.expectEqual(@as(usize, 2), eff.params.len);
    // Rewritten: its query is what goes out, the enabled row no longer added to it.
    apply_request(a, &eff, .{ .url = "https://h/p?a=2", .method = "GET" });
    try t.expectEqualStrings("https://h/p?a=2", eff.url);
    try t.expectEqual(@as(usize, 1), eff.params.len);
    try t.expect(!eff.params[0].enabled);
}
