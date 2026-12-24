// Runs pre/post request scripts on the talas JS engine with the dover.* API (the same API as Dover
// Legacy's goja scripts). prelude.js builds dover.* over thin natives (natives.zig); data goes in
// as JSON (marshal.zig) and comes out through Result (types.zig).

const std = @import("std");
const talas = @import("talas");
const types = @import("types.zig");
const marshal = @import("marshal.zig");
const natives = @import("natives.zig");
const lib = @import("lib/root.zig");
const template_bind = @import("template_bind.zig");

// Public surface: build an Input, read a Result.
pub const Input = types.Input;
pub const Result = types.Result;
pub const Stage = types.Stage;
pub const Outcome = types.Outcome;
pub const Level = types.Level;
pub const WriteOp = types.WriteOp;
pub const ConsoleEntry = types.ConsoleEntry;
pub const TestResult = types.TestResult;
pub const EnvWrite = types.EnvWrite;
pub const CookieWrite = types.CookieWrite;
pub const ReqData = types.ReqData;
pub const RespData = types.RespData;
pub const VarData = types.VarData;
pub const CookieIn = types.CookieIn;
pub const KV = types.KV;
pub const default_budget = types.default_budget;

// The JS bootstrap: dover.* surface + the pure-JS libs (lodash/jsonpath) appended, run each request.
const prelude = @embedFile("prelude.js") ++ lib.js;

// A script's heap is about six times the response body (a 50 MB JSON body parsed and walked once
// peaks near 230 MB), never under the engine's default. A phone stays at the default: real memory
// runs to twice what the engine counts and the system kills an app near 1.4 GB, so a RangeError
// is the better failure.
const heap_floor: u64 = 256 << 20;
const heap_cap: u64 = if (is_touch) heap_floor else 1 << 30;
const is_touch = @import("builtin").abi.isAndroid() or @import("builtin").os.tag == .ios;

fn heap_budget(body_len: usize) u64 {
    return std.math.clamp(@as(u64, body_len) *| 6, heap_floor, heap_cap);
}

test "a script's heap budget follows the response size between the default and the device's cap" {
    try std.testing.expectEqual(heap_floor, heap_budget(0));
    try std.testing.expectEqual(heap_floor, heap_budget(10 << 20));
    try std.testing.expectEqual(@min(@as(u64, 6 * (60 << 20)), heap_cap), heap_budget(60 << 20));
    try std.testing.expectEqual(heap_cap, heap_budget(1 << 30));
    try std.testing.expectEqual(heap_cap, heap_budget(std.math.maxInt(usize)));
}

// A warm engine reused across sends, so a request skips the ~6ms register_std warmup. talas is
// one engine per thread, so the app keeps one on the main thread. Each run re-runs the prelude
// and wraps the user source so its top-level names never leak into the next request.
pub const Runner = struct {
    eng: talas.Engine,

    pub fn init(gpa: std.mem.Allocator) !Runner {
        var eng = try talas.Engine.init(gpa);
        errdefer eng.deinit();
        // Before anything can run: talas reads no OS entropy and panics on an unseeded
        // Math.random, so the seed comes from the OS CSPRNG, never the clock or a constant.
        var seed: [8]u8 = undefined;
        @import("lib/common.zig").fill_random(&seed);
        eng.set_random_seed(std.mem.readInt(u64, &seed, .little));
        std.debug.assert(eng.random_seeded);
        try talas.register_std(&eng);
        try natives.register(&eng);
        try lib.register(&eng); // dover.crypto, dover.uuid and the other namespace globals (__crypto, __uuid)
        try template_bind.register(&eng); // dover.template.* ({{$fn}} functions, imperative form)
        return .{ .eng = eng };
    }

    pub fn deinit(self: *Runner) void {
        self.eng.deinit();
    }

    // Run one script. `arena` owns the returned Result's memory (must outlive the caller's read).
    pub fn run(self: *Runner, arena: std.mem.Allocator, input: Input) Result {
        var ctx = natives.Context{ .arena = arena, .stage = input.stage, .now_ms = input.now_ms };
        natives.active = &ctx;
        defer natives.active = null;
        defer self.eng.collect(); // drop this run's object graph before the next
        // Every exit leaves an empty queue: talas refuses every later run while a job or an
        // unreported rejection is left.
        defer self.discard_jobs(&ctx);

        const eng = &self.eng;
        eng.set_heap_bytes_max(heap_budget(if (input.response) |r| r.body.len else 0));
        eng.set_time(input.now_ms);
        var sink = Rejections{ .eng = eng, .ctx = &ctx };
        eng.set_unhandled_rejection_handler(Rejections.on_unhandled, &sink);
        inject(eng, "__stage", if (input.stage == .pre) "pre" else "post");
        if (input.request) |req| inject(eng, "__req_json", marshal.request(arena, req));
        if (input.response) |resp| inject(eng, "__resp_json", marshal.response(arena, resp));
        inject(eng, "__vars_json", marshal.var_map(arena, input.variables));
        inject(eng, "__env_json", marshal.var_map(arena, input.environment));
        inject(eng, "__cookies_json", marshal.cookies(arena, input.cookies));

        eng.set_instruction_budget(input.budget);
        eng.run(prelude) catch return collect(&ctx, .script_error, eng.err_message orelse "prelude failed");

        if (input.source.len == 0) return collect(&ctx, .ok, "");
        eng.set_instruction_budget(input.budget);
        // Wrap in an IIFE so the user's top-level vars/functions stay local: on a reused engine
        // they must not leak into the next request (SCRIPT mode alone leaks a script with functions).
        const wrapped = std.fmt.allocPrint(arena, "(function () {{\n{s}\n}})();", .{input.source}) catch input.source;
        const ran = eng.run_script(wrapped);
        const ran_message = eng.err_message;
        // The script's promise continuations run now, on what is left of its fuel, so a test an
        // async callback records counts for this request; a thrown script still drains.
        const drained = eng.run_pending_jobs();
        self.discard_jobs(&ctx); // before the Result takes the console, so a rejection it reports shows
        if (ran) |_| {} else |err| return finish(eng, arena, &ctx, input, outcome_of(err), ran_message orelse "script error");
        if (drained) |_| {} else |err| return finish(eng, arena, &ctx, input, outcome_of(err), eng.err_message orelse "script error");
        return finish(eng, arena, &ctx, input, .ok, "");
    }

    // A drain that ran out of fuel or jobs leaves the queue and any unhandled rejection behind.
    // Report the rejections, then drop both so the next run starts on an empty queue.
    fn discard_jobs(self: *Runner, ctx: *natives.Context) void {
        const eng = &self.eng;
        if (!eng.has_pending_jobs() and eng.jobs.unhandled.items.len == 0) return;
        for (eng.jobs.unhandled.items) |p| report_rejection(eng, ctx, p.result);
        eng.jobs.deinit(eng.base, &eng.heap);
        eng.jobs = .{};
        std.debug.assert(!eng.has_pending_jobs());
        std.debug.assert(eng.jobs.unhandled.items.len == 0);
    }
};

// The engine's unhandled-rejection hook for one run: a promise that rejected with nothing to catch
// it shows on that request's console, the way a browser reports it.
const Rejections = struct {
    eng: *talas.Engine,
    ctx: *natives.Context,

    fn on_unhandled(raw: *anyopaque, reason: talas.Value) void {
        const self: *Rejections = @ptrCast(@alignCast(raw));
        report_rejection(self.eng, self.ctx, reason);
    }
};

fn report_rejection(eng: *talas.Engine, ctx: *natives.Context, reason: talas.Value) void {
    var buf: [talas.inspect_bytes_max]u8 = undefined;
    natives.console_line(ctx, .err, &.{ "Uncaught (in promise)", rejection_text(eng, &buf, reason) });
}

// An Error reads as its message (with its name when the object carries one); any other value
// renders as the console would show it.
fn rejection_text(eng: *talas.Engine, buf: []u8, reason: talas.Value) []const u8 {
    const message = eng.get_property(reason, "message") orelse return buf[0..talas.render(buf, reason)];
    const text = talas.string_bytes(message) orelse return buf[0..talas.render(buf, reason)];
    const name = talas.string_bytes(eng.get_property(reason, "name") orelse return text) orelse return text;
    return std.fmt.bufPrint(buf, "{s}: {s}", .{ name, text }) catch text;
}

// Running out of fuel or draining too many jobs is a runaway script, the same as a loop that never
// ends; anything else is the script's own error.
fn outcome_of(err: talas.RunError) Outcome {
    return switch (err) {
        error.FuelExhausted, error.TooManyJobs => .timeout,
        else => .script_error,
    };
}

