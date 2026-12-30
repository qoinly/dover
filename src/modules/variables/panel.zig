const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const recovery = @import("recovery.zig");
const model = @import("../../model/root.zig");
const ids = @import("../../store/ids.zig");
const inherited = @import("inherited.zig");
const variants = @import("variants.zig");
const overlay = @import("../../core/shell/overlay.zig");
const scope_auth = @import("scope_auth.zig");
const sub_tabs = @import("../../core/widget/sub_tabs.zig");

// The scoped Variables editor: a variant switcher in the header, the scope's default (or the
// selected variant's) values with the variant's environment binding, then the keys it
// inherits from parent scopes (read-only, with a source + Override).

const MAX_ROWS = 64;
const KEY_BASE: u32 = 7100;
const fonts = @import("../../core/theme/fonts.zig");
const MONO = fonts.mono;
const SEC_W: f32 = 34;
const TRASH_W: f32 = 34;
const ROW_H: f32 = 38;

const var_rows = @import("var_rows.zig");
const Row = var_rows.Row;

// A collection's or folder's tab holds its variables and its auth; the workspace's only variables.
pub const Section = enum { variables, auth };

pub const State = struct {
    section: Section = .variables,
    auth: scope_auth.State = .{},
    scroll: zigui.ScrollState = .{},
    rows: [MAX_ROWS]Row = undefined,
    row_count: usize = 0,
    focused: u32 = 0,
    loaded: bool = false,
    rev: u64 = 0, // app.vars_rev() the rows were read at
    file: u64 = 0, // the store's file (VarStore.file_id) the rows were read from
    loaded_type: model.Scope = .workspace,
    loaded_id: [ids.SAFE_MAX]u8 = undefined,
    loaded_id_len: usize = 0,
    loaded_variant: [ids.SAFE_MAX]u8 = undefined,
    loaded_variant_len: usize = 0,

    fn loaded_scope(self: *const State) []const u8 {
        return self.loaded_id[0..self.loaded_id_len];
    }
    fn loaded_variant_id(self: *const State) []const u8 {
        return self.loaded_variant[0..self.loaded_variant_len];
    }
};

fn has_auth(tab: model.Tab) bool {
    return tab.scope_type == .collection or tab.scope_type == .folder;
}

pub fn view(f: *Frame, app: *App, tab: model.Tab) *Node {
    const t = f.theme;
    if (!has_auth(tab)) app.vars_panel.section = .variables;
    if (app.vars_panel.section == .auth) {
        if (app.vars_panel.auth.focused == 0) scope_auth.commit(app);
        return zigui.col(.{ .grow = 1, .bg = t.background, .on_click = zigui.on(App, blur), .click_ctx = app }, &.{
            header(f, app, tab),
            section_tabs(f, app),
            zigui.scroll(&app.vars_panel.scroll, .{ .grow = 1 }, zigui.col(.{ .pad = .{ .px = 20 } }, &.{
                scope_auth.view(f, app, tab.scope_type, tab.scope_id, zigui.on(App, overlay.open_scope_auth)),
            })),
        });
    }
    if (!app.vars_ok) return recovery.desktop_view(f, app);
    ensure(app, tab.scope_type, tab.scope_id, tab.variant_id);
    if (app.vars_panel.focused == 0) commit(app);
    app.vars_panel.rev = app.vars_rev();

    return zigui.col(.{ .grow = 1, .bg = t.background, .on_click = zigui.on(App, blur), .click_ctx = app }, &.{
        header(f, app, tab),
        if (has_auth(tab)) section_tabs(f, app) else rule(t),
        zigui.scroll(&app.vars_panel.scroll, .{ .grow = 1 }, zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 24 } }, &.{
            values_section(f, app, tab),
            inherited_section(f, app, tab),
        })),
    });
}

const SectionPick = struct { app: *App, section: Section };

fn pick_section(p: *SectionPick) void {
    if (p.app.vars_panel.section == p.section) return;
    p.app.vars_panel.focused = 0;
    p.app.vars_panel.auth.focused = 0;
    scope_auth.commit(p.app);
    p.app.vars_panel.section = p.section;
}

