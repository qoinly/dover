const std = @import("std");
const model = @import("../../../model/root.zig");
const crypt = @import("../../../store/crypt.zig");

// The Dover-native export bundle: a single JSON file that captures a whole workspace or one
// collection subtree losslessly. Explicit emit, like store/codec.zig, so reading this file
// is reading the format. Import gives everything fresh ids, so a
// bundle never collides with the target workspace; the `ref`s are the source's ids,
// only there so the bundle's variables find the collections and folders they belong to.
//
// Variables travel as names and structure (environments, scopes, variants) with every
// value empty, and sensitive example response headers are blanked. With a passphrase the
// values and those headers ride along in `sealed`: one passphrase box (crypt.zig, the same
// Argon2id + XChaCha20-Poly1305 as a .dvex), the rest of the file staying readable.
//
// Schema (v1; older bundles without refs, variables or sealed still import):
//   { "dover": 1, "kind": "workspace", "name": ..., "collections": [ <collection> ],
//     "variables": <variables>, "sealed": <base64>? }
//   { "dover": 1, "kind": "collection", "collection": <collection>, "variables": ...,
//     "sealed": ... }
// where <collection>/<folder> = { ref, name, folders: [...], requests: [...] } and
// <request> = { name, protocol, method, url, grpc, graphql, params, path_variables,
// headers, body, auth, script, assert, examples } (each optional block omitted when
// empty/default). Every model field but the ids is written; the round-trip test in this
// file fails when a new field is added to the model without being carried here.

const Stringify = std.json.Stringify;
const Err = Stringify.Error || std.mem.Allocator.Error; // explicit: breaks the emit_folder/emit_children recursion

pub const VERSION = 1;

pub const notice = "Variable values aren't exported. Tick 'Include variable values' to add them, " ++
    "protected by a passphrase. Credentials typed into requests, folders and collections (auth, credential headers, a " ++
    "GraphQL connection payload) are also left out, as are sensitive headers in example " ++
    "responses; {{variable}} references stay.";

// The workspace's variables, as the variable store holds them; the bundle takes the rows
// whose scope it carries.
pub const Vars = struct {
    environments: []const model.Environment = &.{},
    variables: []const model.Variable = &.{},
    variants: []const model.Variant = &.{},
};

pub const Options = struct {
    vars: Vars = .{},
    // Include the variable values and the withheld example headers, sealed with this.
    seal: ?Seal = null,
};

pub const Seal = struct { io: std.Io, passphrase: []const u8 };

pub fn workspace_bundle(a: std.mem.Allocator, ws: *const model.Workspace, opts: Options) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var w: Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    var e = new_emit(&w, a, opts);
    try w.beginObject();
    try header(&w, "workspace");
    try w.objectField("name");
    try w.write(ws.name);
    try w.objectField("collections");
    try w.beginArray();
    for (ws.collections) |col| {
        try e.scopes.put(a, col.id, {});
        try collect_scopes(&e, col.folders);
        try emit_collection(&e, col.id, col.name, col.auth, col.folders, col.requests);
    }
    try w.endArray();
    try emit_vars_and_seal(&e, opts);
    try w.endObject();
    return aw.toOwnedSlice();
}

pub fn collection_bundle(a: std.mem.Allocator, col: *const model.Collection, opts: Options) ![]u8 {
    return subtree_bundle(a, col.id, col.name, col.auth, col.folders, col.requests, opts);
}

// A collection bundle for any named subtree (a collection, or a folder exported as a
// collection: `root_ref` is its id). Emits { dover, kind:"collection", collection, ... }.
// `root_auth` is what the subtree's inheriting requests send, so a folder keeps its parent's.
pub fn subtree_bundle(a: std.mem.Allocator, root_ref: []const u8, name: []const u8, root_auth: model.Auth, folders: []const model.Folder, requests: []const model.Request, opts: Options) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var w: Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    var e = new_emit(&w, a, opts);
    try e.scopes.put(a, root_ref, {});
    try collect_scopes(&e, folders);
    try w.beginObject();
    try header(&w, "collection");
    try w.objectField("collection");
    try emit_collection(&e, root_ref, name, root_auth, folders, requests);
    try emit_vars_and_seal(&e, opts);
    try w.endObject();
    return aw.toOwnedSlice();
}

const Emit = struct {
    w: *Stringify,
    a: std.mem.Allocator,
    sealing: bool,
    // The collection and folder ids the bundle carries: the variable scopes it takes.
    scopes: std.StringHashMapUnmanaged(void) = .empty,
    // Literal credentials held back from the plain file, in the order they were met.
    withheld: std.ArrayList([]const u8) = .empty,
};

fn new_emit(w: *Stringify, a: std.mem.Allocator, opts: Options) Emit {
    return .{ .w = w, .a = a, .sealing = opts.seal != null };
}

fn collect_scopes(e: *Emit, folders: []const model.Folder) !void {
    for (folders) |f| {
        try e.scopes.put(e.a, f.id, {});
        try collect_scopes(e, f.folders);
    }
}

fn header(w: *Stringify, kind: []const u8) !void {
    try w.objectField("dover");
    try w.write(@as(u32, VERSION));
    try w.objectField("kind");
    try w.write(kind);
}

fn emit_collection(e: *Emit, ref: []const u8, name: []const u8, auth: model.Auth, folders: []const model.Folder, requests: []const model.Request) Err!void {
    const w = e.w;
    try w.beginObject();
    try opt(w, "ref", ref);
    try w.objectField("name");
    try w.write(name);
    try emit_auth(e, auth, .inherit);
    try emit_children(e, folders, requests);
    try w.endObject();
}

fn emit_children(e: *Emit, folders: []const model.Folder, requests: []const model.Request) Err!void {
    const w = e.w;
    if (folders.len > 0) {
        try w.objectField("folders");
        try w.beginArray();
        for (folders) |f| try emit_collection(e, f.id, f.name, f.auth, f.folders, f.requests);
        try w.endArray();
    }
    if (requests.len > 0) {
        try w.objectField("requests");
        try w.beginArray();
        for (requests) |r| try emit_request(e, r);
        try w.endArray();
    }
}

// A header, parameter or form field whose name says it carries a credential: a literal
// value under it is blanked in the plain file. The name is read as words (split at - _ . and
// camelCase, trailing digits dropped), so api_key, x-api-key, apiKey2 and clientSecret count
// while keyword, keys, monkey, passport and tokenizer do not.
pub fn credential_name(name: []const u8) bool {
    const whole = [_][]const u8{ "set-cookie", "proxy-authorization" };
    for (whole) |x| if (std.ascii.eqlIgnoreCase(name, x)) return true;
    const words = [_][]const u8{
        "key",        "apikey",      "token",  "secret",        "password", "passwd",  "pwd",
        "signature",  "sig",         "auth",   "authorization", "cookie",   "session", "sessionid",
        "credential", "credentials", "bearer", "jwt",           "pass",     "pw",
    };
    var start: usize = 0;
    var i: usize = 0;
    while (i <= name.len) : (i += 1) {
        if (i < name.len and !word_break(name, i)) continue;
        const word = std.mem.trimEnd(u8, name[start..i], "0123456789"); // key2 reads as key
        for (words) |x| if (std.ascii.eqlIgnoreCase(word, x)) return true;
        start = if (i < name.len and is_separator(name[i])) i + 1 else i;
    }
    return false;
}

