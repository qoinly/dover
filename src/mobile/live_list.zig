// A live event list's pure parts: whether it follows its newest rows, and a row's one-line
// preview of an event's data.
//
// Whether a live list follows its newest rows. It follows until the reader scrolls up, even a
// little: rows that land keep it pinned to the bottom. Paused, it counts what arrives for a
// "new events" button and holds the rows in view still while old ones drop off the top;
// scrolling back to the bottom, or that button, follows again. Pure: the screen feeds it the
// scroll and the list's size each frame.
const std = @import("std");

// Back within this of the bottom counts as there: iOS's bounce and a fling settle on it.
pub const RESUME_SLACK: f32 = 2;
// The reader moved off the pinned offset by more than rounding.
const MOVED: f32 = 1;

pub const Follow = struct {
    on: bool = true,
    pinned: ?f32 = null, // the offset it scrolled to last, while following
    content_h: f32 = 0, // the list's height as last laid out
    total_seen: usize = 0, // events received as of the last step
    paused_total: usize = 0, // events received when it paused
    jump: bool = false, // the button asked for the newest: the next step goes there

    // One frame: the scroll as the reader left it, the viewport it was laid out in, the list's
    // height and event count now, and the height of the rows that dropped off its top since
    // the last frame. Returns the offset to scroll to, or null to leave it.
    pub fn step(self: *Follow, y: f32, viewport_h: f32, content_h: f32, total: usize, dropped_h: f32) ?f32 {
        std.debug.assert(content_h >= 0);
        std.debug.assert(dropped_h >= 0);
        std.debug.assert(total >= self.total_seen);
        const was_bottom = @max(self.content_h - viewport_h, 0);
        if (self.jump) {
            self.jump = false;
            self.on = true;
        } else if (self.on and self.pinned != null and y < self.pinned.? - MOVED) {
            self.on = false;
            self.pinned = null;
            self.paused_total = self.total_seen;
        } else if (!self.on and viewport_h > 0 and y >= was_bottom - RESUME_SLACK) {
            self.on = true;
        }
        self.content_h = content_h;
        self.total_seen = total;
        if (!self.on) {
            if (dropped_h > 0) return @max(y - dropped_h, 0); // the same rows stay in view
            return null;
        }
        // Before the first layout the viewport is unknown: the far end, which the scroll clamps.
        if (viewport_h <= 0) return content_h;
        const bottom = @max(content_h - viewport_h, 0);
        self.pinned = bottom;
        return bottom;
    }

    // Events that landed since it paused (0 while following).
    pub fn unseen(self: *const Follow) usize {
        if (self.on) return 0;
        std.debug.assert(self.total_seen >= self.paused_total);
        return self.total_seen - self.paused_total;
    }

    // The "new events" button: back to the newest, following again.
    pub fn resume_follow(self: *Follow) void {
        self.jump = true;
    }
};

// The data on one line: whitespace runs squeezed to one space, cut at `max` bytes on
// a character boundary.
pub fn preview(a: std.mem.Allocator, data: []const u8, max: usize) []const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var gap = false;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        const ch = data[i];
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
            gap = buf.items.len > 0;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        const extra: usize = @intFromBool(gap);
        if (buf.items.len + extra + n > max) {
            buf.appendSlice(a, "\u{2026}") catch {};
            break;
        }
        if (gap) buf.append(a, ' ') catch {};
        gap = false;
        buf.appendSlice(a, data[i..@min(i + n, data.len)]) catch {};
        i += n - 1;
    }
    return buf.items;
}

const testing = std.testing;

test "following keeps the newest rows in view as the list grows" {
    var f = Follow{};
    try testing.expectEqual(@as(?f32, 300), f.step(0, 0, 300, 5, 0)); // no layout yet: far end
    try testing.expectEqual(@as(?f32, 0), f.step(0, 500, 300, 5, 0)); // fits: top
    try testing.expectEqual(@as(?f32, 100), f.step(0, 500, 600, 10, 0));
    try testing.expectEqual(@as(?f32, 400), f.step(100, 500, 900, 15, 0));
    try testing.expectEqual(@as(?f32, 400), f.step(400, 500, 900, 16, 64)); // at the cap
    try testing.expectEqual(@as(usize, 0), f.unseen());
}

test "a small scroll up pauses and counts what lands, the bottom follows again" {
    var f = Follow{};
    try testing.expectEqual(@as(?f32, 500), f.step(0, 500, 1000, 10, 0));
    try testing.expectEqual(@as(?f32, null), f.step(490, 500, 1100, 11, 0)); // up by 10
    try testing.expect(!f.on);
    try testing.expectEqual(@as(?f32, null), f.step(490, 500, 1300, 13, 0));
    try testing.expectEqual(@as(usize, 3), f.unseen());
    try testing.expectEqual(@as(?f32, null), f.step(700, 500, 1300, 13, 0)); // not there yet
    try testing.expectEqual(@as(?f32, 800), f.step(800 - RESUME_SLACK, 500, 1300, 13, 0));
    try testing.expect(f.on);
    try testing.expectEqual(@as(usize, 0), f.unseen());
}

test "paused, rows that drop off the top leave the ones in view where they are" {
    var f = Follow{};
    _ = f.step(0, 500, 1000, 10, 0);
    _ = f.step(300, 500, 1000, 10, 0);
    try testing.expectEqual(@as(?f32, 236), f.step(300, 500, 1000, 11, 64));
    try testing.expectEqual(@as(?f32, 0), f.step(30, 500, 1000, 12, 64));
}

test "the new events button follows again from anywhere" {
    var f = Follow{};
    _ = f.step(0, 500, 1000, 10, 0);
    _ = f.step(0, 500, 1200, 12, 0);
    try testing.expectEqual(@as(usize, 2), f.unseen());
    f.resume_follow();
    try testing.expectEqual(@as(?f32, 900), f.step(0, 500, 1400, 14, 0));
    try testing.expect(f.on);
}

test "a preview squeezes whitespace and stops at a character boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{ \"a\": 1, \"b\": [2, 3] }", preview(a, "{\n  \"a\": 1,\n\t\"b\": [2, 3]\n}\n", 72));
    try std.testing.expectEqualStrings("", preview(a, " \n ", 72));
    var long: [80]u8 = undefined; // forty two-byte characters: 36 fit in 72
    for (0..40) |i| @memcpy(long[i * 2 ..][0..2], "\u{00e9}");
    const p = preview(a, &long, 72);
    try std.testing.expect(std.mem.endsWith(u8, p, "\u{2026}"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(p));
    try std.testing.expectEqual(@as(usize, 36 * 2 + 3), p.len);
}