// Variables | Auth, in the same pills as a request's sections.
fn section_tabs(f: *Frame, app: *App) *Node {
    const all = [_]Section{ .variables, .auth };
    var items: [all.len]sub_tabs.Item = undefined;
    for (all, 0..) |sec, i| {
        const p = f.arena.create(SectionPick) catch unreachable;
        p.* = .{ .app = app, .section = sec };
        items[i] = .{
            .label = if (sec == .variables) "Variables" else "Auth",
            .filled = sec == .auth and app.vars_panel.auth.kind.sets_own(),
            .active = app.vars_panel.section == sec,
            .on_click = zigui.on(SectionPick, pick_section),
            .ctx = p,
        };
    }
    return sub_tabs.view(f, f.arena.dupe(sub_tabs.Item, &items) catch &.{});
}

fn header(f: *Frame, app: *App, tab: model.Tab) *Node {
    const t = f.theme;
    // Variants are picked per collection or folder at send time; the workspace has none.
    const trigger = if (app.vars_panel.section == .variables and app.vars_ok and has_auth(tab)) variant_trigger(f, app) else zigui.col(.{}, &.{});
    return zigui.row(.{ .height = 56, .cross = .center, .pad = .{ .px = 20 }, .gap = .{ .px = 10 }, .justify = .space_between }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 10 } }, &.{
            zigui.icon(scope_icon(tab.scope_type), .{ .size = 16, .color = t.muted_foreground }),
            zigui.col(.{ .gap = .{ .px = 1 } }, &.{
                zigui.text(level_label(tab.scope_type), .{ .size = 15, .weight = .semi_bold }),
                if (tab.title.len > 0 and tab.scope_type != .workspace)
                    zigui.text(tab.title, .{ .size = 12, .muted = true })
                else
                    zigui.col(.{}, &.{}),
            }),
        }),
        trigger,
    });
}

fn variant_trigger(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = 32,
        .cross = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 12 },
        .radius = 6,
        .border = t.input,
        .border_width = 1,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
        .rect_out = &app.vars_variant_rect,
        .on_click = zigui.on(App, overlay.open_vars_variant),
        .click_ctx = app,
    }, &.{
        zigui.icon(.layers, .{ .size = 14, .color = t.primary }),
        zigui.text(variants.active_label(app), .{ .size = 13, .font_family = MONO }),
        zigui.icon(.chevron_down, .{ .size = 14, .color = t.muted_foreground }),
    });
}

fn scope_icon(s: model.Scope) zigui.Icon {
    return switch (s) {
        .collection => .folder_dot,
        .folder => .folder,
        else => .layers,
    };
}
fn level_label(s: model.Scope) []const u8 {
    return switch (s) {
        .workspace => "Workspace Variables",
        .collection => "Collection Settings",
        .folder => "Folder Settings",
        .environment => "Environment Level",
    };
}