// One-shot: a fresh Runner per call. For tests + callers without a warm engine; the app uses a
// persistent Runner (App.script_runner) so a real send skips the engine warmup.
pub fn run(gpa: std.mem.Allocator, arena: std.mem.Allocator, input: Input) Result {
    var runner = Runner.init(gpa) catch return .{ .outcome = .script_error, .err_message = "engine init failed" };
    defer runner.deinit();
    return runner.run(arena, input);
}

// Collect + (pre-stage, on success) read the mutated request back off the JS object so the caller
// can apply it before sending.
fn finish(eng: *talas.Engine, arena: std.mem.Allocator, ctx: *natives.Context, input: Input, outcome: Outcome, err_message: []const u8) Result {
    var r = collect(ctx, outcome, err_message);
    if (outcome == .ok and input.stage == .pre and input.request != null) {
        eng.set_instruction_budget(input.budget);
        eng.run("var __rq_out = JSON.stringify(dover.__rq)") catch return r;
        const out = eng.globals.get("__rq_out") orelse return r;
        r.request_out = marshal.parse_request(arena, talas.string_bytes(out) orelse return r);
        r.variables_out = read_variables(eng, arena);
    }
    return r;
}

// dover.variables as the pre-request script left them, each value as its string, so what it set
// fills this request's {{name}}s. Null when they can't be read back.
fn read_variables(eng: *talas.Engine, arena: std.mem.Allocator) ?[]const VarData {
    const src =
        \\var __vars_out = (function (o) {
        \\  var r = {};
        \\  for (var k in o) if (o.hasOwnProperty(k)) r[k] = String(o[k]);
        \\  return JSON.stringify(r);
        \\})(dover.variables.toObject());
    ;
    eng.run(src) catch return null;
    const out = eng.globals.get("__vars_out") orelse return null;
    const json = talas.string_bytes(out) orelse return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return null;
    if (parsed != .object) return null;
    const list = arena.alloc(VarData, parsed.object.count()) catch return null;
    var it = parsed.object.iterator();
    var n: usize = 0;
    while (it.next()) |kv| : (n += 1) {
        const v = if (kv.value_ptr.* == .string) kv.value_ptr.string else "";
        list[n] = .{ .name = kv.key_ptr.*, .value = v };
    }
    std.debug.assert(n == list.len);
    return list;
}

fn inject(eng: *talas.Engine, name: []const u8, bytes: []const u8) void {
    const v = eng.make_string(bytes) catch return;
    eng.define_global(name, v) catch {};
}

fn collect(ctx: *natives.Context, outcome: Outcome, err_message: []const u8) Result {
    return .{
        .outcome = outcome,
        .err_message = err_message,
        .console = ctx.console.items,
        .tests = ctx.tests.items,
        .env_writes = ctx.env_writes.items,
        .cookie_writes = ctx.cookie_writes.items,
    };
}

test "console.log captures level + stringified args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{ .source = "console.log('hi', 1 + 2, {a:1})" });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(usize, 1), r.console.len);
    try std.testing.expectEqual(Level.log, r.console[0].level);
    try std.testing.expectEqual(@as(usize, 3), r.console[0].args.len);
    try std.testing.expectEqualStrings("hi", r.console[0].args[0]);
    try std.testing.expectEqualStrings("3", r.console[0].args[1]);
    try std.testing.expectEqualStrings("{\"a\":1}", r.console[0].args[2]);
}

test "console levels map (warn/error/info/debug)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source = "console.warn('w'); console.error('e'); console.info('i'); console.debug('d')",
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(usize, 4), r.console.len);
    try std.testing.expectEqual(Level.warn, r.console[0].level);
    try std.testing.expectEqual(Level.err, r.console[1].level);
    try std.testing.expectEqual(Level.info, r.console[2].level);
    try std.testing.expectEqual(Level.log, r.console[3].level); // debug shows as log
}

test "dover.request reads url/method/header/body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source = "console.log(dover.request.url, req.method, req.headers.get('x-test'), req.body.raw)",
        .request = .{ .url = "https://x/y", .method = "POST", .headers = &.{.{ .key = "X-Test", .value = "1" }}, .body_raw = "hello" },
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    const a = r.console[0].args;
    try std.testing.expectEqualStrings("https://x/y", a[0]);
    try std.testing.expectEqualStrings("POST", a[1]);
    try std.testing.expectEqualStrings("1", a[2]); // header get is case-insensitive
    try std.testing.expectEqualStrings("hello", a[3]);
}

test "dover.request pre-stage mutations take effect" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source = "req.url = 'https://z'; req.headers.set('Authorization', 'Bearer t'); console.log(req.url, req.headers.get('authorization'))",
        .request = .{ .url = "https://x", .method = "GET" },
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("https://z", r.console[0].args[0]);
    try std.testing.expectEqualStrings("Bearer t", r.console[0].args[1]);
}

test "dover.response reads code/status/json (post-stage)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .stage = .post,
        .source = "console.log(res.code, res.status, dover.response.json().a)",
        .response = .{ .code = 200, .status_text = "OK", .body = "{\"a\":42}" },
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("200", r.console[0].args[0]);
    try std.testing.expectEqualStrings("OK", r.console[0].args[1]);
    try std.testing.expectEqualStrings("42", r.console[0].args[2]);
}

test "dover.request post-stage setter throws (request already sent)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .stage = .post,
        .source = "req.url = 'nope'",
        .request = .{ .url = "https://x" },
    });
    try std.testing.expectEqual(Outcome.script_error, r.outcome);
}

test "dover.variables get + transient set (no queue)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source = "console.log(vars.get('token'), vars.has('nope')); vars.set('x', '1'); console.log(vars.get('x'))",
        .variables = &.{.{ .name = "token", .value = "abc" }},
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("abc", r.console[0].args[0]);
    try std.testing.expectEqualStrings("false", r.console[0].args[1]);
    try std.testing.expectEqualStrings("1", r.console[1].args[0]);
    try std.testing.expectEqual(@as(usize, 0), r.env_writes.len); // variables never queue
}

test "dover.environment set/unset queue writes for the host to persist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source = "console.log(env.get('BASE')); env.set('TOKEN', 't1'); env.unset('BASE')",
        .environment = &.{.{ .name = "BASE", .value = "https://x" }},
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("https://x", r.console[0].args[0]);
    try std.testing.expectEqual(@as(usize, 2), r.env_writes.len);
    try std.testing.expectEqual(WriteOp.set, r.env_writes[0].op);
    try std.testing.expectEqualStrings("TOKEN", r.env_writes[0].key);
    try std.testing.expectEqualStrings("t1", r.env_writes[0].value);
    try std.testing.expectEqual(WriteOp.unset, r.env_writes[1].op);
    try std.testing.expectEqualStrings("BASE", r.env_writes[1].key);
}

test "dover.cookies get + set queues a cookie write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source = "console.log(cookies.get('sid')); cookies.set('theme', 'dark', {path:'/app'})",
        .cookies = &.{.{ .name = "sid", .value = "s1", .domain = "x.com", .path = "/" }},
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("s1", r.console[0].args[0]);
    try std.testing.expectEqual(@as(usize, 1), r.cookie_writes.len);
    try std.testing.expectEqual(WriteOp.set, r.cookie_writes[0].op);
    try std.testing.expectEqualStrings("theme", r.cookie_writes[0].name);
    try std.testing.expectEqualStrings("dark", r.cookie_writes[0].value);
}

test "dover.test records pass/fail with the assertion message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\test('passes', function () { expect(1 + 1).to.equal(2); });
        \\test('fails', function () { expect(3).to.equal(4); });
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(usize, 2), r.tests.len);
    try std.testing.expectEqualStrings("passes", r.tests[0].name);
    try std.testing.expect(r.tests[0].passed);
    try std.testing.expect(!r.tests[1].passed);
    try std.testing.expect(std.mem.indexOf(u8, r.tests[1].error_message, "to equal") != null);
}

test "an assertion that fails inside a forEach or map callback fails its test" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\test('forEach', function () { [1, -2].forEach(function (n) { expect(n).to.be.above(0); }); });
        \\test('map', function () { [1].map(function (n) { expect(n).to.equal(2); }); });
        \\test('call', function () { (function () { expect(1).to.equal(2); }).call(null); });
        \\test('undefined', function () { [1].forEach(function () { throw undefined; }); });
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(usize, 4), r.tests.len);
    for (r.tests) |t| try std.testing.expect(!t.passed);
}

