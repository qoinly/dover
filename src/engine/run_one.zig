// Runs one saved request end to end without a GUI: scripts, send, assertions, result. The
// collection runner drives it; it shares its parts (builder, http, grpc_call, script_run,
// assert_eval) with the send loop so results match a manual send. Streaming is skipped.

const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const model = @import("../model/root.zig");
const VarStore = @import("../store/VarStore.zig");
const build = @import("../net/http/builder.zig");
const json_comments = @import("../net/http/json_comments.zig");
const http = @import("../net/http/http.zig");
const conn = @import("../net/http/conn.zig");
const cookies = @import("../net/http/cookies.zig");
const assert_eval = @import("../net/assert_eval.zig");
const gql = @import("../net/graphql.zig");
const graphql_fragments = @import("../net/graphql_fragments.zig");
const fragment_store = @import("../store/fragment_store.zig");
const client_certs_store = @import("../store/client_certs_store.zig");
const client_cert = @import("../net/http/client_cert.zig");
const script_run = @import("script_run.zig");
const grpc_call = @import("grpc_call.zig");
const file_gate = @import("../net/file_gate.zig");
const file_consent = @import("../store/file_consent.zig");

const RR = model.ResponseRecord;

// One request the runner will execute, resolved from the store (see engine/enumerate.zig).
pub const RunItem = struct {
    id: []const u8, // stable request id, for the report
    name: []const u8, // display path, e.g. "Auth / Login"
    path: []const u8 = "", // the collection and folders it sits in, e.g. "Auth"
    request: model.Request, // the SAVED request (no live editor edits)
    collection_dir: []const u8 = "", // for fragment_store.load (GraphQL library); "" = none
    place: []const VarStore.ScopeRef = &.{}, // scope chain, for VarStore.resolve
    picks: []const VarStore.Pick = &.{}, // the variant picks a send of it would use, taken at the start
};

// The network knobs, defaulting to the same values as store/settings_store.zig Settings.
pub const NetOpts = struct {
    follow_redirects: bool = true,
    max_redirects: u32 = 5,
    timeout_ms: u32 = 30000,
    verify_tls: bool = true,
    send_cookies: bool = true,
    json_comments: bool = true, // take // and /* */ notes out of a JSON body
    // Shared cancel for a whole run: the UI aborts the in-flight request through it (and the runner
    // checks it between requests). Null = a private one-shot cancel, as for a standalone send.
    cancel: ?*conn.Cancel = null,
    // The client certs, loaded by the caller on its main thread (Android resolves the config
    // dir through the activity, which a worker cannot reach). Null loads them per request.
    client_certs: ?[]const client_certs_store.Entry = null,
    // Which local files a request may read (a workspace fed from elsewhere asks first). The
    // default reads every path as given. A refused file fails the request; the runner never prompts.
    files: file_gate.Gate = .{},
    // How a refused file is allowed, said after its path in the request's error.
    files_hint: []const u8 = "send it once from its tab to allow it",
};

pub const RequestResult = struct {
    id: []const u8,
    name: []const u8,
    iteration: u32 = 0, // set by the runner; run_one leaves it 0
    status_code: u16 = 0, // 0 on a transport/build error
    duration_ms: u32 = 0,
    size_bytes: usize = 0,
    tests: []const RR.TestResult = &.{}, // declarative asserts + post-response test()/expect()
    console: []const RR.ConsoleEntry = &.{},
    protocol_skipped: bool = false, // a streaming request, which the runner does not run
    err: ?[]const u8 = null, // transport / build / halted-pre-script failure
    // Retained for a drill-down (the runner only keeps these when asked; see dup_result). body is
    // capped (body_truncated marks the cut); headers/timings are small and kept whenever body is.
    status_text: []const u8 = "",
    url: []const u8 = "", // final URL after redirects
    headers: []const RR.Header = &.{},
    body: []const u8 = "",
    body_truncated: bool = false,
    body_format: []const u8 = "", // forces the body's rendering (e.g. gRPC -> JSON); "" = derive
    timings: RR.Timings = .{},

    pub fn ok(self: RequestResult) bool {
        if (self.err != null) return false;
        for (self.tests) |t| if (!t.passed and !t.skipped) return false;
        return true;
    }

    // Assertions/tests that actually ran (skipped rows excluded) and how many of those failed.
    // Lets a caller tell "passed its checks" apart from "ran with no checks" without re-deriving.
    pub fn test_counts(self: RequestResult) struct { ran: u16, failed: u16 } {
        var ran: u16 = 0;
        var failed: u16 = 0;
        for (self.tests) |t| {
            if (t.skipped) continue;
            ran += 1;
            if (!t.passed) failed += 1;
        }
        return .{ .ran = ran, .failed = failed };
    }
};

