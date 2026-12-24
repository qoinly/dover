const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Editors = @import("Editors.zig");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const select_field = @import("../../core/widget/select_field.zig");
const variable_input = @import("../../core/widget/variable_input.zig");
const var_hint = @import("../../core/widget/var_hint.zig");
const overlay = @import("../../core/shell/overlay.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const gql = @import("../../net/graphql.zig");
const send = @import("../../net/send.zig");
const Store = @import("../../store/Store.zig");
const tabs = @import("../tabs/tabs.zig");

const LABEL_W: f32 = 88;
const FIELD_W: f32 = 360;
const BEARER_ID: u32 = 50;
const USER_ID: u32 = 51;
const PASS_ID: u32 = 52;
const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;

// The Auth tab: a type picker + editable credential fields, all draft state on
// app.editors (persisted by Save). Token/username are the URL bar's focus swap
// (idle {{var}} chip highlighter, focused text_input). The password is a real
// secure field: masked bullets idle (input_kit), a secure native editor when
// focused (NSSecureTextField on macOS), with an eye toggle to reveal.
pub fn view(f: *Frame, app: *App, req: *const model.Request) *Node {
    _ = req; // the editable auth lives on app.editors, seeded per tab
    if (is_touch) return touch_view(f, app);
    const ed = app.editors;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, field("Type", select_field.view(f, model.Auth.kind_label(ed.auth_kind), .{
        .width = 176,
        .rect_out = &app.auth_rect,
        .on_click = zigui.on(App, overlay.open_req_auth),
        .click_ctx = app,
    }))) catch {};
    switch (ed.auth_kind) {
        .inherit => kids.append(f.arena, inherit_line(f, app)) catch {},
        .none => {},
        .bearer => kids.append(f.arena, field("Token", token(f, app, &ed.bearer, BEARER_ID, zigui.on(App, focus_bearer), "eyJhbGciOi..."))) catch {},
        .basic => {
            kids.append(f.arena, field("Username", token(f, app, &ed.basic_user, USER_ID, zigui.on(App, focus_user), "username"))) catch {};
            kids.append(f.arena, field("Password", password(f, app))) catch {};
        },
    }
    // A literal secret sits plaintext in the request TOML; nudge toward an encrypted
    // {{variable}} (only when the field holds a raw value, never when it already uses one).
    const secret = switch (ed.auth_kind) {
        .bearer => ed.bearer.slice(),
        .basic => ed.basic_pass.slice(),
        .none, .inherit => "",
    };
    if (secret.len > 0 and std.mem.indexOf(u8, secret, "{{") == null) {
        kids.append(f.arena, plaintext_hint(f)) catch {};
    }
    // A WebSocket GraphQL subscription carries auth inside the connection_init message (not a header).
    // Empty = the credential above auto-builds the payload; a value overrides it for a custom shape.
    if (ws_subscription(app))
        kids.append(f.arena, field("Connection", token(f, app, &ed.gqlinit, CONN_ID, zigui.on(App, focus_conn), conn_placeholder(app)))) catch {};
    // Scrolls + clips to the section box (like the KV grid), so a shrunk request pane can't bleed the
    // form past the divider into the response pane. The col inside is natural height; the scroll grows.
    return zigui.scroll(&app.auth_scroll, .{ .grow = 1 }, zigui.col(.{ .gap = .{ .px = 12 }, .pad = .{ .px = 16 } }, kids.toOwnedSlice(f.arena) catch &.{}));
}

// Where an inheriting request's auth comes from: the nearest folder or collection above that
// sets one. Null when none does, or the request is a draft with nothing above it yet.
fn inherited(app: *App) ?Store.AuthSource {
    const rid = send.active_rid(app) orelse return null;
    return app.store.inherited_auth(rid);
}

