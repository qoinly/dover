const std = @import("std");
const zigui = @import("zigui");
const rr = @import("../model/ResponseRecord.zig"); // for Header; imported directly to avoid a barrel cycle
const conn = @import("http/conn.zig");

// Server-Sent Events (text/event-stream) parsing per the WHATWG spec. `Parser` is fed raw body
// bytes as they arrive off the socket and emits complete events; it carries partial lines and a
// half-built event across feeds, so any chunk boundary is fine. Pure and synchronous: the live
// concurrency (SseStream) is layered on top.

// The live event buffer shared between the send worker (which appends as events arrive) and the UI
// (which snapshots it each frame). Everything mutable is under `mu`. Event strings are copied
// into `events_arena`, which is compacted once the events that dropped past CAP hold more bytes
// than the kept ones, so a stream left open for hours keeps its memory bounded; readers get
// copies (snapshot, event_by_seq) for that reason. Everything else lives in `arena`.
pub const SseStream = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    mu: std.atomic.Mutex = .unlocked, // brief spinlock (append / snapshot only), like conn.Cancel
    events: std.ArrayList(Event) = .empty, // guarded by mu
    events_arena: std.heap.ArenaAllocator, // the kept events' strings (guarded by mu)
    live_bytes: usize = 0, // string bytes of the kept events (guarded by mu)
    dead_bytes: usize = 0, // string bytes of dropped events still in events_arena (guarded by mu)
    dropped: usize = 0, // events evicted past CAP (guarded by mu)
    total: usize = 0, // events ever received (guarded by mu)
    // Outgoing queue for client/bidi-streaming: the UI pushes request messages (raw text) and
    // eventually half-closes; the send loop drains them. Strings live in `arena`; guarded by mu.
    outbox: std.ArrayList([]const u8) = .empty,
    out_head: usize = 0, // next unsent index
    send_closed: bool = false, // user clicked Done: drain the outbox, then half-close the stream
    interactive: bool = false, // client/bidi streaming: the request side stays open for more messages
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.connecting)),
    // The response head, set once before streaming.
    status_code: u16 = 0,
    status_text: []const u8 = "",
    headers: []const rr.Header = &.{},
    started_ms: i64 = 0,
    err: []const u8 = "", // set with phase=failed
    cancel: conn.Cancel = .{}, // Stop / tab-close shuts the socket to end the worker
    alive: std.atomic.Value(bool) = .init(true), // false once the worker has fully exited (safe to destroy)

    pub const Phase = enum(u8) { connecting, streaming, done, failed };

    // The answer's Retry-After, when it is a number of seconds (an HTTP date reads as none). Read
    // it once the stream is done or failed: the head is set before the phase moves on.
    pub fn retry_after_s(self: *const SseStream) ?u32 {
        std.debug.assert(self.headers.len < 1 << 16);
        for (self.headers) |h| {
            if (!std.ascii.eqlIgnoreCase(h.key, "retry-after")) continue;
            const v = std.mem.trim(u8, h.value, " \t");
            return std.fmt.parseInt(u32, v, 10) catch null;
        }
        return null;
    }
    pub const CAP = 2000; // retained events; older ones drop off the front (tail is what matters)
    // Dropped bytes below this are left alone: compacting a small arena costs more than it frees.
    pub const COMPACT_MIN = 256 * 1024;

    pub fn create(gpa: std.mem.Allocator) !*SseStream {
        const s = try gpa.create(SseStream);
        s.* = .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .events_arena = std.heap.ArenaAllocator.init(gpa),
        };
        return s;
    }
    pub fn destroy(self: *SseStream) void {
        const gpa = self.gpa;
        self.events.deinit(self.arena.allocator());
        self.outbox.deinit(self.arena.allocator());
        self.events_arena.deinit();
        self.arena.deinit();
        gpa.destroy(self);
    }
    fn lock(self: *SseStream) void {
        while (!self.mu.tryLock()) std.atomic.spinLoopHint();
    }
    fn unlock(self: *SseStream) void {
        self.mu.unlock();
    }
    pub fn get_phase(self: *SseStream) Phase {
        return @fromBackingInt(@intCast(self.phase.load(.acquire)));
    }
    // Events ever received (monotonic). A cheap change signal for a poller that only cares that
    // something new arrived, not what.
    pub fn total_received(self: *SseStream) usize {
        self.lock();
        defer self.unlock();
        return self.total;
    }
    // Copy the most recent event's data into `out`, returning its length (0 if none). A cheap read of
    // the latest payload without allocating a snapshot.
    pub fn last_data(self: *SseStream, out: []u8) usize {
        self.lock();
        defer self.unlock();
        if (self.events.items.len == 0) return 0;
        const d = self.events.items[self.events.items.len - 1].data;
        const n = @min(d.len, out.len);
        @memcpy(out[0..n], d[0..n]);
        return n;
    }
    // Every move draws a frame: a stream that ends or fails while nothing draws (a hidden window)
    // must still be seen, by its view and by anything that reconnects it.
    pub fn set_phase(self: *SseStream, p: Phase) void {
        const was = self.phase.swap(@backingInt(p), .acq_rel);
        if (was != @backingInt(p)) zigui.background.nudge();
    }
    fn bytes_of(ev: Event) usize {
        return ev.event.len + ev.data.len + ev.id.len;
    }
    fn copy_event(a: std.mem.Allocator, ev: Event) !Event {
        return copy_capped(a, ev, ev.data.len);
    }
    // The data cut at `data_max` bytes, for a row that shows a line of it.
    fn copy_capped(a: std.mem.Allocator, ev: Event, data_max: usize) !Event {
        var out = ev;
        out.event = try a.dupe(u8, ev.event);
        out.data = try a.dupe(u8, ev.data[0..char_floor(ev.data, data_max)]);
        out.id = try a.dupe(u8, ev.id);
        return out;
    }
    // The largest cut at or below `max` that does not split a UTF-8 sequence.
    fn char_floor(text: []const u8, max: usize) usize {
        if (text.len <= max) return text.len;
        var n = max;
        while (n > 0 and max - n < 3 and (text[n] & 0xC0) == 0x80) n -= 1;
        return n;
    }
    fn append_locked(self: *SseStream, ev: Event) void {
        const owned = copy_event(self.events_arena.allocator(), ev) catch return;
        self.total += 1;
        if (self.events.items.len >= CAP) {
            const old = self.events.orderedRemove(0);
            self.live_bytes -= bytes_of(old);
            self.dead_bytes += bytes_of(old);
            self.dropped += 1;
        }
        self.events.append(self.arena.allocator(), owned) catch {
            self.dead_bytes += bytes_of(owned);
            return;
        };
        self.live_bytes += bytes_of(owned);
        if (self.dead_bytes >= COMPACT_MIN and self.dead_bytes > self.live_bytes) _ = self.compact_locked();
        std.debug.assert(self.dropped + self.events.items.len == self.total);
        zigui.background.nudge(); // a quiet screen draws no frames; draw one so the reader sees it
    }
    // Copy the kept events into a fresh arena and free the old one, dropped events and all. No
    // reader holds a string of the old one: they all get copies, under the lock.
    // The copies go into a side array, swapped in only once all of them are made: a copy that
    // fails leaves every event as it was, in the old arena, and frees only the new one.
    fn compact_locked(self: *SseStream) bool {
        var fresh = std.heap.ArenaAllocator.init(self.gpa);
        const moved = self.gpa.alloc(Event, self.events.items.len) catch {
            fresh.deinit();
            return false;
        };
        defer self.gpa.free(moved);
        for (self.events.items, moved) |e, *m| {
            m.* = copy_event(fresh.allocator(), e) catch {
                fresh.deinit();
                return false;
            };
        }
        @memcpy(self.events.items, moved);
        self.events_arena.deinit();
        self.events_arena = fresh;
        self.dead_bytes = 0;
        return true;
    }
    // Append one event; its strings are copied, so `ev` may point anywhere.
    pub fn push(self: *SseStream, ev: Event) void {
        self.lock();
        defer self.unlock();
        self.append_locked(ev);
    }
    // Append a message whose bytes are copied into the stream's arena first, for a producer (e.g. a
    // gRPC stream) whose decode buffer does not itself live in the arena. `label` is optional (shown
    // as the event type). The dupe happens under the lock so it stays race-free against a UI thread
    // enqueuing outgoing messages (push_out) into the same arena.
    pub fn push_copy(self: *SseStream, label: []const u8, data: []const u8, at_ms: i64) void {
        self.lock();
        defer self.unlock();
        self.append_locked(.{ .event = if (label.len > 0) label else "message", .data = data, .at_ms = at_ms });
    }

    // UI thread: enqueue a client/bidi-streaming request message (copied into the arena, locked).
    pub fn push_out(self: *SseStream, text: []const u8) void {
        self.lock();
        defer self.unlock();
        const owned = self.arena.allocator().dupe(u8, text) catch return;
        self.outbox.append(self.arena.allocator(), owned) catch {};
    }
    // UI thread: half-close after the queue drains (Done).
    pub fn close_out(self: *SseStream) void {
        self.lock();
        defer self.unlock();
        self.send_closed = true;
    }
    // Send loop: next queued message, or null if none pending right now (an arena string, do not free).
    pub fn take_out(self: *SseStream) ?[]const u8 {
        self.lock();
        defer self.unlock();
        if (self.out_head < self.outbox.items.len) {
            const m = self.outbox.items[self.out_head];
            self.out_head += 1;
            return m;
        }
        return null;
    }
    // Send loop: true once the user half-closed and everything queued has been taken.
    pub fn out_done(self: *SseStream) bool {
        self.lock();
        defer self.unlock();
        return self.send_closed and self.out_head >= self.outbox.items.len;
    }
    // UI: count of messages sent so far (for the stream header).
    pub fn out_sent(self: *SseStream) usize {
        self.lock();
        defer self.unlock();
        return self.out_head;
    }
    // UI: whether the user has half-closed (the composer becomes read-only).
    pub fn out_closing(self: *SseStream) bool {
        self.lock();
        defer self.unlock();
        return self.send_closed;
    }
    pub fn stop(self: *SseStream) void {
        self.cancel.request();
    }

    pub const Counts = struct { kept: usize, dropped: usize, total: usize };
    // How many events are kept and how many went before them, without copying any: a list
    // that builds only its visible rows asks for those by number (event_by_seq).
    pub fn counts(self: *SseStream) Counts {
        self.lock();
        defer self.unlock();
        std.debug.assert(self.dropped + self.events.items.len == self.total);
        return .{ .kept = self.events.items.len, .dropped = self.dropped, .total = self.total };
    }
    // The seq-th event ever received (1 = the first), copied into `a`, or null once it has
    // dropped off the front. A number keeps naming the same event while older ones drop.
    // `data_max` cuts the data copied (a list row needs a line of it).
    pub fn event_by_seq(self: *SseStream, a: std.mem.Allocator, seq: usize, data_max: usize) ?Event {
        self.lock();
        defer self.unlock();
        if (seq <= self.dropped or seq > self.total) return null;
        const i = seq - 1 - self.dropped;
        std.debug.assert(i < self.events.items.len);
        return copy_capped(a, self.events.items[i], data_max) catch null;
    }
    // When the newest event arrived, or null before the first.
    pub fn last_at_ms(self: *SseStream) ?i64 {
        self.lock();
        defer self.unlock();
        const kept = self.events.items;
        return if (kept.len > 0) kept[kept.len - 1].at_ms else null;
    }

    // `events` are the newest kept ones (all of them, or the tail asked for); `kept` counts all.
    pub const Snapshot = struct { events: []const Event, kept: usize, dropped: usize, total: usize };
    // Copy the kept events, strings and all, into `a` under the lock, so the UI renders from them
    // without holding it, whatever a compaction does meanwhile.
    pub fn snapshot(self: *SseStream, a: std.mem.Allocator) Snapshot {
        const all = std.math.maxInt(usize);
        return self.snapshot_tail(a, CAP, all, all);
    }
    // As snapshot, the newest `max` events only, each one's data cut at `data_max` bytes and the
    // newest one's at `newest_max`: a view copies only what it draws.
    pub fn snapshot_tail(self: *SseStream, a: std.mem.Allocator, max: usize, data_max: usize, newest_max: usize) Snapshot {
        self.lock();
        defer self.unlock();
        const kept = self.events.items;
        const tail = kept[kept.len - @min(kept.len, max) ..];
        const evs = a.alloc(Event, tail.len) catch return .{ .events = &.{}, .kept = kept.len, .dropped = self.dropped, .total = self.total };
        var n: usize = 0;
        for (tail, 0..) |ev, i| {
            const cap = if (i + 1 == tail.len) newest_max else data_max;
            evs[n] = copy_capped(a, ev, cap) catch break;
            n += 1;
        }
        return .{ .events = evs[0..n], .kept = kept.len, .dropped = self.dropped, .total = self.total };
    }
};