test "everyday script patterns: counters on keys, per-iteration let, defaults, async errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\test('counts[k]++', function () {
        \\  var counts = {}; ['a', 'b', 'a'].forEach(function (k) { counts[k] = counts[k] || 0; counts[k]++; });
        \\  expect(counts.a).to.equal(2); expect(counts.b).to.equal(1);
        \\});
        \\test('for let closures', function () {
        \\  var fs = []; for (let i = 0; i < 3; i++) fs.push(() => i);
        \\  expect(fs.map(f => f()).join(',')).to.equal('0,1,2');
        \\});
        \\test('arrow defaults and rest', function () {
        \\  const f = (a = 1, { b } = { b: 2 }, ...rest) => a + b + rest.length;
        \\  expect(f()).to.equal(3); expect(f(10, { b: 0 }, 1, 2)).to.equal(12);
        \\});
        \\test('typeof +x and function names', function () {
        \\  var x = '5'; expect(typeof +x).to.equal('number');
        \\  const named = () => 1; expect(named.name).to.equal('named');
        \\});
        \\test('big JSON dictionary', function () {
        \\  var o = {}; for (var i = 0; i < 1000; i++) o['id' + i] = i;
        \\  expect(Object.keys(JSON.parse(JSON.stringify(o))).length).to.equal(1000);
        \\});
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(usize, 5), r.tests.len);
    for (r.tests) |t| try std.testing.expect(t.passed);
}

test "scripts at app scale: big arrays and objects, long appends, class expressions, errors that name the callee" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\test('a hundred thousand rows', function () {
        \\  var rows = []; for (var i = 0; i < 100000; i++) rows.push({ id: i });
        \\  expect(rows.length).to.equal(100000); expect(rows.filter(r => r.id % 2).length).to.equal(50000);
        \\  expect('x'.repeat(100000).split('').length).to.equal(100000);
        \\});
        \\test('an object with thousands of keys', function () {
        \\  var o = {}; for (var i = 0; i < 5000; i++) o['k' + i] = i;
        \\  expect(Object.keys(JSON.parse(JSON.stringify(o))).length).to.equal(5000);
        \\});
        \\test('a long string built by appends', function () {
        \\  var s = ''; for (var i = 0; i < 50000; i++) s += 'ab';
        \\  expect(s.length).to.equal(100000);
        \\});
        \\test('class expressions', function () {
        \\  const make = () => class { hi() { return 'hi'; } };
        \\  const o = { K: class extends make() { hi() { return super.hi() + '!'; } } };
        \\  expect(new o.K().hi()).to.equal('hi!');
        \\});
        \\test('errors name the callee', function () {
        \\  var o = {}, m = ''; try { o.missing(); } catch (e) { m = e.message; }
        \\  expect(m).to.equal('o.missing is not a function');
        \\  try { for (var x of 5) {} } catch (e) { m = e.message; }
        \\  expect(m).to.equal('5 is not iterable');
        \\});
        \\test('a let before its line is a ReferenceError', function () {
        \\  var name = ''; try { early; let early = 1; } catch (e) { name = e.name; }
        \\  expect(name).to.equal('ReferenceError');
        \\});
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(usize, 6), r.tests.len);
    for (r.tests) |t| try std.testing.expect(t.passed);
}

test "expect matchers: eql, above, not, status" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .stage = .post,
        .source =
        \\test('deep', function () { expect({a:[1,2]}).to.eql({a:[1,2]}); });
        \\test('above', function () { expect(res.responseTime).to.be.above(-1); });
        \\test('not', function () { expect(1).to.not.equal(2); });
        \\test('status', function () { expect(res).to.have.status(200); });
        \\test('status-fail', function () { expect(res).to.have.status(404); });
        ,
        .response = .{ .code = 200, .status_text = "OK", .duration_ms = 12 },
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(usize, 5), r.tests.len);
    try std.testing.expect(r.tests[0].passed); // eql
    try std.testing.expect(r.tests[1].passed); // above
    try std.testing.expect(r.tests[2].passed); // not
    try std.testing.expect(r.tests[3].passed); // status 200
    try std.testing.expect(!r.tests[4].passed); // status 404 fails
}

test "expect covers the common chai words and headers/cookies answer has()" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .stage = .post,
        .source =
        \\test('deep', function () { expect({a:1}).to.deep.equal({a:1}); });
        \\test('chain words', function () { expect('abc').that.is.a('string').and; });
        \\test('ok exist', function () { expect(1).to.be.ok; expect(null).to.not.exist; expect(0).to.exist.and.not.ok; });
        \\test('length', function () { expect([1, 2]).to.have.lengthOf(2); expect('ab').to.have.length(2); });
        \\test('ranges', function () { expect(5).to.be.within(1, 9); expect(5).to.be.at.least(5); expect(5).to.be.at.most(5); expect(5).to.be.gt(4); expect(5).to.be.lt(6); });
        \\test('oneOf keys', function () { expect(2).to.be.oneOf([1, 2]); expect({a:1, b:2}).to.have.keys('a', 'b'); });
        \\test('include keys', function () { expect({a:1, b:2, c:3}).to.include.keys('a', 'b'); expect({a:1}).to.not.include.keys('z'); });
        \\test('property value', function () { expect({a: {b: 1}}).to.have.property('a').that.has.property('b').that.equals(1); });
        \\test('has', function () { expect(res.headers.has('content-type')).to.be.true; expect(req.headers.has('X-A')).to.be.true; expect(cookies.has('sid')).to.be.true; expect(cookies.has('nope')).to.be.false; });
        \\test('within fails', function () { expect(10).to.be.within(1, 9); });
        \\test('ok fails', function () { expect('').to.be.ok; });
        ,
        .request = .{ .url = "https://x", .headers = &.{.{ .key = "x-a", .value = "1" }} },
        .response = .{ .code = 200, .status_text = "OK", .headers = &.{.{ .key = "Content-Type", .value = "application/json" }} },
        .cookies = &.{.{ .name = "sid", .value = "abc" }},
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(usize, 11), r.tests.len);
    for (r.tests[0..9]) |t| {
        if (!t.passed) std.debug.print("{s}: {s}\n", .{ t.name, t.error_message });
        try std.testing.expect(t.passed);
    }
    try std.testing.expect(!r.tests[9].passed);
    try std.testing.expect(!r.tests[10].passed);
}

test "request headers add keeps an existing header of the same name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source = "req.headers.add('X-A', '2'); req.headers.set('X-B', '3'); req.headers.set('x-b', '4');",
        .request = .{ .url = "https://x", .headers = &.{.{ .key = "X-A", .value = "1" }} },
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    const h = r.request_out.?.headers;
    try std.testing.expectEqual(@as(usize, 3), h.len);
    try std.testing.expectEqualStrings("1", h[0].value);
    try std.testing.expectEqualStrings("2", h[1].value);
    try std.testing.expectEqualStrings("4", h[2].value);
}

test "pre-stage mutations read back into request_out for the host to apply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source = "req.url = 'https://z/new'; req.method = 'PUT'; req.headers.set('X-Sig', 'abc'); req.body.raw = 'payload'",
        .request = .{ .url = "https://x", .method = "GET", .headers = &.{.{ .key = "Host", .value = "x" }}, .body_raw = "old" },
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    const out = r.request_out orelse return error.NoReadback;
    try std.testing.expectEqualStrings("https://z/new", out.url);
    try std.testing.expectEqualStrings("PUT", out.method);
    try std.testing.expectEqualStrings("payload", out.body_raw);
    // original Host header kept + new X-Sig appended
    try std.testing.expectEqual(@as(usize, 2), out.headers.len);
    try std.testing.expectEqualStrings("X-Sig", out.headers[1].key);
    try std.testing.expectEqualStrings("abc", out.headers[1].value);
}

test "a warm Runner isolates runs (no var leak) and keeps the heap bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = try Runner.init(std.testing.allocator);
    defer runner.deinit();
    // Run 1 sets a top-level var (in a script that also declares a function).
    _ = runner.run(arena.allocator(), .{
        .source = "var leaked = 'secret'; dover.test('t', function () { expect(1).to.equal(1); });",
        .request = .{ .url = "https://one" },
    });
    // Run 2 must not see it, and its request is the fresh one, so reuse doesn't leak state.
    const r2 = runner.run(arena.allocator(), .{
        .source = "console.log(typeof leaked, req.url)",
        .request = .{ .url = "https://two" },
    });
    try std.testing.expectEqualStrings("undefined", r2.console[0].args[0]);
    try std.testing.expectEqualStrings("https://two", r2.console[0].args[1]);
    // Many runs don't accumulate objects on the shared heap.
    const base = runner.eng.gc_object_count();
    for (0..25) |_| _ = runner.run(arena.allocator(), .{ .source = "req.headers.set('a', 'b')", .request = .{ .url = "https://x" } });
    try std.testing.expect(runner.eng.gc_object_count() <= base + 6);
}

