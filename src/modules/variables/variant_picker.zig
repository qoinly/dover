const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const modal = @import("../../core/widget/modal.zig");
const fonts = @import("../../core/theme/fonts.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const platform = @import("../../mobile/platform.zig");
const VarStore = @import("../../store/VarStore.zig");
const lock_store = @import("../../store/variant_lock_store.zig");
const export_mod = @import("../collections/export/export.zig");

// The send-time variant picker: Send opens it when a request's collection (or its deepest
// folder with variants) has more than one variant that fits the environment and no pick is
// remembered. A remembered pick (the lock) drives the URL-bar badge and skips the prompt.

// Touch shows the picker as the platform's form sheet (a list per scope, a Remember switch)
// instead of the desktop's card grid with its keyboard hints.
const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const is_cupertino = builtin.os.tag == .ios;

const MAX_CAND = 4; // a collection + its folders in the chain (only the deepest folder counts)
const CARD_H: f32 = 76;

pub const State = struct {
    open: bool = false,
    send_after: bool = false, // confirm fires the send (true) vs only re-saves the lock (badge edit)
    remember: bool = false,
    step: usize = 0,
    cand_count: usize = 0,
    rid_buf: [256]u8 = undefined,
    rid_len: usize = 0,
    coll_buf: [128]u8 = undefined,
    coll_len: usize = 0,
    // Chosen variant id per candidate index (stable compute order); "" = defaults.
    sel_buf: [MAX_CAND][64]u8 = undefined,
    sel_len: [MAX_CAND]usize = @splat(0),
    // The confirmed picks handed to the next send. send.land_picked drains `fire` once the
    // frame's tabs resolve.
    fire: bool = false,
    pending: [MAX_CAND]Pending = @splat(.{}),
    pending_count: usize = 0,
    // Touch: the sheet, its list's scroll and Remember switch; `closing` keeps the sheet's
    // last step on screen while it leaves (a remembered pick would drop it from the list).
    sheet: zigui.adaptive.SheetState = .{},
    scroll: zigui.ScrollState = .{},
    remember_switch: zigui.adaptive.SwitchState = .{},
    closing: bool = false,
    // A send confirmed here, for the phone shell to open its Response screen: a flag of its
    // own, so the shell need not know when App.tick drains `fire`.
    sent: bool = false,

    fn rid(self: *const State) []const u8 {
        return self.rid_buf[0..self.rid_len];
    }
    fn coll(self: *const State) []const u8 {
        return self.coll_buf[0..self.coll_len];
    }
    fn sel(self: *const State, i: usize) []const u8 {
        return self.sel_buf[i][0..self.sel_len[i]];
    }
    fn set_sel(self: *State, i: usize, v: []const u8) void {
        if (i >= MAX_CAND) return;
        const n = @min(v.len, self.sel_buf[i].len);
        @memcpy(self.sel_buf[i][0..n], v[0..n]);
        self.sel_len[i] = n;
    }
};

const Pending = struct {
    scope_type: model.Scope = .collection,
    scope: [128]u8 = undefined,
    scope_len: usize = 0,
    variant: [64]u8 = undefined,
    variant_len: usize = 0,
};

// A scope that needs a pick (built fresh each frame from the store).
pub const Opt = struct { id: []const u8, name: []const u8 };
pub const Cand = struct {
    scope_type: model.Scope,
    scope_id: []const u8,
    label: []const u8, // "Collection · Name" / "Folder · Name"
    opts: []const Opt,
};

// The scopes in `place` that need a pick: the deepest folder with variants, then the
// collection, each with at least two variants that fit the environment. With `respect_lock`
// a scope a remembered pick satisfies is dropped (the send path); the badge edit shows all.
pub fn compute(app: *App, a: std.mem.Allocator, place: []const VarStore.ScopeRef, respect_lock: bool) []const Cand {
    if (!app.vars_ok) return &.{};
    const env = app.var_store.active_environment;
    if (env.len == 0) return &.{}; // no env -> no eligible variant -> nothing to pick
    const coll = collection_id(place);
    var out: std.ArrayListUnmanaged(Cand) = .empty;
    // place is outermost-first, so the last folder with variants is the deepest.
    var deepest: ?VarStore.ScopeRef = null;
    for (place) |ref| if (ref.scope_type == .folder and eligible_count(app, ref, env) >= 1) {
        deepest = ref;
    };
    if (deepest) |ref| {
        if (!(respect_lock and lock_satisfies(app, coll, ref.scope_id)))
            if (build_cand(app, a, ref, env)) |c| out.append(a, c) catch {};
    }
    for (place) |ref| {
        if (ref.scope_type != .collection) continue;
        if (respect_lock and lock_satisfies(app, coll, ref.scope_id)) continue;
        if (build_cand(app, a, ref, env)) |c| out.append(a, c) catch {};
    }
    return out.toOwnedSlice(a) catch &.{};
}

// A scope is satisfied when its remembered pick is defaults ("") or still names an
// existing variant. A lock pointing at a deleted variant re-prompts.
fn lock_satisfies(app: *App, coll: []const u8, scope_id: []const u8) bool {
    if (coll.len == 0) return false;
    const vid = app.variant_locks.get(coll, scope_id) orelse return false;
    if (vid.len == 0) return true;
    for (app.var_store.variants.items) |vt| if (std.mem.eql(u8, vt.id, vid)) return true;
    return false;
}

fn build_cand(app: *App, a: std.mem.Allocator, ref: VarStore.ScopeRef, env: []const u8) ?Cand {
    var opts: std.ArrayListUnmanaged(Opt) = .empty;
    for (app.var_store.variants.items) |vt| {
        if (vt.scope_type != ref.scope_type or !std.mem.eql(u8, vt.scope_id, ref.scope_id)) continue;
        if (!env_bound(vt, env)) continue;
        opts.append(a, .{ .id = vt.id, .name = vt.name }) catch {};
    }
    if (opts.items.len < 2) return null; // 0 or 1 resolves on its own, no prompt
    return .{
        .scope_type = ref.scope_type,
        .scope_id = ref.scope_id,
        .label = scope_label(app, a, ref),
        .opts = opts.toOwnedSlice(a) catch &.{},
    };
}

fn eligible_count(app: *App, ref: VarStore.ScopeRef, env: []const u8) usize {
    var n: usize = 0;
    for (app.var_store.variants.items) |vt| {
        if (vt.scope_type != ref.scope_type or !std.mem.eql(u8, vt.scope_id, ref.scope_id)) continue;
        if (env_bound(vt, env)) n += 1;
    }
    return n;
}

fn env_bound(vt: model.Variant, env: []const u8) bool {
    for (vt.environment_ids) |eid| if (std.mem.eql(u8, eid, env)) return true;
    return false;
}

fn scope_label(app: *App, a: std.mem.Allocator, ref: VarStore.ScopeRef) []const u8 {
    const kind = if (ref.scope_type == .folder) "Folder" else "Collection";
    const name = export_mod.node_name(app.workspace, ref.scope_id) orelse "";
    if (name.len == 0) return kind;
    return std.fmt.allocPrint(a, "{s} \u{00B7} {s}", .{ kind, name }) catch kind;
}

pub fn collection_id(place: []const VarStore.ScopeRef) []const u8 {
    for (place) |ref| if (ref.scope_type == .collection) return ref.scope_id;
    return "";
}

// The remembered lock's picks for `place` under `coll`, into `buf`.
fn lock_picks(app: *App, place: []const VarStore.ScopeRef, coll: []const u8, buf: []VarStore.Pick) []const VarStore.Pick {
    var n: usize = 0;
    for (place) |ref| {
        if (n >= buf.len) break;
        if (app.variant_locks.get(coll, ref.scope_id)) |vid| {
            buf[n] = .{ .scope_type = ref.scope_type, .scope_id = ref.scope_id, .variant_id = vid };
            n += 1;
        }
    }
    return buf[0..n];
}

// The picks a send of the request at `place` would use from the remembered locks, copied into `a`
// so a collection run's worker can hold them while the locks change under the UI.
pub fn run_picks(app: *App, a: std.mem.Allocator, place: []const VarStore.ScopeRef) []const VarStore.Pick {
    const coll = collection_id(place);
    if (coll.len == 0) return &.{};
    var buf: [16]VarStore.Pick = undefined;
    const got = lock_picks(app, place, coll, &buf);
    const out = a.alloc(VarStore.Pick, got.len) catch return &.{};
    var n: usize = 0;
    for (got) |p| {
        // Out of memory drops the pick (the environment decides) rather than pinning to defaults.
        const scope_id = a.dupe(u8, p.scope_id) catch continue;
        const variant_id = a.dupe(u8, p.variant_id) catch continue;
        out[n] = .{ .scope_type = p.scope_type, .scope_id = scope_id, .variant_id = variant_id };
        n += 1;
    }
    std.debug.assert(n <= buf.len);
    return out[0..n];
}

// Display-time picks for the active request (drives {{var}} resolution in the URL
// bar / hover so they reflect the locked variant). Empty when not on a request tab.
pub fn frame_picks(f: *Frame, app: *App, buf: []VarStore.Pick) []const VarStore.Pick {
    if (!app.vars_ok) return &.{};
    const rid = active_request_id(app) orelse return &.{};
    const place = app.store.place_of(f.arena, rid) catch return &.{};
    const coll = collection_id(place);
    if (coll.len == 0) return &.{};
    return lock_picks(app, place, coll, buf);
}

// Send-time picks: the remembered lock, with the just-confirmed picker choice for
// this request (if any) overlaid on top. So a send disambiguates the prompted scope
// while still applying the scopes already remembered.
pub fn send_picks(app: *App, rid: []const u8, place: []const VarStore.ScopeRef, buf: []VarStore.Pick) []const VarStore.Pick {
    const coll = collection_id(place);
    var n = if (coll.len > 0) lock_picks(app, place, coll, buf).len else 0;
    const st = &app.variant_picker;
    if (st.pending_count > 0 and std.mem.eql(u8, st.rid(), rid)) {
        for (st.pending[0..st.pending_count]) |*p| {
            const scope = p.scope[0..p.scope_len];
            const variant = p.variant[0..p.variant_len];
            var hit = false;
            for (buf[0..n]) |*b| if (b.scope_type == p.scope_type and std.mem.eql(u8, b.scope_id, scope)) {
                b.variant_id = variant; // overlay onto an already-locked scope
                hit = true;
                break;
            };
            if (!hit and n < buf.len) {
                buf[n] = .{ .scope_type = p.scope_type, .scope_id = scope, .variant_id = variant };
                n += 1;
            }
        }
        st.pending_count = 0; // one-shot: consumed by this send
    }
    return buf[0..n];
}

// Open before a send (called by send.begin_send when there are candidates). Seeds
// every scope to its defaults; a confirm can remember and/or fire the send.
pub fn open_for_send(app: *App, rid: []const u8, coll: []const u8, cand_count: usize) void {
    const st = &app.variant_picker;
    reset(st);
    set_buf(&st.rid_buf, &st.rid_len, rid);
    set_buf(&st.coll_buf, &st.coll_len, coll);
    st.cand_count = cand_count;
    st.send_after = true;
    st.remember = false;
    st.open = true;
}

// Open from the URL-bar badge to change the remembered pick (no send). Seeds each
// scope from its current lock so the modal shows what is remembered.
pub fn open_for_edit(app: *App) void {
    const rid = active_request_id(app) orelse return;
    var scratch = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const place = app.store.place_of(a, rid) catch return;
    const coll = collection_id(place);
    if (coll.len == 0) return;
    const cands = compute(app, a, place, false); // edit: every choice, seeded from the lock
    if (cands.len == 0) return;
    const st = &app.variant_picker;
    reset(st);
    set_buf(&st.rid_buf, &st.rid_len, rid);
    set_buf(&st.coll_buf, &st.coll_len, coll);
    st.cand_count = cands.len;
    st.send_after = false;
    st.remember = true; // editing the lock: default to keeping the choice
    for (cands, 0..) |c, i| st.set_sel(i, app.variant_locks.get(coll, c.scope_id) orelse "");
    st.open = true;
}

fn reset(st: *State) void {
    st.sent = false;
    st.remember_switch = .{}; // a fresh sheet's switch starts at its value, not sliding to it
    st.sheet = .{};
    st.scroll = .{};
    st.closing = false;
    st.step = 0;
    st.pending_count = 0;
    st.fire = false;
    for (0..MAX_CAND) |i| st.sel_len[i] = 0;
}

pub fn close(app: *App) void {
    app.variant_picker.open = false;
}

fn cancel(app: *App) void {
    finish(app); // Send is abandoned (send_after path fires nothing)
}

// Desktop closes at once; a touch sheet slides away first and closes in sheet_gone.
fn finish(app: *App) void {
    if (!is_mobile) return close(app);
    app.variant_picker.closing = true;
    zigui.adaptive.sheet_dismiss(&app.variant_picker.sheet);
}

fn sheet_gone(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.variant_picker.closing = false;
    close(app);
}

fn toggle_remember(app: *App) void {
    app.variant_picker.remember = !app.variant_picker.remember;
}

// The URL-bar badge's close button: forget this collection's remembered picks (next Send asks again).
pub fn unlock(app: *App) void {
    const rid = active_request_id(app) orelse return;
    var scratch = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer scratch.deinit();
    const place = app.store.place_of(scratch.allocator(), rid) catch return;
    const coll = collection_id(place);
    if (coll.len > 0) app.variant_locks.clear(coll);
}

fn current_cands(app: *App, a: std.mem.Allocator) []const Cand {
    const place = app.store.place_of(a, app.variant_picker.rid()) catch return &.{};
    // Send mode respects the lock (drops satisfied scopes); edit mode shows them all. A
    // sheet closing on a remembered pick keeps every scope, so the new lock does not empty it.
    const st = &app.variant_picker;
    return compute(app, a, place, st.send_after and !(st.closing and st.remember));
}

fn advance(app: *App) void {
    var scratch = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer scratch.deinit();
    const cands = current_cands(app, scratch.allocator());
    const st = &app.variant_picker;
    if (cands.len == 0) return close(app);
    if (st.step + 1 < cands.len) {
        st.step += 1;
        return;
    }
    confirm(app, cands);
}

fn back(app: *App) void {
    const st = &app.variant_picker;
    if (st.step > 0) st.step -= 1;
}

fn confirm(app: *App, cands: []const Cand) void {
    const st = &app.variant_picker;
    if (st.remember and st.coll_len > 0) {
        var lp: [MAX_CAND]lock_store.Pick = undefined;
        var n: usize = 0;
        for (cands, 0..) |c, i| {
            if (n >= lp.len) break;
            lp[n] = .{ .scope = c.scope_id, .variant = st.sel(i) };
            n += 1;
        }
        app.variant_locks.set(st.coll(), lp[0..n]);
    }
    if (st.send_after) {
        st.pending_count = 0;
        for (cands, 0..) |c, i| {
            if (st.pending_count >= st.pending.len) break;
            const p = &st.pending[st.pending_count];
            p.scope_type = c.scope_type;
            set_buf(&p.scope, &p.scope_len, c.scope_id);
            set_buf(&p.variant, &p.variant_len, st.sel(i));
            st.pending_count += 1;
        }
        st.fire = true; // send.land_picked dispatches it next frame
        st.sent = true;
    }
    finish(app);
}

fn handle_keys(f: *Frame, app: *App, cands: []const Cand) void {
    const st = &app.variant_picker;
    const step = @min(st.step, cands.len - 1);
    const opts = cands[step].opts;
    for (zigui.key_presses()) |ev| {
        switch (ev.code) {
            .escape => cancel(app),
            .enter => advance(app),
            .char => {
                if (ev.mods.cmd) continue;
                if (ev.ch == '0') {
                    st.set_sel(step, ""); // defaults
                    advance(app);
                } else if (ev.ch >= '1' and ev.ch <= '9') {
                    const idx: usize = ev.ch - '1';
                    if (idx < opts.len) {
                        st.set_sel(step, opts[idx].id);
                        advance(app);
                    }
                }
            },
            else => {},
        }
    }
    _ = f;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    const st = &app.variant_picker;
    if (!st.open) return null;
    const cands = current_cands(app, f.arena);
    if (cands.len == 0) {
        close(app);
        return null;
    }
    handle_keys(f, app, cands); // a hardware keyboard on a tablet picks with keys too
    const step = @min(st.step, cands.len - 1);
    const cand = cands[step];
    const last = step + 1 >= cands.len;
    if (is_mobile) return sheet_view(f, app, cand, step, cands.len);

    return modal.centered(f, .{ .width = 640, .on_dismiss = zigui.on(App, cancel), .ctx = app, .escape = false }, &.{
        zigui.col(.{ .pad = .{ .px = 24 }, .gap = .{ .px = 14 } }, &.{
            header(f, app, cands.len),
            zigui.text(cand.label, .{ .size = 13, .weight = .medium, .color = f.theme.muted_foreground }),
            zigui.text(
                "Variants are switchable variable sets within one environment. Use them for things the environment dropdown doesn't cover, like a per-region API host or a per-tenant key. Pick one for this request, or pick Defaults for no overrides.",
                .{ .size = 13, .muted = true },
            ),
            grid(f, app, cand, step),
            tip(),
            footer(f, app, step, last),
        }),
    });
}

fn header(f: *Frame, app: *App, total: usize) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.icon(.layers, .{ .size = 17, .color = color_maps.variant(t) })) catch {};
    kids.append(f.arena, zigui.text("Pick variant", .{ .size = 16, .weight = .semi_bold })) catch {};
    if (total > 1) {
        const s = std.fmt.allocPrint(f.arena, "\u{00B7} Step {d} of {d}", .{ app.variant_picker.step + 1, total }) catch "";
        kids.append(f.arena, zigui.text(s, .{ .size = 13, .muted = true })) catch {};
    }
    kids.append(f.arena, zigui.row(.{ .grow = 1 }, &.{})) catch {};
    kids.append(f.arena, zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Cancel", .on_click = zigui.on(App, cancel) })) catch {};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn grid(f: *Frame, app: *App, cand: Cand, step: usize) *Node {
    var cards: std.ArrayList(*Node) = .empty;
    for (cand.opts, 0..) |opt, i| {
        const selected = std.mem.eql(u8, app.variant_picker.sel(step), opt.id);
        cards.append(f.arena, card(f, app, opt.name, opt.id, i + 1, selected)) catch {};
    }
    // The defaults card: no overrides. Selected when the pick is empty.
    const def_sel = app.variant_picker.sel(step).len == 0;
    cards.append(f.arena, defaults_card(f, app, def_sel)) catch {};
    return zigui.row(.{ .wrap = true, .gap = .{ .px = 10 } }, cards.toOwnedSlice(f.arena) catch &.{});
}

