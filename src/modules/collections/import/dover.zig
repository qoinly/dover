const std = @import("std");
const model = @import("../../../model/root.zig");
const imp = @import("import.zig");
const crypt = @import("../../../store/crypt.zig");
const export_dover = @import("../export/dover.zig");
const vars_codec = @import("../../../store/vars_codec.zig");

// Dover-native bundle import, the inverse of modules/collections/export/dover.zig.
// A "collection" bundle yields one Imported; a "workspace" bundle yields one per
// collection (the caller imports each). The store assigns fresh ids on import; a folder's
// `ref` is kept in its id (and the collection's in root_ref) so the caller can map the
// bundle's variables onto where each landed. All slices live in the caller's arena `a`.

const Value = std.json.Value;
const Obj = std.json.ObjectMap;
const AErr = std.mem.Allocator.Error; // explicit set breaks the parse_folder/parse_children recursion

// What the bundle's `sealed` box held: each variable's value by its ref, and the literal
// credentials held back from the plain file (headers, auth, a GraphQL payload), by index.
pub const Values = struct {
    variables: std.StringHashMapUnmanaged([]const u8) = .empty,
    withheld: []const []const u8 = &.{},
};

// Whether the bundle carries sealed values, so the caller asks for the passphrase.
pub fn is_sealed(root: Value) bool {
    if (root != .object) return false;
    return get_str(root.object, "sealed") != null;
}

// AuthFailed: the passphrase is wrong. Tampered: it is right, but the file was changed after
// the export (its box is bound to the rest of the file), so its values are not restored.
pub const UnsealError = error{ AuthFailed, Tampered, BadFormat } || std.mem.Allocator.Error;

// Open the sealed box of the bundle `bytes` (parsed as `root`).
pub fn unseal(a: std.mem.Allocator, io: std.Io, bytes: []const u8, root: Value, passphrase: []const u8) UnsealError!Values {
    if (root != .object) return error.BadFormat;
    const b64 = get_str(root.object, "sealed") orelse return error.BadFormat;
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(b64) catch return error.BadFormat;
    const box = try a.alloc(u8, n);
    dec.decode(box, b64) catch return error.BadFormat;
    const check_hex = get_str(root.object, "check") orelse return error.BadFormat;
    var check: [32]u8 = undefined;
    const got = std.fmt.hexToBytes(&check, check_hex) catch return error.BadFormat;
    if (got.len != check.len) return error.BadFormat;

    var pk = crypt.PassKey.of_box(a, io, passphrase, box) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadFormat,
    };
    defer pk.wipe();
    if (!pk.checks(check)) return error.AuthFailed;
    const public = export_dover.sealed_public_part(bytes) orelse return error.Tampered;
    const bound = export_dover.content_hash(public);
    const plain = pk.open(a, box, &bound) catch |e| return switch (e) {
        error.AuthFailed => error.Tampered,
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadFormat,
    };
    defer std.crypto.secureZero(u8, plain);
    // Parsed into owned strings, so the plaintext buffer can be wiped.
    const v = std.json.parseFromSliceLeaky(Value, a, plain, .{ .allocate = .alloc_always }) catch return error.BadFormat;
    if (v != .object) return error.BadFormat;
    var out: Values = .{};
    if (get_obj(v.object, "variables")) |vars| {
        var it = vars.iterator();
        while (it.next()) |kv| if (kv.value_ptr.* == .string) try out.variables.put(a, kv.key_ptr.*, kv.value_ptr.string);
    }
    var kept: std.ArrayList([]const u8) = .empty;
    for (arr(v.object.get("withheld"))) |h| try kept.append(a, if (h == .string) h.string else "");
    out.withheld = kept.items;
    return out;
}

