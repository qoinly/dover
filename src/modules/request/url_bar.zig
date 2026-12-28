const std = @import("std");
const build_options = @import("build_options");
const zigui = @import("zigui");
const Editors = @import("Editors.zig");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const fonts = @import("../../core/theme/fonts.zig");
const overlay = @import("../../core/shell/overlay.zig");
const request_save = @import("save.zig");
const code_snippet = @import("code_snippet.zig");
const net_send = @import("../../net/send.zig");
const gql = @import("../../net/graphql.zig");
const variable_input = @import("../../core/widget/variable_input.zig");
const var_hint = @import("../../core/widget/var_hint.zig");
const variant_picker = @import("../../modules/variables/variant_picker.zig");
const grpc_pane = @import("grpc_pane.zig");
const grpc_icon = @import("grpc_icon.zig");

const CTRL_H: f32 = 36;
pub const URL_ID: u32 = 40;

// method select + editable URL + Send/Save/Code. Method and URL are draft state
// (app.editors), so edits show live and Save persists them.
pub fn view(f: *Frame, app: *App, tab: model.Tab) *Node {
    focus_shortcut(app);
    var kids: std.ArrayList(*Node) = .empty;
    const grpc = app.editors.protocol == .grpc;
    // A read-only protocol badge for non-HTTP requests: the protocol is fixed at creation, so it
    // reads (never edits). HTTP stays badgeless (the method chip is enough). gRPC uses an icon-only
    // badge that reflects its call type (unary/streaming) rather than the wifi + label pill.
    if (grpc)
        kids.append(f.arena, grpc_badge(f, app, CTRL_H, 6)) catch {}
    else if (app.editors.protocol != .http)
        kids.append(f.arena, protocol_badge(f, app.editors.protocol, CTRL_H, 6)) catch {};
    // gRPC picks its method from the .proto; WebSocket is a GET Upgrade; GraphQL is always a POST:
    // none show a verb picker. HTTP + SSE do (SSE's list is narrowed to GET/POST in the menu).
    if (!grpc and app.editors.protocol != .websocket and app.editors.protocol != .graphql)
        kids.append(f.arena, method_select(f, app, app.editors.method)) catch {};
    // The remembered send-time variant chip sits between the method and the URL.
    if (variant_picker.badge(f, app)) |b| kids.append(f.arena, b) catch {};
    // gRPC splits the bar host:method = 3:2. basis=0 on both makes the split by grow weight only, so
    // the ratio holds exactly (independent of content width) and on resize. Non-gRPC has no picker
    // sibling, so the host fills.
    // min_width 0: a URL has no break points, so its min-content width is the whole URL;
    // without it the cell refuses to shrink and pushes Send/Save/Code out of the window.
    // clip keeps a long URL inside its own box.
    kids.append(f.arena, zigui.col(.{ .grow = 3, .basis = 0, .min_width = 0, .clip = true }, &.{url_field(f, app, grpc, false, 13)})) catch {};
    if (grpc) kids.append(f.arena, grpc_call_select(f, app)) catch {};
    // A GraphQL subscription streams over a transport; a compact dropdown picks it (next to Subscribe).
    if (app.editors.protocol == .graphql and gql.is_subscription(app.editors.body.buf.slice(), app.editors.gql_operation_str()))
        kids.append(f.arena, transport_select(f, app)) catch {};
    kids.append(f.arena, send_button(f, app, tab)) catch {};
    kids.append(f.arena, zigui.button("", .{ .variant = .outline, .size = .icon, .icon = .save, .a11y_label = "Save request", .on_click = zigui.on(App, request_save.save_active) })) catch {};
    kids.append(f.arena, zigui.button("", .{ .variant = .outline, .size = .icon, .icon = .code, .a11y_label = "Code snippet", .on_click = zigui.on(App, code_snippet.open) })) catch {};
    return zigui.row(.{
        .height = 52,
        .cross = .center,
        .pad = .{ .px = 12 },
        .gap = .{ .px = 8 },
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// The mobile request header: one bordered box holding the method selector (left, with a
// divider) and the full-width mono URL. No
// inline Send (mobile Send is a bottom bar), no save/code (they move to the overflow).
// Reuses the same method picker + URL editor as the desktop bar.
pub fn mobile_header(f: *Frame, app: *App, tab: model.Tab) *Node {
    _ = tab;
    const grpc = app.editors.protocol == .grpc;
    const has_method = !grpc and app.editors.protocol != .websocket and app.editors.protocol != .graphql;
    const fill = zigui.adaptive.raised_surface();
    // One capsule: the protocol and method as tinted pills inside it, then the URL. The
    // pills sit PILL_INSET in, so their corners run concentric with the capsule's.
    var box_kids: std.ArrayList(*Node) = .empty;
    box_kids.append(f.arena, gap_cell(PILL_INSET)) catch {};
    if (grpc) {
        box_kids.append(f.arena, pill_cell(grpc_badge(f, app, PILL_H, PILL_H / 2))) catch {};
        box_kids.append(f.arena, gap_cell(6)) catch {};
    } else if (app.editors.protocol != .http) {
        box_kids.append(f.arena, pill_cell(protocol_badge(f, app.editors.protocol, PILL_H, PILL_H / 2))) catch {};
        box_kids.append(f.arena, gap_cell(6)) catch {};
    }
    if (has_method) box_kids.append(f.arena, pill_cell(mobile_method_chip(f, app, fill))) catch {};
    // URL cell: a left gap, the growing URL (clipped to its own box so a long URL stops
    // cleanly), and a right gap - explicit spacers because zigui `clip` is a border-box
    // clip, so padding inside a clipped node is eaten by the overflow.
    box_kids.append(f.arena, gap_cell(6)) catch {};
    // min_width 0: a URL has no break points, so its min-content width is the whole URL;
    // without this the cell refuses to shrink and widens the box past its pane.
    box_kids.append(f.arena, zigui.col(.{ .grow = 1, .min_width = 0, .clip = true, .justify = .center }, &.{url_field(f, app, grpc, true, URL_SIZE)})) catch {};
    box_kids.append(f.arena, gap_cell(18)) catch {};
    const box = zigui.row(.{
        .height = BOX_H,
        .cross = .stretch,
        .bg = fill,
        .radius = BOX_H / 2,
    }, box_kids.toOwnedSlice(f.arena) catch &.{});
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, box) catch {};
    if (grpc) rows.append(f.arena, mobile_grpc_call(f, app)) catch {};
    if (variant_picker.mobile_badge(f, app)) |b| rows.append(f.arena, b) catch {};
    return zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 10 } }, rows.toOwnedSlice(f.arena) catch &.{box});
}

