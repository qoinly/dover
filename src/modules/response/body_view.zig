const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const ta = zigui.kit.textarea;
const find = @import("../../core/widget/find.zig");
const Editors = @import("../request/Editors.zig");
const model = @import("../../model/root.zig");

const overlay = @import("../../core/shell/overlay.zig");
const watch = @import("watch.zig");
const watch_set = @import("watch_set.zig");
const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;

fn focus_resp(app: *App) void {
    app.editors.focus(.resp);
}

// Read-only code view of the response body. `spans` colours the body (JSON/XML on Preview); pass an
// empty slice for plain Raw text. When `pickable` (JSON Preview), a click or a tap on a value
// opens a menu for it at the caret: copy the value or its path, add an assertion, watch it.
pub fn view(f: *Frame, app: *App, spans: ?ta.SpanFn, pickable: bool) *Node {
    const ed = zigui.textarea(&app.editors.resp, .{
        .label = "Response body",
        .span_fn = spans,
        .grow = 1, // fill the response content region (no stale-rect one-frame lag)
        .bordered = false,
        .wrap = app.settings.word_wrap,
        .wrap_indent = true, // wrapped JSON continuations hang-indent under their line
        .read_only = true,
        .line_numbers = true,
        .code_edits = true, // bracket-match read aid (edit smarts no-op on read-only)
        .folding = true,
        .match_ranges = find.ranges_for(app, .resp),
        .active_match = find.active_for(app, .resp),
        .font_family = MONO,
        .on_focus = zigui.on(App, focus_resp),
        .on_pick = if (pickable) on_pick_value else null,
        .hover_span_fn = if (pickable) hover_span else null,
        .caret_out = &app.resp_pick_rect,
    });
    const note = cut_note(app);
    if (find.editor_bar(f, app, .resp)) |b| {
        return zigui.col(.{ .grow = 1 }, if (note) |n| &.{ b, n, ed } else &.{ b, ed });
    }
    if (note) |n| return zigui.col(.{ .grow = 1 }, &.{ n, ed });
    return ed;
}

const CUT_NOTE = std.fmt.comptimePrint(
    "Showing the first {d} MB; the response was larger.",
    .{model.ResponseRecord.BODY_CAP >> 20},
);

// The network keeps only the first BODY_CAP bytes of a body; a line over the view says so when
// this one was longer, so a cut body is never taken for the whole of it.
fn cut_note(app: *App) ?*Node {
    const r = app.editors.loaded_resp orelse return null;
    if (!r.body_cut) return null;
    std.debug.assert(r.body_text.len <= model.ResponseRecord.BODY_CAP);
    std.debug.assert(CUT_NOTE.len > 0);
    const t = zigui.text(CUT_NOTE, .{ .size = 12, .muted = true });
    return zigui.row(.{ .cross = .center, .pad = .{ .px = 12 }, .height = 30, .shrink = 0 }, &.{t});
}

// A click or tap in the JSON view: on a value, its menu opens. ctx is the App (zigui.textarea
// sets it). Runs as a pointer thunk, so it only touches app state (no frame-ctx calls).
fn on_pick_value(ctx: ?*anyopaque, offset: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx orelse return));
    const text = app.editors.resp.buf.slice();
    if (offset >= text.len) return;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    // Only a value opens the menu; a tap on punctuation or a key does nothing.
    const hit = pick_at(arena.allocator(), text, offset) orelse return;
    remember(app.editors.resp_rev, offset, hit);
    overlay.open_resp_pick(app, offset);
}

// The open menu's value path, found once when it opened (the menu is built every frame, and
// the walk to a value deep in a large body is not free). Keyed by the response's revision and
// the byte, as the hover cache is.
var menu_rev: u64 = std.math.maxInt(u64);
var menu_off: usize = 0;
var menu_path_buf: [1024]u8 = undefined;
var menu_path_len: usize = 0;
var menu_unit_buf: [watch_set.UNIT_MAX]u8 = undefined;
var menu_unit_len: ?usize = null;

