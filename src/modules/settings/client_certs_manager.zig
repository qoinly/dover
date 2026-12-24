const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const file_pick = @import("../../core/file_pick.zig");
const modal = @import("../../core/widget/modal.zig");
const store = @import("../../store/client_certs_store.zig");

// Manage the mutual-TLS client certificates (config/client_certs.toml): a list of host -> cert/key
// PEM files, plus an add row (host field + two file pickers). Edits load the file, change it, and
// save it back, so the on-disk store is the single source of truth (the send path re-reads it).

const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;
const MAX_ROWS = 64;
const HOST_ID: u32 = 7000;
const PATHBUF = 512;

pub const State = struct {
    open: bool = false,
    scroll: zigui.ScrollState = .{},
    host: zigui.TextField = .{},
    host_focused: bool = false,
    cert_path: [PATHBUF]u8 = undefined,
    cert_len: usize = 0,
    key_path: [PATHBUF]u8 = undefined,
    key_len: usize = 0,
    slots: [MAX_ROWS]Slot = undefined,
};

const Slot = struct {
    app: *App = undefined,
    host: [256]u8 = undefined,
    host_len: usize = 0,
    fn host_str(self: *const Slot) []const u8 {
        return self.host[0..self.host_len];
    }
};

pub fn open(app: *App) void {
    app.client_certs.open = true;
}
fn close(app: *App) void {
    app.client_certs.open = false;
    app.client_certs.host_focused = false;
}

fn focus_host(app: *App) void {
    app.client_certs.host_focused = true;
}
fn blur(app: *App) void {
    app.client_certs.host_focused = false;
}

const CERT_EXT = [_][]const u8{ "crt", "pem", "cer" };
const KEY_EXT = [_][]const u8{ "key", "pem" };

fn pick_cert(app: *App) void {
    file_pick.open(.{ .title = "Client certificate (PEM)", .allowed_extensions = &CERT_EXT, .filter_name = "Certificates" }, app, on_cert_pick);
}
fn on_cert_pick(ctx: *anyopaque, p: []const u8, _: []const u8) void {
    const s = &@as(*App, @ptrCast(@alignCast(ctx))).client_certs;
    copy(&s.cert_path, &s.cert_len, p);
}
fn pick_key(app: *App) void {
    file_pick.open(.{ .title = "Private key (PEM)", .allowed_extensions = &KEY_EXT, .filter_name = "Private keys" }, app, on_key_pick);
}
fn on_key_pick(ctx: *anyopaque, p: []const u8, _: []const u8) void {
    const s = &@as(*App, @ptrCast(@alignCast(ctx))).client_certs;
    copy(&s.key_path, &s.key_len, p);
}

fn add(app: *App) void {
    const s = &app.client_certs;
    const host = std.mem.trim(u8, s.host.slice(), " \t");
    if (host.len == 0 or s.cert_len == 0 or s.key_len == 0) return;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(store.Entry) = .empty;
    for (store.load(app.sys, a)) |e| {
        if (!std.ascii.eqlIgnoreCase(e.host, host)) list.append(a, e) catch {}; // replace an existing host
    }
    list.append(a, .{
        .host = host,
        .cert_path = s.cert_path[0..s.cert_len],
        .key_path = s.key_path[0..s.key_len],
        .enabled = true,
    }) catch {};
    store.save(app.sys, list.items);
    s.host = .{};
    s.cert_len = 0;
    s.key_len = 0;
    s.host_focused = false;
}

fn del_clicked(ctx: ?*anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(ctx.?));
    const app = slot.app;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(store.Entry) = .empty;
    for (store.load(app.sys, a)) |e| {
        if (!std.ascii.eqlIgnoreCase(e.host, slot.host_str())) list.append(a, e) catch {};
    }
    store.save(app.sys, list.items);
}

fn toggle_clicked(ctx: ?*anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(ctx.?));
    const app = slot.app;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(store.Entry) = .empty;
    for (store.load(app.sys, a)) |e| {
        var copy_e = e;
        if (std.ascii.eqlIgnoreCase(e.host, slot.host_str())) copy_e.enabled = !e.enabled;
        list.append(a, copy_e) catch {};
    }
    store.save(app.sys, list.items);
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.client_certs.open) return null;
    const t = f.theme;
    const entries = store.load(app.sys, f.arena);
    return modal.centered(f, .{
        .width = 760,
        .height = @min(@as(f32, 560), f.size.height * 0.85),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        header(f, entries.len),
        divider(t),
        body(f, app, entries),
        divider(t),
        add_row(app),
        divider(t),
        footer(),
    });
}

fn header(f: *Frame, n: usize) *Node {
    const sub = std.fmt.allocPrint(f.arena, "{d} certificate{s} configured. Sent when a request's host matches (mutual-TLS, TLS 1.3).", .{ n, if (n == 1) "" else "s" }) catch "";
    return zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 3 } }, &.{
        zigui.text("Client certificates", .{ .size = 16, .weight = .semi_bold }),
        zigui.text(sub, .{ .size = 12, .muted = true }),
    });
}

