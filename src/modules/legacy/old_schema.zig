const std = @import("std");
const sqlite = @import("sqlite.zig");
const model = @import("../../model/root.zig");
const ids = @import("../../store/ids.zig");
const log = std.log.scoped(.legacy);

// Maps the Dover Legacy DB (flat rows + FK adjacency) into Dover's nested model plus the
// flat environment/variable/variant lists the VarStore imports. All allocation is in
// the caller's arena; text/blob slices borrow the decrypted image, so keep it alive.

const XChaCha = std.crypto.aead.chacha_poly.XChaCha20Poly1305;

pub const Bundle = struct {
    id: []const u8,
    name: []const u8,
    collections: []const model.Collection,
    environments: []const model.Environment,
    variables: []const model.Variable,
    variants: []const model.Variant,
};

pub const Error = error{OutOfMemory} || sqlite.Error;

// One bundle per Dover Legacy workspace. `master` decrypts secret variable values (their second
// XChaCha20-Poly1305 layer, AAD = the row id).
pub fn read(a: std.mem.Allocator, db: sqlite.Db, master: [32]u8) Error![]Bundle {
    // Entity id to workspace id, so polymorphic-scope variables and variants can be routed.
    var ws_of: std.StringHashMapUnmanaged([]const u8) = .empty;

    const ws_rows = try db.read_table(a, "workspaces");
    const ws_cols = try db.table_columns(a, "workspaces");
    for (ws_rows) |r| {
        const id = try idv(col(ws_cols, r, "id"));
        try ws_of.put(a, id, id);
    }

    // Requests and folders keyed by their container id.
    var examples = try examples_by_request(a, db, master);
    var reqs = std.StringHashMapUnmanaged(std.ArrayListUnmanaged(OrdReq)).empty;
    var folders = std.StringHashMapUnmanaged(std.ArrayListUnmanaged(OrdFolder)).empty;

    const col_rows = try db.read_table(a, "collections");
    const col_cols = try db.table_columns(a, "collections");
    for (col_rows) |r| ws_of.put(a, try idv(col(col_cols, r, "id")), txt(col(col_cols, r, "workspace_id"))) catch {};

    // Environments too: a variable scoped to one names the environment, and goes with its
    // workspace like the rest.
    const env_rows = try db.read_table(a, "environments");
    const env_cols = try db.table_columns(a, "environments");
    for (env_rows) |r| ws_of.put(a, try idv(col(env_cols, r, "id")), txt(col(env_cols, r, "workspace_id"))) catch {};

    // One row per id: a repeated folder or request id would make the tree walk below grow without
    // bound, so the file is refused instead.
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;

    const fld_rows = try db.read_table(a, "folders");
    const fld_cols = try db.table_columns(a, "folders");
    for (fld_rows) |r| {
        const id = try idv(col(fld_cols, r, "id"));
        if ((try seen_ids.getOrPut(a, id)).found_existing) return error.BadPage;
        const collection_id = txt(col(fld_cols, r, "collection_id"));
        try ws_of.put(a, id, ws_of.get(collection_id) orelse "");
        const parent = optxt(col(fld_cols, r, "parent_folder_id")) orelse collection_id;
        try push(a, OrdFolder, &folders, parent, .{
            .sort = intv(col(fld_cols, r, "sort_order")),
            .id = id,
            .name = txt(col(fld_cols, r, "name")),
        });
    }

    const req_rows = try db.read_table(a, "requests");
    const req_cols = try db.table_columns(a, "requests");
    for (req_rows) |r| {
        const id = try idv(col(req_cols, r, "id"));
        if ((try seen_ids.getOrPut(a, id)).found_existing) return error.BadPage;
        const collection_id = txt(col(req_cols, r, "collection_id"));
        const container = optxt(col(req_cols, r, "folder_id")) orelse collection_id;
        const req = try build_request(a, req_cols, r, examples.get(id) orelse &.{});
        try push(a, OrdReq, &reqs, container, .{ .sort = intv(col(req_cols, r, "sort_order")), .req = req });
    }

    // Each table once, then split by workspace.
    const envs_t = Table{ .rows = env_rows, .cols = env_cols };
    const vars_t = try Table.read(a, db, "variables");
    const variants_t = try Table.read(a, db, "variants");
    const ve_t = try Table.read(a, db, "variant_environments");

    var bundles: std.ArrayListUnmanaged(Bundle) = .empty;
    for (ws_rows) |wr| {
        const ws_id = try idv(col(ws_cols, wr, "id"));

        var cols_out: std.ArrayListUnmanaged(model.Collection) = .empty;
        var ordered_cols: std.ArrayListUnmanaged(OrdCol) = .empty;
        for (col_rows) |cr| {
            if (!std.mem.eql(u8, txt(col(col_cols, cr, "workspace_id")), ws_id)) continue;
            try ordered_cols.append(a, .{ .sort = intv(col(col_cols, cr, "sort_order")), .id = try idv(col(col_cols, cr, "id")), .name = txt(col(col_cols, cr, "name")) });
        }
        std.mem.sort(OrdCol, ordered_cols.items, {}, OrdCol.less);
        for (ordered_cols.items) |oc| {
            try cols_out.append(a, .{
                .id = oc.id,
                .name = oc.name,
                .folders = try build_folders(a, oc.id, &folders, &reqs, 0),
                .requests = try build_requests(a, oc.id, &reqs),
            });
        }

        const variants = try read_variants(a, &variants_t, &ve_t, ws_id, ws_of);
        const vars = try read_variables(a, &vars_t, master, ws_id, ws_of);
        try bundles.append(a, .{
            .id = ws_id,
            .name = txt(col(ws_cols, wr, "name")),
            .collections = try cols_out.toOwnedSlice(a),
            .environments = try read_environments(a, &envs_t, ws_id),
            .variables = try drop_orphans(a, vars, variants),
            .variants = variants,
        });
    }
    return bundles.toOwnedSlice(a);
}

