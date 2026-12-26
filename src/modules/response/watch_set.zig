const std = @import("std");
const decimal = @import("decimal.zig");
const Decimal = decimal.Decimal;

// The values one request watches across its sends, and what each send saw. Fixed arrays, so
// a request's whole watch history lives in one block that is never resized: a few watches
// per request, a capped history per watch.

pub const MAX_WATCHES = 8;
pub const MAX_ENTRIES = 200;
pub const VALUE_MAX = 64;
pub const PATH_MAX = 192;
pub const UNIT_MAX = 12;
pub const ID_MAX = 64;

comptime {
    std.debug.assert(VALUE_MAX <= 255); // a u8 length
    std.debug.assert(PATH_MAX <= 255);
    std.debug.assert(MAX_ENTRIES <= std.math.maxInt(u16));
}

// What a send had at a watched path when it had no value to show: the response did not have
// it (not JSON, empty, cut short, the path gone), had an object or array there, or never came.
pub const State = enum(u8) {
    value,
    missing,
    not_value,
    no_response,

    pub fn words(s: State) []const u8 {
        return switch (s) {
            .value => "",
            .missing => "Not in this response",
            .not_value => "Not a value",
            .no_response => "No response",
        };
    }
};

// One send's value. Text past VALUE_MAX is cut for showing; the hash is of all of it, so
// "same" is told from the whole value.
pub const Entry = struct {
    at_ms: i64 = 0,
    hash: u64 = 0,
    len: u8 = 0,
    // Sent as a JSON number (not a string): shown grouped, as a number is.
    number: bool = false,
    state: State = .value,
    bytes: [VALUE_MAX]u8 = undefined,

    pub fn value(e: *const Entry) []const u8 {
        return e.bytes[0..e.len];
    }

    // A send with no value at the path; two alike are the same.
    pub fn none(at_ms: i64, state: State) Entry {
        std.debug.assert(state != .value);
        const hash = @as(u64, 0x5741_5443_4800) + @backingInt(state);
        return .{ .at_ms = at_ms, .hash = hash, .state = state };
    }

    pub fn of(at_ms: i64, raw: []const u8) Entry {
        var e: Entry = .{ .at_ms = at_ms, .hash = std.hash.Wyhash.hash(0, raw) };
        const cut = utf8_cut(raw, VALUE_MAX);
        // Shown and written as text: control bytes become spaces, and text that isn't UTF-8
        // (a JSON parser never hands any over, but a file could) keeps its ASCII only.
        const valid = std.unicode.utf8ValidateSlice(cut);
        for (cut, 0..) |ch, i| {
            e.bytes[i] = if (ch < 0x20) ' ' else if (!valid and ch >= 0x80) '?' else ch;
        }
        e.len = @intCast(cut.len);
        std.debug.assert(e.len <= VALUE_MAX);
        return e;
    }
};

// The longest start of `s` that is at most `max` bytes and doesn't end inside a character.
pub fn utf8_cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    std.debug.assert(n <= max);
    return s[0..n];
}

// `s` as a unit, trimmed of spaces: printable UTF-8 of at most UNIT_MAX bytes, or null.
pub fn unit_text(s: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, s, " ");
    if (t.len == 0 or t.len > UNIT_MAX) return null;
    // Beside a number, a unit starting with a digit or a separator would read as part of it:
    // 1 and ",000" shown as "1,000".
    if (std.ascii.isDigit(t[0]) or t[0] == ',' or t[0] == '.') return null;
    if (decimal.parse(t) != null) return null; // "-5", "+3": a number, not a unit
    var it = (std.unicode.Utf8View.init(t) catch return null).iterator();
    while (it.nextCodepoint()) |c| {
        if (c < 0x20 or (c >= 0x7F and c <= 0x9F)) return null;
        if (invisible(c)) return null;
    }
    return t;
}

