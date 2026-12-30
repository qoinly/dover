const std = @import("std");
const git = @import("git.zig");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const modal = @import("../../core/widget/modal.zig");
const btn = @import("../../core/widget/button.zig");
const alert = @import("../../core/widget/alert_dialog.zig");
const fonts = @import("../../core/theme/fonts.zig");
const git_probe = @import("../request/git_probe.zig");
const tabs = @import("../tabs/tabs.zig");
const draft_store = @import("../../store/draft_store.zig");
const refs = @import("refs.zig");
const job = @import("branch_job.zig");
const sync_mod = @import("sync.zig");
const git_lock = @import("git_lock.zig");
const addon = @import("addon");
const change_rows = @import("change_rows.zig");
const changes = @import("changes.zig");
const model = @import("../../model/root.zig");

// What picking a branch leads to: first unsaved request edits (saved, or the switch waits), then
// uncommitted changes (Bring Changes), then the switch on a worker. Landing a job
// reloads the workspace from disk, and says plainly what happened; a switch git stopped half-way
// pauses automatic sync until the person has looked.

const Sys = @import("../../platform/sys.zig").Sys;
const NAME_ID: u32 = 8200;
const STALE_MAX = 16;

pub const State = struct {
    target: refs.Branch = .{},
    // The Unsaved edits question: how many saved requests hold unsaved edits.
    unsaved_open: bool = false,
    unsaved_count: usize = 0,
    // Save every edited request at the top of the next frame, then go on with the switch.
    save_all_pending: bool = false,
    // Requests were saved for this switch: the add-on hears of the save once the switch lands,
    // so an automatic sync never takes the lock the switch needs.
    saved_for_switch: bool = false,
    list_scroll: zigui.ScrollState = .{},
    // Unsaved tabs whose draft was made against another version of its request: read once when
    // the question opens, since each takes a look at disk.
    stale_checked: bool = false,
    stale_ids: [STALE_MAX][64]u8 = undefined,
    stale_lens: [STALE_MAX]u8 = @splat(0),
    stale_count: u8 = 0,
    // The Bring Changes question.
    ask_open: bool = false,
    // The New branch dialog.
    create_open: bool = false,
    name: zigui.TextField = .{},
    focused: bool = false,
    err: []const u8 = "",
    // A switch stopped half-way: automatic sync waits until the person says they've checked.
    unclean: bool = false,
    unclean_open: bool = false,
    // The search last sent to git, for a list cut at its room.
    searched_buf: [64]u8 = undefined,
    searched_len: usize = 0,
    // Alert text outlives the frame that set it.
    title_buf: [256]u8 = undefined,
    body_buf: [600]u8 = undefined,
    from_buf: [refs.NAME_MAX]u8 = undefined,
    from_len: usize = 0,

    fn searched(self: *const State) []const u8 {
        return self.searched_buf[0..self.searched_len];
    }
};

fn active_dir(app: *App) ?[]const u8 {
    if (app.sync_method != .git) return null;
    const e = app.registry.active_entry() orelse return null;
    return e.path.slice();
}

pub fn busy() bool {
    return git_lock.held();
}

pub fn refresh_list(app: *App) void {
    const dir = active_dir(app) orelse return;
    app.branch_flow.searched_len = 0;
    if (!job.start(.list, app.sys, dir, null)) job.mail.want_list();
}

// Ask git for branches matching `query` when the list was cut short; the full list again for an
// empty query. A search asked while a job runs goes out when that one lands.
pub fn search(app: *App, query: []const u8) void {
    const s = &app.branch_flow;
    if (!app.branches.list.truncated and s.searched_len == 0) return;
    if (std.mem.eql(u8, s.searched(), query)) return;
    const dir = active_dir(app) orelse return;
    if (query.len == 0) return refresh_list(app);
    const target = job.named(query[0..@min(query.len, s.searched_buf.len)]) orelse return;
    if (!job.start(.search, app.sys, dir, &target)) return;
    s.searched_len = @min(query.len, s.searched_buf.len);
    @memcpy(s.searched_buf[0..s.searched_len], query[0..s.searched_len]);
}