// The bundle's variables as a store document keyed by the bundle's refs, values filled from
// `values` when given and empty otherwise. Null for a bundle without variables.
pub fn parse_vars(a: std.mem.Allocator, root: Value, values: ?*const Values) !?vars_codec.Doc {
    if (root != .object) return null;
    const vo = get_obj(root.object, "variables") orelse return null;
    var envs: std.ArrayList(model.Environment) = .empty;
    for (arr(vo.get("environments"))) |e| {
        if (e != .object) continue;
        try envs.append(a, .{ .id = get_str(e.object, "ref") orelse "", .name = get_str(e.object, "name") orelse "", .color = get_str(e.object, "color") orelse "" });
    }
    var variants: std.ArrayList(model.Variant) = .empty;
    for (arr(vo.get("variants"))) |e| {
        if (e != .object) continue;
        const o = e.object;
        var env_ids: std.ArrayList([]const u8) = .empty;
        for (arr(o.get("environments"))) |id| if (id == .string) try env_ids.append(a, id.string);
        try variants.append(a, .{
            .id = get_str(o, "ref") orelse "",
            .scope_type = parse_scope(o) orelse continue,
            .scope_id = get_str(o, "scope_ref") orelse "",
            .name = get_str(o, "name") orelse "",
            .sort_order = clamp_u32(get_int(o, "sort_order") orelse 0),
            .environment_ids = env_ids.items,
        });
    }
    var rows: std.ArrayList(model.Variable) = .empty;
    for (arr(vo.get("rows"))) |e| {
        if (e != .object) continue;
        const o = e.object;
        const ref = get_str(o, "ref") orelse "";
        const sealed_value = if (values) |vals| vals.variables.get(ref) else null;
        try rows.append(a, .{
            .id = ref,
            .scope_type = parse_scope(o) orelse continue,
            .scope_id = get_str(o, "scope_ref") orelse "",
            .variant_id = get_str(o, "variant_ref") orelse "",
            .key = get_str(o, "key") orelse "",
            .value = sealed_value orelse get_str(o, "value") orelse "",
            .enabled = get_bool(o, "enabled") orelse true,
            .secret = get_bool(o, "secret") orelse false,
            .sort_order = clamp_u32(get_int(o, "sort_order") orelse 0),
        });
    }
    return .{ .environments = envs.items, .variables = rows.items, .variants = variants.items };
}

fn parse_scope(o: Obj) ?model.Scope {
    return std.meta.stringToEnum(model.Scope, get_str(o, "scope") orelse "");
}

pub fn parse(a: std.mem.Allocator, root: Value, values: ?*const Values) ![]const imp.Imported {
    if (root != .object) return error.NotDover;
    const o = root.object;
    const kind = get_str(o, "kind") orelse "collection";
    if (std.mem.eql(u8, kind, "workspace")) {
        var list: std.ArrayList(imp.Imported) = .empty;
        for (arr(o.get("collections"))) |cv| {
            if (cv != .object) continue;
            try list.append(a, try parse_collection(a, cv.object, values));
        }
        return list.toOwnedSlice(a);
    }
    const cv = o.get("collection") orelse return error.NotDover;
    if (cv != .object) return error.NotDover;
    return a.dupe(imp.Imported, &.{try parse_collection(a, cv.object, values)});
}

fn parse_collection(a: std.mem.Allocator, o: Obj, values: ?*const Values) !imp.Imported {
    var folders: std.ArrayList(model.Folder) = .empty;
    var requests: std.ArrayList(model.Request) = .empty;
    try parse_children(a, o, &folders, &requests, values);
    return .{
        .name = get_str(o, "name") orelse "Imported Collection",
        .root_ref = get_str(o, "ref") orelse "",
        .folders = try folders.toOwnedSlice(a),
        .requests = try requests.toOwnedSlice(a),
        .auth = parse_auth(o.get("auth"), values, .inherit),
    };
}

fn parse_folder(a: std.mem.Allocator, o: Obj, values: ?*const Values) !model.Folder {
    var folders: std.ArrayList(model.Folder) = .empty;
    var requests: std.ArrayList(model.Request) = .empty;
    try parse_children(a, o, &folders, &requests, values);
    return .{
        .id = get_str(o, "ref") orelse "",
        .name = get_str(o, "name") orelse "",
        .folders = try folders.toOwnedSlice(a),
        .requests = try requests.toOwnedSlice(a),
        .auth = parse_auth(o.get("auth"), values, .inherit),
    };
}

fn parse_children(a: std.mem.Allocator, o: Obj, folders: *std.ArrayList(model.Folder), requests: *std.ArrayList(model.Request), values: ?*const Values) AErr!void {
    for (arr(o.get("folders"))) |fv| if (fv == .object) try folders.append(a, try parse_folder(a, fv.object, values));
    for (arr(o.get("requests"))) |rv| if (rv == .object) try requests.append(a, try parse_request(a, rv.object, values));
}

fn parse_request(a: std.mem.Allocator, o: Obj, values: ?*const Values) !model.Request {
    return .{
        .id = "",
        .name = get_str(o, "name") orelse "",
        .protocol = std.meta.stringToEnum(model.Protocol, get_str(o, "protocol") orelse "") orelse .http,
        .method = parse_method(get_str(o, "method") orelse "GET"),
        .url = try parse_url(a, o, values),
        .grpc = parse_grpc(o.get("grpc")),
        .graphql = try parse_graphql(a, o.get("graphql"), values),
        .params = try parse_headers_kv(a, arr(o.get("params")), values),
        .path_variables = try parse_headers_kv(a, arr(o.get("path_variables")), values),
        .headers = try parse_headers_kv(a, arr(o.get("headers")), values),
        .body = try parse_body(a, o.get("body"), values),
        .auth = parse_auth(o.get("auth"), values, .none),
        .script = parse_script(o.get("script")),
        .assertions = try parse_asserts(a, arr(o.get("assert"))),
        .examples = try parse_examples(a, arr(o.get("examples")), values),
    };
}

