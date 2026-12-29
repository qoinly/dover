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
// the field's text is read back each frame. A paste shows as more text changing in one frame
// than a keystroke changes, and it counts only when the clipboard holds that same command, which
// is also where the command is read from: the field folds line breaks and holds 4 KB.

const FIELD = @typeInfo(@FieldType(zigui.TextField, "buf")).array.len;
const TYPED_MAX: usize = 4; // more than an IME commits for one key in one frame

var prev_buf: [FIELD]u8 = undefined;
var prev_len: usize = 0;
var prev_tab: u64 = 0;

// Before Editors.ensure, so the bar is still the one the paste landed in.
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

pub fn pasted(before: []const u8, now: []const u8) bool {
    return curl.is_curl(now) and changed(before, now) > TYPED_MAX;
}

// A paste over a selection changes only the span between what `now` shares with `before` at
// the start and at the end, whatever the lengths around it.
pub fn changed(before: []const u8, now: []const u8) usize {
    var head: usize = 0;
    while (head < before.len and head < now.len and before[head] == now[head]) head += 1;
    var tail: usize = 0;
    while (tail < before.len - head and tail < now.len - head and
        before[before.len - 1 - tail] == now[now.len - 1 - tail]) tail += 1;
    std.debug.assert(head + tail <= now.len);
    return now.len - head - tail;
}

// The clipboard holds the command in the bar: the same bytes but for white space, which the field
// folds. The bar may hold less when the field cut it at its size, or kept the first lines only
// (a Windows one-line field drops the rest of a multi-line paste).
pub fn matches(clip: []const u8, now: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        const gap = i;
        while (i < clip.len and std.ascii.isWhitespace(clip[i])) i += 1;
        while (j < now.len and std.ascii.isWhitespace(now[j])) j += 1;
        if (j == now.len) {
            if (i == clip.len or now.len + 4 > FIELD) return true;
            return j > 0 and std.mem.indexOfAny(u8, clip[gap..i], "\r\n") != null;
        }
        if (i == clip.len or clip[i] != now[j]) return false;
        i += 1;
        j += 1;
    }
}

fn fill(app: *App, base: *const model.Request, before: []const u8, now: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const buf = a.alloc(u8, curl.MAX_INPUT + 4) catch return;
    const clip = zigui.napi.clipboard.read(buf);
    if (!curl.is_curl(clip) or !matches(clip[0..@min(clip.len, curl.MAX_INPUT)], now)) return;
    if (clip.len > curl.MAX_INPUT) return app.toast("That cURL command is too long to read.", .destructive);
    const got = curl.parse(a, clip) catch |err| {
        // The text stays in the bar as pasted, as any other paste would.
        return app.toast(switch (err) {
            error.UnclosedQuote => "Couldn't read that cURL command: a quote is never closed.",
            error.NoUrl => "Couldn't read that cURL command: it has no URL.",
            error.BadUrl => "Couldn't read that cURL command: its URL is not an http or https address Dover can send to.",
            error.Conflict => "Couldn't read that cURL command: it mixes options curl itself refuses together.",
            error.TooLong, error.TooManyArgs => "That cURL command is too long to read.",
            else => "Couldn't read that cURL command.",
        }, .destructive);
    };
    const parts: Editors.Parts = .{
        .method = got.method,
        .url = got.url,
        .headers = got.headers,
        .body = got.body,
        .auth = got.auth,
    };
    if (!Editors.parts_fit(parts, Editors.MAX_KV)) {
        return app.toast("That cURL command has more rows or longer values than a request holds.", .destructive);
    }
    retire(&app.toasts);
    const kept = undo_slot.keep(app.sys.gpa, app.editors, base, before);
    app.editors.set_parts(parts);
    // The field keeps the text it was seeded with while focused; letting it go shows the URL.
    app.editors.blur();
    const msg = message(a, got);
    if (kept) {
        undo_slot.app = app;
        app.toast_action(msg, .default, "Undo", undo, &undo_slot);
    } else app.toast(msg, .default);
}

pub fn message(a: std.mem.Allocator, got: curl.Parsed) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "Request filled from cURL.") catch return "Request filled from cURL.";
    if (got.files_off > 0) {
        out.print(a, " {d} file part{s} {s} off: turn {s} on to send.", .{
            got.files_off,
            if (got.files_off == 1) "" else "s",
            if (got.files_off == 1) "is" else "are",
            if (got.files_off == 1) "it" else "them",
        }) catch {};
    }
    if (got.left_out.len > 0) {
        out.appendSlice(a, " Left out: ") catch {};
        for (got.left_out, 0..) |l, i| {
            if (i > 0) out.appendSlice(a, ", ") catch {};
            out.appendSlice(a, l) catch {};
        }
    }
    return out.items;
}