fn source_text(f: *Frame, src: Store.AuthSource) []const u8 {
    const what = if (src.auth.kind == .none) "No Auth" else model.Auth.kind_label(src.auth.kind);
    const level = if (src.level == .collection) "collection" else "folder";
    return std.fmt.allocPrint(f.arena, "{s}, from the {s} {s}", .{ what, level, src.name }) catch what;
}

const NOTHING_ABOVE = "No folder or collection above sets auth, so this request is sent without credentials.";

// Desktop: what Inherit sends, and a link to where it is set.
fn inherit_line(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const src = inherited(app) orelse return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .width = LABEL_W }, &.{}),
        zigui.text(NOTHING_ABOVE, .{ .size = 12, .muted = true }),
    });
    const link = f.arena.create(OpenSource) catch return zigui.col(.{}, &.{});
    link.* = .{ .app = app, .level = src.level };
    link.set(src.id);
    return field("Sends", zigui.row(.{ .cross = .center, .gap = .{ .px = 10 } }, &.{
        zigui.text(source_text(f, src), .{ .size = 13 }),
        zigui.row(.{
            .height = 26,
            .cross = .center,
            .pad = .{ .px = 8 },
            .radius = 6,
            .hover_bg = zigui.mix(t.background, t.muted, 0.6),
            .on_click = zigui.on(OpenSource, open_source),
            .click_ctx = link,
        }, &.{zigui.text("Edit", .{ .size = 12, .color = t.primary })}),
    }));
}

const OpenSource = struct {
    app: *App,
    level: model.Scope,
    id: [64]u8 = undefined,
    len: usize = 0,
    fn set(self: *OpenSource, id: []const u8) void {
        self.len = @min(id.len, self.id.len);
        @memcpy(self.id[0..self.len], id[0..self.len]);
    }
};

fn open_source(o: *OpenSource) void {
    tabs.open_scope_auth(o.app, o.level, o.id[0..o.len]);
}

fn plaintext_hint(f: *Frame) *Node {
    const warn = color_maps.warn(f.theme); // amber (light) / peach (dark), theme-aware
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .width = LABEL_W }, &.{}), // align under the field column
        zigui.icon(.warning, .{ .size = 12, .color = warn }),
        zigui.text("Stored in plaintext. Use {{variable}} to keep secrets encrypted.", .{ .size = 11, .color = warn }),
    });
}

fn focus_bearer(app: *App) void {
    app.editors.focus_input(BEARER_ID);
}
fn focus_user(app: *App) void {
    app.editors.focus_input(USER_ID);
}
fn focus_pass(app: *App) void {
    app.editors.focus_input(PASS_ID);
}
fn toggle_reveal(app: *App) void {
    app.editors.pass_reveal = !app.editors.pass_reveal;
}

// Token / username: the focus swap. A text_input must sit in a grow col (a bare row
// gives it its measured width, 0, and it draws nothing).
fn token(f: *Frame, app: *App, field_ptr: *zigui.TextField, id: u32, on_focus: zigui.ClickFn, placeholder: []const u8) *Node {
    const ed = app.editors;
    if (cut_len(app, field_ptr)) |n| return zigui.row(.{ .width = FIELD_W }, &.{too_long(f, n)});
    ed.ring_note(id);
    if (ed.focused_input == id) {
        return boxed(zigui.text_input(field_ptr, .{
            .keyboard = .plain, // code-like text: no suggestions or corrections
            .id = id,
            .placeholder = placeholder,
            .focused = true,
            .on_focus = on_focus,
            .spans = variable_input.token_spans(f, field_ptr.slice(), &ed.kv_spans, var_hint.make(f, app)),
            .font_family = MONO,
            .font_size = variable_input.SIZE,
            .caret_out = &app.var_complete.caret,
        }));
    }
    return zigui.row(.{ .width = FIELD_W }, &.{
        variable_input.view(f, field_ptr.slice(), .{
            .on_click = on_focus,
            .ctx = app,
            .placeholder = placeholder,
            .hint = var_hint.make(f, app),
            .lead = variable_input.EDITOR_LEAD,
        }),
    });
}