// Characters that draw nothing or reorder the text around them: no unit needs one, and they
// would make two units look the same or move the value beside them.
fn invisible(c: u21) bool {
    return c == 0x00AD or // soft hyphen
        (c >= 0x200B and c <= 0x200F) or // zero-width space, joiners, direction marks
        (c >= 0x2028 and c <= 0x202E) or // line and paragraph separators, embeddings, overrides
        (c >= 0x2060 and c <= 0x2069) or // word joiner, invisible operators, isolates
        c == 0xFEFF; // zero-width no-break space
}

pub fn Text(comptime N: usize) type {
    return struct {
        b: [N]u8 = undefined,
        n: u8 = 0,
        const Self = @This();
        pub fn set(self: *Self, s: []const u8) void {
            const cut = utf8_cut(s, N);
            @memcpy(self.b[0..cut.len], cut);
            self.n = @intCast(cut.len);
        }
        pub fn slice(self: *const Self) []const u8 {
            return self.b[0..self.n];
        }
    };
}

pub const Watch = struct {
    // The body path the value is read at: "data.items[0].amount" ("" is the whole body).
    path: Text(PATH_MAX) = .{},
    // The unit shown beside the value ("IDR", "°C"): read from `unit_path` when one was
    // picked, else from a sibling such as "currency" or "<leaf>_unit".
    unit: Text(UNIT_MAX) = .{},
    // A body path the unit is read at on every send; empty, the sibling rule applies.
    unit_path: Text(PATH_MAX) = .{},
    entries: [MAX_ENTRIES]Entry = undefined,
    count: u16 = 0,
    // Older sends were dropped to keep the newest MAX_ENTRIES: the oldest kept is not the first.
    trimmed: bool = false,

    // The oldest goes once the history is full.
    pub fn record(w: *Watch, e: Entry) void {
        if (w.count == MAX_ENTRIES) {
            std.mem.copyForwards(Entry, w.entries[0 .. MAX_ENTRIES - 1], w.entries[1..]);
            w.count -= 1;
            w.trimmed = true;
        }
        std.debug.assert(w.count < MAX_ENTRIES);
        w.entries[w.count] = e;
        w.count += 1;
    }

    pub fn history(w: *const Watch) []const Entry {
        return w.entries[0..w.count];
    }
};

pub const Added = enum { added, exists, full };

// One request's watches, with its own switches: watching off (nothing is recorded and
// nothing shows), the line hidden, and the cards open.
pub const Set = struct {
    ws: Text(ID_MAX) = .{},
    rid: Text(ID_MAX) = .{},
    loaded: bool = false,
    // What is in memory may be written over the file: it was read with the key (or there was
    // no file). Without the key the set lives in memory only, and a file it couldn't open is
    // never written over.
    persist: bool = false,
    off: bool = false,
    hidden: bool = false,
    cards: bool = false,
    watches: [MAX_WATCHES]Watch = undefined,
    count: u8 = 0,

    pub fn reset(s: *Set, ws: []const u8, rid: []const u8) void {
        s.* = .{};
        s.ws.set(ws);
        s.rid.set(rid);
        s.loaded = true;
    }

    pub fn is(s: *const Set, ws: []const u8, rid: []const u8) bool {
        if (!s.loaded) return false;
        return std.mem.eql(u8, s.ws.slice(), ws) and std.mem.eql(u8, s.rid.slice(), rid);
    }

    pub fn find(s: *const Set, path: []const u8) ?usize {
        for (s.watches[0..s.count], 0..) |*w, i| {
            if (std.mem.eql(u8, w.path.slice(), path)) return i;
        }
        return null;
    }

    pub fn add(s: *Set, path: []const u8) Added {
        if (path.len > PATH_MAX) return .full;
        if (s.find(path) != null) return .exists;
        if (s.count == MAX_WATCHES) return .full;
        s.watches[s.count] = .{};
        s.watches[s.count].path.set(path);
        s.count += 1;
        std.debug.assert(s.find(path) == s.count - 1);
        return .added;
    }

    pub fn remove(s: *Set, i: usize) void {
        std.debug.assert(i < s.count);
        var j = i;
        while (j + 1 < s.count) : (j += 1) s.watches[j] = s.watches[j + 1];
        s.count -= 1;
    }

    pub fn active(s: *const Set) []const Watch {
        return s.watches[0..s.count];
    }

    // Fold in what `mem` recorded while the file couldn't be read: its watches, its switches
    // and its sends newer than the file's last one.
    pub fn merge(s: *Set, mem: *const Set) void {
        std.debug.assert(s.is(mem.ws.slice(), mem.rid.slice()));
        s.off = mem.off;
        s.hidden = mem.hidden;
        s.cards = mem.cards;
        for (mem.active()) |*mw| {
            if (s.add(mw.path.slice()) == .full) continue;
            const w = &s.watches[s.find(mw.path.slice()).?];
            const floor = std.math.minInt(i64);
            const last: i64 = if (w.count > 0) w.entries[w.count - 1].at_ms else floor;
            for (mw.history()) |e| if (e.at_ms > last) w.record(e);
            if (mw.unit.n > 0) w.unit = mw.unit;
            if (mw.unit_path.n > 0) w.unit_path = mw.unit_path;
        }
    }
};