const Choice = struct { app: *App, variant: []const u8 };

fn on_card(ctx: ?*anyopaque) void {
    const c: *Choice = @ptrCast(@alignCast(ctx orelse return));
    c.app.variant_picker.set_sel(c.app.variant_picker.step, c.variant);
}

fn card(f: *Frame, app: *App, name: []const u8, id: []const u8, number: usize, selected: bool) *Node {
    const t = f.theme;
    const accent = color_maps.variant(t);
    const ch = f.arena.create(Choice) catch unreachable;
    ch.* = .{ .app = app, .variant = id };
    return zigui.col(.{
        .on_click = on_card,
        .click_ctx = ch,
        .border = if (selected) accent else t.border,
        .border_width = 1,
        .radius = 8,
        .pad = .{ .px = 14 },
        .height = CARD_H,
        .grow = 1,
        .basis = @as(?f32, 0),
        .min_width = @as(?f32, 176),
        .bg = if (selected) zigui.mix(t.card, accent, 0.10) else null,
        .hover_bg = if (selected) null else t.accent,
    }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
            zigui.col(.{ .grow = 1 }, &.{zigui.text(name, .{ .size = 14, .weight = .semi_bold, .truncate = true })}),
            if (selected) zigui.icon(.check, .{ .size = 15, .color = accent }) else zigui.col(.{}, &.{}),
        }),
        zigui.row(.{ .grow = 1 }, &.{}),
        number_badge(f, number),
    });
}