const OrdCol = struct {
    sort: i64,
    id: []const u8,
    name: []const u8,
    fn less(_: void, x: OrdCol, y: OrdCol) bool {
        return x.sort < y.sort;
    }
};
const OrdFolder = struct {
    sort: i64,
    id: []const u8,
    name: []const u8,
    fn less(_: void, x: OrdFolder, y: OrdFolder) bool {
        return x.sort < y.sort;
    }
};
const OrdReq = struct {
    sort: i64,
    req: model.Request,
    fn less(_: void, x: OrdReq, y: OrdReq) bool {
        return x.sort < y.sort;
    }
};

fn push(a: std.mem.Allocator, comptime T: type, map: *std.StringHashMapUnmanaged(std.ArrayListUnmanaged(T)), key: []const u8, v: T) !void {
    const gop = try map.getOrPut(a, key);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(a, v);
}

// Folders nest no deeper than this; a deeper (or circular) chain means a damaged file.
const FOLDER_DEPTH_MAX = 64;

fn build_folders(a: std.mem.Allocator, parent: []const u8, folders: *std.StringHashMapUnmanaged(std.ArrayListUnmanaged(OrdFolder)), reqs: *std.StringHashMapUnmanaged(std.ArrayListUnmanaged(OrdReq)), depth: usize) Error![]const model.Folder {
    if (depth > FOLDER_DEPTH_MAX) return error.BadPage;
    const list = folders.getPtr(parent) orelse return &.{};
    std.mem.sort(OrdFolder, list.items, {}, OrdFolder.less);
    const out = try a.alloc(model.Folder, list.items.len);
    for (list.items, 0..) |f, i| out[i] = .{
        .id = f.id,
        .name = f.name,
        .folders = try build_folders(a, f.id, folders, reqs, depth + 1),
        .requests = try build_requests(a, f.id, reqs),
    };
    return out;
}

fn build_requests(a: std.mem.Allocator, container: []const u8, reqs: *std.StringHashMapUnmanaged(std.ArrayListUnmanaged(OrdReq))) Error![]const model.Request {
    const list = reqs.getPtr(container) orelse return &.{};
    std.mem.sort(OrdReq, list.items, {}, OrdReq.less);
    const out = try a.alloc(model.Request, list.items.len);
    for (list.items, 0..) |r, i| out[i] = r.req;
    return out;
}