fn is_separator(c: u8) bool {
    return c == '-' or c == '_' or c == '.' or c == ' ';
}

// Whether a new word starts at `i`: a separator, a lower-to-upper step (apiKey), or the last
// capital of a run before a lowercase letter (APIKey).
fn word_break(name: []const u8, i: usize) bool {
    if (is_separator(name[i])) return true;
    if (i == 0 or !std.ascii.isUpper(name[i])) return false;
    const prev = name[i - 1];
    if (std.ascii.isLower(prev) or std.ascii.isDigit(prev)) return true;
    return std.ascii.isUpper(prev) and i + 1 < name.len and std.ascii.isLower(name[i + 1]);
}

fn emit_example_headers(e: *Emit, headers: []const model.ResponseRecord.Header) !void {
    const w = e.w;
    if (headers.len == 0) return;
    try w.objectField("headers");
    try w.beginArray();
    for (headers) |h| {
        try w.beginObject();
        try w.objectField("key");
        try w.write(h.key);
        try emit_secret(e, "value", h.value, credential_name(h.key));
        try w.endObject();
    }
    try w.endArray();
}

// Whether `value` holds nothing but {{var}} references (with at most an auth scheme word
// before them, as in "Bearer {{token}}"): it names a secret without carrying one.
pub fn reference_only(value: []const u8) bool {
    var rest: [16]u8 = undefined; // what is left once the references are out: a scheme at most
    var n: usize = 0;
    var refs: usize = 0;
    var i: usize = 0;
    while (i < value.len) {
        if (std.mem.startsWith(u8, value[i..], "{{")) {
            const end = std.mem.indexOfPos(u8, value, i + 2, "}}") orelse return false;
            refs += 1;
            i = end + 2;
            continue;
        }
        if (n == rest.len) return false; // too long to be a scheme word: a literal
        rest[n] = value[i];
        n += 1;
        i += 1;
    }
    if (refs == 0) return false;
    const left = std.mem.trim(u8, rest[0..n], " \t");
    const schemes = [_][]const u8{ "", "Bearer", "Basic", "Token", "Digest" };
    for (schemes) |sc| if (std.ascii.eqlIgnoreCase(left, sc)) return true;
    return false;
}

// A GraphQL connection payload (JSON) is safe when every string value in it is a reference.
fn payload_reference_only(a: std.mem.Allocator, payload: []const u8) bool {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, payload, .{}) catch return reference_only(payload);
    return json_refs_only(v);
}

fn json_refs_only(v: std.json.Value) bool {
    return switch (v) {
        .string => |str| reference_only(str),
        .object => |o| blk: {
            var it = o.iterator();
            while (it.next()) |kv| if (!json_refs_only(kv.value_ptr.*)) break :blk false;
            break :blk true;
        },
        .array => |arr| blk: {
            for (arr.items) |x| if (!json_refs_only(x)) break :blk false;
            break :blk true;
        },
        else => true,
    };
}

// `field` holding a credential: a literal value is blanked, its place marked `<field>_sealed`
// (an index into the sealed box) when values are included and `<field>_withheld` otherwise.
// For an example header or a request header the marks are `sealed` / `withheld`.
fn emit_secret(e: *Emit, field: []const u8, value: []const u8, credential: bool) !void {
    const w = e.w;
    const literal = credential and value.len > 0 and !reference_only(value);
    if (!literal) {
        if (std.mem.eql(u8, field, "value")) {
            try w.objectField(field);
            try w.write(value);
        } else try opt(w, field, value);
        return;
    }
    try w.objectField(field);
    try w.write("");
    try mark_withheld(e, field, value);
}

fn mark_withheld(e: *Emit, field: []const u8, value: []const u8) !void {
    const w = e.w;
    const prefix = if (std.mem.eql(u8, field, "value")) "" else try std.fmt.allocPrint(e.a, "{s}_", .{field});
    if (e.sealing) {
        try w.objectField(try std.fmt.allocPrint(e.a, "{s}sealed", .{prefix}));
        try w.write(e.withheld.items.len);
        try e.withheld.append(e.a, value);
    } else {
        try w.objectField(try std.fmt.allocPrint(e.a, "{s}withheld", .{prefix}));
        try w.write(true);
    }
}

// A key/value list (headers, params, path variables, form fields): an entry named like a
// credential with a literal value is withheld. A file part's value is a path, never withheld.
fn emit_kv_list(e: *Emit, field: []const u8, kvs: []const model.KeyValueEntry) !void {
    const w = e.w;
    if (kvs.len == 0) return;
    try w.objectField(field);
    try w.beginArray();
    for (kvs) |kv| {
        try w.beginObject();
        try w.objectField("key");
        try w.write(kv.key);
        try emit_secret(e, "value", kv.value, !kv.file and credential_name(kv.key));
        if (!kv.enabled) {
            try w.objectField("enabled");
            try w.write(false);
        }
        try flag(w, "file", kv.file);
        try w.endObject();
    }
    try w.endArray();
}

// The URL, with the literal value of each credential-named query pair blanked in place. Which
// pairs were blanked is noted by their position in the query, sealed or withheld as elsewhere.
// Where a URL's userinfo password sits (https://user:PASS@host), if it has one.
pub fn url_password(url: []const u8) ?struct { start: usize, end: usize } {
    const scheme = std.mem.indexOf(u8, url, "://") orelse return null;
    const from = scheme + 3;
    var auth_end = url.len;
    for (url[from..], from..) |c, k| if (c == '/' or c == '?' or c == '#') {
        auth_end = k;
        break;
    };
    const at = std.mem.lastIndexOfScalar(u8, url[from..auth_end], '@') orelse return null;
    const colon = std.mem.indexOfScalar(u8, url[from .. from + at], ':') orelse return null;
    return .{ .start = from + colon + 1, .end = from + at };
}

// A URL with its literal credentials taken out: the userinfo password and the value of each
// credential-named query pair, each replaced by `fill` ("" for the export's plain file, a
// placeholder for showing it). A {{var}} reference is no credential and stays. What was taken
// is handed back, the query pairs by their position, for the export to seal or note.
pub const HeldPair = struct { pair: usize, value: []const u8 };
pub const Blanked = struct { url: []const u8, password: []const u8 = "", held: []const HeldPair = &.{} };

pub fn blank_url(a: std.mem.Allocator, url_in: []const u8, fill: []const u8) !Blanked {
    var url = url_in;
    var password: []const u8 = "";
    if (url_password(url_in)) |pw| {
        const value = url_in[pw.start..pw.end];
        if (value.len > 0 and !reference_only(value)) {
            url = try std.mem.concat(a, u8, &.{ url_in[0..pw.start], fill, url_in[pw.end..] });
            password = value;
        }
    }
    const q = std.mem.indexOfScalar(u8, url, '?') orelse return .{ .url = url, .password = password };
    const end = std.mem.indexOfScalarPos(u8, url, q, '#') orelse url.len;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, url[0 .. q + 1]);
    var held: std.ArrayList(HeldPair) = .empty;
    var it = std.mem.splitScalar(u8, url[q + 1 .. end], '&');
    var i: usize = 0;
    while (it.next()) |pair| : (i += 1) {
        if (i > 0) try out.append(a, '&');
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        if (eq) |at| {
            const value = pair[at + 1 ..];
            if (credential_name(pair[0..at]) and value.len > 0 and !reference_only(value)) {
                try out.appendSlice(a, pair[0 .. at + 1]);
                try out.appendSlice(a, fill);
                try held.append(a, .{ .pair = i, .value = value });
                continue;
            }
        }
        try out.appendSlice(a, pair);
    }
    try out.appendSlice(a, url[end..]);
    return .{ .url = out.items, .password = password, .held = held.items };
}