fn defaults_card(f: *Frame, app: *App, selected: bool) *Node {
    const t = f.theme;
    const accent = color_maps.variant(t);
    const ch = f.arena.create(Choice) catch unreachable;
    ch.* = .{ .app = app, .variant = "" };
    return zigui.col(.{
        .on_click = on_card,
        .click_ctx = ch,
        .border = if (selected) accent else t.border,
        .border_width = 1,
        .radius = 8,
        .pad = .{ .px = 14 },
        .height = CARD_H,
        .grow = 1,
        .basis = @as(?f32, 0),
        .min_width = @as(?f32, 176),
        .bg = if (selected) zigui.mix(t.card, accent, 0.10) else null,
        .hover_bg = if (selected) null else t.accent,
    }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, &.{
            zigui.col(.{ .grow = 1 }, &.{zigui.text("Defaults", .{ .size = 14, .weight = .semi_bold, .truncate = true })}),
            if (selected) zigui.icon(.check, .{ .size = 15, .color = accent }) else zigui.col(.{}, &.{}),
        }),
        zigui.row(.{ .grow = 1 }, &.{}),
        zigui.text("Scope base values", .{ .size = 12, .muted = true }),
    });
}

fn number_badge(f: *Frame, number: usize) *Node {
    const t = f.theme;
    if (number > 9) return zigui.col(.{ .height = 18 }, &.{}); // only 1-9 are keyboard-pickable
    const s = std.fmt.allocPrint(f.arena, "{d}", .{number}) catch "";
    const pill = zigui.row(.{ .bg = t.muted, .radius = 4, .height = 18, .cross = .center }, &.{
        zigui.col(.{ .width = 6 }, &.{}),
        zigui.text(s, .{ .size = 11, .font_family = fonts.mono, .color = t.muted_foreground }),
        zigui.col(.{ .width = 6 }, &.{}),
    });
    // Left-align in a full-width wrapper so the pill hugs the number instead of
    // stretching its fill across the whole card (col children stretch cross-axis).
    return zigui.row(.{}, &.{pill});
}

