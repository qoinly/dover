const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const color_maps = @import("../../core/theme/color_maps.zig");
const fonts = @import("../../core/theme/fonts.zig");
const introspect = @import("../../net/graphql_introspect.zig");
const gql_schema = @import("../../net/graphql_schema.zig");
const graphql_fragments = @import("../../net/graphql_fragments.zig");
const fragment_store = @import("../../store/fragment_store.zig");
const net_send = @import("../../net/send.zig");
const ta = zigui.kit.textarea;

// Schema-driven autocomplete for the GraphQL query editor. Candidates come from the introspected
// schema (net/graphql_introspect.load_schema), resolved from the caret's position: inside a selection
// set -> the current type's fields; inside a field's () -> its argument names; after `arg:` -> the
// argument's enum values. Mirrors var_complete's textarea-popup machinery (dynamic candidates interned
// into an app-owned buffer, nav driven by the zigui textarea Completion contract), but the query editor
// reuses app.editors.body, so var_complete.tick_body is gated off for GraphQL and this drives it.

const MONO = fonts.mono;
const MAX = 12;
const ROW_H = 26;
const PAD = 4;
const W = 340;

const Item = struct {
    name: []const u8, // inserted, and shown as the label
    detail: []const u8 = "", // the field/arg type, or "enum" (muted, on the right)
};

pub const State = struct {
    nav: ta.Completion = .{},
    caret: [4]f32 = .{ 0, 0, 0, 0 },
    shown: [MAX]Item = undefined,
    shown_count: usize = 0,
    start: usize = 0, // byte offset where the fragment being completed begins
    strbuf: [4096]u8 = undefined, // candidate strings, rebuilt each frame (hud reads same-frame)
    strlen: usize = 0,
    suppressed: bool = false, // after Esc, until the text changes
    body_seq: u64 = 0,
    frag_names: []const []const u8 = &.{}, // library fragment names for a `...` spread (per-tick scratch)
};

// Recompute the popup for this frame (only on the focused GraphQL query editor with a loaded schema).
pub fn tick(app: *App) void {
    const st = &app.gql_complete;
    if (st.nav.commit) {
        st.nav.commit = false;
        accept(app);
        return;
    }
    if (app.editors.protocol != .graphql or !app.editors.body.focused) {
        st.nav.open = false;
        return;
    }
    // The schema is optional: keyword / directive / literal completion works without one; only
    // field / argument / type-name candidates need it.
    var schema_val = introspect.load_schema(app);
    const schema: ?*const gql_schema.Schema = if (schema_val) |*s| s else null;
    const ed = &app.editors.body;
    if (st.nav.dismiss) {
        st.nav.dismiss = false;
        st.suppressed = true;
    }
    if (ed.buf.edit_seq != st.body_seq) { // a keystroke re-arms after Esc
        st.suppressed = false;
        st.body_seq = ed.buf.edit_seq;
    }
    if (st.suppressed) {
        st.nav.open = false;
        return;
    }
    const value = ed.buf.slice();
    const caret = @min(ed.caret, value.len);
    const ctx = resolve(schema, value, caret) orelse {
        st.nav.open = false;
        return;
    };
    fill_and_open(app, schema, ctx);
}

fn fill_and_open(app: *App, schema: ?*const gql_schema.Schema, ctx: Ctx) void {
    const st = &app.gql_complete;
    st.start = ctx.frag_start;
    st.strlen = 0;
    st.shown_count = 0;
    var scratch = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer scratch.deinit();
    // A `...` spread completes against the collection's fragment library (loaded fresh so the modal's
    // edits show immediately). The names live in scratch, read only within this fill() call.
    if (ctx.kind == .fragment_spread) st.frag_names = load_fragment_names(app, scratch.allocator());
    fill(st, scratch.allocator(), schema, ctx);
    if (st.shown_count == 0) {
        st.nav.open = false;
        return;
    }
    if (!st.nav.open) st.nav.selected = 0;
    st.nav.open = true;
    st.nav.count = @intCast(st.shown_count);
    if (st.nav.selected >= st.shown_count) st.nav.selected = @intCast(st.shown_count - 1);
}