const JKV = struct { id: []const u8 = "", key: []const u8 = "", value: []const u8 = "", enabled: bool = true };
const JBody = struct { kind: []const u8 = "none", raw_text: []const u8 = "", form_entries: []const JKV = &.{} };
const JAuth = struct { kind: []const u8 = "none", bearer_token: []const u8 = "", basic_username: []const u8 = "", basic_password: []const u8 = "" };
const JScript = struct { pre_request: []const u8 = "", post_response: []const u8 = "" };

fn build_request(a: std.mem.Allocator, cols: []const []const u8, r: sqlite.Row, ex: []const model.SavedResponse) Error!model.Request {
    const body = parse_json(a, JBody, txt(col(cols, r, "body_json"))) orelse JBody{};
    const auth = parse_json(a, JAuth, txt(col(cols, r, "auth_json"))) orelse JAuth{};
    const script = parse_json(a, JScript, txt(col(cols, r, "scripts_json"))) orelse JScript{};
    return .{
        .id = try idv(col(cols, r, "id")),
        .name = txt(col(cols, r, "name")),
        .method = std.meta.stringToEnum(model.Method, txt(col(cols, r, "method"))) orelse .GET,
        .url = txt(col(cols, r, "url")),
        .params = try parse_kvs(a, txt(col(cols, r, "params_json"))),
        .path_variables = try parse_kvs(a, txt(col(cols, r, "path_variables_json"))),
        .headers = try parse_kvs(a, txt(col(cols, r, "headers_json"))),
        .body = .{
            .kind = std.meta.stringToEnum(model.Body.Kind, body.kind) orelse .none,
            .raw_text = body.raw_text,
            .form_entries = try map_kvs(a, body.form_entries),
        },
        .auth = .{
            .kind = std.meta.stringToEnum(model.Auth.Kind, auth.kind) orelse .none,
            .bearer_token = auth.bearer_token,
            .basic_username = auth.basic_username,
            .basic_password = auth.basic_password,
        },
        .script = .{ .pre_request = script.pre_request, .post_response = script.post_response },
        .examples = ex,
    };
}

fn parse_kvs(a: std.mem.Allocator, json_text: []const u8) Error![]const model.KeyValueEntry {
    const parsed = parse_json(a, []const JKV, json_text) orelse return &.{};
    return map_kvs(a, parsed);
}

fn map_kvs(a: std.mem.Allocator, in: []const JKV) Error![]const model.KeyValueEntry {
    const out = try a.alloc(model.KeyValueEntry, in.len);
    for (in, 0..) |j, i| out[i] = .{
        .id = if (j.id.len > 0) j.id else try std.fmt.allocPrint(a, "kv{d}", .{i}),
        .key = j.key,
        .value = j.value,
        .enabled = j.enabled,
    };
    return out;
}

fn parse_json(a: std.mem.Allocator, comptime T: type, text: []const u8) ?T {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "null")) return null;
    return std.json.parseFromSliceLeaky(T, a, trimmed, .{ .ignore_unknown_fields = true }) catch null;
}

// Examples are the legacy saved_responses table.
fn examples_by_request(a: std.mem.Allocator, db: sqlite.Db, _: [32]u8) Error!std.StringHashMapUnmanaged([]const model.SavedResponse) {
    var map: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(model.SavedResponse)) = .empty;
    const rows = try db.read_table(a, "saved_responses");
    const cols = try db.table_columns(a, "saved_responses");
    for (rows) |r| {
        const rid = txt(col(cols, r, "request_id"));
        const ex: model.SavedResponse = .{
            .id = try idv(col(cols, r, "id")),
            .name = txt(col(cols, r, "name")),
            .status = small(u16, intv(col(cols, r, "status"))),
            .status_text = txt(col(cols, r, "status_text")),
            .is_default = intv(col(cols, r, "is_default")) != 0,
            .headers = try parse_response_headers(a, txt(col(cols, r, "headers_json"))),
            .body = col(cols, r, "body").as_blob() orelse "",
            .content_type = txt(col(cols, r, "body_content_type")),
            .duration_ms = small(u32, intv(col(cols, r, "duration_ms"))),
            .captured_at = intv(col(cols, r, "captured_at")),
        };
        try push(a, model.SavedResponse, &map, rid, ex);
    }
    var out: std.StringHashMapUnmanaged([]const model.SavedResponse) = .empty;
    var it = map.iterator();
    while (it.next()) |e| try out.put(a, e.key_ptr.*, try e.value_ptr.toOwnedSlice(a));
    return out;
}