fn tip() *Node {
    return zigui.text("Tip: press 1-9 to pick \u{00B7} 0 for defaults \u{00B7} Enter confirms", .{ .size = 12, .muted = true });
}

fn footer(f: *Frame, app: *App, step: usize, last: bool) *Node {
    const st = &app.variant_picker;
    const primary_label = if (!last) "Next" else if (st.send_after) "Send" else "Save";
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, remember_check(f, app)) catch {};
    kids.append(f.arena, zigui.row(.{ .grow = 1 }, &.{})) catch {};
    kids.append(f.arena, zigui.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, cancel) })) catch {};
    if (step > 0) kids.append(f.arena, zigui.button("Back", .{ .variant = .ghost, .size = .sm, .on_click = zigui.on(App, back) })) catch {};
    kids.append(f.arena, zigui.button(primary_label, .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, advance) })) catch {};
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 8 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn remember_check(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const on = app.variant_picker.remember;
    const box = zigui.row(.{
        .width = 16,
        .height = 16,
        .radius = 4,
        .cross = .center,
        .justify = .center,
        .border = if (on) t.primary else t.border,
        .border_width = 1,
        .bg = if (on) t.primary else null,
    }, &.{if (on) zigui.icon(.check, .{ .size = 12, .color = t.primary_foreground }) else zigui.col(.{}, &.{})});
    return zigui.row(.{
        .cross = .center,
        .gap = .{ .px = 8 },
        .on_click = zigui.on(App, toggle_remember),
        .click_ctx = app,
    }, &.{
        box,
        zigui.text("Remember for this collection", .{ .size = 13 }),
    });
}