// A URL as it may be shown: its literal credentials read "(hidden)".
pub fn shown_url(a: std.mem.Allocator, url: []const u8) []const u8 {
    const b = blank_url(a, url, "(hidden)") catch return url;
    return b.url;
}

fn emit_url(e: *Emit, url_in: []const u8) !void {
    const w = e.w;
    const b = try blank_url(e.a, url_in, "");
    if (b.password.len > 0) try mark_withheld(e, "url_password", b.password);
    try w.objectField("url");
    try w.write(b.url);
    if (b.held.len == 0) return;
    try w.objectField(if (e.sealing) "url_sealed" else "url_withheld");
    try w.beginArray();
    for (b.held) |h| {
        if (e.sealing) {
            try w.write(.{ h.pair, e.withheld.items.len });
            try e.withheld.append(e.a, h.value);
        } else try w.write(h.pair);
    }
    try w.endArray();
}

// The sealed box's plaintext: each carried variable's value by its ref, then the withheld
// credentials by index.
fn write_values(e: *const Emit, out: *std.Io.Writer, v: Vars) !void {
    var pw: Stringify = .{ .writer = out };
    try pw.beginObject();
    try pw.objectField("variables");
    try pw.beginObject();
    for (v.variables) |row| {
        if (!in_bundle(e, row.scope_type, row.scope_id)) continue;
        try pw.objectField(row.id);
        try pw.write(row.value);
    }
    try pw.endObject();
    try pw.objectField("withheld");
    try pw.write(e.withheld.items);
    try pw.endObject();
}

fn in_bundle(e: *const Emit, scope_type: model.Scope, scope_id: []const u8) bool {
    return switch (scope_type) {
        .workspace, .environment => true,
        .collection, .folder => e.scopes.contains(scope_id),
    };
}

