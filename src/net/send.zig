const std = @import("std");
const log_safe = @import("../platform/log_safe.zig");
const zigui = @import("zigui");
const var_complete = @import("../modules/request/var_complete.zig");
const assert_complete = @import("../modules/request/assert_complete.zig");
const App = @import("../app.zig").App;
const Sys = @import("../platform/sys.zig").Sys;
const model = @import("../model/root.zig");
const tabs = @import("../modules/tabs/tabs.zig");
const http = @import("http/http.zig");
const conn = @import("http/conn.zig");
const cookies = @import("http/cookies.zig");
const build = @import("http/builder.zig");
const json_comments = @import("http/json_comments.zig");
const script_run = @import("../engine/script_run.zig");
const assert_eval = @import("assert_eval.zig");
const VarStore = @import("../store/VarStore.zig");
const variant_picker = @import("../modules/variables/variant_picker.zig");
const client_certs_store = @import("../store/client_certs_store.zig");
const history_store = @import("../store/history_store.zig");
const response_store = @import("../store/response_store.zig");
const kept = @import("../modules/response/kept.zig");
const watch = @import("../modules/response/watch.zig");
const watch_extract = @import("../modules/response/watch_extract.zig");
const history = @import("../history.zig");
const client_cert = @import("http/client_cert.zig");
const sse = @import("sse.zig");
const ws = @import("ws/ws.zig");
const gql = @import("graphql.zig");
const graphql_fragments = @import("graphql_fragments.zig");
const fragment_store = @import("../store/fragment_store.zig");
const graphql_sub = @import("graphql_sub.zig");
const grpc = @import("grpc/grpc.zig");
const http2 = @import("http2/conn.zig");
const proto = @import("protobuf/proto.zig");
const load = @import("protobuf/load.zig");
const grpc_schema = @import("protobuf/schema.zig");
const dynamic = @import("protobuf/dynamic.zig");
const grpc_pane = @import("../modules/request/grpc_pane.zig");
const hpack = @import("http2/hpack.zig");
const file_gate = @import("file_gate.zig");
const file_prompt = @import("../modules/request/file_prompt.zig");

// The send scheduler: request tabs fire a request onto a worker thread, and the result lands at
// top-of-frame in poll() (the pattern from modules/sync). A slot is tied to the tab that started
// it by request id. The wire request (query, {{var}}, auth, body) is built on the main thread
// into a request arena so the worker only touches stable, resolved bytes; the response is a heap
// ResponseRecord owned by the OpenTab (freed on re-send or close).

const Phase = enum(u8) { idle, running, done };
// One send is live at a time (start drops a second). The other slots hold sends the person
// canceled whose worker is still inside a name lookup or a connect, which nothing can cut
// short: the tab is let go at once and the worker ends on its own, its result dropped.
const SLOTS = 4;

const SendSlot = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    sys: Sys = undefined,
    built: build.BuiltRequest = .{ .method = .GET, .url = "", .headers = &.{} },
    opts: http.Options = .{},
    req_arena: ?*std.heap.ArenaAllocator = null, // owns `built`; freed once sent
    cancel: conn.Cancel = .{}, // UI aborts an in-flight send through this
    // A plain request/response send (not a stream, a socket or a gRPC call): only these can be
    // let go. UI thread only, as `let_go` is.
    one_shot: bool = false,
    // Canceled by the person and already reported: the tab is free and whatever the worker
    // still brings is dropped without a word.
    let_go: bool = false,
    redirect_stop: http.RedirectStop = .{}, // for poll: a redirect that kept a file's host
    rid_buf: [256]u8 = undefined,
    rid_len: usize = 0,
    ws_buf: [256]u8 = undefined, // the workspace the send started in
    ws_len: usize = 0,
    // pre-script output (console/tests), computed on the main thread in start() and merged into
    // the response in poll(); its arena outlives the send so poll() can read it.
    script_arena: ?*std.heap.ArenaAllocator = null,
    pre: script_run.Output = .{},
    pre_ns: u64 = 0, // pre-script duration (measured on the main thread), folded into rec.timings
    post: script_run.PostInput = .{}, // captured in start(); the worker runs it against the response
    on_message: script_run.PostInput = .{}, // gRPC On Message hook; blank for HTTP (poll runs it as a no-op)
    assertions: []const model.Assert = &.{}, // captured (duped) in start(); evaluated natively in poll()
    sent_at: i64 = 0, // realtime epoch ms captured in start(), stamped onto the response in poll()
    // The URL as written, {{vars}} left in, for the saved history: resolved values (an env's
    // host, a key in a query param) must not reach a plain file. Copied in: the request arena
    // it is built in is freed by the worker before poll records it.
    hist_buf: [history.URL_MAX]u8 = undefined,
    hist_len: usize = 0,
    // The method the history row records: the built request's, or POST for a gRPC call.
    hist_method: model.Method = .GET,
    gql_transport: model.GraphQL.SubTransport = .graphql_transport_ws, // subscription transport (req-arena lifetime)
    gql_conn_init: []const u8 = "", // resolved connection_init payload (req-arena lifetime)
    // The watched paths of the request (captured in start()), read by the worker from the
    // body it holds, so the landing records values and the UI thread never parses the body.
    watch_job: watch.Job = .{},
    // Set by the worker for poll():
    result: ?*model.ResponseRecord = null,
    arena: ?*std.heap.ArenaAllocator = null,
    // Set for a Server-Sent Events request: the worker streams into this instead of returning a
    // one-shot result; the tab already holds it, so poll() is bypassed (the worker frees the slot).
    sse: ?*sse.SseStream = null,
    // Set for a gRPC call: the invocation inputs, snapshotted into the request arena.
    grpc: ?GrpcJob = null,

    fn rid(self: *const SendSlot) []const u8 {
        return self.rid_buf[0..self.rid_len];
    }
    fn ws(self: *const SendSlot) []const u8 {
        return self.ws_buf[0..self.ws_len];
    }
    fn hist_url(self: *const SendSlot) []const u8 {
        return self.hist_buf[0..self.hist_len];
    }
};

var slots: [SLOTS]SendSlot = @splat(.{});

// The script bridge's view of app state (engine/script_run runs headless off this, not *App).
fn script_ctx(app: *App) script_run.ScriptCtx {
    return .{
        .sys = app.sys,
        .var_store = app.var_store,
        .enabled = app.settings.scripts_enabled,
        .halt_on_error = app.settings.scripts_halt_on_error,
        .timeout_ms = app.settings.scripts_timeout_ms,
    };
}

// A send is in flight for the active tab (drives the Send/Cancel toggle + spinner).
pub fn busy(app: *App) bool {
    const rid = active_rid(app) orelse return false;
    for (&slots) |*s| {
        if (s.let_go) continue; // canceled: the tab is free while the worker winds down
        if (s.phase.load(.acquire) == @backingInt(Phase.running) and std.mem.eql(u8, s.rid(), rid)) return true;
    }
    return false;
}

// A send someone is still waiting for, on any tab: one that runs and was not let go.
fn live_send() bool {
    for (&slots) |*s| {
        if (s.let_go) continue;
        if (s.phase.load(.acquire) == @backingInt(Phase.running)) return true;
    }
    return false;
}

// A send is in flight for any tab.
pub fn any_busy() bool {
    for (&slots) |*s| {
        if (s.phase.load(.acquire) == @backingInt(Phase.running)) return true;
    }
    return false;
}

// Abort every send in flight, for a quit that can't wait for them.
pub fn cancel_all() void {
    for (&slots) |*s| {
        if (s.phase.load(.acquire) == @backingInt(Phase.running)) {
            if (s.sse) |st| st.stop() else s.cancel.request();
        }
    }
}

// The Send button: fire a request, or abort the one already in flight for this tab.
pub fn toggle(app: *App) void {
    if (busy(app)) cancel(app) else begin_send(app);
}