fn sheet_view(f: *Frame, app: *App, cand: Cand, step: usize, total: usize) *Node {
    const st = &app.variant_picker;
    const last = step + 1 >= total;
    const list = zigui.scroll(&st.scroll, .{}, sheet_body(f, app, cand, step));
    list.style.max_height = .{ .px = zigui.adaptive.sheet_room(f) - 140 };
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, if (is_cupertino) sheet_bar(f, app, step, total, last) else sheet_title(f, step, total)) catch {};
    kids.append(f.arena, list) catch {};
    if (!is_cupertino) kids.append(f.arena, sheet_actions(app, step, last)) catch {};
    return zigui.adaptive.sheet(f, .{
        .state = &st.sheet,
        .content = zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{}),
        .on_dismiss = sheet_gone,
        .ctx = app,
    });
}

fn primary_text(st: *const State, last: bool) []const u8 {
    if (!last) return "Next";
    return if (st.send_after) "Send" else "Save";
}

// iOS: a form sheet's bar: Cancel (Back past the first step), the title, the action.
fn sheet_bar(f: *Frame, app: *App, step: usize, total: usize, last: bool) *Node {
    const t = f.theme;
    const st = &app.variant_picker;
    const leading = if (step > 0) bar_button(f, app, "Back", false, zigui.on(App, back)) else bar_button(f, app, "Cancel", false, zigui.on(App, cancel));
    var title: std.ArrayList(*Node) = .empty;
    title.append(f.arena, zigui.text("Pick Variant", .{ .size = 17, .weight = .semi_bold, .color = t.foreground })) catch {};
    if (total > 1) title.append(f.arena, zigui.text(step_text(f, step, total), .{ .size = 12, .muted = true })) catch {};
    return zigui.row(.{ .height = 56, .cross = .center, .pad = .{ .px = 8 } }, &.{
        zigui.row(.{ .grow = 1, .basis = @as(?f32, 0) }, &.{leading}),
        zigui.col(.{ .cross = .center }, title.toOwnedSlice(f.arena) catch &.{}),
        zigui.row(.{ .grow = 1, .basis = @as(?f32, 0), .justify = .flex_end }, &.{
            bar_button(f, app, primary_text(st, last), true, zigui.on(App, advance)),
        }),
    });
}

