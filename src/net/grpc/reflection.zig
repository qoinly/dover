const std = @import("std");
const wire = @import("../protobuf/wire.zig");
const schema = @import("../protobuf/schema.zig");
const descriptor = @import("../protobuf/descriptor.zig");
const transport = @import("../http/conn.zig");
const grpc = @import("grpc.zig");

// gRPC Server Reflection client (https://github.com/grpc/grpc/blob/master/doc/server-reflection.md).
// ServerReflectionInfo is a bidi-streaming RPC: the client sends ServerReflectionRequests and the
// server answers with ServerReflectionResponses carrying serialized FileDescriptorProtos. We use it
// to build a `schema.Schema` for a server that exposes reflection, so no local .proto is needed:
//   1) list_services, for the service names
//   2) file_containing_symbol(service) for each, for the descriptors defining it and their deps
// The descriptors are deduped by file name and merged. Each phase is its own short bidi call (send the
// request, half-close, collect the responses), reusing the streaming transport in grpc.zig.

pub const v1_path = "/grpc.reflection.v1.ServerReflection/ServerReflectionInfo";
pub const v1alpha_path = "/grpc.reflection.v1alpha.ServerReflection/ServerReflectionInfo";

// How to open a fresh connection to the reflection server (each bidi call needs its own stream).
pub const Dialer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    port: u16,
    secure: bool,
    ca: ?transport.Ca,
    dopts: transport.DialOpts,

    fn open(self: Dialer) !*transport.Session {
        var timings: transport.Timings = .{};
        return transport.dial(self.gpa, self.io, self.host, self.port, self.secure, self.ca, self.dopts, &timings);
    }
    fn authority(self: Dialer, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}:{d}", .{ self.host, self.port });
    }
    fn scheme(self: Dialer) []const u8 {
        return if (self.secure) "https" else "http";
    }
};

// Fetch the server's schema via reflection. `arena` owns the returned schema.
pub fn fetch(arena: std.mem.Allocator, d: Dialer) !schema.Schema {
    const set = try fetch_set(arena, d);
    return descriptor.decode_set(arena, set);
}

// Fetch the raw descriptors and encode them as a FileDescriptorSet (repeated FileDescriptorProto
// file = 1), the standard container `protoc -o` produces. Cache this to disk and it loads back
// through the same path as a .proto file. Deduped by file name so shared dependencies appear once.
pub fn fetch_set(arena: std.mem.Allocator, d: Dialer) ![]const u8 {
    const services = try list_services(arena, d);
    if (services.len == 0) return error.ReflectionNoServices;

    // Ask for the file containing each service symbol; the server returns that file plus its
    // transitive dependencies, so one request per service covers everything.
    var reqs: std.ArrayList([]const u8) = .empty;
    for (services) |svc| try reqs.append(arena, try encode_request(arena, 4, svc)); // file_containing_symbol
    const responses = try round_trip(arena, d, reqs.items);

    var seen: std.ArrayList([]const u8) = .empty; // (file name) already added
    var set: std.ArrayList(u8) = .empty;
    const sw: wire.Writer = .{ .out = &set, .a = arena };
    for (responses) |resp| {
        var fdps: std.ArrayList([]const u8) = .empty;
        try collect_file_descriptors(arena, resp, &fdps);
        for (fdps.items) |fdp| {
            const name = file_name(fdp);
            if (contains(seen.items, name)) continue;
            try seen.append(arena, name);
            try sw.bytes_field(1, fdp); // FileDescriptorSet.file
        }
    }
    if (set.items.len == 0) return error.ReflectionNoDescriptors;
    return set.items;
}

// The FileDescriptorProto.name (field 1) without fully decoding it: enough to dedupe files.
fn file_name(fdp: []const u8) []const u8 {
    var r: wire.Reader = .{ .buf = fdp };
    while (!r.eof()) {
        const t = r.tag() catch return "";
        if (t.field == 1 and t.wire == .len) return r.bytes() catch "";
        r.skip(t.wire) catch return "";
    }
    return "";
}

