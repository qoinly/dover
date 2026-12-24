const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../../app.zig").App;
const modal = @import("../../../core/widget/modal.zig");
const menu_kind = @import("../../../core/shell/menu_kind.zig");
const exporter = @import("export.zig");
const dover = @import("dover.zig");
const color_maps = @import("../../../core/theme/color_maps.zig");
const btn = @import("../../../core/widget/button.zig"); // the phone's capsule, the desktop's button

const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// The "Export" modal: pick a format card, then Export in the footer opens the native save
// dialog. The Dover bundle is the full-width card, selected at open; other clients sit in a
// 2-col grid below. A workspace export offers the Dover bundle alone (no other client has
// workspaces). "Include variable values" seals the values with a passphrase set there;
// unticked, the bundle carries variable names only.
const PASS_ID: u32 = 6100;
const CONFIRM_ID: u32 = 6101;
const MIN_PASS = 8;

pub const State = struct {
    open: bool = false,
    workspace: bool = false, // the whole workspace, not the collection/folder in id_buf
    values: bool = false, // Include variable values
    pass: zigui.TextField = .{},
    confirm: zigui.TextField = .{},
    focused: u32 = 0,
    reveal_pass: bool = false,
    reveal_confirm: bool = false,
    err: []const u8 = "",
    selected: exporter.Format = .dover,
    id_buf: [128]u8 = undefined, // the target collection/folder id
    id_len: usize = 0,
    name_buf: [160]u8 = undefined, // its display name, for the title
    name_len: usize = 0,
    scroll: zigui.ScrollState = .{},
    // Touch: the bottom sheet, and the format picked in it, exported once the sheet has gone
    // (a native sheet acts after it leaves).
    sheet: zigui.adaptive.SheetState = .{},
    pending: ?exporter.Format = null,

    fn id(self: *const State) []const u8 {
        return self.id_buf[0..self.id_len];
    }
    fn name(self: *const State) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub fn open_collection(app: *App, ctx: menu_kind.Sidebar) void {
    const s = &app.export_dialog;
    reset(s);
    set(&s.id_buf, &s.id_len, ctx.id);
    set(&s.name_buf, &s.name_len, exporter.node_name(app.workspace, ctx.id) orelse "collection");
    s.open = true;
}

pub fn open_workspace(app: *App) void {
    if (!app.store_ok) return;
    const s = &app.export_dialog;
    reset(s);
    s.workspace = true;
    set(&s.name_buf, &s.name_len, app.workspace.name);
    s.open = true;
}

fn reset(s: *State) void {
    scrub(s);
    s.scroll = .{};
    s.sheet = .{};
    s.pending = null;
    s.selected = .dover;
    s.workspace = false;
    s.values = false;
    s.focused = 0;
    s.reveal_pass = false;
    s.reveal_confirm = false;
    s.err = "";
    s.id_len = 0;
}

// The passphrase sits in these buffers as plaintext; do not leave it there.
fn scrub(s: *State) void {
    std.crypto.secureZero(u8, &s.pass.buf);
    std.crypto.secureZero(u8, &s.confirm.buf);
    s.pass.len = 0;
    s.confirm.len = 0;
}

fn set(buf: []u8, len: *usize, val: []const u8) void {
    const n = @min(val.len, buf.len);
    @memcpy(buf[0..n], val[0..n]);
    len.* = n;
}

fn close(app: *App) void {
    scrub(&app.export_dialog);
    app.export_dialog.open = false;
}

// The passphrase a Dover export seals the values with, or "" when it can't go yet (the
// reason is in s.err).
fn checked_pass(s: *State) []const u8 {
    const pass = s.pass.slice();
    if (pass.len == 0) return set_err(s, "Set a passphrase for the values.");
    if (pass.len < MIN_PASS) return set_err(s, "Use at least 8 characters.");
    if (!std.mem.eql(u8, pass, s.confirm.slice())) return set_err(s, "The passphrases don't match.");
    return pass;
}

fn set_err(s: *State, msg: []const u8) []const u8 {
    s.err = msg;
    return "";
}

// Export the pick; the passphrase only for a Dover bundle with values.
fn run_pick(app: *App, format: exporter.Format) void {
    const s = &app.export_dialog;
    defer scrub(s);
    const pass: ?[]const u8 = if (format == .dover and s.values) s.pass.slice() else null;
    if (s.workspace) exporter.workspace(app, pass) else exporter.run(app, s.id(), format, pass);
}

// Export, from the footer: close, then run the selected format (which opens the native save
// dialog). On touch the sheet goes first and the export runs once it has (sheet_gone).
fn export_selected(app: *App) void {
    const s = &app.export_dialog;
    const format = s.selected;
    if (format == .dover and s.values and checked_pass(s).len == 0) return;
    if (is_mobile) {
        s.pending = format;
        zigui.adaptive.sheet_dismiss(&s.sheet);
        return;
    }
    s.open = false;
    run_pick(app, format);
}

// A passphrase field has the keyboard: its Return (and Tab on desktop) are the sheet's, on a
// phone too, where other dialogs' alerts read their own keys.
pub fn takes_keys(app: *const App) bool {
    const s = &app.export_dialog;
    return s.open and (s.focused == PASS_ID or s.focused == CONFIRM_ID);
}

// Tab and Shift+Tab move between the two passphrase fields; Enter goes from the first to the
// confirm, and from the confirm exports. True when it took the key.
pub fn field_special(app: *App, k: zigui.FieldKey) bool {
    const s = &app.export_dialog;
    if (!s.open or (s.focused != PASS_ID and s.focused != CONFIRM_ID)) return false;
    switch (k) {
        .tab, .shift_tab => s.focused = if (s.focused == PASS_ID) CONFIRM_ID else PASS_ID,
        .enter => if (s.focused == PASS_ID) {
            s.focused = CONFIRM_ID;
        } else export_selected(app),
        else => return false,
    }
    return true;
}

fn cancel(app: *App) void {
    if (is_mobile) return zigui.adaptive.sheet_dismiss(&app.export_dialog.sheet);
    close(app);
}

fn select(app: *App, format: exporter.Format) void {
    app.export_dialog.selected = format;
    app.export_dialog.err = "";
}
fn select_dover(app: *App) void {
    select(app, .dover);
}
fn select_postman(app: *App) void {
    select(app, .postman);
}
// The Insomnia card itself: its last chosen version, v5 at first.
fn select_insomnia(app: *App) void {
    if (app.export_dialog.selected != .insomnia_v4) select(app, .insomnia_v5);
}
fn select_insomnia_v5(app: *App) void {
    select(app, .insomnia_v5);
}
fn select_insomnia_v4(app: *App) void {
    select(app, .insomnia_v4);
}
fn select_bruno(app: *App) void {
    select(app, .bruno);
}
fn select_openapi(app: *App) void {
    select(app, .openapi);
}

// The sheet has gone (Export, Cancel, a swipe down or a tap outside): export the pick, if any.
fn sheet_gone(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const s = &app.export_dialog;
    s.open = false;
    const format = s.pending orelse return scrub(s);
    s.pending = null;
    run_pick(app, format);
}

// Touch: the formats in the platform's bottom sheet, a header over a list over the footer.
fn sheet_view(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const title = std.fmt.allocPrint(f.arena, "Export {s}", .{app.export_dialog.name()}) catch "Export";
    const list = zigui.scroll(&app.export_dialog.scroll, .{}, body_flat(f, app));
    list.style.max_height = .{ .px = zigui.adaptive.sheet_room(f) - 72 - 76 };
    return zigui.adaptive.sheet(f, .{
        .state = &app.export_dialog.sheet,
        .content = zigui.col(.{}, &.{
            zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 2 } }, &.{
                zigui.text(title, .{ .size = 16, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
                zigui.text(subtitle(app), .{ .size = 12, .color = t.muted_foreground }),
            }),
            list,
            footer_touch(f, app),
        }),
        .on_dismiss = sheet_gone,
        .ctx = app,
    });
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.export_dialog.open) return null;
    if (is_mobile) return sheet_view(f, app);
    // The content scrolls; the modal hugs it up to a cap (72% of the window), then
    // scrolls within so a short window or a long format list never overflows. Poking
    // max_height on the scroll node built here is the only way to bound it (Cfg exposes
    // max_width but not max_height).
    const list = zigui.scroll(&app.export_dialog.scroll, .{ .bar = .auto }, body(f, app));
    list.style.max_height = .{ .px = f.size.height * 0.72 - 61 };
    return modal.centered(f, .{
        .width = 560,
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        header(f, app),
        list,
        footer(f, app),
    });
}