fn parse_response_headers(a: std.mem.Allocator, json_text: []const u8) Error![]const model.ResponseRecord.Header {
    const parsed = parse_json(a, []const JKV, json_text) orelse return &.{};
    const out = try a.alloc(model.ResponseRecord.Header, parsed.len);
    for (parsed, 0..) |j, i| out[i] = .{ .key = j.key, .value = j.value };
    return out;
}

const Table = struct {
    rows: []const sqlite.Row,
    cols: []const []const u8,

    fn read(a: std.mem.Allocator, db: sqlite.Db, name: []const u8) Error!Table {
        return .{ .rows = try db.read_table(a, name), .cols = try db.table_columns(a, name) };
    }
};

fn read_environments(a: std.mem.Allocator, t: *const Table, ws_id: []const u8) Error![]const model.Environment {
    const rows = t.rows;
    const cols = t.cols;
    var out: std.ArrayListUnmanaged(model.Environment) = .empty;
    for (rows) |r| {
        if (!std.mem.eql(u8, txt(col(cols, r, "workspace_id")), ws_id)) continue;
        try out.append(a, .{
            .id = try idv(col(cols, r, "id")),
            .name = txt(col(cols, r, "name")),
            .color = optxt(col(cols, r, "color")) orelse "",
        });
    }
    return out.toOwnedSlice(a);
}

fn read_variables(a: std.mem.Allocator, t: *const Table, master: [32]u8, ws_id: []const u8, ws_of: std.StringHashMapUnmanaged([]const u8)) Error![]const model.Variable {
    const rows = t.rows;
    if (rows.len == 0) return &.{};
    const cols = t.cols;
    var out: std.ArrayListUnmanaged(model.Variable) = .empty;
    for (rows) |r| {
        const scope_str = txt(col(cols, r, "scope_type"));
        const scope = std.meta.stringToEnum(model.Scope, scope_str) orelse continue;
        const scope_id = txt(col(cols, r, "scope_id"));
        const owner_ws = if (scope == .workspace) scope_id else (ws_of.get(scope_id) orelse "");
        if (!std.mem.eql(u8, owner_ws, ws_id)) continue;

        const id = try idv(col(cols, r, "id"));
        const raw_variant = optxt(col(cols, r, "variant_id")) orelse "";
        const variant_id = safe_or_empty(raw_variant) orelse continue;
        const secret = intv(col(cols, r, "is_secret")) != 0;
        const value = if (secret)
            (decrypt_secret(a, col(cols, r, "value_cipher").as_blob() orelse "", id, master) orelse "")
        else
            (optxt(col(cols, r, "value_plain")) orelse "");
        try out.append(a, .{
            .id = id,
            .scope_type = scope,
            // The one workspace is implicit in the per-workspace VarStore, so its scope_id is empty.
            .scope_id = if (scope == .workspace) "" else scope_id,
            .variant_id = variant_id,
            .key = txt(col(cols, r, "name")),
            .value = value,
            .enabled = intv(col(cols, r, "enabled")) != 0,
            .secret = secret,
            .sort_order = small(u32, intv(col(cols, r, "sort_order"))),
        });
    }
    return out.toOwnedSlice(a);
}