pub fn current_name(app: *App) []const u8 {
    if (app.branches.list.current()) |b| return b.name();
    if (app.sync.status) |*st| return st.branch();
    return "";
}

pub fn switching_to(b: *const refs.Branch) bool {
    if (job.mail.op != .switch_to) return false;
    return std.mem.eql(u8, job.mail.target.name(), b.name());
}

fn dirty(app: *App) bool {
    const st = app.sync.status orelse return false;
    return st.dirty;
}

// Saved requests with unsaved edits in their tabs (drafts aren't in the repository, so a switch
// can't touch them).
pub fn unsaved_tabs(app: *const App) usize {
    var n: usize = 0;
    for (app.open_tabs[0..app.open_count]) |*t| {
        if (t.kind != .request or t.draft or !t.dirty) continue;
        if (app.store.index.lookup(t.request_id()) != null) n += 1; // a deleted one can't be saved
    }
    return n;
}

pub fn pick(app: *App, b: *const refs.Branch) void {
    if (busy()) return app.toast("Git is busy. Try again in a moment.", .default);
    if (b.current) return app.close_menu();
    const s = &app.branch_flow;
    s.target = b.*;
    app.close_menu();
    const n = unsaved_tabs(app);
    if (n > 0) {
        s.unsaved_count = n;
        s.unsaved_open = true;
        s.list_scroll = .{};
        s.stale_checked = false;
        return;
    }
    go_on(app);
}

// Past the unsaved-edits question: ask about uncommitted changes, or switch.
fn go_on(app: *App) void {
    const s = &app.branch_flow;
    switch (refs.plan(false, dirty(app))) {
        .stay => {},
        .switch_now => start_switch(app, &s.target),
        .ask_bring_changes => {
            s.ask_open = true;
            s.list_scroll = .{};
        },
    }
}

fn remember_from(app: *App) void {
    const s = &app.branch_flow;
    const from = current_name(app);
    s.from_len = @min(from.len, s.from_buf.len);
    @memcpy(s.from_buf[0..s.from_len], from[0..s.from_len]);
}

fn start_switch(app: *App, b: *const refs.Branch) void {
    const dir = active_dir(app) orelse return;
    tabs.flush_editors(app); // unsaved edits are on disk before the tree changes
    remember_from(app);
    if (!job.start(.switch_to, app.sys, dir, b)) app.toast("Git is busy. Try again in a moment.", .default);
}

pub fn open_create(app: *App, prefill: []const u8) void {
    const s = &app.branch_flow;
    s.name.set(prefill);
    s.err = "";
    s.focused = true;
    s.create_open = true;
}

// The focused name field keeps Enter and Escape for itself and hands them on here.
pub fn field_special(app: *App, k: zigui.FieldKey) bool {
    if (!app.branch_flow.create_open) return false;
    switch (k) {
        .enter => submit_create(app),
        .escape => close_create(app),
        else => return false,
    }
    return true;
}

fn close_create(app: *App) void {
    app.branch_flow.create_open = false;
    app.branch_flow.focused = false;
}

fn close_ask(app: *App) void {
    app.branch_flow.ask_open = false;
    after_saves(app);
}

fn close_unsaved(app: *App) void {
    app.branch_flow.unsaved_open = false;
}

fn confirm_bring(app: *App) void {
    const s = &app.branch_flow;
    if (busy()) return;
    s.ask_open = false;
    start_switch(app, &s.target);
}

fn save_all_and_switch(app: *App) void {
    const s = &app.branch_flow;
    s.unsaved_open = false;
    s.save_all_pending = true; // saved at the top of the next frame, where the tabs resolve
}

fn acknowledge_unclean(app: *App) void {
    app.branch_flow.unclean = false;
    app.branch_flow.unclean_open = false;
}

