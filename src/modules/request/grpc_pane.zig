const std = @import("std");
const request_panel = @import("request_panel.zig");
const Editors = @import("Editors.zig");
const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const file_pick = @import("../../core/file_pick.zig");
const file_gate = @import("../../net/file_gate.zig");
const file_prompt = @import("file_prompt.zig");
const proto = @import("../../net/protobuf/proto.zig");
const load = @import("../../net/protobuf/load.zig");
const schema = @import("../../net/protobuf/schema.zig");
const dynamic = @import("../../net/protobuf/dynamic.zig");
const find = @import("../../core/widget/find.zig");
const fonts = @import("../../core/theme/fonts.zig");
const model = @import("../../model/root.zig");
const sse = @import("../../net/sse.zig");
const send = @import("../../net/send.zig");
const sub_tabs = @import("../../core/widget/sub_tabs.zig");
const headers = @import("headers.zig");
const auth = @import("auth.zig");
const grpc_scripts = @import("grpc_scripts.zig");
const GrpcSection = @import("grpc_section.zig").GrpcSection;

// The request pane for a gRPC call. The .proto + service/method live in the URL bar (a single picker);
// this pane is the sub-tabs (Message / Metadata / Auth / Scripts). The Message tab derives the
// signature from the parsed .proto (cached below by path + mtime).

const MONO = fonts.mono;
const PROTO_EXT = [_][]const u8{"proto"};

// A one-entry cache of the parsed schema, keyed by proto path + mtime. The Message tab header and the
// method picker call load_schema every frame they show, and re-reading + re-parsing the .proto (or
// .fdset) each time is wasteful; this keeps the parse until the file path or its mtime changes. Main-
// thread only (the send workers parse their own copy off-thread), so no locking.
var cache_arena: ?std.heap.ArenaAllocator = null;
var cache_path: [1024]u8 = undefined;
var cache_path_len: usize = 0;
var cache_mtime: i128 = 0;
var cache_schema: ?schema.Schema = null;
// The last .proto the file gate refused (a workspace fed from elsewhere, not allowed here yet):
// not opened again every frame until the path, the file or the allowed set changes.
var refused_path: [1024]u8 = undefined;
var refused_len: usize = 0;
var refused_mtime: i128 = 0;
var refused_rev: u32 = 0;
var refused_ws: [64]u8 = undefined;
var refused_ws_len: usize = 0;
var refused_probe_ns: i96 = 0; // the git probe's answer it was refused under

// The parsed schema for the loaded .proto/.fdset, cached across frames; null when none is loaded or it
// fails to parse. The result is owned by the cache and stays valid until the next miss.
pub fn load_schema(app: *App) ?schema.Schema {
    const path = app.editors.grpc_proto_str();
    if (path.len == 0 or path.len > cache_path.len) return null;
    const mtime = proto_mtime(app, path);
    if (cache_schema != null and cache_path_len == path.len and
        std.mem.eql(u8, cache_path[0..cache_path_len], path) and cache_mtime == mtime)
        return cache_schema;
    if (refused_len == path.len and std.mem.eql(u8, refused_path[0..refused_len], path) and
        refused_mtime == mtime and refused_rev == app.file_consent.rev and
        refused_probe_ns == app.git_probe.at_ns and
        std.mem.eql(u8, refused_ws[0..refused_ws_len], app.workspace_id()))
        return null;

    if (cache_arena) |*ar| ar.deinit();
    cache_arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    cache_schema = null;
    const a = cache_arena.?.allocator();
    // Quiet: the pane only describes the call; Send asks about the file.
    const gate = file_prompt.gate(app);
    const src = file_gate.read(app.sys.io, a, gate, .load, path, .limited(4 << 20)) catch |err| {
        if (err == error.FileNeedsConsent) {
            @memcpy(refused_path[0..path.len], path);
            refused_len = path.len;
            refused_mtime = mtime;
            refused_rev = app.file_consent.rev;
            refused_probe_ns = app.git_probe.at_ns;
            const ws = app.workspace_id();
            refused_ws_len = @min(ws.len, refused_ws.len);
            @memcpy(refused_ws[0..refused_ws_len], ws[0..refused_ws_len]);
        }
        return null;
    };
    const sch = load.parse(a, path, src) catch return null;
    @memcpy(cache_path[0..path.len], path);
    cache_path_len = path.len;
    cache_mtime = mtime;
    cache_schema = sch;
    return sch;
}

fn proto_mtime(app: *App, path: []const u8) i128 {
    const st = std.Io.Dir.cwd().statFile(app.sys.io, path, .{}) catch return 0;
    return @intCast(st.mtime.nanoseconds);
}