// Password: always a secure text_input (masked idle + secure native editor focused);
// no {{var}} swap, since a masked value has nothing to highlight.
fn password(f: *Frame, app: *App) *Node {
    const ed = app.editors;
    if (ed.basic_pass_overflow) return zigui.row(.{ .width = FIELD_W }, &.{too_long(f, ed.basic_pass_len)});
    ed.ring_note(PASS_ID);
    return boxed(zigui.text_input(&ed.basic_pass, .{
        .id = PASS_ID,
        .placeholder = "password",
        .kind = .password,
        .reveal = ed.pass_reveal,
        .focused = ed.focused_input == PASS_ID,
        .on_focus = zigui.on(App, focus_pass),
        .on_reveal_toggle = zigui.on(App, toggle_reveal),
    }));
}

// A stored auth field longer than its editor holds: its length, read-only. It is saved and
// sent whole, as stored, so an edit here could only cut it.
fn cut_len(app: *App, field_ptr: *const zigui.TextField) ?usize {
    const ed = app.editors;
    if (field_ptr == &ed.bearer and ed.bearer_overflow) return ed.bearer_len;
    if (field_ptr == &ed.basic_user and ed.basic_user_overflow) return ed.basic_user_len;
    if (field_ptr == &ed.basic_pass and ed.basic_pass_overflow) return ed.basic_pass_len;
    if (field_ptr == &ed.gqlinit and ed.gqlinit_overflow) return ed.gqlinit_len;
    return null;
}

fn too_long(f: *Frame, len: usize) *Node {
    return zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{
        zigui.text(Editors.too_long_text(f.arena, len), .{ .size = 12, .muted = true, .truncate = true }),
    });
}

fn boxed(input: *Node) *Node {
    return zigui.row(.{ .width = FIELD_W }, &.{
        zigui.col(.{ .grow = 1 }, &.{input}),
    });
}

fn field(label: []const u8, control: *Node) *Node {
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .width = LABEL_W, .cross = .center }, &.{
            zigui.text(label, .{ .size = 12, .muted = true }),
        }),
        control,
    });
}

const CONN_ID: u32 = 53;

// True for a GraphQL `subscription` on a WebSocket transport, the only case where connection_init
// applies (SSE/multipart carry auth as normal HTTP headers).
fn ws_subscription(app: *App) bool {
    if (app.editors.protocol != .graphql) return false;
    return switch (app.editors.gql_sub_transport) {
        .graphql_transport_ws, .graphql_ws_legacy => gql.is_subscription(app.editors.body.buf.slice(), app.editors.gql_operation_str()),
        else => false,
    };
}

fn focus_conn(app: *App) void {
    app.editors.focus_input(CONN_ID);
}

// The placeholder shows what an empty connection_init sends: the shape auto-built from the credential
// above, or an example when there's no credential to derive from.
fn conn_placeholder(app: *App) []const u8 {
    const kind = if (app.editors.auth_kind == .inherit)
        (if (inherited(app)) |src| src.auth.kind else .none)
    else
        app.editors.auth_kind;
    return switch (kind) {
        .bearer => "auto: {\"Authorization\": \"Bearer …\"}",
        .basic => "auto: {\"Authorization\": \"Basic …\"}",
        .none, .inherit => "{ \"authorization\": \"Bearer {{TOKEN}}\" }",
    };
}

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// The phone form in the platform's own metrics, iOS Settings or Material 3, in one place:
// rows (52pt at 17pt, 20pt in, or 56dp at 16sp, 16dp in), the label column fitted to
// "Username" at that size, the text start for footers and labels (the section's 16 plus the
// row's inset), and the kind cards (an iOS-like 18pt corner, or M3's 12dp card corner with a
// 14sp label). A material section sits 16dp under what is above it on its own, so the space
// written here is what remains of iOS's.
const is_cupertino = builtin.os.tag == .ios;
const FORM_TEXT: f32 = if (is_cupertino) 17 else 16;
const FORM_ROW_H: f32 = if (is_cupertino) 52 else 56;
const FORM_PAD: f32 = if (is_cupertino) 20 else 16;
const FORM_LABEL_W: f32 = if (is_cupertino) 92 else 80;
const TEXT_X: f32 = EDGE + FORM_PAD; // a cell's text from the screen edge: footers and labels
// The section tabs' own 16 sits above already; iOS adds its 20 under them, Android none.
const PAGE_TOP: f32 = if (is_cupertino) 20 else 0;
const SECTION_TOP: f32 = if (is_cupertino) 0 else 16; // what a first section adds itself
const TILE_RADIUS: f32 = if (is_cupertino) 18 else 12;
const TILE_LABEL: f32 = if (is_cupertino) 15 else 14;
const NOTE_TITLE: f32 = if (is_cupertino) 17 else 16;

