const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Editors = @import("../request/Editors.zig");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const ids = @import("../../store/ids.zig");
const select_field = @import("../../core/widget/select_field.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const fonts = @import("../../core/theme/fonts.zig");
const variable_input = @import("../../core/widget/variable_input.zig");
const var_hint = @import("../../core/widget/var_hint.zig");

// The Auth of a collection or folder: what its requests set to Inherit send. A folder can
// inherit too, from the folder or collection above it; a collection has nothing above, so its
// choices start at No Auth. An edit is written when the field lets go, the type changes, the
// form moves to another scope or is no longer drawn, its tab closes, or the app quits.

pub const ROUTE = "scope-auth"; // the phone page, pushed from a collection's or folder's Settings

const TOKEN_ID: u32 = 7500;
const USER_ID: u32 = 7501;
const PASS_ID: u32 = 7502;
const LABEL_W: f32 = 88;
const FIELD_W: f32 = 360;
const MONO = fonts.mono;

pub const State = struct {
    level: model.Scope = .collection,
    id: [ids.SAFE_MAX]u8 = undefined,
    id_len: usize = 0,
    kind: model.Auth.Kind = .inherit,
    token: zigui.TextField = .{},
    user: zigui.TextField = .{},
    pass: zigui.TextField = .{},
    // A stored value longer than its field is written back as it was, never cut short.
    token_over: bool = false,
    user_over: bool = false,
    pass_over: bool = false,
    // Their stored lengths, for the note a cut one shows instead (a password's says only that).
    token_len: usize = 0,
    user_len: usize = 0,
    pass_len: usize = 0,
    reveal: bool = false,
    focused: u32 = 0,
    shown: bool = false, // drawn since the last frame_end; a field focused out of sight lets go
    base: u64 = 0, // hash() as read from the store
    stored: u64 = 0, // auth_hash() of the store's value when read; the store's strings are not kept
    kind_rect: [4]f32 = .{ 0, 0, 0, 0 },

    fn scope_id(self: *const State) []const u8 {
        return self.id[0..self.id_len];
    }

    fn hash(self: *const State) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(&.{@backingInt(self.kind)});
        h.update(self.token.slice());
        h.update(&.{0});
        h.update(self.user.slice());
        h.update(&.{0});
        h.update(self.pass.slice());
        return h.final();
    }

    // The form as an Auth; a value too long for its field comes from `current`, the store's.
    fn auth(self: *const State, current: model.Auth) model.Auth {
        return .{
            .kind = self.kind,
            .bearer_token = if (self.token_over) current.bearer_token else self.token.slice(),
            .basic_username = if (self.user_over) current.basic_username else self.user.slice(),
            .basic_password = if (self.pass_over) current.basic_password else self.pass.slice(),
        };
    }
};

fn seed(tf: *zigui.TextField, text: []const u8) bool {
    const n = @min(text.len, tf.buf.len);
    tf.set(text[0..n]);
    return n < text.len;
}

// Read the scope's auth when the tab shows another scope, or the store changed under an
// unedited form (a sync, an undo).
// The credential's fields as stored, each cut to fit with its stored length kept.
fn load_fields(s: anytype, now: model.Auth) void {
    s.token_over = seed(&s.token, now.bearer_token);
    s.user_over = seed(&s.user, now.basic_username);
    s.pass_over = seed(&s.pass, now.basic_password);
    s.token_len = now.bearer_token.len;
    s.user_len = now.basic_username.len;
    s.pass_len = now.basic_password.len;
}

pub fn ensure(app: *App, level: model.Scope, scope_id: []const u8) void {
    std.debug.assert(level == .collection or level == .folder);
    const s = &app.vars_panel.auth;
    const same = s.level == level and std.mem.eql(u8, s.scope_id(), scope_id);
    if (same and (s.focused != 0 or s.hash() != s.base)) return;
    // Leaving a scope with an edit not yet written (a click on another tab never blurs).
    if (!same) commit(app);
    const now = app.store.container_auth(scope_id) orelse model.Auth{};
    if (same and auth_hash(now) == s.stored) return;
    s.level = level;
    s.id_len = @min(scope_id.len, s.id.len);
    @memcpy(s.id[0..s.id_len], scope_id[0..s.id_len]);
    s.kind = now.kind;
    // A collection has nothing above it: its inherit reads as, and is saved as, No Auth.
    if (level == .collection and s.kind == .inherit) s.kind = .none;
    load_fields(s, now);
    s.stored = auth_hash(now);
    s.reveal = false;
    s.focused = 0;
    s.base = s.hash();
}