pub fn find_service(sch: *const schema.Schema, name: []const u8) ?*const schema.Service {
    for (sch.services) |*s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}
fn find_method(svc: *const schema.Service, name: []const u8) ?schema.Method {
    for (svc.methods) |m| if (std.mem.eql(u8, m.name, name)) return m;
    return null;
}

// The URL-bar picker label: "Service / Method", else a prompt for the state it is in.
pub fn call_label(f: *Frame, app: *App) []const u8 {
    const svc = app.editors.grpc_service_str();
    const method = app.editors.grpc_method_str();
    if (svc.len > 0 and method.len > 0) return std.fmt.allocPrint(f.arena, "{s} / {s}", .{ svc, method }) catch "gRPC call";
    if (app.editors.grpc_proto_str().len == 0) return "Load .proto";
    return "Select method";
}

// Open the native file picker for a .proto and load it (clearing the current service/method).
pub fn pick_proto(app: *App) void {
    file_pick.open(.{ .title = "Load .proto", .allowed_extensions = &PROTO_EXT, .filter_name = "Protocol buffers" }, app, on_proto_pick);
}

fn on_proto_pick(ctx: *anyopaque, p: []const u8, _: []const u8) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    file_prompt.picked_proto(app, p);
    app.editors.set_grpc_proto(p);
    app.editors.set_grpc_service("");
    app.editors.set_grpc_method("");
}

// Set the service + method (and its streaming flags) from a "Service/Method" id chosen in the picker.
pub fn select_call(app: *App, id: []const u8) void {
    const slash = std.mem.indexOfScalar(u8, id, '/') orelse return;
    app.editors.set_grpc_service(id[0..slash]);
    app.editors.set_grpc_method(id[slash + 1 ..]);
    // Sync the call-type flags now, at the pick.
    if (load_schema(app)) |sch| {
        if (find_service(&sch, id[0..slash])) |svc| {
            if (find_method(svc, id[slash + 1 ..])) |m| {
                app.editors.grpc_client_streaming = m.client_streaming;
                app.editors.grpc_server_streaming = m.server_streaming;
            }
        }
    }
}

// Fill the message editor with an empty template for the selected method's input type.
fn fill_template(app: *App) void {
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sch = load_schema(app) orelse return;
    const svc = find_service(&sch, app.editors.grpc_service_str()) orelse return;
    const m = find_method(svc, app.editors.grpc_method_str()) orelse return;
    const msg = sch.find_message(m.input) orelse return;
    const tmpl = dynamic.template(a, &sch, msg) catch return;
    const json = std.json.Stringify.valueAlloc(a, tmpl, .{ .whitespace = .indent_2 }) catch return;
    app.editors.set_body_text(json);
}

fn focus_msg(app: *App) void {
    app.editors.focus(.body);
}

// The active tab's live client/bidi-streaming request, if one is open (so the Message tab can offer a
// Send / End composer). Null for unary, server-streaming, or a finished/failed stream.
fn live_stream(app: *App) ?*sse.SseStream {
    if (app.active_tab >= app.open_count) return null;
    const s = app.open_tabs[app.active_tab].sse orelse return null;
    if (!s.interactive) return null;
    return switch (s.get_phase()) {
        .connecting, .streaming => s,
        else => null,
    };
}

fn send_stream_msg(app: *App) void {
    const s = live_stream(app) orelse return;
    if (s.out_closing()) return;
    send.push_typed(app, s, app.editors.body.buf.slice());
}

fn end_stream(app: *App) void {
    if (live_stream(app)) |s| s.close_out();
}

pub fn view(f: *Frame, app: *App, req: *const model.Request) *Node {
    return zigui.col(.{ .grow = 1 }, &.{
        sub_tabs.view(f, section_items(f, app)),
        zigui.col(.{ .grow = 1 }, &.{content(f, app, req)}),
    });
}

const grpc_sections = [_]GrpcSection{ .message, .metadata, .auth, .scripts };

const Pick = struct { app: *App, section: GrpcSection };

fn select_section(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    p.app.grpc_section = p.section;
}

fn content(f: *Frame, app: *App, req: *const model.Request) *Node {
    return switch (app.grpc_section) {
        .message => message_editor(f, app),
        .metadata => headers.view(f, app, req), // gRPC metadata is a KV set (wire = HTTP/2 headers)
        .auth => auth.view(f, app, req),
        .scripts => grpc_scripts.view(f, app),
    };
}

