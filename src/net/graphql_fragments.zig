const std = @import("std");
const gql = @import("graphql.zig");

// A GraphQL fragments library: reusable `fragment Name on Type { ... }` definitions kept in one file and
// referenced from any query via `...Name`. `inline_fragments` appends the transitive closure of the
// definitions a query needs so the sent document is self-contained. Reuses graphql.zig's tokenizer.

pub const Fragment = struct {
    name: []const u8, // "UserFields"
    def: []const u8, // the whole "fragment UserFields on User { ... }" text (slice into the source)
};

// Parse every top-level `fragment Name on Type { ... }` block from `src`. The slices point into `src`,
// which must outlive the result. A malformed block ends the scan (best-effort, like the query scanner).
pub fn parse_library(a: std.mem.Allocator, src: []const u8) ![]Fragment {
    var out: std.ArrayList(Fragment) = .empty;
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '#') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (c == '"') {
            gql.skip_str(src, &i);
            continue;
        }
        if (!gql.is_ident_start(c)) {
            i += 1;
            continue;
        }
        const def_start = i;
        const word = ident(src, &i).?;
        if (!std.mem.eql(u8, word, "fragment")) continue;
        var j = gql.skip_ws_from(src, i);
        const name = ident(src, &j) orelse continue;
        j = gql.skip_ws_from(src, j);
        const on_kw = ident(src, &j) orelse continue;
        if (!std.mem.eql(u8, on_kw, "on")) continue;
        j = gql.skip_ws_from(src, j);
        _ = ident(src, &j) orelse continue; // the type condition
        // Skip any directives up to the selection set.
        while (j < src.len and src[j] != '{') {
            if (src[j] == '"') gql.skip_str(src, &j) else j += 1;
        }
        if (j >= src.len) break;
        const block_end = skip_block(src, j) orelse break;
        try out.append(a, .{ .name = name, .def = std.mem.trim(u8, src[def_start..block_end], " \t\r\n") });
        i = block_end;
    }
    return out.toOwnedSlice(a);
}

// Read the identifier at `j.*` (advancing past it); null if none there.
fn ident(s: []const u8, j: *usize) ?[]const u8 {
    if (j.* >= s.len or !gql.is_ident_start(s[j.*])) return null;
    const start = j.*;
    while (j.* < s.len and gql.is_ident_part(s[j.*])) j.* += 1;
    return s[start..j.*];
}

// From the '{' at `from`, the index just past its matching '}' (brace-balanced, skipping strings and
// comments); null if unbalanced.
fn skip_block(s: []const u8, from: usize) ?usize {
    var depth: i32 = 0;
    var i = from;
    while (i < s.len) {
        const c = s[i];
        if (c == '#') {
            while (i < s.len and s[i] != '\n') i += 1;
            continue;
        }
        if (c == '"') {
            gql.skip_str(s, &i);
            continue;
        }
        if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
        i += 1;
    }
    return null;
}

// Collect fragment spread names in `src` (`...Name`, not the inline-fragment `... on Type`), skipping
// strings and comments. Duplicates are possible; the caller dedupes.
pub fn spreads(a: std.mem.Allocator, src: []const u8, out: *std.ArrayList([]const u8)) !void {
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '#') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (c == '"') {
            gql.skip_str(src, &i);
            continue;
        }
        if (c == '.' and i + 2 < src.len and src[i + 1] == '.' and src[i + 2] == '.') {
            var j = gql.skip_ws_from(src, i + 3);
            if (ident(src, &j)) |nm| {
                if (!std.mem.eql(u8, nm, "on")) try out.append(a, nm);
                i = j;
                continue;
            }
        }
        i += 1;
    }
}

// Return `query` with the transitive closure of the library fragments it references appended (each
// separated by a blank line). Fragments the query defines itself are not re-added; spreads with no
// library match are left as-is for the server to report. Unchanged (a dupe) when nothing is needed.
pub fn inline_fragments(a: std.mem.Allocator, query: []const u8, library: []const Fragment) ![]const u8 {
    if (library.len == 0) return a.dupe(u8, query);

    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_name.deinit(a);
    for (library, 0..) |fr, idx| try by_name.put(a, fr.name, idx);

    // Seed "already have it" with the fragments the query defines inline, so we never duplicate them.
    var included: std.StringHashMapUnmanaged(void) = .empty;
    defer included.deinit(a);
    for (try parse_library(a, query)) |fr| try included.put(a, fr.name, {});

    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(a);
    try spreads(a, query, &queue);

    var appended: std.ArrayList([]const u8) = .empty;
    defer appended.deinit(a);
    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const name = queue.items[qi];
        if (included.contains(name)) continue;
        const idx = by_name.get(name) orelse continue; // unknown fragment: leave the spread as-is
        try included.put(a, name, {});
        try appended.append(a, library[idx].def);
        try spreads(a, library[idx].def, &queue); // a fragment may reference others
    }

    if (appended.items.len == 0) return a.dupe(u8, query);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a, query);
    for (appended.items) |def| {
        try buf.appendSlice(a, "\n\n");
        try buf.appendSlice(a, def);
    }
    return buf.toOwnedSlice(a);
}

const testing = std.testing;

test "parse_library reads fragment name + full definition" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\# shared fragments
        \\fragment UserFields on User { id name }
        \\fragment PostFields on Post {
        \\  title
        \\  author { ...UserFields }
        \\}
    ;
    const lib = try parse_library(a, src);
    try testing.expectEqual(@as(usize, 2), lib.len);
    try testing.expectEqualStrings("UserFields", lib[0].name);
    try testing.expectEqualStrings("fragment UserFields on User { id name }", lib[0].def);
    try testing.expectEqualStrings("PostFields", lib[1].name);
    try testing.expect(std.mem.indexOf(u8, lib[1].def, "...UserFields") != null);
}

test "spreads finds ...Name but skips inline fragments, strings, comments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const q =
        \\query {
        \\  user { ...UserFields ... on Admin { level } }
        \\  # ...NotThis
        \\  note(text: "...AlsoNotThis")
        \\  post { ...PostFields }
        \\}
    ;
    var out: std.ArrayList([]const u8) = .empty;
    try spreads(a, q, &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqualStrings("UserFields", out.items[0]);
    try testing.expectEqualStrings("PostFields", out.items[1]);
}

test "inline_fragments appends the transitive closure, deduped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lib = try parse_library(a,
        \\fragment UserFields on User { id name }
        \\fragment PostFields on Post { title author { ...UserFields } }
    );
    const q = "query { post { ...PostFields } topAuthor { ...UserFields } }";
    const out = try inline_fragments(a, q, lib);
    // Both referenced fragments appear exactly once, appended after the query.
    try testing.expect(std.mem.startsWith(u8, out, q));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "fragment PostFields on Post"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "fragment UserFields on User"));
}

test "inline_fragments leaves a query with no library spreads unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lib = try parse_library(a, "fragment UserFields on User { id name }");
    const q = "query { me { id } }";
    try testing.expectEqualStrings(q, try inline_fragments(a, q, lib));
}

test "inline_fragments does not re-add a fragment the query defines inline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lib = try parse_library(a, "fragment UserFields on User { id name email }");
    const q = "query { me { ...UserFields } }\nfragment UserFields on User { id }";
    const out = try inline_fragments(a, q, lib);
    // The query's own definition wins; the library one is not appended.
    try testing.expectEqualStrings(q, out);
}