fn fill(st: *State, a: std.mem.Allocator, schema: ?*const gql_schema.Schema, ctx: Ctx) void {
    switch (ctx.kind) {
        .keyword => {
            // Operation keywords, offered at the top level. Schema-independent.
            inline for (.{
                .{ "query", "operation" },
                .{ "mutation", "operation" },
                .{ "subscription", "operation" },
                .{ "fragment", "fragment" },
            }) |kw| {
                if (match(kw[0], ctx.frag)) if (!add(st, kw[0], kw[1])) return;
            }
        },
        .directive => {
            // Built-in directives (after `@`). Schema-independent.
            inline for (.{
                .{ "include", "if: Boolean!" },
                .{ "skip", "if: Boolean!" },
                .{ "deprecated", "reason: String" },
            }) |dv| {
                if (match(dv[0], ctx.frag)) if (!add(st, dv[0], dv[1])) return;
            }
        },
        .literal => {
            inline for (.{ "true", "false", "null" }) |lit| {
                if (match(lit, ctx.frag)) if (!add(st, lit, "")) return;
            }
        },
        .type_name => {
            const s = schema orelse return;
            for (s.types) |*ty| {
                if (std.mem.startsWith(u8, ty.name, "__")) continue;
                const ok = switch (ctx.type_scope) {
                    .composite => ty.kind == .object or ty.kind == .interface or ty.kind == .@"union",
                    .any => ty.kind != .unknown,
                };
                if (!ok or !match(ty.name, ctx.frag)) continue;
                if (!add(st, ty.name, kind_label(ty.kind))) return;
            }
        },
        .field => {
            // __typename is a meta-field valid in every selection set, schema or not.
            if (match("__typename", ctx.frag)) if (!add(st, "__typename", "String!")) return;
            const s = schema orelse return;
            const ty = s.find(ctx.owner) orelse return;
            for (ty.fields) |fl| {
                if (!match(fl.name, ctx.frag)) continue;
                if (!add(st, fl.name, fl.type.display(a))) return;
            }
        },
        .arg => {
            const s = schema orelse return;
            const ty = s.find(ctx.owner) orelse return;
            for (ty.fields) |fl| {
                if (!std.mem.eql(u8, fl.name, ctx.field)) continue;
                for (fl.args) |arg| {
                    if (!match(arg.name, ctx.frag)) continue;
                    if (!add(st, arg.name, arg.type.display(a))) return;
                }
            }
        },
        .enum_value => {
            const s = schema orelse return;
            const ty = s.find(ctx.owner) orelse return;
            for (ty.enum_values) |ev| {
                if (!match(ev.name, ctx.frag)) continue;
                if (!add(st, ev.name, "enum")) return;
            }
        },
        .fragment_spread => {
            // Fragment names from the collection library (staged in fill_and_open). Schema-independent.
            for (st.frag_names) |name| {
                if (!match(name, ctx.frag)) continue;
                if (!add(st, name, "fragment")) return;
            }
        },
    }
}

// The fragment names in the active request's collection library (empty on any miss). Allocated in `a`.
fn load_fragment_names(app: *App, a: std.mem.Allocator) []const []const u8 {
    const rid = net_send.active_rid(app) orelse return &.{};
    const dir = app.store.collection_dir(rid) orelse app.store.root;
    const src = fragment_store.load(app.sys, a, dir);
    if (src.len == 0) return &.{};
    const lib = graphql_fragments.parse_library(a, src) catch return &.{};
    const names = a.alloc([]const u8, lib.len) catch return &.{};
    for (lib, 0..) |fr, i| names[i] = fr.name;
    return names;
}

fn kind_label(kind: gql_schema.Kind) []const u8 {
    return switch (kind) {
        .object => "type",
        .interface => "interface",
        .@"union" => "union",
        .@"enum" => "enum",
        .input_object => "input",
        .scalar => "scalar",
        else => "",
    };
}

