const std = @import("std");

// The parsed TOML document. Dover's schema is fixed and shallow, so instead of a
// nested tree it keeps a flat list of sections keyed by their full dotted header
// path. `[body]` and `[[params]]` both become a Section; the codec knows which
// paths are single tables and which are arrays of tables, so it reads the first
// matching section or iterates all of them. `[[body.form_entries]]` keeps its
// dotted path verbatim. Scalars before any header live in `root`.

pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    boolean: bool,
};

pub const Pair = struct {
    key: []const u8,
    value: Value,
};

pub const Table = struct {
    pairs: []const Pair = &.{},

    pub fn get(self: Table, key: []const u8) ?Value {
        for (self.pairs) |p| {
            if (std.mem.eql(u8, p.key, key)) return p.value;
        }
        return null;
    }

    pub fn get_string(self: Table, key: []const u8) ?[]const u8 {
        return switch (self.get(key) orelse return null) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn get_int(self: Table, key: []const u8) ?i64 {
        return switch (self.get(key) orelse return null) {
            .int => |n| n,
            else => null,
        };
    }

    pub fn get_bool(self: Table, key: []const u8) ?bool {
        return switch (self.get(key) orelse return null) {
            .boolean => |b| b,
            else => null,
        };
    }
};

pub const Section = struct {
    path: []const u8, // full dotted header, e.g. "params" or "body.form_entries"
    table: Table,
};

pub const Doc = struct {
    root: Table = .{},
    sections: []const Section = &.{},
};
