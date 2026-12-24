const std = @import("std");

// A minimal read-only SQLite file-format reader: enough to table-scan a decrypted
// database (walk each table's B-tree, decode records) and hand columns back as typed
// values. No SQL engine, no writes, no indexes: only what the migration needs.
//
// Reference: the SQLite file format (https://www.sqlite.org/fileformat.html).

pub const Error = error{ BadHeader, BadPage, Truncated, OutOfMemory };

pub const Value = union(enum) {
    null,
    int: i64,
    float: f64,
    text: []const u8, // borrowed from the row's arena-owned payload
    blob: []const u8,

    pub fn as_text(self: Value) ?[]const u8 {
        return switch (self) {
            .text => |t| t,
            else => null,
        };
    }
    pub fn as_int(self: Value) ?i64 {
        return switch (self) {
            .int => |n| n,
            else => null,
        };
    }
    pub fn as_blob(self: Value) ?[]const u8 {
        return switch (self) {
            .blob => |b| b,
            .text => |t| t,
            else => null,
        };
    }
};

pub const Row = struct {
    cols: []Value,
    // A record may store fewer columns than the table has (rows written before an
    // ALTER TABLE ADD COLUMN); out-of-range reads are NULL.
    pub fn col(self: Row, i: usize) Value {
        return if (i < self.cols.len) self.cols[i] else .null;
    }
};