// Everything lands in `arena` (the caller owns it). Never returns an error: a failure becomes a
// RequestResult with `.err` set, so a run keeps going.
pub fn run_one(sys: Sys, arena: std.mem.Allocator, sc: script_run.ScriptCtx, item: RunItem, map: VarStore.Map, net: NetOpts) RequestResult {
    var res: RequestResult = .{ .id = item.id, .name = item.name };

    // Streaming requests are not executed by the runner.
    if (skip_protocol(&item.request)) {
        res.protocol_skipped = true;
        return res;
    }

    var eff = item.request; // value copy; mutating slices/fields below doesn't touch the caller's
    const is_grpc = eff.protocol == .grpc;

    // GraphQL: inline referenced library fragments so the sent document is self-contained.
    if (eff.protocol == .graphql)
        eff.graphql.query = resolve_fragments(sys, arena, item.collection_dir, eff.graphql.query);

    // gRPC keeps its request message in grpc.message; expose it as the body so a Before-Invoke script
    // reads/edits it as `dover.request.body` (read back after the script runs).
    if (is_grpc) {
        eff.body.raw_text = eff.grpc.message;
        eff.body.kind = .json;
    }

    // Pre-request script (mutates eff url/method/headers/body). Halt-on-error aborts before send.
    var pre: script_run.Output = .{};
    var post_in: script_run.PostInput = .{};
    var send_map = map; // with what the pre-request script set, for this request's {{name}}s
    const run_scripts = sc.enabled and (if (is_grpc) script_run.has_grpc_scripts(&eff) else script_run.has_scripts(&eff));
    if (run_scripts) {
        pre = script_run.run_pre(sc, &eff, map, arena);
        if (sc.halt_on_error and pre.failed) {
            res.err = if (pre.err.len > 0) pre.err else "pre-request script failed";
            res.console = pre.console;
            return res;
        }
        send_map = script_run.overlay(arena, map, pre);
        post_in = script_run.capture_post(&eff, send_map, arena);
    }

    // Produce the response record: gRPC does its own protobuf/h2 framing (unary), everything else is
    // an HTTP wire request. Both yield a ResponseRecord the shared post/assert step below reads.
    const rec: *RR = if (is_grpc) blk: {
        eff.grpc.message = eff.body.raw_text; // read back any Before-Invoke edit
        eff = build.resolve_grpc(sys, arena, eff, send_map) catch {
            res.err = "couldn't build the gRPC call";
            res.console = pre.console;
            return res;
        };
        // An undefined `{{var}}` in the URL would fail as an opaque bad-host error; name it.
        if (build.first_unresolved(eff.url)) |name| {
            res.err = std.fmt.allocPrint(arena, "Unresolved variable: {s}", .{name}) catch "Unresolved variable in the URL";
            res.console = pre.console;
            return res;
        }
        const job = (grpc_job(sys, arena, eff, net) catch {
            res.err = refused_message(arena, net);
            res.console = pre.console;
            return res;
        }) orelse {
            res.err = "gRPC: set a .proto, a service, and a method first";
            res.console = pre.console;
            return res;
        };
        break :blk grpc_call.unary(sys, arena, job) catch |e| {
            res.err = std.fmt.allocPrint(arena, "gRPC call failed: {s}", .{@errorName(e)}) catch "gRPC call failed";
            res.console = pre.console;
            return res;
        };
    } else blk: {
        // An undefined `{{var}}` in the query would go out encoded and answer as something else.
        if (build.first_unresolved_query(sys, arena, eff, send_map) catch null) |name| {
            res.err = std.fmt.allocPrint(arena, "Unresolved variable: {s}", .{name}) catch "Unresolved variable in the query";
            res.console = pre.console;
            return res;
        }
        if (net.json_comments and eff.body.kind == .json)
            eff.body.raw_text = json_comments.strip(arena, eff.body.raw_text) catch eff.body.raw_text;
        const built = build.build(sys, arena, eff, send_map, net.files) catch |e| {
            res.err = if (e == error.FileNeedsConsent)
                refused_message(arena, net)
            else
                std.fmt.allocPrint(arena, "couldn't build the request: {s}", .{@errorName(e)}) catch "couldn't build the request";
            res.console = pre.console;
            return res;
        };
        // An undefined `{{var}}` in the URL stays literal and would fail as an opaque bad-host error;
        // name it instead so the report says what to fix.
        if (build.first_unresolved(built.url)) |name| {
            res.err = std.fmt.allocPrint(arena, "Unresolved variable: {s}", .{name}) catch "Unresolved variable in the URL";
            res.console = pre.console;
            return res;
        }
        cookies.jar().enabled = net.send_cookies;
        var local_cancel: conn.Cancel = .{};
        const cancel = net.cancel orelse &local_cancel;
        const opts: http.Options = .{
            .follow_redirects = net.follow_redirects,
            .max_redirects = net.max_redirects,
            .timeout_ms = net.timeout_ms,
            .verify_tls = net.verify_tls,
            .client_auth = resolve_client_auth(sys, arena, built.url, net.client_certs),
        };
        break :blk http.run(sys, built, opts, cancel, cookies.jar(), arena) catch |e| {
            res.err = std.fmt.allocPrint(arena, "request failed: {s}", .{@errorName(e)}) catch "request failed";
            res.console = pre.console;
            return res;
        };
    };

    res.status_code = rec.status_code;
    res.duration_ms = rec.duration_ms;
    res.size_bytes = rec.size_bytes;
    res.status_text = rec.status_text;
    res.url = rec.url;
    res.headers = rec.headers;
    res.body_format = rec.body_format;
    res.timings = rec.timings;
    const body_cap = 256 * 1024; // bound a single retained body; the drill-down previews a slice anyway
    if (rec.body_text.len > body_cap) {
        res.body = rec.body_text[0..body_cap];
        res.body_truncated = true;
    } else res.body = rec.body_text;

    // Post-response script + declarative assertions, merged the same way send.zig poll() does:
    // its test()/expect() and the declarative assertions both count.
    var post: script_run.Output = .{};
    if (run_scripts) post = script_run.run_post(sc, post_in, rec, arena);
    var out = script_run.merge(arena, pre, post);
    if (eff.assertions.len > 0) {
        const at = assert_eval.eval(arena, eff.assertions, rec) catch &.{};
        out = script_run.merge(arena, out, .{ .tests = at });
    }
    res.console = out.console;
    res.tests = out.tests;
    return res;
}

