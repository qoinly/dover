const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const modal = @import("modal.zig");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const Editors = @import("../../modules/request/Editors.zig");
const net_send = @import("../../net/send.zig");
const url_bar = @import("../../modules/request/url_bar.zig");
const kv_editor = @import("kv_editor.zig");
const var_complete = @import("../../modules/request/var_complete.zig");
const assert_complete = @import("../../modules/request/assert_complete.zig");
const dvex_dialog = @import("../../modules/environments/dvex_dialog.zig");
const save_request_dialog = @import("../../modules/request/save_request_dialog.zig");
const remote_add = @import("../../modules/sync/remote_add.zig");
const branch_flow = @import("../../modules/sync/branch_flow.zig");
const export_dialog = @import("../../modules/collections/export/dialog.zig");
const env_manager = @import("../../modules/environments/manager.zig");
const scope_auth = @import("../../modules/variables/scope_auth.zig");
const ta = zigui.kit.textarea;

// In-editor find: Cmd/Ctrl+F opens a bar over the focused code editor; typing highlights every
// match (the active one warmer) and scrolls to it; up/down step matches; Esc closes. One shared
// state on App drives whichever editor is the target (body / response / pre / post script).

const MAX_MATCHES = 1000;
// The find field's own size: a query that fits the field fits its cached copy.
const QCACHE = @typeInfo(@FieldType(zigui.TextField, "buf")).array.len;
const INPUT_ID: u32 = 60; // distinct from URL(40) / KV(1000+) / dialog fields(20,21,30)
const REPLACE_ID: u32 = 61;
const GOTO_ID: u32 = 62;

pub const Target = enum { none, body, pre, post, msg, resp };

pub const State = struct {
    open: bool = false,
    goto_open: bool = false, // the "go to line" bar (Cmd+G); mutually exclusive with find
    target: Target = .none,
    query: zigui.TextField = .{},
    replace: zigui.TextField = .{},
    goto_input: zigui.TextField = .{},
    matches: [MAX_MATCHES][2]u32 = undefined,
    count: usize = 0,
    active: usize = 0,
    // Touch: whether the bar was drawn since the last check, and whether a check has run since
    // find opened (its first frame has not drawn it yet). See drop_if_unseen.
    seen: bool = false,
    armed: bool = false,
    // recompute cache: the query + buffer last searched
    cq: [QCACHE]u8 = undefined,
    cq_len: usize = 0,
    cseq: u64 = std.math.maxInt(u64),
    // Set when find switched the response from Preview to Raw to expose the find bar, so closing
    // restores the Preview (the click-to-assert tree the user started from).
    resp_forced_raw: bool = false,
};

// Clicking a bar field claims focus for it (the query is also claimed by open(),
// but replace/go-to have no other path, so a click must route here).
fn focus_query(app: *App) void {
    app.editors.focus_input(INPUT_ID);
}
fn focus_replace(app: *App) void {
    app.editors.focus_input(REPLACE_ID);
}
fn focus_goto(app: *App) void {
    app.editors.focus_input(GOTO_ID);
}

fn state_of(app: *App, t: Target) ?*ta.TextAreaState {
    return switch (t) {
        .body => &app.editors.body,
        .pre => &app.editors.pre,
        .post => &app.editors.post,
        .msg => &app.editors.msg,
        .resp => &app.editors.resp,
        .none => null,
    };
}

// Which editor currently holds focus (so Cmd+F targets the one you are in).
fn focused_target(app: *App) Target {
    const e = app.editors;
    if (e.body.focused) return .body;
    if (e.pre.focused) return .pre;
    if (e.post.focused) return .post;
    if (e.msg.focused) return .msg;
    if (e.resp.focused) return .resp;
    return .none;
}

fn has_response(app: *App) bool {
    return app.active_tab < app.open_count and app.open_tabs[app.active_tab].response != null;
}

// When no editor holds focus, target the one the user is looking at, so Cmd+F works straight off a
// tab switch without clicking into the editor first. The request panel wins over the response (it
// is the primary editing surface); click a specific editor to override this.
fn visible_target(app: *App) Target {
    if (app.editors.protocol == .grpc) {
        if (app.grpc_section == .message) return .body; // the gRPC message reuses the body editor
        if (app.grpc_section == .scripts) return switch (app.grpc_script_stage) {
            .before => .pre,
            .message => .msg,
            .after => .post,
        };
        return .none;
    }
    if (app.request_section == .scripts) return switch (app.script_stage) {
        .pre => .pre,
        .post => .post,
        .assert => .none, // the Assert table has no searchable text editor
    };
    if (app.request_section == .body and (app.editors.body_kind == .json or app.editors.body_kind == .raw)) return .body;
    if (has_response(app) and app.response_section == .body) return .resp;
    return .none;
}