fn auth_hash(a: model.Auth) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(&.{@backingInt(a.kind)});
    for ([_][]const u8{ a.bearer_token, a.basic_username, a.basic_password }) |part| {
        h.update(std.mem.asBytes(&part.len));
        h.update(part);
    }
    return h.final();
}

// Write the form back when it differs from what was read. Safe to call any time: it does
// nothing without an edit.
pub fn commit(app: *App) void {
    const s = &app.vars_panel.auth;
    if (s.id_len == 0 or s.hash() == s.base) return;
    if (!app.store_ok) {
        s.base = s.hash(); // nothing is saved until a workspace opens, as said at the start
        return;
    }
    const current = app.store.container_auth(s.scope_id()) orelse {
        s.base = s.hash(); // the scope is gone; its edit has nowhere to go
        return;
    };
    app.store.set_container_auth(s.scope_id(), s.auth(current)) catch {
        app.toast("Couldn't save the auth", .destructive);
        return;
    };
    app.workspace = app.store.workspace;
    if (app.store.container_auth(s.scope_id())) |now| s.stored = auth_hash(now);
    s.base = s.hash();
}

pub fn set_kind(app: *App, kind: model.Auth.Kind) void {
    const s = &app.vars_panel.auth;
    if (s.level == .collection and kind == .inherit) return;
    s.focused = 0;
    s.kind = kind;
    commit(app);
}

pub fn blur(app: *App) void {
    app.vars_panel.auth.focused = 0;
    commit(app);
}

pub const Held = struct { id: u32, kind: model.Auth.Kind };

pub fn hold(app: *const App) Held {
    const s = &app.vars_panel.auth;
    std.debug.assert(s.focused != 0);
    return .{ .id = s.focused, .kind = s.kind };
}

// The field's id, or null when a sync changed the kind of auth: its form has other fields.
pub fn focus_again(app: *App, h: Held) ?u32 {
    const s = &app.vars_panel.auth;
    if (s.kind != h.kind) return null;
    s.focused = h.id;
    return h.id;
}

// Once a frame: a field still focused while the form is no longer drawn (another tab, Back on
// a phone) lets go, and its edit is written.
pub fn frame_end(app: *App) void {
    const s = &app.vars_panel.auth;
    if (s.focused != 0 and !s.shown) blur(app);
    s.shown = false;
}

fn kind_name(level: model.Scope, k: model.Auth.Kind) []const u8 {
    if (level == .collection and k == .inherit) return model.Auth.kind_label(.none);
    return model.Auth.kind_label(k);
}

// The types a scope offers: a folder can inherit, a collection cannot.
pub fn kinds(level: model.Scope) []const model.Auth.Kind {
    const all = [_]model.Auth.Kind{ .inherit, .none, .bearer, .basic };
    return if (level == .folder) &all else all[1..];
}

fn describe(level: model.Scope) []const u8 {
    return if (level == .collection)
        "Requests in this collection set to Inherit send this, unless a folder they are in sets its own."
    else
        "Requests in this folder set to Inherit send this, unless a folder inside sets its own.";
}