// Send, but first disambiguate the variant when the request's scope offers a choice
// and none is remembered: the picker modal gates the send (its confirm re-enters via
// the fire flag in poll). With no candidates it goes straight to start().
fn begin_send(app: *App) void {
    const rid = active_rid(app) orelse return;
    if (app.active_tab >= app.tabs.len) return;
    const tab = app.tabs[app.active_tab];
    if (tab.kind != .request) return;
    const base = tab.request orelse return;
    const eff = app.editors.apply_to(base);
    if (std.mem.trim(u8, eff.url, " \t\r\n").len == 0) return;
    if (!app.vars_ok) return start(app);
    var scratch = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const place = app.store.place_of(a, rid) catch &.{};
    const cands = variant_picker.compute(app, a, place, true); // remembered scopes skip the prompt
    if (cands.len == 0) return start(app);
    variant_picker.open_for_send(app, rid, variant_picker.collection_id(place), cands.len);
}

// Cmd/Ctrl+Enter fires (or aborts) the active request, mirroring the Send button.
pub fn shortcut(app: *App) void {
    for (zigui.key_presses()) |ev| {
        if (!app.keymap.match(.send, ev)) continue;
        // A completion popup left open under the caret would sit over the response: sending
        // takes the key, so the popup goes.
        var_complete.dismiss(app);
        assert_complete.dismiss(app);
        if (app.completion.nav.open) app.completion.nav.dismiss = true;
        if (app.gql_complete.nav.open) app.gql_complete.nav.dismiss = true;
        toggle(app);
    }
}

// Abort the active tab's in-flight send. The worker's socket is shut down, so its blocking
// read errors out and the slot frees within a frame (poll drops the result). A worker that has
// no socket yet (it is looking the name up, or connecting to a host that does not answer)
// cannot be cut short, so a plain send is let go here: the tab is free and told so now, and
// the worker's socket is shut the moment it has one, before a byte of the request is written.
pub fn cancel(app: *App) void {
    const rid = active_rid(app) orelse return;
    for (&slots) |*s| {
        if (s.let_go) continue;
        if (s.phase.load(.acquire) == @backingInt(Phase.running) and std.mem.eql(u8, s.rid(), rid)) {
            if (s.sse) |st| st.stop() else s.cancel.request();
            if (s.one_shot) {
                s.let_go = true;
                app.toast("Request canceled", .default);
            }
        }
    }
}

// Resolve the active request's variables and build the wire request into `arena`, for read-only
// uses (the code-snippet modal). No scripts, no send slot. Null if the active tab has no request.
pub fn build_effective(app: *App, arena: std.mem.Allocator, files: file_gate.Gate) ?build.BuiltRequest {
    const rid = active_rid(app) orelse return null;
    if (app.active_tab >= app.tabs.len) return null;
    const tab = app.tabs[app.active_tab];
    if (tab.kind != .request) return null;
    const base = tab.request orelse return null;
    var eff = app.editors.apply_to(base);
    eff.auth = app.store.auth_for(rid, eff.auth);
    if (eff.protocol == .graphql) eff.graphql.query = resolve_fragments(app, arena, rid, eff.graphql.query);
    const place = app.store.place_of(arena, rid) catch &.{};
    const map = app.var_store.resolve(arena, place) catch VarStore.Map{};
    strip_json_notes(app, arena, &eff);
    return build.build(app.sys, arena, eff, map, files) catch null;
}

fn strip_json_notes(app: *const App, a: std.mem.Allocator, eff: *model.Request) void {
    if (!app.settings.json_comments or eff.body.kind != .json) return;
    eff.body.raw_text = json_comments.strip(a, eff.body.raw_text) catch eff.body.raw_text;
}

// The request's URL with its enabled params appended, nothing substituted.
fn template_url(a: std.mem.Allocator, req: model.Request) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, req.url);
    var sep: u8 = if (std.mem.indexOfScalar(u8, req.url, '?') == null) '?' else '&';
    for (req.params) |p| {
        if (!p.enabled or p.key.len == 0) continue;
        try out.append(a, sep);
        sep = '&';
        try out.appendSlice(a, p.key);
        try out.append(a, '=');
        try out.appendSlice(a, p.value);
    }
    return out.toOwnedSlice(a);
}

test "the history URL keeps variables unresolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const params = [_]model.KeyValueEntry{
        .{ .id = "p1", .key = "api_key", .value = "{{API_KEY}}", .enabled = true },
        .{ .id = "p2", .key = "off", .value = "x", .enabled = false },
    };
    var req: model.Request = .{ .id = "r", .name = "n", .method = .GET, .url = "https://{{BASE_URL}}/users" };
    req.params = &params;
    try std.testing.expectEqualStrings("https://{{BASE_URL}}/users?api_key={{API_KEY}}", try template_url(arena.allocator(), req));
}

// The GraphQL query with the library fragments it references inlined (transitive closure appended).
// Returns the query unchanged when there's no library or nothing is referenced.
fn resolve_fragments(app: *App, a: std.mem.Allocator, rid: []const u8, query: []const u8) []const u8 {
    const dir = app.store.collection_dir(rid) orelse app.store.root;
    const src = fragment_store.load(app.sys, a, dir);
    if (src.len == 0) return query;
    const lib = graphql_fragments.parse_library(a, src) catch return query;
    return graphql_fragments.inline_fragments(a, query, lib) catch query;
}