fn values_section(f: *Frame, app: *App, tab: model.Tab) *Node {
    const variant = tab.variant_id.len > 0;
    var kids: std.ArrayList(*Node) = .empty;
    if (tab.scope_type == .workspace) {
        kids.append(f.arena, section_head(f, "Variables", "Every request in this workspace gets these, under any environment. An environment, collection or folder value for the same name wins.")) catch {};
        kids.append(f.arena, box(f, grid_body(f, app))) catch {};
        kids.append(f.arena, zigui.row(.{ .justify = .flex_end }, &.{add_button(f, app)})) catch {};
        return zigui.col(.{ .gap = .{ .px = 10 } }, kids.toOwnedSlice(f.arena) catch &.{});
    }
    kids.append(f.arena, section_head(f, if (variant) "Variant values" else "Default values", if (variant)
        "Apply when this variant is the active send-time pick. Falls through to defaults for keys not declared here."
    else
        "Apply when no variant is picked, or for keys an active variant does not declare.")) catch {};
    if (variant) kids.append(f.arena, env_binding(f, app, tab)) catch {};
    kids.append(f.arena, box(f, grid_body(f, app))) catch {};
    kids.append(f.arena, zigui.row(.{ .justify = .flex_end }, &.{add_button(f, app)})) catch {};
    return zigui.col(.{ .gap = .{ .px = 10 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

// Per-variant environment binding: the variant only resolves when one of its bound
// environments is the active one. Unbound = inert.
fn env_binding(f: *Frame, app: *App, tab: model.Tab) *Node {
    const t = f.theme;
    const v = find_variant(app, tab.variant_id);
    const unbound = if (v) |vv| vv.environment_ids.len == 0 else true;
    var checks: std.ArrayList(*Node) = .empty;
    for (app.var_store.environments.items) |env| {
        const bound = if (v) |vv| contains(vv.environment_ids, env.id) else false;
        checks.append(f.arena, env_check(f, app, env, bound)) catch {};
    }
    if (checks.items.len == 0) checks.append(f.arena, zigui.text("This workspace has no environments yet. Create one first.", .{ .size = 12, .muted = true })) catch {};
    return zigui.col(.{ .border = t.border, .border_width = 1, .radius = 8, .pad = .{ .px = 12 }, .gap = .{ .px = 8 } }, &.{
        zigui.row(.{ .cross = .center, .justify = .space_between }, &.{
            zigui.text("Environments", .{ .size = 12, .weight = .medium }),
            if (unbound) zigui.text("inert · bind an environment for this variant to resolve", .{ .size = 11, .color = t.destructive }) else zigui.col(.{}, &.{}),
        }),
        zigui.row(.{ .wrap = true, .gap = .{ .px = 14 }, .cross = .center }, checks.toOwnedSlice(f.arena) catch &.{}),
    });
}

const EnvRef = struct { app: *App, id: [ids.SAFE_MAX]u8 = undefined, len: usize = 0 };
fn env_check(f: *Frame, app: *App, env: model.Environment, bound: bool) *Node {
    const t = f.theme;
    const er = f.arena.create(EnvRef) catch return zigui.col(.{}, &.{});
    er.* = .{ .app = app };
    const n = @min(env.id.len, er.id.len);
    @memcpy(er.id[0..n], env.id[0..n]);
    er.len = n;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 6 }, .on_click = zigui.on(EnvRef, do_toggle_env), .click_ctx = er }, &.{
        zigui.row(.{ .width = 16, .height = 16, .cross = .center, .justify = .center, .radius = 4, .border = if (bound) null else t.input, .border_width = 1, .bg = if (bound) t.primary else null }, &.{
            if (bound) zigui.icon(.check, .{ .size = 11, .color = t.primary_foreground }) else zigui.col(.{}, &.{}),
        }),
        zigui.text(env.name, .{ .size = 13 }),
    });
}
fn do_toggle_env(er: *EnvRef) void {
    variants.toggle_env(er.app, er.id[0..er.len]);
}
fn contains(list: []const []const u8, id: []const u8) bool {
    for (list) |e| if (std.mem.eql(u8, e, id)) return true;
    return false;
}
fn find_variant(app: *App, id: []const u8) ?model.Variant {
    for (app.var_store.variants.items) |v| if (std.mem.eql(u8, v.id, id)) return v;
    return null;
}

fn grid_body(f: *Frame, app: *App) []const *Node {
    const s = &app.vars_panel;
    var rows: std.ArrayList(*Node) = .empty;
    if (s.row_count == 0) {
        const msg = if (s.loaded_type == .workspace)
            "No workspace variables yet. Use Add Variable to make one."
        else if (s.loaded_variant_len > 0)
            "No variables yet under this variant. Use Add Variable to make one."
        else
            "No variables yet under this scope default. Use Add Variable to make one.";
        rows.append(f.arena, zigui.row(.{ .height = 56, .cross = .center, .justify = .center }, &.{
            zigui.text(msg, .{ .size = 13, .muted = true }),
        })) catch {};
    } else {
        for (s.rows[0..s.row_count], 0..) |*r, i| rows.append(f.arena, row_view(f, app, r, i)) catch {};
    }
    return rows.toOwnedSlice(f.arena) catch &.{};
}

const RowRef = struct { app: *App, i: usize };

fn row_view(f: *Frame, app: *App, r: *Row, i: usize) *Node {
    const t = f.theme;
    const key_id = KEY_BASE + @as(u32, @intCast(i)) * 2;
    const val_id = key_id + 1;
    const sec_rr = f.arena.create(RowRef) catch unreachable;
    sec_rr.* = .{ .app = app, .i = i };
    const del_rr = f.arena.create(RowRef) catch unreachable;
    del_rr.* = .{ .app = app, .i = i };
    return zigui.row(.{ .height = ROW_H, .cross = .center, .gap = .{ .px = 8 } }, &.{
        if (r.key_overflow) too_long_cell(f, r) else cell(f, app, &r.key, key_id, "key"),
        if (r.val_overflow) too_long_cell(f, r) else value_cell(f, app, r, val_id, i),
        fixed(SEC_W, secret_toggle(f, r.secret, sec_rr)),
        fixed(TRASH_W, icon_btn(f, .trash, t.muted_foreground, zigui.on(RowRef, del_row), del_rr)),
    });
}

// The secret toggle: a lock, coloured (primary) when secret, dimmed when plain.
fn secret_toggle(f: *Frame, secret: bool, ctx: *RowRef) *Node {
    const t = f.theme;
    return zigui.row(.{
        .width = 22,
        .height = 22,
        .cross = .center,
        .justify = .center,
        .radius = 6,
        .hover_bg = zigui.mix(t.background, t.muted, 0.6),
        .on_click = zigui.on(RowRef, toggle_secret),
        .click_ctx = ctx,
    }, &.{
        zigui.icon(.lock, .{ .size = 13, .color = if (secret) t.primary else t.muted_foreground }),
    });
}

// A key or value longer than its field holds: shown as a note, never put in a field to edit.
fn too_long_cell(f: *Frame, r: *const Row) *Node {
    var buf: [64]u8 = undefined;
    const text = f.arena.dupe(u8, var_rows.too_long_text(&buf, r.stored_len)) catch "Too long to edit here";
    return zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{zigui.text(text, .{ .size = 12, .muted = true, .truncate = true })});
}