// What one send in a watch's history says next to the send before it.
pub const Step = struct {
    entry: *const Entry,
    first: bool,
    same: bool,
    number: ?Decimal,
    change: ?Decimal, // both sends numeric
    was_number: bool = false, // the send before had a number
    gap_ms: ?i64,
    per_minute: ?Decimal,
};

pub const MIN_RATE_GAP_MS = 1000;

// The send before `i` to compare it with: for a value, the last one that had a value (or the
// one just before, when none did); for a send without one, the one just before.
fn last_value_before(w: *const Watch, i: usize, state: State) usize {
    std.debug.assert(i > 0);
    std.debug.assert(i < w.count);
    if (state != .value) return i - 1;
    var j = i;
    while (j > 0) {
        j -= 1;
        if (w.entries[j].state == .value) return j;
    }
    return i - 1;
}

pub fn step(w: *const Watch, i: usize) Step {
    std.debug.assert(i < w.count);
    const e = &w.entries[i];
    const number = decimal.parse(e.value());
    var s: Step = .{
        .entry = e,
        .first = i == 0,
        .same = false,
        .number = number,
        .change = null,
        .gap_ms = null,
        .per_minute = null,
    };
    if (i == 0) return s;
    s.gap_ms = e.at_ms - w.entries[i - 1].at_ms;
    // A value is read against the last send that had one: after sends without it, the change
    // is still a change from the value seen before them.
    const before = &w.entries[last_value_before(w, i, e.state)];
    s.same = before.hash == e.hash;
    s.was_number = before.state == .value and decimal.parse(before.value()) != null;
    const was = decimal.parse(before.value()) orelse return s;
    const now = number orelse return s;
    s.change = decimal.sub(now, was);
    // Two sends under a second apart say nothing per minute but noise.
    const span = e.at_ms - before.at_ms;
    if (span < MIN_RATE_GAP_MS) return s;
    if (s.change) |c| s.per_minute = decimal.per_minute(c, span);
    return s;
}

// The newest send and what it says over the whole kept history.
pub const Summary = struct {
    last: Step,
    sends: u16,
    since_first: ?Decimal,
    never_changed: bool,
};

pub fn summary(w: *const Watch) ?Summary {
    if (w.count == 0) return null;
    const last = step(w, w.count - 1);
    const first = &w.entries[0];
    var never = true;
    for (w.history()) |*e| never = never and e.hash == first.hash;
    var since: ?Decimal = null;
    if (w.count > 1) if (last.number) |now| if (decimal.parse(first.value())) |was| {
        since = decimal.sub(now, was);
    };
    std.debug.assert(last.entry == &w.entries[w.count - 1]);
    return .{ .last = last, .sends = w.count, .since_first = since, .never_changed = never };
}

const testing = std.testing;

