const std = @import("std");
const decimal = @import("decimal.zig");
const watch_set = @import("watch_set.zig");
const Decimal = decimal.Decimal;
const Entry = watch_set.Entry;
const Step = watch_set.Step;

// The words and numbers the watch views show, apart from how they are drawn: the desktop
// line and cards, the phone's list and the history all say the same things.

// A path's last part, with its parent when the last part says little on its own:
// "data.responseCode" reads "responseCode", "data.amount.value" reads "amount.value".
pub fn short_path(path: []const u8) []const u8 {
    if (path.len == 0) return "body";
    const last_dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return path;
    const leaf = path[last_dot + 1 ..];
    if (!generic(leaf)) return leaf;
    const parent_dot = std.mem.lastIndexOfScalar(u8, path[0..last_dot], '.');
    return if (parent_dot) |d| path[d + 1 ..] else path;
}

fn generic(leaf: []const u8) bool {
    const words = [_][]const u8{ "value", "amount", "id", "code" };
    for (words) |w| if (std.ascii.eqlIgnoreCase(leaf, w)) return true;
    return false;
}

// A value as it is shown: a JSON number or a string with a decimal point grouped
// (1,234,567.89); any other string exactly as it was sent ("0012345" keeps its zeros); a send
// with no value says why.
pub fn shown_value(a: std.mem.Allocator, e: *const Entry) []const u8 {
    if (e.state != .value) return e.state.words();
    const v = e.value();
    const grouped = e.number or std.mem.indexOfScalar(u8, v, '.') != null;
    if (!grouped) return v;
    const d = decimal.parse(v) orelse return v;
    return plain(a, d);
}

pub fn plain(a: std.mem.Allocator, d: Decimal) []const u8 {
    const buf = a.alloc(u8, 96) catch return "";
    return decimal.format(buf, d, false);
}

pub fn signed(a: std.mem.Allocator, d: Decimal) []const u8 {
    const buf = a.alloc(u8, 96) catch return "";
    return decimal.format(buf, d, true);
}

// `moved`: a count of values that changed, in the up color with no arrow.
pub const Tone = enum { muted, down, up, warn, moved };

// How the newest send moved: down, up, or a word for the rest.
pub const Mark = struct { text: []const u8, tone: Tone };

pub fn mark_of(a: std.mem.Allocator, st: ?Step) Mark {
    const s = st orelse return .{ .text = "", .tone = .muted };
    if (s.entry.state != .value) return .{ .text = "", .tone = .muted };
    if (s.first) return .{ .text = "first", .tone = .muted };
    if (s.change) |c| {
        if (c.sign() == 0) return .{ .text = "same", .tone = .muted };
        return .{ .text = signed(a, c), .tone = if (c.sign() < 0) .down else .up };
    }
    if (s.was_number and s.number == null) return .{ .text = "Not a number", .tone = .muted };
    if (s.same) return .{ .text = "same", .tone = .muted };
    return .{ .text = "changed", .tone = .warn };
}

// "45s", "2m 0s", "3h 5m", "2d 4h"; "Under 1s" on its own, "under 1s" in a sentence.
pub fn gap_text(a: std.mem.Allocator, ms: i64) []const u8 {
    if (ms < 1000) return "Under 1s";
    return gap_long(a, ms);
}

fn gap_words(a: std.mem.Allocator, ms: i64) []const u8 {
    if (ms < 1000) return "under 1s";
    return gap_long(a, ms);
}

fn gap_long(a: std.mem.Allocator, ms: i64) []const u8 {
    std.debug.assert(ms >= 1000);
    const s: u64 = @intCast(@divTrunc(ms, 1000));
    if (s < 60) return std.fmt.allocPrint(a, "{d}s", .{s}) catch "";
    if (s < 3600) return std.fmt.allocPrint(a, "{d}m {d}s", .{ s / 60, s % 60 }) catch "";
    const h = s / 3600;
    if (s < 86400) return std.fmt.allocPrint(a, "{d}h {d}m", .{ h, s % 3600 / 60 }) catch "";
    return std.fmt.allocPrint(a, "{d}d {d}h", .{ s / 86400, s % 86400 / 3600 }) catch "";
}