const HOST_W: f32 = 190;
const FILE_W: f32 = 200;

fn body(f: *Frame, app: *App, entries: []const store.Entry) *Node {
    if (entries.len == 0) {
        return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center }, &.{
            zigui.text("No client certificates yet.", .{ .size = 13, .muted = true }),
            zigui.text("Add one below to authenticate to a host that requires a client cert.", .{ .size = 12, .muted = true }),
        });
    }
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, head_row(f)) catch {};
    for (entries, 0..) |e, i| {
        if (i >= MAX_ROWS) break;
        rows.append(f.arena, row(f, app, e, i)) catch {};
    }
    return zigui.scroll(&app.client_certs.scroll, .{ .grow = 1 }, zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{}));
}

fn head_row(f: *Frame) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        zigui.row(.{ .cross = .center, .pad = .{ .px = 16 }, .gap = .{ .px = 10 }, .height = 28 }, &.{
            hc("Host", HOST_W), hc("Certificate", FILE_W), hc("Key", FILE_W), sp(48),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn row(f: *Frame, app: *App, e: store.Entry, i: usize) *Node {
    const t = f.theme;
    const slot = &app.client_certs.slots[i];
    slot.app = app;
    copy(&slot.host, &slot.host_len, e.host);
    const dim = if (e.enabled) t.foreground else t.muted_foreground;
    return zigui.col(.{}, &.{
        zigui.row(.{ .cross = .center, .pad = .{ .px = 16 }, .gap = .{ .px = 10 } }, &.{
            dc(e.host, HOST_W, dim, true),
            dc(basename(e.cert_path), FILE_W, t.muted_foreground, false),
            dc(basename(e.key_path), FILE_W, t.muted_foreground, false),
            zigui.row(.{ .grow = 1 }, &.{}),
            zigui.toggle(e.enabled, "", .{ .a11y_label = e.host, .on_change = toggle_clicked, .ctx = slot }),
            zigui.col(.{ .width = 24, .cross = .center, .justify = .center, .on_click = del_clicked, .click_ctx = slot }, &.{
                zigui.icon(.trash, .{ .size = 14, .color = t.muted_foreground }),
            }),
        }),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

fn add_row(app: *App) *Node {
    const s = &app.client_certs;
    const cert_label = if (s.cert_len == 0) "Certificate…" else basename(s.cert_path[0..s.cert_len]);
    const key_label = if (s.key_len == 0) "Key…" else basename(s.key_path[0..s.key_len]);
    const ready = std.mem.trim(u8, s.host.slice(), " \t").len > 0 and s.cert_len > 0 and s.key_len > 0;
    return zigui.row(.{ .cross = .center, .pad = .{ .px = 16 }, .gap = .{ .px = 8 }, .height = 56 }, &.{
        zigui.col(.{ .width = HOST_W }, &.{
            zigui.text_input(&s.host, .{ .id = HOST_ID, .placeholder = "host (or *.example.com)", .focused = s.host_focused, .on_focus = zigui.on(App, focus_host) }),
        }),
        zigui.button(cert_label, .{ .variant = .outline, .size = .sm, .icon = .file_code, .on_click = zigui.on(App, pick_cert) }),
        zigui.button(key_label, .{ .variant = .outline, .size = .sm, .icon = .lock, .on_click = zigui.on(App, pick_key) }),
        zigui.row(.{ .grow = 1 }, &.{}),
        zigui.button("Add", .{ .variant = .default, .size = .sm, .icon = .plus, .disabled = !ready, .on_click = if (ready) zigui.on(App, add) else null }),
    });
}

fn footer() *Node {
    return zigui.row(.{ .height = 52, .cross = .center, .pad = .{ .px = 16 }, .justify = .flex_end }, &.{
        zigui.button("Done", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, close) }),
    });
}

fn basename(p: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| return p[i + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, p, '\\')) |i| return p[i + 1 ..];
    return p;
}

fn hc(label: []const u8, w: f32) *Node {
    return zigui.row(.{ .width = w }, &.{zigui.text(label, .{ .size = 11, .weight = .semi_bold, .muted = true })});
}
fn dc(txt: []const u8, w: f32, color: zigui.Rgba, mono: bool) *Node {
    return zigui.row(.{ .width = w }, &.{zigui.text(txt, .{ .size = 12, .color = color, .font_family = if (mono) MONO else "", .truncate = true })});
}
fn sp(w: f32) *Node {
    return zigui.col(.{ .width = w }, &.{});
}
fn divider(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .bg = t.border }, &.{});
}
fn copy(buf: []u8, len: *usize, src: []const u8) void {
    const n = @min(src.len, buf.len);
    @memcpy(buf[0..n], src[0..n]);
    len.* = n;
}

// blur is referenced by the modal background click wiring in the overlay chain.
pub const blur_bg = blur;