fn add(st: *State, name: []const u8, detail: []const u8) bool {
    if (st.shown_count >= st.shown.len) return false;
    const n = intern(st, name) orelse return false;
    const d = intern(st, detail) orelse "";
    st.shown[st.shown_count] = .{ .name = n, .detail = d };
    st.shown_count += 1;
    return true;
}

// A prefix hit ranks first; otherwise a case-insensitive substring hit (still useful).
fn match(name: []const u8, frag: []const u8) bool {
    if (frag.len == 0) return true;
    if (frag.len > name.len) return false;
    if (std.ascii.startsWithIgnoreCase(name, frag)) return true;
    return contains_ci(name, frag);
}

const CtxKind = enum { field, arg, enum_value, keyword, directive, type_name, literal, fragment_spread };
const TypeScope = enum { composite, any }; // type_name: object/interface/union, or every named type
const Ctx = struct {
    kind: CtxKind,
    frag: []const u8,
    frag_start: usize,
    owner: []const u8 = "", // field: the current type; arg: the parent type; enum_value: the enum type
    field: []const u8 = "", // arg: the field whose args are listed
    type_scope: TypeScope = .any, // type_name only
};

// Decide what to suggest at `caret` by scanning the document up to the fragment: track the selection-
// set type stack, and whether the caret sits in an argument list (before/after a `:`). Best-effort,
// not a full parser (nested input-object literals in args are treated as opaque).
const Pend = enum { none, op_kw, on_kw }; // the token just before the fragment steers what to suggest

