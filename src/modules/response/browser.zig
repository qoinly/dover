const std = @import("std");
const builtin = @import("builtin");
const Sys = @import("../../platform/sys.zig").Sys;
const paths = @import("../../platform/paths.zig");

// Open an HTML response in the system browser. The body is written to the cache dir only
// when the user asks (not on every response), to one reusable file that each open overwrites,
// so nothing accumulates. A <base href> to the origin is injected so the page's relative
// resources (css/img/links) resolve against the server they came from instead of file://.
pub fn open_html(sys: Sys, body: []const u8, base_url: []const u8) void {
    const path = write_temp(sys, body, base_url) catch return;
    defer sys.gpa.free(path);
    launch(sys, path);
}

// Open a web address in the system browser. A development hub may be plain http.
pub fn open_url(sys: Sys, url: []const u8) void {
    // An address from elsewhere (an add-on's, a server's) that isn't a plain web address opens nothing.
    const web = std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://");
    if (!web or std.mem.indexOfAny(u8, url, " \"\r\n") != null) return;
    // cmd's `start` would read the & between query parameters as a command separator.
    if (builtin.os.tag == .windows) return run(sys, &.{ "rundll32", "url.dll,FileProtocolHandler", url });
    launch(sys, url);
}

fn write_temp(sys: Sys, body: []const u8, base_url: []const u8) ![]const u8 {
    const cache = try paths.dir(sys, .cache);
    defer sys.gpa.free(cache);
    const path = try std.fs.path.join(sys.gpa, &.{ cache, "dover-open.html" });
    errdefer sys.gpa.free(path);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sys.gpa);
    try inject_base(sys.gpa, &out, body, base_url);
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = out.items });
    return path;
}

// Copy `body` into `out` with a <base href="url"> tag placed inside <head> (or after <html>,
// or at the very top when neither exists), so a browser reading the file resolves relative
// URLs against the origin. Skipped when there is no base URL.
fn inject_base(gpa: std.mem.Allocator, out: *std.ArrayList(u8), body: []const u8, base_url: []const u8) !void {
    if (base_url.len == 0) {
        try out.appendSlice(gpa, body);
        return;
    }
    const at = insert_point(body);
    try out.appendSlice(gpa, body[0..at]);
    try out.appendSlice(gpa, "<base href=\"");
    try append_escaped(gpa, out, base_url);
    try out.appendSlice(gpa, "\">");
    try out.appendSlice(gpa, body[at..]);
}

// Byte offset to insert the base tag: right after <head...>, else after <html...>, else 0.
fn insert_point(body: []const u8) usize {
    if (find_ci(body, "<head")) |h| {
        if (std.mem.indexOfScalarPos(u8, body, h, '>')) |gt| return gt + 1;
    }
    if (find_ci(body, "<html")) |h| {
        if (std.mem.indexOfScalarPos(u8, body, h, '>')) |gt| return gt + 1;
    }
    return 0;
}

fn find_ci(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn append_escaped(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(gpa, "&amp;"),
        '"' => try out.appendSlice(gpa, "&quot;"),
        '<' => try out.appendSlice(gpa, "&lt;"),
        '>' => try out.appendSlice(gpa, "&gt;"),
        else => try out.append(gpa, c),
    };
}

// Hand the file to the platform's URL opener. It dispatches to the default browser and exits
// quickly (it does not wait on the browser), so the brief blocking run is fine on the caller.
// A private Io instance carries the real environ so the opener inherits PATH and the display.
fn launch(sys: Sys, path: []const u8) void {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", path },
        .windows => &.{ "cmd", "/c", "start", "", path },
        else => &.{ "xdg-open", path },
    };
    run(sys, argv);
}

fn run(sys: Sys, argv: []const []const u8) void {
    std.debug.assert(argv.len >= 2);
    var threaded: std.Io.Threaded = .init(sys.gpa, .{ .environ = sys.env });
    defer threaded.deinit();
    const res = std.process.run(sys.gpa, threaded.io(), .{
        .argv = argv,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return;
    sys.gpa.free(res.stdout);
    sys.gpa.free(res.stderr);
}

const testing = std.testing;

fn base_test(body: []const u8, url: []const u8, expected: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try inject_base(testing.allocator, &out, body, url);
    try testing.expectEqualStrings(expected, out.items);
}

test "inject: base goes inside head" {
    try base_test(
        "<html><head><title>x</title></head><body>hi</body></html>",
        "https://ex.com/a/",
        "<html><head><base href=\"https://ex.com/a/\"><title>x</title></head><body>hi</body></html>",
    );
}

test "inject: no head falls back to after html" {
    try base_test("<html><body>hi</body></html>", "http://h/", "<html><base href=\"http://h/\"><body>hi</body></html>");
}

test "inject: bare fragment gets base prepended, ampersand escaped" {
    try base_test("<p>hi</p>", "http://h/?a=1&b=2", "<base href=\"http://h/?a=1&amp;b=2\"><p>hi</p>");
}

test "inject: empty url leaves body untouched" {
    try base_test("<p>hi</p>", "", "<p>hi</p>");
}