pub const Event = struct {
    event: []const u8 = "message", // the `event:` field, defaulting to "message"
    data: []const u8 = "",
    id: []const u8 = "",
    retry: ?u32 = null,
    at_ms: i64 = 0, // stamped by the caller when appended to a stream
};

pub const Parser = struct {
    a: std.mem.Allocator, // owns the carry buffers (an arena)
    out_a: std.mem.Allocator, // owns the emitted events' strings
    pending: std.ArrayList(u8) = .empty, // bytes past the last newline, awaiting the rest of the line
    data: std.ArrayList(u8) = .empty, // the current event's accumulated data lines
    ev_type: std.ArrayList(u8) = .empty, // the current event's `event:` value
    id: std.ArrayList(u8) = .empty, // the current event's `id:` value
    retry: ?u32 = null,
    has_fields: bool = false, // a field (not just a comment) has been seen for the current event

    pub fn init(a: std.mem.Allocator) Parser {
        return .{ .a = a, .out_a = a };
    }
    // Emitted strings in `out_a`, which the reader may reset once it has pushed them (the stream
    // copies them), so a long stream does not grow the carry arena.
    pub fn init_split(a: std.mem.Allocator, out_a: std.mem.Allocator) Parser {
        return .{ .a = a, .out_a = out_a };
    }

    // Parse `chunk`, appending every complete event to `out`.
    pub fn feed(self: *Parser, chunk: []const u8, out: *std.ArrayList(Event)) !void {
        try self.pending.appendSlice(self.a, chunk);
        var start: usize = 0;
        const buf = self.pending.items;
        while (std.mem.indexOfScalarPos(u8, buf, start, '\n')) |nl| {
            var ln = buf[start..nl];
            if (ln.len > 0 and ln[ln.len - 1] == '\r') ln = ln[0 .. ln.len - 1]; // \r\n
            try self.line(ln, out);
            start = nl + 1;
        }
        // keep only the unterminated tail
        if (start > 0) {
            const tail = buf[start..];
            std.mem.copyForwards(u8, self.pending.items[0..tail.len], tail);
            self.pending.shrinkRetainingCapacity(tail.len);
        }
    }

    fn line(self: *Parser, ln: []const u8, out: *std.ArrayList(Event)) !void {
        if (ln.len == 0) return self.dispatch(out); // blank line ends an event
        if (ln[0] == ':') return; // comment (heartbeat)
        const colon = std.mem.indexOfScalar(u8, ln, ':');
        const field = if (colon) |c| ln[0..c] else ln;
        var value = if (colon) |c| ln[c + 1 ..] else "";
        if (value.len > 0 and value[0] == ' ') value = value[1..]; // strip one leading space
        self.has_fields = true;
        if (std.mem.eql(u8, field, "data")) {
            try self.data.appendSlice(self.a, value);
            try self.data.append(self.a, '\n');
        } else if (std.mem.eql(u8, field, "event")) {
            self.ev_type.clearRetainingCapacity();
            try self.ev_type.appendSlice(self.a, value);
        } else if (std.mem.eql(u8, field, "id")) {
            if (std.mem.indexOfScalar(u8, value, 0) == null) { // ids with a NUL are ignored
                self.id.clearRetainingCapacity();
                try self.id.appendSlice(self.a, value);
            }
        } else if (std.mem.eql(u8, field, "retry")) {
            self.retry = std.fmt.parseInt(u32, value, 10) catch self.retry;
        }
    }

    fn dispatch(self: *Parser, out: *std.ArrayList(Event)) !void {
        if (!self.has_fields) return; // nothing accumulated (e.g. leading blank / comment-only)
        var data = self.data.items;
        if (data.len > 0 and data[data.len - 1] == '\n') data = data[0 .. data.len - 1]; // drop the trailing LF
        const ev = self.ev_type.items;
        try out.append(self.out_a, .{
            .event = if (ev.len == 0) "message" else try self.out_a.dupe(u8, ev),
            .data = try self.out_a.dupe(u8, data),
            .id = try self.out_a.dupe(u8, self.id.items),
            .retry = self.retry,
        });
        self.data.clearRetainingCapacity();
        self.ev_type.clearRetainingCapacity();
        self.has_fields = false;
        // `id` and `retry` persist across events per the spec (last-event-id / reconnection time).
    }
};