const UndoSlot = struct {
    app: ?*App = null,
    arena: ?std.heap.ArenaAllocator = null,
    parts: ?Editors.Parts = null,
    tab: [128]u8 = undefined,
    tab_len: usize = 0,

    // The URL is the bar as it read before the paste; false when nothing could be kept.
    fn keep(slot: *UndoSlot, gpa: std.mem.Allocator, ed: *Editors, base: *const model.Request, before: []const u8) bool {
        slot.drop();
        const tab = ed.loaded_tab();
        if (tab.len > slot.tab.len) return false;
        var ar = std.heap.ArenaAllocator.init(gpa);
        const cur = ed.apply_to(base);
        const parts = copy_parts(ar.allocator(), .{
            .method = cur.method,
            .url = before,
            .params = cur.params,
            .path_variables = cur.path_variables,
            .headers = cur.headers,
            .body = cur.body,
            .auth = cur.auth,
        }) catch {
            ar.deinit();
            return false;
        };
        // Rows past the tables' room go back to where a load puts them.
        if (!Editors.parts_fit(parts, std.math.maxInt(usize))) {
            ar.deinit();
            return false;
        }
        slot.arena = ar;
        slot.parts = parts;
        slot.tab_len = tab.len;
        @memcpy(slot.tab[0..tab.len], tab);
        return true;
    }

    // Once only, and only on the request it was kept from.
    fn restore(slot: *UndoSlot, ed: *Editors) bool {
        const parts = slot.parts orelse return false;
        if (!std.mem.eql(u8, ed.loaded_tab(), slot.tab[0..slot.tab_len]) or ed.protocol != .http) return false;
        ed.set_parts(parts);
        ed.blur();
        slot.drop();
        return true;
    }

    fn drop(slot: *UndoSlot) void {
        if (slot.arena) |*ar| ar.deinit();
        slot.arena = null;
        slot.parts = null;
        slot.tab_len = 0;
    }
};
var undo_slot: UndoSlot = .{};

fn copy_parts(a: std.mem.Allocator, p: Editors.Parts) !Editors.Parts {
    return .{
        .method = p.method,
        .url = try a.dupe(u8, p.url),
        .params = try copy_rows(a, p.params),
        .path_variables = try copy_rows(a, p.path_variables),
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

// An earlier toast's Undo would put back what this paste is about to replace.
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
    if (!slot.restore(app.editors)) app.toast("Couldn't undo: another request is open.", .destructive);
}

const testing = std.testing;

test "paste_curl: a paste is more of the bar changing at once than a key changes" {
    try testing.expect(pasted("", "curl https://example.com"));
    try testing.expect(pasted("https://old", "curl -X POST https://example.com"));
    // Typed a key at a time: not a paste.
    try testing.expect(!pasted("curl", "curl "));
    try testing.expect(!pasted("curl ", "curl h"));
    try testing.expect(!pasted("", "https://example.com/curl"));
    // A shorter command over a long selected URL, and a command over a command.
    try testing.expect(pasted("https://a.test/a/very/long/path/that/was/selected/whole?x=1&y=2", "curl https://b.test"));
    try testing.expect(pasted("curl https://a.test -H 'x: 1'", "curl https://b.test -H 'y: 2'"));
    try testing.expectEqual(@as(usize, 2), changed("curl https://a.test", "curl https://bb.test"));
}

test "paste_curl: the clipboard must hold the bar's command, white space aside" {
    try testing.expect(matches("curl 'https://a.test/x' \\\n  -H 'accept: */*'", "curl 'https://a.test/x' \\   -H 'accept: */*'"));
    try testing.expect(!matches("curl -H 'Authorization: Bearer AAA' https://a.test", "curl -H 'Authorization: Bearer BBB' https://a.test"));
    // The bar holding only the start of the clipboard is not this paste, unless the field cut it.
    try testing.expect(!matches("curl https://a.test -H 'x: 1'", "curl https://a.test"));
    try testing.expect(!matches("curl https://a.test", "curl https://a.test -H 'x: 1'"));
    // The first lines of a multi-line paste, cut at a line break; never mid-line.
    try testing.expect(matches("curl 'https://a.test/x' \\\r\n  -H 'accept: */*'", "curl 'https://a.test/x' \\"));
    try testing.expect(matches("curl https://a.test \\\n -H 'a: 1' \\\n -d x=1", "curl https://a.test \\ -H 'a: 1' \\"));
    try testing.expect(!matches("curl https://a.test/x\n", "curl https://a.test/"));
    try testing.expect(!matches("\ncurl https://a.test", ""));
    var buf: [FIELD + 16]u8 = undefined;
    @memcpy(buf[0..20], "curl https://a.test/");
    @memset(buf[20..FIELD], 'x');
    @memcpy(buf[FIELD..][0..13], " -H 'more: 1'");
    try testing.expect(matches(buf[0 .. FIELD + 13], buf[0..FIELD]));
}

test "paste_curl: the toast says which file parts are off and what was left out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try curl.parse(a, "curl https://a.test -F k=@/tmp/a -T up.bin");
    try testing.expectEqualStrings("Request filled from cURL. 1 file part is off: turn it on to send. Left out: -T up.bin", message(a, got));
}

