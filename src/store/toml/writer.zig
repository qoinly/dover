const std = @import("std");

// Canonical TOML emitter. Appends to a caller-owned buffer. The codec calls
// these in a fixed order and omits default-valued fields, so identical data
// yields byte-identical files and clean git diffs. LF endings, a blank line
// before each table or array header.

pub const Writer = struct {
    buf: *std.ArrayList(u8),
    gpa: std.mem.Allocator,

    // A string value. Single-line basic when it has no newline; a '''literal'''
    // multi-line block when it does (verbatim, no escaping, so request bodies and
    // scripts diff line by line). Falls back to single-line basic if the content
    // contains ''' (a literal block cannot hold it) or ends in ' (its trailing
    // quote would merge with the closing ''' into a longer run, and the reader's
    // first-''' match would then swallow it).
    pub fn string(self: *Writer, key: []const u8, val: []const u8) !void {
        const multiline = std.mem.indexOfScalar(u8, val, '\n') != null and
            std.mem.indexOf(u8, val, "'''") == null and
            !std.mem.endsWith(u8, val, "'");
        try self.lead(key);
        if (multiline) {
            try self.buf.appendSlice(self.gpa, "'''\n");
            try self.buf.appendSlice(self.gpa, val);
            try self.buf.appendSlice(self.gpa, "'''\n");
        } else {
            try self.buf.append(self.gpa, '"');
            try escape_basic(self.buf, self.gpa, val);
            try self.buf.appendSlice(self.gpa, "\"\n");
        }
    }

    pub fn int(self: *Writer, key: []const u8, val: i64) !void {
        try self.lead(key);
        var nb: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&nb, "{d}", .{val}) catch unreachable;
        try self.buf.appendSlice(self.gpa, s);
        try self.buf.append(self.gpa, '\n');
    }

    pub fn boolean(self: *Writer, key: []const u8, val: bool) !void {
        try self.lead(key);
        try self.buf.appendSlice(self.gpa, if (val) "true\n" else "false\n");
    }

    // A `[name]` table header, preceded by a blank line.
    pub fn table(self: *Writer, name: []const u8) !void {
        try self.buf.append(self.gpa, '\n');
        try self.buf.append(self.gpa, '[');
        try self.buf.appendSlice(self.gpa, name);
        try self.buf.appendSlice(self.gpa, "]\n");
    }

    // A `[[name]]` array-of-tables header, preceded by a blank line.
    pub fn array(self: *Writer, name: []const u8) !void {
        try self.buf.append(self.gpa, '\n');
        try self.buf.appendSlice(self.gpa, "[[");
        try self.buf.appendSlice(self.gpa, name);
        try self.buf.appendSlice(self.gpa, "]]\n");
    }

    fn lead(self: *Writer, key: []const u8) !void {
        try self.buf.appendSlice(self.gpa, key);
        try self.buf.appendSlice(self.gpa, " = ");
    }
};

fn escape_basic(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    for (s) |ch| {
        switch (ch) {
            '\\' => try buf.appendSlice(gpa, "\\\\"),
            '"' => try buf.appendSlice(gpa, "\\\""),
            '\n' => try buf.appendSlice(gpa, "\\n"),
            '\t' => try buf.appendSlice(gpa, "\\t"),
            '\r' => try buf.appendSlice(gpa, "\\r"),
            else => try buf.append(gpa, ch),
        }
    }
}
