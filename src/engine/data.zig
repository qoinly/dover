// Parses a data-driven iteration file into rows the runner overlays per iteration. `.json` is an
// array of flat objects (values stringified); `.csv` is an RFC-4180 subset (comma-separated,
// "-quoted with "" escape, CRLF or LF, no newlines inside a field). Pure: bytes in, rows out.

const std = @import("std");
const runner = @import("runner.zig");

const DataKV = runner.DataKV;
const DataRow = runner.DataRow;

// Dispatch on the file extension. Everything is allocated in `a`.
pub fn parse(a: std.mem.Allocator, path: []const u8, text: []const u8) ![]const DataRow {
    if (ends_with_ci(path, ".json")) return parse_json(a, text);
    if (ends_with_ci(path, ".csv")) return parse_csv(a, text);
    return error.UnsupportedFormat;
}

pub fn parse_json(a: std.mem.Allocator, text: []const u8) ![]const DataRow {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    if (v != .array) return error.NotAnArray;
    var rows: std.ArrayList(DataRow) = .empty;
    for (v.array.items) |elem| {
        if (elem != .object) return error.NotAnObject;
        var kvs: std.ArrayList(DataKV) = .empty;
        var it = elem.object.iterator();
        while (it.next()) |e| try kvs.append(a, .{ .name = e.key_ptr.*, .value = try val_to_str(a, e.value_ptr.*) });
        try rows.append(a, try kvs.toOwnedSlice(a));
    }
    return rows.toOwnedSlice(a);
}

fn val_to_str(a: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        .number_string => |s| s,
        .integer => |i| try std.fmt.allocPrint(a, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        .null => "",
        .array, .object => error.NestedValue, // flat objects only
    };
}

pub fn parse_csv(a: std.mem.Allocator, text: []const u8) ![]const DataRow {
    const records = try parse_records(a, text);
    if (records.len == 0) return error.EmptyFile;
    const headers = records[0];
    var rows: std.ArrayList(DataRow) = .empty;
    for (records[1..]) |rec| {
        var kvs: std.ArrayList(DataKV) = .empty;
        const n = @min(headers.len, rec.len);
        for (0..n) |i| try kvs.append(a, .{ .name = headers[i], .value = rec[i] });
        try rows.append(a, try kvs.toOwnedSlice(a));
    }
    return rows.toOwnedSlice(a);
}

// Split CSV text into records of fields, honoring "-quotes with "" escape. A newline inside a
// quoted field is rejected, as is an unterminated quote.
fn parse_records(a: std.mem.Allocator, text: []const u8) ![][]const []const u8 {
    var records: std.ArrayList([]const []const u8) = .empty;
    var fields: std.ArrayList([]const u8) = .empty;
    var field: std.ArrayList(u8) = .empty;
    var in_quotes = false;
    var seen_any = false; // this record has at least one char/field started

    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_quotes) {
            switch (c) {
                '"' => {
                    if (i + 1 < text.len and text[i + 1] == '"') {
                        try field.append(a, '"');
                        i += 1;
                    } else in_quotes = false;
                },
                '\n', '\r' => return error.MultilineField,
                else => try field.append(a, c),
            }
        } else switch (c) {
            '"' => {
                in_quotes = true;
                seen_any = true;
            },
            ',' => {
                try fields.append(a, try field.toOwnedSlice(a));
                seen_any = true;
            },
            '\r' => {},
            '\n' => {
                if (seen_any or field.items.len > 0 or fields.items.len > 0) {
                    try fields.append(a, try field.toOwnedSlice(a));
                    try records.append(a, try fields.toOwnedSlice(a));
                }
                seen_any = false;
            },
            else => {
                try field.append(a, c);
                seen_any = true;
            },
        }
    }
    if (in_quotes) return error.UnterminatedQuote;
    if (seen_any or field.items.len > 0 or fields.items.len > 0) {
        try fields.append(a, try field.toOwnedSlice(a));
        try records.append(a, try fields.toOwnedSlice(a));
    }
    return records.toOwnedSlice(a);
}

fn ends_with_ci(s: []const u8, suffix: []const u8) bool {
    if (s.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

const testing = std.testing;

test "json: flat objects stringify all scalar types; nested rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parse_json(a,
        \\[{"user":"a","n":1,"ok":true,"rate":1.5,"none":null}]
    );
    try testing.expectEqual(@as(usize, 1), rows.len);
    const row = rows[0];
    try testing.expectEqual(@as(usize, 5), row.len);
    try testing.expectEqualStrings("user", row[0].name);
    try testing.expectEqualStrings("a", row[0].value);
    try testing.expectEqualStrings("1", row[1].value);
    try testing.expectEqualStrings("true", row[2].value);
    try testing.expectEqualStrings("1.5", row[3].value);
    try testing.expectEqualStrings("", row[4].value);

    try testing.expectError(error.NestedValue, parse_json(a,
        \\[{"a":{"nested":1}}]
    ));
    try testing.expectError(error.NotAnArray, parse_json(a,
        \\{"a":1}
    ));
}

test "csv: header + quoted commas + doubled-quote escape + CRLF" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parse_csv(a, "name,note\r\n\"a,b\",plain\r\n\"say \"\"hi\"\"\",x\n");
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("name", rows[0][0].name);
    try testing.expectEqualStrings("a,b", rows[0][0].value); // comma preserved inside quotes
    try testing.expectEqualStrings("plain", rows[0][1].value);
    try testing.expectEqualStrings("say \"hi\"", rows[1][0].value); // "" -> "
    try testing.expectEqualStrings("x", rows[1][1].value);
}

test "csv: a newline inside quotes is rejected; unterminated quote too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.MultilineField, parse_csv(a, "h\n\"line1\nline2\"\n"));
    try testing.expectError(error.UnterminatedQuote, parse_csv(a, "h\n\"open")); // open quote to EOF, no newline
}

test "parse: dispatches on extension" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), (try parse(a, "d.CSV", "h\nv\n")).len);
    try testing.expectEqual(@as(usize, 1), (try parse(a, "d.json", "[{\"h\":\"v\"}]")).len);
    try testing.expectError(error.UnsupportedFormat, parse(a, "d.txt", "x"));
}