// A stream detached from its tab (closed / replaced) may still have a worker writing to it, so it
// can't be freed until that worker exits (`alive == false`). Retire it here and let reap() destroy
// it once safe. Main-thread only (retire from the UI, reap from the send poll), so no lock needed;
// the worker only flips the atomic `alive`.
var retiring: [32]?*SseStream = @splat(null);

pub fn retire(s: *SseStream) void {
    s.stop(); // ask the worker to end
    reap();
    for (&retiring) |*slot| {
        if (slot.* == null) {
            slot.* = s;
            return;
        }
    }
    // Registry full (many streams retired at once): if this one's worker is already gone, free it
    // now; otherwise drop the handle (the worker will exit but the memory leaks: bounded, rare).
    if (!s.alive.load(.acquire)) s.destroy();
}

pub fn reap() void {
    for (&retiring) |*slot| {
        if (slot.*) |s| if (!s.alive.load(.acquire)) {
            s.destroy();
            slot.* = null;
        };
    }
}

const testing = std.testing;

fn parse_all(a: std.mem.Allocator, chunks: []const []const u8) ![]Event {
    var p = Parser.init(a);
    var out: std.ArrayList(Event) = .empty;
    for (chunks) |c| try p.feed(c, &out);
    return out.items;
}

test "sse: basic event + fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const evs = try parse_all(a, &.{"id: 1\nevent: tick\ndata: hello\n\n"});
    try testing.expectEqual(@as(usize, 1), evs.len);
    try testing.expectEqualStrings("tick", evs[0].event);
    try testing.expectEqualStrings("hello", evs[0].data);
    try testing.expectEqualStrings("1", evs[0].id);
}