const ValCtx = struct { app: *App, id: u32, i: usize };
fn value_cell(f: *Frame, app: *App, r: *Row, val_id: u32, i: usize) *Node {
    if (!r.secret) return cell(f, app, &r.value, val_id, "value");
    const vc = f.arena.create(ValCtx) catch return zigui.col(.{ .grow = 1, .basis = 0 }, &.{});
    vc.* = .{ .app = app, .id = val_id, .i = i };
    return zigui.col(.{ .grow = 1, .basis = 0 }, &.{
        zigui.text_input(&r.value, .{
            .id = val_id,
            .size = .sm,
            .placeholder = "value",
            .focused = app.vars_panel.focused == val_id,
            .on_focus = zigui.on(ValCtx, val_focus),
            .ctx = vc,
            .font_family = MONO,
            .kind = .password,
            .reveal = r.revealed,
            .on_reveal_toggle = zigui.on(ValCtx, val_reveal),
        }),
    });
}
fn val_focus(vc: *ValCtx) void {
    vc.app.vars_panel.focused = vc.id;
}
fn val_reveal(vc: *ValCtx) void {
    vc.app.vars_panel.rows[vc.i].revealed = !vc.app.vars_panel.rows[vc.i].revealed;
}

const CellFocus = struct { app: *App, id: u32 };
fn focus_cell(cf: *CellFocus) void {
    cf.app.vars_panel.focused = cf.id;
}
fn cell(f: *Frame, app: *App, field: *zigui.TextField, id: u32, placeholder: []const u8) *Node {
    const cf = f.arena.create(CellFocus) catch return zigui.col(.{ .grow = 1, .basis = 0 }, &.{});
    cf.* = .{ .app = app, .id = id };
    return zigui.col(.{ .grow = 1, .basis = 0 }, &.{
        zigui.text_input(field, .{
            .id = id,
            .size = .sm,
            .placeholder = placeholder,
            .focused = app.vars_panel.focused == id,
            .on_focus = zigui.on(CellFocus, focus_cell),
            .ctx = cf,
            .font_family = MONO,
        }),
    });
}