// The add-on keeps the changes aside, then switches clean; the branch is handed over as is.
fn stash_and_switch(app: *App) void {
    if (comptime !@hasDecl(addon, "stash_and_switch")) return;
    const s = &app.branch_flow;
    if (busy()) return;
    s.ask_open = false;
    addon.stash_and_switch(app, &s.target);
}

// Switch to `target` now; for an add-on that has dealt with the uncommitted changes first. The
// toast reads the tree as the worker found it, so changes stashed a moment ago don't count.
pub fn switch_to(app: *App, target: *const refs.Branch) void {
    if (busy()) return app.toast("Git is busy. Try again in a moment.", .default);
    app.branch_flow.target = target.*;
    start_switch(app, target);
}

// The reason the typed name can't be used, or "" when it can.
fn name_error(app: *App, name: []const u8) []const u8 {
    if (name.len == 0) return "";
    if (refs.name_problem(name)) |why| return why;
    if (app.branches.list.find_local(name) != null) return "A branch with that name already exists.";
    return "";
}

fn submit_create(app: *App) void {
    const s = &app.branch_flow;
    const name = std.mem.trim(u8, s.name.slice(), " ");
    if (name.len == 0) return;
    const why = name_error(app, name);
    if (why.len > 0) {
        s.err = why;
        return;
    }
    if (busy()) return;
    const dir = active_dir(app) orelse return;
    const target = job.named(name) orelse return;
    s.target = target;
    remember_from(app);
    if (!job.start(.create, app.sys, dir, &target)) app.toast("Git is busy. Try again in a moment.", .default);
}

// Save every saved request whose tab holds unsaved edits, each through the editors the way Cmd+S
// would, then put the active tab back. Runs at the top of a frame, before the tabs resolve.
// False when one couldn't be saved.
fn save_all(f: *Frame, app: *App) bool {
    if (busy()) {
        app.toast("Git is busy. Try again in a moment.", .default);
        return false;
    }
    var failed = false;
    var saved_count: usize = 0;
    for (0..app.open_count) |i| {
        const ot = &app.open_tabs[i];
        if (ot.kind != .request or ot.draft or !ot.dirty) continue;
        const resolved = tabs.resolve_all(f, app);
        if (i >= resolved.len) break;
        const tab = resolved[i];
        const req = tab.request orelse continue;
        app.editors.ensure(app.sys, tab);
        // A draft made against another version is the person's call (its tab's banner), never
        // saved over this one in a batch.
        if (app.editors.loaded_stale) {
            failed = true;
            break;
        }
        const saved = app.editors.apply_to(req);
        app.store.update_request(saved) catch {
            failed = true;
            continue;
        };
        app.editors.loaded_base = draft_store.request_hash(app.sys, saved);
        draft_store.delete(app.sys, req.id);
        ot.dirty = false;
        app.editors.loaded_dirty = false;
        app.workspace = app.store.workspace;
        saved_count += 1;
    }
    const resolved = tabs.resolve_all(f, app);
    app.editors.invalidate();
    if (app.active_tab < resolved.len) app.editors.ensure(app.sys, resolved[app.active_tab]);
    app.active_dirty = false;
    if (failed) {
        app.toast("Some requests weren't saved, so Dover didn't switch.", .destructive);
        // What did get saved still counts as saved, for the add-on's automatic sync.
        if (saved_count > 0) addon.after_save(app);
    }
    return !failed;
}

pub fn poll(app: *App, f: *Frame) void {
    const s = &app.branch_flow;
    if (s.save_all_pending) {
        s.save_all_pending = false;
        if (save_all(f, app)) {
            sync_mod.refresh(app); // the saves dirtied the tree
            s.saved_for_switch = true;
            // One question already covered saving and bringing the changes: switch now.
            start_switch(app, &s.target);
            if (!job.busy()) after_saves(app); // the switch didn't go out
        }
    }
    const m = job.mail.take() orelse return;
    land(app, m);
    // In this order: the lock goes back once the reload is done, and only then does the add-on
    // hear of the saves, so its automatic sync finds git free.
    finish(m, app, after_saves_hook);
    if (job.mail.list_due()) refresh_list(app);
}

