const std = @import("std");

// HPACK header compression (RFC 7541). The decoder handles everything a server sends: indexed
// fields, literals (with/without indexing, never-indexed), the static + dynamic tables, dynamic
// table size updates, and Huffman-coded strings. The encoder is deliberately simple: indexed for
// an exact static-table hit, otherwise a literal-without-indexing in raw (non-Huffman) octets,
// which every server accepts. Both sides share the dynamic table on a Context.

pub const Field = struct { name: []const u8, value: []const u8 };

// Decode an N-bit-prefix integer (§5.1). `first` is the byte holding the prefix; `r` supplies
// continuation bytes. `n` is the prefix bit count (1..8).
fn decode_int(first: u8, n: u3, r: *Reader) !u64 {
    const prefix_max: u8 = @intCast((@as(u16, 1) << n) - 1);
    var value: u64 = first & prefix_max;
    if (value < prefix_max) return value;
    var m: u6 = 0;
    while (true) {
        const b = try r.byte();
        value += @as(u64, b & 0x7f) << m;
        if (b & 0x80 == 0) break;
        m += 7;
        if (m > 63) return error.HpackIntOverflow;
    }
    return value;
}

fn encode_int(out: *std.ArrayList(u8), a: std.mem.Allocator, prefix_bits: u3, prefix_top: u8, value: u64) !void {
    const prefix_max: u8 = @intCast((@as(u16, 1) << prefix_bits) - 1);
    if (value < prefix_max) {
        try out.append(a, prefix_top | @as(u8, @intCast(value)));
        return;
    }
    try out.append(a, prefix_top | prefix_max);
    var v = value - prefix_max;
    while (v >= 128) : (v >>= 7) try out.append(a, @as(u8, @intCast(v & 0x7f)) | 0x80);
    try out.append(a, @intCast(v));
}

// A string literal (§5.2): Huffman-coded or raw octets.
fn decode_str(first: u8, r: *Reader, a: std.mem.Allocator) ![]const u8 {
    const huffman = first & 0x80 != 0;
    const len = try decode_int(first, 7, r);
    const raw = try r.take(@intCast(len));
    return if (huffman) huffman_decode(raw, a) else a.dupe(u8, raw);
}

const Reader = struct {
    buf: []const u8,
    i: usize = 0,
    fn eof(self: *Reader) bool {
        return self.i >= self.buf.len;
    }
    fn byte(self: *Reader) !u8 {
        if (self.i >= self.buf.len) return error.HpackTruncated;
        defer self.i += 1;
        return self.buf[self.i];
    }
    fn take(self: *Reader, n: usize) ![]const u8 {
        if (self.i + n > self.buf.len) return error.HpackTruncated;
        defer self.i += n;
        return self.buf[self.i .. self.i + n];
    }
};

// The dynamic table, one per connection direction.
pub const Context = struct {
    gpa: std.mem.Allocator,
    entries: std.ArrayList(Field) = .empty, // newest at index 0; owns its bytes
    size: usize = 0, // current table size (sum of entry sizes)
    max_size: usize = 4096, // SETTINGS_HEADER_TABLE_SIZE

    pub fn init(gpa: std.mem.Allocator) Context {
        return .{ .gpa = gpa };
    }
    pub fn deinit(self: *Context) void {
        for (self.entries.items) |e| {
            self.gpa.free(e.name);
            self.gpa.free(e.value);
        }
        self.entries.deinit(self.gpa);
    }
    fn entry_size(f: Field) usize {
        return f.name.len + f.value.len + 32; // §4.1 overhead
    }
    fn set_max(self: *Context, m: usize) void {
        self.max_size = m;
        self.evict();
    }
    fn evict(self: *Context) void {
        while (self.size > self.max_size and self.entries.items.len > 0) {
            const old = self.entries.pop().?; // oldest is at the end
            self.size -= entry_size(old);
            self.gpa.free(old.name);
            self.gpa.free(old.value);
        }
    }
    fn add(self: *Context, name: []const u8, value: []const u8) !void {
        const f: Field = .{ .name = try self.gpa.dupe(u8, name), .value = try self.gpa.dupe(u8, value) };
        errdefer {
            self.gpa.free(f.name);
            self.gpa.free(f.value);
        }
        const sz = entry_size(f);
        if (sz > self.max_size) { // entry larger than the whole table: clears it, stores nothing
            self.gpa.free(f.name);
            self.gpa.free(f.value);
            while (self.entries.items.len > 0) {
                const old = self.entries.pop().?;
                self.size -= entry_size(old);
                self.gpa.free(old.name);
                self.gpa.free(old.value);
            }
            return;
        }
        try self.entries.insert(self.gpa, 0, f);
        self.size += sz;
        self.evict();
    }
    // Resolve a table index (1-based): the static table first, then the dynamic table.
    fn get(self: *Context, index: u64) !Field {
        if (index == 0) return error.HpackBadIndex;
        if (index <= static_table.len) return static_table[@intCast(index - 1)];
        const d = index - static_table.len - 1;
        if (d >= self.entries.items.len) return error.HpackBadIndex;
        return self.entries.items[@intCast(d)];
    }
};