test "sse: multi-line data joins with LF, default event type, comments ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const evs = try parse_all(a, &.{": keep-alive\ndata: line1\ndata: line2\n\n"});
    try testing.expectEqual(@as(usize, 1), evs.len);
    try testing.expectEqualStrings("message", evs[0].event); // no `event:` field, so the default
    try testing.expectEqualStrings("line1\nline2", evs[0].data);
}

test "sse: split across chunk boundaries (mid-line + mid-event) with CRLF" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const evs = try parse_all(a, &.{ "data: par", "tial\r\ndata: two\r\n", "\r\nda", "ta: b\n\n" });
    try testing.expectEqual(@as(usize, 2), evs.len);
    try testing.expectEqualStrings("partial\ntwo", evs[0].data);
    try testing.expectEqualStrings("b", evs[1].data);
}

test "sse: id + retry persist; a blank-only line emits nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const evs = try parse_all(a, &.{"retry: 3000\nid: 7\ndata: a\n\ndata: b\n\n\n"});
    try testing.expectEqual(@as(usize, 2), evs.len);
    try testing.expectEqual(@as(?u32, 3000), evs[0].retry);
    try testing.expectEqualStrings("7", evs[0].id);
    try testing.expectEqualStrings("7", evs[1].id); // id carries over
    try testing.expectEqual(@as(?u32, 3000), evs[1].retry); // retry carries over
    try testing.expectEqualStrings("b", evs[1].data);
}