fn after_saves_hook(app: *App) void {
    after_saves(app);
}

// Give the job's lock back, then (for a switch or a create) tell the add-on of the saves and
// list again, which reads the uncommitted changes.
fn finish(m: *job.Mailbox, app: anytype, comptime then: anytype) void {
    m.release();
    if (m.op != .switch_to and m.op != .create) return;
    then(app);
    if (m != &job.mail) return;
    var dir: [job.DIR_MAX]u8 = undefined;
    const n = m.path().len;
    @memcpy(dir[0..n], m.path());
    _ = job.start(.list, m.sys, dir[0..n], null); // the changes, read without the lock
}

fn land(app: *App, m: *job.Mailbox) void {
    const dir = active_dir(app) orelse return;
    if (!std.mem.eql(u8, dir, m.path())) return; // the workspace changed under it
    if (m.fresh_changes()) |got| app.branches.changes.copy_from(got);
    if (m.listed) {
        app.branches.list = m.list;
        app.branches.loaded = true;
        app.branches.failed = false;
    } else if (m.op == .list or m.op == .search) {
        app.branches.list.len = 0;
        app.branches.loaded = true;
        app.branches.failed = true;
    }
    if (m.status) |st| app.sync.status = st;
    if (m.op == .search or m.op == .list) {
        // The query moved on while git searched: ask again.
        if (app.menu == .branches) search(app, app.branches.query());
        return;
    }
    land_switch(app, m);
}

fn land_switch(app: *App, m: *const job.Mailbox) void {
    const s = &app.branch_flow;
    const name = if (m.op == .create) m.target.name() else m.target.short();
    // The tree may have changed on any outcome; read it again either way.
    sync_mod.reload_workspace(app);
    git_probe.invalidate(app);
    if (m.outcome == .switched) {
        if (app.menu == .branches) app.close_menu();
        close_create(app);
        var buf: [256]u8 = undefined;
        const verb = if (m.op == .create) "Created" else "Switched to";
        const brought = if (m.before) |b| b.dirty else false;
        const tail = if (brought) " with your changes" else "";
        app.toast(std.fmt.bufPrint(&buf, "{s} {s}{s}", .{ verb, name, tail }) catch verb, .success);
        return;
    }
    if (m.outcome == .old_git) return show(app, "Dover needs Git " ++ git.MIN_GIT ++ " or newer", .{}, "This computer's Git is too old for switching branches, so nothing was changed.", .{}, "Update Git, then try again.");
    if (!job.unchanged(m.before, m.status)) {
        s.unclean = true;
        s.unclean_open = true;
        if (app.menu == .branches) app.close_menu();
        close_create(app);
        return;
    }
    const here = if (app.sync.status) |*st| st.branch() else "this branch";
    switch (m.outcome) {
        .switched, .old_git => unreachable,
        .exists => if (m.op == .create) {
            s.err = "A branch with that name already exists.";
        } else show(app, "Couldn't switch to {s}", .{name}, "A local branch named {s} already exists, so Git didn't make another. Nothing was changed.", .{name}, "Pick the local branch from the list instead."),
        .invalid_name => if (m.op == .create) {
            s.err = "Git doesn't accept that name.";
        } else show(app, "Couldn't switch to {s}", .{name}, "Git doesn't accept {s} as a branch name here. Nothing was changed.", .{name}, ""),
        .would_overwrite => show(app, "Couldn't switch to {s}", .{name}, "Some of your uncommitted changes touch files that are different on {s}, so Git didn't switch. You're still on {s}, and nothing was changed.", .{ name, here }, "Sync or commit your changes first, then switch."),
        .not_found => show(app, "{s} is gone", .{name}, "That branch no longer exists. Someone may have deleted it. The list is up to date now.", .{}, ""),
        .busy, .failed => show(app, "Couldn't switch branches", .{}, "Git reported a problem, so it didn't switch to {s}. You're still on {s}, and nothing was changed.", .{ name, here }, "Try again, or run git switch in a terminal to see what Git says."),
    }
}

