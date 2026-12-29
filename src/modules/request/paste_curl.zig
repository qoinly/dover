const std = @import("std");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const curl = @import("../collections/import/curl.zig");
const Editors = @import("Editors.zig");
const url_bar = @import("url_bar.zig");

// A curl command pasted into the URL bar becomes the request, with an Undo on the toast.
//
// The bar is a native one-line field on every platform, so there is no paste event to hook:
// the field's text is read back each frame, and a paste shows as the bar turning into a curl
// command in one frame by more than a keystroke adds. The field folds line breaks and holds
// 4 KB, so the command is read from the clipboard when that is where it came from.

const FIELD = @typeInfo(@FieldType(zigui.TextField, "buf")).array.len;
const TYPED_MAX: usize = 4; // more than an IME commits for "curl " in one frame is a paste

// The bar as it read last frame, for the tab it belonged to.
var prev_buf: [FIELD]u8 = undefined;
var prev_len: usize = 0;
var prev_tab: u64 = 0;

// Runs before Editors.ensure, so the bar is still the one the paste landed in.
pub fn check(app: *App, tab: model.Tab) void {
    const ed = app.editors;
    const tab_key = std.hash.Wyhash.hash(0, tab.id);
    const same_tab = prev_tab == tab_key and std.mem.eql(u8, ed.loaded_tab(), tab.id);
    defer remember(tab_key, if (same_tab) ed.url.slice() else "");
    if (!same_tab) return;
    if (ed.protocol != .http or ed.focused_input != url_bar.URL_ID) return;
    const now = ed.url.slice();
    const before = prev_buf[0..prev_len];
    if (!pasted(before, now)) return;
    const base = tab.request orelse return;
    fill(app, base, before, now);
}

fn remember(tab_key: u64, url: []const u8) void {
    std.debug.assert(url.len <= prev_buf.len);
    @memcpy(prev_buf[0..url.len], url);
    prev_len = url.len;
    prev_tab = tab_key;
}

// The bar became a curl command this frame, by more than typing adds.
pub fn pasted(before: []const u8, now: []const u8) bool {
    if (!curl.is_curl(now) or curl.is_curl(before)) return false;
    return now.len > before.len + TYPED_MAX;
}

fn fill(app: *App, base: *const model.Request, before: []const u8, now: []const u8) void {
    const gpa = app.sys.gpa;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const text = from_clipboard(a, now) orelse now;
    const got = curl.parse(a, text) catch |err| {
        // The text stays in the bar as pasted, as any other paste would.
        app.toast(switch (err) {
            error.UnclosedQuote => "Couldn't read that cURL command: a quote is never closed.",
            error.NoUrl => "Couldn't read that cURL command: it has no URL.",
            error.TooLong, error.TooManyArgs => "That cURL command is too long to read.",
            else => "Couldn't read that cURL command.",
        }, .destructive);
        return;
    };
    const parts: Editors.Parts = .{
        .method = got.method,
        .url = got.url,
        .headers = got.headers,
        .body = got.body,
        .auth = got.auth,
    };
    if (!Editors.parts_fit(parts)) {
        app.toast("That cURL command has a part too long for the request.", .destructive);
        return;
    }
    const kept = keep_for_undo(app, base, before);
    app.editors.set_parts(parts);
    // The field keeps the text it was seeded with while focused; letting it go shows the URL.
    app.editors.blur();
    const msg = message(a, got.left_out);
    if (kept) app.toast_action(msg, .default, "Undo", undo, &undo_slot) else app.toast(msg, .default);
}

// The clipboard's command when it is the one in the bar: whole, with its line breaks.
fn from_clipboard(a: std.mem.Allocator, now: []const u8) ?[]const u8 {
    const buf = a.alloc(u8, curl.MAX_INPUT) catch return null;
    const clip = zigui.napi.clipboard.read(buf);
    if (clip.len == buf.len) return null; // cut at the cap: the bar's own text is whole, if short
    if (!curl.is_curl(clip) or !same_start(clip, now)) return null;
    return clip;
}

