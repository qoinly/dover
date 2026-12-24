// A small log of sent requests (newest-first), recorded as each response lands in
// net_send.poll and shown on the mobile History tab and launchpad. Bounded, copy-in
// entries (no arena/borrowed lifetimes) in a fixed ring, so it is cheap and never
// dangles. history_store keeps it across launches.
const std = @import("std");
const model = @import("model/root.zig");

pub const CAP = 60;
// As long as the URL field, so an entry opened as a draft or copied is the URL that was sent.
pub const URL_MAX = 4096;
const ID_MAX = 64;

pub const Entry = struct {
    method: model.Method = .GET,
    status: u16 = 0,
    duration_ms: u32 = 0,
    sent_at: i64 = 0,
    // The checks the send ran that failed: a 200 whose assertions failed is no success.
    checks_failed: u16 = 0,
    url_buf: [URL_MAX]u8 = undefined,
    url_len: usize = 0,
    rid_buf: [ID_MAX]u8 = undefined,
    rid_len: usize = 0,
    // A request id only means something inside its own workspace.
    ws_buf: [ID_MAX]u8 = undefined,
    ws_len: usize = 0,
    // This entry among all the log ever recorded: a screen reader's key for its row. Two sends
    // of one request in the same millisecond still differ here.
    seq: u64 = 0,

    pub fn url(self: *const Entry) []const u8 {
        return self.url_buf[0..self.url_len];
    }
    pub fn rid(self: *const Entry) []const u8 {
        return self.rid_buf[0..self.rid_len];
    }
    pub fn ws(self: *const Entry) []const u8 {
        return self.ws_buf[0..self.ws_len];
    }
};

pub const Log = struct {
    ring: [CAP]Entry = undefined,
    count: usize = 0, // total ever recorded; the live window is min(count, CAP)
    next_seq: u64 = 0, // never goes back, not even when a workspace's entries are cleared

    pub fn record(self: *Log, ws: []const u8, method: model.Method, url: []const u8, rid: []const u8, status: u16, duration_ms: u32, sent_at: i64, checks_failed: u16) void {
        var e: Entry = .{ .method = method, .status = status, .duration_ms = duration_ms, .sent_at = sent_at, .checks_failed = checks_failed };
        const kept_url = whole_chars(url[0..@min(url.len, URL_MAX)]);
        e.url_len = kept_url.len;
        @memcpy(e.url_buf[0..e.url_len], kept_url);
        e.rid_len = @min(rid.len, ID_MAX);
        @memcpy(e.rid_buf[0..e.rid_len], rid[0..e.rid_len]);
        e.ws_len = @min(ws.len, ID_MAX);
        @memcpy(e.ws_buf[0..e.ws_len], ws[0..e.ws_len]);
        e.seq = self.next_seq;
        self.next_seq += 1;
        self.ring[self.count % CAP] = e;
        self.count += 1;
    }

    pub fn len(self: *const Log) usize {
        return @min(self.count, CAP);
    }

    // The i-th entry newest-first (0 = most recent).
    pub fn at(self: *const Log, i: usize) *const Entry {
        const idx = (self.count - 1 - i) % CAP;
        return &self.ring[idx];
    }

    // Drop every entry of one workspace, keeping the others in order. Done in place: the ring
    // is too large to copy on a phone's main-thread stack.
    pub fn clear_workspace(self: *Log, ws: []const u8) void {
        const live = self.len();
        const first = self.count - live; // the oldest live entry, counted from the first ever
        var kept: usize = 0;
        var i: usize = 0;
        while (i < live) : (i += 1) {
            const src = &self.ring[(first + i) % CAP];
            if (std.mem.eql(u8, src.ws(), ws)) continue;
            const dst = &self.ring[(first + kept) % CAP];
            if (dst != src) dst.* = src.*;
            kept += 1;
        }
        std.debug.assert(kept <= live);
        // The kept run starts wherever the oldest entry sat; turn the ring so it starts at 0.
        std.mem.rotate(Entry, &self.ring, first % CAP);
        self.count = kept;
    }

    pub fn has_workspace(self: *const Log, ws: []const u8) bool {
        var i: usize = 0;
        while (i < self.len()) : (i += 1) if (std.mem.eql(u8, self.at(i).ws(), ws)) return true;
        return false;
    }

    // The entries of one workspace, newest first, at most out.len of them.
    pub fn of_workspace(self: *const Log, ws: []const u8, out: []*const Entry) []*const Entry {
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.len() and n < out.len) : (i += 1) {
            const e = self.at(i);
            if (!std.mem.eql(u8, e.ws(), ws)) continue;
            out[n] = e;
            n += 1;
        }
        return out[0..n];
    }
};

