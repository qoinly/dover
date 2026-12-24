const std = @import("std");
const http = @import("http/http.zig");
const build = @import("http/builder.zig");
const conn = @import("http/conn.zig");
const cookies = @import("http/cookies.zig");
const sse = @import("sse.zig");
const Sys = @import("../platform/sys.zig").Sys;

pub const Header = build.Header;
pub const Response = struct { status: u16, body: []const u8 };

// A one-shot HTTP(S) request: status + response body duped into `a`, or null on a transport error
// or a body over max_len. The cookie jar and client-cert store are not involved. Blocking, so run
// it off the UI thread.
pub fn request(sys: Sys, a: std.mem.Allocator, method: std.http.Method, url: []const u8, headers: []const Header, body: []const u8, max_len: usize) ?Response {
    const built: build.BuiltRequest = .{ .method = method, .url = url, .headers = headers, .body = body };
    const opts: http.Options = .{ .timeout_ms = 30_000 };
    var cancel: conn.Cancel = .{};
    var jar: cookies.Jar = .{ .enabled = false };
    const rec = http.run(sys, built, opts, &cancel, &jar, a) catch return null;
    if (rec.body_text.len > max_len) return null;
    return .{ .status = rec.status_code, .body = rec.body_text };
}

// A one-shot GET returning the 2xx body only (or null); a thin wrapper over request().
pub fn get(sys: Sys, a: std.mem.Allocator, url: []const u8, max_len: usize) ?[]const u8 {
    const r = request(sys, a, .GET, url, &.{}, "", max_len) orelse return null;
    if (r.status < 200 or r.status >= 300) return null;
    return r.body;
}

// A live Server-Sent Events subscription: a background worker feeds `stream` as events arrive off a
// long-lived connection; the caller polls it (snapshot/phase) and calls `close()` when done. No
// cookie jar or client-cert store is involved. The subscription owns copies of the url/headers.
pub const Sub = struct {
    stream: *sse.SseStream,
    worker: std.Thread,
    gpa: std.mem.Allocator,

    pub fn phase(self: *Sub) sse.SseStream.Phase {
        return self.stream.get_phase();
    }
    // Monotonic count of events received so far (a cheap "did anything new arrive" signal).
    pub fn events_received(self: *Sub) usize {
        return self.stream.total_received();
    }
    // Copy the most recent event's data into `out`, returning its length (0 if none).
    pub fn last_data(self: *Sub, out: []u8) usize {
        return self.stream.last_data(out);
    }
    pub fn status(self: *Sub) u16 {
        return self.stream.status_code;
    }
    pub fn retry_after_s(self: *Sub) ?u32 {
        return self.stream.retry_after_s();
    }
    // Copy the events received so far into `a`.
    pub fn snapshot(self: *Sub, a: std.mem.Allocator) sse.SseStream.Snapshot {
        return self.stream.snapshot(a);
    }
    // Stop the worker, wait for it to exit, and free everything (including this handle).
    pub fn close(self: *Sub) void {
        self.stream.stop();
        self.worker.join();
        self.stream.destroy();
        self.gpa.destroy(self);
    }
};

fn sub_worker(sys: Sys, stream: *sse.SseStream, url: []const u8, headers: []const Header) void {
    var jar: cookies.Jar = .{ .enabled = false };
    const built: build.BuiltRequest = .{ .method = .GET, .url = url, .headers = headers, .body = "" };
    http.stream_sse(sys, built, .{}, &stream.cancel, &jar, stream);
}

// Open a long-lived SSE stream to `url` (with optional request headers). Returns a handle the
// caller polls for events and phase, then close()s; null on setup failure. Spawns one worker
// thread that lives until close(). Blocking work happens on that thread, not the caller's.
pub fn subscribe(sys: Sys, url: []const u8, headers: []const Header) ?*Sub {
    const gpa = sys.gpa;
    const stream = sse.SseStream.create(gpa) catch return null;
    const a = stream.arena.allocator(); // url/headers copies must outlive the caller, not the worker
    const url_copy = a.dupe(u8, url) catch return kill(stream);
    const hcopy = a.alloc(Header, headers.len) catch return kill(stream);
    for (headers, 0..) |h, i| {
        hcopy[i] = .{
            .name = a.dupe(u8, h.name) catch return kill(stream),
            .value = a.dupe(u8, h.value) catch return kill(stream),
        };
    }
    const sub = gpa.create(Sub) catch return kill(stream);
    sub.* = .{ .stream = stream, .worker = undefined, .gpa = gpa };
    sub.worker = std.Thread.spawn(.{}, sub_worker, .{ sys, stream, url_copy, hcopy }) catch {
        gpa.destroy(sub);
        return kill(stream);
    };
    return sub;
}

fn kill(stream: *sse.SseStream) ?*Sub {
    stream.destroy();
    return null;
}