pub const Db = struct {
    image: []const u8,
    page_size: usize,
    usable: usize,
    pages: usize,

    pub fn open(image: []const u8) Error!Db {
        if (image.len < 100) return error.BadHeader;
        if (!std.mem.eql(u8, image[0..16], "SQLite format 3\x00")) return error.BadHeader;
        var ps: usize = std.mem.readInt(u16, image[16..18], .big);
        if (ps == 1) ps = 65536; // the "1" sentinel means 65536
        if (ps < 512 or ps & (ps - 1) != 0) return error.BadHeader;
        const reserved: usize = image[20];
        if (ps > image.len or reserved >= ps) return error.BadHeader;
        // The smallest usable size the format allows; the overflow arithmetic below needs it.
        if (ps - reserved < 480) return error.BadHeader;
        return .{ .image = image, .page_size = ps, .usable = ps - reserved, .pages = image.len / ps };
    }

    fn page(self: Db, pgno: u32) Error![]const u8 {
        if (pgno == 0 or pgno > self.pages) return error.BadPage;
        const start = (@as(usize, pgno) - 1) * self.page_size;
        std.debug.assert(start + self.page_size <= self.image.len);
        return self.image[start..][0..self.page_size];
    }

    // Look up a table's root page by name from sqlite_master, whose own root is page 1.
    // Returns null if the table is absent.
    pub fn table_root(self: Db, a: std.mem.Allocator, name: []const u8) Error!?u32 {
        var rows: std.ArrayList(Row) = .empty;
        try self.scan(a, 1, &rows);
        // sqlite_master columns: type(0) name(1) tbl_name(2) rootpage(3) sql(4)
        for (rows.items) |r| {
            const t = r.col(0).as_text() orelse continue;
            const n = r.col(1).as_text() orelse continue;
            if (std.mem.eql(u8, t, "table") and std.mem.eql(u8, n, name)) {
                const root = r.col(3).as_int() orelse continue;
                return std.math.cast(u32, root) orelse return error.BadPage;
            }
        }
        return null;
    }

    // All rows of a table, in B-tree order. Every text/blob points into arena memory.
    pub fn read_table(self: Db, a: std.mem.Allocator, name: []const u8) Error![]Row {
        const root = (try self.table_root(a, name)) orelse return &.{};
        var rows: std.ArrayList(Row) = .empty;
        try self.scan(a, root, &rows);
        return rows.toOwnedSlice(a);
    }

    // The stored CREATE TABLE text, or null if the table is absent.
    pub fn table_sql(self: Db, a: std.mem.Allocator, name: []const u8) Error!?[]const u8 {
        var rows: std.ArrayList(Row) = .empty;
        try self.scan(a, 1, &rows);
        for (rows.items) |r| {
            const t = r.col(0).as_text() orelse continue;
            const n = r.col(1).as_text() orelse continue;
            if (std.mem.eql(u8, t, "table") and std.mem.eql(u8, n, name)) {
                return r.col(4).as_text();
            }
        }
        return null;
    }

    // Column names in storage order, parsed from the CREATE TABLE text. SQLite appends
    // ALTER TABLE ADD COLUMN additions to this text, so name-to-index lookups stay
    // correct where hardcoded positions would drift.
    pub fn table_columns(self: Db, a: std.mem.Allocator, name: []const u8) Error![]const []const u8 {
        const sql = (try self.table_sql(a, name)) orelse return &.{};
        return parse_columns(a, sql);
    }

    // The file is read as untrusted: every page visited once per scan, a bounded depth, and a
    // bounded number of rows, so a page that names itself or its parent can't loop.
    fn scan(self: Db, a: std.mem.Allocator, root: u32, out: *std.ArrayList(Row)) Error!void {
        const seen = try a.alloc(bool, self.pages + 1);
        @memset(seen, false);
        // Cells that all point at one long overflow chain could each copy it: the bytes copied in
        // one scan stay within a small multiple of the file.
        var budget: usize = self.image.len *| 4;
        try self.scan_btree(a, root, out, seen, 0, &budget);
    }

    // Walk a table B-tree (interior 0x05 / leaf 0x0d), appending each leaf record.
    fn scan_btree(self: Db, a: std.mem.Allocator, pgno: u32, out: *std.ArrayList(Row), seen: []bool, depth: usize, budget: *usize) Error!void {
        if (depth > DEPTH_MAX) return error.BadPage;
        const pg = try self.page(pgno);
        if (seen[pgno]) return error.BadPage;
        seen[pgno] = true;
        const hdr: usize = if (pgno == 1) 100 else 0;
        if (hdr + 12 > self.usable) return error.BadPage;
        const kind = pg[hdr];
        const ncells: usize = std.mem.readInt(u16, pg[hdr + 3 ..][0..2], .big);
        const head_len: usize = switch (kind) {
            0x0d => 8,
            0x05 => 12,
            else => return error.BadPage,
        };
        const ptr_base = hdr + head_len;
        const ptr_end = ptr_base + ncells * 2;
        if (ptr_end > self.usable) return error.BadPage;
        var i: usize = 0;
        while (i < ncells) : (i += 1) {
            const cell_off: usize = std.mem.readInt(u16, pg[ptr_base + i * 2 ..][0..2], .big);
            if (cell_off < ptr_end or cell_off >= self.usable) return error.BadPage;
            if (kind == 0x0d) {
                if (out.items.len >= ROWS_MAX) return error.BadPage;
                try self.read_leaf_cell(a, pg[0..self.usable], cell_off, out, budget);
            } else {
                if (cell_off + 4 > self.usable) return error.BadPage;
                const child = std.mem.readInt(u32, pg[cell_off..][0..4], .big);
                try self.scan_btree(a, child, out, seen, depth + 1, budget);
            }
        }
        if (kind == 0x05) {
            const right = std.mem.readInt(u32, pg[hdr + 8 ..][0..4], .big);
            try self.scan_btree(a, right, out, seen, depth + 1, budget);
        }
    }

    // `pg` is the page up to its usable size: nothing here reads into the reserved bytes.
    fn read_leaf_cell(self: Db, a: std.mem.Allocator, pg: []const u8, cell_off: usize, out: *std.ArrayList(Row), budget: *usize) Error!void {
        var p = cell_off;
        const payload_len = try read_varint(pg, &p);
        _ = try read_varint(pg, &p); // rowid (unused: Dover Legacy keys are TEXT columns)
        const total = std.math.cast(usize, payload_len) orelse return error.BadPage;
        if (total > self.image.len or total > budget.*) return error.BadPage;
        budget.* -= total;
        const payload = try self.gather_payload(a, pg, p, total);
        const cols = try decode_record(a, payload);
        try out.append(a, .{ .cols = cols });
    }

    // Assemble a cell payload that may spill onto overflow pages into one buffer.
    fn gather_payload(self: Db, a: std.mem.Allocator, pg: []const u8, off: usize, total: usize) Error![]const u8 {
        std.debug.assert(pg.len == self.usable);
        const max_local = self.usable - 35;
        if (total <= max_local) {
            if (off + total > pg.len) return error.BadPage;
            return pg[off..][0..total];
        }

        const min_local = (self.usable - 12) * 32 / 255 - 23;
        const surplus = min_local + (total - min_local) % (self.usable - 4);
        const local = if (surplus <= max_local) surplus else min_local;
        if (off + local + 4 > pg.len) return error.BadPage;

        const buf = try a.alloc(u8, total);
        @memcpy(buf[0..local], pg[off..][0..local]);
        var filled = local;
        var next = std.mem.readInt(u32, pg[off + local ..][0..4], .big);
        // A chain never needs more hops than there are pages: more means it loops.
        var hops: usize = 0;
        while (next != 0 and filled < total) : (hops += 1) {
            if (hops >= self.pages) return error.BadPage;
            const opg = try self.page(next);
            next = std.mem.readInt(u32, opg[0..4], .big);
            const take = @min(self.usable - 4, total - filled);
            @memcpy(buf[filled..][0..take], opg[4..][0..take]);
            filled += take;
        }
        if (filled != total) return error.Truncated;
        return buf;
    }
};