// The chosen target, forcing the response out of the value-tree Preview into Raw so the find bar
// and match highlights have a text editor to live in. Records the switch for restore-on-close.
fn resolve_target(app: *App) Target {
    var t = focused_target(app);
    if (t == .none) t = visible_target(app);
    to_raw(app, t);
    return t;
}

// The desktop finds over the response's Raw text (the body exactly as received), and closing
// goes back to the Preview it came from. A phone finds in the view on screen (its Preview
// keeps its colors).
fn to_raw(app: *App, t: Target) void {
    if (is_touch) return;
    if (t != .resp or app.response_view != .preview) return;
    app.response_view = .raw;
    app.find.resp_forced_raw = true;
}

fn restore_view(app: *App) void {
    if (app.find.resp_forced_raw) {
        app.response_view = .preview;
        app.find.resp_forced_raw = false;
    }
}

pub fn open(app: *App) void {
    open_on(app, resolve_target(app));
}

// Opens find over editor `t` (a phone screen's bar button names the editor it shows).
pub fn open_on(app: *App, t: Target) void {
    if (t == .none) return;
    to_raw(app, t);
    app.find.open = true;
    app.find.goto_open = false;
    app.find.armed = false;
    app.find.target = t;
    app.find.cseq = std.math.maxInt(u64); // force a recompute
    app.editors.focus_input(INPUT_ID); // caret goes to the query field, not the editor
}

pub fn close(app: *App) void {
    app.find.open = false;
    app.find.target = .none;
    restore_view(app);
}

// Go to line (Cmd/Ctrl+G): a one-field bar; typing a number + Enter jumps there.
pub fn goto_open(app: *App) void {
    const t = resolve_target(app);
    if (t == .none) return;
    app.find.open = false;
    app.find.goto_open = true;
    app.find.target = t;
    app.editors.focus_input(GOTO_ID);
}
fn goto_close(app: *App) void {
    app.find.goto_open = false;
    app.find.target = .none;
    restore_view(app);
}
fn goto_jump(app: *App) void {
    const s = &app.find;
    const st = state_of(app, s.target) orelse return goto_close(app);
    const n = std.fmt.parseInt(usize, std.mem.trim(u8, s.goto_input.slice(), " \t"), 10) catch return goto_close(app);
    st.goto(line_offset(st.buf.slice(), n));
    if (which_of(s.target)) |w| app.editors.focus(w); // land in the editor, caret shown
    goto_close(app);
}

fn which_of(t: Target) ?Editors.Which {
    return switch (t) {
        .body => .body,
        .pre => .pre,
        .post => .post,
        .msg => .msg,
        .resp => .resp,
        .none => null,
    };
}

// Byte offset of 1-based line `n` (the start after the (n-1)th newline); clamps to the end.
fn line_offset(buf: []const u8, n: usize) usize {
    if (n <= 1) return 0;
    var count: usize = 1;
    for (buf, 0..) |c, i| {
        if (c == '\n') {
            count += 1;
            if (count == n) return i + 1;
        }
    }
    return buf.len;
}