// A script that leaves a promise job queued must not break the warm engine: the next run on the
// same Runner has to start clean and pass.
fn expect_next_run_clean(runner: *Runner, arena: std.mem.Allocator) !void {
    const r = runner.run(arena, .{
        .source = "console.log('next'); test('next', function () { expect(1).to.equal(1); });",
        .request = .{ .url = "https://next" },
    });
    if (r.outcome != .ok) std.debug.print("next run: {s}\n", .{r.err_message});
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(usize, 1), r.console.len);
    try std.testing.expectEqualStrings("next", r.console[0].args[0]);
    try std.testing.expectEqual(@as(usize, 1), r.tests.len);
    try std.testing.expect(r.tests[0].passed);
    try std.testing.expect(r.request_out != null);
}

test "a then callback runs inside its own run and the next run on the warm Runner is clean" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = try Runner.init(std.testing.allocator);
    defer runner.deinit();
    for (0..2) |_| {
        const r = runner.run(arena.allocator(), .{
            .source = "Promise.resolve(7).then(function (n) { console.log('then', n); req.headers.set('X-Late', '1'); });",
            .request = .{ .url = "https://x" },
        });
        try std.testing.expectEqual(Outcome.ok, r.outcome);
        try std.testing.expectEqual(@as(usize, 1), r.console.len);
        try std.testing.expectEqualStrings("7", r.console[0].args[1]);
        const out = r.request_out orelse return error.NoReadback;
        try std.testing.expectEqualStrings("X-Late", out.headers[0].key);
        try expect_next_run_clean(&runner, arena.allocator());
    }
}

test "a test recorded by an async forEach callback after await counts for that run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = try Runner.init(std.testing.allocator);
    defer runner.deinit();
    for (0..2) |_| {
        const r = runner.run(arena.allocator(), .{
            .source =
            \\[1, 2].forEach(async function (n) {
            \\  await null;
            \\  test('late ' + n, function () { expect(n).to.equal(1); });
            \\});
            ,
        });
        try std.testing.expectEqual(Outcome.ok, r.outcome);
        try std.testing.expectEqual(@as(usize, 2), r.tests.len);
        try std.testing.expectEqualStrings("late 1", r.tests[0].name);
        try std.testing.expect(r.tests[0].passed);
        try std.testing.expectEqualStrings("late 2", r.tests[1].name);
        try std.testing.expect(!r.tests[1].passed);
        try expect_next_run_clean(&runner, arena.allocator());
    }
}

test "a script that awaits inside try catches the rejection and runs its finally" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = try Runner.init(std.testing.allocator);
    defer runner.deinit();
    for (0..2) |_| {
        const r = runner.run(arena.allocator(), .{
            .source =
            \\(async function () {
            \\  const steps = [];
            \\  try {
            \\    steps.push(await Promise.resolve('fetched'));
            \\    await Promise.reject(new Error('down'));
            \\    steps.push('not here');
            \\  } catch (e) {
            \\    steps.push('caught ' + e.message);
            \\  } finally {
            \\    steps.push('finally');
            \\  }
            \\  test('await in try', function () { expect(steps.join(',')).to.equal('fetched,caught down,finally'); });
            \\})();
            ,
        });
        try std.testing.expectEqual(Outcome.ok, r.outcome);
        try std.testing.expectEqual(@as(usize, 0), r.console.len);
        try std.testing.expectEqual(@as(usize, 1), r.tests.len);
        try std.testing.expect(r.tests[0].passed);
        try expect_next_run_clean(&runner, arena.allocator());
    }
}

test "an async throw shows as an unhandled rejection on its own run only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = try Runner.init(std.testing.allocator);
    defer runner.deinit();
    for (0..2) |_| {
        const r = runner.run(arena.allocator(), .{
            .source = "(async function () { await null; throw new Error('boom'); })();",
        });
        try std.testing.expectEqual(Outcome.ok, r.outcome);
        try std.testing.expectEqual(@as(usize, 1), r.console.len);
        try std.testing.expectEqual(Level.err, r.console[0].level);
        try std.testing.expectEqualStrings("Uncaught (in promise)", r.console[0].args[0]);
        try std.testing.expect(std.mem.indexOf(u8, r.console[0].args[1], "boom") != null);
        try expect_next_run_clean(&runner, arena.allocator());
    }
}

test "an await that never resolves ends the run and leaves the warm Runner clean" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = try Runner.init(std.testing.allocator);
    defer runner.deinit();
    for (0..2) |_| {
        const r = runner.run(arena.allocator(), .{
            .source = "(async function () { await new Promise(function () {}); console.log('never'); })(); console.log('sync');",
        });
        try std.testing.expectEqual(Outcome.ok, r.outcome);
        try std.testing.expectEqual(@as(usize, 1), r.console.len);
        try std.testing.expectEqualStrings("sync", r.console[0].args[0]);
        try expect_next_run_clean(&runner, arena.allocator());
    }
}

test "a promise job loop runs out of fuel as a timeout and the next run is clean" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = try Runner.init(std.testing.allocator);
    defer runner.deinit();
    for (0..2) |_| {
        const r = runner.run(arena.allocator(), .{
            .source =
            \\Promise.reject(new Error('left'));
            \\function spin() { Promise.resolve().then(function () { for (var i = 0; i < 50; i++) {} spin(); }); }
            \\spin();
            ,
            .budget = 200_000,
        });
        try std.testing.expectEqual(Outcome.timeout, r.outcome);
        try std.testing.expectEqual(@as(usize, 1), r.console.len);
        try std.testing.expectEqualStrings("Uncaught (in promise)", r.console[0].args[0]);
        try std.testing.expect(std.mem.indexOf(u8, r.console[0].args[1], "left") != null);
        try expect_next_run_clean(&runner, arena.allocator());
    }
}

test "a script that queues a job then throws or times out still leaves the next run clean" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runner = try Runner.init(std.testing.allocator);
    defer runner.deinit();
    const thrown = runner.run(arena.allocator(), .{
        .source = "Promise.resolve().then(function () { test('ran', function () {}); }); throw new Error('sync');",
    });
    try std.testing.expectEqual(Outcome.script_error, thrown.outcome);
    try std.testing.expectEqual(@as(usize, 1), thrown.tests.len);
    try expect_next_run_clean(&runner, arena.allocator());
    const spun = runner.run(arena.allocator(), .{
        .source = "function spin() { while (true) {} } Promise.resolve().then(spin); Promise.resolve().then(spin); while (true) {}",
        .budget = 100_000,
    });
    try std.testing.expectEqual(Outcome.timeout, spun.outcome);
    try expect_next_run_clean(&runner, arena.allocator());
}

test "an infinite loop halts on the fuel budget instead of hanging" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{ .source = "while (true) {}", .budget = 100_000 });
    try std.testing.expectEqual(Outcome.timeout, r.outcome);
}

test "a thrown error surfaces as a script_error with a message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{ .source = "throw new Error('boom')" });
    try std.testing.expectEqual(Outcome.script_error, r.outcome);
    try std.testing.expect(r.err_message.len > 0);
}

test "dover.crypto: hash / hmac / base64 against known vectors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\console.log(dover.crypto.SHA256('abc'));
        \\console.log(dover.crypto.HmacSHA256('The quick brown fox jumps over the lazy dog', 'key'));
        \\console.log(dover.crypto.base64Encode('hello'));
        \\console.log(dover.crypto.base64Decode('aGVsbG8='));
        \\console.log(dover.crypto.base64UrlEncode('foobar??'));
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", r.console[0].args[0]);
    try std.testing.expectEqualStrings("f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8", r.console[1].args[0]);
    try std.testing.expectEqualStrings("aGVsbG8=", r.console[2].args[0]);
    try std.testing.expectEqualStrings("hello", r.console[3].args[0]);
    try std.testing.expectEqualStrings("Zm9vYmFyPz8", r.console[4].args[0]); // url-safe, no padding
}

test "dover.faker + lodash + jsonpath" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\console.log(typeof dover.faker.name(), dover.faker.email().indexOf('@') > 0);
        \\console.log(dover.lodash.get({a:{b:[10,20]}}, 'a.b[1]'));
        \\console.log(dover.lodash.has({a:{b:1}}, 'a.b'), dover.lodash.has({a:{b:1}}, 'a.c'));
        \\var o = {}; dover.lodash.set(o, 'x.y', 5); console.log(o.x.y);
        \\console.log(JSON.stringify(dover.lodash.pick({a:1,b:2,c:3}, ['a','c'])));
        \\console.log(JSON.stringify(dover.lodash.omit({a:1,b:2,c:3}, ['b'])));
        \\console.log(JSON.stringify(dover.jsonpath.query({store:{book:[{price:5},{price:9}]}}, '$.store.book[*].price')));
        \\console.log(JSON.stringify(dover.jsonpath.query({a:{b:{price:1},c:{price:2}}}, '$..price')));
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("string", r.console[0].args[0]);
    try std.testing.expectEqualStrings("true", r.console[0].args[1]); // email has an @
    try std.testing.expectEqualStrings("20", r.console[1].args[0]); // get a.b[1]
    try std.testing.expectEqualStrings("true", r.console[2].args[0]);
    try std.testing.expectEqualStrings("false", r.console[2].args[1]);
    try std.testing.expectEqualStrings("5", r.console[3].args[0]); // set x.y
    try std.testing.expectEqualStrings("{\"a\":1,\"c\":3}", r.console[4].args[0]); // pick
    try std.testing.expectEqualStrings("{\"a\":1,\"c\":3}", r.console[5].args[0]); // omit b
    try std.testing.expectEqualStrings("[5,9]", r.console[6].args[0]); // jsonpath wildcard
    try std.testing.expectEqualStrings("[1,2]", r.console[7].args[0]); // recursive descent
}