// A change in a few characters for a crowded chip: "+220k", "-1.2M", "+38".
pub fn compact_signed(a: std.mem.Allocator, d: Decimal) []const u8 {
    std.debug.assert(d.scale <= decimal.MAX_SCALE);
    const ten = std.math.powi(i128, 10, d.scale) catch return signed(a, d);
    const whole: u128 = @abs(@divTrunc(d.units, ten));
    const sign: []const u8 = if (d.units < 0) "-" else if (d.units > 0) "+" else "";
    const Unit = struct { size: u128, letter: []const u8 };
    const units = [_]Unit{
        .{ .size = 1_000_000_000_000, .letter = "T" },
        .{ .size = 1_000_000_000, .letter = "B" },
        .{ .size = 1_000_000, .letter = "M" },
        .{ .size = 1_000, .letter = "k" },
    };
    for (units) |u| {
        if (whole < u.size) continue;
        const lead = whole / u.size;
        const tenth = whole % u.size * 10 / u.size;
        if (lead < 10 and tenth > 0) {
            const parts = .{ sign, lead, tenth, u.letter };
            return std.fmt.allocPrint(a, "{s}{d}.{d}{s}", parts) catch "";
        }
        return std.fmt.allocPrint(a, "{s}{d}{s}", .{ sign, lead, u.letter }) catch "";
    }
    if (whole == 0 and d.units != 0) return signed(a, d); // a change in cents shows its cents
    return std.fmt.allocPrint(a, "{s}{d}", .{ sign, whole }) catch "";
}

// What one chip says for a set: the first value's name and change, how many watch, and how
// many of them moved on the last send.
pub const ChipInfo = struct {
    count: u8,
    changed: u8,
    present: u8, // how many had a value in the last send
    first: []const u8,
    first_step: ?watch_set.Step,
};

pub fn chip_info(s: *const watch_set.Set) ChipInfo {
    std.debug.assert(s.count > 0);
    var changed: u8 = 0;
    var present: u8 = 0;
    for (s.active()) |*w| {
        const su = watch_set.summary(w) orelse continue;
        if (moved(su.last)) changed += 1;
        if (su.last.entry.state == .value) present += 1;
    }
    const w0 = &s.watches[0];
    return .{
        .count = s.count,
        .changed = changed,
        .present = present,
        .first = short_path(w0.path.slice()),
        .first_step = if (watch_set.summary(w0)) |su| su.last else null,
    };
}

pub fn moved(st: Step) bool {
    if (st.first) return false;
    if (st.entry.state != .value) return false;
    if (st.change) |c| return c.sign() != 0;
    return !st.same;
}

fn capital(a: std.mem.Allocator, s: []const u8) []const u8 {
    if (s.len == 0 or !std.ascii.isLower(s[0])) return s;
    const out = a.dupe(u8, s) catch return s;
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

// The lines under a value: how long after the last send it came and what that makes per
// minute, then the change over the kept history. A value that isn't a number says only
// whether it changed.
pub fn detail_lines(a: std.mem.Allocator, w: *const watch_set.Watch) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const su = watch_set.summary(w) orelse return out.items;
    const st = su.last;
    if (st.first) {
        out.append(a, "First send") catch {};
        return out.items;
    }
    const gap = gap_words(a, st.gap_ms orelse 0);
    const went = if (st.change) |c| c.sign() != 0 else false;
    if (went) {
        const pm = if (st.per_minute) |p| signed(a, p) else "";
        const first = if (pm.len > 0)
            std.fmt.allocPrint(a, "{s} after the last send, {s} / min", .{ gap, pm })
        else
            std.fmt.allocPrint(a, "{s} after the last send", .{gap});
        out.append(a, capital(a, first catch "")) catch {};
    } else {
        const words = if (su.never_changed)
            std.fmt.allocPrint(a, "Unchanged across {d} sends", .{su.sends})
        else if (st.same)
            std.fmt.allocPrint(a, "Same as the last send, {s} earlier", .{gap})
        else
            std.fmt.allocPrint(a, "Changed since the last send, {s} earlier", .{gap});
        out.append(a, words catch "") catch {};
    }
    if (su.since_first) |d| if (d.sign() != 0) {
        out.append(a, over_history(a, d, w)) catch {};
    };
    return out.items;
}

// The one line under a value's big figure on a phone: how long after the last send it came, or
// whether it stayed the same. The rate is left out: the figures beside it show it.
pub fn caption(a: std.mem.Allocator, w: *const watch_set.Watch) []const u8 {
    const su = watch_set.summary(w) orelse return "";
    const st = su.last;
    if (st.first) return "First send";
    const gap = gap_words(a, st.gap_ms orelse 0);
    const went = if (st.change) |c| c.sign() != 0 else false;
    if (went) return capital(a, std.fmt.allocPrint(a, "{s} after the last send", .{gap}) catch "");
    const words = if (su.never_changed)
        std.fmt.allocPrint(a, "Unchanged across {d} sends", .{su.sends})
    else if (st.same)
        std.fmt.allocPrint(a, "Same as the last send, {s} earlier", .{gap})
    else
        std.fmt.allocPrint(a, "Changed since the last send, {s} earlier", .{gap});
    return words catch "";
}