fn resolve(schema: ?*const gql_schema.Schema, text: []const u8, caret: usize) ?Ctx {
    var fs = caret;
    while (fs > 0 and is_name(text[fs - 1])) fs -= 1;
    const frag = text[fs..caret];
    // A fragment spread `...Name` (or a bare `...`, which lists the whole library) is a deliberate
    // trigger, so it opens even with no name typed yet, unlike the other contexts below.
    if (fs >= 3 and text[fs - 1] == '.' and text[fs - 2] == '.' and text[fs - 3] == '.')
        return .{ .kind = .fragment_spread, .frag = frag, .frag_start = fs };
    if (frag.len == 0) return null; // wait for the first char (avoids an always-open popup)
    if (fs > 0 and text[fs - 1] == '@') return .{ .kind = .directive, .frag = frag, .frag_start = fs };
    if (fs > 0 and (text[fs - 1] == '.' or text[fs - 1] == '$')) return null; // dotted name / $variable
    if (in_var_template(text[0..caret])) return null; // inside {{ }}: a Dover variable, not a schema name

    const query_type = if (schema) |s| s.query_type else "";
    var stack: [64][]const u8 = undefined;
    var depth: usize = 0;
    var cur_field_type: []const u8 = query_type;
    var last_field: []const u8 = "";
    var in_paren = false;
    var paren_parent: []const u8 = "";
    var paren_field: []const u8 = "";
    var paren_depth: usize = 0; // the selection-set depth where the current '(' opened
    var arg_name: []const u8 = "";
    var after_colon = false;
    var pending: Pend = .none;

    var i: usize = 0;
    while (i < fs) {
        const c = text[i];
        switch (c) {
            '#' => {
                while (i < fs and text[i] != '\n') i += 1;
            },
            '"' => i = skip_string(text, i, fs),
            '{' => {
                if (!in_paren) {
                    if (depth < stack.len) stack[depth] = cur_field_type;
                    depth += 1;
                }
                pending = .none;
                i += 1;
            },
            '}' => {
                if (!in_paren and depth > 0) depth -= 1;
                pending = .none;
                i += 1;
            },
            '(' => {
                in_paren = true;
                paren_parent = if (depth > 0 and depth <= stack.len) stack[depth - 1] else cur_field_type;
                paren_field = last_field;
                paren_depth = depth;
                arg_name = "";
                after_colon = false;
                pending = .none;
                i += 1;
            },
            ')' => {
                in_paren = false;
                pending = .none;
                i += 1;
            },
            ':' => {
                if (in_paren) after_colon = true;
                pending = .none;
                i += 1;
            },
            ',' => {
                if (in_paren) {
                    after_colon = false;
                    arg_name = "";
                }
                pending = .none;
                i += 1;
            },
            else => {
                if (is_name_start(c)) {
                    const s = i;
                    while (i < fs and is_name(text[i])) i += 1;
                    const w = text[s..i];
                    if (in_paren) {
                        if (!after_colon) arg_name = w;
                    } else if (std.mem.eql(u8, w, "on")) {
                        pending = .on_kw; // a type condition follows (inline or fragment definition)
                    } else if (depth == 0) {
                        if (std.mem.eql(u8, w, "mutation")) {
                            cur_field_type = if (schema) |sc| sc.mutation_type else "";
                            pending = .op_kw;
                        } else if (std.mem.eql(u8, w, "subscription")) {
                            cur_field_type = if (schema) |sc| sc.subscription_type else "";
                            pending = .op_kw;
                        } else if (std.mem.eql(u8, w, "query")) {
                            cur_field_type = query_type;
                            pending = .op_kw;
                        } else if (std.mem.eql(u8, w, "fragment")) {
                            pending = .op_kw;
                        } else pending = .none;
                    } else {
                        last_field = w;
                        cur_field_type = field_type(schema, if (depth <= stack.len) stack[depth - 1] else "", w);
                        pending = .none;
                    }
                } else i += 1;
            },
        }
    }

    if (pending == .on_kw) {
        if (schema == null) return null;
        return .{ .kind = .type_name, .frag = frag, .frag_start = fs, .type_scope = .composite };
    }
    if (in_paren) {
        if (paren_depth == 0) {
            // Operation variable definitions: `query Foo($id: <type>)`. A type follows the `:`.
            if (!after_colon) return null; // typing the $var name itself
            if (schema == null) return null;
            return .{ .kind = .type_name, .frag = frag, .frag_start = fs, .type_scope = .any };
        }
        if (after_colon) {
            // Argument value position: enum values for an enum arg, else the literal atoms.
            const at = arg_type(schema, paren_parent, paren_field, arg_name);
            if (schema) |s| if (s.find(at)) |ty| if (ty.kind == .@"enum")
                return .{ .kind = .enum_value, .frag = frag, .frag_start = fs, .owner = at };
            return .{ .kind = .literal, .frag = frag, .frag_start = fs };
        }
        if (paren_field.len == 0) return null;
        return .{ .kind = .arg, .frag = frag, .frag_start = fs, .owner = paren_parent, .field = paren_field };
    }
    if (depth == 0) {
        if (pending == .op_kw) return null; // typing an operation / fragment name
        return .{ .kind = .keyword, .frag = frag, .frag_start = fs };
    }
    if (depth > stack.len) return null;
    return .{ .kind = .field, .frag = frag, .frag_start = fs, .owner = stack[depth - 1] };
}

fn field_type(schema: ?*const gql_schema.Schema, type_name: []const u8, field_name: []const u8) []const u8 {
    const s = schema orelse return "";
    const t = s.find(type_name) orelse return "";
    for (t.fields) |fl| if (std.mem.eql(u8, fl.name, field_name)) return fl.type.named();
    return "";
}

fn arg_type(schema: ?*const gql_schema.Schema, parent: []const u8, field: []const u8, arg: []const u8) []const u8 {
    const s = schema orelse return "";
    const t = s.find(parent) orelse return "";
    for (t.fields) |fl| if (std.mem.eql(u8, fl.name, field)) {
        for (fl.args) |ar| if (std.mem.eql(u8, ar.name, arg)) return ar.type.named();
    };
    return "";
}

fn skip_string(text: []const u8, at: usize, end: usize) usize {
    var i = at;
    if (i + 2 < end and text[i + 1] == '"' and text[i + 2] == '"') { // """block"""
        i += 3;
        while (i + 2 < end and !(text[i] == '"' and text[i + 1] == '"' and text[i + 2] == '"')) i += 1;
        return if (i + 2 < end) i + 3 else end;
    }
    i += 1;
    while (i < end and text[i] != '"') : (i += 1) {
        if (text[i] == '\\' and i + 1 < end) i += 1;
    }
    return if (i < end) i + 1 else end;
}