fn add_button(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.row(.{
        .height = 30,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 12 },
        .radius = 6,
        .border = t.input,
        .border_width = 1,
        .hover_bg = zigui.mix(t.background, t.muted, 0.5),
        .on_click = zigui.on(App, add_variable),
        .click_ctx = app,
    }, &.{
        zigui.icon(.plus, .{ .size = 13, .color = t.foreground }),
        zigui.text("Add Variable", .{ .size = 13 }),
    });
}

fn inherited_section(f: *Frame, app: *App, tab: model.Tab) *Node {
    // The workspace is the bottom layer: the environment overrides it rather than passing down.
    if (tab.scope_type == .workspace) return zigui.col(.{}, &.{});
    const rows = inherited.compute(f.arena, app, tab.scope_type, tab.scope_id, tab.variant_id);
    if (rows.len == 0) return zigui.col(.{}, &.{});
    const label = std.fmt.allocPrint(f.arena, "Inherited ({d})", .{rows.len}) catch "Inherited";
    var kids: std.ArrayList(*Node) = .empty;
    for (rows) |r| kids.append(f.arena, inherited_row(f, app, r)) catch {};
    return zigui.col(.{ .gap = .{ .px = 10 } }, &.{
        section_head(f, label, "Keys resolved from parent scopes. Click \"Override Here\" to take a local copy you can edit."),
        dashed_box(f, kids.toOwnedSlice(f.arena) catch &.{}),
    });
}

// The inherited variable a row's "Override Here" copies, whole: its name and value live in the
// frame's arena, so no length is cut.
const OverrideRef = struct { app: *App, name: []const u8, value: []const u8, secret: bool };
fn inherited_row(f: *Frame, app: *App, r: inherited.Row) *Node {
    const t = f.theme;
    const display = if (r.is_secret) "(secret)" else if (r.value.len > 0) r.value else "-";
    const or_ = f.arena.create(OverrideRef) catch return zigui.col(.{}, &.{});
    or_.* = .{
        .app = app,
        .name = f.arena.dupe(u8, r.name) catch return zigui.col(.{}, &.{}),
        .value = f.arena.dupe(u8, r.value) catch return zigui.col(.{}, &.{}),
        .secret = r.is_secret,
    };
    return zigui.row(.{ .height = ROW_H, .cross = .center, .gap = .{ .px = 12 }, .pad = .{ .px = 4 } }, &.{
        fixed(16, if (r.is_secret) zigui.icon(.lock, .{ .size = 12, .color = t.muted_foreground }) else zigui.col(.{}, &.{})),
        zigui.row(.{ .width = 200, .cross = .center }, &.{
            zigui.text(r.name, .{ .size = 13, .font_family = MONO, .color = t.muted_foreground, .truncate = true }),
        }),
        zigui.row(.{ .grow = 1, .basis = 0, .cross = .center }, &.{
            zigui.text(display, .{ .size = 13, .font_family = MONO, .muted = true, .truncate = true }),
        }),
        zigui.text(r.source, .{ .size = 11, .muted = true }),
        zigui.row(.{ .height = 24, .cross = .center, .gap = .{ .px = 4 }, .pad = .{ .px = 8 }, .radius = 6, .hover_bg = zigui.mix(t.background, t.muted, 0.5), .on_click = zigui.on(OverrideRef, do_override), .click_ctx = or_ }, &.{
            zigui.icon(.arrow_down_to_line, .{ .size = 12, .color = t.muted_foreground }),
            zigui.text("Override Here", .{ .size = 12, .muted = true }),
        }),
    });
}