fn parse_asserts(a: std.mem.Allocator, list: []const Value) ![]const model.Assert {
    var out: std.ArrayList(model.Assert) = .empty;
    for (list, 0..) |e, i| {
        if (e != .object) continue;
        try out.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{i}) catch "",
            .expr = get_str(e.object, "expr") orelse "",
            .op = get_str(e.object, "op") orelse "eq",
            .value = get_str(e.object, "value") orelse "",
            .enabled = get_bool(e.object, "enabled") orelse true,
        });
    }
    return out.toOwnedSlice(a);
}

fn parse_kvs(a: std.mem.Allocator, list: []const Value) ![]const model.KeyValueEntry {
    var out: std.ArrayList(model.KeyValueEntry) = .empty;
    for (list, 0..) |e, i| {
        if (e != .object) continue;
        try out.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{i}) catch "",
            .key = get_str(e.object, "key") orelse "",
            .value = get_str(e.object, "value") orelse "",
            .enabled = get_bool(e.object, "enabled") orelse true,
            .file = get_bool(e.object, "file") orelse false,
        });
    }
    return out.toOwnedSlice(a);
}

fn parse_body(a: std.mem.Allocator, v: ?Value, values: ?*const Values) !model.Body {
    const b = v orelse return .{};
    if (b != .object) return .{};
    const o = b.object;
    return .{
        .kind = std.meta.stringToEnum(model.Body.Kind, get_str(o, "kind") orelse "") orelse .none,
        .raw_text = get_str(o, "raw_text") orelse "",
        .form_entries = try parse_headers_kv(a, arr(o.get("form_entries")), values),
    };
}

// `missing`: what no auth object means, none for a request and inherit for a collection or
// folder (see the exporter's emit_auth).
fn parse_auth(v: ?Value, values: ?*const Values, missing: model.Auth.Kind) model.Auth {
    const av = v orelse return .{ .kind = missing };
    if (av != .object) return .{ .kind = missing };
    const o = av.object;
    return .{
        .kind = std.meta.stringToEnum(model.Auth.Kind, get_str(o, "kind") orelse "") orelse .none,
        .bearer_token = held(o, "bearer_token", "bearer_token_sealed", values),
        .basic_username = get_str(o, "basic_username") orelse "",
        .basic_password = held(o, "basic_password", "basic_password_sealed", values),
    };
}

// A field the export may have withheld: its sealed value when the box was opened, the plain
// one (blank when withheld) otherwise.
fn held(o: Obj, field: []const u8, sealed_field: []const u8, values: ?*const Values) []const u8 {
    const plain = get_str(o, field) orelse "";
    const vals = values orelse return plain;
    const i = get_int(o, sealed_field) orelse return plain;
    if (i < 0 or i >= vals.withheld.len) return plain;
    return vals.withheld[@intCast(i)];
}

// The URL with each withheld query value put back from the opened box, by its pair's place.
fn parse_url(a: std.mem.Allocator, o: Obj, values: ?*const Values) ![]const u8 {
    var url = get_str(o, "url") orelse "";
    const vals = values orelse return url;
    // A withheld userinfo password goes back between its user's colon and the @.
    if (get_int(o, "url_password_sealed")) |n| if (n >= 0 and n < vals.withheld.len) {
        if (export_dover.url_password(url)) |pw| if (pw.start == pw.end) {
            url = try std.mem.concat(a, u8, &.{ url[0..pw.start], vals.withheld[@intCast(n)], url[pw.end..] });
        };
    };
    const marks = arr(o.get("url_sealed"));
    if (marks.len == 0) return url;
    const q = std.mem.indexOfScalar(u8, url, '?') orelse return url;
    const end = std.mem.indexOfScalarPos(u8, url, q, '#') orelse url.len;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, url[0 .. q + 1]);
    var it = std.mem.splitScalar(u8, url[q + 1 .. end], '&');
    var i: usize = 0;
    while (it.next()) |pair| : (i += 1) {
        if (i > 0) try out.append(a, '&');
        try out.appendSlice(a, pair);
        for (marks) |h| {
            if (h != .array or h.array.items.len != 2) continue;
            const at = h.array.items[0];
            const n = h.array.items[1];
            if (at != .integer or n != .integer or at.integer != i) continue;
            if (n.integer < 0 or n.integer >= vals.withheld.len) continue;
            if (std.mem.endsWith(u8, pair, "=")) try out.appendSlice(a, vals.withheld[@intCast(n.integer)]);
        }
    }
    try out.appendSlice(a, url[end..]);
    return out.items;
}