fn over_history(a: std.mem.Allocator, d: Decimal, w: *const watch_set.Watch) []const u8 {
    std.debug.assert(w.count > 1);
    if (w.trimmed) {
        return std.fmt.allocPrint(a, "{s} over {d} sends", .{ signed(a, d), w.count }) catch "";
    }
    return std.fmt.allocPrint(a, "{s} since the first send", .{signed(a, d)}) catch "";
}

const testing = std.testing;

test "a path shows its last part, and its parent only when the last part is generic" {
    try testing.expectEqualStrings("responseCode", short_path("data.responseCode"));
    const nested = short_path("data.accountInfos[0].amount.value");
    try testing.expectEqualStrings("amount.value", nested);
    try testing.expectEqualStrings("balance.amount", short_path("x.balance.amount"));
    try testing.expectEqualStrings("user.ID", short_path("user.ID"));
    try testing.expectEqualStrings("status", short_path("status"));
    try testing.expectEqualStrings("body", short_path(""));
}

test "numbers and decimal strings are grouped; other strings show as sent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var n = Entry.of(0, "2006100");
    n.number = true;
    try testing.expectEqualStrings("2,006,100", shown_value(a, &n));
    const s = Entry.of(0, "2006100");
    try testing.expectEqualStrings("2006100", shown_value(a, &s));
    const z = Entry.of(0, "0012345");
    try testing.expectEqualStrings("0012345", shown_value(a, &z));
    const d = Entry.of(0, "139968742401.00");
    try testing.expectEqualStrings("139,968,742,401.00", shown_value(a, &d));
    const gone = Entry.none(0, .missing);
    try testing.expectEqualStrings("Not in this response", shown_value(a, &gone));
}

fn watch_of(values: []const []const u8, gaps: []const i64) !*watch_set.Watch {
    const w = try testing.allocator.create(watch_set.Watch);
    w.* = .{};
    var at: i64 = 0;
    for (values, 0..) |v, i| {
        at += gaps[i];
        w.record(Entry.of(at, v));
    }
    return w;
}

test "the card's words: after the last send, per minute, and since the first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try watch_of(&.{ "10.00", "9.50" }, &.{ 0, 120_000 });
    defer testing.allocator.destroy(w);
    const lines = detail_lines(a, w);
    try testing.expectEqualStrings("2m 0s after the last send, -0.25 / min", lines[0]);
    try testing.expectEqualStrings("-0.50 since the first send", lines[1]);
    w.trimmed = true;
    try testing.expectEqualStrings("-0.50 over 2 sends", detail_lines(a, w)[1]);
    const quick = try watch_of(&.{ "1", "2" }, &.{ 0, 400 });
    defer testing.allocator.destroy(quick);
    try testing.expectEqualStrings("Under 1s after the last send", detail_lines(a, quick)[0]);
    const same = try watch_of(&.{ "x", "y", "y" }, &.{ 0, 5000, 61_000 });
    defer testing.allocator.destroy(same);
    const words = detail_lines(a, same)[0];
    try testing.expectEqualStrings("Same as the last send, 1m 1s earlier", words);
    try testing.expectEqualStrings("45s", gap_text(a, 45_400));
    try testing.expectEqualStrings("Under 1s", gap_text(a, 10));
}

test "a crowded chip's change: thousands, millions, and cents kept when small" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("+220k", compact_signed(a, decimal.parse("220000.00").?));
    try testing.expectEqualStrings("-1.2M", compact_signed(a, decimal.parse("-1250000").?));
    try testing.expectEqualStrings("+38", compact_signed(a, decimal.parse("38.40").?));
    try testing.expectEqualStrings("-0.05", compact_signed(a, decimal.parse("-0.05").?));
    try testing.expectEqualStrings("+4B", compact_signed(a, decimal.parse("4031257599").?));
}

test "a value that stops being a number says so, with no math" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try watch_of(&.{ "5", "n/a" }, &.{ 0, 1000 });
    defer testing.allocator.destroy(w);
    const m = mark_of(a, watch_set.step(w, 1));
    try testing.expectEqualStrings("Not a number", m.text);
    try testing.expect(watch_set.step(w, 1).change == null);
    w.record(Entry.none(3000, .missing));
    try testing.expectEqualStrings("", mark_of(a, watch_set.step(w, 2)).text);
}