// Decode a header block into `out`; the fields point into `arena`.
pub fn decode(ctx: *Context, arena: std.mem.Allocator, block: []const u8, out: *std.ArrayList(Field)) !void {
    var r: Reader = .{ .buf = block };
    while (!r.eof()) {
        const b = try r.byte();
        if (b & 0x80 != 0) { // §6.1 indexed
            const f = try ctx.get(try decode_int(b, 7, &r));
            try out.append(arena, .{ .name = try arena.dupe(u8, f.name), .value = try arena.dupe(u8, f.value) });
        } else if (b & 0x40 != 0) { // §6.2.1 literal, incremental indexing
            const f = try literal(ctx, arena, b, 6, &r);
            try ctx.add(f.name, f.value);
            try out.append(arena, f);
        } else if (b & 0x20 != 0) { // §6.3 dynamic table size update
            ctx.set_max(@intCast(try decode_int(b, 5, &r)));
        } else { // §6.2.2 without indexing / §6.2.3 never indexed (4-bit prefix, not added)
            try out.append(arena, try literal(ctx, arena, b, 4, &r));
        }
    }
}

// A literal field: the name is either an index into the tables or an inline string, then the value.
fn literal(ctx: *Context, arena: std.mem.Allocator, first: u8, prefix: u3, r: *Reader) !Field {
    const name_index = try decode_int(first, prefix, r);
    const name = if (name_index != 0)
        try arena.dupe(u8, (try ctx.get(name_index)).name)
    else
        try decode_str(try r.byte(), r, arena);
    const value = try decode_str(try r.byte(), r, arena);
    return .{ .name = name, .value = value };
}

pub fn encode(a: std.mem.Allocator, out: *std.ArrayList(u8), fields: []const Field) !void {
    for (fields) |f| {
        if (static_index_exact(f)) |idx| {
            try encode_int(out, a, 7, 0x80, idx); // indexed
        } else if (static_index_name(f.name)) |idx| {
            try encode_int(out, a, 4, 0x00, idx); // literal without indexing, name indexed
            try encode_str(a, out, f.value);
        } else {
            try out.append(a, 0x00); // literal without indexing, new name (name index = 0)
            try encode_str(a, out, f.name);
            try encode_str(a, out, f.value);
        }
    }
}

fn encode_str(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try encode_int(out, a, 7, 0x00, s.len); // H bit 0: raw octets
    try out.appendSlice(a, s);
}

fn static_index_exact(f: Field) ?u64 {
    for (static_table, 0..) |e, i| {
        if (std.mem.eql(u8, e.name, f.name) and std.mem.eql(u8, e.value, f.value)) return i + 1;
    }
    return null;
}
fn static_index_name(name: []const u8) ?u64 {
    for (static_table, 0..) |e, i| {
        if (std.mem.eql(u8, e.name, name)) return i + 1;
    }
    return null;
}

const HuffSym = struct { code: u32, bits: u5 };