// The first bytes that are not white space agree: the field folds and trims white space only.
pub fn same_start(x: []const u8, y: []const u8) bool {
    const N = 48;
    var i: usize = 0;
    var j: usize = 0;
    var n: usize = 0;
    while (n < N) : (n += 1) {
        while (i < x.len and std.ascii.isWhitespace(x[i])) i += 1;
        while (j < y.len and std.ascii.isWhitespace(y[j])) j += 1;
        if (i == x.len or j == y.len) return i == x.len and j == y.len or n > 8;
        if (x[i] != y[j]) return false;
        i += 1;
        j += 1;
    }
    return true;
}

fn message(a: std.mem.Allocator, left_out: []const []const u8) []const u8 {
    if (left_out.len == 0) return "Request filled from cURL.";
    const list = std.mem.join(a, ", ", left_out) catch return "Request filled from cURL. Some options were left out.";
    return std.fmt.allocPrint(a, "Request filled from cURL. Left out: {s}", .{list}) catch "Request filled from cURL.";
}

const UndoSlot = struct {
    app: ?*App = null,
    arena: ?std.heap.ArenaAllocator = null,
    parts: ?Editors.Parts = null,
    tab: [128]u8 = undefined,
    tab_len: usize = 0,
};
var undo_slot: UndoSlot = .{};

// What the paste replaces, copied out of the editors; false when it could not be kept.
fn keep_for_undo(app: *App, base: *const model.Request, before: []const u8) bool {
    retire(&app.toasts);
    if (undo_slot.arena) |*ar| ar.deinit();
    undo_slot = .{};
    const tab = app.editors.loaded_tab();
    if (tab.len > undo_slot.tab.len) return false;
    var ar = std.heap.ArenaAllocator.init(app.sys.gpa);
    const a = ar.allocator();
    const cur = app.editors.apply_to(base);
    const parts = copy_parts(a, .{
        .method = cur.method,
        .url = before,
        .params = cur.params,
        .headers = cur.headers,
        .body = cur.body,
        .auth = cur.auth,
    }) catch {
        ar.deinit();
        return false;
    };
    if (!Editors.parts_fit(parts)) {
        ar.deinit();
        return false;
    }
    undo_slot = .{ .app = app, .arena = ar, .parts = parts, .tab_len = tab.len };
    @memcpy(undo_slot.tab[0..tab.len], tab);
    return true;
}

fn copy_parts(a: std.mem.Allocator, p: Editors.Parts) !Editors.Parts {
    return .{
        .method = p.method,
        .url = try a.dupe(u8, p.url),
        .params = try copy_rows(a, p.params),
        .headers = try copy_rows(a, p.headers),
        .body = .{
            .kind = p.body.kind,
            .raw_text = try a.dupe(u8, p.body.raw_text),
            .form_entries = try copy_rows(a, p.body.form_entries),
        },
        .auth = .{
            .kind = p.auth.kind,
            .bearer_token = try a.dupe(u8, p.auth.bearer_token),
            .basic_username = try a.dupe(u8, p.auth.basic_username),
            .basic_password = try a.dupe(u8, p.auth.basic_password),
        },
    };
}

fn copy_rows(a: std.mem.Allocator, rows: []const model.KeyValueEntry) ![]const model.KeyValueEntry {
    const out = try a.alloc(model.KeyValueEntry, rows.len);
    for (rows, out) |r, *o| o.* = .{
        .id = try a.dupe(u8, r.id),
        .key = try a.dupe(u8, r.key),
        .value = try a.dupe(u8, r.value),
        .enabled = r.enabled,
        .file = r.file,
    };
    return out;
}

// An earlier toast's Undo would put back what this paste is about to replace: it goes.
fn retire(toasts: []zigui.ToastSlot) void {
    for (toasts) |*t| if (t.active and t.action_ctx == @as(?*anyopaque, &undo_slot)) {
        t.action = "";
        t.on_action = null;
        t.action_ctx = null;
    };
}