// Desktop: a section in the collection or folder tab, laid out like a request's Auth tab.
pub fn view(f: *Frame, app: *App, level: model.Scope, scope_id: []const u8, open_menu: zigui.ClickFn) *Node {
    ensure(app, level, scope_id);
    const s = &app.vars_panel.auth;
    s.shown = true;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.text(describe(level), .{ .size = 12, .muted = true })) catch {};
    kids.append(f.arena, field("Type", select_field.view(f, kind_name(level, s.kind), .{
        .width = 176,
        .rect_out = &s.kind_rect,
        .on_click = open_menu,
        .click_ctx = app,
    }))) catch {};
    switch (s.kind) {
        .inherit => kids.append(f.arena, note_row(f, inherit_text(f, app, scope_id))) catch {},
        .none => kids.append(f.arena, note_row(f, if (level == .collection) "Requests that inherit are sent without credentials." else "Requests here that inherit are sent without credentials.")) catch {},
        .bearer => kids.append(f.arena, field("Token", input(f, app, &s.token, TOKEN_ID, "{{token}}", false))) catch {},
        .basic => {
            kids.append(f.arena, field("Username", input(f, app, &s.user, USER_ID, "username", false))) catch {};
            kids.append(f.arena, field("Password", input(f, app, &s.pass, PASS_ID, "password", true))) catch {};
        },
    }
    if (plain_secret(s)) kids.append(f.arena, warn_row(f, level)) catch {};
    return zigui.col(.{ .gap = .{ .px = 12 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn plain_secret(s: *const State) bool {
    const secret = switch (s.kind) {
        .bearer => s.token.slice(),
        .basic => s.pass.slice(),
        .none, .inherit => "",
    };
    return secret.len > 0 and std.mem.indexOf(u8, secret, "{{") == null;
}

fn warn_text(level: model.Scope) []const u8 {
    return if (level == .collection)
        "Saved as plain text in the collection file. Use a {{variable}} to keep it encrypted."
    else
        "Saved as plain text in the folder file. Use a {{variable}} to keep it encrypted.";
}

// A folder that inherits: what it passes on, from the nearest scope above that sets one.
fn inherit_text(f: *Frame, app: *App, scope_id: []const u8) []const u8 {
    const src = above(app, scope_id) orelse return "Nothing above sets auth, so requests here that inherit are sent without credentials.";
    const what = if (src.auth.kind == .none) "No Auth" else model.Auth.kind_label(src.auth.kind);
    const lvl = if (src.level == .collection) "collection" else "folder";
    return std.fmt.allocPrint(f.arena, "Passes on {s}, from the {s} {s}.", .{ what, lvl, src.name }) catch what;
}

const Above = struct { level: model.Scope, name: []const u8, auth: model.Auth };

// The nearest collection or folder above `folder_id` whose auth is not inherit.
fn above(app: *App, folder_id: []const u8) ?Above {
    for (app.workspace.collections) |*c| {
        var trail: [64]*const model.Folder = undefined;
        if (path_to(c.folders, folder_id, &trail, 0)) |depth| {
            var i = depth - 1; // the folder itself is last; start at its parent
            while (i > 0) {
                i -= 1;
                if (trail[i].auth.kind != .inherit) return .{ .level = .folder, .name = trail[i].name, .auth = trail[i].auth };
            }
            if (c.auth.kind == .inherit) return null;
            return .{ .level = .collection, .name = c.name, .auth = c.auth };
        }
    }
    return null;
}

// Fill `trail` with the folders from the top down to `id`; how many, or null when not found.
fn path_to(folders: []const model.Folder, id: []const u8, trail: *[64]*const model.Folder, depth: usize) ?usize {
    if (depth == trail.len) return null;
    for (folders) |*fl| {
        trail[depth] = fl;
        if (std.mem.eql(u8, fl.id, id)) return depth + 1;
        if (path_to(fl.folders, id, trail, depth + 1)) |d| return d;
    }
    return null;
}

fn field(label: []const u8, control: *Node) *Node {
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .width = LABEL_W, .cross = .center }, &.{
            zigui.text(label, .{ .size = 12, .muted = true }),
        }),
        control,
    });
}

fn note_row(f: *Frame, text: []const u8) *Node {
    _ = f;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .width = LABEL_W }, &.{}),
        zigui.text(text, .{ .size = 12, .muted = true }),
    });
}

fn warn_row(f: *Frame, level: model.Scope) *Node {
    const warn = color_maps.warn(f.theme);
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .width = LABEL_W }, &.{}),
        zigui.icon(.warning, .{ .size = 12, .color = warn }),
        zigui.text(warn_text(level), .{ .size = 11, .color = warn }),
    });
}

const Focus = struct { app: *App, id: u32 };

fn on_focus(fc: *Focus) void {
    fc.app.vars_panel.auth.focused = fc.id;
}

fn toggle_reveal(app: *App) void {
    app.vars_panel.auth.reveal = !app.vars_panel.auth.reveal;
}