fn huffman_decode(input: []const u8, a: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var acc: u64 = 0; // bit accumulator (MSB-first)
    var nbits: u6 = 0;
    for (input) |byte| {
        acc = (acc << 8) | byte;
        nbits += 8;
        // Try to peel symbols off the top of the accumulator.
        while (nbits >= 5) {
            const matched = huffman_match(acc, nbits) orelse break;
            if (matched.sym == 256) return error.HpackHuffmanEos; // EOS must not appear
            try out.append(a, @intCast(matched.sym));
            nbits -= matched.bits;
        }
    }
    // Remaining bits (< 8) must be the EOS prefix (all ones): padding.
    if (nbits > 7) return error.HpackHuffmanPadding;
    if (nbits > 0) {
        const pad = (acc & ((@as(u64, 1) << nbits) - 1));
        if (pad != (@as(u64, 1) << nbits) - 1) return error.HpackHuffmanPadding;
    }
    return out.toOwnedSlice(a);
}

const Match = struct { sym: u16, bits: u5 };

// A length-indexed view of the Huffman table, derived at comptime so a symbol decodes in one pass
// over the code lengths instead of a linear scan of all 257 codes. It leans on the RFC 7541 code
// being canonical (codes of a given length are consecutive integers, assigned in ascending symbol
// order); the build asserts that, so a non-canonical table fails compilation rather than silently
// miscompiling. The runtime path reads only `huff`, so `huffman_table` drops from the binary via DCE.
const HuffTables = struct {
    symbols: [huffman_table.len]u16, // symbols grouped by code length, ascending within each group
    first_code: [31]u32, // smallest code of each length
    count: [31]u16, // how many codes have each length
    offset: [31]u16, // where each length's group begins in `symbols`
    min_len: u6,
    max_len: u6,
};

const huff: HuffTables = blk: {
    @setEvalBranchQuota(100000);
    var t: HuffTables = .{
        .symbols = undefined,
        .first_code = @splat(0),
        .count = @splat(0),
        .offset = @splat(0),
        .min_len = 63,
        .max_len = 0,
    };
    for (huffman_table) |s| t.count[s.bits] += 1;
    var off: u16 = 0;
    for (0..31) |len| {
        t.offset[len] = off;
        if (t.count[len] == 0) continue;
        if (len < t.min_len) t.min_len = @intCast(len);
        if (len > t.max_len) t.max_len = @intCast(len);
        var min_code: u32 = std.math.maxInt(u32);
        for (huffman_table, 0..) |s, sym| if (s.bits == len) {
            t.symbols[off] = @intCast(sym);
            off += 1;
            if (s.code < min_code) min_code = s.code;
        };
        t.first_code[len] = min_code;
        // Codes of this length must be min_code, min_code+1, ... in ascending symbol order.
        var expect: u32 = min_code;
        var k: u16 = t.offset[len];
        while (k < off) : (k += 1) {
            if (huffman_table[t.symbols[k]].code != expect)
                @compileError("HPACK Huffman table is not canonical; decode-by-length is invalid");
            expect += 1;
        }
    }
    break :blk t;
};

fn huffman_match(acc: u64, nbits: u6) ?Match {
    // The top `nbits` bits of `acc` are the pending stream (MSB first). Try each code length in
    // ascending order: the len-bit prefix that lands inside a length's contiguous code range is
    // that length's symbol. Running out of bits before a match means "read more input".
    var len: u6 = huff.min_len;
    while (len <= huff.max_len) : (len += 1) {
        if (nbits < len) return null;
        const cur = @as(u32, @truncate(acc >> @intCast(nbits - len))) & ((@as(u32, 1) << @intCast(len)) - 1);
        const base = huff.first_code[len];
        if (huff.count[len] != 0 and cur >= base and cur - base < huff.count[len]) {
            return .{ .sym = huff.symbols[huff.offset[len] + @as(u16, @intCast(cur - base))], .bits = @intCast(len) };
        }
    }
    return null;
}