fn header(f: *Frame, app: *App) *Node {
    const title = std.fmt.allocPrint(f.arena, "Export {s}", .{app.export_dialog.name()}) catch "Export";
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, &.{
        zigui.row(.{ .cross = .center, .justify = .space_between }, &.{
            zigui.text(title, .{ .size = 16, .weight = .semi_bold, .truncate = true }),
            zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Close", .on_click = zigui.on(App, close) }),
        }),
        zigui.text(subtitle(app), .{ .size = 13, .muted = true }),
    });
}

// A hairline, then Cancel leading and Export trailing.
fn footer(f: *Frame, app: *App) *Node {
    _ = app;
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{}),
        zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .space_between }, &.{
            btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, cancel) }),
            btn.button("Export", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, export_selected) }),
        }),
    });
}

fn footer_touch(f: *Frame, app: *App) *Node {
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 1, .bg = zigui.mix(f.theme.background, f.theme.foreground, 0.08) }, &.{}),
        zigui.row(.{ .pad = .{ .px = 16 }, .cross = .center, .justify = .space_between }, &.{
            zigui.adaptive.button(.{ .label = "Cancel", .style = .gray, .on_click = zigui.on(App, cancel), .ctx = app }),
            zigui.adaptive.button(.{ .label = "Export", .on_click = zigui.on(App, export_selected), .ctx = app }),
        }),
    });
}