fn remember(rev: u64, offset: usize, hit: Hit) void {
    const path = hit.path;
    std.debug.assert(path.len > 0);
    if (path.len > menu_path_buf.len) {
        menu_rev = std.math.maxInt(u64); // too long to keep: found again when asked
        return;
    }
    @memcpy(menu_path_buf[0..path.len], path);
    menu_path_len = path.len;
    menu_unit_len = null;
    if (hit.unit) |u| {
        std.debug.assert(u.len <= menu_unit_buf.len);
        @memcpy(menu_unit_buf[0..u.len], u);
        menu_unit_len = u.len;
    }
    menu_rev = rev;
    menu_off = offset;
}

pub const PickAction = enum { assert, copy_value, copy_path, watch };

pub const Picked = struct { path: []const u8, unit: ?[]const u8 };

// The assertion path of the value at `offset` ("res.body.a[0]"), for the menu's labels, and
// its text when it is a string that would pass as a unit.
pub fn picked(a: std.mem.Allocator, app: *App, offset: usize) ?Picked {
    const rev = app.editors.resp_rev;
    if (rev == menu_rev and offset == menu_off) {
        const unit = if (menu_unit_len) |n| menu_unit_buf[0..n] else null;
        return .{ .path = menu_path_buf[0..menu_path_len], .unit = unit };
    }
    const text = app.editors.resp.buf.slice();
    if (offset >= text.len) return null;
    const hit = pick_at(a, text, offset) orelse return null;
    std.debug.assert(hit.path.len > 0);
    remember(rev, offset, hit);
    return .{ .path = hit.path, .unit = hit.unit };
}

// Use as Unit: the string at `offset` becomes watch `i`'s unit, read from its path from now on.
pub fn pick_unit(app: *App, offset: usize, i: usize) void {
    const text = app.editors.resp.buf.slice();
    if (offset >= text.len) return;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const hit = pick_at(arena.allocator(), text, offset) orelse return;
    watch.use_unit(app, i, hit.path, hit.unit orelse return);
}

// What a tapped or clicked value is used for: an assertion on it, or its value or path copied.
pub fn pick_action(app: *App, offset: usize, what: PickAction) void {
    const text = app.editors.resp.buf.slice();
    if (offset >= text.len) return;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const hit = pick_at(arena.allocator(), text, offset) orelse return;
    switch (what) {
        .assert => {},
        .copy_value => {
            zigui.set_clipboard(hit.value);
            return app.toast("Value copied", .success);
        },
        .copy_path => {
            zigui.set_clipboard(hit.path);
            return app.toast("Path copied", .success);
        },
        .watch => return watch.toggle_value(app, .{
            .path = hit.path,
            .value = hit.value,
            .number = is_number(hit.raw),
        }),
    }
    const set = &app.editors.assert_set;
    if (set.count >= set.rows.len) return app.toast("Assert table is full", .destructive);
    Editors.add_assert(set);
    const row = &set.rows[set.count - 1];
    row.expr.set(hit.path[0..@min(hit.path.len, row.expr.buf.len)]);
    row.value.set(hit.value[0..@min(hit.value.len, row.value.buf.len)]);
    row.set_op("eq");
    // Reveal the new row in the active protocol's Scripts > Assert tab.
    switch (app.editors.protocol) {
        .graphql => app.graphql_section = .scripts,
        else => app.request_section = .scripts,
    }
    app.script_stage = .assert;
    app.toast("Added assertion", .success);
}

// The byte range of the JSON value under the pointer, for the hover highlight. Cached per response
// text (its revision: the buffer's address never changes) + last range so a pointer resting on
// one value doesn't rescan every frame.
var hover_rev: u64 = std.math.maxInt(u64);
var hover_last: ?[2]u32 = null;