const static_table = [_]Field{
    .{ .name = ":authority", .value = "" },
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":method", .value = "POST" },
    .{ .name = ":path", .value = "/" },
    .{ .name = ":path", .value = "/index.html" },
    .{ .name = ":scheme", .value = "http" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":status", .value = "200" },
    .{ .name = ":status", .value = "204" },
    .{ .name = ":status", .value = "206" },
    .{ .name = ":status", .value = "304" },
    .{ .name = ":status", .value = "400" },
    .{ .name = ":status", .value = "404" },
    .{ .name = ":status", .value = "500" },
    .{ .name = "accept-charset", .value = "" },
    .{ .name = "accept-encoding", .value = "gzip, deflate" },
    .{ .name = "accept-language", .value = "" },
    .{ .name = "accept-ranges", .value = "" },
    .{ .name = "accept", .value = "" },
    .{ .name = "access-control-allow-origin", .value = "" },
    .{ .name = "age", .value = "" },
    .{ .name = "allow", .value = "" },
    .{ .name = "authorization", .value = "" },
    .{ .name = "cache-control", .value = "" },
    .{ .name = "content-disposition", .value = "" },
    .{ .name = "content-encoding", .value = "" },
    .{ .name = "content-language", .value = "" },
    .{ .name = "content-length", .value = "" },
    .{ .name = "content-location", .value = "" },
    .{ .name = "content-range", .value = "" },
    .{ .name = "content-type", .value = "" },
    .{ .name = "cookie", .value = "" },
    .{ .name = "date", .value = "" },
    .{ .name = "etag", .value = "" },
    .{ .name = "expect", .value = "" },
    .{ .name = "expires", .value = "" },
    .{ .name = "from", .value = "" },
    .{ .name = "host", .value = "" },
    .{ .name = "if-match", .value = "" },
    .{ .name = "if-modified-since", .value = "" },
    .{ .name = "if-none-match", .value = "" },
    .{ .name = "if-range", .value = "" },
    .{ .name = "if-unmodified-since", .value = "" },
    .{ .name = "last-modified", .value = "" },
    .{ .name = "link", .value = "" },
    .{ .name = "location", .value = "" },
    .{ .name = "max-forwards", .value = "" },
    .{ .name = "proxy-authenticate", .value = "" },
    .{ .name = "proxy-authorization", .value = "" },
    .{ .name = "range", .value = "" },
    .{ .name = "referer", .value = "" },
    .{ .name = "refresh", .value = "" },
    .{ .name = "retry-after", .value = "" },
    .{ .name = "server", .value = "" },
    .{ .name = "set-cookie", .value = "" },
    .{ .name = "strict-transport-security", .value = "" },
    .{ .name = "transfer-encoding", .value = "" },
    .{ .name = "user-agent", .value = "" },
    .{ .name = "vary", .value = "" },
    .{ .name = "via", .value = "" },
    .{ .name = "www-authenticate", .value = "" },
};