// The variables block (names and structure, values empty) and, when sealing, the sealed
// values with the withheld headers.
fn emit_vars_and_seal(e: *Emit, opts: Options) !void {
    const w = e.w;
    const v = opts.vars;
    try w.objectField("variables");
    try w.beginObject();
    try w.objectField("values");
    try w.write(if (opts.seal != null) "sealed" else "omitted");
    if (opts.seal == null) {
        try w.objectField("notice");
        try w.write(notice);
    }
    try w.objectField("environments");
    try w.beginArray();
    for (v.environments) |env| {
        try w.beginObject();
        try w.objectField("ref");
        try w.write(env.id);
        try w.objectField("name");
        try w.write(env.name);
        try opt(w, "color", env.color);
        try w.endObject();
    }
    try w.endArray();
    try w.objectField("variants");
    try w.beginArray();
    for (v.variants) |vt| {
        if (!in_bundle(e, vt.scope_type, vt.scope_id)) continue;
        try w.beginObject();
        try w.objectField("ref");
        try w.write(vt.id);
        try w.objectField("scope");
        try w.write(@tagName(vt.scope_type));
        try w.objectField("scope_ref");
        try w.write(vt.scope_id);
        try w.objectField("name");
        try w.write(vt.name);
        if (vt.sort_order != 0) {
            try w.objectField("sort_order");
            try w.write(vt.sort_order);
        }
        try w.objectField("environments");
        try w.write(vt.environment_ids);
        try w.endObject();
    }
    try w.endArray();
    try w.objectField("rows");
    try w.beginArray();
    for (v.variables) |row| {
        if (!in_bundle(e, row.scope_type, row.scope_id)) continue;
        try w.beginObject();
        try w.objectField("ref");
        try w.write(row.id);
        try w.objectField("scope");
        try w.write(@tagName(row.scope_type));
        try opt(w, "scope_ref", row.scope_id);
        try opt(w, "variant_ref", row.variant_id);
        try w.objectField("key");
        try w.write(row.key);
        try w.objectField("value");
        try w.write("");
        if (!row.enabled) {
            try w.objectField("enabled");
            try w.write(false);
        }
        try flag(w, "secret", row.secret);
        if (row.sort_order != 0) {
            try w.objectField("sort_order");
            try w.write(row.sort_order);
        }
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();

    const seal = opts.seal orelse return;
    var pk = try crypt.PassKey.fresh(e.a, seal.io, seal.passphrase);
    defer pk.wipe();
    try w.objectField("check");
    try w.write(&std.fmt.bytesToHex(pk.check(), .lower));
    // The box is bound to every byte written so far: the whole file but the "sealed" field,
    // which comes last. A changed request (a URL pointed elsewhere) then won't open it.
    const bound = content_hash(w.writer.buffered());
    // The plaintext is written twice: once to size it, then into one buffer that is wiped
    // after sealing, so no copy of the values outlives this call in `a`.
    var count = std.Io.Writer.Discarding.init(&.{});
    try write_values(e, &count.writer, v);
    const plain = try e.a.alloc(u8, @intCast(count.fullCount()));
    defer std.crypto.secureZero(u8, plain);
    var fixed = std.Io.Writer.fixed(plain);
    try write_values(e, &fixed, v);
    std.debug.assert(fixed.end == plain.len);
    const box = try pk.seal(e.a, seal.io, plain, &bound);
    const enc = std.base64.standard.Encoder;
    const b64 = try e.a.alloc(u8, enc.calcSize(box.len));
    try w.objectField("sealed");
    try w.write(enc.encode(b64, box));
}

// What the sealed box is bound to: a SHA-256 of the file's bytes up to the "sealed" field.
pub fn content_hash(public: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(public, &out, .{});
    return out;
}

// The bytes a sealed bundle's box is bound to: everything before its closing "sealed" field,
// exactly as this exporter writes it. Null when the file is not laid out that way (edited
// by hand or reformatted), which the importer treats as a changed file.
pub fn sealed_public_part(bytes: []const u8) ?[]const u8 {
    const marker = ",\n  \"sealed\": \"";
    const at = std.mem.lastIndexOf(u8, bytes, marker) orelse return null;
    const rest = bytes[at + marker.len ..];
    const close = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    if (!std.mem.eql(u8, rest[close..], "\"\n}")) return null;
    return bytes[0..at];
}

fn emit_request(e: *Emit, r: model.Request) !void {
    const w = e.w;
    try w.beginObject();
    try w.objectField("name");
    try w.write(r.name);
    if (r.protocol != .http) {
        try w.objectField("protocol");
        try w.write(@tagName(r.protocol));
    }
    try w.objectField("method");
    try w.write(@tagName(r.method));
    try emit_url(e, r.url);
    if (!grpc_is_default(r.grpc)) {
        try w.objectField("grpc");
        try w.beginObject();
        try opt(w, "proto_path", r.grpc.proto_path);
        try opt(w, "service", r.grpc.service);
        try opt(w, "method", r.grpc.method);
        try opt(w, "message", r.grpc.message);
        try flag(w, "client_streaming", r.grpc.client_streaming);
        try flag(w, "server_streaming", r.grpc.server_streaming);
        try w.endObject();
    }
    if (!graphql_is_default(r.graphql)) {
        try w.objectField("graphql");
        try w.beginObject();
        try opt(w, "query", r.graphql.query);
        try opt(w, "variables", r.graphql.variables);
        try opt(w, "operation_name", r.graphql.operation_name);
        if (r.graphql.sub_transport != (model.GraphQL{}).sub_transport) {
            try w.objectField("sub_transport");
            try w.write(@tagName(r.graphql.sub_transport));
        }
        const init = r.graphql.connection_init;
        try emit_secret(e, "connection_init", init, init.len > 0 and !payload_reference_only(e.a, init));
        try emit_kvs(w, "uploads", r.graphql.uploads);
        try w.endObject();
    }
    try emit_kv_list(e, "params", r.params);
    try emit_kv_list(e, "path_variables", r.path_variables);
    try emit_kv_list(e, "headers", r.headers);
    if (!body_is_default(r.body)) {
        try w.objectField("body");
        try w.beginObject();
        try w.objectField("kind");
        try w.write(@tagName(r.body.kind));
        if (r.body.raw_text.len > 0) {
            try w.objectField("raw_text");
            try w.write(r.body.raw_text);
        }
        try emit_kv_list(e, "form_entries", r.body.form_entries);
        try w.endObject();
    }
    try emit_auth(e, r.auth, .none);
    if (!script_is_default(r.script)) {
        try w.objectField("script");
        try w.beginObject();
        try opt(w, "pre_request", r.script.pre_request);
        try opt(w, "post_response", r.script.post_response);
        try opt(w, "on_message", r.script.on_message);
        try w.endObject();
    }
    if (r.assertions.len > 0) {
        try w.objectField("assert");
        try w.beginArray();
        for (r.assertions) |as| {
            try w.beginObject();
            try w.objectField("expr");
            try w.write(as.expr);
            try w.objectField("op");
            try w.write(as.op);
            try opt(w, "value", as.value);
            if (!as.enabled) {
                try w.objectField("enabled");
                try w.write(false);
            }
            try w.endObject();
        }
        try w.endArray();
    }
    if (r.examples.len > 0) {
        try w.objectField("examples");
        try w.beginArray();
        for (r.examples) |ex| {
            try w.beginObject();
            try w.objectField("name");
            try w.write(ex.name);
            try w.objectField("status");
            try w.write(ex.status);
            try opt(w, "status_text", ex.status_text);
            try flag(w, "is_default", ex.is_default);
            try emit_example_headers(e, ex.headers);
            try opt(w, "body", ex.body);
            try opt(w, "content_type", ex.content_type);
            if (ex.duration_ms != 0) {
                try w.objectField("duration_ms");
                try w.write(ex.duration_ms);
            }
            if (ex.captured_at != 0) {
                try w.objectField("captured_at");
                try w.write(ex.captured_at);
            }
            try w.endObject();
        }
        try w.endArray();
    }
    try w.endObject();
}

fn emit_kvs(w: *Stringify, field: []const u8, kvs: []const model.KeyValueEntry) !void {
    if (kvs.len == 0) return;
    try w.objectField(field);
    try w.beginArray();
    for (kvs) |kv| {
        try w.beginObject();
        try w.objectField("key");
        try w.write(kv.key);
        try w.objectField("value");
        try w.write(kv.value);
        if (!kv.enabled) {
            try w.objectField("enabled");
            try w.write(false);
        }
        if (kv.file) {
            try w.objectField("file");
            try w.write(true);
        }
        try w.endObject();
    }
    try w.endArray();
}

fn opt(w: *Stringify, field: []const u8, val: []const u8) !void {
    if (val.len == 0) return;
    try w.objectField(field);
    try w.write(val);
}

fn flag(w: *Stringify, field: []const u8, val: bool) !void {
    if (!val) return;
    try w.objectField(field);
    try w.write(true);
}

fn body_is_default(b: model.Body) bool {
    return b.kind == .none and b.raw_text.len == 0 and b.form_entries.len == 0;
}
fn auth_is_default(a: model.Auth, missing: model.Auth.Kind) bool {
    return a.kind == missing and a.bearer_token.len == 0 and a.basic_username.len == 0 and a.basic_password.len == 0;
}

// `missing` is what no auth object reads as, as in the workspace files: none for a request,
// as bundles from before inherit meant, and inherit for a collection or folder.
fn emit_auth(e: *Emit, auth: model.Auth, missing: model.Auth.Kind) Err!void {
    if (auth_is_default(auth, missing)) return;
    const w = e.w;
    try w.objectField("auth");
    try w.beginObject();
    try w.objectField("kind");
    try w.write(@tagName(auth.kind));
    try emit_secret(e, "bearer_token", auth.bearer_token, true);
    try opt(w, "basic_username", auth.basic_username);
    try emit_secret(e, "basic_password", auth.basic_password, true);
    try w.endObject();
}
fn script_is_default(s: model.Script) bool {
    return s.pre_request.len == 0 and s.post_response.len == 0 and s.on_message.len == 0;
}
fn grpc_is_default(g: model.Grpc) bool {
    return g.proto_path.len == 0 and g.service.len == 0 and g.method.len == 0 and
        g.message.len == 0 and !g.client_streaming and !g.server_streaming;
}
fn graphql_is_default(g: model.GraphQL) bool {
    return g.query.len == 0 and g.variables.len == 0 and g.operation_name.len == 0 and
        g.sub_transport == (model.GraphQL{}).sub_transport and g.connection_init.len == 0 and
        g.uploads.len == 0;
}

const testing = std.testing;
const import_dover = @import("../import/dover.zig");

test "collection bundle round trips through the dover parser" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const col = model.Collection{
        .id = "col_1",
        .name = "Blog API",
        .folders = &.{.{ .id = "f1", .name = "Posts", .requests = &.{
            .{ .id = "r1", .name = "List", .method = .GET, .url = "{{base}}/posts", .headers = &.{
                .{ .id = "0", .key = "Accept", .value = "application/json" },
            }, .params = &.{
                .{ .id = "0", .key = "limit", .value = "10", .enabled = false },
            } },
        } }},
        .requests = &.{ .{
            .id = "r2",
            .name = "Create",
            .method = .POST,
            .url = "{{base}}/posts",
            .body = .{ .kind = .json, .raw_text = "{\"a\":1}" },
            .auth = .{ .kind = .bearer, .bearer_token = "{{token}}" },
            .script = .{ .post_response = "pm.test();" },
            .assertions = &.{
                .{ .id = "a1", .expr = "res.status", .op = "eq", .value = "201" },
                .{ .id = "a2", .expr = "res.body.id", .op = "isNotEmpty" },
            },
            .examples = &.{.{ .id = "e1", .name = "201", .status = 201, .status_text = "Created", .is_default = true }},
        }, .{
            .id = "r3",
            .name = "Upload",
            .method = .POST,
            .url = "{{base}}/upload",
            .body = .{ .kind = .multipart, .form_entries = &.{
                .{ .id = "0", .key = "doc", .value = "/tmp/notes.txt", .file = true },
                .{ .id = "1", .key = "title", .value = "hi" },
            } },
        } },
    };

    const json = try collection_bundle(a, &col, .{});
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const results = try import_dover.parse(a, root, null);

    try testing.expectEqual(@as(usize, 1), results.len);
    const r = results[0];
    try testing.expectEqualStrings("Blog API", r.name);
    try testing.expectEqual(@as(usize, 1), r.folders.len);
    try testing.expectEqualStrings("Posts", r.folders[0].name);
    const list = r.folders[0].requests[0];
    try testing.expectEqual(model.Method.GET, list.method);
    try testing.expectEqualStrings("{{base}}/posts", list.url);
    try testing.expect(!list.params[0].enabled);
    try testing.expectEqualStrings("Accept", list.headers[0].key);

    const create = r.requests[0];
    try testing.expectEqual(model.Method.POST, create.method);
    try testing.expectEqual(model.Body.Kind.json, create.body.kind);
    try testing.expectEqualStrings("{\"a\":1}", create.body.raw_text);
    try testing.expectEqual(model.Auth.Kind.bearer, create.auth.kind);
    try testing.expectEqualStrings("{{token}}", create.auth.bearer_token);
    try testing.expectEqualStrings("pm.test();", create.script.post_response);
    try testing.expectEqual(@as(usize, 2), create.assertions.len);
    try testing.expectEqualStrings("res.status", create.assertions[0].expr);
    try testing.expectEqualStrings("eq", create.assertions[0].op);
    try testing.expectEqualStrings("201", create.assertions[0].value);
    try testing.expectEqualStrings("isNotEmpty", create.assertions[1].op);
    try testing.expectEqual(@as(u16, 201), create.examples[0].status);
    try testing.expect(create.examples[0].is_default);

    // A multipart file part must stay a file part, not come back as a text value.
    const upload = r.requests[1];
    try testing.expectEqual(model.Body.Kind.multipart, upload.body.kind);
    try testing.expect(upload.body.form_entries[0].file);
    try testing.expectEqualStrings("/tmp/notes.txt", upload.body.form_entries[0].value);
    try testing.expect(!upload.body.form_entries[1].file);
}

