const std = @import("std");
const zigui = @import("zigui");
const App = @import("../app.zig").App;
const Sys = @import("../platform/sys.zig").Sys;
const model = @import("../model/root.zig");
const VarStore = @import("../store/VarStore.zig");
const build = @import("http/builder.zig");
const file_prompt = @import("../modules/request/file_prompt.zig");
const http = @import("http/http.zig");
const conn = @import("http/conn.zig");
const cookies = @import("http/cookies.zig");
const send = @import("send.zig");
const gql_schema = @import("graphql_schema.zig");
const gql_sdl = @import("graphql_sdl.zig");
const alert = @import("../core/widget/alert_dialog.zig");

// Fetch a GraphQL server's schema by POSTing the introspection query on a worker thread, reusing the
// request's own endpoint, auth, headers and {{var}}s so it succeeds wherever a real request does.
// Same mailbox pattern as net/grpc/reflect_job. The parsed schema is a one-entry cache keyed by
// endpoint URL that drives autocomplete and the docs explorer.

// The standard introspection query, deep enough (7 ofType levels) for any real LIST/NON_NULL nesting.
pub const INTROSPECTION_QUERY =
    \\query IntrospectionQuery {
    \\  __schema {
    \\    queryType { name }
    \\    mutationType { name }
    \\    subscriptionType { name }
    \\    types {
    \\      kind name description
    \\      fields(includeDeprecated: true) { name description args { ...InputValue } type { ...TypeRef } isDeprecated deprecationReason }
    \\      inputFields { ...InputValue }
    \\      interfaces { name }
    \\      enumValues(includeDeprecated: true) { name description isDeprecated deprecationReason }
    \\      possibleTypes { name }
    \\    }
    \\  }
    \\}
    \\fragment InputValue on __InputValue { name description type { ...TypeRef } defaultValue }
    \\fragment TypeRef on __Type {
    \\  kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name } } } } } }
    \\}
;

const Phase = enum(u8) { idle, running, done };

const Mailbox = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    sys: Sys = undefined,
    arena: ?*std.heap.ArenaAllocator = null, // owns `built` (main-thread built, worker-read)
    built: build.BuiltRequest = undefined,
    opts: http.Options = .{},
    cancel: conn.Cancel = .{},
    ok: bool = false,
    body: ?[]u8 = null, // gpa-owned response body, parsed by poll()
    endpoint: [1024]u8 = undefined,
    endpoint_len: usize = 0,
    err: [128]u8 = undefined,
    err_len: usize = 0,
    alert_body: [256]u8 = undefined,

    fn endpoint_str(self: *const Mailbox) []const u8 {
        return self.endpoint[0..self.endpoint_len];
    }
};

var mail: Mailbox = .{};

// One-entry parsed-schema cache, keyed by the request's (raw) endpoint URL.
var cache_arena: ?std.heap.ArenaAllocator = null;
var cache_endpoint: [1024]u8 = undefined;
var cache_endpoint_len: usize = 0;
var cache_schema: ?gql_schema.Schema = null;

pub fn busy() bool {
    return mail.phase.load(.acquire) == @backingInt(Phase.running);
}

// Running, or finished and not yet landed: the frames that must keep coming, since a loop
// that idles without input (Android, macOS) would otherwise never run poll().
pub fn pending() bool {
    const p = mail.phase.load(.acquire);
    std.debug.assert(p <= @backingInt(Phase.done));
    std.debug.assert(@backingInt(Phase.idle) == 0);
    return p != @backingInt(Phase.idle);
}

// The cached schema for the active request's endpoint, or null when none has been fetched for it.
pub fn load_schema(app: *App) ?gql_schema.Schema {
    const ep = app.editors.url.slice();
    if (cache_schema != null and cache_endpoint_len == ep.len and
        std.mem.eql(u8, cache_endpoint[0..cache_endpoint_len], ep)) return cache_schema;
    return null;
}

// Kick off introspection for the active GraphQL request (main thread: build the wire request with the
// endpoint's auth/headers/vars, then spawn the worker).
pub fn start(app: *App) void {
    if (mail.phase.load(.acquire) != @backingInt(Phase.idle)) return;
    const rid = send.active_rid(app) orelse return;
    if (app.active_tab >= app.tabs.len) return;
    const tab = app.tabs[app.active_tab];
    if (tab.kind != .request) return;
    const base = tab.request orelse return;
    const url_raw = app.editors.url.slice();
    if (std.mem.trim(u8, url_raw, " \t\r\n").len == 0) {
        app.toast("Set a GraphQL endpoint URL first.", .destructive);
        return;
    }
    if (url_raw.len > mail.endpoint.len) return;

    // Effective request with the introspection query swapped in for the user's query.
    var eff = app.editors.apply_to(base);
    eff.auth = app.store.auth_for(rid, eff.auth);
    eff.graphql.query = INTROSPECTION_QUERY;
    eff.graphql.operation_name = "IntrospectionQuery";
    eff.graphql.variables = "";

    const gpa = app.sys.gpa;
    const rq = gpa.create(std.heap.ArenaAllocator) catch return;
    rq.* = std.heap.ArenaAllocator.init(gpa);
    const ra = rq.allocator();
    const place = app.store.place_of(ra, rid) catch &.{};
    const map = if (app.vars_ok) app.var_store.resolve(ra, place) catch VarStore.Map{} else VarStore.Map{};
    const built = build.build(app.sys, ra, eff, map, file_prompt.gate(app)) catch {
        rq.deinit();
        gpa.destroy(rq);
        app.toast("Couldn't build the introspection request.", .destructive);
        return;
    };

    @memcpy(mail.endpoint[0..url_raw.len], url_raw);
    mail.endpoint_len = url_raw.len;
    mail.sys = app.sys;
    mail.arena = rq;
    mail.built = built;
    mail.opts = .{
        .follow_redirects = app.settings.follow_redirects,
        .max_redirects = app.settings.max_redirects,
        .timeout_ms = app.settings.request_timeout_ms,
        .verify_tls = app.settings.ssl_verify,
    };
    mail.cancel.reset();
    mail.ok = false;
    mail.body = null;
    mail.err_len = 0;
    cookies.jar().enabled = app.settings.send_cookies;
    mail.phase.store(@backingInt(Phase.running), .release);
    const t = std.Thread.spawn(.{}, worker, .{&mail}) catch {
        worker(&mail); // no thread available: run inline (briefly blocks the frame)
        return;
    };
    t.detach();
}