// The gRPC service and method, under the URL box on a phone: the desktop bar's split field
// has no room there. It opens the same menu (load a .proto, use reflection, pick a method).
fn mobile_grpc_call(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const chosen = app.editors.grpc_method_str().len > 0;
    return zigui.row(.{
        .height = BOX_H,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 10 },
        .pad = .{ .px = 18 },
        .radius = BOX_H / 2, // a capsule like the URL's above it
        .bg = zigui.adaptive.raised_surface(),
        .rect_out = &app.grpc_call_rect,
        .hover_bg = zigui.mix(zigui.adaptive.raised_surface(), t.foreground, 0.06),
        .on_click = zigui.on(App, overlay.open_grpc_call),
        .click_ctx = app,
    }, &.{
        zigui.icon(.code, .{ .size = 16, .color = color_maps.grpc(t) }),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(grpc_pane.call_label(f, app), .{ .size = 14, .weight = .medium, .color = if (chosen) t.foreground else t.muted_foreground, .truncate = true, .font_family = if (chosen) fonts.mono else "" }),
        }),
        zigui.icon(.chevron_down, .{ .size = 16, .color = t.muted_foreground }),
    });
}

const BOX_H: f32 = 52; // the phone URL capsule, a list row's height
const PILL_INSET: f32 = 10; // a pill's inset from the capsule's edge
const PILL_H: f32 = BOX_H - 2 * PILL_INSET;
const URL_SIZE: f32 = 15; // a phone reads the URL a step above the desktop's 13