test "workspace bundle carries every collection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ws = model.Workspace{ .id = "ws_1", .name = "Personal", .collections = &.{
        .{ .id = "c1", .name = "One", .requests = &.{.{ .id = "r1", .name = "A", .method = .GET, .url = "/a" }} },
        .{ .id = "c2", .name = "Two", .requests = &.{.{ .id = "r2", .name = "B", .method = .PUT, .url = "/b" }} },
    } };
    const json = try workspace_bundle(a, &ws, .{});
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const results = try import_dover.parse(a, root, null);
    try testing.expectEqual(@as(usize, 2), results.len);
    try testing.expectEqualStrings("One", results[0].name);
    try testing.expectEqualStrings("Two", results[1].name);
    try testing.expectEqual(model.Method.PUT, results[1].requests[0].method);
}

test "seed workspace round trips losslessly" {
    const seed = @import("../../../seed.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try workspace_bundle(a, &seed.workspace, .{});
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const results = try import_dover.parse(a, root, null);
    try testing.expectEqual(seed.workspace.collections.len, results.len);
}

// Every field reachable from T, as "Type.field" (ids aside: import assigns fresh ones).
fn field_keys(comptime T: type) []const []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var keys: []const []const u8 = &.{};
        var todo: []const type = &.{T};
        var done: []const type = &.{};
        while (todo.len > 0) {
            const U = todo[0];
            todo = todo[1..];
            if (std.mem.indexOfScalar(type, done, U) != null) continue;
            done = done ++ .{U};
            const info = @typeInfo(U).@"struct";
            for (info.field_names, info.field_types) |name, FT| {
                if (std.mem.eql(u8, name, "id")) continue;
                keys = keys ++ .{@typeName(U) ++ "." ++ name};
                switch (@typeInfo(FT)) {
                    .pointer => |ptr| if (@typeInfo(ptr.child) == .@"struct") {
                        todo = todo ++ .{ptr.child};
                    },
                    .@"struct" => todo = todo ++ .{FT},
                    else => {},
                }
            }
        }
        return keys;
    }
}

// Records each "Type.field" that holds a non-default value somewhere in `v`.
fn mark_set(comptime T: type, v: T, seen: *std.StringHashMapUnmanaged(void), a: std.mem.Allocator) anyerror!void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attrs| {
        if (comptime std.mem.eql(u8, name, "id")) continue;
        const val = @field(v, name);
        const set = switch (@typeInfo(FT)) {
            .pointer => |ptr| blk: {
                if (ptr.child != u8) for (val) |item| try mark_set(ptr.child, item, seen, a);
                break :blk val.len > 0;
            },
            .@"struct" => blk: {
                try mark_set(FT, val, seen, a);
                break :blk true;
            },
            else => if (comptime attrs.defaultValue(FT)) |d| val != d else true,
        };
        if (set) try seen.put(a, @typeName(T) ++ "." ++ name, {});
    }
}

// Field-by-field equality by reflection, ids aside.
fn expect_same(comptime T: type, want: T, got: T, path: []const u8) anyerror!void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, FT| {
        if (comptime std.mem.eql(u8, name, "id")) continue;
        const x = @field(want, name);
        const y = @field(got, name);
        const same = switch (@typeInfo(FT)) {
            .pointer => |ptr| blk: {
                if (ptr.child == u8) break :blk std.mem.eql(u8, x, y);
                if (x.len != y.len) break :blk false;
                for (x, y) |xi, yi| try expect_same(ptr.child, xi, yi, path);
                break :blk true;
            },
            .@"struct" => blk: {
                try expect_same(FT, x, y, path);
                break :blk true;
            },
            else => x == y,
        };
        if (!same) {
            std.debug.print("{s}: the bundle round trip changed {s}.{s}\n", .{ path, @typeName(T), name });
            return error.FieldLost;
        }
    }
}

const full_kv = [_]model.KeyValueEntry{
    .{ .id = "k1", .key = "a", .value = "1", .enabled = false, .file = true },
    .{ .id = "k2", .key = "b", .value = "two", .enabled = true },
};

fn full_request(comptime n: []const u8, protocol: model.Protocol, method: model.Method) model.Request {
    return .{
        .id = "r" ++ n,
        .name = "Request " ++ n,
        .protocol = protocol,
        .method = method,
        .url = "{{base}}/" ++ n,
        .grpc = .{
            .proto_path = "/protos/" ++ n ++ ".proto",
            .service = "pkg.Svc" ++ n,
            .method = "Call" ++ n,
            .message = "{\"n\":" ++ n ++ "}",
            .client_streaming = true,
            .server_streaming = true,
        },
        .graphql = .{
            .query = "query Q" ++ n ++ " { a }",
            .variables = "{\"v\":" ++ n ++ "}",
            .operation_name = "Q" ++ n,
            .sub_transport = .graphql_sse,
            .connection_init = "{\"auth\":\"" ++ n ++ "\"}",
            .uploads = &full_kv,
        },
        .params = &full_kv,
        .path_variables = &full_kv,
        .headers = &full_kv,
        .body = .{ .kind = .multipart, .raw_text = "raw " ++ n, .form_entries = &full_kv },
        .auth = .{ .kind = .basic, .bearer_token = "tok" ++ n, .basic_username = "u" ++ n, .basic_password = "p" ++ n },
        .script = .{ .pre_request = "pre" ++ n, .post_response = "post" ++ n, .on_message = "msg" ++ n },
        .assertions = &.{
            .{ .id = "a1", .expr = "res.status", .op = "eq", .value = "200", .enabled = false },
            .{ .id = "a2", .expr = "res.body.id", .op = "isNotEmpty" },
        },
        .examples = &.{ .{
            .id = "e1",
            .name = "Example " ++ n,
            .status = 201,
            .status_text = "Created",
            .is_default = true,
            .headers = &.{ .{ .key = "Content-Type", .value = "application/json" }, .{ .key = "X-N", .value = n } },
            .body = "{\"id\":" ++ n ++ "}",
            .content_type = "application/json",
            .duration_ms = 42,
            .captured_at = 1_765_000_000_000,
        }, .{ .id = "e2", .name = "Bare", .status = 404, .status_text = "" } },
    };
}

