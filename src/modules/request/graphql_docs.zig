const std = @import("std");
const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const file_pick = @import("../../core/file_pick.zig");
const fonts = @import("../../core/theme/fonts.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const introspect = @import("../../net/graphql_introspect.zig");
const gql_schema = @import("../../net/graphql_schema.zig");

// The GraphQL Docs tab: the introspected schema, browsable. When no schema is cached for the endpoint,
// a fetch prompt; otherwise the types (skipping the `__` introspection meta types), each with its
// fields/args or enum values.

const MONO = fonts.mono;

pub fn view(f: *Frame, app: *App) *Node {
    const schema = introspect.load_schema(app) orelse return empty(f);
    return zigui.col(.{ .grow = 1 }, &.{
        header(f),
        divider(f),
        zigui.scroll(&app.graphql_docs_scroll, .{ .grow = 1, .bar = .auto }, type_list(f, schema)),
    });
}

fn refresh(app: *App) void {
    introspect.start(app);
}

const SCHEMA_EXT = [_][]const u8{ "graphql", "gql", "graphqls", "sdl", "json" };
const SCHEMA_READ_LIMIT = std.Io.Limit.limited(16 << 20); // 16 MB schema-file ceiling

// Fallback for introspection-disabled endpoints: load a local SDL or introspection-JSON file and
// attach its schema to the active endpoint (so autocomplete + this explorer light up all the same).
fn load_file(app: *App) void {
    if (!has_endpoint(app)) return;
    file_pick.open_once(.{ .title = "Load GraphQL schema (SDL or introspection JSON)", .allowed_extensions = &SCHEMA_EXT, .filter_name = "GraphQL schemas" }, app, on_schema_pick);
}

fn has_endpoint(app: *App) bool {
    if (std.mem.trim(u8, app.editors.url.slice(), " \t\r\n").len > 0) return true;
    app.toast("Set the GraphQL endpoint URL first, so the schema attaches to it.", .destructive);
    return false;
}

// Re-reads the endpoint: on Android the pick lands frames later, after the user is back.
fn on_schema_pick(ctx: *anyopaque, path: []const u8, _: []const u8) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (!has_endpoint(app)) return;
    const ep = app.editors.url.slice();

    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const bytes = std.Io.Dir.cwd().readFileAlloc(app.sys.io, path, arena.allocator(), SCHEMA_READ_LIMIT) catch {
        app.toast("Couldn't read that file.", .destructive);
        return;
    };
    const n = introspect.adopt_source(app, ep, bytes) catch {
        app.toast("That file isn't valid GraphQL SDL or an introspection JSON result.", .destructive);
        return;
    };
    var b2: [64]u8 = undefined;
    app.toast(std.fmt.bufPrint(&b2, "Schema loaded: {d} types", .{n}) catch "Schema loaded", .success);
}

fn sp(w: f32) *Node {
    return zigui.col(.{ .width = w }, &.{});
}

fn header(f: *Frame) *Node {
    const t = f.theme;
    const busy = introspect.busy();
    return zigui.row(.{ .height = 36, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, &.{
        zigui.text("Schema", .{ .size = 12, .color = t.muted_foreground }),
        zigui.row(.{ .grow = 1 }, &.{}),
        btn.button("Load File", .{ .variant = .ghost, .size = .sm, .icon = .file_code, .on_click = zigui.on(App, load_file) }),
        btn.button(if (busy) "Refreshing…" else "Refresh", .{ .variant = .ghost, .size = .sm, .icon = .arrow_clockwise, .on_click = zigui.on(App, refresh) }),
    });
}

fn empty(f: *Frame) *Node {
    const t = f.theme;
    const busy = introspect.busy();
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .gap = .{ .px = 10 }, .bg = t.background }, &.{
        zigui.icon(.network, .{ .size = 22, .color = t.muted_foreground }),
        zigui.text("No schema loaded", .{ .size = 13, .muted = true }),
        zigui.text("Fetch the schema to browse types and power autocomplete.", .{ .size = 12, .muted = true }),
        zigui.row(.{ .cross = .center, .justify = .center, .gap = .{ .px = 8 } }, &.{
            btn.button(if (busy) "Fetching…" else "Fetch Schema", .{ .variant = .default, .size = .sm, .icon = .network, .on_click = zigui.on(App, refresh) }),
            btn.button("Load File", .{ .variant = .outline, .size = .sm, .icon = .file_code, .on_click = zigui.on(App, load_file) }),
        }),
        zigui.text("Introspection disabled? Load a local SDL or introspection JSON file.", .{ .size = 11, .muted = true }),
    });
}