fn subtitle(app: *App) []const u8 {
    return if (app.export_dialog.workspace)
        "Every collection in this workspace, as one Dover bundle."
    else
        "Choose a format to save this collection.";
}

fn values_notice(s: *const State) []const u8 {
    return if (s.values)
        "Values, credentials typed into requests, folders and collections, and sensitive example headers are encrypted with this passphrase. You'll need it to import them."
    else
        dover.notice;
}

fn toggle_values(app: *App) void {
    const s = &app.export_dialog;
    s.values = !s.values;
    s.selected = .dover; // the option is the bundle's: using it picks the bundle
    s.err = "";
    if (!s.values) scrub(s);
}

// Desktop, inside the bundle's card: the checkbox, what it means, the passphrase pair once
// ticked.
fn values_section(f: *Frame, app: *App) *Node {
    const s = &app.export_dialog;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.checkbox(s.values, "Include variable values", .{ .on_change = zigui.on(App, toggle_values), .ctx = app })) catch {};
    kids.append(f.arena, zigui.text(values_notice(s), .{ .size = 12, .muted = true })) catch {};
    if (s.values) {
        kids.append(f.arena, zigui.row(.{ .gap = .{ .px = 10 } }, &.{
            field(f, app, "Passphrase", &s.pass, PASS_ID),
            field(f, app, "Confirm passphrase", &s.confirm, CONFIRM_ID),
        })) catch {};
    }
    if (s.err.len > 0) kids.append(f.arena, zigui.text(s.err, .{ .size = 12, .color = f.theme.destructive })) catch {};
    return zigui.col(.{ .gap = .{ .px = 8 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

// Touch, inside the bundle's group: the platform's settings row with a switch, and the
// passphrase pair under it.
fn values_section_touch(f: *Frame, app: *App) *Node {
    const s = &app.export_dialog;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 12 }, .on_click = zigui.on(App, toggle_values), .click_ctx = app }, &.{
        zigui.text("Include variable values", .{ .size = 15, .weight = .medium, .color = f.theme.foreground }),
        zigui.row(.{ .grow = 1 }, &.{}),
        zigui.adaptive.toggle(s.values),
    })) catch {};
    kids.append(f.arena, zigui.text(values_notice(s), .{ .size = 12, .muted = true })) catch {};
    if (s.values) {
        kids.append(f.arena, field(f, app, "Passphrase", &s.pass, PASS_ID)) catch {};
        kids.append(f.arena, field(f, app, "Confirm passphrase", &s.confirm, CONFIRM_ID)) catch {};
    }
    if (s.err.len > 0) kids.append(f.arena, zigui.text(s.err, .{ .size = 12, .color = f.theme.destructive })) catch {};
    return zigui.col(.{ .gap = .{ .px = 10 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn field(f: *Frame, app: *App, label: []const u8, tf: *zigui.TextField, id: u32) *Node {
    const s = &app.export_dialog;
    const fc = f.arena.create(FieldCtx) catch return zigui.col(.{}, &.{});
    fc.* = .{ .app = app, .id = id };
    return zigui.col(.{ .gap = .{ .px = 6 }, .grow = 1, .basis = 0 }, &.{
        zigui.text(label, .{ .size = 12, .muted = true }),
        zigui.text_input(tf, .{
            .id = id,
            .size = .default,
            .placeholder = "",
            .focused = s.focused == id,
            .on_focus = zigui.on(FieldCtx, field_focus),
            .ctx = fc,
            .kind = .password,
            .a11y_label = label,
            .reveal = if (id == CONFIRM_ID) s.reveal_confirm else s.reveal_pass,
            .on_reveal_toggle = zigui.on(FieldCtx, field_reveal),
            .invalid = s.err.len > 0,
        }),
    });
}

const FieldCtx = struct { app: *App, id: u32 };
fn field_focus(fc: *FieldCtx) void {
    fc.app.export_dialog.focused = fc.id;
    fc.app.export_dialog.err = "";
}
fn field_reveal(fc: *FieldCtx) void {
    const s = &fc.app.export_dialog;
    if (fc.id == CONFIRM_ID) s.reveal_confirm = !s.reveal_confirm else s.reveal_pass = !s.reveal_pass;
}

fn body(f: *Frame, app: *App) *Node {
    const s = &app.export_dialog;
    const dover_card = card(f, app, .{
        .icon = .package,
        .title = "Dover bundle",
        .tag = "Lossless",
        .tone = .good,
        .desc = "Keeps everything. Best for backups or moving between workspaces.",
        .on = zigui.on(App, select_dover),
        .selected = s.selected == .dover,
        .extra = values_section(f, app),
    }, false);
    if (s.workspace) return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 10 } }, &.{dover_card});
    const insomnia_on = s.selected == .insomnia_v5 or s.selected == .insomnia_v4;
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 10 } }, &.{
        // Native format: full-width hero, lossless, always first, its values option inside.
        dover_card,
        // Other clients: a 50:50 grid, each a lossy map-down to that client's shape.
        // Insomnia carries two live formats (the current v5 YAML and the still-common
        // v4 JSON), shown as version pills in the one card.
        zigui.row(.{ .wrap = true, .gap = .{ .px = 10 } }, &.{
            card(f, app, .{
                .icon = .telescope,
                .title = "Postman",
                .tag = "Lossy",
                .tone = .warn,
                .desc = "Postman Collection v2.1",
                .on = zigui.on(App, select_postman),
                .selected = s.selected == .postman,
            }, true),
            card(f, app, .{
                .icon = .eclipse,
                .title = "Insomnia",
                .tag = "Lossy",
                .tone = .warn,
                .on = zigui.on(App, select_insomnia),
                .selected = insomnia_on,
                .variants = &.{
                    .{ .label = "v5 (YAML)", .on = zigui.on(App, select_insomnia_v5), .selected = s.selected == .insomnia_v5 },
                    .{ .label = "v4 (JSON)", .on = zigui.on(App, select_insomnia_v4), .selected = s.selected == .insomnia_v4 },
                },
            }, true),
            card(f, app, .{
                .icon = .dog,
                .title = "Bruno",
                .tag = "Lossy",
                .tone = .warn,
                .desc = "Bruno collection",
                .on = zigui.on(App, select_bruno),
                .selected = s.selected == .bruno,
            }, true),
            card(f, app, .{
                .icon = .loader_pinwheel,
                .title = "OpenAPI",
                .tag = "Lossy",
                .tone = .warn,
                .desc = "OpenAPI 3.0 spec",
                .on = zigui.on(App, select_openapi),
                .selected = s.selected == .openapi,
            }, true),
        }),
        plain_note(f, s.selected),
    });
}