fn parse_headers_kv(a: std.mem.Allocator, list: []const Value, values: ?*const Values) ![]const model.KeyValueEntry {
    const kvs = try parse_kvs(a, list);
    const out = try a.dupe(model.KeyValueEntry, kvs);
    var k: usize = 0;
    for (list) |e| {
        if (e != .object) continue;
        out[k].value = held(e.object, "value", "sealed", values);
        k += 1;
    }
    return out;
}

fn parse_script(v: ?Value) model.Script {
    const sv = v orelse return .{};
    if (sv != .object) return .{};
    return .{
        .pre_request = get_str(sv.object, "pre_request") orelse "",
        .post_response = get_str(sv.object, "post_response") orelse "",
        .on_message = get_str(sv.object, "on_message") orelse "",
    };
}

fn parse_grpc(v: ?Value) model.Grpc {
    const gv = v orelse return .{};
    if (gv != .object) return .{};
    const o = gv.object;
    return .{
        .proto_path = get_str(o, "proto_path") orelse "",
        .service = get_str(o, "service") orelse "",
        .method = get_str(o, "method") orelse "",
        .message = get_str(o, "message") orelse "",
        .client_streaming = get_bool(o, "client_streaming") orelse false,
        .server_streaming = get_bool(o, "server_streaming") orelse false,
    };
}

fn parse_graphql(a: std.mem.Allocator, v: ?Value, values: ?*const Values) !model.GraphQL {
    const gv = v orelse return .{};
    if (gv != .object) return .{};
    const o = gv.object;
    const transport = get_str(o, "sub_transport") orelse "";
    return .{
        .query = get_str(o, "query") orelse "",
        .variables = get_str(o, "variables") orelse "",
        .operation_name = get_str(o, "operation_name") orelse "",
        .sub_transport = std.meta.stringToEnum(model.GraphQL.SubTransport, transport) orelse
            (model.GraphQL{}).sub_transport,
        .connection_init = held(o, "connection_init", "connection_init_sealed", values),
        .uploads = try parse_kvs(a, arr(o.get("uploads"))),
    };
}

fn parse_examples(a: std.mem.Allocator, list: []const Value, values: ?*const Values) ![]const model.SavedResponse {
    var out: std.ArrayList(model.SavedResponse) = .empty;
    for (list, 0..) |e, i| {
        if (e != .object) continue;
        const o = e.object;
        try out.append(a, .{
            .id = std.fmt.allocPrint(a, "{d}", .{i}) catch "",
            .name = get_str(o, "name") orelse "",
            .status = clamp_u16(get_int(o, "status") orelse 0),
            .status_text = get_str(o, "status_text") orelse "",
            .is_default = get_bool(o, "is_default") orelse false,
            .headers = try parse_headers(a, arr(o.get("headers")), values),
            .body = get_str(o, "body") orelse "",
            .content_type = get_str(o, "content_type") orelse "",
            .duration_ms = @intCast(std.math.clamp(get_int(o, "duration_ms") orelse 0, 0, std.math.maxInt(u32))),
            .captured_at = get_int(o, "captured_at") orelse 0,
        });
    }
    return out.toOwnedSlice(a);
}

// A header the export sealed takes its value from the opened box; without it, it stays blank.
fn parse_headers(a: std.mem.Allocator, list: []const Value, values: ?*const Values) ![]const model.ResponseRecord.Header {
    var out: std.ArrayList(model.ResponseRecord.Header) = .empty;
    for (list) |e| {
        if (e != .object) continue;
        try out.append(a, .{ .key = get_str(e.object, "key") orelse "", .value = held(e.object, "value", "sealed", values) });
    }
    return out.toOwnedSlice(a);
}

fn parse_method(s: []const u8) model.Method {
    var up: [12]u8 = undefined;
    if (s.len > up.len) return .GET;
    for (s, 0..) |c, i| up[i] = std.ascii.toUpper(c);
    return std.meta.stringToEnum(model.Method, up[0..s.len]) orelse .GET;
}

fn get_str(o: Obj, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}
fn get_bool(o: Obj, key: []const u8) ?bool {
    const v = o.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}
fn get_int(o: Obj, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}
fn arr(v: ?Value) []const Value {
    const x = v orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}
fn get_obj(o: Obj, key: []const u8) ?Obj {
    const v = o.get(key) orelse return null;
    return if (v == .object) v.object else null;
}
fn clamp_u32(n: i64) u32 {
    return @intCast(std.math.clamp(n, 0, std.math.maxInt(u32)));
}
fn clamp_u16(n: i64) u16 {
    return @intCast(std.math.clamp(n, 0, std.math.maxInt(u16)));
}