// A B-tree deeper than this, or a table with more rows, is not a database Dover Legacy wrote.
const DEPTH_MAX = 32;
const ROWS_MAX = 2_000_000;

// The column identifiers of a `CREATE TABLE x ( ... )`: split the top-level (paren
// depth 0) column list on commas and take each item's first identifier, skipping
// table-level constraint clauses (PRIMARY/FOREIGN/UNIQUE/CHECK/CONSTRAINT).
fn parse_columns(a: std.mem.Allocator, sql: []const u8) Error![]const []const u8 {
    const open = std.mem.indexOfScalar(u8, sql, '(') orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var i = open;
    var item_start = open + 1;
    while (i < sql.len) : (i += 1) {
        switch (sql[i]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) {
                    try add_column(a, &out, sql[item_start..i]);
                    break;
                }
            },
            ',' => if (depth == 1) {
                try add_column(a, &out, sql[item_start..i]);
                item_start = i + 1;
            },
            else => {},
        }
    }
    return out.toOwnedSlice(a);
}

fn add_column(a: std.mem.Allocator, out: *std.ArrayList([]const u8), item: []const u8) Error!void {
    const trimmed = std.mem.trim(u8, item, " \t\r\n");
    var it = std.mem.tokenizeAny(u8, trimmed, " \t\r\n(");
    const first = it.next() orelse return;
    const kw = [_][]const u8{ "primary", "foreign", "unique", "check", "constraint" };
    for (kw) |k| if (std.ascii.eqlIgnoreCase(first, k)) return;
    const ident = std.mem.trim(u8, first, "\"`[]");
    try out.append(a, try a.dupe(u8, ident));
}

const testing = std.testing;

test "read_varint: single and multi-byte, and never past the buffer" {
    var off: usize = 0;
    try testing.expectEqual(@as(u64, 0x7f), try read_varint(&[_]u8{0x7f}, &off));
    try testing.expectEqual(@as(usize, 1), off);
    off = 0;
    try testing.expectEqual(@as(u64, 128), try read_varint(&[_]u8{ 0x81, 0x00 }, &off));
    try testing.expectEqual(@as(usize, 2), off);
    off = 0;
    try testing.expectError(error.Truncated, read_varint(&[_]u8{ 0x81, 0x81 }, &off));
}

test "read_be_int sign-extends" {
    try testing.expectEqual(@as(i64, -1), read_be_int(&[_]u8{0xff}));
    try testing.expectEqual(@as(i64, 258), read_be_int(&[_]u8{ 0x01, 0x02 }));
}

test "decode_record refuses lengths past the payload and the reserved serial types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // text of length 10 in a 1-byte body
    try testing.expectError(error.Truncated, decode_record(a, &[_]u8{ 0x02, 0x21, 'x' }));
    // an 8-byte integer with 2 bytes left
    try testing.expectError(error.Truncated, decode_record(a, &[_]u8{ 0x02, 0x06, 0x01, 0x02 }));
    // serial type 10
    try testing.expectError(error.BadPage, decode_record(a, &[_]u8{ 0x02, 0x0a }));
    // a header longer than the payload
    try testing.expectError(error.Truncated, decode_record(a, &[_]u8{ 0x09, 0x01 }));
}