fn input(f: *Frame, app: *App, tf: *zigui.TextField, id: u32, placeholder: []const u8, secret: bool) *Node {
    const s = &app.vars_panel.auth;
    if (cut_of(s, tf)) |n| return zigui.row(.{ .width = FIELD_W }, &.{
        zigui.text(Editors.too_long_text(f.arena, n), .{ .size = 12, .muted = true, .truncate = true }),
    });
    const fc = f.arena.create(Focus) catch return zigui.col(.{}, &.{});
    fc.* = .{ .app = app, .id = id };
    // Idle, a plain field shows its {{variables}} as the request's fields do; typing swaps in
    // the editor.
    if (!secret and s.focused != id) return zigui.row(.{ .width = FIELD_W }, &.{variable_input.view(f, tf.slice(), .{
        .on_click = zigui.on(Focus, on_focus),
        .ctx = fc,
        .placeholder = placeholder,
        .hint = var_hint.make(f, app),
        .lead = variable_input.EDITOR_LEAD,
    })});
    return zigui.row(.{ .width = FIELD_W }, &.{zigui.col(.{ .grow = 1 }, &.{zigui.text_input(tf, .{
        .id = id,
        .keyboard = .plain,
        .placeholder = placeholder,
        .focused = s.focused == id,
        .on_focus = zigui.on(Focus, on_focus),
        .ctx = fc,
        .font_family = if (secret) "" else MONO,
        .kind = if (secret) .password else .text,
        .reveal = s.reveal,
        .on_reveal_toggle = if (secret) zigui.on(App, toggle_reveal) else null,
    })})});
}

// Touch: the types as a list to pick from, then the credential as a form card, in the
// platform's own list style.
pub fn touch_view(f: *Frame, app: *App, level: model.Scope, scope_id: []const u8) *Node {
    ensure(app, level, scope_id);
    const s = &app.vars_panel.auth;
    s.shown = true;
    const t = f.theme;
    var kinds_rows: std.ArrayList(*Node) = .empty;
    for (kinds(level)) |k| kinds_rows.append(f.arena, kind_row(f, app, level, k)) catch {};
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.adaptive.list_section(.{ .first = true, .raised = true, .divider_inset = 20 }, kinds_rows.toOwnedSlice(f.arena) catch &.{})) catch {};
    kids.append(f.arena, foot(f, describe(level), t.muted_foreground)) catch {};
    switch (s.kind) {
        .inherit => kids.append(f.arena, foot(f, inherit_text(f, app, scope_id), t.muted_foreground)) catch {},
        .none => {},
        .bearer => kids.append(f.arena, zigui.adaptive.list_section(.{ .raised = true, .divider_inset = 20 }, &.{
            touch_row(f, app, "Token", &s.token, TOKEN_ID, "Token or {{token}}", false),
        })) catch {},
        .basic => kids.append(f.arena, zigui.adaptive.list_section(.{ .raised = true, .divider_inset = 20 }, &.{
            touch_row(f, app, "Username", &s.user, USER_ID, "Required", false),
            touch_row(f, app, "Password", &s.pass, PASS_ID, "Required", true),
        })) catch {},
    }
    if (plain_secret(s)) kids.append(f.arena, foot(f, warn_text(level), color_maps.warn(t))) catch {};
    return zigui.col(.{ .on_click = zigui.on(App, blur), .click_ctx = app }, kids.toOwnedSlice(f.arena) catch &.{});
}

const is_cupertino = builtin.os.tag == .ios;
const FORM_TEXT: f32 = if (is_cupertino) 17 else 16;
const FORM_ROW_H: f32 = if (is_cupertino) 52 else 56;
const FORM_PAD: f32 = if (is_cupertino) 20 else 16;
const FORM_LABEL_W: f32 = if (is_cupertino) 92 else 80;
const EDGE: f32 = 16;

const KindPick = struct { app: *App, kind: model.Auth.Kind };

fn pick(p: *KindPick) void {
    set_kind(p.app, p.kind);
}

fn kind_row(f: *Frame, app: *App, level: model.Scope, k: model.Auth.Kind) *Node {
    const t = f.theme;
    const on = app.vars_panel.auth.kind == k;
    const p = f.arena.create(KindPick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .kind = k };
    // The platform's choice mark leads, as in the phone's other choice lists.
    return zigui.row(.{
        .height = FORM_ROW_H,
        .cross = .center,
        .gap = .{ .px = 14 },
        .pad = .{ .px = FORM_PAD },
        .on_click = zigui.on(KindPick, pick),
        .click_ctx = p,
        .semantics = &.{ .role = .radio, .flags = .{ .selected = on } },
    }, &.{
        zigui.adaptive.choice(.{ .selected = on }),
        zigui.text(kind_name(level, k), .{ .size = FORM_TEXT, .color = t.foreground }),
    });
}