// The other clients' files hold credentials as typed, with no passphrase. An exported folder
// takes the auth it runs with, so a token set on its collection goes in too.
fn plain_note(f: *Frame, selected: exporter.Format) *Node {
    const shows = switch (selected) {
        .postman, .insomnia_v5, .insomnia_v4, .bruno => true,
        .dover, .openapi => false,
    };
    if (!shows) return zigui.col(.{}, &.{});
    const warn = color_maps.warn(f.theme);
    return zigui.row(.{ .gap = .{ .px = 8 }, .cross = .flex_start, .pad = .{ .px = 4 } }, &.{
        zigui.icon(.warning, .{ .size = 13, .color = warn }),
        zigui.col(.{ .grow = 1, .basis = 0 }, &.{zigui.text(
            "Credentials typed in as plain text go into this file as they are, including auth set on a folder or collection above. Use {{variables}} to keep them out.",
            .{ .size = 12, .color = warn },
        )}),
    });
}

// Mobile presentation: a flat scrollable list with a hairline separator between formats,
// instead of the desktop card grid. Insomnia's two live formats become two rows. The bundle's
// values option sits inside its own group, under its row.
fn body_flat(f: *Frame, app: *App) *Node {
    const s = &app.export_dialog;
    const t = f.theme;
    const dover_group = zigui.col(.{
        .bg = if (s.selected == .dover) zigui.mix(t.background, t.primary, 0.08) else null,
        .border = if (s.selected == .dover) t.primary else zigui.mix(t.background, t.foreground, 0.12),
        .border_width = 1,
        .radius = 16,
    }, &.{
        flat_row(f, app, .{ .icon = .package, .title = "Dover bundle", .tag = "Lossless", .tone = .good, .desc = "Keeps everything. Best for backups or moving between workspaces.", .on = zigui.on(App, select_dover), .selected = s.selected == .dover }),
        zigui.col(.{ .pad = .{ .px = 16 } }, &.{values_section_touch(f, app)}),
    });
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .pad = .{ .px = 12 } }, &.{dover_group})) catch {};
    if (s.workspace) return zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{});
    // Above the formats, where the sheet's buttons can't cover it.
    kids.append(f.arena, zigui.col(.{ .pad = .{ .px = 12 } }, &.{plain_note(f, s.selected)})) catch {};
    const rows = [_]*Node{
        flat_row(f, app, .{ .icon = .telescope, .title = "Postman", .tag = "Lossy", .tone = .warn, .desc = "Postman Collection v2.1", .on = zigui.on(App, select_postman), .selected = s.selected == .postman }),
        flat_row(f, app, .{ .icon = .eclipse, .title = "Insomnia", .tag = "Lossy", .tone = .warn, .desc = "v5 (YAML)", .on = zigui.on(App, select_insomnia_v5), .selected = s.selected == .insomnia_v5 }),
        flat_row(f, app, .{ .icon = .eclipse, .title = "Insomnia", .tag = "Lossy", .tone = .warn, .desc = "v4 (JSON)", .on = zigui.on(App, select_insomnia_v4), .selected = s.selected == .insomnia_v4 }),
        flat_row(f, app, .{ .icon = .dog, .title = "Bruno", .tag = "Lossy", .tone = .warn, .desc = "Bruno collection", .on = zigui.on(App, select_bruno), .selected = s.selected == .bruno }),
        flat_row(f, app, .{ .icon = .loader_pinwheel, .title = "OpenAPI", .tag = "Lossy", .tone = .warn, .desc = "OpenAPI 3.0 spec", .on = zigui.on(App, select_openapi), .selected = s.selected == .openapi }),
    };
    for (rows, 0..) |r, i| {
        kids.append(f.arena, r) catch {};
        if (i + 1 != rows.len) kids.append(f.arena, separator(f)) catch {};
    }
    return zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{});
}