// RFC 7541 Appendix B: (code, bit length) per symbol 0..256 (256 = EOS).
const huffman_table = [_]HuffSym{
    .{ .code = 0x1ff8, .bits = 13 },    .{ .code = 0x7fffd8, .bits = 23 },   .{ .code = 0xfffffe2, .bits = 28 },  .{ .code = 0xfffffe3, .bits = 28 },
    .{ .code = 0xfffffe4, .bits = 28 }, .{ .code = 0xfffffe5, .bits = 28 },  .{ .code = 0xfffffe6, .bits = 28 },  .{ .code = 0xfffffe7, .bits = 28 },
    .{ .code = 0xfffffe8, .bits = 28 }, .{ .code = 0xffffea, .bits = 24 },   .{ .code = 0x3ffffffc, .bits = 30 }, .{ .code = 0xfffffe9, .bits = 28 },
    .{ .code = 0xfffffea, .bits = 28 }, .{ .code = 0x3ffffffd, .bits = 30 }, .{ .code = 0xfffffeb, .bits = 28 },  .{ .code = 0xfffffec, .bits = 28 },
    .{ .code = 0xfffffed, .bits = 28 }, .{ .code = 0xfffffee, .bits = 28 },  .{ .code = 0xfffffef, .bits = 28 },  .{ .code = 0xffffff0, .bits = 28 },
    .{ .code = 0xffffff1, .bits = 28 }, .{ .code = 0xffffff2, .bits = 28 },  .{ .code = 0x3ffffffe, .bits = 30 }, .{ .code = 0xffffff3, .bits = 28 },
    .{ .code = 0xffffff4, .bits = 28 }, .{ .code = 0xffffff5, .bits = 28 },  .{ .code = 0xffffff6, .bits = 28 },  .{ .code = 0xffffff7, .bits = 28 },
    .{ .code = 0xffffff8, .bits = 28 }, .{ .code = 0xffffff9, .bits = 28 },  .{ .code = 0xffffffa, .bits = 28 },  .{ .code = 0xffffffb, .bits = 28 },
    .{ .code = 0x14, .bits = 6 },       .{ .code = 0x3f8, .bits = 10 },      .{ .code = 0x3f9, .bits = 10 },      .{ .code = 0xffa, .bits = 12 },
    .{ .code = 0x1ff9, .bits = 13 },    .{ .code = 0x15, .bits = 6 },        .{ .code = 0xf8, .bits = 8 },        .{ .code = 0x7fa, .bits = 11 },
    .{ .code = 0x3fa, .bits = 10 },     .{ .code = 0x3fb, .bits = 10 },      .{ .code = 0xf9, .bits = 8 },        .{ .code = 0x7fb, .bits = 11 },
    .{ .code = 0xfa, .bits = 8 },       .{ .code = 0x16, .bits = 6 },        .{ .code = 0x17, .bits = 6 },        .{ .code = 0x18, .bits = 6 },
    .{ .code = 0x0, .bits = 5 },        .{ .code = 0x1, .bits = 5 },         .{ .code = 0x2, .bits = 5 },         .{ .code = 0x19, .bits = 6 },
    .{ .code = 0x1a, .bits = 6 },       .{ .code = 0x1b, .bits = 6 },        .{ .code = 0x1c, .bits = 6 },        .{ .code = 0x1d, .bits = 6 },
    .{ .code = 0x1e, .bits = 6 },       .{ .code = 0x1f, .bits = 6 },        .{ .code = 0x5c, .bits = 7 },        .{ .code = 0xfb, .bits = 8 },
    .{ .code = 0x7ffc, .bits = 15 },    .{ .code = 0x20, .bits = 6 },        .{ .code = 0xffb, .bits = 12 },      .{ .code = 0x3fc, .bits = 10 },
    .{ .code = 0x1ffa, .bits = 13 },    .{ .code = 0x21, .bits = 6 },        .{ .code = 0x5d, .bits = 7 },        .{ .code = 0x5e, .bits = 7 },
    .{ .code = 0x5f, .bits = 7 },       .{ .code = 0x60, .bits = 7 },        .{ .code = 0x61, .bits = 7 },        .{ .code = 0x62, .bits = 7 },
    .{ .code = 0x63, .bits = 7 },       .{ .code = 0x64, .bits = 7 },        .{ .code = 0x65, .bits = 7 },        .{ .code = 0x66, .bits = 7 },
    .{ .code = 0x67, .bits = 7 },       .{ .code = 0x68, .bits = 7 },        .{ .code = 0x69, .bits = 7 },        .{ .code = 0x6a, .bits = 7 },
    .{ .code = 0x6b, .bits = 7 },       .{ .code = 0x6c, .bits = 7 },        .{ .code = 0x6d, .bits = 7 },        .{ .code = 0x6e, .bits = 7 },
    .{ .code = 0x6f, .bits = 7 },       .{ .code = 0x70, .bits = 7 },        .{ .code = 0x71, .bits = 7 },        .{ .code = 0x72, .bits = 7 },
    .{ .code = 0xfc, .bits = 8 },       .{ .code = 0x73, .bits = 7 },        .{ .code = 0xfd, .bits = 8 },        .{ .code = 0x1ffb, .bits = 13 },
    .{ .code = 0x7fff0, .bits = 19 },   .{ .code = 0x1ffc, .bits = 13 },     .{ .code = 0x3ffc, .bits = 14 },     .{ .code = 0x22, .bits = 6 },
    .{ .code = 0x7ffd, .bits = 15 },    .{ .code = 0x3, .bits = 5 },         .{ .code = 0x23, .bits = 6 },        .{ .code = 0x4, .bits = 5 },
    .{ .code = 0x24, .bits = 6 },       .{ .code = 0x5, .bits = 5 },         .{ .code = 0x25, .bits = 6 },        .{ .code = 0x26, .bits = 6 },
    .{ .code = 0x27, .bits = 6 },       .{ .code = 0x6, .bits = 5 },         .{ .code = 0x74, .bits = 7 },        .{ .code = 0x75, .bits = 7 },
    .{ .code = 0x28, .bits = 6 },       .{ .code = 0x29, .bits = 6 },        .{ .code = 0x2a, .bits = 6 },        .{ .code = 0x7, .bits = 5 },
    .{ .code = 0x2b, .bits = 6 },       .{ .code = 0x76, .bits = 7 },        .{ .code = 0x2c, .bits = 6 },        .{ .code = 0x8, .bits = 5 },
    .{ .code = 0x9, .bits = 5 },        .{ .code = 0x2d, .bits = 6 },        .{ .code = 0x77, .bits = 7 },        .{ .code = 0x78, .bits = 7 },
    .{ .code = 0x79, .bits = 7 },       .{ .code = 0x7a, .bits = 7 },        .{ .code = 0x7b, .bits = 7 },        .{ .code = 0x7ffe, .bits = 15 },
    .{ .code = 0x7fc, .bits = 11 },     .{ .code = 0x3ffd, .bits = 14 },     .{ .code = 0x1ffd, .bits = 13 },     .{ .code = 0xffffffc, .bits = 28 },
    .{ .code = 0xfffe6, .bits = 20 },   .{ .code = 0x3fffd2, .bits = 22 },   .{ .code = 0xfffe7, .bits = 20 },    .{ .code = 0xfffe8, .bits = 20 },
    .{ .code = 0x3fffd3, .bits = 22 },  .{ .code = 0x3fffd4, .bits = 22 },   .{ .code = 0x3fffd5, .bits = 22 },   .{ .code = 0x7fffd9, .bits = 23 },
    .{ .code = 0x3fffd6, .bits = 22 },  .{ .code = 0x7fffda, .bits = 23 },   .{ .code = 0x7fffdb, .bits = 23 },   .{ .code = 0x7fffdc, .bits = 23 },
    .{ .code = 0x7fffdd, .bits = 23 },  .{ .code = 0x7fffde, .bits = 23 },   .{ .code = 0xffffeb, .bits = 24 },   .{ .code = 0x7fffdf, .bits = 23 },
    .{ .code = 0xffffec, .bits = 24 },  .{ .code = 0xffffed, .bits = 24 },   .{ .code = 0x3fffd7, .bits = 22 },   .{ .code = 0x7fffe0, .bits = 23 },
    .{ .code = 0xffffee, .bits = 24 },  .{ .code = 0x7fffe1, .bits = 23 },   .{ .code = 0x7fffe2, .bits = 23 },   .{ .code = 0x7fffe3, .bits = 23 },
    .{ .code = 0x7fffe4, .bits = 23 },  .{ .code = 0x1fffdc, .bits = 21 },   .{ .code = 0x3fffd8, .bits = 22 },   .{ .code = 0x7fffe5, .bits = 23 },
    .{ .code = 0x3fffd9, .bits = 22 },  .{ .code = 0x7fffe6, .bits = 23 },   .{ .code = 0x7fffe7, .bits = 23 },   .{ .code = 0xffffef, .bits = 24 },
    .{ .code = 0x3fffda, .bits = 22 },  .{ .code = 0x1fffdd, .bits = 21 },   .{ .code = 0xfffe9, .bits = 20 },    .{ .code = 0x3fffdb, .bits = 22 },
    .{ .code = 0x3fffdc, .bits = 22 },  .{ .code = 0x7fffe8, .bits = 23 },   .{ .code = 0x7fffe9, .bits = 23 },   .{ .code = 0x1fffde, .bits = 21 },
    .{ .code = 0x7fffea, .bits = 23 },  .{ .code = 0x3fffdd, .bits = 22 },   .{ .code = 0x3fffde, .bits = 22 },   .{ .code = 0xfffff0, .bits = 24 },
    .{ .code = 0x1fffdf, .bits = 21 },  .{ .code = 0x3fffdf, .bits = 22 },   .{ .code = 0x7fffeb, .bits = 23 },   .{ .code = 0x7fffec, .bits = 23 },
    .{ .code = 0x1fffe0, .bits = 21 },  .{ .code = 0x1fffe1, .bits = 21 },   .{ .code = 0x3fffe0, .bits = 22 },   .{ .code = 0x1fffe2, .bits = 21 },
    .{ .code = 0x7fffed, .bits = 23 },  .{ .code = 0x3fffe1, .bits = 22 },   .{ .code = 0x7fffee, .bits = 23 },   .{ .code = 0x7fffef, .bits = 23 },
    .{ .code = 0xfffea, .bits = 20 },   .{ .code = 0x3fffe2, .bits = 22 },   .{ .code = 0x3fffe3, .bits = 22 },   .{ .code = 0x3fffe4, .bits = 22 },
    .{ .code = 0x7ffff0, .bits = 23 },  .{ .code = 0x3fffe5, .bits = 22 },   .{ .code = 0x3fffe6, .bits = 22 },   .{ .code = 0x7ffff1, .bits = 23 },
    .{ .code = 0x3ffffe0, .bits = 26 }, .{ .code = 0x3ffffe1, .bits = 26 },  .{ .code = 0xfffeb, .bits = 20 },    .{ .code = 0x7fff1, .bits = 19 },
    .{ .code = 0x3fffe7, .bits = 22 },  .{ .code = 0x7ffff2, .bits = 23 },   .{ .code = 0x3fffe8, .bits = 22 },   .{ .code = 0x1ffffec, .bits = 25 },
    .{ .code = 0x3ffffe2, .bits = 26 }, .{ .code = 0x3ffffe3, .bits = 26 },  .{ .code = 0x3ffffe4, .bits = 26 },  .{ .code = 0x7ffffde, .bits = 27 },
    .{ .code = 0x7ffffdf, .bits = 27 }, .{ .code = 0x3ffffe5, .bits = 26 },  .{ .code = 0xfffff1, .bits = 24 },   .{ .code = 0x1ffffed, .bits = 25 },
    .{ .code = 0x7fff2, .bits = 19 },   .{ .code = 0x1fffe3, .bits = 21 },   .{ .code = 0x3ffffe6, .bits = 26 },  .{ .code = 0x7ffffe0, .bits = 27 },
    .{ .code = 0x7ffffe1, .bits = 27 }, .{ .code = 0x3ffffe7, .bits = 26 },  .{ .code = 0x7ffffe2, .bits = 27 },  .{ .code = 0xfffff2, .bits = 24 },
    .{ .code = 0x1fffe4, .bits = 21 },  .{ .code = 0x1fffe5, .bits = 21 },   .{ .code = 0x3ffffe8, .bits = 26 },  .{ .code = 0x3ffffe9, .bits = 26 },
    .{ .code = 0xffffffd, .bits = 28 }, .{ .code = 0x7ffffe3, .bits = 27 },  .{ .code = 0x7ffffe4, .bits = 27 },  .{ .code = 0x7ffffe5, .bits = 27 },
    .{ .code = 0xfffec, .bits = 20 },   .{ .code = 0xfffff3, .bits = 24 },   .{ .code = 0xfffed, .bits = 20 },    .{ .code = 0x1fffe6, .bits = 21 },
    .{ .code = 0x3fffe9, .bits = 22 },  .{ .code = 0x1fffe7, .bits = 21 },   .{ .code = 0x1fffe8, .bits = 21 },   .{ .code = 0x7ffff3, .bits = 23 },
    .{ .code = 0x3fffea, .bits = 22 },  .{ .code = 0x3fffeb, .bits = 22 },   .{ .code = 0x1ffffee, .bits = 25 },  .{ .code = 0x1ffffef, .bits = 25 },
    .{ .code = 0xfffff4, .bits = 24 },  .{ .code = 0xfffff5, .bits = 24 },   .{ .code = 0x3ffffea, .bits = 26 },  .{ .code = 0x7ffff4, .bits = 23 },
    .{ .code = 0x3ffffeb, .bits = 26 }, .{ .code = 0x7ffffe6, .bits = 27 },  .{ .code = 0x3ffffec, .bits = 26 },  .{ .code = 0x3ffffed, .bits = 26 },
    .{ .code = 0x7ffffe7, .bits = 27 }, .{ .code = 0x7ffffe8, .bits = 27 },  .{ .code = 0x7ffffe9, .bits = 27 },  .{ .code = 0x7ffffea, .bits = 27 },
    .{ .code = 0x7ffffeb, .bits = 27 }, .{ .code = 0xffffffe, .bits = 28 },  .{ .code = 0x7ffffec, .bits = 27 },  .{ .code = 0x7ffffed, .bits = 27 },
    .{ .code = 0x7ffffee, .bits = 27 }, .{ .code = 0x7ffffef, .bits = 27 },  .{ .code = 0x7fffff0, .bits = 27 },  .{ .code = 0x3ffffee, .bits = 26 },
    .{ .code = 0x3fffffff, .bits = 30 }, // 256 = EOS
};