// App-level keys: Cmd/Ctrl+F opens for the focused editor (or refocuses the query if already
// open); Esc closes. Enter/Shift+Enter (typed into the native query field) step matches, and
// Escape from there closes, surfaced via the field's special-key poll, drained every frame.
pub fn shortcut(f: *Frame, app: *App) void {
    _ = f;
    for (zigui.key_presses()) |ev| {
        if (app.keymap.match(.find, ev)) {
            if (app.find.open) app.editors.focus_input(INPUT_ID) else open(app);
        } else if (app.keymap.match(.goto_line, ev)) {
            goto_open(app);
        } else if (ev.code == .escape) {
            if (app.find.open) close(app) else if (app.find.goto_open) goto_close(app);
        }
    }
    const special = zigui.text_field_special(); // drain each frame so it never goes stale
    if (special) |k| {
        // A collection's or folder's auth field: Escape, Return or the keyboard put away let
        // go of it, and the edit is written.
        if (app.vars_panel.auth.focused != 0) {
            if (k == .escape or k == .enter or k == .dismiss) scope_auth.blur(app);
            return;
        }
        // The soft keyboard was put away (Android's Back): the field lets go, no caret left.
        if (k == .dismiss) return app.editors.blur();
        // An open {{var}} popup owns the nav keys (Up/Down/Tab/Enter/Esc) before the field's
        // own Enter-to-send / find-bar routing.
        if (assert_complete.field_special(app, k)) return;
        if (var_complete.field_special(app, k)) return;
        // Tab moves on to the next one-line field on screen, Shift+Tab back, as a form does.
        if (k == .tab or k == .shift_tab) {
            if (app.editors.tab_move(k == .shift_tab)) kv_editor.reveal(app, app.editors.focused_input);
            return;
        }
        if (app.find.open and app.editors.focused_input == INPUT_ID) switch (k) {
            .enter => next(app),
            .shift_enter => prev(app),
            .escape => close(app),
            else => {},
        } else if (app.find.open and app.editors.focused_input == REPLACE_ID) switch (k) {
            .enter, .shift_enter => replace_current(app),
            .escape => close(app),
            else => {},
        } else if (app.find.goto_open and app.editors.focused_input == GOTO_ID) switch (k) {
            .enter, .shift_enter => goto_jump(app),
            .escape => goto_close(app),
            else => {},
        } else if (app.editors.focused_input == url_bar.URL_ID) switch (k) {
            // Enter in the address bar fires the request (browser-style). This is the frame's
            // single field-special drain, so the URL case rides along here. On touch the
            // keyboard's Go sends as the Send button does, so the shell takes it from here.
            .enter, .shift_enter => if (is_touch) {
                app.url_submit = true;
            } else net_send.toggle(app),
            .escape => app.editors.blur(),
            else => {},
        } else if (k == .escape) {
            // Escape in any other one-line field of the request (a table cell, an auth
            // field) lets go of it, as in the URL; its text stays as typed.
            app.editors.blur();
        }
    }
}

// While a dialog owns the keyboard, the app-level keys above don't run. A field's Enter or
// Escape is still recorded for the app, so it is drained here every frame, or it would wait
// for the next reader (the URL bar's Enter-to-send once the dialog closes). The environment
// dialogs act on theirs; the rename is left its own, which it reads as it builds, and so is
// every dialog on a phone, where an alert with a field reads the keyboard's Done or Return itself.
pub fn overlay_specials(app: *App) void {
    const route = special_route(app.crud.rename_open, app.env_manager.open or app.dvex_dialog.open, alerts_read_keys);
    if (route == .leave and !export_dialog.takes_keys(app)) return;
    const k = zigui.text_field_special() orelse return;
    if (k == .dismiss) return app.editors.blur();
    // Escape in a dialog's field closes the dialog, as Escape with no field focused does.
    if (k == .escape and modal.dismiss_top()) return;
    if (save_request_dialog.field_special(app, k)) return; // Tab between its two fields
    if (remote_add.field_special(app, k)) return;
    if (branch_flow.field_special(app, k)) return;
    if (export_dialog.field_special(app, k)) return;
    if (route != .env) return;
    if (dvex_dialog.field_special(app, k)) return;
    _ = env_manager.field_special(app, k);
}

const Route = enum { leave, drop, env };
const alerts_read_keys = @import("builtin").abi.isAndroid() or @import("builtin").os.tag == .ios;

fn special_route(rename_open: bool, env_open: bool, own_keys: bool) Route {
    if (rename_open) return .leave;
    if (env_open) return .env;
    return if (own_keys) .leave else .drop;
}

test "a dialog's field key never outlives the dialog, and only the rename reads its own" {
    // Enter in the save dialog: drained that frame, so nothing is pending once it closes.
    try std.testing.expectEqual(Route.drop, special_route(false, false, false)); // desktop: save request
    try std.testing.expectEqual(Route.leave, special_route(false, false, true)); // Android or iOS: save example
    try std.testing.expectEqual(Route.env, special_route(false, true, false));
    try std.testing.expectEqual(Route.env, special_route(false, true, true));
    try std.testing.expectEqual(Route.leave, special_route(true, false, false));
    try std.testing.expectEqual(Route.leave, special_route(true, true, true)); // a rename over the manager
}