test "dover.faker names are pronounceable: no 3 consonants in a row, always a vowel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\var ok = true, everyHasVowel = true;
        \\for (var i = 0; i < 800; i++) {
        \\  var s = (i % 2 ? dover.faker.firstName() : dover.faker.lastName()).toLowerCase();
        \\  var run = 0, vowel = false;
        \\  for (var j = 0; j < s.length; j++) {
        \\    var isV = 'aeiou'.indexOf(s[j]) >= 0;
        \\    if (isV) { run = 0; vowel = true; } else { run++; if (run >= 3) ok = false; }
        \\  }
        \\  if (!vowel) everyHasVowel = false;
        \\}
        \\console.log(ok, everyHasVowel);
        \\var e = dover.faker.email();
        \\console.log(e.indexOf('@') > 0 && e.indexOf('.', e.indexOf('@')) > 0);
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("true", r.console[0].args[0]); // no 3 consonants across 800 names
    try std.testing.expectEqualStrings("true", r.console[0].args[1]); // every name has a vowel
    try std.testing.expectEqualStrings("true", r.console[1].args[0]); // email has @ and a dotted domain
}

test "dover.crypto.signEd25519 round-trips through verifyEd25519" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        // Throwaway key generated for this test only; used nowhere else.
        .source =
        \\var priv = "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIPNU9jKFLCEcTwiYuP0SS0FDU8Hd3kJdBBIt9DGMqICT\n-----END PRIVATE KEY-----";
        \\var pub = "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAzQdb6pfqzIiano4nfrlxsg1x1lCMkXhZTcxArqk66nQ=\n-----END PUBLIC KEY-----";
        \\var sig = dover.crypto.signEd25519('hello payment', priv);
        \\console.log(dover.crypto.verifyEd25519('hello payment', sig, pub));   // true
        \\console.log(dover.crypto.verifyEd25519('tampered', sig, pub));         // false
        \\var hexsig = dover.crypto.signEd25519('hello payment', priv, 'hex');
        \\console.log(dover.crypto.verifyEd25519('hello payment', hexsig, pub)); // true (hex auto-detected)
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("true", r.console[0].args[0]);
    try std.testing.expectEqualStrings("false", r.console[1].args[0]);
    try std.testing.expectEqualStrings("true", r.console[2].args[0]);
}

test "dover.uuid: v4 shape + v7 timestamp prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .now_ms = 0x0189_8765_4321, // a known 48-bit ms value
        .source =
        \\var u = dover.uuid.v4();
        \\console.log(u.length, u[14], u.charAt(19));
        \\console.log(dover.uuid.v7().slice(0, 8));
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("36", r.console[0].args[0]);
    try std.testing.expectEqualStrings("4", r.console[0].args[1]); // version nibble
    try std.testing.expectEqualStrings("01898765", r.console[1].args[0]); // top 32 bits of the ms prefix
}

test "dover.crypto.signRSA (PKCS#1 v1.5) matches openssl + round-trips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        // Throwaway RSA key generated for the signRSA and signRSAPSS tests only; used nowhere else.
        .source =
        \\var priv = "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQDKwItg9gEVunZp\nznBpJM8OQ69O4wsJ844KTN2vp+iHxzcWj7wkpQbqsJAYIyFVntWkE0A8lKYJff0N\nsT97pVAZ3c9P7YCgeSFgkW9KeaIQw2Zj9j7Cwlevu1U+hnqxhkbhHFhpDMPDddiz\nRO8Qv9tDeIuAJF6taaDIXpM2SSwina4NP0SFwpEK/tlP3H0VRuLWSAk2H18kh2HI\ncZ0QRqDj7qKUtJMJMAyjrqAc0XQnOitTS0MuPAgE6s1hsJoBsDpOiAveQuzQOG3B\n2B62T0YeemxM3dsbGL2Xc6NwM3Na+kWiQfsGtwerXmezL5uS1EN8jS1G0bSF7kZM\nC72MlMJrAgMBAAECggEAPH1ad/idFT72shV5mxz0u1Q9OsNpGTR1RaRuJUhqiwvH\n5y7F2obzu9QmgVUFznYfVh66NPjCWqWgeFPP1VNaRQVUowuAKyBIcXeiZO1KCUdK\nxnsCeXei0paI1akodMtTXTjoNZst0qRXnRBtZKlgwM33jKkNKB6R7gWtVO5awQ6T\nArRGdsQ/3iwXkF/9WYkYrcjppLaXcupWSryf2L/XlE/yZz44CC00OABwobb22NYb\n07cStvBfqJil8Aq0aSMY6O+bFVeB6m1ZE9Ncv/zKPuKJfxEhFYcrCvT83aPh5Rdf\nOK39gF8Vj8cjMg6zMw9RyrRVdgDnhxZBCAbpwVtapQKBgQDstzU8NZV7QvkjMMq1\nBid3rtnTeMndunkgupN964XRtWhSA2gF53oqQaw0agD14Tsg6kDpu6SCm9RHwoky\nFijDwq1GYnMs83x1+4s6mBaKtzh5pyGmEVSnEtuwR6zvgwn93b+ZoNdf6BFZgKpT\n+F+XLvSu72DOtOuwoNDgbU58rQKBgQDbRQO9NiGliVVxxSBvpFtf/L8L+K5pPp21\n/jCgNYJ52lmHBnWxOva1elWGx3yog49WAudR86XiARfZtxsKTrb4YdUgy2peCgGY\nnNyoQ/za21y7JR8W+YOpxCckrJdA/24UdKVjfp/weEnyPBslFJLQosAoDfi+Rp0m\n58QUrbfGdwKBgD5s1kIpk2EtOUx5eougstnSJ6moKfwqR/VEns7PRLwYDgnK0iz0\nbXglV4d/CP/OxOwaOsIo9Opos+O0vr+RrnBpr45nOh55m7H1gzMRlqhAR0l1tN75\npQxmYb8sN8P2F7V2PCgEjafCKIkk8EYysurIvEhB4pLAjYNH9a2pxdAFAoGAB40j\n6NNBa2MEZ0ujp1SgtPiOV8ozr3oxkj/zysCtAqdLaAQH75eZQXy6D081ctQ9DnhB\nIShj8RmaiavtqXg2gu1TmrKGskBj966HRuA4iAz/744CuRbUuvb/ZhrvhpSFZPzz\naS7GMVDjMw1w3eEMgVTpizeX9m2WIe3fadrltlcCgYEAtF35JRpmfyROIjhx13tb\na9KaWZPMJSSjsR8IrotkmhhR7PE44uxfH+GBDeQs9HP/TTgc4RNr2grVIEPr9bd+\n+Wsb6uX62SelTRg9nxOsTrZ6yqDfgzvgXaNJXhA6qlIk3H3Z5PoFCO8vD8jP1hcI\n3BjeWF3b4IDj6QfKpnRT9U4=\n-----END PRIVATE KEY-----\n";
        \\var pub = "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAysCLYPYBFbp2ac5waSTP\nDkOvTuMLCfOOCkzdr6foh8c3Fo+8JKUG6rCQGCMhVZ7VpBNAPJSmCX39DbE/e6VQ\nGd3PT+2AoHkhYJFvSnmiEMNmY/Y+wsJXr7tVPoZ6sYZG4RxYaQzDw3XYs0TvEL/b\nQ3iLgCRerWmgyF6TNkksIp2uDT9EhcKRCv7ZT9x9FUbi1kgJNh9fJIdhyHGdEEag\n4+6ilLSTCTAMo66gHNF0JzorU0tDLjwIBOrNYbCaAbA6TogL3kLs0Dhtwdgetk9G\nHnpsTN3bGxi9l3OjcDNzWvpFokH7BrcHq15nsy+bktRDfI0tRtG0he5GTAu9jJTC\nawIDAQAB\n-----END PUBLIC KEY-----\n";
        \\var ossl = "ea0m7NdbcXFE35HT2ULvI+YmCxp6UEf4YUyPfoJgGTpp8nupaJLbmC9GLK4eGgGoy7g+BAM1ehjSfhEsotKYE4H/55UBNQOBkUfEQEX2uorM1AONJRvespTC/iHatQueEeZbw/3kII5iZBWnYrXL0tEqmp8P+0zBwiM89G+T0PsjypV+BDNnC46QYEf052M2o//DCDsR08bXH0PyUHx8uLA+zzwzlikJzXkb+I9koYmWT4a2mOA5Q3Tf7jvKwbxRfT1+ZOzihh1FxzkVp4fukwVgSrWjB+i/kVYzMwPPu4ogDtlvU0tWB9fbM/swsy5TWse3AwWpaRlQBmVDv0z3yg==";
        \\var sig = dover.crypto.signRSA('hello payment', priv);           // default SHA256, base64
        \\console.log(sig === ossl);                                        // byte-identical to openssl
        \\console.log(dover.crypto.verifyRSA('hello payment', ossl, pub));  // verify openssl's signature
        \\console.log(dover.crypto.verifyRSA('tampered', ossl, pub));       // false
        \\var s384 = dover.crypto.signRSA('hello payment', priv, 'SHA384');
        \\console.log(dover.crypto.verifyRSA('hello payment', s384, pub, 'SHA384')); // true
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("true", r.console[0].args[0]); // Dover == openssl
    try std.testing.expectEqualStrings("true", r.console[1].args[0]); // verifies openssl sig
    try std.testing.expectEqualStrings("false", r.console[2].args[0]);
    try std.testing.expectEqualStrings("true", r.console[3].args[0]); // SHA384 round-trip
}