fn worker(m: *Mailbox) void {
    var arena = std.heap.ArenaAllocator.init(m.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (http.run(m.sys, m.built, m.opts, &m.cancel, cookies.jar(), a)) |rec| {
        // Copy the body out of the worker arena (freed on return) so poll() can parse it.
        if (m.sys.gpa.dupe(u8, rec.body_text)) |b| {
            m.body = b;
            m.ok = true;
        } else |_| set_err(m, "OutOfMemory");
    } else |e| set_err(m, @errorName(e));
    m.phase.store(@backingInt(Phase.done), .release);
    zigui.background.nudge(); // poll() lands it on a frame; a hidden window draws none unasked
}

fn set_err(m: *Mailbox, name: []const u8) void {
    m.ok = false;
    const n = @min(name.len, m.err.len);
    @memcpy(m.err[0..n], name[0..n]);
    m.err_len = n;
}

// Top-of-frame: land a finished introspection exactly once. Parses the response into the schema cache
// (main thread), or shows an alert on failure.
pub fn poll(app: *App) void {
    if (mail.phase.load(.acquire) != @backingInt(Phase.done)) return;
    defer {
        if (mail.body) |b| app.sys.gpa.free(b);
        mail.body = null;
        if (mail.arena) |rq| {
            rq.deinit();
            app.sys.gpa.destroy(rq);
            mail.arena = null;
        }
        mail.phase.store(@backingInt(Phase.idle), .release);
    }
    if (mail.ok) {
        if (parse_into_cache(app, mail.endpoint_str(), mail.body orelse "")) |n_types| {
            var buf: [64]u8 = undefined;
            app.toast(std.fmt.bufPrint(&buf, "Schema loaded: {d} types", .{n_types}) catch "Schema loaded", .success);
        } else {
            alert.show(app, "Introspection failed", "The endpoint answered but didn't return a GraphQL schema. It may have introspection disabled.", "Use \"Load schema file\" in the Docs tab to point at a local SDL or introspection JSON instead.");
        }
    } else {
        const reason = mail.err[0..mail.err_len];
        const hint = std.fmt.bufPrint(&mail.alert_body, "Details: {s}", .{reason}) catch "";
        alert.show(app, "Introspection failed", "Couldn't reach the GraphQL endpoint to fetch its schema. Check the URL, and that any required auth is set.", hint);
    }
}

// Populate the schema cache for `endpoint` from a local file's bytes (SDL or introspection JSON). The
// fallback for endpoints that have introspection disabled. Returns the type count; errors (and leaves
// the cache cleared) when the file is neither valid SDL nor an introspection result.
pub fn adopt_source(app: *App, endpoint: []const u8, bytes: []const u8) !usize {
    if (endpoint.len > cache_endpoint.len) return error.EndpointTooLong;
    if (cache_arena) |*ar| ar.deinit();
    cache_arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    const a = cache_arena.?.allocator();
    // The parsed schema slices into its source, so the source must outlive it in the cache arena.
    const src = a.dupe(u8, bytes) catch {
        clear_cache();
        return error.OutOfMemory;
    };
    const sch = gql_sdl.parse_schema_source(a, src) catch |e| {
        clear_cache();
        return e;
    };
    cache_schema = sch;
    @memcpy(cache_endpoint[0..endpoint.len], endpoint);
    cache_endpoint_len = endpoint.len;
    return sch.types.len;
}

fn clear_cache() void {
    if (cache_arena) |*ar| ar.deinit();
    cache_arena = null;
    cache_schema = null;
    cache_endpoint_len = 0;
}

// Parse the introspection response into the module-static cache, keyed by endpoint. Returns the type
// count on success, null when the body has no schema.
fn parse_into_cache(app: *App, endpoint: []const u8, body: []const u8) ?usize {
    if (cache_arena) |*ar| ar.deinit();
    cache_arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    const a = cache_arena.?.allocator();
    const sch = gql_schema.parse_introspection(a, body) catch {
        clear_cache();
        return null;
    };
    cache_schema = sch;
    @memcpy(cache_endpoint[0..endpoint.len], endpoint);
    cache_endpoint_len = endpoint.len;
    return sch.types.len;
}