// A stored value longer than its field: its stored length, shown read-only in the field's place
// and kept whole on save. A password's note says only its size. Null when it fits.
fn cut_of(s: *const State, tf: *const zigui.TextField) ?usize {
    if (tf == &s.token and s.token_over) return s.token_len;
    if (tf == &s.user and s.user_over) return s.user_len;
    if (tf == &s.pass and s.pass_over) return s.pass_len;
    return null;
}

fn touch_row(f: *Frame, app: *App, label: []const u8, tf: *zigui.TextField, id: u32, placeholder: []const u8, secret: bool) *Node {
    const s = &app.vars_panel.auth;
    if (cut_of(s, tf)) |n| return zigui.row(.{ .height = FORM_ROW_H, .cross = .center, .pad = .{ .px = FORM_PAD }, .gap = .{ .px = 12 } }, &.{
        zigui.col(.{ .width = FORM_LABEL_W, .shrink = 0 }, &.{zigui.text(label, .{ .size = FORM_TEXT, .color = f.theme.foreground })}),
        zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{
            zigui.text(Editors.too_long_text(f.arena, n), .{ .size = FORM_TEXT, .muted = true, .truncate = true }),
        }),
    });
    const fc = f.arena.create(Focus) catch return zigui.col(.{}, &.{});
    fc.* = .{ .app = app, .id = id };
    return zigui.row(.{
        .height = FORM_ROW_H,
        .cross = .center,
        .pad = .{ .px = FORM_PAD },
        .gap = .{ .px = 12 },
        .on_click = zigui.on(Focus, on_focus),
        .click_ctx = fc,
    }, &.{
        zigui.col(.{ .width = FORM_LABEL_W, .shrink = 0 }, &.{zigui.text(label, .{ .size = FORM_TEXT, .color = f.theme.foreground })}),
        zigui.col(.{ .grow = 1, .basis = 0 }, &.{zigui.text_input(tf, .{
            .id = id,
            .keyboard = .plain,
            .placeholder = placeholder,
            .a11y_label = label,
            .frameless = true,
            .focused = s.focused == id,
            .on_focus = zigui.on(Focus, on_focus),
            .ctx = fc,
            .font_size = FORM_TEXT,
            .kind = if (secret) .password else .text,
            .reveal = s.reveal,
            .on_reveal_toggle = if (secret) zigui.on(App, toggle_reveal) else null,
        })}),
    });
}

fn foot(f: *Frame, text: []const u8, color: zigui.Rgba) *Node {
    _ = f;
    return zigui.row(.{}, &.{
        zigui.col(.{ .width = EDGE + FORM_PAD, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .basis = 0, .pad = .{ .px = 0 } }, &.{
            zigui.col(.{ .height = 8, .shrink = 0 }, &.{}),
            zigui.text(text, .{ .size = 13, .color = color }),
        }),
        zigui.col(.{ .width = EDGE + FORM_PAD, .shrink = 0 }, &.{}),
    });
}

test "a stored credential too long for its field keeps its length, and is saved whole" {
    var s: State = .{};
    const n = s.token.buf.len + 100;
    const long = try std.testing.allocator.alloc(u8, n);
    defer std.testing.allocator.free(long);
    @memset(long, 't');
    const now: model.Auth = .{ .kind = .bearer, .bearer_token = long, .basic_password = "short" };
    load_fields(&s, now);
    try std.testing.expect(s.token_over and !s.pass_over);
    try std.testing.expectEqual(n, s.token_len);
    s.token.set("cut"); // whatever the cut field holds
    try std.testing.expectEqual(n, s.auth(now).bearer_token.len);
    // The desktop field and the phone row both show this length in the field's place.
    try std.testing.expectEqual(@as(?usize, n), cut_of(&s, &s.token));
    try std.testing.expectEqual(@as(?usize, null), cut_of(&s, &s.pass));
}

test "a collection offers no inherit; a folder does" {
    try std.testing.expectEqual(@as(usize, 3), kinds(.collection).len);
    try std.testing.expectEqual(model.Auth.Kind.none, kinds(.collection)[0]);
    try std.testing.expectEqual(@as(usize, 4), kinds(.folder).len);
    try std.testing.expectEqual(model.Auth.Kind.inherit, kinds(.folder)[0]);
}
