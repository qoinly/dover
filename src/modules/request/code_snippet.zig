const std = @import("std");
const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const ta = zigui.kit.textarea;
const modal = @import("../../core/widget/modal.zig");
const select_field = @import("../../core/widget/select_field.zig");
const code_editor = @import("../../core/widget/code_editor.zig");
const hl = @import("../../core/widget/highlight.zig");
const fonts = @import("../../core/theme/fonts.zig");
const codegen = @import("../codegen/codegen.zig");
const net_send = @import("../../net/send.zig");
const file_gate = @import("../../net/file_gate.zig");
const file_prompt = @import("file_prompt.zig");
const overlay = @import("../../core/shell/overlay.zig");
const model = @import("../../model/root.zig");
const grpc_pane = @import("grpc_pane.zig");

// The "Code Snippet" modal: the active request rendered as client code in a chosen language, from
// its resolved variables. A read-only syntax-highlighted editor holds the snippet; a Copy button
// writes it to the clipboard. Regenerated whenever the language or the request changes.

pub const State = struct {
    open: bool = false,
    lang: codegen.Lang = .curl,
    lang_rect: [4]f32 = .{ 0, 0, 0, 0 },
    editor: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } },
    buf: []u8 = &.{}, // from app.sys.gpa, the size of the snippet (it is read-only)
    hl: hl.Highlighter = .{ .lang = .snippet }, // colours the rows in view only
    colors: [hl.ROLES]zigui.Rgba = undefined, // the theme's, set each frame the modal shows
    gen_hash: u64 = 0,
    seeded: bool = false,
    // Decided once per open: the modal rebuilds the request every frame, and deciding whether
    // the workspace's files are gated costs a stat and a scan of the consent store.
    files_gated: bool = false,
};

pub fn open(app: *App) void {
    @import("git_probe.zig").settle(app);
    app.code_snippet.files_gated = file_prompt.gate(app).consent != null;
    app.code_snippet.open = true;
}
fn close(app: *App) void {
    app.code_snippet.open = false;
}

// The active language, falling back to the protocol's default when a stale selection (from another
// protocol) isn't offered: a WebSocket tab shouldn't try to render the "PHP" HTTP snippet.
fn eff_lang(app: *App) codegen.Lang {
    const p = app.editors.protocol;
    return if (codegen.has_lang(p, app.code_snippet.lang)) app.code_snippet.lang else codegen.default_lang(p);
}

// The protocol + render context for the active request's snippet (null when there is no request).
fn snippet_data(app: *App, a: std.mem.Allocator) ?struct { protocol: model.Protocol, ctx: codegen.Ctx } {
    const protocol = app.editors.protocol;
    const files: file_gate.Gate = if (app.code_snippet.files_gated)
        file_gate.for_workspace(app.file_consent.view(), app.workspace_id(), true, null)
    else
        .{};
    const built = net_send.build_effective(app, a, files) orelse return null;
    var ctx = codegen.http_ctx(built); // resolves url/headers/body for http/sse/ws
    if (protocol == .grpc) {
        // gRPC snippet = a grpcurl command: host:port + fully-qualified symbol + the message JSON.
        const auth = grpc_authority(built.url);
        ctx.host = auth.host;
        ctx.plaintext = !auth.secure;
        ctx.proto = app.editors.grpc_proto_str();
        ctx.has_proto = ctx.proto.len > 0;
        ctx.symbol = grpc_symbol(app, a);
        ctx.body = app.editors.body.buf.slice();
        ctx.has_body = ctx.body.len > 0;
    }
    return .{ .protocol = protocol, .ctx = ctx };
}

fn grpc_authority(url: []const u8) struct { host: []const u8, secure: bool } {
    var s = url;
    var secure = false;
    if (std.mem.startsWith(u8, s, "grpcs://")) {
        s = s[8..];
        secure = true;
    } else if (std.mem.startsWith(u8, s, "grpc://")) {
        s = s[7..];
    } else if (std.mem.startsWith(u8, s, "https://")) {
        s = s[8..];
        secure = true;
    } else if (std.mem.startsWith(u8, s, "http://")) {
        s = s[7..];
    }
    if (std.mem.indexOfScalar(u8, s, '/')) |i| s = s[0..i];
    return .{ .host = s, .secure = secure };
}

// The grpcurl symbol: package.Service/Method (package from the loaded schema; omitted if unknown).
fn grpc_symbol(app: *App, a: std.mem.Allocator) []const u8 {
    const svc = app.editors.grpc_service_str();
    const method = app.editors.grpc_method_str();
    if (svc.len == 0 or method.len == 0) return "";
    const pkg = if (grpc_pane.load_schema(app)) |sch| sch.package else "";
    if (pkg.len == 0) return std.fmt.allocPrint(a, "{s}/{s}", .{ svc, method }) catch "";
    return std.fmt.allocPrint(a, "{s}.{s}/{s}", .{ pkg, svc, method }) catch "";
}

pub fn copy_code(app: *App) void {
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const d = snippet_data(app, a) orelse return;
    zigui.set_clipboard(codegen.generate(a, d.protocol, eff_lang(app), d.ctx)); // the shell copies the bytes
    app.toast("Snippet copied", .success);
}

// The phone's Code page: decided once as the page opens, as open() does for the modal.
pub fn prepare(app: *App) void {
    @import("git_probe.zig").settle(app);
    app.code_snippet.files_gated = file_prompt.gate(app).consent != null;
}