fn read_variants(a: std.mem.Allocator, t: *const Table, ve: *const Table, ws_id: []const u8, ws_of: std.StringHashMapUnmanaged([]const u8)) Error![]const model.Variant {
    const rows = t.rows;
    if (rows.len == 0) return &.{};
    const cols = t.cols;

    // variant_id to its environment_ids.
    var envs: std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]const u8)) = .empty;
    const ve_rows = ve.rows;
    const ve_cols = ve.cols;
    for (ve_rows) |r| {
        const env = txt(col(ve_cols, r, "environment_id"));
        // Only this workspace's own environments, so a damaged file can't bind across workspaces.
        if (!ids.safe(env) or !std.mem.eql(u8, ws_of.get(env) orelse "", ws_id)) continue;
        try push(a, []const u8, &envs, txt(col(ve_cols, r, "variant_id")), env);
    }

    var out: std.ArrayListUnmanaged(model.Variant) = .empty;
    for (rows) |r| {
        const scope = std.meta.stringToEnum(model.Scope, txt(col(cols, r, "scope_type"))) orelse continue;
        const scope_id = txt(col(cols, r, "scope_id"));
        if (!std.mem.eql(u8, ws_of.get(scope_id) orelse "", ws_id)) continue;
        // Dover has variants on collections and folders only: a Legacy one on the workspace or an
        // environment, with the values written for it, stays behind (drop_orphans) and is logged.
        if (scope != .collection and scope != .folder) {
            log.warn("legacy: a {s} variant is not carried over", .{@tagName(scope)});
            continue;
        }
        if (!ids.safe(scope_id)) continue;
        const id = try idv(col(cols, r, "id"));
        try out.append(a, .{
            .id = id,
            .scope_type = scope,
            .scope_id = scope_id,
            .name = txt(col(cols, r, "name")),
            .sort_order = small(u32, intv(col(cols, r, "sort_order"))),
            .environment_ids = if (envs.getPtr(id)) |l| l.items else &.{},
        });
    }
    return out.toOwnedSlice(a);
}

// Undo a secret value's XChaCha20-Poly1305 layer: nonce(24) || ciphertext || tag(16),
// AAD = the variable's row id, key = the master key.
fn decrypt_secret(a: std.mem.Allocator, blob: []const u8, id: []const u8, master: [32]u8) ?[]const u8 {
    if (blob.len < 24 + 16) return null;
    const nonce: [24]u8 = blob[0..24].*;
    const tag: [16]u8 = blob[blob.len - 16 ..][0..16].*;
    const ct = blob[24 .. blob.len - 16];
    const pt = a.alloc(u8, ct.len) catch return null;
    XChaCha.decrypt(pt, ct, tag, id, nonce, master) catch return null;
    return pt;
}

fn col(cols: []const []const u8, row: sqlite.Row, name: []const u8) sqlite.Value {
    for (cols, 0..) |c, i| if (std.mem.eql(u8, c, name)) return row.col(i);
    return .null;
}
// `s` when it is empty or a safe id, else null (a value naming an odd variant is skipped).
fn safe_or_empty(s: []const u8) ?[]const u8 {
    if (s.len == 0) return s;
    return if (ids.safe(s)) s else null;
}

// The values whose variant didn't come over: they could never apply, so they don't either.
fn drop_orphans(
    a: std.mem.Allocator,
    vars: []const model.Variable,
    variants: []const model.Variant,
) Error![]const model.Variable {
    var out: std.ArrayListUnmanaged(model.Variable) = .empty;
    for (vars) |v| {
        if (v.variant_id.len > 0 and !has_variant(variants, v.variant_id)) continue;
        try out.append(a, v);
    }
    std.debug.assert(out.items.len <= vars.len);
    return out.toOwnedSlice(a);
}

fn has_variant(variants: []const model.Variant, id: []const u8) bool {
    for (variants) |vt| if (std.mem.eql(u8, vt.id, id)) return true;
    return false;
}