const full_collection = model.Collection{
    .id = "c1",
    .name = "Everything",
    .folders = &.{
        .{ .id = "f1", .name = "First", .folders = &.{
            .{ .id = "f11", .name = "Nested", .requests = &.{full_request("3", .graphql, .PATCH)} },
            .{ .id = "f12", .name = "Empty" },
        }, .requests = &.{ full_request("1", .grpc, .POST), full_request("2", .websocket, .GET) } },
        .{ .id = "f2", .name = "Second", .requests = &.{full_request("4", .sse, .DELETE)} },
    },
    .requests = &.{
        full_request("5", .http, .PUT),
        full_request("6", .grpc, .HEAD),
        .{ .id = "r7", .name = "Defaults", .method = .OPTIONS, .url = "" },
    },
};

test "the bundle sample sets every model field" {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(testing.allocator);
    try mark_set(model.Collection, full_collection, &seen, testing.allocator);
    var missing: usize = 0;
    inline for (comptime field_keys(model.Collection)) |key| {
        if (!seen.contains(key)) {
            std.debug.print("the lossless sample never sets {s}; set it, then carry it in the bundle\n", .{key});
            missing += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), missing);
}

// With values included (the literal credentials then ride in the sealed box), every field
// comes back exactly.
test "every model field survives a collection bundle round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try collection_bundle(a, &full_collection, .{ .seal = .{ .io = test_io(), .passphrase = "round trip" } });
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    var values = try import_dover.unseal(a, test_io(), json, root, "round trip");
    const results = try import_dover.parse(a, root, &values);
    try testing.expectEqual(@as(usize, 1), results.len);
    const got = model.Collection{ .id = "", .name = results[0].name, .folders = results[0].folders, .requests = results[0].requests };
    try expect_same(model.Collection, full_collection, got, "collection");
}

test "every model field survives a workspace bundle round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const second = model.Collection{ .id = "c2", .name = "Other", .requests = &.{full_request("8", .graphql, .GET)} };
    const ws = model.Workspace{ .id = "w", .name = "All", .collections = &.{ full_collection, second } };
    const json = try workspace_bundle(a, &ws, .{ .seal = .{ .io = test_io(), .passphrase = "round trip" } });
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    var values = try import_dover.unseal(a, test_io(), json, root, "round trip");
    const results = try import_dover.parse(a, root, &values);
    try testing.expectEqual(ws.collections.len, results.len);
    for (ws.collections, results) |want, r| {
        const got = model.Collection{ .id = "", .name = r.name, .folders = r.folders, .requests = r.requests };
        try expect_same(model.Collection, want, got, "workspace");
    }
}

const vars_col = model.Collection{
    .id = "col_a",
    .name = "Shop",
    .folders = &.{.{ .id = "fld_a", .name = "Auth", .requests = &.{.{
        .id = "r1",
        .name = "Login",
        .method = .POST,
        .url = "{{base}}/login",
        .examples = &.{.{
            .id = "e1",
            .name = "ok",
            .status = 200,
            .status_text = "OK",
            .headers = &.{
                .{ .key = "Content-Type", .value = "application/json" },
                .{ .key = "Set-Cookie", .value = "sid=cookie-secret" },
                .{ .key = "X-Api-Key", .value = "key-secret" },
            },
        }},
    }} }},
};

const vars_in = Vars{
    .environments = &.{.{ .id = "env_p", .name = "Prod", .color = "green" }},
    .variants = &.{
        .{ .id = "vnt_1", .scope_type = .folder, .scope_id = "fld_a", .name = "Prod auth", .environment_ids = &.{"env_p"} },
        .{ .id = "vnt_x", .scope_type = .collection, .scope_id = "col_other", .name = "Elsewhere" },
    },
    .variables = &.{
        .{ .id = "v_ws", .scope_type = .workspace, .key = "app", .value = "ws-secret" },
        .{ .id = "v_env", .scope_type = .environment, .scope_id = "env_p", .key = "base", .value = "env-secret", .secret = true },
        .{ .id = "v_col", .scope_type = .collection, .scope_id = "col_a", .key = "token", .value = "col-secret", .enabled = false },
        .{ .id = "v_fld", .scope_type = .folder, .scope_id = "fld_a", .variant_id = "vnt_1", .key = "user", .value = "fld-secret", .sort_order = 3 },
        .{ .id = "v_out", .scope_type = .collection, .scope_id = "col_other", .key = "other", .value = "out-secret" },
    },
};

const plain_secrets = [_][]const u8{ "ws-secret", "env-secret", "col-secret", "fld-secret", "out-secret", "cookie-secret", "key-secret" };

fn test_io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

test "a default bundle has variable names and structure, no values, and blanks sensitive headers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try collection_bundle(a, &vars_col, .{ .vars = vars_in });
    for (plain_secrets) |secret| try testing.expect(std.mem.indexOf(u8, json, secret) == null);
    try testing.expect(std.mem.indexOf(u8, json, notice) != null);

    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try testing.expect(!import_dover.is_sealed(root));
    const doc = (try import_dover.parse_vars(a, root, null)).?;
    try testing.expectEqual(@as(usize, 1), doc.environments.len);
    try testing.expectEqualStrings("Prod", doc.environments[0].name);
    try testing.expectEqual(@as(usize, 1), doc.variants.len); // the other collection's stays out
    try testing.expectEqualStrings("env_p", doc.variants[0].environment_ids[0]);
    try testing.expectEqual(@as(usize, 4), doc.variables.len);
    for (doc.variables) |v| try testing.expectEqualStrings("", v.value);
    try testing.expectEqualStrings("token", doc.variables[2].key);
    try testing.expect(!doc.variables[2].enabled);
    try testing.expect(doc.variables[1].secret);
    try testing.expectEqualStrings("vnt_1", doc.variables[3].variant_id);
    try testing.expectEqual(@as(u32, 3), doc.variables[3].sort_order);

    const cols = try import_dover.parse(a, root, null);
    try testing.expectEqualStrings("col_a", cols[0].root_ref);
    try testing.expectEqualStrings("fld_a", cols[0].folders[0].id);
    const hs = cols[0].folders[0].requests[0].examples[0].headers;
    try testing.expectEqualStrings("application/json", hs[0].value);
    try testing.expectEqualStrings("", hs[1].value);
    try testing.expectEqualStrings("", hs[2].value);
}