// The saves made for a switch reach the add-on (its automatic sync) once the switch is done.
fn after_saves(app: *App) void {
    const s = &app.branch_flow;
    if (!s.saved_for_switch) return;
    s.saved_for_switch = false;
    addon.after_save(app);
}

fn show(app: *App, comptime title: []const u8, targs: anytype, comptime body: []const u8, bargs: anytype, hint: []const u8) void {
    const s = &app.branch_flow;
    const t = std.fmt.bufPrint(&s.title_buf, title, targs) catch "Couldn't switch branches";
    const b = std.fmt.bufPrint(&s.body_buf, body, bargs) catch "Nothing was changed.";
    alert.show(app, t, b, hint);
}

pub fn view(f: *Frame, app: *App) ?*Node {
    const s = &app.branch_flow;
    if (s.unclean_open) return unclean_view(f, app);
    if (s.unsaved_open) return unsaved_view(f, app);
    if (s.ask_open) return ask_view(f, app);
    if (s.create_open) return create_view(f, app);
    return null;
}

fn title_row(f: *Frame, icon: zigui.Icon, tint: zigui.Rgba, title: []const u8) *Node {
    const t = f.theme;
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 10 } }, &.{
        zigui.col(.{ .width = 32, .height = 32, .radius = 8, .shrink = 0, .cross = .center, .justify = .center, .bg = zigui.mix(t.popover, tint, 0.14) }, &.{
            zigui.icon(icon, .{ .size = 16, .color = tint }),
        }),
        zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text(title, .{ .size = 16, .weight = .semi_bold })}),
    });
}

// Unsaved edits and uncommitted changes in one question: the requests to save, tagged Unsaved,
// then the other uncommitted changes; a request that is both shows once, as Unsaved.
fn unsaved_view(f: *Frame, app: *App) *Node {
    const s = &app.branch_flow;
    for (zigui.key_presses()) |ev| switch (ev.code) {
        .escape => close_unsaved(app),
        .enter => if (s.stale_checked and s.stale_count == 0) save_all_and_switch(app),
        else => {},
    };
    const t = f.theme;
    const to = s.target.short();
    const title = if (s.unsaved_count == 1)
        std.fmt.allocPrint(f.arena, "Save 1 request and bring your changes to {s}?", .{to}) catch "Save and switch?"
    else
        std.fmt.allocPrint(f.arena, "Save {d} requests and bring your changes to {s}?", .{ s.unsaved_count, to }) catch "Save and switch?";
    const lead = std.fmt.allocPrint(f.arena, "Dover saves them, then switches to {s} and carries them along.", .{to}) catch "";
    if (!s.stale_checked) check_stale(app);
    const safe = std.fmt.allocPrint(f.arena, "If any of them clash with {s}, Git doesn't switch and nothing changes.", .{to}) catch "";
    var items: std.ArrayList(change_rows.Item) = .empty;
    var unsaved_ids: std.ArrayList([]const u8) = .empty;
    for (app.open_tabs[0..app.open_count], 0..) |*ot, i| {
        if (ot.kind != .request or ot.draft or !ot.dirty or i >= app.tabs.len) continue;
        const tab = app.tabs[i];
        const req = tab.request orelse continue;
        unsaved_ids.append(f.arena, req.id) catch {};
        const stale = is_stale(s, req.id);
        const tab_pick = if (stale) f.arena.create(TabPick) catch null else null;
        if (tab_pick) |p| p.* = .{ .app = app, .id = req.id };
        items.append(f.arena, .{
            .method = if (req.protocol == .http) req.method else null,
            .tag = if (req.protocol == .http) "" else req.protocol.short_label(),
            .name = req.name,
            .crumbs = std.mem.join(f.arena, " / ", tab.crumbs) catch "",
            .status = if (stale) "Needs a decision" else "Unsaved",
            .attention = stale,
            .on_click = if (tab_pick != null) open_stale else null,
            .ctx = tab_pick,
        }) catch {};
    }
    const list = &app.branches.changes;
    var listed: usize = 0;
    for (list.slice()) |*c| {
        if (list.id(c).len > 0 and contains(unsaved_ids.items, list.id(c))) continue;
        listed += 1;
        if (items.items.len < SHOWN_MAX) items.append(f.arena, item_for(list, c)) catch {};
    }
    const more: usize = listed - items.items.len + (list.total - list.len);
    const blocked = s.stale_count > 0;
    const note_text = if (s.stale_count == 1)
        "One draft was made against another version of its request. Open it and keep or discard the draft first."
    else
        std.fmt.allocPrint(f.arena, "{d} drafts were made against other versions of their requests. Open each and keep or discard the draft first.", .{s.stale_count}) catch "";
    return modal.centered(f, .{ .width = 540, .on_dismiss = zigui.on(App, close_unsaved), .ctx = app, .escape = false }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 12 } }, &.{
            title_row(f, .save, t.primary, title),
            zigui.text(lead, .{ .size = 13 }),
            change_rows.list(f, &s.list_scroll, items.items, more),
            zigui.text(if (blocked) note_text else safe, .{ .size = 12, .muted = !blocked, .color = if (blocked) t.primary else null }),
        }),
        footer(f, &.{
            btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close_unsaved) }),
            btn.button("Save & Switch", .{ .variant = .default, .size = .sm, .disabled = blocked, .on_click = zigui.on(App, save_all_and_switch) }),
        }),
    });
}