fn list_services(arena: std.mem.Allocator, d: Dialer) ![]const []const u8 {
    const req = try encode_request(arena, 7, ""); // list_services (value ignored)
    const responses = try round_trip(arena, d, &.{req});
    var out: std.ArrayList([]const u8) = .empty;
    for (responses) |resp| try collect_services(arena, resp, &out);
    return out.items;
}

// One reflection exchange: dial, open the bidi stream, send every request, half-close, and collect the
// raw ServerReflectionResponse messages. Tries the v1 path, falling back to v1alpha if unimplemented.
fn round_trip(arena: std.mem.Allocator, d: Dialer, reqs: []const []const u8) ![]const []const u8 {
    return exchange(arena, d, v1_path, reqs) catch |e| switch (e) {
        error.ReflectionUnimplemented => exchange(arena, d, v1alpha_path, reqs),
        else => e,
    };
}

fn exchange(arena: std.mem.Allocator, d: Dialer, path: []const u8, reqs: []const []const u8) ![]const []const u8 {
    const s = try d.open();
    defer s.close(d.gpa);
    // The next call dials a fresh socket: a deadline firing after this one closed must not
    // shut down whatever fd number gets reused.
    defer if (d.dopts.cancel) |c| c.disarm();
    var coll: Collector = .{ .a = arena };
    var call = try grpc.bidi_open(d.gpa, arena, s, try d.authority(arena), d.scheme(), path, &.{}, &coll, Collector.on_msg);
    for (reqs) |req| grpc.bidi_send(&call, req) catch |e| {
        _ = grpc.bidi_close(&call, true) catch {}; // joins the reader and frees the call
        return e;
    };
    const st = try grpc.bidi_close(&call, false);
    if (st.code == grpc.code.unimplemented) return error.ReflectionUnimplemented;
    if (st.code != grpc.code.ok) return error.ReflectionFailed;
    return coll.responses.items;
}

// Collects raw ServerReflectionResponse message bytes as they arrive on the reader thread. `a` is the
// reader's arena (same one bidi_open drains into), so appending here is single-threaded and safe.
const Collector = struct {
    a: std.mem.Allocator,
    responses: std.ArrayList([]const u8) = .empty,
    fn on_msg(ctx: *anyopaque, payload: []const u8) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        const owned = self.a.dupe(u8, payload) catch return;
        self.responses.append(self.a, owned) catch {};
    }
};

// ServerReflectionRequest { <field> : string }  (field 7 list_services, 4 file_containing_symbol, ...)
fn encode_request(a: std.mem.Allocator, field: u32, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const w: wire.Writer = .{ .out = &out, .a = a };
    try w.bytes_field(field, value);
    return out.items;
}

// From a ServerReflectionResponse, append service names of a list_services_response (field 6).
fn collect_services(a: std.mem.Allocator, resp: []const u8, out: *std.ArrayList([]const u8)) !void {
    var r: wire.Reader = .{ .buf = resp };
    while (!r.eof()) {
        const t = try r.tag();
        if (t.field == 6 and t.wire == .len) { // list_services_response: ListServiceResponse
            var lr: wire.Reader = .{ .buf = try r.bytes() };
            while (!lr.eof()) {
                const lt = try lr.tag();
                if (lt.field == 1 and lt.wire == .len) { // service: ServiceResponse
                    var sr: wire.Reader = .{ .buf = try lr.bytes() };
                    while (!sr.eof()) {
                        const st = try sr.tag();
                        if (st.field == 1 and st.wire == .len) {
                            try out.append(a, try a.dupe(u8, try sr.bytes())); // name
                        } else try sr.skip(st.wire);
                    }
                } else try lr.skip(lt.wire);
            }
        } else if (t.field == 7 and t.wire == .len) { // error_response
            return error_from(try r.bytes());
        } else try r.skip(t.wire);
    }
}