fn undo(ctx: ?*anyopaque) void {
    const slot: *UndoSlot = @ptrCast(@alignCast(ctx.?));
    const app = slot.app orelse return;
    const parts = slot.parts orelse return;
    slot.parts = null;
    const ed = app.editors;
    if (!std.mem.eql(u8, ed.loaded_tab(), slot.tab[0..slot.tab_len]) or ed.protocol != .http) {
        return app.toast("Couldn't undo: another request is open.", .destructive);
    }
    ed.set_parts(parts);
    ed.blur();
}

const testing = std.testing;

test "paste_curl: a paste is the bar turning into a curl command at once" {
    try testing.expect(pasted("", "curl https://example.com"));
    try testing.expect(pasted("https://old", "curl -X POST https://example.com"));
    // Typed a key at a time, or already a command: not a paste.
    try testing.expect(!pasted("curl", "curl "));
    try testing.expect(!pasted("curl ", "curl h"));
    try testing.expect(!pasted("curl https://a", "curl https://a -H 'x: y'"));
    try testing.expect(!pasted("", "https://example.com/curl"));
}

test "paste_curl: the clipboard is the bar's command when they start alike" {
    try testing.expect(same_start("curl 'https://a.test/x' \\\n  -H 'accept: */*'", "curl 'https://a.test/x' \\   -H 'accept: */*'"));
    try testing.expect(!same_start("curl https://other.test/path/one", "curl https://a.test/x/long/path"));
    try testing.expect(same_start("curl https://a.test", "curl https://a.test"));
}

const builder = @import("../../net/http/builder.zig");
const codegen = @import("../codegen/codegen.zig");

fn test_sys() @import("../../platform/sys.zig").Sys {
    return .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
}

// Dover's cURL snippet of a request, pasted back, sends the same bytes.
fn expect_round_trip(a: std.mem.Allocator, req: model.Request) !void {
    const first = try builder.build(test_sys(), a, req, .{}, .{});
    const snippet = codegen.generate(a, .http, .curl, codegen.http_ctx(first));
    const got = try curl.parse(a, snippet);
    const again: model.Request = .{
        .id = "",
        .name = "",
        .method = got.method,
        .url = got.url,
        .headers = got.headers,
        .body = got.body,
        .auth = got.auth,
    };
    const second = try builder.build(test_sys(), a, again, .{}, .{});
    try testing.expectEqual(first.method, second.method);
    try testing.expectEqualStrings(first.url, second.url);
    try testing.expectEqualStrings(first.body, second.body);
    try testing.expectEqual(first.headers.len, second.headers.len);
    for (first.headers, second.headers) |x, y| {
        try testing.expectEqualStrings(x.name, y.name);
        try testing.expectEqualStrings(x.value, y.value);
    }
}

test "paste_curl: Dover's own cURL snippet pastes back as the same request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expect_round_trip(a, .{
        .id = "",
        .name = "",
        .method = .POST,
        .url = "https://api.example.com/v1/items",
        .params = &.{.{ .id = "p", .key = "q", .value = "a b" }},
        .headers = &.{.{ .id = "h", .key = "X-Trace", .value = "1" }},
        .body = .{ .kind = .json, .raw_text = "{\n  \"name\": \"Budi\",\n  \"n\": [1, 2]\n}" },
        .auth = .{ .kind = .bearer, .bearer_token = "t0k.en" },
    });
    try expect_round_trip(a, .{
        .id = "",
        .name = "",
        .method = .PUT,
        .url = "https://a.test/form",
        .body = .{ .kind = .form, .form_entries = &.{
            .{ .id = "1", .key = "user", .value = "budi" },
            .{ .id = "2", .key = "note", .value = "a&b=c d" },
        } },
        .auth = .{ .kind = .basic, .basic_username = "u", .basic_password = "p:w" },
    });
    try expect_round_trip(a, .{ .id = "", .name = "", .method = .GET, .url = "https://a.test/x?y=1" });
    try expect_round_trip(a, .{
        .id = "",
        .name = "",
        .method = .DELETE,
        .url = "https://a.test/t/9",
        .body = .{ .kind = .raw, .raw_text = "plain text body" },
    });
}
