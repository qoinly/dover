const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const App = @import("../../app.zig").App;
const save_request_dialog = @import("save_request_dialog.zig");
const tabs = @import("../tabs/tabs.zig");
const draft_store = @import("../../store/draft_store.zig");
const sync_mod = @import("../../modules/sync/sync.zig");
const addon = @import("addon");

// Persist the active request tab's edits to disk (store.update_request), and the
// Cmd+S handler. Every editable field comes from the editors, path variables included (a stored
// one the URL no longer names goes through as it was); examples keep their stored values.

// A save asked for while git was rewriting the tree, for the tab, the branch and the version of
// the request it was asked on. It runs when git is done, unless one of those moved on meanwhile
// (a commit alone, an automatic sync's, doesn't count: the request's own version does).
pub const Queued = struct {
    active: bool = false,
    tab_buf: [64]u8 = undefined,
    tab_len: usize = 0,
    branch_buf: [200]u8 = undefined,
    branch_len: usize = 0,
    base: u64 = 0,
    // The one extra frame asked for while the editors reseed; never asked again for this save.
    nudged: bool = false,

    fn set(q: *Queued, tab: []const u8, branch: []const u8, base: u64) void {
        q.active = true;
        q.nudged = false;
        q.tab_len = copy(&q.tab_buf, tab);
        q.branch_len = copy(&q.branch_buf, branch);
        q.base = base;
    }

    // The tab closed, and its edits were saved or given up with it: nothing is left to save.
    pub fn forget(q: *Queued, tab: []const u8) void {
        if (std.mem.eql(u8, q.tab_buf[0..q.tab_len], tab)) q.active = false;
    }

    // Whether the save still applies: the same tab, branch and stored version of the request.
    pub fn still(q: *const Queued, tab: []const u8, branch: []const u8, base: u64) bool {
        return std.mem.eql(u8, q.tab_buf[0..q.tab_len], tab) and
            std.mem.eql(u8, q.branch_buf[0..q.branch_len], branch) and
            q.base == base;
    }

    // wait_nudge: wait, and ask for one more frame (once per save) so the editors reseed.
    pub const Step = enum { wait, wait_nudge, run, drop };

    // What to do with the queued save this frame. Dropped as soon as its request tab is no longer
    // the active one (another tab, the list on a phone): nothing would reseed for it, and the
    // app must not keep drawing. Otherwise it waits while git works, and while the editors
    // haven't been seeded from the store since a reload (their version would be the old one),
    // then runs if the branch and the request's version still match, else is dropped.
    pub fn decide(q: *Queued, busy: bool, on_request: bool, seeded: bool, stale: bool, tab: []const u8, branch: []const u8, base: u64) Step {
        std.debug.assert(q.active);
        if (!on_request or !std.mem.eql(u8, q.tab_buf[0..q.tab_len], tab)) return .drop;
        if (busy) return .wait;
        if (!seeded) {
            if (q.nudged) return .wait;
            q.nudged = true;
            return .wait_nudge;
        }
        return if (!stale and q.still(tab, branch, base)) .run else .drop;
    }

    fn copy(dst: []u8, src: []const u8) usize {
        const n = @min(dst.len, src.len);
        @memcpy(dst[0..n], src[0..n]);
        return n;
    }
};

fn where(app: *App) struct { tab: []const u8, branch: []const u8, base: u64 } {
    const tab = if (app.active_tab < app.open_count) app.open_tabs[app.active_tab].request_id() else "";
    const branch = if (app.sync.status) |*st| st.branch() else "";
    return .{ .tab = tab, .branch = branch, .base = app.editors.loaded_base };
}

pub fn save_active(app: *App) void {
    _ = saved_active(app);
}

// Whether the edits are in the store now. When they are not, their tab is all that has them.
pub fn saved_active(app: *App) bool {
    if (app.active_tab >= app.tabs.len) return false;
    const tab = app.tabs[app.active_tab];
    if (tab.kind != .request) return false;
    if (tab.draft) {
        save_request_dialog.open(app); // an unsaved draft: pick a destination
        return false;
    }
    if (!app.store_ok) return false;
    const req = tab.request orelse {
        app.toast("Not saved: this request was deleted.", .destructive);
        return false;
    };
    // Git is rewriting the tree (a sync, a branch switch): save once it is done, never into
    // the middle of it.
    if (app.sync_busy()) {
        if (!app.save_queued.active) app.toast("Saving as soon as Git finishes", .default);
        const w = where(app);
        app.save_queued.set(w.tab, w.branch, w.base);
        return false;
    }
    // A draft made against another version waits for its banner's answer.
    if (app.editors.loaded_stale) {
        app.toast("This draft was made against another version. Choose Keep Editing or Discard Draft first.", .default);
        return false;
    }
    // A tab picked in this very frame is active before the editors hold it: they would write the
    // tab before it into this one.
    if (!std.mem.eql(u8, app.editors.loaded_tab(), tab.id)) {
        app.toast("Not saved: the tab was still opening. Try again.", .destructive);
        return false;
    }
    const saved = app.editors.apply_to(req);
    app.store.update_request(saved) catch {
        app.toast("Couldn't save the request", .destructive);
        return false;
    };
    app.save_queued.active = false; // one still waiting for Git would find nothing to save
    // Later edits count from the version just saved.
    app.editors.loaded_base = draft_store.request_hash(app.sys, saved);
    // The edits are in the store now, so this tab is clean: drop its working copy and
    // clear the dirty flag (else the next switch would re-persist a stale copy).
    draft_store.delete(app.sys, req.id);
    app.editors.loaded_dirty = false;
    app.editors.last_flush_hash = app.editors.content_hash();
    app.active_dirty = false;
    app.workspace = app.store.workspace; // the reload swapped the arena
    app.toast("Request saved", .success);
    addon.after_save(app);
    sync_mod.refresh(app); // the save dirtied the tree; reflect it on the chip
    return true;
}