const TabPick = struct { app: *App, id: []const u8 };

// A row marked Needs a decision: close the question and open that request, where its banner asks.
fn open_stale(ctx: ?*anyopaque) void {
    const p: *TabPick = @ptrCast(@alignCast(ctx orelse return));
    p.app.branch_flow.unsaved_open = false;
    tabs.open(p.app, p.id);
}

fn is_stale(s: *const State, id: []const u8) bool {
    for (0..s.stale_count) |i| if (std.mem.eql(u8, s.stale_ids[i][0..s.stale_lens[i]], id)) return true;
    return false;
}

// Which unsaved tabs hold a draft made against another version of their request (or one that
// doesn't say): those wait for the person, one by one.
fn check_stale(app: *App) void {
    const s = &app.branch_flow;
    s.stale_checked = true;
    s.stale_count = 0;
    for (app.open_tabs[0..app.open_count], 0..) |*ot, i| {
        if (ot.kind != .request or ot.draft or !ot.dirty or i >= app.tabs.len) continue;
        const req = app.tabs[i].request orelse continue;
        if (!draft_stale(app.sys, req)) continue;
        if (s.stale_count == STALE_MAX or req.id.len > 64) continue;
        @memcpy(s.stale_ids[s.stale_count][0..req.id.len], req.id);
        s.stale_lens[s.stale_count] = @intCast(req.id.len);
        s.stale_count += 1;
    }
}

// Whether a request's working copy was made against another version of it, or doesn't say;
// false with no working copy.
pub fn draft_stale(sys: Sys, req: *const model.Request) bool {
    if (!draft_store.exists(sys, req.id)) return false;
    const base = draft_store.load_base(sys, req.id) orelse return true;
    return base.hash != draft_store.request_hash(sys, req.*);
}

fn contains(ids: []const []const u8, id: []const u8) bool {
    for (ids) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

fn unclean_view(f: *Frame, app: *App) *Node {
    const s = &app.branch_flow;
    for (zigui.key_presses()) |ev| switch (ev.code) {
        .enter => acknowledge_unclean(app),
        else => {},
    };
    const t = f.theme;
    const to = s.target.short();
    const from = s.from_buf[0..s.from_len];
    const lead = std.fmt.allocPrint(f.arena, "Git stopped partway through switching from {s} to {s}. Some files may now come from {s} and some from {s}.", .{ from, to, to, from }) catch "";
    return modal.centered(f, .{ .width = 480 }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 12 } }, &.{
            title_row(f, .warning, t.destructive, "The switch didn't finish cleanly"),
            zigui.text(lead, .{ .size = 13 }),
            zigui.text("Check the workspace before you sync, for example with git status in a terminal. Automatic sync is paused until you do, so a mixed set of files is never committed on its own.", .{ .size = 12, .muted = true }),
        }),
        footer(f, &.{
            btn.button("I've Checked It", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, acknowledge_unclean) }),
        }),
    });
}