const testing = std.testing;

test "hpack integer: RFC C.1 (10 in 5-bit prefix, 1337 multi-byte)" {
    var r1: Reader = .{ .buf = &.{0x0a} };
    try testing.expectEqual(@as(u64, 10), try decode_int(try r1.byte(), 5, &r1));
    var r2: Reader = .{ .buf = &.{ 0x1f, 0x9a, 0x0a } };
    try testing.expectEqual(@as(u64, 1337), try decode_int(try r2.byte(), 5, &r2));
}

test "hpack decode: RFC C.3 request sequence with dynamic table" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    // C.3.1 first request
    {
        const block = [_]u8{ 0x82, 0x86, 0x84, 0x41, 0x0f, 0x77, 0x77, 0x77, 0x2e, 0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65, 0x2e, 0x63, 0x6f, 0x6d };
        var out: std.ArrayList(Field) = .empty;
        try decode(&ctx, a, &block, &out);
        try testing.expectEqual(@as(usize, 4), out.items.len);
        try expect_field(out.items[0], ":method", "GET");
        try expect_field(out.items[1], ":scheme", "http");
        try expect_field(out.items[2], ":path", "/");
        try expect_field(out.items[3], ":authority", "www.example.com");
        try testing.expectEqual(@as(usize, 1), ctx.entries.items.len); // :authority added
    }
    // C.3.2 second request adds cache-control and reuses the dynamic entry (index 62)
    {
        const block = [_]u8{ 0x82, 0x86, 0x84, 0xbe, 0x58, 0x08, 0x6e, 0x6f, 0x2d, 0x63, 0x61, 0x63, 0x68, 0x65 };
        var out: std.ArrayList(Field) = .empty;
        try decode(&ctx, a, &block, &out);
        try expect_field(out.items[3], ":authority", "www.example.com"); // from the dynamic table
        try expect_field(out.items[4], "cache-control", "no-cache");
    }
}

test "hpack huffman decode: RFC C.4.1 www.example.com" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const encoded = [_]u8{ 0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff };
    try testing.expectEqualStrings("www.example.com", try huffman_decode(&encoded, a));
    const enc2 = [_]u8{ 0xa8, 0xeb, 0x10, 0x64, 0x9c, 0xbf }; // "no-cache"
    try testing.expectEqualStrings("no-cache", try huffman_decode(&enc2, a));
}

test "hpack encode round-trips through decode" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fields = [_]Field{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":path", .value = "/pkg.Svc/Method" },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "custom-key", .value = "custom-value" },
    };
    var enc: std.ArrayList(u8) = .empty;
    try encode(a, &enc, &fields);
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    var out: std.ArrayList(Field) = .empty;
    try decode(&ctx, a, enc.items, &out);
    try testing.expectEqual(fields.len, out.items.len);
    for (fields, out.items) |want, got| try expect_field(got, want.name, want.value);
}

fn expect_field(f: Field, name: []const u8, value: []const u8) !void {
    try testing.expectEqualStrings(name, f.name);
    try testing.expectEqualStrings(value, f.value);
}