test "the history keeps its newest 200 sends and drops the oldest" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    var buf: [16]u8 = undefined;
    for (0..MAX_ENTRIES + 25) |i| {
        const v = try std.fmt.bufPrint(&buf, "{d}", .{i});
        w.record(Entry.of(@intCast(i * 1000), v));
    }
    try testing.expectEqual(@as(u16, MAX_ENTRIES), w.count);
    try testing.expectEqualStrings("25", w.entries[0].value());
    try testing.expectEqualStrings("224", w.entries[MAX_ENTRIES - 1].value());
    try testing.expectEqual(@as(i64, 25_000), w.entries[0].at_ms);
}

test "the history marks itself trimmed once it drops a send" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    for (0..MAX_ENTRIES) |i| w.record(Entry.of(@intCast(i), "1"));
    try testing.expect(!w.trimmed);
    w.record(Entry.of(MAX_ENTRIES, "2"));
    try testing.expect(w.trimmed);
}

test "what was watched in memory folds into the file's set, newer sends only" {
    const sets = try testing.allocator.alloc(Set, 2);
    defer testing.allocator.free(sets);
    const file = &sets[0];
    const mem = &sets[1];
    file.reset("ws", "r1");
    _ = file.add("a");
    file.watches[0].record(Entry.of(10, "1"));
    mem.reset("ws", "r1");
    mem.cards = true;
    _ = mem.add("a");
    mem.watches[0].record(Entry.of(5, "0"));
    mem.watches[0].record(Entry.of(20, "2"));
    _ = mem.add("b");
    mem.watches[1].record(Entry.of(20, "x"));
    file.merge(mem);
    try testing.expect(file.cards);
    try testing.expectEqual(@as(u16, 2), file.watches[0].count);
    try testing.expectEqualStrings("2", file.watches[0].entries[1].value());
    try testing.expectEqual(@as(u8, 2), file.count);
    try testing.expectEqual(@as(u16, 1), file.watches[1].count);
}

test "a request watches at most 8 values, each once" {
    const s = try testing.allocator.create(Set);
    defer testing.allocator.destroy(s);
    s.reset("ws", "r1");
    var buf: [16]u8 = undefined;
    for (0..MAX_WATCHES) |i| {
        const p = try std.fmt.bufPrint(&buf, "a[{d}]", .{i});
        try testing.expectEqual(Added.added, s.add(p));
    }
    try testing.expectEqual(Added.exists, s.add("a[3]"));
    try testing.expectEqual(Added.full, s.add("b"));
    s.remove(0);
    try testing.expectEqual(@as(u8, MAX_WATCHES - 1), s.count);
    try testing.expectEqualStrings("a[1]", s.watches[0].path.slice());
    try testing.expectEqual(Added.added, s.add("b"));
}

test "each send reads against the one before: change, gap and per minute" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.record(Entry.of(0, "139970142401.00"));
    w.record(Entry.of(60_000, "139970442401.00"));
    w.record(Entry.of(240_000, "139969242401.00"));
    w.record(Entry.of(360_000, "139968742401.00"));
    var buf: [96]u8 = undefined;
    const first = step(w, 0);
    try testing.expect(first.first);
    try testing.expect(first.change == null);
    const up = step(w, 1);
    try testing.expectEqualStrings("+300,000.00", decimal.format(&buf, up.change.?, true));
    try testing.expectEqual(@as(?i64, 60_000), up.gap_ms);
    try testing.expectEqualStrings("+300,000.00", decimal.format(&buf, up.per_minute.?, true));
    const down = step(w, 2);
    try testing.expectEqualStrings("-400,000.00", decimal.format(&buf, down.per_minute.?, true));
    const sum = summary(w).?;
    try testing.expectEqual(@as(u16, 4), sum.sends);
    try testing.expectEqualStrings("-500,000.00", decimal.format(&buf, sum.last.change.?, true));
    const pm = decimal.format(&buf, sum.last.per_minute.?, true);
    try testing.expectEqualStrings("-250,000.00", pm);
    try testing.expectEqualStrings("-1,400,000.00", decimal.format(&buf, sum.since_first.?, true));
    try testing.expect(!sum.never_changed);
}