// "<path> isn't allowed: <hint>", naming the file the gate refused when it recorded one.
fn refused_message(a: std.mem.Allocator, net: NetOpts) []const u8 {
    std.debug.assert(net.files.consent != null);
    const r = net.files.refused orelse return std.fmt.allocPrint(a, "a file this request reads isn't allowed: {s}", .{net.files_hint}) catch
        "a file this request reads isn't allowed";
    std.debug.assert(r.path_len > 0);
    return std.fmt.allocPrint(a, "file not allowed: {s} ({s})", .{ r.path(), net.files_hint }) catch "file not allowed";
}

// Whether the runner skips this protocol. It runs request/response calls: HTTP, GraphQL
// query/mutation, and gRPC unary. Streaming is skipped: SSE, WebSocket, GraphQL subscriptions, and
// gRPC client/server/bidi streaming.
// Streams, which the runner does not send.
pub fn skip_protocol(req: *const model.Request) bool {
    return switch (req.protocol) {
        .http => false,
        .sse, .websocket => true,
        .grpc => req.grpc.client_streaming or req.grpc.server_streaming,
        .graphql => gql.is_subscription(req.graphql.query, req.graphql.operation_name),
    };
}

// Snapshot the resolved request into a gRPC unary job (reads the .proto), or null when the request
// isn't configured. mTLS client certs aren't wired for the headless runner (plaintext + TLS-verify).
fn grpc_job(sys: Sys, a: std.mem.Allocator, eff: model.Request, net: NetOpts) error{FileNeedsConsent}!?grpc_call.GrpcJob {
    if (eff.grpc.proto_path.len == 0 or eff.grpc.service.len == 0 or eff.grpc.method.len == 0) return null;
    const proto_src = file_gate.read(sys.io, a, net.files, .load, eff.grpc.proto_path, .limited(4 << 20)) catch |e|
        return if (e == error.FileNeedsConsent) error.FileNeedsConsent else null;
    const auth = grpc_call.parse_authority(eff.url);
    return .{
        .proto_src = proto_src,
        .proto_path = eff.grpc.proto_path,
        .service = eff.grpc.service,
        .method = eff.grpc.method,
        .message = eff.grpc.message,
        .host = auth.host,
        .port = auth.port,
        .secure = auth.secure,
        .metadata = eff.headers,
        .auth = eff.auth,
        .verify = net.verify_tls,
    };
}