test "sse: a retry-after in seconds is read from the head, a date or none is null" {
    const st = try SseStream.create(testing.allocator);
    defer st.destroy();
    try testing.expectEqual(@as(?u32, null), st.retry_after_s());
    st.headers = &.{
        .{ .key = "Content-Type", .value = "text/plain" },
        .{ .key = "Retry-After", .value = " 2 " },
    };
    try testing.expectEqual(@as(?u32, 2), st.retry_after_s());
    st.headers = &.{.{ .key = "retry-after", .value = "Wed, 21 Oct 2025 07:28:00 GMT" }};
    try testing.expectEqual(@as(?u32, null), st.retry_after_s());
}

test "sse: a stream that ends or fails asks for a frame, once per move" {
    const s = try SseStream.create(std.testing.allocator);
    defer s.destroy();
    _ = zigui.background.took_completion();
    s.set_phase(.streaming);
    try std.testing.expect(zigui.background.took_completion());
    s.set_phase(.failed);
    try std.testing.expect(zigui.background.took_completion());
    s.set_phase(.failed); // no move, no frame
    try std.testing.expect(!zigui.background.took_completion());
}

test "sse: an event keeps its number while older ones drop off the front" {
    const s = try SseStream.create(std.testing.allocator);
    defer s.destroy();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = std.math.maxInt(usize);
    try std.testing.expect(s.event_by_seq(a, 1, all) == null);
    try std.testing.expect(s.last_at_ms() == null);
    var i: usize = 0;
    while (i < SseStream.CAP + 3) : (i += 1) {
        var buf: [16]u8 = undefined;
        s.push_copy("tick", std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch unreachable, @intCast(i));
    }
    const c = s.counts();
    try std.testing.expectEqual(@as(usize, SseStream.CAP), c.kept);
    try std.testing.expectEqual(@as(usize, 3), c.dropped);
    try std.testing.expectEqual(@as(usize, SseStream.CAP + 3), c.total);
    try std.testing.expect(s.event_by_seq(a, 3, all) == null);
    try std.testing.expectEqualStrings("4", s.event_by_seq(a, 4, all).?.data);
    try std.testing.expectEqualStrings("2003", s.event_by_seq(a, c.total, all).?.data);
    try std.testing.expectEqualStrings("20", s.event_by_seq(a, c.total, 2).?.data);
    try std.testing.expect(s.event_by_seq(a, c.total + 1, all) == null);
    try std.testing.expect(s.event_by_seq(a, 0, all) == null);
    try std.testing.expectEqual(@as(?i64, SseStream.CAP + 2), s.last_at_ms());
}