// Recompute matches when the query or the target buffer changed. Called each frame the bar is
// up. A brand-new query jumps to the first match; a buffer edit just re-finds in place.
pub fn recompute(app: *App) void {
    const s = &app.find;
    const st = state_of(app, s.target) orelse return;
    const q = s.query.slice();
    // The response view is read-only (its edit_seq stays 0): a new body moves resp_rev instead.
    const seq = if (s.target == .resp) app.editors.resp_rev else st.buf.edit_seq;
    const q_same = std.mem.eql(u8, q, s.cq[0..s.cq_len]);
    if (q_same and seq == s.cseq) return;

    s.count = 0;
    if (q.len > 0) {
        const hay = st.buf.slice();
        var i: usize = 0;
        while (i + q.len <= hay.len and s.count < MAX_MATCHES) {
            if (std.ascii.eqlIgnoreCase(hay[i .. i + q.len], q)) {
                s.matches[s.count] = .{ @intCast(i), @intCast(i + q.len) };
                s.count += 1;
                i += q.len; // non-overlapping
            } else i += 1;
        }
    }
    const new_query = !q_same;
    if (new_query) s.active = 0;
    if (s.active >= s.count) s.active = if (s.count > 0) s.count - 1 else 0;
    if (new_query and s.count > 0) st.goto(s.matches[s.active][0]);

    const n = @min(q.len, QCACHE);
    @memcpy(s.cq[0..n], q[0..n]);
    s.cq_len = n;
    s.cseq = seq;
}

pub fn next(app: *App) void {
    step(app, 1);
}
pub fn prev(app: *App) void {
    step(app, -1);
}
fn step(app: *App, dir: i32) void {
    const s = &app.find;
    if (s.count == 0) return;
    const c: i32 = @intCast(s.count);
    s.active = @intCast(@mod(@as(i32, @intCast(s.active)) + dir, c));
    if (state_of(app, s.target)) |st| st.goto(s.matches[s.active][0]);
}

// The response editor is read-only, so Replace is only offered on the request body + scripts.
fn editable(t: Target) bool {
    return t == .body or t == .pre or t == .post;
}

fn refind(app: *App) void {
    app.find.cseq = std.math.maxInt(u64); // a buffer edit invalidates the match cache
    recompute(app);
}

pub fn replace_current(app: *App) void {
    const s = &app.find;
    if (!editable(s.target) or s.count == 0) return;
    const st = state_of(app, s.target) orelse return;
    const m = s.matches[s.active];
    st.replace_range(m[0], m[1], s.replace.slice());
    refind(app); // active index now points at the following match
    if (s.count > 0) {
        if (s.active >= s.count) s.active = s.count - 1;
        st.goto(s.matches[s.active][0]);
    }
}

pub fn replace_all(app: *App) void {
    const s = &app.find;
    if (!editable(s.target) or s.count == 0) return;
    const st = state_of(app, s.target) orelse return;
    const rep = s.replace.slice();
    var i = s.count; // last-to-first so earlier offsets stay valid as the buffer shifts
    while (i > 0) {
        i -= 1;
        st.replace_range(s.matches[i][0], s.matches[i][1], rep);
    }
    refind(app);
    s.active = 0;
}

// The match ranges + active index for `t`, or empty when the bar targets another editor.
pub fn ranges_for(app: *App, t: Target) []const [2]u32 {
    return if (app.find.open and app.find.target == t) app.find.matches[0..app.find.count] else &.{};
}
pub fn active_for(app: *App, t: Target) i32 {
    return if (app.find.open and app.find.target == t and app.find.count > 0) @intCast(app.find.active) else -1;
}