fn type_list(f: *Frame, schema: gql_schema.Schema) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    // Roots first (Query/Mutation/Subscription), then the rest, skipping introspection meta types.
    inline for (.{ .query, .mutation, .subscription }) |which| {
        if (schema.root(which)) |ty| kids.append(f.arena, type_block(f, ty)) catch {};
    }
    for (schema.types) |*ty| {
        if (std.mem.startsWith(u8, ty.name, "__")) continue;
        if (is_root(&schema, ty.name)) continue;
        if (ty.kind == .scalar) continue; // built-in/custom scalars carry no browsable members
        kids.append(f.arena, type_block(f, ty)) catch {};
    }
    return zigui.col(.{ .pad = .{ .px = 12 }, .gap = .{ .px = 14 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn is_root(schema: *const gql_schema.Schema, name: []const u8) bool {
    return std.mem.eql(u8, name, schema.query_type) or
        std.mem.eql(u8, name, schema.mutation_type) or
        std.mem.eql(u8, name, schema.subscription_type);
}

fn type_block(f: *Frame, ty: *const gql_schema.Type) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        kind_badge(f, ty.kind),
        zigui.text(ty.name, .{ .size = 13, .weight = .semi_bold, .color = t.foreground, .font_family = MONO }),
    })) catch {};
    if (ty.description.len > 0) kids.append(f.arena, zigui.text(ty.description, .{ .size = 11, .muted = true })) catch {};

    if (ty.kind == .@"enum") {
        for (ty.enum_values) |ev| kids.append(f.arena, zigui.row(.{ .cross = .center }, &.{
            sp(12),
            zigui.text(ev.name, .{ .size = 12, .font_family = MONO, .color = color_maps.json_string(t) }),
        })) catch {};
    } else {
        for (ty.fields) |fl| kids.append(f.arena, field_row(f, fl)) catch {};
        for (ty.input_fields) |iv| kids.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 6 } }, &.{
            sp(12),
            zigui.text(iv.name, .{ .size = 12, .font_family = MONO, .color = t.foreground }),
            type_ref(f, iv.type),
        })) catch {};
    }
    return zigui.col(.{ .gap = .{ .px = 4 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn field_row(f: *Frame, fl: gql_schema.Field) *Node {
    const t = f.theme;
    var parts: std.ArrayList(*Node) = .empty;
    parts.append(f.arena, sp(12)) catch {};
    parts.append(f.arena, zigui.text(fl.name, .{ .size = 12, .font_family = MONO, .color = t.foreground })) catch {};
    if (fl.args.len > 0) {
        parts.append(f.arena, zigui.text("(", .{ .size = 12, .font_family = MONO, .muted = true })) catch {};
        for (fl.args, 0..) |arg, i| {
            if (i > 0) parts.append(f.arena, zigui.text(", ", .{ .size = 12, .font_family = MONO, .muted = true })) catch {};
            parts.append(f.arena, zigui.text(arg.name, .{ .size = 12, .font_family = MONO, .color = t.muted_foreground })) catch {};
            parts.append(f.arena, zigui.text(": ", .{ .size = 12, .font_family = MONO, .muted = true })) catch {};
            parts.append(f.arena, type_ref(f, arg.type)) catch {};
        }
        parts.append(f.arena, zigui.text(")", .{ .size = 12, .font_family = MONO, .muted = true })) catch {};
    }
    parts.append(f.arena, zigui.text(": ", .{ .size = 12, .font_family = MONO, .muted = true })) catch {};
    parts.append(f.arena, type_ref(f, fl.type)) catch {};
    return zigui.row(.{ .cross = .center, .wrap = true }, parts.toOwnedSlice(f.arena) catch &.{});
}

fn type_ref(f: *Frame, ref: gql_schema.TypeRef) *Node {
    return zigui.text(ref.display(f.arena), .{ .size = 12, .font_family = MONO, .color = color_maps.grpc(f.theme) });
}

fn kind_badge(f: *Frame, kind: gql_schema.Kind) *Node {
    const t = f.theme;
    const label = switch (kind) {
        .object => "type",
        .input_object => "input",
        .@"enum" => "enum",
        .interface => "interface",
        .@"union" => "union",
        .scalar => "scalar",
        else => "",
    };
    return zigui.row(.{ .cross = .center, .justify = .center, .pad = .{ .px = 6 }, .radius = 4, .bg = zigui.mix(t.background, t.primary, 0.14) }, &.{
        zigui.text(label, .{ .size = 10, .weight = .semi_bold, .color = t.primary }),
    });
}

fn divider(f: *Frame) *Node {
    return zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{});
}