// Touch: the three kinds as cards to tap (all of them in sight, one tap to switch), then the
// credential as a form card whose footer shows the header it turns into.
fn touch_view(f: *Frame, app: *App) *Node {
    const ed = app.editors;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, kind_picker(f, app)) catch {};
    switch (ed.auth_kind) {
        .inherit => kids.append(f.arena, inherit_note(f, app)) catch {},
        .none => kids.append(f.arena, none_note(f)) catch {},
        .bearer => {
            kids.append(f.arena, card(f, &.{form_token(f, app, "Token", &ed.bearer, BEARER_ID, zigui.on(App, focus_bearer), "Token or {{TOKEN}}")})) catch {};
            kids.append(f.arena, footer(f, app, ed.bearer.slice())) catch {};
        },
        .basic => {
            kids.append(f.arena, card(f, &.{
                form_token(f, app, "Username", &ed.basic_user, USER_ID, zigui.on(App, focus_user), "Required"),
                form_row(f, app, PASS_LABEL, touch_password(f, app), zigui.on(App, focus_pass)),
            })) catch {};
            kids.append(f.arena, footer(f, app, ed.basic_pass.slice())) catch {};
        },
    }
    if (ws_subscription(app)) {
        kids.append(f.arena, section_label(f, "Subscription")) catch {};
        kids.append(f.arena, card_at(f, 8, &.{form_token(f, app, "Init", &ed.gqlinit, CONN_ID, zigui.on(App, focus_conn), "Automatic")})) catch {};
        const sends_nothing = ed.auth_kind == .none or (ed.auth_kind == .inherit and inherited(app) == null);
        const what = if (sends_nothing)
            "A JSON object here is sent in connection_init."
        else
            "Empty sends the credential above in connection_init. A JSON object here replaces it.";
        kids.append(f.arena, note(f, what)) catch {};
    }
    const body = zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{});
    return zigui.scroll(&app.auth_scroll, .{ .grow = 1 }, inset(0, PAGE_TOP, 0, 24, body));
}

const KindPick = struct { app: *App, kind: model.Auth.Kind };

fn kind_picker(f: *Frame, app: *App) *Node {
    return inset(EDGE, 0, EDGE, 0, zigui.row(.{ .gap = .{ .px = 10 }, .shrink = 0 }, &.{
        kind_tile(f, app, .inherit, .layers, "Inherit"),
        kind_tile(f, app, .none, .lock_open, "None"),
        kind_tile(f, app, .bearer, .key, "Bearer"),
        kind_tile(f, app, .basic, .person, "Basic"),
    }));
}