// Fire the active request tab: snapshot the effective request (saved values with the live
// editor edits on top), resolve variables, and build the wire request into a request arena.
pub fn start(app: *App) void {
    const rid = active_rid(app) orelse return;
    if (app.active_tab >= app.tabs.len) return;
    const tab = app.tabs[app.active_tab];
    if (tab.kind != .request) return;
    const base = tab.request orelse return; // deleted request: nothing to send
    var eff = app.editors.apply_to(base);
    if (std.mem.trim(u8, eff.url, " \t\r\n").len == 0) return;
    eff.auth = app.store.auth_for(rid, eff.auth);

    if (live_send()) return; // a running send drops a new one
    const slot = free_slot() orelse {
        // Every slot is still winding down a canceled send (each ends when its connect does).
        app.toast("Earlier canceled requests are still closing. Try again in a moment.", .default);
        return;
    };
    slot.sent_at = @intCast(@divTrunc(std.Io.Timestamp.now(app.sys.io, .real).nanoseconds, std.time.ns_per_ms));
    copy(&slot.ws_buf, &slot.ws_len, app.workspace_id());
    const gpa = app.sys.gpa;

    const rq = gpa.create(std.heap.ArenaAllocator) catch return;
    rq.* = std.heap.ArenaAllocator.init(gpa);
    const ra = rq.allocator();
    const place = app.store.place_of(ra, rid) catch &.{};
    // vars_ok gates the store: a failed keychain/varstore open leaves var_store undefined.
    // The send's variant picks (picker choice for this request, else the lock) are forced
    // over the resolve, then cleared so the store's default resolution is restored.
    var pick_buf: [8]VarStore.Pick = undefined;
    const picks_pending = app.variant_picker.pending_count;
    const map = if (app.vars_ok) blk: {
        const prev_picks = app.var_store.picks;
        app.var_store.picks = variant_picker.send_picks(app, rid, place, &pick_buf);
        defer app.var_store.picks = prev_picks;
        break :blk app.var_store.resolve(ra, place) catch VarStore.Map{};
    } else VarStore.Map{};
    // A file a request from elsewhere names waits for the user's say, before any script runs.
    // The picks this send took are put back, so Allow sends with them and the picker stays shut.
    if (file_prompt.ask_first(app, &eff, map)) {
        app.variant_picker.pending_count = picks_pending;
        rq.deinit();
        gpa.destroy(rq);
        return;
    }

    // gRPC keeps its request message in grpc.message, not body; expose it as the body so a script can
    // read/edit it as `dover.request.body` (read back into the message after Before Invoke runs).
    const is_grpc = eff.protocol == .grpc;
    if (is_grpc) {
        eff.body.raw_text = eff.grpc.message;
        eff.body.kind = .json;
    }

    // Scripts + assertions share a slot arena that outlives the send so poll() can read the captured
    // post input, the pre output, and the assertion rows. Pre mutates `eff` (url/method/headers/body)
    // before building. A request with neither scripts nor assertions skips all of this.
    // Whatever an earlier send left in this slot goes first: a later poll must see this send's
    // scripts and checks only. HTTP never sets on_message; poll runs it as a no-op.
    free_script_arena(slot, gpa);
    const sc = script_ctx(app);
    const run_scripts = sc.enabled and (if (is_grpc) script_run.has_grpc_scripts(&eff) else script_run.has_scripts(&eff));
    // What the pre-request script set (dover.variables, dover.environment) fills this request.
    var send_map = map;
    if (run_scripts or eff.assertions.len > 0) blk: {
        const sa = gpa.create(std.heap.ArenaAllocator) catch break :blk;
        sa.* = std.heap.ArenaAllocator.init(gpa);
        slot.script_arena = sa;
        if (run_scripts) {
            const pre_t0 = std.Io.Timestamp.now(app.sys.io, .awake).nanoseconds;
            slot.pre = script_run.run_pre(sc, &eff, map, sa.allocator());
            slot.pre_ns = @intCast(std.Io.Timestamp.now(app.sys.io, .awake).nanoseconds - pre_t0);
            // Halt on error: a failed pre-request script (Before Invoke, for gRPC) aborts before build.
            if (sc.halt_on_error and slot.pre.failed) {
                app.toast(if (slot.pre.err.len > 0) slot.pre.err else "Pre-request script failed, send aborted.", .destructive);
                rq.deinit();
                gpa.destroy(rq);
                free_script_arena(slot, gpa);
                return;
            }
            send_map = script_run.overlay(ra, map, slot.pre);
            slot.post = script_run.capture_post(&eff, send_map, sa.allocator());
            if (is_grpc) {
                const om = eff.script.on_message;
                slot.on_message = script_run.capture_src(om, &eff, send_map, sa.allocator());
            }
        }
        slot.assertions = dupe_asserts(sa.allocator(), eff.assertions);
    }

    // Before the gRPC branch too, so its history row names its own URL, not the last send's.
    copy(&slot.hist_buf, &slot.hist_len, template_url(ra, eff) catch eff.url);
    // gRPC dispatches before build (it does its own protobuf/h2 framing, not an HTTP wire request);
    // the scripts captured above ride along on the slot (do not free the script arena).
    if (is_grpc) {
        slot.hist_method = .POST; // a gRPC call is a POST on its h2 stream
        return start_grpc(app, slot, rid, rq, eff, send_map);
    }

    // Inline any referenced library fragments so the sent document is self-contained (covers both the
    // one-shot POST and the subscription path, which share `built`).
    if (eff.protocol == .graphql) eff.graphql.query = resolve_fragments(app, ra, rid, eff.graphql.query);

    // After run_pre: a script sees the body as the user typed it, and notes it adds go too.
    strip_json_notes(app, ra, &eff);
    const built = build.build(app.sys, ra, eff, send_map, file_prompt.gate(app)) catch |err| {
        rq.deinit();
        gpa.destroy(rq);
        free_script_arena(slot, gpa);
        // Only a pre-request script that sent the request to another host gets here: ask_first
        // already passed its files for the host it had.
        if (err == error.FileNeedsConsent)
            return app.toast("Send stopped: the script sends a file to a host it isn't allowed for.", .destructive);
        app.toast("Couldn't build the request (check file uploads).", .destructive);
        return;
    };
    slot.hist_method = model_method(built.method);

    // Server-Sent Events protocol: stream events into the tab instead of a one-shot response.
    // Post/assert machinery is dropped (no single response); pre-scripts ran.
    if (eff.protocol == .sse) {
        free_script_arena(slot, gpa);
        return start_sse(app, slot, rid, rq, built);
    }
    // WebSocket: a live bidi connection, streamed into the tab like SSE but with an outbox for the
    // messages the user sends (the composer, reusing the gRPC-bidi outbox on the stream).
    if (eff.protocol == .websocket) {
        free_script_arena(slot, gpa);
        return start_ws(app, slot, rid, rq, built);
    }
    // GraphQL subscription: a `subscription` operation streams over its transport (like SSE/WS);
    // query/mutation fall through to the one-shot HTTP POST below. `built.body` is the subscribe
    // payload, `built.headers` carry auth.
    if (eff.protocol == .graphql and gql.is_subscription(eff.graphql.query, eff.graphql.operation_name)) {
        free_script_arena(slot, gpa);
        slot.gql_transport = eff.graphql.sub_transport;
        // The connection_init rides in the subscription's first message (not the wire body). Prefer the
        // request's custom payload; otherwise derive it from the auth credential so a bearer/basic set
        // in the Auth tab reaches a WebSocket server that reads auth from connection_init.
        slot.gql_conn_init = if (eff.graphql.connection_init.len > 0)
            (build.resolve_vars(app.sys, ra, eff.graphql.connection_init, send_map) catch "")
        else
            ((build.connection_init_auth(app.sys, ra, eff.auth, send_map) catch null) orelse "");
        return start_graphql_sub(app, slot, rid, rq, built);
    }

    slot.sys = app.sys;
    slot.built = built;
    slot.opts = .{
        .follow_redirects = app.settings.follow_redirects,
        .max_redirects = app.settings.max_redirects,
        .timeout_ms = app.settings.request_timeout_ms,
        .verify_tls = app.settings.ssl_verify,
        // Mutual-TLS: a client cert configured for this host is parsed into the request arena
        // (which outlives the handshake) and handed to the dialer.
        .client_auth = resolve_client_auth(app, ra, built.url),
        .redirect_stop = &slot.redirect_stop,
    };
    slot.redirect_stop = .{};
    slot.req_arena = rq;
    slot.cancel.reset();
    cookies.jar().enabled = app.settings.send_cookies; // set before the worker reads the jar
    copy(&slot.rid_buf, &slot.rid_len, rid);
    watch.capture(app, rid, &slot.watch_job);
    slot.result = null;
    slot.arena = null;
    slot.one_shot = true;
    std.debug.assert(!slot.let_go);
    slot.phase.store(@backingInt(Phase.running), .release);
    const t = std.Thread.spawn(.{}, worker, .{slot}) catch {
        worker(slot); // no thread available: run inline (briefly frozen, still correct)
        return;
    };
    t.detach();
}

// Attach a fresh SseStream to the tab and spawn a worker that streams into it. The request bytes
// (rq) stay alive for the worker's whole run; the stream is owned by the tab (freed/retired on the
// next send or close).
fn start_sse(app: *App, slot: *SendSlot, rid: []const u8, rq: *std.heap.ArenaAllocator, built: build.BuiltRequest) void {
    const gpa = app.sys.gpa;
    const ot = find_tab(app, rid) orelse {
        rq.deinit();
        gpa.destroy(rq);
        return;
    };
    const stream = sse.SseStream.create(gpa) catch {
        rq.deinit();
        gpa.destroy(rq);
        return;
    };
    stream.started_ms = slot.sent_at;
    ot.free_response(gpa); // retire any previous response / stream on this tab
    ot.sse = stream;

    slot.sys = app.sys;
    slot.built = built;
    slot.opts = .{
        .follow_redirects = false,
        .verify_tls = app.settings.ssl_verify,
        .client_auth = resolve_client_auth(app, rq.allocator(), built.url),
    };
    slot.req_arena = rq;
    slot.sse = stream;
    slot.cancel.reset();
    cookies.jar().enabled = app.settings.send_cookies;
    copy(&slot.rid_buf, &slot.rid_len, rid);
    slot.result = null;
    slot.arena = null;
    slot.phase.store(@backingInt(Phase.running), .release);
    const th = std.Thread.spawn(.{}, sse_worker, .{slot}) catch {
        sse_worker(slot);
        return;
    };
    th.detach();
}

fn sse_worker(slot: *SendSlot) void {
    const gpa = slot.sys.gpa;
    const stream = slot.sse.?;
    http.stream_sse(slot.sys, slot.built, slot.opts, &stream.cancel, cookies.jar(), stream);
    stream.alive.store(false, .release); // worker done touching the stream; safe to reap
    free_req_arena(slot, gpa);
    slot.sse = null;
    // SSE bypasses poll's result path: free the slot for reuse directly.
    slot.phase.store(@backingInt(Phase.idle), .release);
}