test "dover.crypto.signECDSA round-trips + verifies an openssl ECDSA signature" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        // Throwaway key generated for this test only; used nowhere else.
        .source =
        \\var priv = "-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg5l96OicIEbHrg20e\ncbFwwKhop2Pz16WvdkwyVBGJM7ShRANCAASqTX/qNmTERvOecokD+c1AhFMBdy65\nGVWof4jTe0TwYJHlMDPUfCOC141xWO5dVtv6zS6ixOsfA312xu4bTj+C\n-----END PRIVATE KEY-----\n";
        \\var pub = "-----BEGIN PUBLIC KEY-----\nMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEqk1/6jZkxEbznnKJA/nNQIRTAXcu\nuRlVqH+I03tE8GCR5TAz1HwjgteNcVjuXVbb+s0uosTrHwN9dsbuG04/gg==\n-----END PUBLIC KEY-----\n";
        \\var osslDer = "MEUCIFx2+EZCL5gMgVv7tXoi/LnJb7KrpmZ1ZL6botgzuMoUAiEA6EH96n/xF1PnDDhHOq77PSnA4sVD0fmSxf5JuwUN9gs=";                                              // openssl DER signature
        \\console.log(dover.crypto.verifyECDSA('hello payment', osslDer, pub)); // true (DER auto-detected)
        \\console.log(dover.crypto.verifyECDSA('tampered', osslDer, pub));      // false
        \\var raw = dover.crypto.signECDSA('hello payment', priv);             // raw r||s, base64
        \\console.log(dover.crypto.verifyECDSA('hello payment', raw, pub));    // true
        \\var der = dover.crypto.signECDSA('hello payment', priv, 'der');
        \\console.log(dover.crypto.verifyECDSA('hello payment', der, pub));    // true
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("true", r.console[0].args[0]);
    try std.testing.expectEqualStrings("false", r.console[1].args[0]);
    try std.testing.expectEqualStrings("true", r.console[2].args[0]);
    try std.testing.expectEqualStrings("true", r.console[3].args[0]);
}

test "dover.crypto.signRSAPSS round-trips + verifies an openssl PSS signature" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        // Throwaway RSA key generated for the signRSA and signRSAPSS tests only; used nowhere else.
        .source =
        \\var priv = "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQDKwItg9gEVunZp\nznBpJM8OQ69O4wsJ844KTN2vp+iHxzcWj7wkpQbqsJAYIyFVntWkE0A8lKYJff0N\nsT97pVAZ3c9P7YCgeSFgkW9KeaIQw2Zj9j7Cwlevu1U+hnqxhkbhHFhpDMPDddiz\nRO8Qv9tDeIuAJF6taaDIXpM2SSwina4NP0SFwpEK/tlP3H0VRuLWSAk2H18kh2HI\ncZ0QRqDj7qKUtJMJMAyjrqAc0XQnOitTS0MuPAgE6s1hsJoBsDpOiAveQuzQOG3B\n2B62T0YeemxM3dsbGL2Xc6NwM3Na+kWiQfsGtwerXmezL5uS1EN8jS1G0bSF7kZM\nC72MlMJrAgMBAAECggEAPH1ad/idFT72shV5mxz0u1Q9OsNpGTR1RaRuJUhqiwvH\n5y7F2obzu9QmgVUFznYfVh66NPjCWqWgeFPP1VNaRQVUowuAKyBIcXeiZO1KCUdK\nxnsCeXei0paI1akodMtTXTjoNZst0qRXnRBtZKlgwM33jKkNKB6R7gWtVO5awQ6T\nArRGdsQ/3iwXkF/9WYkYrcjppLaXcupWSryf2L/XlE/yZz44CC00OABwobb22NYb\n07cStvBfqJil8Aq0aSMY6O+bFVeB6m1ZE9Ncv/zKPuKJfxEhFYcrCvT83aPh5Rdf\nOK39gF8Vj8cjMg6zMw9RyrRVdgDnhxZBCAbpwVtapQKBgQDstzU8NZV7QvkjMMq1\nBid3rtnTeMndunkgupN964XRtWhSA2gF53oqQaw0agD14Tsg6kDpu6SCm9RHwoky\nFijDwq1GYnMs83x1+4s6mBaKtzh5pyGmEVSnEtuwR6zvgwn93b+ZoNdf6BFZgKpT\n+F+XLvSu72DOtOuwoNDgbU58rQKBgQDbRQO9NiGliVVxxSBvpFtf/L8L+K5pPp21\n/jCgNYJ52lmHBnWxOva1elWGx3yog49WAudR86XiARfZtxsKTrb4YdUgy2peCgGY\nnNyoQ/za21y7JR8W+YOpxCckrJdA/24UdKVjfp/weEnyPBslFJLQosAoDfi+Rp0m\n58QUrbfGdwKBgD5s1kIpk2EtOUx5eougstnSJ6moKfwqR/VEns7PRLwYDgnK0iz0\nbXglV4d/CP/OxOwaOsIo9Opos+O0vr+RrnBpr45nOh55m7H1gzMRlqhAR0l1tN75\npQxmYb8sN8P2F7V2PCgEjafCKIkk8EYysurIvEhB4pLAjYNH9a2pxdAFAoGAB40j\n6NNBa2MEZ0ujp1SgtPiOV8ozr3oxkj/zysCtAqdLaAQH75eZQXy6D081ctQ9DnhB\nIShj8RmaiavtqXg2gu1TmrKGskBj966HRuA4iAz/744CuRbUuvb/ZhrvhpSFZPzz\naS7GMVDjMw1w3eEMgVTpizeX9m2WIe3fadrltlcCgYEAtF35JRpmfyROIjhx13tb\na9KaWZPMJSSjsR8IrotkmhhR7PE44uxfH+GBDeQs9HP/TTgc4RNr2grVIEPr9bd+\n+Wsb6uX62SelTRg9nxOsTrZ6yqDfgzvgXaNJXhA6qlIk3H3Z5PoFCO8vD8jP1hcI\n3BjeWF3b4IDj6QfKpnRT9U4=\n-----END PRIVATE KEY-----\n";
        \\var pub = "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAysCLYPYBFbp2ac5waSTP\nDkOvTuMLCfOOCkzdr6foh8c3Fo+8JKUG6rCQGCMhVZ7VpBNAPJSmCX39DbE/e6VQ\nGd3PT+2AoHkhYJFvSnmiEMNmY/Y+wsJXr7tVPoZ6sYZG4RxYaQzDw3XYs0TvEL/b\nQ3iLgCRerWmgyF6TNkksIp2uDT9EhcKRCv7ZT9x9FUbi1kgJNh9fJIdhyHGdEEag\n4+6ilLSTCTAMo66gHNF0JzorU0tDLjwIBOrNYbCaAbA6TogL3kLs0Dhtwdgetk9G\nHnpsTN3bGxi9l3OjcDNzWvpFokH7BrcHq15nsy+bktRDfI0tRtG0he5GTAu9jJTC\nawIDAQAB\n-----END PUBLIC KEY-----\n";
        \\var ossl = "K+mfa/su3QdrvvWgOYwk4IrxwPw/5nSga5NCXmo3FtDuIZb8GXPZATxuUWgQCUPN45t4tigmTg76E5N4JAlGlXof8UpW09Nc92U6vImj2UV4dEsnMuR+WBP3AUTtXOonEm65Il41B50XlxNpGcfJx5r36IW05s/NyI2rlbtQ/xp1HQYks7tL3TGzGEzwCNLlGBHOsR4MivtmuEzJK1VRInCVPtLD3Ycl3nc4LpNfV4N8XFoF7Oa+PVIkQNkY1eGyXL0c3m/2T+FsdOnaA6DoAWlA2ONy9OSfZM13i3UU5VOzcJjD0D+qEMeGuDtEfmBIH/ryDY5IV+fUzNKDXiyqOA==";                                                     // openssl PSS (saltlen=32)
        \\console.log(dover.crypto.verifyRSAPSS('hello payment', ossl, pub));    // true (salt length recovered)
        \\console.log(dover.crypto.verifyRSAPSS('tampered', ossl, pub));         // false
        \\var sig = dover.crypto.signRSAPSS('hello payment', priv);             // random salt each time
        \\console.log(dover.crypto.verifyRSAPSS('hello payment', sig, pub));    // true
        \\console.log(dover.crypto.verifyRSA('hello payment', sig, pub));       // false (PSS != PKCS1v15)
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("true", r.console[0].args[0]);
    try std.testing.expectEqualStrings("false", r.console[1].args[0]);
    try std.testing.expectEqualStrings("true", r.console[2].args[0]);
    try std.testing.expectEqualStrings("false", r.console[3].args[0]);
}