fn separator(f: *Frame) *Node {
    return zigui.row(.{}, &.{
        zigui.col(.{ .width = 16 }, &.{}),
        zigui.col(.{ .grow = 1, .height = 1, .bg = zigui.mix(f.theme.background, f.theme.foreground, 0.08) }, &.{}),
    });
}

const FlatRow = struct { icon: zigui.Icon, title: []const u8, tag: []const u8, tone: Tone, desc: []const u8 = "", on: zigui.ClickFn, selected: bool = false };

// A format row: the platform's choice mark leads, so the selected format reads at a glance.
fn flat_row(f: *Frame, app: *App, c: FlatRow) *Node {
    const t = f.theme;
    var lines: std.ArrayList(*Node) = .empty;
    lines.append(f.arena, zigui.text(c.title, .{ .size = 15, .weight = .semi_bold, .color = t.foreground, .truncate = true })) catch {};
    if (c.desc.len > 0)
        lines.append(f.arena, zigui.text(c.desc, .{ .size = 12, .muted = true, .truncate = true })) catch {};
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 14 },
        .pad = .{ .px = 16 },
        .hover_bg = zigui.mix(t.background, t.foreground, 0.12), // the sheet rows' press
        .on_click = c.on,
        .click_ctx = app,
    }, &.{
        zigui.adaptive.choice(.{ .selected = c.selected }),
        zigui.icon(c.icon, .{ .size = 20, .color = t.muted_foreground }),
        zigui.col(.{ .grow = 1, .gap = .{ .px = 3 } }, lines.toOwnedSlice(f.arena) catch &.{}),
        tag(f, c.tag, c.tone),
    });
}