// The bar, prepended above the target editor. Search field + "n/m" + up/down + close.
pub fn bar(f: *Frame, app: *App, t: Target) ?*Node {
    if (!app.find.open or app.find.target != t) return null;
    recompute(app);
    app.find.seen = true;
    if (is_touch) return touch_bar(f, app);
    const th = f.theme;
    const s = &app.find;
    const count_txt = if (s.query.slice().len == 0)
        ""
    else if (s.count == 0)
        "No results"
    else
        std.fmt.allocPrint(f.arena, "{d}/{d}", .{ s.active + 1, s.count }) catch "";
    const bg = zigui.mix(th.background, th.muted, 0.4);
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, zigui.row(.{ .height = 40, .cross = .center, .pad = .{ .px = 10 }, .gap = .{ .px = 8 }, .bg = bg }, &.{
        zigui.icon(.search, .{ .size = 14, .color = th.muted_foreground }),
        zigui.col(.{ .grow = 1 }, &.{
            zigui.text_input(&s.query, .{ .id = INPUT_ID, .placeholder = "Find", .focused = app.editors.focused_input == INPUT_ID, .on_focus = zigui.on(App, focus_query) }),
        }),
        zigui.text(count_txt, .{ .size = 12, .muted = true }),
        icon_btn(.chevron_up, "Previous match", zigui.on(App, prev)),
        icon_btn(.chevron_down, "Next match", zigui.on(App, next)),
        icon_btn(.close, "Close find", zigui.on(App, close)),
    })) catch {};
    // Replace row: request body + scripts only (the response is read-only).
    if (editable(t)) {
        rows.append(f.arena, zigui.row(.{ .height = 40, .cross = .center, .pad = .{ .px = 10 }, .gap = .{ .px = 8 }, .bg = bg }, &.{
            zigui.icon(.pencil, .{ .size = 14, .color = th.muted_foreground }),
            zigui.col(.{ .grow = 1 }, &.{
                zigui.text_input(&s.replace, .{ .id = REPLACE_ID, .placeholder = "Replace", .focused = app.editors.focused_input == REPLACE_ID, .on_focus = zigui.on(App, focus_replace) }),
            }),
            zigui.button("Replace", .{ .variant = .outline, .size = .sm, .disabled = s.count == 0, .on_click = if (s.count == 0) null else zigui.on(App, replace_current) }),
            zigui.button("All", .{ .variant = .outline, .size = .sm, .disabled = s.count == 0, .on_click = if (s.count == 0) null else zigui.on(App, replace_all) }),
        })) catch {};
    }
    rows.append(f.arena, zigui.col(.{ .height = 1, .bg = th.border }, &.{})) catch {};
    return zigui.col(.{}, rows.toOwnedSlice(f.arena) catch &.{});
}

// The "go to line" bar (Cmd+G): a number field + close.
fn goto_bar(f: *Frame, app: *App, t: Target) ?*Node {
    if (!app.find.goto_open or app.find.target != t) return null;
    const th = f.theme;
    return zigui.col(.{}, &.{
        zigui.row(.{ .height = 40, .cross = .center, .pad = .{ .px = 10 }, .gap = .{ .px = 8 }, .bg = zigui.mix(th.background, th.muted, 0.4) }, &.{
            zigui.icon(.arrow_right, .{ .size = 14, .color = th.muted_foreground }),
            zigui.col(.{ .grow = 1 }, &.{
                zigui.text_input(&app.find.goto_input, .{ .id = GOTO_ID, .placeholder = "Go to line", .focused = app.editors.focused_input == GOTO_ID, .on_focus = zigui.on(App, focus_goto) }),
            }),
            icon_btn(.close, "Close go to line", zigui.on(App, goto_close)),
        }),
        zigui.col(.{ .height = 1, .bg = th.border }, &.{}),
    });
}

// The bar an editor prepends: find (with replace when editable) or go-to-line, whichever is up.
pub fn editor_bar(f: *Frame, app: *App, t: Target) ?*Node {
    return bar(f, app, t) orelse goto_bar(f, app, t);
}

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const is_cupertino = builtin.os.tag == .ios;