// From a ServerReflectionResponse, append each serialized FileDescriptorProto of a
// file_descriptor_response (field 4). An error_response (field 7) is surfaced as an error.
fn collect_file_descriptors(a: std.mem.Allocator, resp: []const u8, out: *std.ArrayList([]const u8)) !void {
    var r: wire.Reader = .{ .buf = resp };
    while (!r.eof()) {
        const t = try r.tag();
        if (t.field == 4 and t.wire == .len) { // file_descriptor_response: FileDescriptorResponse
            var fr: wire.Reader = .{ .buf = try r.bytes() };
            while (!fr.eof()) {
                const ft = try fr.tag();
                if (ft.field == 1 and ft.wire == .len) { // file_descriptor_proto (repeated bytes)
                    try out.append(a, try a.dupe(u8, try fr.bytes()));
                } else try fr.skip(ft.wire);
            }
        } else if (t.field == 7 and t.wire == .len) {
            return error_from(try r.bytes());
        } else try r.skip(t.wire);
    }
}

fn error_from(bytes: []const u8) anyerror {
    _ = bytes;
    return error.ReflectionErrorResponse;
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

const testing = std.testing;

// Live end-to-end: fetch the schema from the local reflection server (skips if it isn't up on :8480).
test "reflection: fetch schema from a live reflection server" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var timings: transport.Timings = .{};
    const probe = transport.dial(testing.allocator, io, "127.0.0.1", 8480, false, null, .{}, &timings) catch return error.SkipZigTest;
    probe.close(testing.allocator);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const d: Dialer = .{ .gpa = testing.allocator, .io = io, .host = "127.0.0.1", .port = 8480, .secure = false, .ca = null, .dopts = .{} };
    const s = try fetch(a, d);
    var echo: ?schema.Service = null;
    for (s.services) |svc| if (std.mem.eql(u8, svc.name, "Echo")) {
        echo = svc;
    };
    try testing.expect(echo != null);
    try testing.expectEqual(@as(usize, 4), echo.?.methods.len);
    try testing.expect(s.find_message("EchoRequest") != null);
    try testing.expect(s.find_message("EchoReply") != null);
}

test "reflection: parse a list_services_response" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Build ServerReflectionResponse { list_services_response { service { name="dover.Echo" }
    //                                                            service { name="grpc.X" } } }
    var svc1: std.ArrayList(u8) = .empty;
    try (wire.Writer{ .out = &svc1, .a = a }).bytes_field(1, "dover.Echo");
    var svc2: std.ArrayList(u8) = .empty;
    try (wire.Writer{ .out = &svc2, .a = a }).bytes_field(1, "grpc.X");
    var lsr: std.ArrayList(u8) = .empty;
    const lw: wire.Writer = .{ .out = &lsr, .a = a };
    try lw.bytes_field(1, svc1.items);
    try lw.bytes_field(1, svc2.items);
    var resp: std.ArrayList(u8) = .empty;
    try (wire.Writer{ .out = &resp, .a = a }).bytes_field(6, lsr.items);

    var out: std.ArrayList([]const u8) = .empty;
    try collect_services(a, resp.items, &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqualStrings("dover.Echo", out.items[0]);
    try testing.expectEqualStrings("grpc.X", out.items[1]);
}

test "reflection: extract file_descriptor_proto bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var fdr: std.ArrayList(u8) = .empty;
    const fw: wire.Writer = .{ .out = &fdr, .a = a };
    try fw.bytes_field(1, "descriptorA");
    try fw.bytes_field(1, "descriptorB");
    var resp: std.ArrayList(u8) = .empty;
    try (wire.Writer{ .out = &resp, .a = a }).bytes_field(4, fdr.items);

    var out: std.ArrayList([]const u8) = .empty;
    try collect_file_descriptors(a, resp.items, &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqualStrings("descriptorA", out.items[0]);
    try testing.expectEqualStrings("descriptorB", out.items[1]);
}