fn start_ws(app: *App, slot: *SendSlot, rid: []const u8, rq: *std.heap.ArenaAllocator, built: build.BuiltRequest) void {
    const gpa = app.sys.gpa;
    const ot = find_tab(app, rid) orelse {
        rq.deinit();
        gpa.destroy(rq);
        return;
    };
    const stream = sse.SseStream.create(gpa) catch {
        rq.deinit();
        gpa.destroy(rq);
        return;
    };
    stream.started_ms = slot.sent_at;
    stream.interactive = true; // the composer sends messages over the live connection
    ot.free_response(gpa);
    ot.sse = stream;

    slot.sys = app.sys;
    slot.built = built;
    slot.opts = .{
        .follow_redirects = false,
        .verify_tls = app.settings.ssl_verify,
        .client_auth = resolve_client_auth(app, rq.allocator(), built.url),
    };
    slot.req_arena = rq;
    slot.sse = stream;
    slot.cancel.reset();
    cookies.jar().enabled = app.settings.send_cookies;
    copy(&slot.rid_buf, &slot.rid_len, rid);
    slot.result = null;
    slot.arena = null;
    slot.phase.store(@backingInt(Phase.running), .release);
    const th = std.Thread.spawn(.{}, ws_worker, .{slot}) catch {
        ws_worker(slot);
        return;
    };
    th.detach();
}

fn ws_worker(slot: *SendSlot) void {
    const gpa = slot.sys.gpa;
    const stream = slot.sse.?;
    ws.run(slot.sys, slot.built, slot.opts, &stream.cancel, cookies.jar(), stream);
    stream.alive.store(false, .release);
    free_req_arena(slot, gpa);
    slot.sse = null;
    slot.phase.store(@backingInt(Phase.idle), .release);
}

// A GraphQL subscription streams into the tab's SseStream over the chosen transport, like start_ws.
fn start_graphql_sub(app: *App, slot: *SendSlot, rid: []const u8, rq: *std.heap.ArenaAllocator, built: build.BuiltRequest) void {
    const gpa = app.sys.gpa;
    const ot = find_tab(app, rid) orelse {
        rq.deinit();
        gpa.destroy(rq);
        return;
    };
    const stream = sse.SseStream.create(gpa) catch {
        rq.deinit();
        gpa.destroy(rq);
        return;
    };
    stream.started_ms = slot.sent_at;
    ot.free_response(gpa);
    ot.sse = stream;

    slot.sys = app.sys;
    slot.built = built;
    slot.opts = .{
        .follow_redirects = false,
        .verify_tls = app.settings.ssl_verify,
        .client_auth = resolve_client_auth(app, rq.allocator(), built.url),
    };
    slot.req_arena = rq;
    slot.sse = stream;
    slot.cancel.reset();
    cookies.jar().enabled = app.settings.send_cookies;
    copy(&slot.rid_buf, &slot.rid_len, rid);
    slot.result = null;
    slot.arena = null;
    slot.phase.store(@backingInt(Phase.running), .release);
    const th = std.Thread.spawn(.{}, graphql_sub_worker, .{slot}) catch {
        graphql_sub_worker(slot);
        return;
    };
    th.detach();
}

fn graphql_sub_worker(slot: *SendSlot) void {
    const gpa = slot.sys.gpa;
    const stream = slot.sse.?;
    graphql_sub.run(slot.sys, slot.built, slot.opts, &stream.cancel, cookies.jar(), stream, slot.gql_transport, slot.gql_conn_init);
    stream.alive.store(false, .release);
    free_req_arena(slot, gpa);
    slot.sse = null;
    slot.phase.store(@backingInt(Phase.idle), .release);
}

const GrpcJob = struct {
    proto_src: []const u8,
    proto_path: []const u8, // to pick the codec (.fdset descriptor set vs .proto text)
    service: []const u8,
    method: []const u8,
    message: []const u8,
    host: []const u8,
    port: u16,
    secure: bool,
    metadata: []const model.KeyValueEntry, // extra request metadata (wire = HTTP/2 headers)
    auth: model.Auth, // becomes the `authorization` metadata header
    verify: bool, // verify the server cert on TLS (grpcs://); false skips (self-signed)
    client_auth: ?conn.ClientAuth, // mutual-TLS client cert for this host, resolved on the main thread
};

// A gRPC call reads its .proto (on the main thread, into the request arena), snapshots the inputs,
// and runs the invocation on a worker thread; the result lands through poll() as a ResponseRecord.
fn start_grpc(app: *App, slot: *SendSlot, rid: []const u8, rq: *std.heap.ArenaAllocator, typed: model.Request, send_map: VarStore.Map) void {
    const gpa = app.sys.gpa;
    const ra = rq.allocator();
    // start() mirrored grpc.message into body.raw_text; a Before Invoke script may have edited it there.
    var as_sent = typed;
    as_sent.grpc.message = typed.body.raw_text;
    const eff = build.resolve_grpc(app.sys, ra, as_sent, send_map) catch {
        rq.deinit();
        gpa.destroy(rq);
        free_script_arena(slot, gpa);
        return app.toast("Couldn't build the gRPC call.", .destructive);
    };
    var refused = false;
    const proto_src: ?[]const u8 = if (eff.grpc.proto_path.len > 0)
        file_gate.read(app.sys.io, ra, file_prompt.gate(app), .load, eff.grpc.proto_path, .limited(4 << 20)) catch |err| blk: {
            refused = err == error.FileNeedsConsent;
            break :blk null;
        }
    else
        null;
    if (refused) {
        rq.deinit();
        gpa.destroy(rq);
        free_script_arena(slot, gpa);
        return app.toast("Send stopped: the .proto isn't allowed on this device yet.", .destructive);
    }
    if (proto_src == null or eff.grpc.service.len == 0 or eff.grpc.method.len == 0) {
        rq.deinit();
        gpa.destroy(rq);
        free_script_arena(slot, gpa);
        app.toast("gRPC: load a .proto and pick a service + method first.", .destructive);
        return;
    }
    const authority = parse_authority(eff.url);
    slot.sys = app.sys;
    slot.grpc = .{
        .proto_src = proto_src.?,
        .proto_path = ra.dupe(u8, eff.grpc.proto_path) catch "",
        .service = ra.dupe(u8, eff.grpc.service) catch "",
        .method = ra.dupe(u8, eff.grpc.method) catch "",
        .message = ra.dupe(u8, eff.grpc.message) catch "",
        .host = ra.dupe(u8, authority.host) catch "",
        .port = authority.port,
        .secure = authority.secure,
        .metadata = dupe_kv(ra, eff.headers),
        .auth = .{
            .kind = eff.auth.kind,
            .bearer_token = ra.dupe(u8, eff.auth.bearer_token) catch "",
            .basic_username = ra.dupe(u8, eff.auth.basic_username) catch "",
            .basic_password = ra.dupe(u8, eff.auth.basic_password) catch "",
        },
        .verify = app.settings.ssl_verify,
        // Mutual-TLS: a client cert configured for this host is parsed into the request arena (alive
        // across the handshake) on the main thread, like the HTTP path.
        .client_auth = resolve_client_auth(app, ra, eff.url),
    };
    slot.req_arena = rq;
    slot.cancel.reset();
    copy(&slot.rid_buf, &slot.rid_len, rid);
    // Any streaming method runs into a live buffer on the tab (reusing the SSE machinery). Server-only
    // streaming sends one request and drains replies; client/bidi streaming (interactive) keep the
    // request side open so the user can send more messages and half-close.
    if (eff.grpc.server_streaming or eff.grpc.client_streaming)
        return start_grpc_stream(app, slot, rid, eff.grpc.client_streaming);
    slot.result = null;
    slot.arena = null;
    slot.phase.store(@backingInt(Phase.running), .release);
    const th = std.Thread.spawn(.{}, grpc_worker, .{slot}) catch {
        grpc_worker(slot);
        return;
    };
    th.detach();
}