fn hover_span(ctx: ?*anyopaque, offset: usize) ?[2]u32 {
    const app: *App = @ptrCast(@alignCast(ctx orelse return null));
    const text = app.editors.resp.buf.slice();
    if (app.editors.resp_rev != hover_rev) {
        hover_rev = app.editors.resp_rev;
        hover_last = null;
    }
    if (hover_last) |r| if (offset >= r[0] and offset < r[1]) return r;
    hover_last = value_at(app, offset);
    std.debug.assert(text.len == app.editors.resp.buf.len);
    return hover_last;
}

// The [start, end) of the JSON value (a string that isn't a key, a number, true/false/null) whose
// token covers `offset`, from the response highlighter's checkpoints: a hover costs the few KB
// before the pointer, not a parse from the first byte.
fn value_at(app: *App, offset: usize) ?[2]u32 {
    const ed = app.editors;
    const t = ed.resp_hl.token_at(ed.gpa, &ed.resp.buf, offset) orelse return null;
    const r = t.role orelse return null;
    std.debug.assert(t.start <= offset and offset < t.end);
    return switch (r) {
        .str, .num, .lit_medium => .{ t.start, t.end },
        else => null, // a key, or what isn't JSON
    };
}

const Hit = struct { path: []const u8, value: []const u8, raw: []const u8, unit: ?[]const u8 };

// A raw scalar that JSON writes as a number (not a string, true, false or null).
fn is_number(raw: []const u8) bool {
    std.debug.assert(raw.len > 0);
    return raw[0] == '-' or std.ascii.isDigit(raw[0]);
}

// Find the scalar JSON value whose token spans `offset` in the pretty-printed body, and its path
// (res.body.a.b[0]...). A small position-tracking walk, since std.json gives no byte spans. The
// path is kept as the keys and indices of the containers the walk is inside and written out only
// for the value found, so a click allocates once, not once per element it passes.
fn pick_at(a: std.mem.Allocator, text: []const u8, offset: usize) ?Hit {
    var w: Walk = .{ .text = text, .offset = offset };
    const v = w.value(0) orelse return null;
    var path: std.ArrayList(u8) = .empty;
    path.appendSlice(a, "res.body") catch return null;
    for (w.segs[0..w.found_depth]) |seg| switch (seg) {
        .key => |k| path.print(a, ".{s}", .{k}) catch return null,
        .index => |n| path.print(a, "[{d}]", .{n}) catch return null,
    };
    std.debug.assert(w.found_depth <= PICK_DEPTH);
    std.debug.assert(v.len > 0);
    return .{ .path = path.items, .value = scalar_value(a, v), .raw = v, .unit = raw_unit(a, v) };
}

// A raw JSON string's text when it would pass as a unit; not a number or any other scalar.
fn raw_unit(a: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    std.debug.assert(raw.len > 0);
    if (raw[0] != '"') return null;
    const s = std.json.parseFromSliceLeaky([]const u8, a, raw, .{}) catch return null;
    return watch_set.unit_text(s);
}

// Nesting a click looks through: deeper than this the walk gives up rather than run the stack
// out on a body of ten thousand open brackets.
const PICK_DEPTH = 256;

const Seg = union(enum) { key: []const u8, index: usize };