// Touch: find belongs to the editor it opened over, so once a frame passes without its bar
// (the screen or section moved on), it closes, rather than coming back on its own, with the
// keyboard, over some later view. Call once per frame before the body builds.
pub fn drop_if_unseen(app: *App) void {
    const s = &app.find;
    if (!s.open) return;
    if (s.armed and !s.seen) return close(app);
    s.armed = true;
    s.seen = false;
}
// iOS's find navigator field, or M3's search bar: 56dp, fully round, a 24dp glyph 16 in and
// 16 before the text (Body Large), its arrows as 48dp icon buttons and Done as a text button.
const TOUCH_FIELD_H: f32 = if (is_cupertino) 36 else 56;
const TOUCH_STEP: f32 = if (is_cupertino) 36 else 48;
const FIELD_PAD: f32 = if (is_cupertino) 10 else 16;
// The text input insets its text 10 itself, so 6 more puts it 56dp into the bar, as M3's.
const FIELD_GAP: f32 = 6;
const FIELD_ICON: f32 = if (is_cupertino) 15 else 24;
const COUNT_SIZE: f32 = if (is_cupertino) 13 else 14;
const STEP_ICON: f32 = if (is_cupertino) 18 else 24;
const BAR_H: f32 = if (is_cupertino) 52 else 72;
const BAR_PAD: f32 = if (is_cupertino) 12 else 8;
const BAR_LEAD: f32 = if (is_cupertino) 0 else 8; // with BAR_PAD, the page's 16dp edge
const DONE_SIZE: f32 = if (is_cupertino) 17 else 14;
const DONE_WEIGHT = if (is_cupertino) .semi_bold else .medium;
const DONE_PAD: f32 = if (is_cupertino) 8 else 12;

// Touch: the platform's in-text find bar over the editor (iOS's find navigator: a rounded
// field holding the query and its "1 of 3", the step arrows, then Done). Replace stays on
// the desktop bar.
fn touch_bar(f: *Frame, app: *App) *Node {
    const th = f.theme;
    const s = &app.find;
    std.debug.assert(s.open);
    std.debug.assert(s.active <= s.count);
    const count_txt = if (s.query.slice().len == 0)
        ""
    else if (s.count == 0)
        "No results"
    else
        std.fmt.allocPrint(f.arena, "{d} of {d}", .{ s.active + 1, s.count }) catch "";
    const fill = zigui.mix(th.background, th.foreground, 0.07);
    const field = zigui.row(.{
        .grow = 1,
        .height = TOUCH_FIELD_H,
        .cross = .center,
        .gap = .{ .px = FIELD_GAP },
        .pad = .{ .px = FIELD_PAD },
        .radius = TOUCH_FIELD_H / 2,
        .bg = fill,
    }, &.{
        zigui.icon(.search, .{ .size = FIELD_ICON, .color = th.muted_foreground }),
        zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{zigui.text_input(&s.query, .{
            .id = INPUT_ID,
            .placeholder = "Find",
            .frameless = true,
            .keyboard = .plain,
            .focused = app.editors.focused_input == INPUT_ID,
            .on_focus = zigui.on(App, focus_query),
            .font_size = if (is_cupertino) 17 else 16,
        })}),
        zigui.text(count_txt, .{ .size = COUNT_SIZE, .color = th.muted_foreground }),
    });
    const dim = s.count == 0;
    return zigui.col(.{ .shrink = 0 }, &.{
        zigui.row(.{ .height = BAR_H, .cross = .center, .gap = .{ .px = 4 }, .pad = .{ .px = BAR_PAD } }, &.{
            zigui.row(.{ .grow = 1, .cross = .center }, &.{
                zigui.col(.{ .width = BAR_LEAD, .shrink = 0 }, &.{}),
                field,
            }),
            step_btn(f, app, .chevron_up, zigui.on(App, prev), dim),
            step_btn(f, app, .chevron_down, zigui.on(App, next), dim),
            zigui.row(.{
                .height = TOUCH_STEP,
                .cross = .center,
                .pad = .{ .px = DONE_PAD },
                .on_click = zigui.on(App, close),
                .click_ctx = app,
            }, &.{zigui.text("Done", .{ .size = DONE_SIZE, .weight = DONE_WEIGHT, .color = th.primary })}),
        }),
    });
}

fn step_btn(f: *Frame, app: *App, ic: zigui.Icon, on: zigui.ClickFn, dim: bool) *Node {
    const th = f.theme;
    std.debug.assert(TOUCH_STEP > 0);
    return zigui.row(.{
        .width = TOUCH_STEP,
        .height = TOUCH_STEP,
        .cross = .center,
        .justify = .center,
        .radius = TOUCH_STEP / 2,
        .on_click = if (dim) null else on,
        .click_ctx = app,
        .hover_bg = zigui.mix(th.background, th.foreground, 0.06),
    }, &.{zigui.icon(ic, .{ .size = STEP_ICON, .color = if (dim) th.muted_foreground else th.primary })});
}

fn icon_btn(ic: zigui.Icon, name: []const u8, on: zigui.ClickFn) *Node {
    return zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = ic, .a11y_label = name, .on_click = on });
}