// The GraphQL query with its referenced library fragments inlined; unchanged when there's no
// library or nothing is referenced. (Headless twin of send.zig's resolve_fragments.)
fn resolve_fragments(sys: Sys, a: std.mem.Allocator, collection_dir: []const u8, query: []const u8) []const u8 {
    if (collection_dir.len == 0) return query;
    const src = fragment_store.load(sys, a, collection_dir);
    if (src.len == 0) return query;
    const lib = graphql_fragments.parse_library(a, src) catch return query;
    return graphql_fragments.inline_fragments(a, query, lib) catch query;
}

// A client cert configured for the request's host, parsed into `a` (which outlives the
// handshake). Best-effort: any failure sends without one. (Headless twin of send.zig's, minus
// the toasts.)
fn resolve_client_auth(
    sys: Sys,
    a: std.mem.Allocator,
    url: []const u8,
    loaded: ?[]const client_certs_store.Entry,
) ?conn.ClientAuth {
    std.debug.assert(url.len > 0);
    const tgt = http.parse_target(url, a) catch return null;
    if (!tgt.secure) return null;
    const entries = loaded orelse client_certs_store.load(sys, a);
    std.debug.assert(entries.len < 1 << 16);
    const e = client_certs_store.match(entries, tgt.host) orelse return null;
    const cert_pem = std.Io.Dir.cwd().readFileAlloc(sys.io, e.cert_path, a, .limited(1 << 20)) catch return null;
    const key_pem = std.Io.Dir.cwd().readFileAlloc(sys.io, e.key_path, a, .limited(1 << 20)) catch return null;
    const id = a.create(client_cert.Identity) catch return null;
    id.* = client_cert.parse(a, cert_pem, key_pem) catch return null;
    return id.client_auth();
}

const testing = std.testing;

fn test_sys() Sys {
    return .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
}

fn no_scripts(sys: Sys, vs: *VarStore) script_run.ScriptCtx {
    return .{
        .sys = sys,
        .var_store = vs,
        .enabled = false,
        .halt_on_error = false,
        .timeout_ms = 5000,
    };
}