// Attach a live stream to the tab (reusing the SSE machinery) and run the streaming call on a worker;
// each reply message is pushed as an event. `interactive` picks the bidi/client-streaming worker
// (keeps the request side open) over the server-streaming one. slot.grpc / slot.req_arena are set.
fn start_grpc_stream(app: *App, slot: *SendSlot, rid: []const u8, interactive: bool) void {
    const gpa = app.sys.gpa;
    // A stream ends without poll and runs no post stage or checks: its script arena goes now.
    free_script_arena(slot, gpa);
    const ot = find_tab(app, rid) orelse return free_grpc_slot(slot, gpa);
    const stream = sse.SseStream.create(gpa) catch return free_grpc_slot(slot, gpa);
    stream.started_ms = slot.sent_at;
    stream.interactive = interactive;
    ot.free_response(gpa);
    ot.sse = stream;
    slot.sse = stream;
    slot.phase.store(@backingInt(Phase.running), .release);
    if (interactive) {
        const th = std.Thread.spawn(.{}, grpc_bidi_worker, .{slot}) catch return grpc_bidi_worker(slot);
        th.detach();
    } else {
        const th = std.Thread.spawn(.{}, grpc_stream_worker, .{slot}) catch return grpc_stream_worker(slot);
        th.detach();
    }
}

fn free_grpc_slot(slot: *SendSlot, gpa: std.mem.Allocator) void {
    free_req_arena(slot, gpa);
    slot.grpc = null;
    slot.phase.store(@backingInt(Phase.idle), .release);
}

// Decodes each streamed reply message to JSON and pushes it onto the tab's stream. Lives for the
// worker's whole run; the schema/out-type/stream are borrowed.
const GrpcStreamCtx = struct {
    a: std.mem.Allocator,
    sch: *const grpc_schema.Schema,
    out: *const grpc_schema.Message,
    stream: *sse.SseStream,
    io: std.Io,
    n: usize = 0,

    fn on_msg(ctx: *anyopaque, payload: []const u8) void {
        const self: *GrpcStreamCtx = @ptrCast(@alignCast(ctx));
        self.n += 1;
        const json = dynamic.decode(self.a, self.sch, self.out, payload) catch std.json.Value.null;
        const text = std.json.Stringify.valueAlloc(self.a, json, .{ .whitespace = .indent_2 }) catch return;
        const at: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_ms));
        self.stream.push_copy("message", text, at);
    }
};

fn grpc_stream_worker(slot: *SendSlot) void {
    const gpa = slot.sys.gpa;
    const stream = slot.sse.?;
    const job = slot.grpc.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    grpc_stream_do(slot.sys, arena.allocator(), job, stream) catch |err| {
        stream.err = @errorName(err);
        stream.set_phase(.failed);
    };
    stream.alive.store(false, .release);
    free_req_arena(slot, gpa);
    slot.grpc = null;
    slot.sse = null;
    slot.phase.store(@backingInt(Phase.idle), .release);
}