test "paste_curl: set_parts fills a request and Undo puts the old one back, path variables too" {
    var ed: Editors = .{ .gpa = testing.allocator };
    defer ed.deinit();
    const vars = [_]model.KeyValueEntry{.{ .id = "v", .key = "id", .value = "42" }};
    const old_headers = [_]model.KeyValueEntry{.{ .id = "h", .key = "X-Old", .value = "1" }};
    const req: model.Request = .{
        .id = "r",
        .name = "R",
        .method = .GET,
        .url = "https://a.test/users/:id",
        .path_variables = &vars,
        .headers = &old_headers,
        .auth = .{ .kind = .inherit },
    };
    const tab: model.Tab = .{ .id = "r", .kind = .request, .title = "R", .request = &req };
    ed.ensure(null, tab);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try curl.parse(arena.allocator(), "curl https://b.test/p?q=1 -H 'X-New: 2' -d '{\"a\":1}'");
    const parts: Editors.Parts = .{ .method = got.method, .url = got.url, .headers = got.headers, .body = got.body, .auth = got.auth };
    try testing.expect(Editors.parts_fit(parts, Editors.MAX_KV));

    var slot: UndoSlot = .{};
    defer slot.drop();
    try testing.expect(slot.keep(testing.allocator, &ed, &req, ed.url.slice()));
    ed.set_parts(parts);
    const now = ed.apply_to(&req);
    try testing.expectEqual(model.Method.POST, now.method);
    try testing.expectEqualStrings("https://b.test/p?q=1", ed.url.slice());
    try testing.expectEqual(@as(usize, 1), now.params.len);
    try testing.expectEqualStrings("X-New", now.headers[0].key);
    try testing.expectEqual(model.Body.Kind.json, now.body.kind);
    try testing.expectEqual(model.Auth.Kind.none, now.auth.kind);

    try testing.expect(slot.restore(&ed));
    const back = ed.apply_to(&req);
    try testing.expectEqual(model.Method.GET, back.method);
    try testing.expectEqualStrings("https://a.test/users/:id", back.url);
    try testing.expectEqualStrings("42", back.path_variables[0].value);
    try testing.expectEqualStrings("X-Old", back.headers[0].key);
    try testing.expectEqual(model.Auth.Kind.inherit, back.auth.kind);
    try testing.expect(!ed.dirty_vs(&req));
    // Once only.
    try testing.expect(!slot.restore(&ed));
}

test "paste_curl: rows past a table's room or values past a field are refused whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cmd: std.ArrayList(u8) = .empty;
    try cmd.appendSlice(a, "curl https://a.test");
    for (0..Editors.MAX_KV + 1) |i| try cmd.print(a, " -H 'X-{d}: 1'", .{i});
    const many = try curl.parse(a, cmd.items);
    try testing.expect(!Editors.parts_fit(.{ .method = many.method, .url = many.url, .headers = many.headers }, Editors.MAX_KV));
    var q: std.ArrayList(u8) = .empty;
    try q.appendSlice(a, "https://a.test/?");
    for (0..Editors.MAX_KV + 1) |i| try q.print(a, "k{d}=1&", .{i});
    try testing.expect(!Editors.parts_fit(.{ .method = .GET, .url = q.items }, Editors.MAX_KV));
    const long_value = try a.alloc(u8, FIELD + 1);
    @memset(long_value, 'v');
    const rows = [_]model.KeyValueEntry{.{ .id = "", .key = "Cookie", .value = long_value }};
    try testing.expect(!Editors.parts_fit(.{ .method = .GET, .url = "https://a.test", .headers = &rows }, Editors.MAX_KV));
    try testing.expect(Editors.parts_fit(.{ .method = .GET, .url = "https://a.test", .headers = many.headers[0..Editors.MAX_KV] }, Editors.MAX_KV));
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
    // A ' in a value, and a body that starts with @ (which --data would read as a file).
    try expect_round_trip(a, .{
        .id = "",
        .name = "",
        .method = .POST,
        .url = "https://a.test/q?name=o'neil&x=1",
        .headers = &.{.{ .id = "h", .key = "X-Note", .value = "it's 'quoted'" }},
        .body = .{ .kind = .raw, .raw_text = "@not-a-file, it's text" },
    });
}