// `text` without a last character that a cut left in half.
fn whole_chars(text: []const u8) []const u8 {
    var i = text.len;
    var back: usize = 0;
    while (i > 0 and back < 4) : (back += 1) {
        i -= 1;
        const b = text[i];
        if (b & 0xC0 == 0x80) continue;
        const want = std.unicode.utf8ByteSequenceLength(b) catch return text;
        return if (i + want > text.len) text[0..i] else text;
    }
    return text;
}

test "a url as long as the url field is kept whole, and a longer one ends on a whole character" {
    const gpa = std.testing.allocator;
    const log = try gpa.create(Log);
    defer gpa.destroy(log);
    log.* = .{};
    const long = try gpa.alloc(u8, URL_MAX + 2);
    defer gpa.free(long);
    @memset(long, 'a');
    log.record("ws", .GET, long[0..URL_MAX], "r1", 200, 1, 1, 0);
    try std.testing.expectEqual(@as(usize, URL_MAX), log.at(0).url().len);
    // A three-byte character straddling the limit is dropped, not cut.
    @memcpy(long[URL_MAX - 1 ..][0..3], "\xe6\x97\xa5");
    log.record("ws", .GET, long, "r2", 200, 1, 2, 0);
    try std.testing.expectEqual(@as(usize, URL_MAX - 1), log.at(0).url().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(log.at(0).url()));
}

test "clearing a workspace from a ring that has wrapped keeps the others newest first" {
    const gpa = std.testing.allocator;
    const log = try gpa.create(Log);
    defer gpa.destroy(log);
    log.* = .{};
    var i: usize = 0;
    while (i < CAP + 25) : (i += 1) {
        var rid: [8]u8 = undefined;
        const name = std.fmt.bufPrint(&rid, "r{d}", .{i}) catch unreachable;
        log.record(if (i % 3 == 0) "gone" else "kept", .GET, "https://x", name, 200, 1, @intCast(i), 0);
    }
    log.clear_workspace("gone");
    try std.testing.expectEqual(@as(usize, 40), log.len());
    try std.testing.expectEqualStrings("r83", log.at(0).rid());
    try std.testing.expectEqualStrings("r82", log.at(1).rid());
    try std.testing.expectEqualStrings("r80", log.at(2).rid());
    try std.testing.expectEqualStrings("r25", log.at(39).rid());
    try std.testing.expect(!log.has_workspace("gone"));
    log.record("kept", .GET, "https://x", "new", 200, 1, 999, 0);
    try std.testing.expectEqualStrings("new", log.at(0).rid());
    try std.testing.expectEqualStrings("r83", log.at(1).rid());
    try std.testing.expectEqual(@as(usize, 41), log.len());
}

test "entries keep their workspace and filter newest first" {
    var log = Log{};
    log.record("ws-a", .GET, "https://x/1", "r1", 200, 10, 1, 0);
    log.record("ws-b", .POST, "https://x/2", "r2", 201, 20, 2, 0);
    log.record("ws-a", .DELETE, "https://x/3", "r3", 204, 30, 3, 0);
    var buf: [CAP]*const Entry = undefined;
    const a = log.of_workspace("ws-a", &buf);
    try std.testing.expectEqual(@as(usize, 2), a.len);
    try std.testing.expectEqualStrings("r3", a[0].rid());
    try std.testing.expectEqualStrings("r1", a[1].rid());
    try std.testing.expectEqual(@as(usize, 1), log.of_workspace("ws-b", &buf).len);
    log.clear_workspace("ws-a");
    try std.testing.expectEqual(@as(usize, 0), log.of_workspace("ws-a", &buf).len);
    try std.testing.expectEqualStrings("r2", log.at(0).rid());
}

test "each entry has its own sequence number, kept across a workspace clear" {
    var log = Log{};
    log.record("ws-a", .GET, "https://x/1", "r1", 200, 10, 5, 0);
    log.record("ws-a", .GET, "https://x/1", "r1", 200, 10, 5, 0); // the same ms, twice
    log.record("ws-b", .GET, "https://x/2", "r2", 200, 10, 6, 0);
    try std.testing.expect(log.at(0).seq != log.at(1).seq);
    try std.testing.expect(log.at(1).seq != log.at(2).seq);
    const b_seq = log.at(0).seq;
    log.clear_workspace("ws-a");
    try std.testing.expectEqual(b_seq, log.at(0).seq);
    log.record("ws-a", .GET, "https://x/1", "r1", 200, 10, 7, 0);
    try std.testing.expect(log.at(0).seq > b_seq);
}