// Cmd+S: save the active tab. A saved request updates in place; a draft opens the
// destination picker; anything else is a no-op. This runs INSIDE App.view (after
// app.tabs was resolved), and save_active can reload the store, so app.tabs'
// request pointers would dangle for the rest of the frame; re-resolve them.
pub fn shortcut(f: *Frame, app: *App) void {
    if (app.save_queued.active) {
        const w = where(app);
        const seeded = app.editors.loaded_id_len > 0;
        const on_request = app.active_tab < app.open_count and app.open_tabs[app.active_tab].kind == .request;
        switch (app.save_queued.decide(app.sync_busy(), on_request, seeded, app.editors.loaded_stale, w.tab, w.branch, w.base)) {
            .wait => {},
            .wait_nudge => zigui.animate(), // one more frame, for the editors to reseed
            .run => {
                app.save_queued.active = false;
                save_active(app);
                app.tabs = tabs.resolve_all(f, app);
            },
            .drop => {
                app.save_queued.active = false;
                app.toast("Not saved: the request or branch changed while Git was busy. Your edits are still in the tab.", .default);
            },
        }
    }
    for (zigui.key_presses()) |ev| {
        if (app.keymap.match(.save, ev)) {
            save_active(app);
            app.tabs = tabs.resolve_all(f, app);
        }
    }
}

test "a queued save waits for git and a reseed, then runs only if nothing moved under it" {
    var q: Queued = .{};
    q.set("req-a", "main", 42);
    try std.testing.expectEqual(Queued.Step.wait, q.decide(true, true, true, false, "req-a", "main", 42));
    // A sync that pulled this request: the frame it lands, the editors are not reseeded yet and
    // still hold the old version; the save waits, asking for one frame, once.
    try std.testing.expectEqual(Queued.Step.wait_nudge, q.decide(false, true, false, false, "req-a", "main", 42));
    try std.testing.expectEqual(Queued.Step.wait, q.decide(false, true, false, false, "req-a", "main", 42));
    // Reseeded, the request's version is the pulled one: the save is dropped.
    try std.testing.expectEqual(Queued.Step.drop, q.decide(false, true, true, false, "req-a", "main", 43));
    try std.testing.expectEqual(Queued.Step.drop, q.decide(false, true, true, true, "req-a", "main", 42));
    try std.testing.expectEqual(Queued.Step.run, q.decide(false, true, true, false, "req-a", "main", 42));
}

test "a queued save is dropped when its request tab is no longer active, and asks for one frame at most" {
    var q: Queued = .{};
    q.set("req-a", "main", 42);
    // Variables or an add-on tab, or the list on a phone: dropped, even while git still works.
    try std.testing.expectEqual(Queued.Step.drop, q.decide(true, false, false, false, "", "main", 42));
    try std.testing.expectEqual(Queued.Step.drop, q.decide(false, true, false, false, "req-b", "main", 42));
    // Waiting for a reseed that doesn't come: one frame asked for, not one per frame.
    q.set("req-a", "main", 42);
    var nudges: usize = 0;
    for (0..100) |_| {
        if (q.decide(false, true, false, false, "req-a", "main", 42) == .wait_nudge) nudges += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), nudges);
}

test "a queued save holds only for the same tab, branch and request version" {
    var q: Queued = .{};
    q.set("req-a", "main", 42);
    try std.testing.expect(q.still("req-a", "main", 42));
    try std.testing.expect(!q.still("req-b", "main", 42));
    try std.testing.expect(!q.still("req-a", "topic", 42));
    try std.testing.expect(!q.still("req-a", "main", 43)); // the request itself changed
}

test "a save never writes the editors of one tab into another" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    app.sys = .{ .gpa = gpa, .io = std.testing.io, .env = std.process.Environ.empty };
    const editors = try gpa.create(@TypeOf(app.editors.*));
    defer gpa.destroy(editors);
    editors.* = .{};
    @memcpy(editors.loaded_id[0..2], "r1");
    editors.loaded_id_len = 2;
    app.editors = editors;
    app.store_ok = true;
    const req = @import("../../model/root.zig").Request.blank;
    app.tabs = &.{.{ .id = "r2", .kind = .request, .title = "", .request = &req }};
    try std.testing.expect(!saved_active(app)); // the store isn't there to write to
    try std.testing.expect(app.toasts[0].active);
}

test "a queued save goes with its tab" {
    var q: Queued = .{};
    q.set("req-a", "main", 1);
    q.forget("req-b");
    try std.testing.expect(q.active);
    q.forget("req-a");
    try std.testing.expect(!q.active);
}