fn pill_cell(child: *Node) *Node {
    return zigui.row(.{ .cross = .center, .shrink = 0 }, &.{child});
}

fn gap_cell(w: f32) *Node {
    return zigui.col(.{ .width = w, .shrink = 0 }, &.{});
}

// The method as a pill tinted with its own color, verb and chevron in that color, so it
// reads as the one tappable part of the capsule. Opens the method picker; its rect anchors
// the menu.
fn mobile_method_chip(f: *Frame, app: *App, fill: zigui.Rgba) *Node {
    const c = color_maps.method_color(app.editors.method, f.theme);
    const tint = zigui.mix(fill, c, 0.14);
    return zigui.row(.{
        .height = PILL_H,
        .cross = .center,
        .gap = .{ .px = 5 },
        .pad = .{ .px = 12 },
        .radius = PILL_H / 2,
        .shrink = 0, // the URL cell grows and clips; the method keeps its padding
        .bg = tint,
        .rect_out = &app.method_rect,
        .on_click = zigui.on(App, overlay.open_method),
        .click_ctx = app,
        .hover_bg = zigui.mix(tint, c, 0.12),
    }, &.{
        zigui.text(app.editors.method.label(), .{ .size = 15, .weight = .semi_bold, .color = c }),
        zigui.icon(.chevron_down, .{ .size = 12, .color = c }),
    });
}

// A compact read-only badge naming the request's protocol (SSE / WS), the same short label + accent
// the sidebar and tab show, so a request reads identically everywhere.
// h and radius: the desktop bar's control, or a pill inside the phone's capsule.
fn protocol_badge(f: *Frame, protocol: model.Protocol, h: f32, radius: f32) *Node {
    const t = f.theme;
    std.debug.assert(h > 0);
    std.debug.assert(radius <= h / 2);
    return zigui.row(.{
        .height = h,
        .cross = .center,
        .justify = .center,
        .pad = .{ .px = if (radius == h / 2) 12 else 8 },
        .radius = radius,
        .bg = zigui.mix(t.background, t.primary, 0.16),
    }, &.{
        zigui.text(protocol.short_label(), .{ .size = 12, .weight = .semi_bold, .color = t.primary }),
    });
}

// gRPC's read-only badge: icon-only, the icon reflecting the selected method's call type.
fn grpc_badge(f: *Frame, app: *App, h: f32, radius: f32) *Node {
    const t = f.theme;
    const accent = color_maps.grpc(t);
    std.debug.assert(h > 0);
    std.debug.assert(radius <= h / 2);
    return zigui.row(.{
        .width = h,
        .height = h,
        .cross = .center,
        .justify = .center,
        .radius = radius,
        .bg = zigui.mix(t.background, accent, 0.16),
        .rect_out = &app.grpc_badge_rect, // hover anchors the call-type legend (see grpc_legend.zig)
    }, &.{
        zigui.icon(grpc_icon.call_type_icon(app.editors.grpc_client_streaming, app.editors.grpc_server_streaming), .{ .size = 15, .color = accent }),
    });
}

// The gRPC service+method picker (second half of the split URL bar); opens the call menu.
fn grpc_call_select(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{
        .grow = 2, // with the host field's grow=3: a fixed 3:2 split that survives resize
        .basis = 0, // split by grow weight only, so the 3:2 is exact regardless of the label width
        .min_width = 0, // a long service/method label truncates instead of widening the bar
        .height = CTRL_H,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 10 },
        .border = t.input,
        .border_width = 1,
        .radius = 6,
        .rect_out = &app.grpc_call_rect,
        .on_click = zigui.on(App, overlay.open_grpc_call),
        .click_ctx = app,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
    }, &.{
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(grpc_pane.call_label(f, app), .{ .size = 13, .weight = .medium, .color = t.foreground, .truncate = true }),
        }),
        zigui.icon(.chevron_down, .{ .size = 14, .color = t.muted_foreground }),
    });
}