const Walk = struct {
    text: []const u8,
    offset: usize,
    p: usize = 0,
    segs: [PICK_DEPTH]Seg = undefined, // segs[d]: where in the container at depth d the walk is
    found_depth: usize = 0,

    // The raw scalar at `offset` inside the value at p, or null. Stops at the first element that
    // starts past `offset`: nothing after it can hold it.
    fn value(w: *Walk, depth: usize) ?[]const u8 {
        if (depth >= PICK_DEPTH) return null;
        skip_ws(w.text, &w.p);
        if (w.p >= w.text.len or w.p > w.offset) return null;
        switch (w.text[w.p]) {
            '{' => {
                w.p += 1;
                while (true) {
                    skip_ws(w.text, &w.p);
                    if (w.p >= w.text.len or w.text[w.p] == '}' or w.p > w.offset) return null;
                    const key = read_string(w.text, &w.p) orelse return null;
                    skip_ws(w.text, &w.p);
                    if (w.p < w.text.len and w.text[w.p] == ':') w.p += 1;
                    w.segs[depth] = .{ .key = key };
                    if (w.value(depth + 1)) |v| return v;
                    if (!w.next_item('}')) return null;
                }
            },
            '[' => {
                w.p += 1;
                var idx: usize = 0;
                while (true) : (idx += 1) {
                    skip_ws(w.text, &w.p);
                    if (w.p >= w.text.len or w.text[w.p] == ']' or w.p > w.offset) return null;
                    w.segs[depth] = .{ .index = idx };
                    if (w.value(depth + 1)) |v| return v;
                    if (!w.next_item(']')) return null;
                }
            },
            else => {
                const start = w.p;
                skip_scalar(w.text, &w.p);
                if (w.offset < start or w.offset >= w.p) return null;
                w.found_depth = depth;
                return w.text[start..w.p];
            },
        }
    }

    // Past a ',' to the next item: true. At the container's close (or broken text): false.
    fn next_item(w: *Walk, close: u8) bool {
        skip_ws(w.text, &w.p);
        if (w.p < w.text.len and w.text[w.p] == ',') {
            w.p += 1;
            return true;
        }
        if (w.p < w.text.len and w.text[w.p] == close) w.p += 1;
        return false;
    }
};

fn skip_ws(text: []const u8, p: *usize) void {
    while (p.* < text.len) : (p.* += 1) switch (text[p.*]) {
        ' ', '\t', '\r', '\n' => {},
        else => return,
    };
}

// The inner text of a quoted key, advancing past the closing quote (escapes are skipped as pairs).
fn read_string(text: []const u8, p: *usize) ?[]const u8 {
    if (p.* >= text.len or text[p.*] != '"') return null;
    p.* += 1;
    const start = p.*;
    while (p.* < text.len and text[p.*] != '"') : (p.* += 1) {
        if (text[p.*] == '\\' and p.* + 1 < text.len) p.* += 1;
    }
    const inner = text[start..p.*];
    if (p.* < text.len) p.* += 1;
    return inner;
}

// Advance past one scalar token (string / number / true / false / null).
fn skip_scalar(text: []const u8, p: *usize) void {
    if (p.* >= text.len) return;
    if (text[p.*] == '"') {
        p.* += 1;
        while (p.* < text.len and text[p.*] != '"') : (p.* += 1) {
            if (text[p.*] == '\\' and p.* + 1 < text.len) p.* += 1;
        }
        if (p.* < text.len) p.* += 1;
        return;
    }
    while (p.* < text.len) : (p.* += 1) switch (text[p.*]) {
        ',', ']', '}', ' ', '\t', '\r', '\n' => return,
        else => {},
    };
}

// The bare assertion value: strings decoded + control-char sanitized, others as-is.
fn scalar_value(a: std.mem.Allocator, raw: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return raw;
    return switch (v) {
        .string => |s| sanitize(a, s),
        .bool => |b| if (b) "true" else "false",
        .integer => |n| std.fmt.allocPrint(a, "{d}", .{n}) catch raw,
        .float => |x| std.fmt.allocPrint(a, "{d}", .{x}) catch raw,
        .number_string => |s| s,
        .null => "null",
        else => raw,
    };
}

// Control chars (newline/tab) collapse to a space so a single-line assert cell can't render a tofu box.
fn sanitize(a: std.mem.Allocator, s: []const u8) []const u8 {
    var has = false;
    for (s) |ch| if (ch < 0x20) {
        has = true;
        break;
    };
    if (!has) return s;
    const out = a.alloc(u8, s.len) catch return s;
    for (s, 0..) |ch, i| out[i] = if (ch < 0x20) ' ' else ch;
    return out;
}