fn txt(v: sqlite.Value) []const u8 {
    return v.as_text() orelse "";
}
fn optxt(v: sqlite.Value) ?[]const u8 {
    return switch (v) {
        .text => |t| t,
        else => null,
    };
}
fn intv(v: sqlite.Value) i64 {
    return v.as_int() orelse 0;
}
// A number from the file that must fit `T`; anything else reads as 0.
fn small(comptime T: type, v: i64) T {
    return std.math.cast(T, @max(0, v)) orelse 0;
}
// An id from the file: ids name files and folders, so one with a path separator, a control
// byte or any other odd character means the file isn't one Dover Legacy wrote.
fn idv(v: sqlite.Value) Error![]const u8 {
    const s = txt(v);
    if (!ids.safe(s)) return error.BadPage;
    return s;
}

const testing = std.testing;

test "parse_kvs maps id/key/value/enabled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const kvs = try parse_kvs(arena.allocator(),
        \\[{"id":"h1","key":"Accept","value":"application/json","enabled":true},
        \\ {"id":"h2","key":"X","value":"y","enabled":false}]
    );
    try testing.expectEqual(@as(usize, 2), kvs.len);
    try testing.expectEqualStrings("h1", kvs[0].id);
    try testing.expectEqualStrings("Accept", kvs[0].key);
    try testing.expect(kvs[0].enabled);
    try testing.expect(!kvs[1].enabled);
}

test "parse_kvs synthesizes ids and tolerates empty/null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 0), (try parse_kvs(a, "")).len);
    try testing.expectEqual(@as(usize, 0), (try parse_kvs(a, "null")).len);
    const kvs = try parse_kvs(a, "[{\"key\":\"K\",\"value\":\"V\",\"enabled\":true}]");
    try testing.expectEqualStrings("kv0", kvs[0].id);
}

test "body/auth JSON parses into the mapped kinds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = parse_json(a, JBody, "{\"kind\":\"json\",\"raw_text\":\"{}\",\"form_entries\":[]}").?;
    try testing.expectEqual(model.Body.Kind.json, std.meta.stringToEnum(model.Body.Kind, body.kind).?);
    const auth = parse_json(a, JAuth, "{\"kind\":\"bearer\",\"bearer_token\":\"t0k\"}").?;
    try testing.expectEqualStrings("t0k", auth.bearer_token);
}

test "decrypt_secret round-trips XChaCha20-Poly1305 with AAD=id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const master: [32]u8 = @splat(7);
    const id = "var-1";
    const plain = "s3cr3t-value";
    const nonce: [24]u8 = @splat(3);
    const blob = try a.alloc(u8, 24 + plain.len + 16);
    @memcpy(blob[0..24], &nonce);
    var tag: [16]u8 = undefined;
    XChaCha.encrypt(blob[24 .. 24 + plain.len], &tag, plain, id, nonce, master);
    @memcpy(blob[24 + plain.len ..], &tag);
    try testing.expectEqualStrings(plain, decrypt_secret(a, blob, id, master).?);
    try testing.expect(decrypt_secret(a, blob, "wrong-aad", master) == null);
}

test "a folder that is its own parent stops at the depth limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var folders: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(OrdFolder)) = .empty;
    var reqs: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(OrdReq)) = .empty;
    try push(a, OrdFolder, &folders, "fld-x", .{ .sort = 0, .id = "fld-x", .name = "x" });
    try testing.expectError(error.BadPage, build_folders(a, "fld-x", &folders, &reqs, 0));
}