// Copy an inherited key into the current (scope, variant) as an editable local row.
fn do_override(or_: *OverrideRef) void {
    const app = or_.app;
    const s = &app.vars_panel;
    if (!app.vars_ok or !s.loaded) return;
    _ = app.var_store.add_var(s.loaded_type, s.loaded_scope(), s.loaded_variant_id(), or_.name, or_.value, or_.secret) catch {
        app.toast("Couldn't override", .destructive);
        return;
    };
    s.loaded = false; // force a reload so the new local row appears + it leaves inherited
}

fn section_head(f: *Frame, title: []const u8, hint: []const u8) *Node {
    _ = f;
    return zigui.row(.{ .cross = .flex_end, .justify = .space_between, .gap = .{ .px = 16 } }, &.{
        zigui.text(title, .{ .size = 13, .weight = .semi_bold }),
        zigui.row(.{ .grow = 1, .basis = 0, .justify = .flex_end }, &.{
            zigui.text(hint, .{ .size = 12, .muted = true, .truncate = true }),
        }),
    });
}

fn box(f: *Frame, children: []const *Node) *Node {
    const t = f.theme;
    return zigui.col(.{ .border = t.border, .border_width = 1, .radius = 8, .pad = .{ .px = 10 }, .gap = .{ .px = 2 } }, children);
}
fn dashed_box(f: *Frame, children: []const *Node) *Node {
    const t = f.theme;
    return zigui.col(.{ .border = t.border, .border_width = 1, .border_dash = .{ 5, 4 }, .radius = 8, .pad = .{ .px = 10 }, .gap = .{ .px = 2 } }, children);
}

fn icon_btn(f: *Frame, ic: zigui.Icon, col: zigui.Rgba, cb: zigui.ClickFn, ctx: *RowRef) *Node {
    const t = f.theme;
    return zigui.row(.{
        .width = 26,
        .height = 26,
        .cross = .center,
        .justify = .center,
        .radius = 6,
        .hover_bg = zigui.mix(t.background, t.muted, 0.6),
        .on_click = cb,
        .click_ctx = ctx,
    }, &.{zigui.icon(ic, .{ .size = 14, .color = col })});
}

fn fixed(w: f32, child: *Node) *Node {
    return zigui.row(.{ .width = w, .cross = .center, .justify = .center }, &.{child});
}
fn rule(t: *const zigui.Theme) *Node {
    return zigui.col(.{ .height = 1, .bg = t.border }, &.{});
}

fn ensure(app: *App, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8) void {
    const s = &app.vars_panel;
    const same_scope = s.loaded and s.loaded_type == scope_type and std.mem.eql(u8, s.loaded_scope(), scope_id) and std.mem.eql(u8, s.loaded_variant_id(), variant_id);
    const rev = app.vars_rev();
    if (same_scope and s.rev == rev) return;
    // Another workspace's store: no edit goes into it, as its ids may name other variables.
    // The same workspace's, changed or opened again by a sync (which keeps ids): read it again,
    // keeping what the person is editing.
    const replaced = s.file != app.var_store.file_id();
    if (same_scope and !replaced) {
        const got = var_rows.refresh(&s.rows, s.row_count, app.var_store.variables.items, scope_of(s), &s.focused, KEY_BASE);
        s.row_count = got.n;
        if (got.lost != null) {
            var buf: [128]u8 = undefined;
            app.toast(var_rows.lost_text(&buf, got), .default);
        }
        s.rev = rev;
        return;
    }
    if (s.loaded and !replaced) {
        commit(app);
        prune_empty(app);
    }
    load(app, scope_type, scope_id, variant_id);
}

fn scope_of(s: *const State) var_rows.Scope {
    return .{ .scope_type = s.loaded_type, .scope_id = s.loaded_scope(), .variant_id = s.loaded_variant_id() };
}