const testing = std.testing;

test "pick_at: resolves the value + path under a byte offset" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{
        \\  "data": {
        \\    "country": {
        \\      "name": "Indonesia",
        \\      "codes": [10, 20]
        \\    }
        \\  }
        \\}
    ;
    // offset inside "Indonesia"
    const at_name = std.mem.indexOf(u8, text, "Indonesia").? + 2;
    const h1 = pick_at(a, text, at_name).?;
    try testing.expectEqualStrings("res.body.data.country.name", h1.path);
    try testing.expectEqualStrings("Indonesia", h1.value);
    // offset inside the array element 20
    const at_20 = std.mem.indexOf(u8, text, "20").? + 1;
    const h2 = pick_at(a, text, at_20).?;
    try testing.expectEqualStrings("res.body.data.country.codes[1]", h2.path);
    try testing.expectEqualStrings("20", h2.value);
    // offset on a key, not a value: no hit
    const at_key = std.mem.indexOf(u8, text, "\"name\"").? + 1;
    try testing.expect(pick_at(a, text, at_key) == null);
}

test "a picked string offers itself as a unit; a number or a string that isn't one doesn't" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{ "t": 21, "u": " \u00b0C ", "pct": "%", "s": "a\nb", "long": "kilowatthours", "q": "12", "kw": "kW" }
    ;
    const at = struct {
        fn f(al: std.mem.Allocator, body: []const u8, key: []const u8) ?[]const u8 {
            const k = std.mem.indexOf(u8, body, key).?;
            const v = std.mem.indexOfScalarPos(u8, body, k + key.len, ':').? + 2;
            return pick_at(al, body, v).?.unit;
        }
    }.f;
    try testing.expectEqualStrings("°C", at(a, text, "\"u\"").?);
    try testing.expectEqualStrings("%", at(a, text, "\"pct\"").?);
    try testing.expectEqualStrings("kW", at(a, text, "\"kw\"").?);
    try testing.expect(at(a, text, "\"q\"") == null); // a string of digits reads as a number
    try testing.expect(at(a, text, "\"t\"") == null);
    try testing.expect(at(a, text, "\"s\"") == null);
    try testing.expect(at(a, text, "\"long\"") == null);
}

// A click deep inside a body of a hundred thousand open brackets gives up at PICK_DEPTH instead of
// running the stack out; one at a shallow value still finds it with its path.
test "picking in a very deep body stops at the depth cap, and a shallow pick still works" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep = try a.alloc(u8, 200_001);
    @memset(deep[0..100_000], '[');
    deep[100_000] = '1';
    @memset(deep[100_001..], ']');
    try std.testing.expectEqual(@as(?Hit, null), pick_at(a, deep, 100_000));
    const shallow = "{ \"a\": [ 1, 22 ] }";
    const hit = pick_at(a, shallow, std.mem.indexOf(u8, shallow, "22").?).?;
    try std.testing.expectEqualStrings("res.body.a[1]", hit.path);
    try std.testing.expectEqualStrings("22", hit.value);
}

// A click deep into a long array allocates for the one path it returns, not one per element the
// walk passes on the way there.
test "a pick allocates for its own path only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(arena.allocator(), "{ \"items\": [");
    for (0..2000) |i| try body.print(arena.allocator(), "{{ \"id\": {d} }}, ", .{i});
    try body.appendSlice(arena.allocator(), "0 ] }");
    // Counting over the arena sees every allocation the walk asks for.
    var counting: std.testing.FailingAllocator = .init(arena.allocator(), .{});
    const at = std.mem.lastIndexOf(u8, body.items, "1999").?;
    const hit = pick_at(counting.allocator(), body.items, at).?;
    try std.testing.expectEqualStrings("res.body.items[1999].id", hit.path);
    try std.testing.expectEqualStrings("1999", hit.value);
    try std.testing.expect(counting.alloc_index + counting.resize_index < 16);
}