test "a Dover Legacy variant comes with its environments and its own values, and stays with its workspace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ws = "019e2eef-fcd1-741e-b5d8-32857f9ec584"; // a Legacy id is a UUID
    const col_id = "019e2eef-fcd1-741e-b5d8-000000000c01";
    const env_id = "019e2eef-fcd1-741e-b5d8-000000000e01";
    const var_id = "019e2eef-fcd1-741e-b5d8-000000000a01";
    var ws_of: std.StringHashMapUnmanaged([]const u8) = .empty;
    try ws_of.put(a, ws, ws);
    try ws_of.put(a, col_id, ws);
    try ws_of.put(a, env_id, ws);
    try ws_of.put(a, "other-collection", "other-workspace");

    const vt_cols = [_][]const u8{
        "id",
        "scope_type",
        "scope_id",
        "name",
        "sort_order",
    };
    var vt_rows = [_]sqlite.Row{
        .{ .cols = try a.dupe(sqlite.Value, &.{
            .{ .text = var_id },
            .{ .text = "collection" },
            .{ .text = col_id },
            .{ .text = "ITP" },
            .{ .int = 0 },
        }) },
        .{ .cols = try a.dupe(sqlite.Value, &.{
            .{ .text = "elsewhere" },
            .{ .text = "collection" },
            .{ .text = "other-collection" },
            .{ .text = "TEST" },
            .{ .int = 1 },
        }) },
        .{ .cols = try a.dupe(sqlite.Value, &.{
            .{ .text = "019e2eef-fcd1-741e-b5d8-000000000a02" },
            .{ .text = "workspace" },
            .{ .text = ws },
            .{ .text = "WS" },
            .{ .int = 2 },
        }) },
    };
    const ve_cols = [_][]const u8{ "variant_id", "environment_id" };
    try ws_of.put(a, "other-environment", "other-workspace");
    var ve_rows = [_]sqlite.Row{
        .{ .cols = try a.dupe(sqlite.Value, &.{ .{ .text = var_id }, .{ .text = env_id } }) },
        // Another workspace's environment never binds here.
        .{ .cols = try a.dupe(sqlite.Value, &.{
            .{ .text = var_id },
            .{ .text = "other-environment" },
        }) },
    };
    const vt: Table = .{ .rows = &vt_rows, .cols = &vt_cols };
    const ve: Table = .{ .rows = &ve_rows, .cols = &ve_cols };

    const got = try read_variants(a, &vt, &ve, ws, ws_of);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings(var_id, got[0].id);
    try testing.expectEqualStrings("ITP", got[0].name);
    try testing.expectEqual(model.Scope.collection, got[0].scope_type);
    try testing.expectEqualStrings(col_id, got[0].scope_id);
    try testing.expectEqual(@as(usize, 1), got[0].environment_ids.len);
    try testing.expectEqualStrings(env_id, got[0].environment_ids[0]);

    // A value written for that variant keeps the link, so it applies only when ITP is picked.
    const v_cols = [_][]const u8{
        "id",
        "scope_type",
        "scope_id",
        "variant_id",
        "name",
        "value_plain",
        "is_secret",
        "enabled",
        "sort_order",
    };
    var v_rows = [_]sqlite.Row{
        .{ .cols = try a.dupe(sqlite.Value, &.{
            .{ .text = "019e2eef-fcd1-741e-b5d8-000000000b01" },
            .{ .text = "collection" },
            .{ .text = col_id },
            .{ .text = var_id },
            .{ .text = "HOST" },
            .{ .text = "https://itp.example" },
            .{ .int = 0 },
            .{ .int = 1 },
            .{ .int = 0 },
        }) },
        .{ .cols = try a.dupe(sqlite.Value, &.{
            .{ .text = "019e2eef-fcd1-741e-b5d8-000000000b02" },
            .{ .text = "collection" },
            .{ .text = col_id },
            .null,
            .{ .text = "HOST" },
            .{ .text = "https://default.example" },
            .{ .int = 0 },
            .{ .int = 1 },
            .{ .int = 1 },
        }) },
    };
    const vars: Table = .{ .rows = &v_rows, .cols = &v_cols };
    const vals = try read_variables(a, &vars, @splat(0), ws, ws_of);
    try testing.expectEqual(@as(usize, 2), vals.len);
    try testing.expectEqualStrings(var_id, vals[0].variant_id);
    try testing.expectEqualStrings("https://itp.example", vals[0].value);
    try testing.expectEqualStrings("", vals[1].variant_id); // the collection's defaults

    // A value for a variant that didn't come over (the workspace one) is left behind with it.
    const orphan: model.Variable = .{
        .id = "x",
        .scope_type = .workspace,
        .variant_id = "019e2eef-fcd1-741e-b5d8-000000000a02",
        .key = "K",
        .value = "v",
    };
    const kept = try drop_orphans(a, &.{ vals[0], vals[1], orphan }, got);
    try testing.expectEqual(@as(usize, 2), kept.len);
}