// One kind: an icon badge over its name. The chosen one fills its badge with the accent and
// takes an accent ring, so the choice reads at a glance from across the card row.
fn kind_tile(f: *Frame, app: *App, kind: model.Auth.Kind, ic: zigui.Icon, label: []const u8) *Node {
    const t = f.theme;
    const on = app.editors.auth_kind == kind;
    const fill = zigui.adaptive.raised_surface();
    const p = f.arena.create(KindPick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .kind = kind };
    const badge = zigui.col(.{
        .width = 40,
        .height = 40,
        .radius = 20,
        .cross = .center,
        .justify = .center,
        .bg = if (on) t.primary else zigui.mix(fill, t.foreground, 0.07),
    }, &.{zigui.icon(ic, .{ .size = 20, .color = if (on) t.primary_foreground else t.muted_foreground })});
    return zigui.col(.{
        .grow = 1,
        .basis = 0,
        .height = 92,
        .radius = TILE_RADIUS,
        .cross = .center,
        .justify = .center,
        .gap = .{ .px = 8 },
        .bg = if (on) zigui.mix(fill, t.primary, 0.08) else fill,
        .border = if (on) t.primary else fill,
        .border_width = 1.5,
        .hover_bg = zigui.mix(fill, t.foreground, 0.06),
        .on_click = pick_kind,
        .click_ctx = p,
        .semantics = &kind_semantics(on),
    }, &.{
        badge,
        zigui.text(label, .{ .size = TILE_LABEL, .weight = if (on) .semi_bold else .medium, .color = if (on) t.foreground else t.muted_foreground }),
    });
}

// A kind's tile to a screen reader: one of a set of radios, the chosen one said to be selected
// (the accent ring says it only to the eye).
fn kind_semantics(on: bool) zigui.Semantics {
    const s: zigui.Semantics = .{ .role = .radio, .flags = .{ .selected = on } };
    std.debug.assert(s.role == .radio);
    std.debug.assert(s.flags.selected == on);
    return s;
}

test "a kind's tile is a radio, selected only when it is the chosen kind" {
    try std.testing.expect(kind_semantics(true).role == .radio);
    try std.testing.expect(kind_semantics(true).flags.selected);
    try std.testing.expect(!kind_semantics(false).flags.selected);
}

fn pick_kind(ctx: ?*anyopaque) void {
    const p: *KindPick = @ptrCast(@alignCast(ctx.?));
    if (p.app.editors.auth_kind == p.kind) return;
    p.app.editors.blur(); // the field it was in may not exist under the new kind
    p.app.editors.auth_kind = p.kind;
}

// Touch: what Inherit sends, said where the credential fields would be.
fn inherit_note(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const src = inherited(app);
    const title = if (src) |s| (if (s.auth.kind == .none) "No Auth" else model.Auth.kind_label(s.auth.kind)) else "Nothing to inherit";
    const detail = if (src) |s|
        std.fmt.allocPrint(f.arena, "From the {s} {s}", .{ if (s.level == .collection) "collection" else "folder", s.name }) catch ""
    else
        "Sent without credentials";
    return inset(24, 36, 24, 12, zigui.col(.{ .cross = .center, .gap = .{ .px = 6 } }, &.{
        zigui.icon(.layers, .{ .size = 28, .color = t.muted_foreground }),
        zigui.col(.{ .height = 4 }, &.{}),
        zigui.text(title, .{ .size = NOTE_TITLE, .weight = .semi_bold, .color = t.foreground }),
        zigui.text(detail, .{ .size = 15, .color = t.muted_foreground }),
    }));
}

fn none_note(f: *Frame) *Node {
    const t = f.theme;
    return inset(24, 36, 24, 12, zigui.col(.{ .cross = .center, .gap = .{ .px = 6 } }, &.{
        zigui.icon(.lock_open, .{ .size = 28, .color = t.muted_foreground }),
        zigui.col(.{ .height = 4 }, &.{}),
        zigui.text("Sent without credentials", .{ .size = NOTE_TITLE, .weight = .semi_bold, .color = t.foreground }),
        zigui.text("Bearer sends a token, Basic a login.", .{ .size = 15, .color = t.muted_foreground }),
    }));
}