// The snippet as last generated: what the editor shows.
pub fn snippet(app: *const App) []const u8 {
    return app.code_snippet.editor.buf.slice();
}

pub fn lang_label(app: *App) []const u8 {
    return codegen.label(app.editors.protocol, eff_lang(app));
}

// Regenerate the snippet + recompute its spans only when the language / request text changed (or the
// theme flipped light/dark). Reseeding the editor resets scroll, which is fine on an actual change.
pub fn refresh(f: *Frame, app: *App) void {
    const s = &app.code_snippet;
    const code = if (snippet_data(app, f.arena)) |d|
        codegen.generate(f.arena, d.protocol, eff_lang(app), d.ctx)
    else
        "No active request.";
    const h = std.hash.Wyhash.hash(0, code);
    s.colors = code_editor.role_colors(f.theme);
    const changed = !s.seeded or h != s.gen_hash;
    if (changed) {
        // A snippet carries the request body, which may run to megabytes: size the buffer to it.
        // Without the memory the old buffer stays and shows what fits.
        if (app.sys.gpa.realloc(s.buf, code.len)) |b| s.buf = b else |_| {}
        const n = @min(code.len, s.buf.len);
        @memcpy(s.buf[0..n], code[0..n]);
        s.editor.reset(.{ .bytes = s.buf, .len = n }); // reuses the line tables of the last code
        s.gen_hash = h;
        s.seeded = true;
    }
}

const CARD_W: f32 = 720;

fn card_h(f: *const Frame) f32 {
    return @min(@as(f32, 560), f.size.height * 0.82);
}

// Where the card sits in the window (x, y, w, h), as modal.centered places it: the language list
// stays inside it.
pub fn card_rect(f: *const Frame) [4]f32 {
    const w = @min(CARD_W, f.size.width - 32);
    const h = card_h(f);
    return .{ (f.size.width - w) / 2, (f.size.height - h) / 2, w, h };
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.code_snippet.open) return null;
    const t = f.theme;
    refresh(f, app);
    return modal.centered(f, .{
        .width = CARD_W,
        .height = card_h(f),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        // Separators frame the language row: one under the title, one over the code.
        header(f),
        divider(t),
        controls(f, app),
        divider(t),
        code_view(app),
    });
}

fn divider(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .bg = t.border }, &.{});
}

fn header(f: *Frame) *Node {
    const t = f.theme;
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 9 } }, &.{
            zigui.icon(.code, .{ .size = 17, .color = t.foreground }),
            zigui.text("Code Snippet", .{ .size = 16, .weight = .semi_bold }),
            zigui.spacer(),
            btn.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .on_click = zigui.on(App, close) }),
        }),
        zigui.text("Generated from the current request and its resolved variables.", .{ .size = 12, .muted = true }),
    });
}

fn controls(f: *Frame, app: *App) *Node {
    // A fixed height keeps the vertical padding tight; 20px side spacers match the header inset
    // (Cfg.pad is uniform-only, so it can't do horizontal-heavy padding on its own).
    return zigui.row(.{ .height = 56, .cross = .center }, &.{
        zigui.col(.{ .width = 20 }, &.{}),
        select_field.view(f, codegen.label(app.editors.protocol, eff_lang(app)), .{
            .width = 200,
            .height = 36,
            .rect_out = &app.code_snippet.lang_rect,
            .on_click = zigui.on(App, overlay.open_code_lang),
            .click_ctx = app,
        }),
        zigui.spacer(),
        copy_button(f),
        zigui.col(.{ .width = 20 }, &.{}),
    });
}

fn copy_button(f: *Frame) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = 34,
        .pad = .{ .px = 12 },
        .gap = .{ .px = 6 },
        .radius = 6,
        .border = t.border,
        .border_width = 1,
        .cross = .center,
        .hover_bg = t.accent,
        .on_click = zigui.on(App, copy_code),
    }, &.{
        zigui.icon(.copy, .{ .size = 14, .color = t.foreground }),
        zigui.text("Copy", .{ .size = 13, .weight = .medium }),
    });
}

fn code_view(app: *App) *Node {
    const s = &app.code_snippet;
    // The 10px wrapper + the editor's own 10px inner pad line the code up with the 20px header.
    return zigui.col(.{ .grow = 1, .pad = .{ .px = 10 } }, &.{
        zigui.textarea(&s.editor, .{
            .label = "Code snippet",
            .span_fn = spans_in_view,
            .grow = 1,
            .bordered = false,
            .read_only = true,
            .wrap = app.settings.word_wrap,
            .font_family = fonts.mono,
        }),
    });
}

// The textarea's span_fn: colours for the rows in view. Its ctx is the App.
pub fn spans_in_view(ctx: ?*anyopaque, text: []const u8, from: usize, to: usize) []const ta.TextSpan {
    const app: *App = @ptrCast(@alignCast(ctx orelse return &.{}));
    const st = &app.code_snippet;
    std.debug.assert(text.ptr == st.editor.buf.bytes.ptr or text.len == 0);
    const spans = st.hl.window(app.sys.gpa, &st.editor.buf, from, to, &st.colors);
    if (st.hl.pending) zigui.animate(); // checkpoints still building: one more frame
    return spans;
}