fn bar_button(f: *Frame, app: *App, label: []const u8, bold: bool, on: zigui.ClickFn) *Node {
    const t = f.theme;
    return zigui.row(.{ .pad = .{ .px = 12 }, .height = 44, .cross = .center, .on_click = on, .click_ctx = app }, &.{
        zigui.text(label, .{ .size = 17, .weight = if (bold) .semi_bold else .normal, .color = t.primary }),
    });
}

fn step_text(f: *Frame, step: usize, total: usize) []const u8 {
    return std.fmt.allocPrint(f.arena, "Step {d} of {d}", .{ step + 1, total }) catch "";
}

// Android: a bottom sheet's title, then its actions at the foot.
fn sheet_title(f: *Frame, step: usize, total: usize) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.text("Pick variant", .{ .size = 22, .color = t.foreground })) catch {};
    if (total > 1) kids.append(f.arena, zigui.text(step_text(f, step, total), .{ .size = 14, .muted = true })) catch {};
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn sheet_actions(app: *App, step: usize, last: bool) *Node {
    const st = &app.variant_picker;
    const back_or_cancel = if (step > 0)
        zigui.adaptive.button(.{ .label = "Back", .style = .plain, .on_click = zigui.on(App, back) })
    else
        zigui.adaptive.button(.{ .label = "Cancel", .style = .plain, .on_click = zigui.on(App, cancel) });
    return zigui.row(.{ .justify = .flex_end, .gap = .{ .px = 8 }, .pad = .{ .px = 16 } }, &.{
        back_or_cancel,
        zigui.adaptive.button(.{ .label = primary_text(st, last), .on_click = zigui.on(App, advance) }),
    });
}