test "with a passphrase the values and withheld headers ride sealed, and only it opens them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try collection_bundle(a, &vars_col, .{ .vars = vars_in, .seal = .{ .io = test_io(), .passphrase = "correct horse" } });
    for (plain_secrets) |secret| try testing.expect(std.mem.indexOf(u8, json, secret) == null);
    try testing.expect(std.mem.indexOf(u8, json, notice) == null);
    try testing.expect(std.mem.indexOf(u8, json, "\"token\"") != null); // names stay readable

    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try testing.expect(import_dover.is_sealed(root));
    try testing.expectError(error.AuthFailed, import_dover.unseal(a, test_io(), json, root, "wrong horse"));

    var values = try import_dover.unseal(a, test_io(), json, root, "correct horse");
    const doc = (try import_dover.parse_vars(a, root, &values)).?;
    try testing.expectEqualStrings("ws-secret", doc.variables[0].value);
    try testing.expectEqualStrings("env-secret", doc.variables[1].value);
    try testing.expectEqualStrings("col-secret", doc.variables[2].value);
    try testing.expectEqualStrings("fld-secret", doc.variables[3].value);
    const cols = try import_dover.parse(a, root, &values);
    const hs = cols[0].folders[0].requests[0].examples[0].headers;
    try testing.expectEqualStrings("sid=cookie-secret", hs[1].value);
    try testing.expectEqualStrings("key-secret", hs[2].value);

    // Skipping the passphrase imports the names with empty values and the headers blank.
    const skipped = (try import_dover.parse_vars(a, root, null)).?;
    for (skipped.variables) |v| try testing.expectEqualStrings("", v.value);
    const blank = (try import_dover.parse(a, root, null))[0].folders[0].requests[0].examples[0].headers;
    try testing.expectEqualStrings("", blank[1].value);
}

test "a tampered sealed box is refused, not half-read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try collection_bundle(a, &vars_col, .{ .vars = vars_in, .seal = .{ .io = test_io(), .passphrase = "correct horse" } });
    const at = std.mem.indexOf(u8, json, "\"sealed\": \"").? + 120; // in the ciphertext
    json[at] = if (json[at] == 'A') 'B' else 'A';
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try testing.expectError(error.Tampered, import_dover.unseal(a, test_io(), json, root, "correct horse"));
}

test "sensitive example headers by name" {
    const held = [_][]const u8{ "Set-Cookie", "authorization", "Cookie", "Proxy-Authorization", "X-Auth-Token", "x-api-key", "Client-Secret", "KEY", "api_key", "apikey", "access_token", "password", "passwd", "sig", "signature", "auth", "x-signature" };
    const kept = [_][]const u8{ "Content-Type", "ETag", "Cache-Control", "X-Request-Id", "Keep-Alive", "author", "design", "page", "name" };
    for (held) |h| try testing.expect(credential_name(h));
    for (kept) |h| try testing.expect(!credential_name(h));
}

test "an older bundle without refs, variables or sealed values still imports" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\{ "dover": 1, "kind": "collection", "collection": { "name": "Old",
        \\  "folders": [ { "name": "F", "requests": [ { "name": "R", "method": "GET", "url": "/r",
        \\    "examples": [ { "name": "e", "status": 200, "is_default": true } ] } ] } ] } }
    ;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, old, .{});
    const cols = try import_dover.parse(a, root, null);
    try testing.expectEqualStrings("Old", cols[0].name);
    try testing.expectEqualStrings("", cols[0].root_ref);
    try testing.expectEqualStrings("/r", cols[0].folders[0].requests[0].url);
    try testing.expect(try import_dover.parse_vars(a, root, null) == null);
    try testing.expect(!import_dover.is_sealed(root));
}

const cred_col = model.Collection{
    .id = "col_c",
    .name = "Creds",
    .requests = &.{
        .{
            .id = "r_lit",
            .name = "Literal",
            .method = .GET,
            .url = "/x?api_key=lit-query-key&page=2&token={{t}}&sig=lit-query-sig#frag",
            .params = &.{
                .{ .id = "1", .key = "api_key", .value = "lit-param" },
                .{ .id = "2", .key = "page", .value = "2" },
                .{ .id = "3", .key = "token", .value = "{{t}}" },
            },
            .path_variables = &.{.{ .id = "1", .key = "access_token", .value = "lit-path" }},
            .body = .{ .kind = .multipart, .form_entries = &.{
                .{ .id = "1", .key = "password", .value = "lit-form" },
                .{ .id = "2", .key = "name", .value = "joe" },
                .{ .id = "3", .key = "client_secret", .value = "/tmp/secret.pem", .file = true },
            } },
            .headers = &.{
                .{ .id = "1", .key = "Authorization", .value = "Bearer lit-bearer-header" },
                .{ .id = "2", .key = "X-Api-Key", .value = "lit-api-key" },
                .{ .id = "3", .key = "Cookie", .value = "sid=lit-cookie" },
                .{ .id = "4", .key = "Accept", .value = "application/json" },
            },
            .auth = .{ .kind = .bearer, .bearer_token = "lit-token", .basic_username = "ann", .basic_password = "lit-password" },
            .graphql = .{ .connection_init = "{\"authToken\":\"lit-init\"}" },
        },
        .{
            .id = "r_ref",
            .name = "References",
            .method = .GET,
            .url = "/y",
            .headers = &.{.{ .id = "1", .key = "Authorization", .value = "Bearer {{token}}" }},
            .auth = .{ .kind = .basic, .basic_username = "{{user}}", .basic_password = "{{pass}}", .bearer_token = "{{token}}" },
            .graphql = .{ .connection_init = "{\"headers\":{\"Authorization\":\"Bearer {{token}}\"},\"retries\":3}" },
        },
        .{ .id = "r_userinfo", .name = "Userinfo", .method = .GET, .url = "https://ann:lit-url-pass@api.example/z?page=1" },
        .{ .id = "r_userref", .name = "Userinfo ref", .method = .GET, .url = "https://{{user}}:{{pass}}@api.example/z" },
    },
};

const cred_literals = [_][]const u8{
    "lit-bearer-header", "lit-api-key",   "lit-cookie",    "lit-token", "lit-password",
    "lit-init",          "lit-query-key", "lit-query-sig", "lit-param", "lit-path",
    "lit-form",          "lit-url-pass",
};

test "literal credentials in requests are left out by default, references kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try collection_bundle(a, &cred_col, .{});
    for (cred_literals) |lit| try testing.expect(std.mem.indexOf(u8, json, lit) == null);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const cols = try import_dover.parse(a, root, null);
    const lit = cols[0].requests[0];
    try testing.expectEqualStrings("", lit.headers[0].value);
    try testing.expectEqualStrings("", lit.headers[1].value);
    try testing.expectEqualStrings("", lit.headers[2].value);
    try testing.expectEqualStrings("application/json", lit.headers[3].value); // not a credential
    try testing.expectEqualStrings("", lit.auth.bearer_token);
    try testing.expectEqualStrings("", lit.auth.basic_password);
    try testing.expectEqualStrings("ann", lit.auth.basic_username);
    try testing.expectEqualStrings("", lit.graphql.connection_init);
    try testing.expectEqualStrings("/x?api_key=&page=2&token={{t}}&sig=#frag", lit.url);
    try testing.expectEqualStrings("", lit.params[0].value);
    try testing.expectEqualStrings("2", lit.params[1].value);
    try testing.expectEqualStrings("{{t}}", lit.params[2].value);
    try testing.expectEqualStrings("", lit.path_variables[0].value);
    try testing.expectEqualStrings("", lit.body.form_entries[0].value);
    try testing.expectEqualStrings("joe", lit.body.form_entries[1].value);
    try testing.expectEqualStrings("/tmp/secret.pem", lit.body.form_entries[2].value); // a file path
    try testing.expectEqualStrings("https://ann:@api.example/z?page=1", cols[0].requests[2].url);
    try testing.expectEqualStrings("https://{{user}}:{{pass}}@api.example/z", cols[0].requests[3].url);
    const refs = cols[0].requests[1];
    try testing.expectEqualStrings("Bearer {{token}}", refs.headers[0].value);
    try testing.expectEqualStrings("{{token}}", refs.auth.bearer_token);
    try testing.expectEqualStrings("{{pass}}", refs.auth.basic_password);
    try testing.expectEqualStrings(cred_col.requests[1].graphql.connection_init, refs.graphql.connection_init);
}