test "sse: a long stream keeps its memory bounded, and a copy outlives a compaction" {
    const s = try SseStream.create(std.testing.allocator);
    defer s.destroy();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var data: [512]u8 = undefined;
    @memset(&data, 'x');
    const kept_bytes = SseStream.CAP * (data.len + "tick".len);
    var held: ?Event = null;
    var peak: usize = 0;
    var i: usize = 0;
    while (i < SseStream.CAP * 10) : (i += 1) {
        std.mem.writeInt(u32, data[0..4], @intCast(i), .little);
        s.push_copy("tick", &data, @intCast(i));
        if (i == SseStream.CAP) held = s.event_by_seq(arena.allocator(), 1 + SseStream.CAP, data.len);
        peak = @max(peak, s.events_arena.queryCapacity());
    }
    // Ten times the cap went through. The arena holds the kept bytes plus as many dropped ones
    // before a compaction, and its blocks' slack: under three times the kept bytes, where
    // keeping every event would take ten.
    try std.testing.expect(peak < kept_bytes * 3 + SseStream.COMPACT_MIN);
    try std.testing.expect(s.dead_bytes <= @max(s.live_bytes, SseStream.COMPACT_MIN));
    // The copy taken before the compactions still reads as its event.
    try std.testing.expectEqual(@as(u32, SseStream.CAP), std.mem.readInt(u32, held.?.data[0..4], .little));
    // Every kept event survived the moves: the oldest one and the newest.
    const first_seq = SseStream.CAP * 10 - SseStream.CAP + 1;
    const first = s.event_by_seq(arena.allocator(), first_seq, data.len).?;
    try std.testing.expectEqual(@as(u32, first_seq - 1), std.mem.readInt(u32, first.data[0..4], .little));
    try std.testing.expectEqualStrings("tick", first.event);
    const last = s.event_by_seq(arena.allocator(), SseStream.CAP * 10, data.len).?;
    try std.testing.expectEqual(@as(u32, SseStream.CAP * 10 - 1), std.mem.readInt(u32, last.data[0..4], .little));
}

