const std = @import("std");

// An exact decimal: `units` / 10^`scale`. A watched value keeps its cents: "139968742401.00"
// is 13996874240100 at scale 2, and the change between two sends is integer math, never a
// float's guess.

pub const Decimal = struct {
    units: i128,
    scale: u8,

    pub fn sign(d: Decimal) i2 {
        if (d.units > 0) return 1;
        if (d.units < 0) return -1;
        return 0;
    }
};

pub const MAX_SCALE: u8 = 18;
const MAX_TEXT = 64; // longer text is not a number a person reads as one

comptime {
    std.debug.assert(MAX_SCALE < 38); // 10^scale fits an i128 with room for the units
    std.debug.assert(MAX_TEXT <= 255);
}

// A JSON number or a numeric string: an optional sign, digits, an optional fraction and an
// optional exponent. Anything else (spaces, grouping commas, hex, "NaN") is not a number.
pub fn parse(text: []const u8) ?Decimal {
    if (text.len == 0) return null;
    if (text.len > MAX_TEXT) return null;
    var p: usize = 0;
    const negative = text[0] == '-';
    if (text[0] == '-' or text[0] == '+') p = 1;
    var units: i128 = 0;
    var scale: i32 = 0;
    var digits: u32 = 0;
    var in_fraction = false;
    while (p < text.len) : (p += 1) {
        const ch = text[p];
        if (ch == '.') {
            if (in_fraction) return null;
            in_fraction = true;
            continue;
        }
        if (ch < '0' or ch > '9') break;
        units = push_digit(units, ch - '0') orelse return null;
        digits += 1;
        if (in_fraction) scale += 1;
    }
    if (digits == 0) return null;
    if (p < text.len) scale -= exponent(text[p..]) orelse return null;
    std.debug.assert(units >= 0);
    return normalized(if (negative) -units else units, scale);
}

fn push_digit(units: i128, digit: u8) ?i128 {
    std.debug.assert(digit < 10);
    const times = @mulWithOverflow(units, 10);
    if (times[1] != 0) return null;
    const plus = @addWithOverflow(times[0], digit);
    if (plus[1] != 0) return null;
    return plus[0];
}

// "e5", "E-3", "e+2": the power of ten, small enough to matter for money and counts.
fn exponent(tail: []const u8) ?i32 {
    std.debug.assert(tail.len > 0);
    if (tail[0] != 'e' and tail[0] != 'E') return null;
    const n = std.fmt.parseInt(i32, tail[1..], 10) catch return null;
    if (n > 36 or n < -36) return null;
    return n;
}

// A negative scale (a positive exponent past the fraction) moves into the units.
fn normalized(units: i128, scale: i32) ?Decimal {
    if (scale > MAX_SCALE) return null;
    if (scale >= 0) return .{ .units = units, .scale = @intCast(scale) };
    const grown = rescale(units, @intCast(-scale)) orelse return null;
    return .{ .units = grown, .scale = 0 };
}

fn rescale(units: i128, by: u8) ?i128 {
    std.debug.assert(by <= 38);
    var u = units;
    var i: u8 = 0;
    while (i < by) : (i += 1) {
        const r = @mulWithOverflow(u, 10);
        if (r[1] != 0) return null;
        u = r[0];
    }
    return u;
}

fn aligned(d: Decimal, scale: u8) ?i128 {
    std.debug.assert(scale >= d.scale);
    return rescale(d.units, scale - d.scale);
}

// a - b, at the finer of the two scales. Null when it would not fit.
pub fn sub(a: Decimal, b: Decimal) ?Decimal {
    const scale = @max(a.scale, b.scale);
    const au = aligned(a, scale) orelse return null;
    const bu = aligned(b, scale) orelse return null;
    const r = @subWithOverflow(au, bu);
    if (r[1] != 0) return null;
    const out: Decimal = .{ .units = r[0], .scale = scale };
    std.debug.assert(out.scale <= MAX_SCALE);
    return out;
}

// The change `d` spread over `gap_ms`, per minute, at d's scale, rounded half away from zero.
// Null with no time between the sends (two in the same millisecond say nothing per minute).
pub fn per_minute(d: Decimal, gap_ms: i64) ?Decimal {
    if (gap_ms <= 0) return null;
    const scaled = @mulWithOverflow(d.units, 60_000);
    if (scaled[1] != 0) return null;
    const gap: i128 = gap_ms;
    var q = @divTrunc(scaled[0], gap);
    const r = @rem(scaled[0], gap);
    const rest: i128 = @intCast(@abs(r));
    if (rest * 2 >= gap) q += if (r < 0) -1 else 1;
    std.debug.assert(gap > 0);
    return .{ .units = q, .scale = d.scale };
}