// True when the caret sits inside an unterminated {{ (a Dover template), so schema completion
// stands down there.
fn in_var_template(head: []const u8) bool {
    const open = std.mem.lastIndexOf(u8, head, "{{") orelse return false;
    const close = std.mem.lastIndexOf(u8, head, "}}");
    return close == null or close.? < open;
}

fn is_name_start(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}
fn is_name(c: u8) bool {
    return is_name_start(c) or (c >= '0' and c <= '9');
}

fn accept(app: *App) void {
    const st = &app.gql_complete;
    const ed = &app.editors.body;
    if (st.nav.selected >= st.shown_count) return;
    const value = ed.buf.slice();
    const caret = @min(ed.caret, value.len);
    if (st.start > caret) return;
    ed.replace_range(st.start, caret, st.shown[st.nav.selected].name);
    app.editors.focus(.body); // a click-to-accept blurred the editor
    st.suppressed = true;
    st.body_seq = ed.buf.edit_seq;
    st.nav.open = false;
}

pub fn hud(f: *Frame, app: *App) ?*Node {
    const st = &app.gql_complete;
    if (!st.nav.open or st.shown_count == 0 or st.caret[3] == 0) return null;
    const cx = st.caret[0];
    const cy = st.caret[1];
    const ch = st.caret[3];
    const list_h = @as(f32, @floatFromInt(st.shown_count)) * ROW_H + PAD * 2;

    var py = cy + ch + 2;
    if (py + list_h > f.size.height and cy - list_h >= 0) py = cy - list_h - 2;
    var px = cx;
    if (px + W > f.size.width) px = @max(0, f.size.width - W);

    var rows: std.ArrayList(*Node) = .empty;
    for (0..st.shown_count) |i| rows.append(f.arena, row(f, app, st.shown[i], i == st.nav.selected, i)) catch {};
    const list = zigui.col(.{
        .width = W,
        .bg = f.theme.popover,
        .border = f.theme.border,
        .radius = 8,
        .pad = .{ .px = PAD },
        .backdrop_mask = true,
    }, rows.toOwnedSlice(f.arena) catch &.{});

    return zigui.col(.{ .cross = .flex_start }, &.{
        zigui.col(.{ .height = py }, &.{}),
        zigui.row(.{}, &.{ zigui.col(.{ .width = px }, &.{}), list }),
    });
}

const RowClick = struct { app: *App, index: usize };

fn on_row(ctx: ?*anyopaque) void {
    // Runs from the mouse-down callback (outside render()); defer the accept to tick().
    const rc: *RowClick = @ptrCast(@alignCast(ctx orelse return));
    rc.app.gql_complete.nav.selected = @intCast(rc.index);
    rc.app.gql_complete.nav.commit = true;
}

fn row(f: *Frame, app: *App, it: Item, selected: bool, index: usize) *Node {
    const t = f.theme;
    const rc = f.arena.create(RowClick) catch unreachable;
    rc.* = .{ .app = app, .index = index };
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .grow = 1 }, &.{zigui.text(it.name, .{
        .size = 13,
        .font_family = MONO,
        .truncate = true,
        .color = if (selected) t.accent_foreground else t.foreground,
    })})) catch {};
    if (it.detail.len > 0) kids.append(f.arena, zigui.col(.{ .shrink = 0, .max_width = 150 }, &.{zigui.text(it.detail, .{
        .size = 12,
        .muted = true,
        .font_family = MONO,
        .truncate = true,
    })})) catch {};
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 8 },
        .height = ROW_H,
        .radius = 5,
        .bg = if (selected) t.accent else null,
        .hover_bg = if (selected) null else zigui.mix(t.popover, t.muted, 0.5),
        .on_click = on_row,
        .click_ctx = rc,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn intern(st: *State, s: []const u8) ?[]const u8 {
    if (st.strlen + s.len > st.strbuf.len) return null;
    const out = st.strbuf[st.strlen .. st.strlen + s.len];
    @memcpy(out, s);
    st.strlen += s.len;
    return out;
}