fn load(app: *App, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8) void {
    const s = &app.vars_panel;
    s.loaded = true;
    s.loaded_type = scope_type;
    const n = @min(scope_id.len, s.loaded_id.len);
    @memcpy(s.loaded_id[0..n], scope_id[0..n]);
    s.loaded_id_len = n;
    const m = @min(variant_id.len, s.loaded_variant.len);
    @memcpy(s.loaded_variant[0..m], variant_id[0..m]);
    s.loaded_variant_len = m;
    s.row_count = var_rows.load(&s.rows, app.var_store.variables.items, scope_of(s));
    s.rev = app.vars_rev();
    s.file = app.var_store.file_id();
    s.focused = 0;
}

// A cell by its variable, as a sync can move the row while the cell is without the keyboard.
pub const Cell = struct {
    id: [ids.SAFE_MAX]u8 = undefined,
    id_len: usize,
    col: u32, // 0 the name, 1 the value

    pub fn of(id: []const u8, col: u32) Cell {
        std.debug.assert(id.len <= ids.SAFE_MAX and col < 2);
        var c: Cell = .{ .id_len = id.len, .col = col };
        @memcpy(c.id[0..id.len], id);
        return c;
    }
    pub fn var_id(self: *const Cell) []const u8 {
        return self.id[0..self.id_len];
    }
};

pub fn focused_cell(app: *const App) ?Cell {
    const s = &app.vars_panel;
    if (s.focused < KEY_BASE) return null;
    const at = s.focused - KEY_BASE;
    if (at / 2 >= s.row_count) return null;
    return .of(s.rows[at / 2].var_id(), at % 2);
}

// The cell's field id, or null when its variable is gone.
pub fn focus_again(app: *App, c: Cell) ?u32 {
    const s = &app.vars_panel;
    for (s.rows[0..s.row_count], 0..) |*r, i| {
        if (!std.mem.eql(u8, r.var_id(), c.var_id())) continue;
        s.focused = KEY_BASE + @as(u32, @intCast(i)) * 2 + c.col;
        return s.focused;
    }
    return null;
}

fn commit(app: *App) void {
    const s = &app.vars_panel;
    var_rows.commit(app.var_store, s.rows[0..s.row_count]);
}

fn prune_empty(app: *App) void {
    const s = &app.vars_panel;
    var again = true;
    while (again) {
        again = false;
        for (app.var_store.variables.items) |v| {
            if (v.scope_type == s.loaded_type and std.mem.eql(u8, v.scope_id, s.loaded_scope()) and std.mem.eql(u8, v.variant_id, s.loaded_variant_id()) and v.key.len == 0) {
                _ = app.var_store.remove_var(v.id) catch {};
                again = true;
                break;
            }
        }
    }
}

fn add_variable(app: *App) void {
    const s = &app.vars_panel;
    if (s.row_count >= MAX_ROWS) return;
    const id = app.var_store.add_var(s.loaded_type, s.loaded_scope(), s.loaded_variant_id(), "", "", false) catch {
        app.toast("Couldn't add variable", .destructive);
        return;
    };
    var_rows.read(&s.rows[s.row_count], .{ .id = id, .scope_type = s.loaded_type, .scope_id = s.loaded_scope(), .variant_id = s.loaded_variant_id(), .key = "", .value = "" });
    s.row_count += 1;
    s.focused = KEY_BASE + @as(u32, @intCast(s.row_count - 1)) * 2;
}

fn toggle_secret(rr: *RowRef) void {
    const r = &rr.app.vars_panel.rows[rr.i];
    r.secret = !r.secret;
    var_rows.persist(rr.app.var_store, r);
}
fn del_row(rr: *RowRef) void {
    const s = &rr.app.vars_panel;
    if (rr.i >= s.row_count) return;
    _ = rr.app.var_store.remove_var(s.rows[rr.i].var_id()) catch {};
    var j = rr.i;
    while (j + 1 < s.row_count) : (j += 1) s.rows[j] = s.rows[j + 1];
    s.row_count -= 1;
    s.focused = 0;
}
fn blur(app: *App) void {
    app.vars_panel.focused = 0;
    if (app.vars_panel.auth.focused != 0) scope_auth.blur(app);
}

fn set_field(field: *zigui.TextField, text: []const u8) void {
    field.set(text[0..@min(text.len, field.buf.len)]);
}