// "1,234,567.89" (a comma every three digits, a point before the fraction). `signed` puts a
// "+" before a positive value, for a change.
pub fn format(buf: []u8, d: Decimal, signed: bool) []const u8 {
    std.debug.assert(buf.len >= 64);
    std.debug.assert(d.scale <= MAX_SCALE);
    var digits_buf: [48]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{@abs(d.units)}) catch unreachable;
    // At least one digit before the point: 5 at scale 2 reads 0.05.
    var padded: [48]u8 = undefined;
    const need = @as(usize, d.scale) + 1;
    const zeros = if (digits.len < need) need - digits.len else 0;
    @memset(padded[0..zeros], '0');
    @memcpy(padded[zeros..][0..digits.len], digits);
    const all = padded[0 .. zeros + digits.len];
    const whole = all[0 .. all.len - d.scale];
    var n: usize = 0;
    if (d.units < 0) {
        buf[n] = '-';
        n += 1;
    } else if (signed and d.units > 0) {
        buf[n] = '+';
        n += 1;
    }
    for (whole, 0..) |ch, i| {
        if (i > 0 and (whole.len - i) % 3 == 0) {
            buf[n] = ',';
            n += 1;
        }
        buf[n] = ch;
        n += 1;
    }
    if (d.scale > 0) {
        buf[n] = '.';
        n += 1;
        @memcpy(buf[n..][0..d.scale], all[whole.len..]);
        n += d.scale;
    }
    return buf[0..n];
}

const testing = std.testing;

fn expect_format(want: []const u8, d: Decimal, signed: bool) !void {
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings(want, format(&buf, d, signed));
}

test "a balance with cents parses exactly and keeps its cents" {
    const d = parse("139968742401.00").?;
    try testing.expectEqual(@as(i128, 13996874240100), d.units);
    try testing.expectEqual(@as(u8, 2), d.scale);
    try expect_format("139,968,742,401.00", d, false);
    try expect_format("-0.05", parse("-0.05").?, false);
    try expect_format("0", parse("0").?, false);
    try expect_format("1,000", parse("1e3").?, false);
    try expect_format("0.0012", parse("1.2E-3").?, false);
}

test "what is not a plain number does not parse" {
    try testing.expect(parse("") == null);
    try testing.expect(parse("-") == null);
    try testing.expect(parse("1,000") == null);
    try testing.expect(parse(" 12") == null);
    try testing.expect(parse("12 ") == null);
    try testing.expect(parse("1.2.3") == null);
    try testing.expect(parse("0x1F") == null);
    try testing.expect(parse("NaN") == null);
    try testing.expect(parse("1e999") == null);
    try testing.expect(parse("10000000000000000000000000000000000000000") == null); // past an i128
}

test "the change between two sends is exact, cents and signs included" {
    const before = parse("139968742901.00").?;
    const after = parse("139968742401.00").?;
    const down = sub(after, before).?;
    try expect_format("-500.00", down, true);
    try expect_format("+500.00", sub(before, after).?, true);
    try expect_format("0.00", sub(after, after).?, true);
    // A float would make this 0.30000000000000004.
    try expect_format("0.3", sub(parse("0.4").?, parse("0.1").?).?, false);
    // Different scales align to the finer one.
    try expect_format("-10.25", sub(parse("-10").?, parse("0.25").?).?, false);
    try expect_format("5.5", sub(parse("-0.5").?, parse("-6").?).?, false);
}

test "per minute spreads a change over the gap and rounds half away from zero" {
    const d = parse("-500.00").?;
    try expect_format("-250.00", per_minute(d, 120_000).?, true); // 2 minutes
    try expect_format("+300.00", per_minute(parse("300.00").?, 60_000).?, true);
    try expect_format("+0.01", per_minute(parse("0.01").?, 90_000).?, true); // 0.00667 rounds up
    try expect_format("-0.01", per_minute(parse("-0.01").?, 90_000).?, true);
    try expect_format("+1", per_minute(parse("1").?, 120_000).?, true); // 0.5 rounds away
    try expect_format("+30,000", per_minute(parse("1000").?, 2_000).?, true); // two seconds
    try testing.expect(per_minute(d, 0) == null);
    try testing.expect(per_minute(d, -5) == null);
}