fn card(f: *Frame, rows: []const *Node) *Node {
    return card_at(f, 24, rows);
}

fn card_at(f: *Frame, top: f32, rows: []const *Node) *Node {
    std.debug.assert(rows.len > 0);
    std.debug.assert(top >= 0);
    const section = zigui.adaptive.list_section(.{ .first = true, .raised = true, .divider_inset = 20 }, f.arena.dupe(*Node, rows) catch rows);
    return inset(0, @max(0, top - SECTION_TOP), 0, 0, section);
}

// Margins around one child, from spacers: the layout's padding is one value for every side.
fn inset(l: f32, t: f32, r: f32, b: f32, child: *Node) *Node {
    std.debug.assert(l >= 0);
    std.debug.assert(r >= 0);
    std.debug.assert(t >= 0);
    std.debug.assert(b >= 0);
    return zigui.col(.{ .shrink = 0 }, &.{
        zigui.col(.{ .height = t, .shrink = 0 }, &.{}),
        zigui.row(.{}, &.{
            zigui.col(.{ .width = l, .shrink = 0 }, &.{}),
            zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{child}),
            zigui.col(.{ .width = r, .shrink = 0 }, &.{}),
        }),
        zigui.col(.{ .height = b, .shrink = 0 }, &.{}),
    });
}

// `tap`: the field's focus, so the whole row (its label too) is the field's tap target.
fn form_row(f: *Frame, app: *App, label: []const u8, control: *Node, tap: ?zigui.ClickFn) *Node {
    return zigui.row(.{
        .height = FORM_ROW_H,
        .cross = .center,
        .pad = .{ .px = FORM_PAD },
        .gap = .{ .px = 12 },
        .on_click = tap,
        .click_ctx = app,
    }, &.{
        zigui.col(.{ .width = FORM_LABEL_W, .shrink = 0 }, &.{zigui.text(label, .{ .size = FORM_TEXT, .color = f.theme.foreground })}),
        control,
    });
}

const EDGE: f32 = 16; // the sections' own margin, so the kind cards line up with them
const FIELD_INSET: f32 = 12; // a frameless field's text inset; idle text sits where typing starts

// The {{var}} highlighter idle, the editor focused: the same swap as the desktop field, at
// the form's text size in the system face.
fn form_token(f: *Frame, app: *App, label: []const u8, field_ptr: *zigui.TextField, id: u32, on_focus: zigui.ClickFn, placeholder: []const u8) *Node {
    const ed = app.editors;
    if (cut_len(app, field_ptr)) |n| return form_row(f, app, label, too_long(f, n), on_focus);
    ed.ring_note(id);
    const control = if (ed.focused_input == id) zigui.col(.{ .grow = 1, .basis = 0 }, &.{zigui.text_input(field_ptr, .{
        .keyboard = .plain, // code-like text: no suggestions or corrections
        .id = id,
        .placeholder = placeholder,
        .a11y_label = label, // the row's label names the field; "Required" is only its hint
        .focused = true,
        .frameless = true,
        .on_focus = on_focus,
        .spans = variable_input.token_spans(f, field_ptr.slice(), &ed.kv_spans, var_hint.make(f, app)),
        .font_size = FORM_TEXT,
        .caret_out = &app.var_complete.caret,
    })}) else variable_input.view(f, field_ptr.slice(), .{
        .basis = 0,
        .on_click = on_focus,
        .ctx = app,
        .placeholder = placeholder,
        .a11y_label = label,
        .hint = var_hint.make(f, app),
        .bare = true,
        .pad = FIELD_INSET,
        .truncate = true,
        .size = FORM_TEXT,
        .font = "",
    });
    return form_row(f, app, label, control, on_focus);
}

const PASS_LABEL = "Password";