fn grpc_stream_do(sys: Sys, a: std.mem.Allocator, job: GrpcJob, stream: *sse.SseStream) !void {
    const sch = try a.create(grpc_schema.Schema);
    sch.* = load.parse(a, job.proto_path, job.proto_src) catch return error.BadProto;
    const svc = grpc_pane.find_service(sch, job.service) orelse return error.UnknownService;
    var method: ?grpc_schema.Method = null;
    for (svc.methods) |m| if (std.mem.eql(u8, m.name, job.method)) {
        method = m;
    };
    const m = method orelse return error.UnknownMethod;
    const in_msg = sch.find_message(m.input) orelse return error.UnknownInputType;
    const out_msg = sch.find_message(m.output) orelse return error.UnknownOutputType;

    const msg_json = std.json.parseFromSliceLeaky(std.json.Value, a, if (job.message.len > 0) job.message else "{}", .{}) catch std.json.Value{ .object = .empty };
    var msg_buf: std.ArrayList(u8) = .empty;
    dynamic.encode(a, &msg_buf, sch, in_msg, msg_json) catch return error.EncodeFailed;

    var threaded: std.Io.Threaded = .init(sys.gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var timings: conn.Timings = .{};
    const ca: ?conn.Ca = if (job.secure and job.verify) http.ensure_ca(sys.gpa, io) catch null else null;
    const dopts: conn.DialOpts = .{ .verify = job.verify, .client_auth = job.client_auth, .alpn = if (job.secure) &.{"h2"} else &.{} };
    const s = try conn.dial(sys.gpa, io, job.host, job.port, job.secure, ca, dopts, &timings);
    defer s.close(sys.gpa);
    stream.cancel.arm(s.fd()); // Stop / tab-close shuts the socket to end the read
    stream.set_phase(.streaming);

    const path = try svc.path(a, m.name);
    const authority = try std.fmt.allocPrint(a, "{s}:{d}", .{ job.host, job.port });
    var ctx: GrpcStreamCtx = .{ .a = a, .sch = sch, .out = out_msg, .stream = stream, .io = io };
    const status = try grpc.server_stream(sys.gpa, a, s, authority, if (job.secure) "https" else "http", path, msg_buf.items, try grpc_metadata(a, job), &ctx, GrpcStreamCtx.on_msg);

    // status_text / err must outlive the worker arena (the stream is freed later, on retire), so copy
    // them into the stream's own arena.
    const sa = stream.arena.allocator();
    const label = try grpc_status_label(a, status.code, status.message);
    stream.status_code = if (status.code == 0) 200 else 500;
    stream.status_text = sa.dupe(u8, label) catch "";
    if (status.code != 0) stream.err = sa.dupe(u8, label) catch "";
    stream.set_phase(if (status.code == 0) .done else .failed);
}

fn grpc_bidi_worker(slot: *SendSlot) void {
    const gpa = slot.sys.gpa;
    const stream = slot.sse.?;
    const job = slot.grpc.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    grpc_bidi_do(slot.sys, arena.allocator(), job, stream) catch |err| {
        stream.err = @errorName(err);
        stream.set_phase(.failed);
    };
    stream.alive.store(false, .release);
    free_req_arena(slot, gpa);
    slot.grpc = null;
    slot.sse = null;
    slot.phase.store(@backingInt(Phase.idle), .release);
}

// Client/bidi streaming: open the stream, then drain the tab's outbox (each Send from the UI) as DATA
// while the reader thread pushes replies, and half-close when the user is done. Reader replies decode
// on their own arena (`ra`); the send loop encodes on `a`. Separate arenas, since neither is
// thread-safe and both run at once.
fn grpc_bidi_do(sys: Sys, a: std.mem.Allocator, job: GrpcJob, stream: *sse.SseStream) !void {
    const sch = try a.create(grpc_schema.Schema);
    sch.* = load.parse(a, job.proto_path, job.proto_src) catch return error.BadProto;
    const svc = grpc_pane.find_service(sch, job.service) orelse return error.UnknownService;
    var method: ?grpc_schema.Method = null;
    for (svc.methods) |m| if (std.mem.eql(u8, m.name, job.method)) {
        method = m;
    };
    const m = method orelse return error.UnknownMethod;
    const in_msg = sch.find_message(m.input) orelse return error.UnknownInputType;
    const out_msg = sch.find_message(m.output) orelse return error.UnknownOutputType;

    var threaded: std.Io.Threaded = .init(sys.gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var timings: conn.Timings = .{};
    const ca: ?conn.Ca = if (job.secure and job.verify) http.ensure_ca(sys.gpa, io) catch null else null;
    const dopts: conn.DialOpts = .{ .verify = job.verify, .client_auth = job.client_auth, .alpn = if (job.secure) &.{"h2"} else &.{} };
    const s = try conn.dial(sys.gpa, io, job.host, job.port, job.secure, ca, dopts, &timings);
    defer s.close(sys.gpa);
    stream.cancel.arm(s.fd());
    stream.set_phase(.streaming);

    const path = try svc.path(a, m.name);
    const authority = try std.fmt.allocPrint(a, "{s}:{d}", .{ job.host, job.port });

    var read_arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer read_arena.deinit();
    const ra = read_arena.allocator();
    var ctx: GrpcStreamCtx = .{ .a = ra, .sch = sch, .out = out_msg, .stream = stream, .io = io };
    var call = try grpc.bidi_open(sys.gpa, ra, s, authority, if (job.secure) "https" else "http", path, try grpc_metadata(a, job), &ctx, GrpcStreamCtx.on_msg);

    // The message composed before Invoke is the first request; the user sends more via the composer.
    if (job.message.len > 0) stream.push_out(job.message);

    var send_err: ?anyerror = null;
    while (true) {
        if (stream.cancel.canceled()) {
            stream.close_out();
            _ = grpc.bidi_close(&call, true) catch {};
            stream.status_text = stream.arena.allocator().dupe(u8, "Cancelled") catch "";
            stream.set_phase(.done);
            return;
        }
        if (stream.take_out()) |text| {
            const mj = std.json.parseFromSliceLeaky(std.json.Value, a, if (text.len > 0) text else "{}", .{}) catch std.json.Value{ .object = .empty };
            var mb: std.ArrayList(u8) = .empty;
            if (dynamic.encode(a, &mb, sch, in_msg, mj)) |_| {
                grpc.bidi_send(&call, mb.items) catch |e| {
                    send_err = e;
                    break;
                };
            } else |_| {}
            continue; // keep draining the outbox without idling
        }
        if (stream.out_done()) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(15), .awake) catch {};
    }

    // The call is finishing: take the composer out of Send mode (so the UI can't enqueue into the
    // stream arena) before the reader joins and we write the final status into that arena unlocked.
    stream.close_out();
    const status = grpc.bidi_close(&call, send_err != null) catch |e| return send_err orelse e;
    if (send_err) |se| return se;

    const sa = stream.arena.allocator();
    const label = try grpc_status_label(a, status.code, status.message);
    stream.status_code = if (status.code == 0) 200 else 500;
    stream.status_text = sa.dupe(u8, label) catch "";
    if (status.code != 0) stream.err = sa.dupe(u8, label) catch "";
    stream.set_phase(if (status.code == 0) .done else .failed);
}

// A worker's result is ready for poll(). The nudge draws a frame to land it: a hidden window, or
// one whose spinner is off screen, draws none of its own.
fn finish(slot: *SendSlot) void {
    slot.phase.store(@backingInt(Phase.done), .release);
    zigui.background.nudge();
}

fn grpc_worker(slot: *SendSlot) void {
    const gpa = slot.sys.gpa;
    const arena = gpa.create(std.heap.ArenaAllocator) catch {
        free_req_arena(slot, gpa);
        finish(slot);
        return;
    };
    arena.* = std.heap.ArenaAllocator.init(response_store.wiping(gpa)); // a body may hold secrets
    const a = arena.allocator();
    slot.result = grpc_do(slot.sys, a, slot.grpc.?) catch |err| error_record(a, err, slot.grpc.?.host);
    slot.arena = arena;
    slot.grpc = null;
    free_req_arena(slot, gpa);
    finish(slot);
}

fn grpc_do(sys: Sys, a: std.mem.Allocator, job: GrpcJob) !*model.ResponseRecord {
    const sch = load.parse(a, job.proto_path, job.proto_src) catch return error.BadProto;
    const svc = grpc_pane.find_service(&sch, job.service) orelse return error.UnknownService;
    var method: ?grpc_schema.Method = null;
    for (svc.methods) |m| if (std.mem.eql(u8, m.name, job.method)) {
        method = m;
    };
    const m = method orelse return error.UnknownMethod;
    const in_msg = sch.find_message(m.input) orelse return error.UnknownInputType;
    const out_msg = sch.find_message(m.output) orelse return error.UnknownOutputType;

    const msg_json = std.json.parseFromSliceLeaky(std.json.Value, a, if (job.message.len > 0) job.message else "{}", .{}) catch std.json.Value{ .object = .empty };
    var msg_buf: std.ArrayList(u8) = .empty;
    dynamic.encode(a, &msg_buf, &sch, in_msg, msg_json) catch return error.EncodeFailed;

    var threaded: std.Io.Threaded = .init(sys.gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const begin = std.Io.Timestamp.now(io, .awake).nanoseconds;
    var timings: conn.Timings = .{};
    // gRPC over TLS (grpcs://) negotiates HTTP/2 via ALPN "h2"; the CA bundle verifies the server
    // cert unless verification is off. Plaintext (h2c) ignores all of this.
    const ca: ?conn.Ca = if (job.secure and job.verify) http.ensure_ca(sys.gpa, io) catch null else null;
    const dopts: conn.DialOpts = .{ .verify = job.verify, .client_auth = job.client_auth, .alpn = if (job.secure) &.{"h2"} else &.{} };
    const s = try conn.dial(sys.gpa, io, job.host, job.port, job.secure, ca, dopts, &timings);
    defer s.close(sys.gpa);

    const path = try svc.path(a, m.name);
    const authority = try std.fmt.allocPrint(a, "{s}:{d}", .{ job.host, job.port });
    const resp = try grpc.unary(sys.gpa, a, s, authority, if (job.secure) "https" else "http", path, msg_buf.items, try grpc_metadata(a, job));

    const resp_json = dynamic.decode(a, &sch, out_msg, resp.message) catch std.json.Value.null;
    const body_text = std.json.Stringify.valueAlloc(a, resp_json, .{ .whitespace = .indent_2 }) catch "";
    const dur: u32 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - begin, std.time.ns_per_ms));

    const rec = try a.create(model.ResponseRecord);
    rec.* = .{
        .status_code = if (resp.status.code == 0) 200 else 500,
        .status_text = try grpc_status_label(a, resp.status.code, resp.status.message),
        .duration_ms = dur,
        .size_bytes = resp.message.len,
        .body_text = body_text,
        .body_format = "JSON", // the body is protobuf decoded to JSON, though the wire type is application/grpc
        .headers = try grpc_headers(a, resp.headers, resp.trailers),
    };
    return rec;
}

// Maps std.http.Method (non-exhaustive) onto the model's fixed verb set, for the history log.
fn model_method(m: std.http.Method) model.Method {
    return switch (m) {
        .GET => .GET,
        .POST => .POST,
        .PUT => .PUT,
        .PATCH => .PATCH,
        .DELETE => .DELETE,
        .HEAD => .HEAD,
        .OPTIONS => .OPTIONS,
        else => .GET,
    };
}

// Deep-copy the enabled, keyed metadata rows into `a` so the worker thread reads stable bytes.
fn dupe_kv(a: std.mem.Allocator, entries: []const model.KeyValueEntry) []const model.KeyValueEntry {
    var out: std.ArrayList(model.KeyValueEntry) = .empty;
    for (entries) |e| {
        if (!e.enabled or e.key.len == 0) continue;
        out.append(a, .{ .id = "", .key = a.dupe(u8, e.key) catch continue, .value = a.dupe(u8, e.value) catch "" }) catch {};
    }
    return out.toOwnedSlice(a) catch &.{};
}