// The placeholder is an example address, so a screen reader is given the field's name.
const SPOKEN_NAME = "URL";

fn focus_url(app: *App) void {
    app.editors.focus_input(URL_ID);
}

// The keyboard's way into the request: the shortcut focuses the URL, as a press on it does.
// Only while this bar is shown and nothing over it owns the keyboard.
fn focus_shortcut(app: *App) void {
    if (app.overlay_active() or app.shortcut_capture != null or app.crud.inline_open) return;
    for (zigui.key_presses()) |ev| {
        if (app.keymap.match(.focus_url, ev)) focus_url(app);
    }
}

// The URL field swaps by focus (like zigui's text_editable): idle shows the
// {{var}} / :path highlighter and is a click target; focused becomes a real
// text_input driving the shared native editor. A click that misses every field
// blurs it back to the highlighter (the workbench root's on_click -> Editors.blur).
fn url_field(f: *Frame, app: *App, grpc: bool, bare: bool, size: f32) *Node {
    std.debug.assert(size > 0);
    const placeholder = if (grpc) "localhost:8080" else "https://{{BASE_URL}}/path";
    // A stored URL longer than the bar holds: said in its place, read-only, saved and sent whole.
    if (app.editors.url_overflow) return zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0, .justify = .center, .pad = .{ .px = 8 } }, &.{
        zigui.text(Editors.too_long_text(f.arena, app.editors.url_len), .{ .size = size * 0.85, .muted = true, .truncate = true }),
    });
    app.editors.ring_note(URL_ID);
    if (app.editors.focused_input == URL_ID) {
        return zigui.text_input(&app.editors.url, .{
            .id = URL_ID,
            .keyboard = .url, // the URI layout, no suggestions, Return reads Go
            .placeholder = placeholder,
            .a11y_label = SPOKEN_NAME,
            .focused = true,
            .on_focus = zigui.on(App, focus_url),
            // Live {{var}} / :path coloring + mono, so editing reads like the idle box.
            .spans = variable_input.token_spans(f, app.editors.url.slice(), &app.editors.url_spans, var_hint.make(f, app)),
            .font_family = fonts.mono,
            .font_size = size, // the same size as the idle box, so focusing does not resize the text
            .frameless = bare, // inside the capsule, which is the only box
            .caret_out = &app.var_complete.caret, // anchor the {{var}} completion popup
        });
    }
    return variable_input.view(f, app.editors.url.slice(), .{
        .on_click = zigui.on(App, focus_url),
        .ctx = app,
        .placeholder = placeholder,
        .a11y_label = SPOKEN_NAME,
        .hint = var_hint.make(f, app),
        .bare = bare,
        .lead = if (bare) 0 else variable_input.EDITOR_LEAD,
        .size = size,
        .elide = elide_state(app),
    });
}

// The idle URL's elision state; DOVER_DEBUG_ELIDE=1 logs its inputs in a dev_tools build.
var elide_checked = false;
fn elide_state(app: *App) *variable_input.Elide {
    if (build_options.dev_tools and !elide_checked) {
        elide_checked = true;
        const v = app.sys.env.getAlloc(app.sys.gpa, "DOVER_DEBUG_ELIDE") catch null;
        if (v) |s| {
            app.url_elide.debug = std.mem.eql(u8, s, "1");
            app.sys.gpa.free(s);
        }
    }
    std.debug.assert(build_options.dev_tools or !app.url_elide.debug);
    return &app.url_elide;
}