const Tone = enum { good, warn, soon };

const Variant = struct { label: []const u8, on: zigui.ClickFn, selected: bool = false };

const Card = struct {
    icon: zigui.Icon,
    title: []const u8,
    tag: []const u8,
    tone: Tone,
    desc: []const u8 = "",
    on: zigui.ClickFn, // the card selects its format (with variants: the one last chosen)
    selected: bool = false,
    variants: []const Variant = &.{}, // when set, the card offers these as pills, each selectable
    extra: ?*Node = null, // the format's own options, under its description
};

// A format card: a tap selects it, shown by the primary border and a check by the title.
// `grid` makes it a fluid grid cell (equal 2-col share via basis 0 + grow, wrapping past a
// min width); otherwise it is full width. A card with `variants` shows each as a pill, the
// selected one filled.
fn card(f: *Frame, app: *App, c: Card, grid: bool) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.row(.{ .cross = .center, .gap = .{ .px = 10 } }, &.{
        zigui.icon(c.icon, .{ .size = 18, .color = t.foreground }),
        zigui.text(c.title, .{ .size = 14, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
        zigui.row(.{ .grow = 1 }, &.{}),
        tag(f, c.tag, c.tone),
        check(f, c.selected),
    })) catch {};
    kids.append(f.arena, if (c.variants.len > 0) pills(f, app, c.variants) else zigui.text(c.desc, .{ .size = 12, .muted = true })) catch {};
    if (c.extra) |x| {
        kids.append(f.arena, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
        kids.append(f.arena, x) catch {};
    }
    return zigui.col(.{
        .on_click = c.on,
        .click_ctx = app,
        .hover_bg = if (c.selected) null else t.accent,
        .bg = if (c.selected) zigui.mix(t.background, t.primary, 0.06) else null,
        .border = if (c.selected) t.primary else t.border,
        .border_width = 1,
        .radius = 8,
        .pad = .{ .px = 14 },
        .gap = .{ .px = 10 },
        .grow = if (grid) 1 else 0,
        .basis = if (grid) @as(?f32, 0) else null,
        .min_width = if (grid) @as(?f32, 230) else null,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// The selected card's mark: a filled circle with a check; an empty ring otherwise.
fn check(f: *Frame, on: bool) *Node {
    const t = f.theme;
    if (!on) return zigui.col(.{ .width = 18, .height = 18, .radius = 9, .border = t.border, .border_width = 1, .shrink = 0 }, &.{});
    return zigui.row(.{ .width = 18, .height = 18, .radius = 9, .bg = t.primary, .cross = .center, .justify = .center, .shrink = 0 }, &.{
        zigui.icon(.check, .{ .size = 12, .color = t.primary_foreground }),
    });
}

// The variant pills for a multi-format card: each is its own hit target.
fn pills(f: *Frame, app: *App, variants: []const Variant) *Node {
    var out: std.ArrayList(*Node) = .empty;
    for (variants) |v| out.append(f.arena, variant_pill(f, app, v)) catch {};
    return zigui.row(.{ .gap = .{ .px = 8 }, .wrap = true }, out.toOwnedSlice(f.arena) catch &.{});
}

fn variant_pill(f: *Frame, app: *App, v: Variant) *Node {
    const t = f.theme;
    return zigui.row(.{
        .on_click = v.on,
        .click_ctx = app,
        .hover_bg = if (v.selected) null else t.accent,
        .bg = if (v.selected) zigui.mix(t.background, t.primary, 0.2) else null,
        .border = if (v.selected) t.primary else t.border,
        .border_width = 1,
        .radius = 6,
        .height = 28,
        .cross = .center,
    }, &.{
        zigui.col(.{ .width = 10 }, &.{}),
        zigui.text(v.label, .{ .size = 12, .weight = .medium, .color = t.foreground }),
        zigui.col(.{ .width = 10 }, &.{}),
    });
}
// A small rounded tag in a theme tone (primary for lossless, muted otherwise). Spacers give
// the horizontal padding because Cfg.pad is uniform and would also inflate the height.
fn tag(f: *Frame, label: []const u8, tone: Tone) *Node {
    const t = f.theme;
    const c = switch (tone) {
        .good => t.primary,
        .warn, .soon => t.muted_foreground,
    };
    const bg = if (tone == .good) zigui.mix(t.muted, c, 0.22) else t.muted;
    // shrink 0: a tight row must squash the label column, never the fixed badge (its text
    // would otherwise spill past the clipped pill).
    return zigui.row(.{ .bg = bg, .height = 18, .radius = 9, .cross = .center, .shrink = 0 }, &.{
        zigui.col(.{ .width = 8 }, &.{}),
        zigui.text(label, .{ .size = 11, .weight = .medium, .color = c }),
        zigui.col(.{ .width = 8 }, &.{}),
    });
}