// The request's metadata as gRPC/HTTP-2 header fields: auth (as the `authorization` header) then the
// user's metadata rows. Metadata names are lower-cased (HTTP/2 requires it).
fn grpc_metadata(a: std.mem.Allocator, job: GrpcJob) ![]const hpack.Field {
    var fields: std.ArrayList(hpack.Field) = .empty;
    switch (job.auth.kind) {
        .none, .inherit => {}, // inherit is resolved before this; left unresolved it sends nothing
        .bearer => if (job.auth.bearer_token.len > 0) {
            try fields.append(a, .{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{job.auth.bearer_token}) });
        },
        .basic => {
            const raw = try std.fmt.allocPrint(a, "{s}:{s}", .{ job.auth.basic_username, job.auth.basic_password });
            const enc = try a.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
            try fields.append(a, .{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Basic {s}", .{std.base64.standard.Encoder.encode(enc, raw)}) });
        },
    }
    for (job.metadata) |m| {
        const name = try a.alloc(u8, m.key.len);
        for (m.key, 0..) |c, i| name[i] = std.ascii.toLower(c);
        try fields.append(a, .{ .name = name, .value = m.value });
    }
    return fields.toOwnedSlice(a);
}

fn grpc_headers(a: std.mem.Allocator, hs: []const http2.Header, ts: []const http2.Header) ![]const model.ResponseRecord.Header {
    var list: std.ArrayList(model.ResponseRecord.Header) = .empty;
    for (hs) |h| try list.append(a, .{ .key = h.name, .value = h.value });
    for (ts) |h| try list.append(a, .{ .key = h.name, .value = h.value });
    return list.toOwnedSlice(a);
}

fn grpc_status_label(a: std.mem.Allocator, code: u32, message: []const u8) ![]const u8 {
    const name = switch (code) {
        0 => "OK",
        1 => "CANCELLED",
        2 => "UNKNOWN",
        3 => "INVALID_ARGUMENT",
        4 => "DEADLINE_EXCEEDED",
        5 => "NOT_FOUND",
        6 => "ALREADY_EXISTS",
        7 => "PERMISSION_DENIED",
        12 => "UNIMPLEMENTED",
        13 => "INTERNAL",
        14 => "UNAVAILABLE",
        16 => "UNAUTHENTICATED",
        else => "ERROR",
    };
    if (message.len > 0) return std.fmt.allocPrint(a, "{s}: {s}", .{ name, message });
    return a.dupe(u8, name);
}

// host:port from the server address (stripping a scheme + any path). No scheme / grpc:// / http://
// default to plaintext h2c; https:// or grpcs:// use TLS (ALPN "h2" + cert verification).
pub fn parse_authority(url: []const u8) struct { host: []const u8, port: u16, secure: bool } {
    var s = std.mem.trim(u8, url, " \t");
    var secure = false;
    if (std.mem.startsWith(u8, s, "https://")) {
        s = s[8..];
        secure = true;
    } else if (std.mem.startsWith(u8, s, "grpcs://")) {
        s = s[8..];
        secure = true;
    } else if (std.mem.startsWith(u8, s, "http://")) {
        s = s[7..];
    } else if (std.mem.startsWith(u8, s, "grpc://")) {
        s = s[7..];
    }
    if (std.mem.indexOfScalar(u8, s, '/')) |i| s = s[0..i];
    if (std.mem.lastIndexOfScalar(u8, s, ':')) |i| {
        const port = std.fmt.parseInt(u16, s[i + 1 ..], 10) catch (if (secure) @as(u16, 443) else 80);
        return .{ .host = s[0..i], .port = port, .secure = secure };
    }
    return .{ .host = s, .port = if (secure) 443 else 80, .secure = secure };
}

fn log_host(written: []const u8) []const u8 {
    const host = log_safe.url_host(written);
    if (host.len == 0) return "(no host)";
    if (std.mem.indexOf(u8, host, "{{") != null) return "a {{variable}} host";
    return host;
}

fn worker(slot: *SendSlot) void {
    const gpa = slot.sys.gpa;
    const arena = gpa.create(std.heap.ArenaAllocator) catch {
        free_req_arena(slot, gpa);
        finish(slot);
        return;
    };
    arena.* = std.heap.ArenaAllocator.init(response_store.wiping(gpa)); // a body may hold secrets
    const a = arena.allocator();
    slot.result = http.run(slot.sys, slot.built, slot.opts, &slot.cancel, cookies.jar(), a) catch |err| blk: {
        // The host of the URL as written: the built one has its variables filled in, and a
        // key in its path or query, or a host a variable holds, must not reach a log.
        const host = log_host(slot.hist_url());
        std.log.err("send: {s} failed: {s}", .{ host, @errorName(err) });
        break :blk error_record(a, err, slot.built.url);
    };
    if (slot.result) |rec| {
        if (rec.status_code == 0) watch_extract.no_response(&slot.watch_job);
        if (rec.status_code != 0) watch_extract.run(&slot.watch_job, gpa, rec.body_text);
    }
    slot.arena = arena;
    free_req_arena(slot, gpa); // request bytes are on the wire; the request arena is done
    finish(slot);
}

// If a client certificate is configured for the request's host, read + parse it into `a` (the
// request arena, which stays alive across the handshake) and return the auth handle. Best-effort:
// any failure (no match, unreadable file, bad key) sends without a client cert.
fn resolve_client_auth(app: *App, a: std.mem.Allocator, url: []const u8) ?conn.ClientAuth {
    const tgt = http.parse_target(url, a) catch return null;
    if (!tgt.secure) return null;
    const entries = client_certs_store.load(app.sys, a);
    const e = client_certs_store.match(entries, tgt.host) orelse return null;
    const cert_pem = std.Io.Dir.cwd().readFileAlloc(app.sys.io, e.cert_path, a, .limited(1 << 20)) catch {
        app.toast("Client cert: couldn't read the certificate file", .destructive);
        return null;
    };
    const key_pem = std.Io.Dir.cwd().readFileAlloc(app.sys.io, e.key_path, a, .limited(1 << 20)) catch {
        app.toast("Client cert: couldn't read the key file", .destructive);
        return null;
    };
    const id = a.create(client_cert.Identity) catch return null;
    id.* = client_cert.parse(a, cert_pem, key_pem) catch {
        app.toast("Client cert: couldn't parse the certificate or key", .destructive);
        return null;
    };
    return id.client_auth();
}

fn free_req_arena(slot: *SendSlot, gpa: std.mem.Allocator) void {
    if (slot.req_arena) |rq| {
        rq.deinit();
        gpa.destroy(rq);
        slot.req_arena = null;
    }
}

fn toast_redirect_stop(app: *App, to: []const u8, allowed: []const u8) void {
    std.debug.assert(to.len > 0 or allowed.len > 0);
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Redirect to {s} stopped: it would resend a file you only allowed for {s}.", .{
        file_gate.display_host(to),
        file_gate.display_host(allowed),
    }) catch "Redirect stopped: it would resend a file to another host.";
    app.toast(msg, .destructive);
}

// A network/parse failure becomes a status-0 ResponseRecord; the response panel keys off status 0
// to show a dedicated error surface (the reason + the URL) instead of dropping it into the body.
fn error_record(a: std.mem.Allocator, err: anyerror, url: []const u8) ?*model.ResponseRecord {
    const rec = a.create(model.ResponseRecord) catch return null;
    rec.* = .{
        .status_code = 0,
        .status_text = std.fmt.allocPrint(a, "Request failed: {s}", .{@errorName(err)}) catch "Request failed",
        .duration_ms = 0,
        .size_bytes = 0,
        .body_text = std.fmt.allocPrint(a, "{s}\nURL: {s}", .{ @errorName(err), url }) catch @errorName(err),
    };
    return rec;
}

// A confirmed variant pick fires the send it gated. App.tick calls this after the tabs
// resolve for the frame: start reads the active tab, and the slice from the frame before
// lives in an arena that frame has already let go.
pub fn land_picked(app: *App) void {
    if (!app.variant_picker.fire) return;
    app.variant_picker.fire = false;
    start(app);
}

fn record_history(app: *App, s: *SendSlot, status: u16, ms: u32, tests: []const model.ResponseRecord.TestResult) void {
    std.debug.assert(s.rid().len > 0);
    var fails: usize = 0;
    for (tests) |c| fails += @intFromBool(!c.passed and !c.skipped);
    std.debug.assert(fails <= tests.len);
    const checks_failed: u16 = @intCast(@min(fails, std.math.maxInt(u16)));
    const wsid = app.workspace_id();
    const url = s.hist_url();
    app.history.record(wsid, s.hist_method, url, s.rid(), status, ms, s.sent_at, checks_failed);
    history_store.save(app.sys, &app.history);
}

