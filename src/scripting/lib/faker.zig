// dover.faker: procedural test data. Names are built from consonant/vowel syllables rather than
// a word list, so two small letter tables give pronounceable names with never three consonants in
// a row. One CSPRNG read per call feeds a byte cursor; nothing is allocated.

const std = @import("std");
const talas = @import("talas");
const c = @import("common.zig");
const uuid = @import("uuid.zig");

const CONS = "bcdfghjklmnprstvwyz"; // pronounceable consonants (q/x dropped: awkward standalone)
const VOWELS = "aeiou";

pub fn register(eng: *talas.Engine) !void {
    const obj = try eng.make_object();
    try eng.set_property(obj, "firstName", talas.Value.from_native(first_name));
    try eng.set_property(obj, "lastName", talas.Value.from_native(last_name));
    try eng.set_property(obj, "name", talas.Value.from_native(name));
    try eng.set_property(obj, "email", talas.Value.from_native(email));
    try eng.set_property(obj, "word", talas.Value.from_native(word));
    try eng.set_property(obj, "number", talas.Value.from_native(number));
    try eng.set_property(obj, "bool", talas.Value.from_native(boolean));
    try eng.set_property(obj, "uuid", talas.Value.from_native(uuid.v4));
    try eng.define_global("__faker", obj);
}

// A byte cursor over one CSPRNG read; refills only if a call needs more than 32 bytes (rare).
const Rng = struct {
    buf: [32]u8 = undefined,
    pos: usize = 32, // >= len forces the first fill
    fn byte(self: *Rng) u8 {
        if (self.pos >= self.buf.len) {
            c.fill_random(&self.buf);
            self.pos = 0;
        }
        defer self.pos += 1;
        return self.buf[self.pos];
    }
    fn below(self: *Rng, n: usize) usize {
        return self.byte() % n;
    }
    fn pick(self: *Rng, table: []const u8) u8 {
        return table[self.byte() % table.len];
    }
};

// A pronounceable token: syllables of consonant+vowel, an occasional coda consonant, an occasional
// trailing consonant. A consonant is always followed by a vowel, so two consonants can only meet at
// a syllable boundary (coda + next onset), never three. Lowercase; the caller capitalises.
fn token(rng: *Rng, dst: []u8, min_syl: usize, max_syl: usize) []u8 {
    var len: usize = 0;
    const syllables = min_syl + rng.below(max_syl - min_syl + 1);
    const vowel_start = rng.below(5) == 0; // ~20% begin on a vowel (Ada, Otis)
    var i: usize = 0;
    while (i < syllables) : (i += 1) {
        if (i == 0 and vowel_start) {
            dst[len] = rng.pick(VOWELS);
            len += 1;
        } else {
            dst[len] = rng.pick(CONS);
            len += 1;
            dst[len] = rng.pick(VOWELS);
            len += 1;
        }
        if (i + 1 < syllables and rng.below(4) == 0) { // coda consonant (never on the last syllable)
            dst[len] = rng.pick(CONS);
            len += 1;
        }
    }
    if (rng.below(3) == 0) { // trailing consonant
        dst[len] = rng.pick(CONS);
        len += 1;
    }
    return dst[0..len];
}

fn capital(rng: *Rng, dst: []u8, min_syl: usize, max_syl: usize) []u8 {
    const t = token(rng, dst, min_syl, max_syl);
    t[0] = std.ascii.toUpper(t[0]);
    return t;
}

fn first_name(ctx: *anyopaque, _: c.Value, _: []const c.Value) c.Value {
    const h = c.host(ctx);
    var rng = Rng{};
    var buf: [16]u8 = undefined;
    return h.make_string(capital(&rng, &buf, 2, 3)) orelse c.Value.undef;
}
fn last_name(ctx: *anyopaque, _: c.Value, _: []const c.Value) c.Value {
    const h = c.host(ctx);
    var rng = Rng{};
    var buf: [16]u8 = undefined;
    return h.make_string(capital(&rng, &buf, 2, 3)) orelse c.Value.undef;
}
fn word(ctx: *anyopaque, _: c.Value, _: []const c.Value) c.Value {
    const h = c.host(ctx);
    var rng = Rng{};
    var buf: [16]u8 = undefined;
    return h.make_string(token(&rng, &buf, 2, 3)) orelse c.Value.undef;
}

fn name(ctx: *anyopaque, _: c.Value, _: []const c.Value) c.Value {
    const h = c.host(ctx);
    var rng = Rng{};
    var buf: [40]u8 = undefined;
    const first = capital(&rng, buf[0..16], 2, 3);
    buf[first.len] = ' ';
    const last = capital(&rng, buf[first.len + 1 ..], 2, 3);
    return h.make_string(buf[0 .. first.len + 1 + last.len]) orelse c.Value.undef;
}

// Derived from two generated tokens + a separator + an optional number, at a generated domain. A
// plain generator so the template engine ({{$randomEmail}}) reuses it, not only the script native.
pub fn email_string(arena: std.mem.Allocator) []const u8 {
    var rng = Rng{};
    var fb: [16]u8 = undefined;
    var lb: [16]u8 = undefined;
    var db: [16]u8 = undefined;
    const first = token(&rng, &fb, 2, 3);
    const last = token(&rng, &lb, 2, 3);
    const domain = token(&rng, &db, 2, 3);
    const seps = [_][]const u8{ ".", ".", ".", ".", "_", "-", "" }; // "." favored; "" (no separator) rare
    const tlds = [_][]const u8{ ".com", ".net", ".org", ".io" };
    const sep = seps[rng.below(seps.len)];
    const tld = tlds[rng.below(tlds.len)];
    const s = if (rng.below(4) == 0) // ~25% carry a number
        std.fmt.allocPrint(arena, "{s}{s}{s}{d}@{s}{s}", .{ first, sep, last, rng.byte(), domain, tld })
    else
        std.fmt.allocPrint(arena, "{s}{s}{s}@{s}{s}", .{ first, sep, last, domain, tld });
    return s catch "user@example.com";
}

fn email(ctx: *anyopaque, _: c.Value, _: []const c.Value) c.Value {
    const h = c.host(ctx);
    return h.make_string(email_string(h.arena)) orelse c.Value.undef;
}

// number(max?): a random integer in [0, max); max defaults to 1_000_000.
fn number(_: *anyopaque, _: c.Value, args: []const c.Value) c.Value {
    var max: u64 = 1_000_000;
    if (args.len > 0) {
        const n = args[0].as_number();
        if (n >= 1) max = @intFromFloat(@min(n, 1e15)); // NaN >= 1 is false, so a bad arg keeps the default
    }
    return c.Value.num(@floatFromInt(c.rand_below(max)));
}

fn boolean(_: *anyopaque, _: c.Value, _: []const c.Value) c.Value {
    var b: [1]u8 = undefined;
    c.fill_random(&b);
    return c.Value.from_bool(b[0] & 1 == 1);
}