test "dover.crypto.aesEncrypt round-trips through aesDecrypt and throws on a changed byte or wrong key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\var key = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=';
        \\var ct = dover.crypto.aesEncrypt('card 4111', key);
        \\console.log(dover.crypto.aesDecrypt(ct, key));
        \\console.log(ct.length);
        \\console.log(ct !== dover.crypto.aesEncrypt('card 4111', key));
        \\function err(f) { try { f(); return 'no throw'; } catch (e) { return e.message; } }
        \\var bad = ct.slice(0, 20) + (ct[20] === 'A' ? 'B' : 'A') + ct.slice(21);
        \\console.log(err(function () { dover.crypto.aesDecrypt(bad, key); }));
        \\console.log(err(function () { dover.crypto.aesDecrypt(ct, 'HwECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8='); }));
        \\console.log(err(function () { dover.crypto.aesEncrypt('x', 'c2hvcnQ='); }));
        \\console.log(err(function () { dover.crypto.aesDecrypt('AAAA', key); }));
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("card 4111", r.console[0].args[0]);
    try std.testing.expectEqualStrings("52", r.console[1].args[0]); // base64 of 12 + 9 + 16 bytes
    try std.testing.expectEqualStrings("true", r.console[2].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.aesDecrypt: wrong key or the data was changed", r.console[3].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.aesDecrypt: wrong key or the data was changed", r.console[4].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.aesEncrypt: key must be 32 bytes, given as base64", r.console[5].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.aesDecrypt: ciphertext is too short to hold a nonce and tag", r.console[6].args[0]);
}