fn ask_view(f: *Frame, app: *App) *Node {
    const s = &app.branch_flow;
    for (zigui.key_presses()) |ev| switch (ev.code) {
        .escape => close_ask(app),
        .enter => confirm_bring(app),
        else => {},
    };
    const t = f.theme;
    const to = s.target.short();
    const from = current_name(app);
    const title = std.fmt.allocPrint(f.arena, "Bring your changes to {s}?", .{to}) catch "Bring your changes?";
    const lead = std.fmt.allocPrint(f.arena, "These changes on {s} aren't committed yet. Dover switches to {s} and carries them along.", .{ from, to }) catch "";
    const safe = std.fmt.allocPrint(f.arena, "If any of them clash with {s}, Git doesn't switch and nothing changes.", .{to}) catch "";
    const list = &app.branches.changes;
    var items: std.ArrayList(change_rows.Item) = .empty;
    for (list.slice()[0..@min(list.len, SHOWN_MAX)]) |*c| items.append(f.arena, item_for(list, c)) catch {};
    const more: usize = list.total - items.items.len;
    var body: std.ArrayList(*Node) = .empty;
    body.append(f.arena, title_row(f, .git_branch, t.primary, title)) catch {};
    body.append(f.arena, zigui.text(lead, .{ .size = 13 })) catch {};
    if (items.items.len > 0) body.append(f.arena, change_rows.list(f, &s.list_scroll, items.items, more)) catch {};
    body.append(f.arena, zigui.text(safe, .{ .size = 12, .muted = true })) catch {};
    return modal.centered(f, .{ .width = 520, .on_dismiss = zigui.on(App, close_ask), .ctx = app, .escape = false }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 12 } }, body.toOwnedSlice(f.arena) catch &.{}),
        footer(f, if (comptime @hasDecl(addon, "stash_and_switch")) &.{
            btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close_ask) }),
            btn.button("Stash & Switch", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, stash_and_switch) }),
            btn.button("Bring Changes", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, confirm_bring) }),
        } else &.{
            btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close_ask) }),
            btn.button("Bring Changes", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, confirm_bring) }),
        }),
    });
}

// A question lists this many changes and counts the rest, so it stays quick with thousands.
const SHOWN_MAX = 100;

fn item_for(list: *const changes.List, c: *const changes.Change) change_rows.Item {
    const status = switch (c.status) {
        .modified => "Changed",
        .added => "New",
        .deleted => "Deleted",
        .renamed => "Renamed",
    };
    const tag = switch (c.kind) {
        .request => "Request",
        .folder => "Folder",
        .collection => "Collection",
        .environment => "Env",
        .workspace => "Workspace",
        .file => "File",
    };
    return .{ .method = c.method, .tag = tag, .name = list.name(c), .crumbs = list.crumbs(c), .status = status };
}