fn section_items(f: *Frame, app: *App) []const sub_tabs.Item {
    var items: [grpc_sections.len]sub_tabs.Item = undefined;
    const header_n = request_panel.filled_count(&app.editors.header_set);
    std.debug.assert(header_n == null or header_n.? <= app.editors.header_set.count);
    std.debug.assert(items.len > 0);
    for (grpc_sections, 0..) |s, i| {
        const p = f.arena.create(Pick) catch unreachable;
        p.* = .{ .app = app, .section = s };
        items[i] = .{
            .label = s.label(),
            .count = if (s == .metadata) header_n else null,
            .filled = section_filled(s, app.editors),
            .active = app.grpc_section == s,
            .on_click = select_section,
            .ctx = p,
        };
    }
    return f.arena.dupe(sub_tabs.Item, &items) catch &.{};
}

// What the editors hold now, not the saved request, so an edit marks its tab as it is made.
fn section_filled(s: GrpcSection, ed: *const Editors) bool {
    const on = switch (s) {
        .message => ed.body.buf.slice().len > 0,
        .metadata => request_panel.filled_rows(&ed.header_set) > 0,
        .auth => ed.auth_kind.sets_own(),
        .scripts => ed.pre.buf.slice().len > 0 or ed.msg.buf.slice().len > 0 or
            ed.post.buf.slice().len > 0,
    };
    std.debug.assert(!on or s != .auth or ed.auth_kind.sets_own());
    std.debug.assert(!on or ed.body.buf.slice().len > 0 or s != .message);
    return on;
}

// The selected method's signature (input -> output), for the Message tab header; "" when unresolved.
fn signature(f: *Frame, app: *App) []const u8 {
    const sch = load_schema(app) orelse return "";
    const svc = find_service(&sch, app.editors.grpc_service_str()) orelse return "";
    const m = find_method(svc, app.editors.grpc_method_str()) orelse return "";
    return std.fmt.allocPrint(f.arena, "{s}{s} → {s}{s}", .{
        if (m.client_streaming) "stream " else "",
        m.input,
        if (m.server_streaming) "stream " else "",
        m.output,
    }) catch "";
}

fn message_editor(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const sig = signature(f, app);
    const title: *Node = if (sig.len > 0)
        zigui.text(sig, .{ .size = 12, .font_family = MONO, .color = t.muted_foreground })
    else
        zigui.text("Request message (JSON)", .{ .size = 12, .muted = true });
    var ctrls: std.ArrayList(*Node) = .empty;
    ctrls.append(f.arena, title) catch {};
    ctrls.append(f.arena, zigui.row(.{ .grow = 1 }, &.{})) catch {};
    if (live_stream(app)) |s| {
        // A live client/bidi stream: send the composed message, or half-close the request side.
        const closing = s.out_closing();
        ctrls.append(f.arena, zigui.text(std.fmt.allocPrint(f.arena, "{d} sent", .{s.out_sent()}) catch "", .{ .size = 12, .muted = true })) catch {};
        if (closing) {
            ctrls.append(f.arena, zigui.text("awaiting response…", .{ .size = 12, .color = t.muted_foreground })) catch {};
        } else {
            ctrls.append(f.arena, btn.button("Send", .{ .variant = .default, .size = .sm, .icon = .corner_down_left, .on_click = zigui.on(App, send_stream_msg) })) catch {};
            ctrls.append(f.arena, btn.button("End", .{ .variant = .ghost, .size = .sm, .icon = .check, .on_click = zigui.on(App, end_stream) })) catch {};
        }
    } else {
        ctrls.append(f.arena, btn.button("Fill Template", .{ .variant = .ghost, .size = .sm, .icon = .file_plus, .on_click = zigui.on(App, fill_template) })) catch {};
    }
    const header = zigui.row(.{ .height = 36, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, ctrls.toOwnedSlice(f.arena) catch &.{});
    const ed = zigui.textarea(&app.editors.body, .{
        .label = "Request message",
        .span_fn = app.editors.highlight(.body, .json, f.theme),
        .grow = 1,
        .bordered = false,
        .wrap = app.settings.word_wrap,
        .line_numbers = true,
        .code_edits = true,
        .font_family = MONO,
        .match_ranges = find.ranges_for(app, .body),
        .active_match = find.active_for(app, .body),
        .on_focus = zigui.on(App, focus_msg),
    });
    const body_node = if (find.editor_bar(f, app, .body)) |b| zigui.col(.{ .grow = 1 }, &.{ b, ed }) else ed;
    return zigui.col(.{ .grow = 1 }, &.{ header, zigui.col(.{ .height = 1, .bg = t.border }, &.{}), body_node });
}