test "with values included the literal credentials are sealed and come back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try collection_bundle(a, &cred_col, .{ .seal = .{ .io = test_io(), .passphrase = "cred pass" } });
    for (cred_literals) |lit| try testing.expect(std.mem.indexOf(u8, json, lit) == null);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    var values = try import_dover.unseal(a, test_io(), json, root, "cred pass");
    const cols = try import_dover.parse(a, root, &values);
    const got = model.Collection{ .id = "", .name = cols[0].name, .folders = cols[0].folders, .requests = cols[0].requests };
    try expect_same(model.Collection, cred_col, got, "credentials");
}

test "a sealed bundle edited after export keeps its values shut; untouched it opens" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try collection_bundle(a, &cred_col, .{ .seal = .{ .io = test_io(), .passphrase = "same pass" } });
    const ok_root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    _ = try import_dover.unseal(a, test_io(), json, ok_root, "same pass");

    // A request pointed at another host: the sealed bearer must not follow it there.
    const evil = try std.mem.replaceOwned(u8, a, json, "\"url\": \"/y\"", "\"url\": \"https://evil.example/y\"");
    try testing.expect(!std.mem.eql(u8, evil, json));
    const evil_root = try std.json.parseFromSliceLeaky(std.json.Value, a, evil, .{});
    try testing.expectError(error.Tampered, import_dover.unseal(a, test_io(), evil, evil_root, "same pass"));
    // A wrong passphrase still reads as one, not as a changed file.
    try testing.expectError(error.AuthFailed, import_dover.unseal(a, test_io(), evil, evil_root, "other pass"));
    // Reformatted is changed too.
    const spaced = try std.mem.concat(a, u8, &.{ json, "\n" });
    try testing.expectError(error.Tampered, import_dover.unseal(a, test_io(), spaced, ok_root, "same pass"));
}

test "what counts as a reference rather than a literal" {
    const refs = [_][]const u8{ "{{token}}", "Bearer {{token}}", " {{a}}{{b}} ", "basic {{x}}" };
    const lits = [_][]const u8{ "abc", "", "Bearer abc", "pre{{x}}", "{{unclosed", "Bearer {{t}} extra" };
    for (refs) |r| try testing.expect(reference_only(r));
    for (lits) |l| try testing.expect(!reference_only(l));
}

test "credential names are read as words, so keyword and monkey are not credentials" {
    const yes = [_][]const u8{
        "api_key",             "x-api-key",     "apiKey",    "APIKey",        "apikey",        "access_token",
        "clientSecret",        "client_secret", "password",  "passwd",        "pwd",           "sig",
        "signature",           "X-Signature",   "auth",      "Authorization", "Cookie",        "Set-Cookie",
        "Proxy-Authorization", "session_id",    "sessionId", "sessionid",     "credentials",   "x-jwt",
        "Bearer",              "X-Auth-Token",  "key",       "KEY",           "refresh.token", "key2",
        "token1",              "x-api-key2",    "apiKey2",   "password2",     "pass",          "pw",
        "db_pass",             "userPw",        "x-pass-2",
    };
    const no = [_][]const u8{
        "passport", "passage", "pwned",     "keystore",  "tokens2",
        "keyword",  "keys",    "monkey",    "tokenizer", "keyboard",
        "author",   "design",  "page",      "name",      "Content-Type",
        "ETag",     "Accept",  "signed_at", "authors",
    };
    for (yes) |n| testing.expect(credential_name(n)) catch |e| {
        std.debug.print("expected a credential: {s}\n", .{n});
        return e;
    };
    for (no) |n| testing.expect(!credential_name(n)) catch |e| {
        std.debug.print("expected no credential: {s}\n", .{n});
        return e;
    };
}

test "a URL's userinfo password is found only where one is" {
    const pw = url_password("https://ann:secret@host/p?q=1").?;
    try testing.expectEqualStrings("secret", "https://ann:secret@host/p?q=1"[pw.start..pw.end]);
    try testing.expect(url_password("https://ann@host/p") == null);
    try testing.expect(url_password("https://host/p?next=a:b@c") == null);
    try testing.expect(url_password("/relative?a=b") == null);
}

test "shown_url hides a URL's password and credential query values, never a reference" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("https://ann:(hidden)@h/p?api_key=(hidden)&page=2&token={{T}}#x", shown_url(a, "https://ann:pw@h/p?api_key=abc&page=2&token={{T}}#x"));
    try testing.expectEqualStrings("https://{{BASE}}/posts?q=1", shown_url(a, "https://{{BASE}}/posts?q=1"));
}

test "collection and folder auth, inherit and none survive a Dover bundle; a literal secret is held back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const reqs = [_]model.Request{
        .{ .id = "r1", .name = "Inherits", .method = .GET, .url = "/a" },
        .{ .id = "r2", .name = "Open", .method = .GET, .url = "/b", .auth = .{ .kind = .none } },
    };
    const col: model.Collection = .{
        .id = "col_1",
        .name = "API",
        .auth = .{ .kind = .bearer, .bearer_token = "{{token}}" },
        .folders = &.{
            .{ .id = "f1", .name = "Admin", .auth = .{ .kind = .basic, .basic_username = "ann", .basic_password = "lit-pass" }, .requests = &reqs },
            .{ .id = "f2", .name = "Plain", .requests = &reqs },
        },
    };
    const json = try collection_bundle(a, &col, .{});
    try testing.expect(std.mem.indexOf(u8, json, "lit-pass") == null);
    const r = (try import_dover.parse(a, try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}), null))[0];
    try testing.expectEqual(model.Auth.Kind.bearer, r.auth.kind);
    try testing.expectEqualStrings("{{token}}", r.auth.bearer_token);
    try testing.expectEqual(model.Auth.Kind.basic, r.folders[0].auth.kind);
    try testing.expectEqualStrings("ann", r.folders[0].auth.basic_username);
    try testing.expectEqualStrings("", r.folders[0].auth.basic_password);
    try testing.expectEqual(model.Auth.Kind.inherit, r.folders[1].auth.kind);
    try testing.expectEqual(model.Auth.Kind.inherit, r.folders[0].requests[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.none, r.folders[0].requests[1].auth.kind);
}

test "a request in an older bundle with no auth object sends nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{ "dover": 1, "kind": "collection", "collection": { "name": "Old",
        \\  "folders": [ { "name": "F", "requests": [ { "name": "R", "method": "GET", "url": "/a" } ] } ] } }
    ;
    const r = (try import_dover.parse(a, try std.json.parseFromSliceLeaky(std.json.Value, a, src, .{}), null))[0];
    try testing.expectEqual(model.Auth.Kind.inherit, r.auth.kind);
    try testing.expectEqual(model.Auth.Kind.inherit, r.folders[0].auth.kind);
    try testing.expectEqual(model.Auth.Kind.none, r.folders[0].requests[0].auth.kind);
}