fn contains_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const testing = std.testing;

const test_schema =
    \\{"__schema":{"queryType":{"name":"Query"},"types":[
    \\  {"kind":"OBJECT","name":"Query","fields":[
    \\    {"name":"country","args":[{"name":"code","type":{"kind":"SCALAR","name":"ID"}},{"name":"filter","type":{"kind":"ENUM","name":"Lang"}}],"type":{"kind":"OBJECT","name":"Country"}},
    \\    {"name":"continents","args":[],"type":{"kind":"OBJECT","name":"Continent"}}
    \\  ]},
    \\  {"kind":"OBJECT","name":"Country","fields":[
    \\    {"name":"name","args":[],"type":{"kind":"SCALAR","name":"String"}},
    \\    {"name":"capital","args":[],"type":{"kind":"SCALAR","name":"String"}}
    \\  ]},
    \\  {"kind":"ENUM","name":"Lang","enumValues":[{"name":"EN"},{"name":"FR"}]}
    \\]}}
;

fn resolve_at(a: std.mem.Allocator, marker: []const u8) !?Ctx {
    // `marker` uses `|` to mark the caret. The text is arena-owned so the returned Ctx's frag (which
    // slices into it) outlives this helper.
    const caret = std.mem.indexOfScalar(u8, marker, '|').?;
    const text = try a.alloc(u8, marker.len - 1);
    @memcpy(text[0..caret], marker[0..caret]);
    @memcpy(text[caret..], marker[caret + 1 ..]);
    const schema = try gql_schema.parse_introspection(a, test_schema);
    return resolve(&schema, text, caret);
}

test "resolve: top-level field, nested field, arg name, enum value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // top-level: fields of Query
    const c1 = (try resolve_at(a, "{ coun|")).?;
    try testing.expectEqual(CtxKind.field, c1.kind);
    try testing.expectEqualStrings("Query", c1.owner);
    try testing.expectEqualStrings("coun", c1.frag);

    // nested: fields of Country
    const c2 = (try resolve_at(a, "{ country { nam|")).?;
    try testing.expectEqual(CtxKind.field, c2.kind);
    try testing.expectEqualStrings("Country", c2.owner);

    // argument name of country()
    const c3 = (try resolve_at(a, "{ country(co|")).?;
    try testing.expectEqual(CtxKind.arg, c3.kind);
    try testing.expectEqualStrings("Query", c3.owner);
    try testing.expectEqualStrings("country", c3.field);

    // enum value after filter:
    const c4 = (try resolve_at(a, "{ country(filter: E|")).?;
    try testing.expectEqual(CtxKind.enum_value, c4.kind);
    try testing.expectEqualStrings("Lang", c4.owner);
}

test "resolve: keyword, directive, type condition, variable type, literal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // top-level operation keyword
    const k = (try resolve_at(a, "qu|")).?;
    try testing.expectEqual(CtxKind.keyword, k.kind);
    try testing.expectEqualStrings("qu", k.frag);
    // ...but the operation *name* after a keyword is not a keyword position
    try testing.expectEqual(@as(?Ctx, null), try resolve_at(a, "query Get|"));

    // a directive after '@'
    const d = (try resolve_at(a, "{ name @inc|")).?;
    try testing.expectEqual(CtxKind.directive, d.kind);
    try testing.expectEqualStrings("inc", d.frag);

    // a type condition after 'on' (inline fragment) -> composite types only
    const tc = (try resolve_at(a, "{ ... on Coun|")).?;
    try testing.expectEqual(CtxKind.type_name, tc.kind);
    try testing.expectEqual(TypeScope.composite, tc.type_scope);

    // a variable's declared type -> any named type
    const vt = (try resolve_at(a, "query Foo($id: I|")).?;
    try testing.expectEqual(CtxKind.type_name, vt.kind);
    try testing.expectEqual(TypeScope.any, vt.type_scope);

    // a non-enum argument value -> literal atoms
    const lit = (try resolve_at(a, "{ country(code: t|")).?;
    try testing.expectEqual(CtxKind.literal, lit.kind);
}