// The scope's variants as a single-choice list (Defaults last), then the Remember switch.
fn sheet_body(f: *Frame, app: *App, cand: Cand, step: usize) *Node {
    const st = &app.variant_picker;
    var tiles: std.ArrayList(*Node) = .empty;
    for (cand.opts) |opt| {
        const picked = std.mem.eql(u8, st.sel(step), opt.id);
        tiles.append(f.arena, option_tile(f, app, opt.name, "", opt.id, picked)) catch {};
    }
    tiles.append(f.arena, option_tile(f, app, "Defaults", "Scope base values", "", st.sel(step).len == 0)) catch {};
    const remember = zigui.adaptive.list_tile(.{
        .title = "Remember for this collection",
        .subtitle = "Later sends use this pick without asking.",
        .switch_state = &st.remember_switch,
        .switch_on = st.remember,
        .on_click = zigui.on(App, toggle_remember),
        .ctx = app,
    });
    return zigui.col(.{}, &.{
        zigui.adaptive.list_section(.{ .header = cand.label, .first = true, .divider_inset = 20 }, tiles.toOwnedSlice(f.arena) catch &.{}),
        zigui.adaptive.list_section(.{ .divider_inset = 20 }, &.{remember}),
        zigui.col(.{ .height = 24 }, &.{}), // the list's foot clears the sheet's rounded bottom
    });
}

fn option_tile(f: *Frame, app: *App, name: []const u8, subtitle: []const u8, id: []const u8, picked: bool) *Node {
    const ch = f.arena.create(Choice) catch unreachable;
    ch.* = .{ .app = app, .variant = id };
    std.debug.assert(name.len > 0);
    std.debug.assert(subtitle.len == 0 or id.len == 0); // only Defaults explains itself
    return zigui.adaptive.list_tile(.{
        .title = name,
        .subtitle = subtitle,
        .trailing = platform.choice_mark(f, picked),
        .on_click = on_card,
        .ctx = ch,
    });
}