// Top-of-frame: land finished sends onto their owning tab's response state.
pub fn poll(app: *App) void {
    sse.reap(); // free any SSE streams whose worker has exited (retired on close / re-send)
    for (&slots) |*s| {
        if (s.phase.load(.acquire) != @backingInt(Phase.done)) continue;
        if (s.redirect_stop.host_len > 0) {
            toast_redirect_stop(app, s.redirect_stop.host(), s.redirect_stop.allowed());
            s.redirect_stop = .{};
        }
        if (s.cancel.canceled()) {
            // Canceled: throw away whatever the worker produced and leave the tab's response
            // as it was. The spinner stops; a toast confirms the abort.
            if (s.arena) |ar| {
                ar.deinit();
                app.sys.gpa.destroy(ar);
            }
            // A send the person let go was reported when they canceled it.
            if (!s.let_go) app.toast("Request canceled", .default);
        } else if (s.result) |rec| {
            // History takes the network time alone, before the scripts below add theirs.
            const net_ms = rec.duration_ms;
            const status = rec.status_code; // read now: a closed tab's arena is freed below
            var landed = false; // on a tab: rec (and its tests) outlive this frame
            // Sent from another workspace: its scripts must not set variables in this one, where a
            // draft moved here or a request with the same id would take the answer.
            const here = std.mem.eql(u8, s.ws(), app.workspace_id());
            if (if (here) find_tab(app, s.rid()) else null) |ot| {
                landed = true;
                ot.free_response(app.sys.gpa); // drop the previous run
                ot.response = rec;
                rec.sent_at = s.sent_at;
                ot.response_arena = s.arena;
                app.response_body_type = null; // a fresh body re-auto-detects its format
                if (s.script_arena != null) if (s.arena) |ar| {
                    const a = ar.allocator();
                    const sc = script_ctx(app);
                    // Post-response script (main thread, warm engine); its console/tests merge with
                    // the pre-script's. Both land in the timeline + duration so a slow script shows.
                    const post_t0 = std.Io.Timestamp.now(app.sys.io, .awake).nanoseconds;
                    // gRPC runs On Message (per received message = once for unary) before After Response;
                    // for HTTP s.on_message is blank, so this is a no-op.
                    const om = script_run.run_post_stage(sc, s.on_message, rec, a, "Message");
                    const post = script_run.run_post(sc, s.post, rec, a);
                    rec.timings.post_script_ns = @intCast(std.Io.Timestamp.now(app.sys.io, .awake).nanoseconds - post_t0);
                    rec.timings.pre_script_ns = s.pre_ns;
                    rec.duration_ms += @intCast((s.pre_ns + rec.timings.post_script_ns) / std.time.ns_per_ms);
                    // test()/expect() from both response stages count, beside the assertions.
                    var out = script_run.merge(a, s.pre, script_run.merge(a, om, post));
                    if (s.assertions.len > 0) {
                        const at = assert_eval.eval(a, s.assertions, rec) catch &.{};
                        out = script_run.merge(a, out, .{ .tests = at });
                    }
                    rec.console = out.console;
                    rec.tests = out.tests;
                };
            } else if (s.arena) |ar| {
                ar.deinit(); // the tab was closed mid-send
                app.sys.gpa.destroy(ar);
            }
            // Recorded once the checks have run (they land with the post stage above), so a
            // send whose assertions failed is kept as failed. A tab closed mid-send ran none.
            record_history(app, s, status, net_ms, if (landed) rec.tests else &.{});
            if (landed) kept.landed(app, s.ws(), s.rid(), rec); // with its checks, as the tab shows it
            if (landed) watch.landed(app, s.ws(), s.rid(), &s.watch_job, s.sent_at);
        } else if (s.arena) |ar| {
            ar.deinit();
            app.sys.gpa.destroy(ar);
        }
        free_script_arena(s, app.sys.gpa);
        s.result = null;
        s.arena = null;
        s.watch_job.count = 0; // the next send captures its own
        s.cancel.reset();
        s.one_shot = false;
        s.let_go = false;
        s.phase.store(@backingInt(Phase.idle), .release);
    }
}

fn free_script_arena(slot: *SendSlot, gpa: std.mem.Allocator) void {
    if (slot.script_arena) |sa| {
        sa.deinit();
        gpa.destroy(sa);
        slot.script_arena = null;
    }
    slot.pre = .{};
    slot.pre_ns = 0;
    slot.post = .{}; // points into the arena just freed; a later send must not run it again
    slot.on_message = .{};
    slot.assertions = &.{};
}

// Deep-copy the request's assertion rows into `a` (a slot arena that outlives the send) so poll()
// can evaluate them after the effective request / editor buffers are gone.
fn dupe_asserts(a: std.mem.Allocator, src: []const model.Assert) []const model.Assert {
    const out = a.alloc(model.Assert, src.len) catch return &.{};
    for (src, 0..) |as, i| out[i] = .{
        .id = a.dupe(u8, as.id) catch "",
        .expr = a.dupe(u8, as.expr) catch "",
        .op = a.dupe(u8, as.op) catch "",
        .value = a.dupe(u8, as.value) catch "",
        .enabled = as.enabled,
    };
    return out;
}

fn free_slot() ?*SendSlot {
    for (&slots) |*s| {
        if (s.phase.load(.acquire) == @backingInt(Phase.idle)) return s;
    }
    return null;
}

pub fn active_rid(app: *App) ?[]const u8 {
    if (app.active_tab >= app.open_count) return null;
    const ot = &app.open_tabs[app.active_tab];
    if (ot.kind != .request) return null;
    const rid = ot.request_id();
    return if (rid.len == 0) null else rid;
}

// A message typed into the active tab's live stream (gRPC client or bidi streaming, WebSocket) with
// its `{{var}}`s resolved the way a send resolves them, for the stream to copy into its outbox.
// What a pre-request script set for the send that opened the stream does not reach these.
pub fn push_typed(app: *App, stream: *sse.SseStream, text: []const u8) void {
    if (!app.vars_ok or std.mem.indexOf(u8, text, "{{") == null or app.active_tab >= app.open_count)
        return stream.push_out(text);
    const ot = &app.open_tabs[app.active_tab];
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rid = ot.request_id();
    const place = app.store.place_of(a, rid) catch &.{};
    var pick_buf: [8]VarStore.Pick = undefined;
    const pending = app.variant_picker.pending_count; // a pick waiting for the next send stays
    const prev_picks = app.var_store.picks;
    app.var_store.picks = variant_picker.send_picks(app, rid, place, &pick_buf);
    const map = app.var_store.resolve(a, place) catch VarStore.Map{};
    app.var_store.picks = prev_picks;
    app.variant_picker.pending_count = pending;
    stream.push_out(build.resolve_vars(app.sys, a, text, map) catch text);
}

fn find_tab(app: *App, rid: []const u8) ?*tabs.OpenTab {
    for (app.open_tabs[0..app.open_count]) |*ot| {
        if (ot.kind == .request and std.mem.eql(u8, ot.request_id(), rid)) return ot;
    }
    return null;
}

fn copy(buf: []u8, len: *usize, src: []const u8) void {
    const n = @min(src.len, buf.len);
    @memcpy(buf[0..n], src[0..n]);
    len.* = n;
}

test "send: a failed send logs the host as written, never one a variable fills in" {
    try std.testing.expectEqualStrings("api.example.com", log_host("https://api.example.com/v1?key={{KEY}}"));
    try std.testing.expectEqualStrings("a {{variable}} host", log_host("https://{{BASE_URL}}/posts"));
    try std.testing.expectEqualStrings("(no host)", log_host(""));
}

test "send: freeing a slot's script arena forgets the post script captured in it" {
    const gpa = std.testing.allocator;
    var slot: SendSlot = .{};
    const sa = try gpa.create(std.heap.ArenaAllocator);
    sa.* = std.heap.ArenaAllocator.init(gpa);
    slot.script_arena = sa;
    slot.post = .{ .src = try sa.allocator().dupe(u8, "test('ok', () => {})") };
    slot.pre_ns = 1234;
    free_script_arena(&slot, gpa);
    // A later send with assertions but no script reuses this slot: its post stage must be blank.
    try std.testing.expect(slot.script_arena == null);
    try std.testing.expectEqual(@as(usize, 0), slot.post.src.len);
    try std.testing.expectEqual(@as(u64, 0), slot.pre_ns);
}
