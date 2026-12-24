// A headless gRPC unary call: JSON message to protobuf, over h2c or h2 with TLS, reply decoded back
// to JSON in a ResponseRecord like the HTTP path's. The headless twin of send.zig's unary path, with
// no GUI imports so it links into the dov CLI.

const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const model = @import("../model/root.zig");
const conn = @import("../net/http/conn.zig");
const http = @import("../net/http/http.zig");
const grpc = @import("../net/grpc/grpc.zig");
const http2 = @import("../net/http2/conn.zig");
const load = @import("../net/protobuf/load.zig");
const schema = @import("../net/protobuf/schema.zig");
const dynamic = @import("../net/protobuf/dynamic.zig");
const hpack = @import("../net/http2/hpack.zig");

const RR = model.ResponseRecord;

// The resolved inputs for one unary call (snapshotted from the request; strings live in the caller's
// arena for the duration of the call).
pub const GrpcJob = struct {
    proto_src: []const u8,
    proto_path: []const u8, // picks the codec (.fdset descriptor set vs .proto text)
    service: []const u8,
    method: []const u8,
    message: []const u8,
    host: []const u8,
    port: u16,
    secure: bool,
    metadata: []const model.KeyValueEntry, // extra request metadata (wire = HTTP/2 headers)
    auth: model.Auth, // becomes the `authorization` metadata header
    verify: bool, // verify the server cert on TLS (grpcs://); false skips (self-signed)
    client_auth: ?conn.ClientAuth = null, // mutual-TLS client cert; null = none
};

pub fn unary(sys: Sys, a: std.mem.Allocator, job: GrpcJob) !*RR {
    const sch = load.parse(a, job.proto_path, job.proto_src) catch return error.BadProto;
    const svc = find_service(&sch, job.service) orelse return error.UnknownService;
    var method: ?schema.Method = null;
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
    const ca: ?conn.Ca = if (job.secure and job.verify) http.ensure_ca(sys.gpa, io) catch null else null;
    const dopts: conn.DialOpts = .{ .verify = job.verify, .client_auth = job.client_auth, .alpn = if (job.secure) &.{"h2"} else &.{} };
    const s = try conn.dial(sys.gpa, io, job.host, job.port, job.secure, ca, dopts, &timings);
    defer s.close(sys.gpa);

    const path = try svc.path(a, m.name);
    const authority = try std.fmt.allocPrint(a, "{s}:{d}", .{ job.host, job.port });
    const resp = try grpc.unary(sys.gpa, a, s, authority, if (job.secure) "https" else "http", path, msg_buf.items, try grpc_metadata(a, job));

    const resp_json = dynamic.decode(a, &sch, out_msg, resp.message) catch std.json.Value.null;
    const body_text = std.json.Stringify.valueAlloc(a, resp_json, .{ .whitespace = .indent_2 }) catch "";
    const total_ns: u64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds - begin);
    const dur: u32 = @intCast(@divTrunc(total_ns, std.time.ns_per_ms));

    const rec = try a.create(RR);
    rec.* = .{
        .status_code = if (resp.status.code == 0) 200 else 500,
        .status_text = try grpc_status_label(a, resp.status.code, resp.status.message),
        .duration_ms = dur,
        .size_bytes = resp.message.len,
        .body_text = body_text,
        .body_format = "JSON", // protobuf decoded to JSON, though the wire type is application/grpc
        .headers = try grpc_headers(a, resp.headers, resp.trailers),
        // Only the connection phases are measured separately; the h2 invoke falls into Processing.
        .timings = .{ .dns_ns = timings.dns_ns, .tcp_ns = timings.tcp_ns, .tls_ns = timings.tls_ns, .total_ns = total_ns },
    };
    return rec;
}

fn find_service(sch: *const schema.Schema, name: []const u8) ?*const schema.Service {
    for (sch.services) |*s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

// The request metadata as gRPC/HTTP-2 header fields: auth (as `authorization`) then the user's rows,
// names lower-cased (HTTP/2 requires it).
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
    for (job.metadata) |md| {
        if (!md.enabled or md.key.len == 0) continue;
        const name = try a.alloc(u8, md.key.len);
        for (md.key, 0..) |c, i| name[i] = std.ascii.toLower(c);
        try fields.append(a, .{ .name = name, .value = md.value });
    }
    return fields.toOwnedSlice(a);
}

fn grpc_headers(a: std.mem.Allocator, hs: []const http2.Header, ts: []const http2.Header) ![]const RR.Header {
    var list: std.ArrayList(RR.Header) = .empty;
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

// host:port from the server address (stripping scheme + path). No scheme / grpc:// / http:// are
// plaintext h2c; https:// or grpcs:// use TLS.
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