fn locked_label(f: *Frame, app: *App) ?[]const u8 {
    if (!app.vars_ok) return null;
    const rid = active_request_id(app) orelse return null;
    const place = app.store.place_of(f.arena, rid) catch return null;
    const coll = collection_id(place);
    if (coll.len == 0 or !app.variant_locks.any(coll)) return null;
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    for (place) |ref| {
        if (app.variant_locks.get(coll, ref.scope_id)) |vid| if (vid.len > 0) {
            names.append(f.arena, variant_name(app, vid)) catch {};
        };
    }
    if (names.items.len == 0) return null;
    return std.mem.join(f.arena, " \u{00B7} ", names.items) catch names.items[0];
}

// The remembered-variant chip shown between the method select and the URL field.
// Null unless the active request's collection has a remembered non-defaults pick.
pub fn badge(f: *Frame, app: *App) ?*Node {
    const label = locked_label(f, app) orelse return null;
    const t = f.theme;
    const accent = color_maps.variant(t);
    return zigui.row(.{
        .height = 36,
        .cross = .center,
        .gap = .{ .px = 6 },
        .pad = .{ .px = 10 },
        .radius = 6,
        .border = accent,
        .border_width = 1,
        .bg = zigui.mix(t.background, accent, 0.10),
        .on_click = zigui.on(App, open_for_edit),
        .click_ctx = app,
        .hover_bg = zigui.mix(t.background, accent, 0.16),
    }, &.{
        zigui.icon(.layers, .{ .size = 14, .color = accent }),
        zigui.text(label, .{ .size = 12, .weight = .medium, .font_family = fonts.mono, .color = accent, .truncate = true }),
        // The close button is its own hit target (newest-first hit-test wins over the row click).
        zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Unlock variant", .on_click = zigui.on(App, unlock) }),
    });
}

// Under the phone's URL capsule, not inside it: there it and the URL would both be cramped.
pub fn mobile_badge(f: *Frame, app: *App) ?*Node {
    const label = locked_label(f, app) orelse return null;
    // A screen reader would read the drawn separator out as "middle dot".
    const spoken = std.mem.replaceOwned(u8, f.arena, label, " \u{00B7} ", ", ") catch label;
    const t = f.theme;
    const accent = color_maps.variant(t);
    return zigui.row(.{
        .height = MOBILE_CHIP_H,
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 10 },
        .radius = MOBILE_CHIP_H / 2,
        .bg = zigui.mix(t.background, accent, 0.12),
        .hover_bg = zigui.mix(t.background, accent, 0.18),
        .on_click = zigui.on(App, open_for_edit),
        .click_ctx = app,
        // A role keeps it a button: a roleless clickable box holding the x is only a tap catcher.
        .semantics = &.{ .role = .button, .label = "Variant", .value = spoken, .hint = "Changes the remembered variant" },
    }, &.{
        zigui.row(.{ .width = 8, .shrink = 0 }, &.{}),
        zigui.icon(.layers, .{ .size = 16, .color = accent }),
        zigui.text("Variant", .{ .size = 14, .color = t.muted_foreground }),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
            zigui.text(label, .{ .size = 14, .weight = .medium, .font_family = fonts.mono, .color = accent, .truncate = true }),
        }),
        zigui.row(.{
            .width = MOBILE_CHIP_H,
            .height = MOBILE_CHIP_H,
            .shrink = 0,
            .cross = .center,
            .justify = .center,
            .radius = MOBILE_CHIP_H / 2,
            .hover_bg = zigui.mix(t.background, accent, 0.26),
            .on_click = zigui.on(App, unlock),
            .click_ctx = app,
            .semantics = &.{ .role = .button, .label = "Forget remembered variant" },
        }, &.{zigui.icon(.close, .{ .size = 18, .color = t.foreground })}),
    });
}

const MOBILE_CHIP_H: f32 = 48;

fn variant_name(app: *App, id: []const u8) []const u8 {
    for (app.var_store.variants.items) |vt| if (std.mem.eql(u8, vt.id, id)) return vt.name;
    return id;
}

fn active_request_id(app: *App) ?[]const u8 {
    if (app.active_tab >= app.open_count) return null;
    const ot = &app.open_tabs[app.active_tab];
    if (ot.kind != .request) return null;
    const rid = ot.request_id();
    return if (rid.len == 0) null else rid;
}

fn set_buf(buf: []u8, len: *usize, src: []const u8) void {
    const n = @min(src.len, buf.len);
    @memcpy(buf[0..n], src[0..n]);
    len.* = n;
}