fn touch_password(f: *Frame, app: *App) *Node {
    const ed = app.editors;
    if (ed.basic_pass_overflow) return too_long(f, ed.basic_pass_len);
    return zigui.col(.{ .grow = 1, .basis = 0 }, &.{zigui.text_input(&ed.basic_pass, .{
        .id = PASS_ID,
        .placeholder = "Required",
        .a11y_label = PASS_LABEL,
        .kind = .password,
        .reveal = ed.pass_reveal,
        .frameless = true,
        .focused = ed.focused_input == PASS_ID,
        .on_focus = zigui.on(App, focus_pass),
        .on_reveal_toggle = zigui.on(App, toggle_reveal),
        .font_size = FORM_TEXT,
    })});
}

// Under the card: the header the credential becomes, and a warning when the secret is typed
// in as plain text (a {{variable}} keeps it in the encrypted store instead).
fn footer(f: *Frame, app: *App, secret: []const u8) *Node {
    const t = f.theme;
    // Bearer shows a {{variable}} as written (it names, not reveals, the secret) and only the
    // start of a literal token, so the footer is not a second full copy in a screenshot.
    const value = app.editors.bearer.slice();
    const shown = if (value.len == 0)
        "<token>"
    else if (is_one_var(value) or value.len <= 8)
        value
    else
        std.fmt.allocPrint(f.arena, "{s}...", .{value[0..char_start(value, 6)]}) catch "<token>";
    const header = switch (app.editors.auth_kind) {
        .bearer => std.fmt.allocPrint(f.arena, "Authorization: Bearer {s}", .{shown}) catch "Authorization: Bearer <token>",
        .basic => "Authorization: Basic base64(user:pass)",
        .none, .inherit => unreachable,
    };
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.row(.{ .gap = .{ .px = 6 }, .cross = .center }, &.{
        zigui.text("Sends", .{ .size = 13, .color = t.muted_foreground }),
        zigui.row(.{ .bg = zigui.mix(t.background, t.foreground, 0.06), .radius = 5, .pad = .{ .px = 4 }, .min_width = 0 }, &.{
            zigui.text(header, .{ .size = 12, .font_family = MONO, .color = t.foreground, .truncate = true }),
        }),
    })) catch {};
    if (secret.len > 0 and std.mem.indexOf(u8, secret, "{{") == null) {
        const warn = color_maps.warn(t);
        kids.append(f.arena, zigui.row(.{ .gap = .{ .px = 6 }, .cross = .flex_start }, &.{
            zigui.icon(.warning, .{ .size = 14, .color = warn }),
            zigui.col(.{ .grow = 1, .basis = 0 }, &.{zigui.text("Saved as plain text in the request file. Use a {{variable}} to keep it encrypted.", .{ .size = 13, .color = warn })}),
        })) catch {};
    }
    return inset(TEXT_X, 8, TEXT_X, 0, zigui.col(.{ .gap = .{ .px = 8 } }, kids.toOwnedSlice(f.arena) catch &.{}));
}

// The largest cut at or below `at` that does not split a UTF-8 character.
fn char_start(s: []const u8, at: usize) usize {
    std.debug.assert(at < s.len);
    var n = at;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    std.debug.assert(n == 0 or s[n] & 0xC0 != 0x80);
    return n;
}

// The whole value is a single {{name}}: it names the secret, so showing it reveals nothing.
// "{{PREFIX}}raw" is not one: its literal tail would show.
fn is_one_var(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "{{") or !std.mem.endsWith(u8, s, "}}")) return false;
    return std.mem.indexOf(u8, s, "}}") == s.len - 2;
}

fn section_label(f: *Frame, label: []const u8) *Node {
    return inset(TEXT_X, 28, TEXT_X, 0, zigui.text(label, .{ .size = 13, .color = f.theme.muted_foreground }));
}

fn note(f: *Frame, s: []const u8) *Node {
    return inset(TEXT_X, 8, TEXT_X, 0, zigui.text(s, .{ .size = 13, .color = f.theme.muted_foreground }));
}
