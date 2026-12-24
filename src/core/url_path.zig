const std = @import("std");

// Where a URL's `:name` path variables can be, and what one looks like. One rule for sending,
// the Path Variables rows and the URL field's colours, so all three agree on what is a variable.

// Where a URL's path starts and ends: after the scheme and host, up to `?` or `#`. A scheme's
// `://` comes before any `/`, `?` or `#`: one further on is inside the query
// (`localhost:3000/a/:id?next=http://x/y`), and that URL has no scheme. A port (`:8080`) is
// before the path, so it is never a variable. Null with no path.
pub fn path_span(url: []const u8) ?[2]usize {
    const scheme = std.mem.indexOf(u8, url, "://");
    const after_scheme = if (scheme) |k|
        (if (std.mem.indexOfAny(u8, url[0..k], "/?#") == null) k + 3 else 0)
    else
        0;
    std.debug.assert(after_scheme <= url.len);
    const path_at = std.mem.indexOfScalarPos(u8, url, after_scheme, '/') orelse return null;
    const path_end = std.mem.indexOfAnyPos(u8, url, path_at, "?#") orelse url.len;
    std.debug.assert(path_at <= path_end);
    return .{ path_at, path_end };
}

// The end of `:name` at `i`, or `i` when there is none. A name starts with a letter or `_`
// (`/a/:1` is a literal segment), then letters, digits and `_`.
pub fn name_end(path: []const u8, i: usize) usize {
    std.debug.assert(i < path.len);
    if (path[i] != ':' or i + 1 == path.len) return i;
    if (!std.ascii.isAlphabetic(path[i + 1]) and path[i + 1] != '_') return i;
    var j = i + 2;
    while (j < path.len and (std.ascii.isAlphanumeric(path[j]) or path[j] == '_')) j += 1;
    std.debug.assert(j > i + 1);
    return j;
}

test "a path variable is a :name inside the path, never a port or a leading digit" {
    const url = "http://localhost:8765/a/:id/:1/:_x?q=:no";
    const span = path_span(url).?;
    try std.testing.expectEqualStrings("/a/:id/:1/:_x", url[span[0]..span[1]]);
    const id = std.mem.indexOf(u8, url, ":id").?;
    try std.testing.expectEqual(id + 3, name_end(url, id));
    const one = std.mem.indexOf(u8, url, ":1").?;
    try std.testing.expectEqual(one, name_end(url, one)); // not a name
    const ux = std.mem.indexOf(u8, url, ":_x").?;
    try std.testing.expectEqual(ux + 3, name_end(url, ux));
    try std.testing.expect(path_span("localhost:3000") == null);
}