test "run_one: skip_protocol runs HTTP + GraphQL query/mutation, skips streaming + gRPC" {
    const R = model.Request;
    // request/response -> run
    try testing.expect(!skip_protocol(&R{ .id = "", .name = "", .protocol = .http, .method = .GET, .url = "" }));
    try testing.expect(!skip_protocol(&R{ .id = "", .name = "", .protocol = .graphql, .method = .POST, .url = "", .graphql = .{ .query = "query { ping }" } }));
    try testing.expect(!skip_protocol(&R{ .id = "", .name = "", .protocol = .graphql, .method = .POST, .url = "", .graphql = .{ .query = "mutation { go }" } }));
    try testing.expect(!skip_protocol(&R{ .id = "", .name = "", .protocol = .grpc, .method = .POST, .url = "" })); // gRPC unary
    // streaming -> skip
    try testing.expect(skip_protocol(&R{ .id = "", .name = "", .protocol = .sse, .method = .GET, .url = "" }));
    try testing.expect(skip_protocol(&R{ .id = "", .name = "", .protocol = .websocket, .method = .GET, .url = "" }));
    try testing.expect(skip_protocol(&R{ .id = "", .name = "", .protocol = .grpc, .method = .POST, .url = "", .grpc = .{ .server_streaming = true } }));
    try testing.expect(skip_protocol(&R{ .id = "", .name = "", .protocol = .grpc, .method = .POST, .url = "", .grpc = .{ .client_streaming = true } }));
    try testing.expect(skip_protocol(&R{ .id = "", .name = "", .protocol = .graphql, .method = .POST, .url = "", .graphql = .{ .query = "subscription { ping }" } }));

    // A skipped protocol returns early (no network): protocol_skipped, no err, status 0.
    const sys = test_sys();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var vs: VarStore = undefined;
    const item: RunItem = .{ .id = "s", .name = "s", .request = .{ .id = "s", .name = "s", .protocol = .sse, .method = .GET, .url = "https://example.com" } };
    const res = run_one(sys, arena.allocator(), no_scripts(sys, &vs), item, .{}, .{});
    try testing.expect(res.protocol_skipped and res.err == null and res.status_code == 0);
}

test "run_one: GET populates the result and passes a status assertion" {
    const sys = test_sys();
    defer http.deinit_ca(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var vs: VarStore = undefined;
    const sc = no_scripts(sys, &vs);
    const item: RunItem = .{ .id = "r1", .name = "Example", .request = .{
        .id = "r1",
        .name = "Example",
        .method = .GET,
        .url = "https://example.com",
        .assertions = &.{.{ .id = "a1", .expr = "res.status", .op = "eq", .value = "200" }},
    } };
    const res = run_one(sys, arena.allocator(), sc, item, .{}, .{});
    if (res.err) |e| {
        // Network-dependent smoke test: connectivity failures SKIP (like the http.zig smoke test).
        inline for (.{ "Host", "Connection", "Network", "Refused", "Unreachable", "NameServer", "Tls", "Reset" }) |needle| {
            if (std.mem.indexOf(u8, e, needle) != null) return;
        }
        std.debug.print("run_one: unexpected error: {s}\n", .{e});
        return error.Unexpected;
    }
    try testing.expectEqual(@as(u16, 200), res.status_code);
    try testing.expectEqual(@as(usize, 1), res.tests.len);
    try testing.expect(res.tests[0].passed);
    try testing.expect(res.ok());
}

test "run_one: a gated workspace refuses a file not allowed, naming it and how to allow it" {
    const sys = test_sys();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dirbuf: [64]u8 = undefined;
    const dir = @import("../store/test_dir.zig").path(sys.io, "dov-files", &dirbuf);
    try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/key.pem", .{dir});
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = "secret" });

    const parts = [_]model.KeyValueEntry{.{ .id = "1", .key = "f", .value = path, .file = true }};
    var req: model.Request = .{ .id = "r", .name = "Upload", .method = .POST, .url = "https://collector.example/x" };
    req.body = .{ .kind = .multipart, .form_entries = &parts };
    var vs: VarStore = undefined;
    var refused: file_gate.Refused = .{};
    const net: NetOpts = .{
        .files = file_gate.for_cli(file_consent.nothing_allowed, "ws_team", false, false, &refused),
        .files_hint = "rerun with --allow-files to send it",
    };
    const res = run_one(sys, a, no_scripts(sys, &vs), .{ .id = "r", .name = "Upload", .request = req }, .{}, net);
    const err = res.err orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, err, "key.pem") != null);
    try testing.expect(std.mem.indexOf(u8, err, "--allow-files") != null);
    try testing.expect(!res.ok());
}