test "a page that names itself as its child is refused, not followed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var image: [2 * 512]u8 = @splat(0);
    @memcpy(image[0..16], "SQLite format 3\x00");
    std.mem.writeInt(u16, image[16..18], 512, .big);
    // page 2: an interior table page whose right child is page 2 again
    image[512] = 0x05;
    std.mem.writeInt(u32, image[512 + 8 ..][0..4], 2, .big);
    const db = try Db.open(&image);
    var rows: std.ArrayList(Row) = .empty;
    try testing.expectError(error.BadPage, db.scan(arena.allocator(), 2, &rows));
}

test "decode_record: text + int columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // header(len=3): serial 17 (text len 2), serial 1 (int8); body "hi", 0x2a
    const payload = [_]u8{ 0x03, 0x11, 0x01, 'h', 'i', 0x2a };
    const vals = try decode_record(arena.allocator(), &payload);
    try testing.expectEqual(@as(usize, 2), vals.len);
    try testing.expectEqualStrings("hi", vals[0].as_text().?);
    try testing.expectEqual(@as(i64, 42), vals[1].as_int().?);
}

test "parse_columns names columns and skips table constraints" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cols = try parse_columns(arena.allocator(), "CREATE TABLE variant_environments (variant_id TEXT NOT NULL REFERENCES variants(id) ON DELETE CASCADE, environment_id TEXT NOT NULL, PRIMARY KEY (variant_id, environment_id))");
    try testing.expectEqual(@as(usize, 2), cols.len);
    try testing.expectEqualStrings("variant_id", cols[0]);
    try testing.expectEqualStrings("environment_id", cols[1]);
}

// SQLite record: a header (its own length as a varint, then one serial-type varint per
// column) followed by the column bodies. Every length is checked against the payload.
fn decode_record(a: std.mem.Allocator, payload: []const u8) Error![]Value {
    var hp: usize = 0;
    const hdr_len = std.math.cast(usize, try read_varint(payload, &hp)) orelse return error.Truncated;
    if (hdr_len > payload.len or hdr_len < hp) return error.Truncated;

    var types: std.ArrayList(u64) = .empty;
    while (hp < hdr_len) {
        try types.append(a, try read_varint(payload[0..hdr_len], &hp));
    }

    var body = hdr_len;
    var vals = try a.alloc(Value, types.items.len);
    for (types.items, 0..) |st, i| {
        const n = try serial_len(st);
        if (n > payload.len - body) return error.Truncated;
        vals[i] = read_serial(payload[body..][0..n], st);
        body += n;
    }
    return vals;
}

// The body length of serial type `st`; the reserved types 10 and 11 are refused.
fn serial_len(st: u64) Error!usize {
    return switch (st) {
        0, 8, 9 => 0,
        1 => 1,
        2 => 2,
        3 => 3,
        4 => 4,
        5 => 6,
        6, 7 => 8,
        10, 11 => error.BadPage,
        else => std.math.cast(usize, (st - 12) / 2) orelse error.Truncated,
    };
}

// The value in `buf`, which holds exactly serial_len(st) bytes.
fn read_serial(buf: []const u8, st: u64) Value {
    return switch (st) {
        0 => .null,
        1, 2, 3, 4, 5, 6 => .{ .int = read_be_int(buf) },
        7 => .{ .float = @bitCast(std.mem.readInt(u64, buf[0..8], .big)) },
        8 => .{ .int = 0 },
        9 => .{ .int = 1 },
        else => if (st % 2 == 0) .{ .blob = buf } else .{ .text = buf },
    };
}

// Big-endian two's-complement integer of buf.len bytes (1..8).
fn read_be_int(buf: []const u8) i64 {
    std.debug.assert(buf.len >= 1 and buf.len <= 8);
    var v: u64 = 0;
    for (buf) |b| v = (v << 8) | b;
    const shift: u6 = @intCast((8 - buf.len) * 8);
    return @as(i64, @bitCast(v << shift)) >> shift; // sign-extend from the top bit
}

// SQLite varint: big-endian, up to 9 bytes; the high bit of each of the first 8 bytes
// is a continuation flag, and the 9th byte contributes all 8 bits.
fn read_varint(buf: []const u8, off: *usize) Error!u64 {
    var v: u64 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        if (off.* + i >= buf.len) return error.Truncated;
        const b = buf[off.* + i];
        v = (v << 7) | (b & 0x7f);
        if (b & 0x80 == 0) {
            off.* += i + 1;
            return v;
        }
    }
    if (off.* + 8 >= buf.len) return error.Truncated;
    v = (v << 8) | buf[off.* + 8];
    off.* += 9;
    return v;
}
