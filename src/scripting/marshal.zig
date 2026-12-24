// Builds the JSON blobs the prelude parses into dover.request/response/variables/environment/
// cookies. Pure string building against a caller arena; no engine dependency.

const std = @import("std");
const types = @import("types.zig");
const KV = types.KV;

const Buf = std.ArrayListUnmanaged(u8);

fn str(buf: *Buf, a: std.mem.Allocator, s: []const u8) void {
    buf.append(a, '"') catch return;
    for (s) |c| switch (c) {
        '"' => buf.appendSlice(a, "\\\"") catch return,
        '\\' => buf.appendSlice(a, "\\\\") catch return,
        '\n' => buf.appendSlice(a, "\\n") catch return,
        '\r' => buf.appendSlice(a, "\\r") catch return,
        '\t' => buf.appendSlice(a, "\\t") catch return,
        0...8, 11, 12, 14...31 => {
            var tmp: [8]u8 = undefined;
            buf.appendSlice(a, std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{c}) catch return) catch return;
        },
        else => buf.append(a, c) catch return,
    };
    buf.append(a, '"') catch return;
}

fn int(buf: *Buf, a: std.mem.Allocator, n: i64) void {
    var tmp: [24]u8 = undefined;
    buf.appendSlice(a, std.fmt.bufPrint(&tmp, "{d}", .{n}) catch return) catch return;
}

fn kv_array(buf: *Buf, a: std.mem.Allocator, kvs: []const KV) void {
    buf.append(a, '[') catch return;
    for (kvs, 0..) |h, i| {
        if (i > 0) buf.append(a, ',') catch return;
        buf.appendSlice(a, "{\"key\":") catch return;
        str(buf, a, h.key);
        buf.appendSlice(a, ",\"value\":") catch return;
        str(buf, a, h.value);
        buf.append(a, '}') catch return;
    }
    buf.append(a, ']') catch return;
}

pub fn request(a: std.mem.Allocator, req: types.ReqData) []const u8 {
    var buf: Buf = .empty;
    buf.appendSlice(a, "{\"url\":") catch return "{}";
    str(&buf, a, req.url);
    buf.appendSlice(a, ",\"method\":") catch return "{}";
    str(&buf, a, req.method);
    buf.appendSlice(a, ",\"headers\":") catch return "{}";
    kv_array(&buf, a, req.headers);
    buf.appendSlice(a, ",\"body\":{\"raw\":") catch return "{}";
    str(&buf, a, req.body_raw);
    buf.appendSlice(a, ",\"kind\":") catch return "{}";
    str(&buf, a, req.body_kind);
    buf.appendSlice(a, "}}") catch return "{}";
    return buf.items;
}

pub fn response(a: std.mem.Allocator, resp: types.RespData) []const u8 {
    var buf: Buf = .empty;
    buf.appendSlice(a, "{\"code\":") catch return "{}";
    int(&buf, a, resp.code);
    buf.appendSlice(a, ",\"statusText\":") catch return "{}";
    str(&buf, a, resp.status_text);
    buf.appendSlice(a, ",\"responseTime\":") catch return "{}";
    int(&buf, a, resp.duration_ms);
    buf.appendSlice(a, ",\"size\":") catch return "{}";
    int(&buf, a, @intCast(resp.size));
    buf.appendSlice(a, ",\"headers\":") catch return "{}";
    kv_array(&buf, a, resp.headers);
    buf.appendSlice(a, ",\"body\":") catch return "{}";
    str(&buf, a, resp.body);
    buf.append(a, '}') catch return "{}";
    return buf.items;
}

// {"NAME":"value",...}: variables/environment as a plain map for get/has/toObject.
pub fn var_map(a: std.mem.Allocator, vars: []const types.VarData) []const u8 {
    var buf: Buf = .empty;
    buf.append(a, '{') catch return "{}";
    for (vars, 0..) |v, i| {
        if (i > 0) buf.append(a, ',') catch return "{}";
        str(&buf, a, v.name);
        buf.append(a, ':') catch return "{}";
        str(&buf, a, v.value);
    }
    buf.append(a, '}') catch return "{}";
    return buf.items;
}

// Parse `JSON.stringify(dover.__rq)` back into a ReqData (the pre-script's mutated request).
// Everything borrows `a` (parseFromSliceLeaky arena). Returns null on malformed input.
pub fn parse_request(a: std.mem.Allocator, json: []const u8) ?types.ReqData {
    const Shape = struct {
        url: []const u8 = "",
        method: []const u8 = "GET",
        headers: []const KV = &.{},
        body: struct { raw: []const u8 = "", kind: []const u8 = "" } = .{},
    };
    // alloc_always: copy every string into `a` so the result outlives the borrowed `json`
    // (which aliases the talas heap, freed when the engine deinits).
    const v = std.json.parseFromSliceLeaky(Shape, a, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    return .{ .url = v.url, .method = v.method, .headers = v.headers, .body_raw = v.body.raw, .body_kind = v.body.kind };
}

// [{"name":..,"value":..,"domain":..,"path":..}]: the jar snapshot for get/getAll.
pub fn cookies(a: std.mem.Allocator, jar: []const types.CookieIn) []const u8 {
    var buf: Buf = .empty;
    buf.append(a, '[') catch return "[]";
    for (jar, 0..) |c, i| {
        if (i > 0) buf.append(a, ',') catch return "[]";
        buf.appendSlice(a, "{\"name\":") catch return "[]";
        str(&buf, a, c.name);
        buf.appendSlice(a, ",\"value\":") catch return "[]";
        str(&buf, a, c.value);
        buf.appendSlice(a, ",\"domain\":") catch return "[]";
        str(&buf, a, c.domain);
        buf.appendSlice(a, ",\"path\":") catch return "[]";
        str(&buf, a, c.path);
        buf.append(a, '}') catch return "[]";
    }
    buf.append(a, ']') catch return "[]";
    return buf.items;
}