test "after sends without the value, the change is from the last value seen" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.record(Entry.of(0, "10.00"));
    w.record(Entry.none(60_000, .missing));
    w.record(Entry.of(120_000, "12.50"));
    var buf: [96]u8 = undefined;
    const st = step(w, 2);
    try testing.expectEqualStrings("+2.50", decimal.format(&buf, st.change.?, true));
    try testing.expectEqual(@as(?i64, 60_000), st.gap_ms); // after the last send
    try testing.expectEqualStrings("+1.25", decimal.format(&buf, st.per_minute.?, true));
    try testing.expect(step(w, 1).change == null);
}

test "sends under a second apart have a change but no rate" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.record(Entry.of(10_000, "5.00"));
    w.record(Entry.of(10_400, "4.00"));
    const st = step(w, 1);
    try testing.expect(st.change != null);
    try testing.expect(st.per_minute == null);
}

test "a value that isn't a number says only whether it changed" {
    const w = try testing.allocator.create(Watch);
    defer testing.allocator.destroy(w);
    w.* = .{};
    w.record(Entry.of(0, "active"));
    w.record(Entry.of(1000, "active"));
    try testing.expect(step(w, 1).same);
    try testing.expect(step(w, 1).change == null);
    try testing.expect(summary(w).?.never_changed);
    w.record(Entry.of(2000, "frozen"));
    try testing.expect(!step(w, 2).same);
    try testing.expect(summary(w).?.since_first == null);
    // A long value is cut for showing, but a change past the cut still counts.
    var long_a: [VALUE_MAX + 8]u8 = undefined;
    @memset(&long_a, 'a');
    var long_b = long_a;
    long_b[VALUE_MAX + 7] = 'b';
    const ea = Entry.of(0, &long_a);
    const eb = Entry.of(0, &long_b);
    try testing.expectEqualStrings(ea.value(), eb.value());
    try testing.expect(ea.hash != eb.hash);
}

test "a unit with an invisible or reordering character, or that reads as digits, is none" {
    try std.testing.expect(unit_text("\u{200B}C") == null);
    try std.testing.expect(unit_text("C\u{202E}") == null);
    try std.testing.expect(unit_text("\u{2066}kg\u{2069}") == null);
    try std.testing.expect(unit_text("k\u{00AD}g") == null);
    try std.testing.expect(unit_text("\u{FEFF}%") == null);
    try std.testing.expect(unit_text(",000") == null);
    try std.testing.expect(unit_text(".5") == null);
    try std.testing.expect(unit_text("2x") == null);
    try std.testing.expectEqualStrings("°C", unit_text("°C").?);
    try std.testing.expectEqualStrings("km/h", unit_text("km/h").?);
}

test "a unit is short printable text, trimmed" {
    try testing.expectEqualStrings("\u{b0}C", unit_text(" \u{b0}C ").?);
    try testing.expectEqualStrings("%", unit_text("%").?);
    try testing.expectEqualStrings("km/h", unit_text("km/h").?);
    try testing.expectEqualStrings("\u{b5}s", unit_text("\u{b5}s").?);
    try testing.expectEqualStrings("kilowatthour", unit_text("kilowatthour").?);
    try testing.expect(unit_text("kilowatthours") == null);
    try testing.expect(unit_text("-5") == null);
    try testing.expect(unit_text("+3") == null);
    try testing.expect(unit_text("-") != null);
    try testing.expect(unit_text("") == null);
    try testing.expect(unit_text("   ") == null);
    try testing.expect(unit_text("a\nb") == null);
    try testing.expect(unit_text("a\tb") == null);
    try testing.expect(unit_text("a\x00") == null);
    try testing.expect(unit_text("a\x7f") == null);
    try testing.expect(unit_text("a\u{85}") == null);
    try testing.expect(unit_text("\xc3(") == null);
    try testing.expect(unit_text("\xff") == null);
}

test "a cut never splits a character" {
    const s = "ab\xc3\xa9"; // "abé"
    try testing.expectEqualStrings("ab", utf8_cut(s, 3));
    try testing.expectEqualStrings(s, utf8_cut(s, 4));
}