// The subscription transport dropdown (GraphQL, subscriptions only): current transport + chevron,
// opening the transport menu anchored at its rect. Compact: no vertical bar in the query pane.
fn transport_select(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = CTRL_H,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 10 },
        .border = t.input,
        .border_width = 1,
        .radius = 6,
        .rect_out = &app.gql_transport_rect,
        .on_click = zigui.on(App, overlay.open_gql_transport),
        .click_ctx = app,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
    }, &.{
        zigui.icon(overlay.transport_icon(app.editors.gql_sub_transport), .{ .size = 14, .color = t.primary }),
        zigui.text(app.editors.gql_sub_transport.label(), .{ .size = 12, .weight = .medium, .color = t.foreground }),
        zigui.icon(.chevron_down, .{ .size = 14, .color = t.muted_foreground }),
    });
}

// A closed dropdown trigger: method verb (colored, semibold) + chevron. Its rect
// anchors the method popup.
fn method_select(f: *Frame, app: *App, method: model.Method) *Node {
    const t = f.theme;
    return zigui.row(.{
        .width = 96,
        .height = CTRL_H,
        .cross = .center,
        .justify = .space_between,
        .pad = .{ .px = 10 },
        .border = t.input,
        .border_width = 1,
        .radius = 6,
        .rect_out = &app.method_rect,
        .on_click = zigui.on(App, overlay.open_method),
        .click_ctx = app,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
    }, &.{
        zigui.text(method.label(), .{ .size = 13, .weight = .semi_bold, .color = color_maps.method_color(method, f.theme) }),
        zigui.icon(.chevron_down, .{ .size = 14, .color = t.muted_foreground }),
    });
}

// Brand-primary Send with the Cmd+Enter / Ctrl+Enter hint; flips to Cancel + a live spinner while in flight.
// A Server-Sent Events request (Accept: text/event-stream) reads as Connect / Disconnect instead,
// since it opens a persistent connection rather than firing a one-shot request.
fn send_button(f: *Frame, app: *App, tab: model.Tab) *Node {
    const t = f.theme;
    const busy = net_send.busy(app);
    const streaming = if (tab.sse) |s| switch (s.get_phase()) {
        .connecting, .streaming => true,
        else => false,
    } else false;
    // The protocol is the active request's (editors is seeded for it); drafts read it here too.
    const persistent = app.editors.protocol.streaming();
    const grpc = app.editors.protocol == .grpc;
    // A GraphQL `subscription` streams rather than firing a one-shot POST: read as Subscribe / Disconnect.
    const is_sub = app.editors.protocol == .graphql and gql.is_subscription(app.editors.body.buf.slice(), app.editors.gql_operation_str());
    const label = if (streaming) "Disconnect" else if (persistent) "Connect" else if (busy) "Cancel" else if (grpc) "Invoke" else if (is_sub) "Subscribe" else "Send";
    const trailing: *Node = if (streaming)
        zigui.col(.{ .width = 7, .height = 7, .radius = 4, .bg = t.primary_foreground }, &.{}) // live-connection dot
    else if (busy)
        zigui.spinner(6, t.primary_foreground)
    else
        zigui.row(.{ .gap = .{ .px = 2 }, .cross = .center }, &.{
            key_cap(f, zigui.key_command),
            key_cap(f, zigui.key_return),
        });
    return zigui.row(.{
        .height = CTRL_H,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 12 },
        .radius = 6,
        .bg = t.primary,
        .on_click = zigui.on(App, net_send.toggle),
        .click_ctx = app,
    }, &.{
        zigui.text(label, .{ .size = 13, .weight = .semi_bold, .color = t.primary_foreground }),
        trailing,
    });
}

fn key_cap(f: *Frame, glyph: []const u8) *Node {
    const t = f.theme;
    return zigui.row(.{
        .bg = zigui.mix(t.primary, t.primary_foreground, 0.18),
        .radius = 4,
        .pad = .{ .px = 3 },
        .cross = .center,
        .justify = .center,
    }, &.{zigui.text(glyph, .{ .size = 10, .color = t.primary_foreground })});
}