fn create_view(f: *Frame, app: *App) *Node {
    const s = &app.branch_flow;
    for (zigui.key_presses()) |ev| switch (ev.code) {
        .escape => close_create(app),
        .enter => submit_create(app),
        .char, .backspace => s.err = "",
        else => {},
    };
    const t = f.theme;
    const name = std.mem.trim(u8, s.name.slice(), " ");
    const live = name_error(app, name);
    const err = if (s.err.len > 0) s.err else live;
    const working = job.busy() and job.mail.op == .create;
    const from = current_name(app);
    const sub = if (dirty(app))
        std.fmt.allocPrint(f.arena, "Starts from {s}. Your uncommitted changes come along.", .{from}) catch ""
    else
        std.fmt.allocPrint(f.arena, "Starts from the latest commit on {s}.", .{from}) catch "";
    var body: std.ArrayList(*Node) = .empty;
    body.append(f.arena, zigui.text("Branch name", .{ .size = 12, .muted = true })) catch {};
    body.append(f.arena, zigui.text_input(&s.name, .{
        .id = NAME_ID,
        .placeholder = "feature/new-login",
        .focused = s.focused,
        .on_focus = zigui.on(App, on_focus),
        .ctx = app,
        .invalid = err.len > 0,
        .font_family = fonts.mono,
    })) catch {};
    if (err.len > 0) {
        body.append(f.arena, zigui.text(err, .{ .size = 12, .color = t.destructive })) catch {};
    } else {
        body.append(f.arena, zigui.text("Use dashes or slashes, like fix/login-timeout.", .{ .size = 12, .muted = true })) catch {};
    }
    return modal.centered(f, .{ .width = 460, .on_dismiss = zigui.on(App, close_create), .ctx = app, .escape = false }, &.{
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, &.{
            zigui.row(.{ .cross = .center, .justify = .space_between }, &.{
                zigui.text("New branch", .{ .size = 16, .weight = .semi_bold }),
                btn.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .on_click = zigui.on(App, close_create) }),
            }),
            zigui.row(.{ .cross = .center, .gap = .{ .px = 6 } }, &.{
                zigui.icon(.git_branch, .{ .size = 12, .color = t.muted_foreground }),
                zigui.text(sub, .{ .size = 13, .muted = true }),
            }),
        }),
        zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 8 } }, body.toOwnedSlice(f.arena) catch &.{}),
        footer(f, &.{
            btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close_create) }),
            btn.button(if (working) "Creating" else "Create and Switch", .{
                .variant = .default,
                .size = .sm,
                .disabled = working or name.len == 0 or err.len > 0,
                .on_click = zigui.on(App, submit_create),
            }),
        }),
    });
}

fn on_focus(app: *App) void {
    app.branch_flow.focused = true;
    app.branch_flow.err = "";
}

fn footer(f: *Frame, buttons: []const *Node) *Node {
    const t = f.theme;
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .flex_end, .gap = .{ .px = 8 } }, buttons),
    });
}

test "the lock is given back before the add-on hears of the saves" {
    const Fake = struct {
        var held_when_called: ?bool = null;
        fn after(app: anytype) void {
            _ = app;
            held_when_called = git_lock.held();
        }
    };
    const sys: @import("../../platform/sys.zig").Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var m: job.Mailbox = .{};
    try std.testing.expect(m.begin(.switch_to, sys, "/w"));
    m.finish();
    const got = m.take().?;
    try std.testing.expect(git_lock.held());
    finish(got, @as(?*u8, null), Fake.after);
    try std.testing.expectEqual(@as(?bool, false), Fake.held_when_called);
    try std.testing.expect(!git_lock.held());
}

test "a draft counts as stale when it names another version, or none" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    var dirbuf: [64]u8 = undefined;
    const home = @import("../../store/test_dir.zig").path(std.Io.Threaded.global_single_threaded.io(), "dover-flow-stale", &dirbuf);
    var line: [256]u8 = undefined;
    const text = try std.fmt.bufPrintSentinel(&line, "DOVER_HOME={s}", .{home}, 0);
    var env = [_:null]?[*:0]const u8{text.ptr};
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = .{ .block = .{ .slice = &env } } };
    defer std.Io.Dir.cwd().deleteTree(sys.io, home) catch {};
    const v1: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/v1" };
    const v2: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/v2" };
    try std.testing.expect(!draft_stale(sys, &v1)); // no working copy
    draft_store.save_based(sys, "r", v2, draft_store.request_hash(sys, v1), "main");
    try std.testing.expect(!draft_stale(sys, &v1));
    try std.testing.expect(draft_stale(sys, &v2)); // the store moved on: the person decides
    draft_store.save(sys, "r", v2);
    try std.testing.expect(draft_stale(sys, &v1)); // a draft that names no version
}