test "dover.crypto ML-DSA: keygen, sign and verify at each level, encodings and level errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\var c = dover.crypto;
        \\function err(f) { try { f(); return 'no throw'; } catch (e) { return e.message; } }
        \\var k = c.mldsaKeygen();
        \\console.log(Object.keys(k).join(','), k.publicKey.length, k.privateKey.length);
        \\var sig = c.signMLDSA('hello payment', k.privateKey);
        \\console.log(sig.length, c.verifyMLDSA('hello payment', sig, k.publicKey), c.verifyMLDSA('tampered', sig, k.publicKey));
        \\[44, 87].forEach(function (lv) {
        \\  var kp = c.mldsaKeygen(lv);
        \\  var s = c.signMLDSA('m', kp.privateKey, lv);
        \\  console.log(lv, c.verifyMLDSA('m', s, kp.publicKey, lv), c.verifyMLDSA('n', s, kp.publicKey, lv));
        \\});
        \\var hex = c.signMLDSA('hello payment', k.privateKey, undefined, 'hex');
        \\var url = c.signMLDSA('hello payment', k.privateKey, 65, 'base64url');
        \\console.log(/^[0-9a-f]+$/.test(hex), url.indexOf('=') < 0, c.verifyMLDSA('hello payment', hex, k.publicKey), c.verifyMLDSA('hello payment', url, k.publicKey));
        \\console.log(c.verifyMLDSA('hello payment', 'not a signature', k.publicKey), c.verifyMLDSA('hello payment', 'AAAA', k.publicKey));
        \\console.log(err(function () { c.mldsaKeygen(66); }));
        \\console.log(err(function () { c.signMLDSA('m', k.privateKey, 'big'); }));
        \\console.log(err(function () { c.verifyMLDSA('m', sig, k.publicKey, 44); }));
        \\console.log(err(function () { c.signMLDSA('m', 'c2hvcnQ='); }));
        \\var priv = "-----BEGIN PRIVATE KEY-----\nMDQCAQAwCwYJYIZIAWUDBAMRBCKAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZ\nGhscHR4f\n-----END PRIVATE KEY-----";
        \\var pub = "-----BEGIN PUBLIC KEY-----\nMIIFMjALBglghkgBZQMEAxEDggUhANeytHJUquDbReeTDUqY0sl9jxOX0Xidr6Fw\nJLMW6b7JT8mUbULxm3mnQTu6oz5xSctC7VEVaTrAQfrLmIretf4OHYYxGEmVtZLD\nl9IpTi4U+QqkFLo4JomaxD9MzKy8JumoMrlRGNXLQzy++WYLABOOCBf2HnYsonTD\natVU6yKqwRYuSrAay6HjjE79j4C2WzM9D3LlXf5xzpweu5iJ58VhBsD9c4A6Kuz+\nr97XqjyyztpU0SvYzTanjPl1lDtHq9JeiArEUuV0LtHo0agq+oblkMdYwVrk0oQN\nkryhpQkPQElll/yn2LlRPxob2m6VCqqY3kZ1B9Sk9aTwWZIWWCw1cvYu2okFqzWB\nZwxKAnd6M+DKcpX9j0/20aCjp2g9ZfX19/xg2gI+gmxfkhRMAvfRuhB1mHVT6pNn\n/NdtmQt/qZzUWv24g21D5Fn1GH3wWEeXCaAepoNZNfpwRgmQzT3BukAbqUurHd5B\nrGerMxncrKBgSNTE7vJ+4TqcF9BTj0MPLWQtwkFWYN54h32NirxyUjl4wELkKF9D\nGYRsRBJiQpdoRMEOVWuiFbWnGeWdDGsqltOYWQcf3MLN51JKe+2uVOhbMY6FTo/i\nsvPt+slxkSgnCq/R5QRMOk/a/Z/zH5B4S46ORZYUSg2vWGUR09mWK56pWvGXtOX8\nYPKx7RXeOlvvX4m9x52RBR2bKBbnT6VFMe/cHL501EiFf0drzVjyHAtlOzt2pOB2\nplWaMCcYVVzGP3SFmqurkl8COGHKjND3utsocfZ9VTJtdFETWtRfShumkRj7ssij\nDuyTku8/l3Bmya3VxxDMZHsVFNIX2VjHAXw+kP0gwE5nS5BIbpNwoxoAHTL0c5ee\nSQZ0nn5Hf6C3RQj4pfI3gxK4PCW9OIygsP/3R4uvQrcWZ+2qyXxGsSlkPlhuWwVa\nDCEZRtTzbmdb7Vhg+gQqMV2YJhZNapI3w1pfv0lUkKW9TfJIuVxKrneEtgVnMWas\nQkW1tLCCoJ6TI+YvIHjFt2eDRG3v1zatOjcC1JsImESQCmGDM5e8RBmzDXqXoLOH\nwZEUdMTUG1PjKpd6y28Op122W7OeWecB52lX3vby1EVZwxp3EitSBOO1whnxaIsU\n7QvAuAGz5ugtzUPpwOn0F0TNmBW9G8iCDYuxI/BPrNGxtoXdWisbjbvz7ZM2cPCV\noYC08ZLQixC4+rvfzCskUY4y7qCl4MkEyoRHgAg/OwzS0Li2r2e8NVuUlAJdx7Cn\nj6gOOi2/61EyiFHWB4GY6Uk2Ua54fsAlH5Irow6fUd9iptcnhM890gU5MXbfoySl\nEr2Ulwo23TSlFKhnkfDrNvAUWwmrZGUbSgMTsplhGiocSIkWJ1mHaKMRQGC6RENI\nbfUVIqHOiLMJhcIW+ObtF43VZ7MEoNTK+6iCooNC8XqaomrljbYwCD0sNY/fVmw/\nXWKkKFZ7yeqM6VyqDzVHSwv6jzOaJQq0388gg76O77wQVeGP4VNw7ssmBWbYP/Br\nIRquxDyim1TM0A+IFaJGXvC0ZRXMfkHzEk8J7/9zkwmrWLKaFFmgC85QOOk4yWeP\ncusOTuX9quZtn4Vz/Jf8QrSVn0v4th14Qz6GsDNdbpGRxNi/SHs5BcEIz9asJLDO\nt9y3z1H4TQ7Wh7lerrHFM8BvDZcCPZKnCCWDe1m6bLfU5WsKh8IDhiro8xW6WSXo\n7e+meTaaIgJ2YVHxapZfn4Hs52zAcLVYaeTbl4TPBcgwsyQsgxI=\n-----END PUBLIC KEY-----";
        \\var ps = c.signMLDSA('pem', priv);
        \\console.log(c.verifyMLDSA('pem', ps, pub), c.verifyMLDSA('pem', ps, pub, 44));
        \\console.log(err(function () { c.signMLDSA('pem', priv, 65); }));
        \\console.log(err(function () { c.verifyMLDSA('pem', ps, priv); }));
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("publicKey,privateKey", r.console[0].args[0]);
    try std.testing.expectEqualStrings("2604", r.console[0].args[1]); // base64 of the 1952-byte ML-DSA-65 key
    try std.testing.expectEqualStrings("44", r.console[0].args[2]); // base64 of the 32-byte seed
    try std.testing.expectEqualStrings("4412", r.console[1].args[0]); // base64 of 3309 bytes
    try std.testing.expectEqualStrings("true", r.console[1].args[1]);
    try std.testing.expectEqualStrings("false", r.console[1].args[2]);
    for ([_][]const u8{ "44", "87" }, r.console[2..4]) |lv, line| {
        try std.testing.expectEqualStrings(lv, line.args[0]);
        try std.testing.expectEqualStrings("true", line.args[1]);
        try std.testing.expectEqualStrings("false", line.args[2]);
    }
    for (r.console[4].args) |a| try std.testing.expectEqualStrings("true", a);
    for (r.console[5].args) |a| try std.testing.expectEqualStrings("false", a);
    try std.testing.expectEqualStrings("dover.crypto.mldsaKeygen: level must be 44, 65 or 87", r.console[6].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.signMLDSA: level must be 44, 65 or 87", r.console[7].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.verifyMLDSA: the public key length does not match ML-DSA at this level", r.console[8].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.signMLDSA: the private key length does not match ML-DSA at this level", r.console[9].args[0]);
    try std.testing.expectEqualStrings("true", r.console[10].args[0]); // RFC 9881 example keys, as PEM
    try std.testing.expectEqualStrings("true", r.console[10].args[1]);
    try std.testing.expectEqualStrings("dover.crypto.signMLDSA: the level argument differs from the level of the PEM key", r.console[11].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.verifyMLDSA: not an ML-DSA public key", r.console[12].args[0]);
}

test "dover.crypto ML-KEM and X-Wing: both sides reach the same secret, a wrong key reaches another" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\var c = dover.crypto;
        \\function err(f) { try { f(); return 'no throw'; } catch (e) { return e.message; } }
        \\[undefined, 512, 768, 1024].forEach(function (lv) {
        \\  var k = c.mlkemKeygen(lv), other = c.mlkemKeygen(lv);
        \\  var e = c.mlkemEncapsulate(k.publicKey, lv);
        \\  console.log(Object.keys(e).join(','), e.sharedSecret.length, c.mlkemDecapsulate(e.ciphertext, k.privateKey, lv) === e.sharedSecret, c.mlkemDecapsulate(e.ciphertext, other.privateKey, lv) === e.sharedSecret);
        \\});
        \\var h = c.hybridKeygen(), h2 = c.hybridKeygen();
        \\var he = c.hybridEncapsulate(h.publicKey);
        \\console.log(h.publicKey.length, h.privateKey.length, he.ciphertext.length, c.hybridDecapsulate(he.ciphertext, h.privateKey) === he.sharedSecret, c.hybridDecapsulate(he.ciphertext, h2.privateKey) === he.sharedSecret);
        \\var k = c.mlkemKeygen();
        \\console.log(err(function () { c.mlkemKeygen(767); }));
        \\console.log(err(function () { c.mlkemEncapsulate(k.publicKey, 512); }));
        \\console.log(err(function () { c.mlkemDecapsulate('AAAA', k.privateKey); }));
        \\console.log(err(function () { c.hybridEncapsulate(k.publicKey); }));
        \\console.log(err(function () { c.hybridEncapsulate('-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----'); }));
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    for (r.console[0..4]) |line| {
        try std.testing.expectEqualStrings("ciphertext,sharedSecret", line.args[0]);
        try std.testing.expectEqualStrings("44", line.args[1]); // base64 of 32 bytes
        try std.testing.expectEqualStrings("true", line.args[2]);
        try std.testing.expectEqualStrings("false", line.args[3]); // implicit rejection, not a throw
    }
    try std.testing.expectEqualStrings("1624", r.console[4].args[0]); // base64 of 1216 bytes
    try std.testing.expectEqualStrings("44", r.console[4].args[1]);
    try std.testing.expectEqualStrings("1496", r.console[4].args[2]); // base64 of 1120 bytes
    try std.testing.expectEqualStrings("true", r.console[4].args[3]);
    try std.testing.expectEqualStrings("false", r.console[4].args[4]);
    try std.testing.expectEqualStrings("dover.crypto.mlkemKeygen: level must be 512, 768 or 1024", r.console[5].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.mlkemEncapsulate: the public key length does not match ML-KEM at this level", r.console[6].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.mlkemDecapsulate: the ciphertext length does not match ML-KEM at this level", r.console[7].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.hybridEncapsulate: the public key must be 1216 bytes", r.console[8].args[0]);
    try std.testing.expectEqualStrings("dover.crypto.hybridEncapsulate: hybrid keys are base64 only, not PEM", r.console[9].args[0]);
}

test "dover.crypto refuses to make keys or nonces when the OS has no entropy" {
    const common = @import("lib/common.zig");
    common.test_no_entropy = true;
    defer common.test_no_entropy = false;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .source =
        \\var c = dover.crypto;
        \\function err(f) { try { f(); return 'no throw'; } catch (e) { return e.message; } }
        \\console.log(err(function () { c.aesEncrypt('x', 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8='); }));
        \\console.log(err(function () { c.mldsaKeygen(); }));
        \\console.log(err(function () { c.mlkemKeygen(); }));
        \\console.log(err(function () { c.hybridKeygen(); }));
        \\console.log(typeof Math.random());
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    for (r.console[0..4]) |line| try std.testing.expectEqualStrings("dover.crypto: no secure random source", line.args[0]);
    try std.testing.expectEqualStrings("number", r.console[4].args[0]);
}

test "dover.template.* functions (imperative form of {{$fn}})" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = run(std.testing.allocator, arena.allocator(), .{
        .now_ms = 1700000000000, // 2023-11-14T22:13:20Z
        .source =
        \\console.log(dover.template.timestamp());
        \\console.log(dover.template.timestampMs());
        \\console.log(dover.template.isoTimestamp());
        \\console.log(dover.template.uuid().length);
        \\console.log(dover.template.randomInt('5', '5'));         // min==max is deterministic
        \\console.log(dover.template.base64Encode('hello'));
        \\console.log(dover.template.randomEmail().indexOf('@') > 0);
        ,
    });
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqualStrings("1700000000", r.console[0].args[0]);
    try std.testing.expectEqualStrings("1700000000000", r.console[1].args[0]);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.000Z", r.console[2].args[0]);
    try std.testing.expectEqualStrings("36", r.console[3].args[0]);
    try std.testing.expectEqualStrings("5", r.console[4].args[0]);
    try std.testing.expectEqualStrings("aGVsbG8=", r.console[5].args[0]);
    try std.testing.expectEqualStrings("true", r.console[6].args[0]);
}

test "Math.random is seeded from the OS, so two engines don't repeat a sequence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var draws: [2][]const u8 = undefined;
    for (&draws) |*d| {
        var runner = try Runner.init(std.testing.allocator);
        defer runner.deinit();
        const r = runner.run(a, .{ .source = "console.log(String(Math.random()))" });
        d.* = try a.dupe(u8, r.console[0].args[0]);
    }
    try std.testing.expect(!std.mem.eql(u8, draws[0], draws[1]));
    try std.testing.expect(std.mem.startsWith(u8, draws[0], "0."));
}