test "sse: a compaction that runs out of memory leaves every event readable" {
    // Fail each of the compaction's allocations in turn, up to the first k it gets through.
    var k: usize = 0;
    while (true) : (k += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const s = try SseStream.create(failing.allocator());
        defer s.destroy();
        var data: [2048]u8 = undefined;
        for (0..40) |i| {
            @memset(&data, @intCast('a' + i % 26));
            s.push_copy("tick", &data, @intCast(i));
        }
        // The k-th allocation from here fails: the side array (k = 0), then the new arena's.
        failing.fail_index = failing.alloc_index + k;
        s.lock();
        const done = s.compact_locked();
        s.unlock();
        failing.fail_index = std.math.maxInt(usize);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        for (0..40) |i| {
            const ev = s.event_by_seq(arena.allocator(), i + 1, data.len).?;
            try std.testing.expectEqualStrings("tick", ev.event);
            try std.testing.expectEqual(@as(usize, data.len), ev.data.len);
            for (ev.data) |b| try std.testing.expectEqual(@as(u8, @intCast('a' + i % 26)), b);
        }
        if (done) break;
        s.lock();
        try std.testing.expect(s.compact_locked()); // with memory again, it goes through
        s.unlock();
        try std.testing.expectEqualStrings("tick", s.event_by_seq(arena.allocator(), 40, 4).?.event);
    }
    try std.testing.expect(k >= 3); // the side array and at least two of the arena's blocks
}

test "a capped copy never splits a multi-byte character" {
    const text = "ab\xc3\xa9cd"; // "ab", U+00E9, "cd"
    try std.testing.expectEqual(@as(usize, 2), SseStream.char_floor(text, 3));
    try std.testing.expectEqual(@as(usize, 4), SseStream.char_floor(text, 4));
    try std.testing.expectEqual(@as(usize, 2), SseStream.char_floor(text, 2));
    try std.testing.expectEqual(text.len, SseStream.char_floor(text, 64));
    const emoji = "x\xf0\x9f\x98\x80";
    try std.testing.expectEqual(@as(usize, 1), SseStream.char_floor(emoji, 4));
    try std.testing.expectEqual(@as(usize, 0), SseStream.char_floor("", 0));
    try std.testing.expectEqual(@as(usize, 0), SseStream.char_floor(text, 0));
    try std.testing.expectEqual(@as(usize, 1), SseStream.char_floor("a\xc3\xa9", 1));
    // Stray continuation bytes are not a character; the walk back stops after three.
    try std.testing.expectEqual(@as(usize, 2), SseStream.char_floor("a\x80\x80\x80\x80\x80\x80", 5));
}
