const std = @import("std");
const scope_auth = @import("../variables/scope_auth.zig");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const seed = @import("../../seed.zig");
const Sys = @import("../../platform/sys.zig").Sys;
const draft_store = @import("../../store/draft_store.zig");
const session_store = @import("../../store/session_store.zig");
const sse = @import("../../net/sse.zig");
const addon = @import("addon");
const runner = @import("../runner/runner.zig");
const parked = @import("parked.zig");

// Open tabs, owned by App. A request tab holds its request's id and resolves it from the
// active workspace tree every frame, so tabs survive store reloads (pointers into the arena
// would dangle). `app.tabs` is that resolved view, rebuilt each frame.

pub const MAX = 16;
const ID = 64;

pub const OpenTab = struct {
    kind: model.Tab.Kind = .request,
    // Addon tabs only: which addon surface this tab hosts (opaque to the app; the addon maps
    // it). Distinct surfaces are distinct tabs.
    addon_surface: u8 = 0,
    // Variables tabs only: which scope they edit. scope_id lives in `rid` (a request
    // tab's id slot, reused). .workspace uses scope_id "" (the default "Variables" tab);
    // collection/folder tabs carry the node id.
    scope_type: model.Scope = .workspace,
    // The active variant being edited ("" = the scope defaults), remembered per tab.
    variant: [ID]u8 = undefined,
    variant_len: usize = 0,
    // An unsaved draft (not yet in the store/sidebar). Its `rid` is a synthetic
    // "draft-N" key so the editor pool tells drafts apart; Save persists it and
    // clears this (see convert_draft).
    draft: bool = false,
    // The draft's method, mirrored so the tab strip's chip shows it without reading
    // the draft file each frame (the workbench syncs it from the active editor; a
    // restore seeds it from the session). Meaningless for a saved tab.
    draft_method: model.Method = .GET,
    // The draft's protocol, mirrored (like draft_method) so the strip chip shows the right badge
    // (HTTP verb vs gRPC) without reading the draft file each frame. Meaningless for a saved tab.
    draft_protocol: model.Protocol = .http,
    // Whether a saved tab has unsaved edits (a working copy on disk), so the strip
    // shows its dirty dot even while it is inactive. The workbench refreshes this for
    // the active tab each frame; open()/restore seed it from disk. Drafts never dirty.
    dirty: bool = false,
    // Whether the response kept on disk for this request was looked for since the tab opened.
    kept_checked: bool = false,
    // Its response landed while the variables key was not here yet: kept once the key arrives.
    kept_owed: bool = false,
    rid: [ID]u8 = undefined,
    rid_len: usize = 0,
    // The last send's result (request tabs), heap-owned via its own arena so the
    // pointers survive an OpenTab move (close/reorder copy the pointers by value).
    // resolve_one hands `response` to the frame's Tab; freed on re-send / close.
    response: ?*model.ResponseRecord = null,
    response_arena: ?*std.heap.ArenaAllocator = null,
    // A live Server-Sent Events stream (mutually exclusive with `response`): the worker appends
    // events, the response panel snapshots it each frame. Retired (stopped + reaped) on free.
    sse: ?*sse.SseStream = null,
    // Set when `response` was loaded from a saved example; its `name` lives in
    // response_arena, so it is cleared whenever the response is freed/replaced.
    viewing_example: ?model.Tab.ViewingExample = null,

    pub fn request_id(self: *const OpenTab) []const u8 {
        return self.rid[0..self.rid_len];
    }
    pub fn variant_id(self: *const OpenTab) []const u8 {
        return self.variant[0..self.variant_len];
    }
    pub fn free_response(self: *OpenTab, gpa: std.mem.Allocator) void {
        if (self.response_arena) |ar| {
            ar.deinit();
            gpa.destroy(ar);
        }
        self.response = null;
        self.response_arena = null;
        self.kept_owed = false; // nothing left to keep
        self.viewing_example = null; // its name lived in the freed arena
        if (self.sse) |s| {
            sse.retire(s); // its worker may still be running; retire frees it once that exits
            self.sse = null;
        }
    }
    pub fn set(self: *OpenTab, id: []const u8) void {
        const n = @min(id.len, ID);
        @memcpy(self.rid[0..n], id[0..n]);
        self.rid_len = n;
    }
};

pub fn tab_limit_toast(app: *App) void {
    app.toast("Tab limit reached (16). Close a tab to open another.", .default);
}

// Open a request tab, or focus it if already open.
pub fn open(app: *App, request_id: []const u8) void {
    app.nav_open_request = true; // a tree tap opened a request: the mobile shell drills in
    for (app.open_tabs[0..app.open_count], 0..) |*t, i| {
        if (t.kind == .request and std.mem.eql(u8, t.request_id(), request_id)) {
            app.active_tab = i;
            return;
        }
    }
    if (app.open_count >= MAX) return tab_limit_toast(app);
    app.open_tabs[app.open_count] = .{ .kind = .request };
    app.open_tabs[app.open_count].set(request_id);
    // A working copy on disk means this request was left with unsaved edits (a prior
    // session, or it is still open elsewhere): show the dot and let ensure hydrate.
    app.open_tabs[app.open_count].dirty = draft_store.exists(app.sys, request_id);
    app.active_tab = app.open_count;
    app.open_count += 1;
    reveal_end(app);
}

// Open (or focus) an example's request tab and load the saved example into its response
// pane, flagged as a viewed example (drives the banner). Replaces any live response shown
// on that tab: clicking an example is "show me what I saved".
pub fn open_example(app: *App, example_id: []const u8) void {
    const hit = app.store.find_example(example_id) orelse return;
    app.collections.select(hit.request_id);
    open(app, hit.request_id);
    if (app.active_tab >= app.open_count) return;
    const t = &app.open_tabs[app.active_tab];
    if (!std.mem.eql(u8, t.request_id(), hit.request_id)) return; // open() hit the tab cap
    // Build the new response in a fresh arena before freeing the old one: freeing first can
    // let the allocator hand the new record the same address, and the response view keys its
    // reseed on the pointer changing, so switching between two examples would show stale body.
    const ar = app.sys.gpa.create(std.heap.ArenaAllocator) catch return;
    ar.* = std.heap.ArenaAllocator.init(app.sys.gpa);
    const a = ar.allocator();
    const rec = build_example_record(a, hit.example) catch {
        ar.deinit();
        app.sys.gpa.destroy(ar);
        return;
    };
    const marker: model.Tab.ViewingExample = .{
        .id = a.dupe(u8, hit.example.id) catch "",
        .name = a.dupe(u8, hit.example.name) catch "",
        .captured_at = hit.example.captured_at,
    };
    t.free_response(app.sys.gpa);
    t.response = rec;
    t.response_arena = ar;
    t.viewing_example = marker;
}

// Drop the example banner on any tab currently viewing this example (it was just deleted).
// The response body stays; only the now-stale attribution goes.
pub fn clear_example_marker(app: *App, example_id: []const u8) void {
    for (app.open_tabs[0..app.open_count]) |*t| {
        if (t.viewing_example) |ve| {
            if (std.mem.eql(u8, ve.id, example_id)) t.viewing_example = null;
        }
    }
}

// Keep the banner name in sync when an example a tab is viewing gets renamed. The new name
// is copied into that tab's response arena so it outlives the caller's buffer.
pub fn rename_example_marker(app: *App, example_id: []const u8, new_name: []const u8) void {
    for (app.open_tabs[0..app.open_count]) |*t| {
        if (t.viewing_example) |*ve| {
            if (std.mem.eql(u8, ve.id, example_id)) {
                if (t.response_arena) |ar| ve.name = ar.allocator().dupe(u8, new_name) catch ve.name;
            }
        }
    }
}

fn build_example_record(a: std.mem.Allocator, ex: model.SavedResponse) !*model.ResponseRecord {
    const headers = try a.alloc(model.ResponseRecord.Header, ex.headers.len);
    for (ex.headers, 0..) |h, i| headers[i] = .{ .key = try a.dupe(u8, h.key), .value = try a.dupe(u8, h.value) };
    const rec = try a.create(model.ResponseRecord);
    rec.* = .{
        .status_code = ex.status,
        .status_text = try a.dupe(u8, ex.status_text),
        .duration_ms = ex.duration_ms,
        .size_bytes = ex.body.len,
        .headers = headers,
        .body_text = try a.dupe(u8, ex.body),
    };
    return rec;
}

// Clear the example marker on the active tab (the banner Close). Keeps the response
// visible; only the "this is a saved example" attribution goes away.
pub fn exit_example(app: *App) void {
    if (app.active_tab >= app.open_count) return;
    app.open_tabs[app.active_tab].viewing_example = null;
}

// Open a new unsaved draft tab. Not written to the store, so it never shows in the
// sidebar; its editable content lives at <state>/drafts/<id>.toml (blank to start,
// so it is restorable even before the first tab switch). Save opens the destination
// picker and convert_draft turns it into a normal request tab.
pub fn new_draft(app: *App) void {
    new_draft_p(app, .http);
}

// Open a fresh draft tab bound to `protocol` (chosen at creation, then immutable for the request).
pub fn new_draft_p(app: *App, protocol: model.Protocol) void {
    new_draft_seeded(app, protocol, .{});
}

pub const DraftSeed = struct { method: model.Method = .GET, url: []const u8 = "" };

// A fresh draft that starts with a method and URL, as reopening a sent request from history.
pub fn new_draft_seeded(app: *App, protocol: model.Protocol, start: DraftSeed) void {
    if (app.open_count >= MAX) return tab_limit_toast(app);
    var buf: [ID]u8 = undefined;
    const id = next_draft_id(app.sys, &app.draft_seq, &buf) orelse return;
    app.open_tabs[app.open_count] = .{ .kind = .request, .draft = true, .draft_protocol = protocol };
    app.open_tabs[app.open_count].set(id);
    app.active_tab = app.open_count;
    app.open_count += 1;
    var draft_req = model.Request.blank;
    draft_req.protocol = protocol;
    draft_req.method = start.method;
    draft_req.url = start.url;
    app.open_tabs[app.open_count - 1].draft_method = start.method;
    draft_store.save(app.sys, id, draft_req);
    session_save(app); // track the draft immediately, not just on clean exit
    reveal_end(app);
}

// Every workspace keeps its drafts in one folder, and only the open one's have moved `seq` along:
// an id with a file there belongs to a draft of another. So may one still listed without a file,
// as after a crash, and removing that workspace deletes what it lists.
fn next_draft_id(sys: Sys, seq: *u32, buf: []u8) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const listed = session_store.load(sys, arena.allocator());
    for (0..DRAFT_IDS_TRIED) |_| {
        seq.* +%= 1;
        const id = std.fmt.bufPrint(buf, "draft-{d}", .{seq.*}) catch return null;
        if (!draft_store.exists(sys, id) and !session_store.lists_draft(listed, id, "")) return id;
    }
    return null;
}
const DRAFT_IDS_TRIED = 1 << 16;

// True when the active tab is an unsaved draft (Save should pick a destination).
pub fn active_is_draft(app: *const App) bool {
    return app.active_tab < app.open_count and app.open_tabs[app.active_tab].draft;
}

// Turn a draft tab into a saved request tab in place, after Save persisted it: drop
// its draft file and tell the editor pool to stop treating the loaded tab as a
// draft (else the next reseed would re-flush an orphan file).
pub fn convert_draft(app: *App, index: usize, request_id: []const u8) void {
    if (index >= app.open_count) return;
    if (app.open_tabs[index].draft) draft_store.delete(app.sys, app.open_tabs[index].request_id());
    app.open_tabs[index].draft = false;
    app.open_tabs[index].dirty = false; // just saved to the store: clean
    app.open_tabs[index].set(request_id);
    app.editors.mark_saved();
    session_save(app); // the tab is a saved request now, not a draft uid
}

// Open (or focus) the variables tab for a scope. .workspace is the single default
// tab (scope_id ""); a collection/folder gets its own tab keyed by (scope_type, id).
pub fn open_variables(app: *App, scope_type: model.Scope, scope_id: []const u8) void {
    for (app.open_tabs[0..app.open_count], 0..) |*t, i| {
        if (t.kind == .variables and t.scope_type == scope_type and std.mem.eql(u8, t.request_id(), scope_id)) {
            app.active_tab = i;
            return;
        }
    }
    if (app.open_count >= MAX) return;
    app.open_tabs[app.open_count] = .{ .kind = .variables, .scope_type = scope_type };
    app.open_tabs[app.open_count].set(scope_id);
    app.active_tab = app.open_count;
    app.open_count += 1;
    reveal_end(app);
}

// A collection's or folder's settings tab, at its Auth section.
pub fn open_scope_auth(app: *App, scope_type: model.Scope, scope_id: []const u8) void {
    std.debug.assert(scope_type == .collection or scope_type == .folder);
    open_variables(app, scope_type, scope_id);
    app.vars_panel.section = .auth;
    app.nav_open_request = true; // the phone shell drills into the page, as for a request
}

// Open (or focus) the addon's singleton pane tab. Not backed
// by a workspace entity: one addon tab, id "addon".
pub fn open_addon(app: *App, surface: u8) void {
    app.nav_open_request = true; // the mobile shell drills into the page, as for a request
    for (app.open_tabs[0..app.open_count], 0..) |*t, i| {
        if (t.kind == .addon and t.addon_surface == surface) {
            app.active_tab = i;
            return;
        }
    }
    if (app.open_count >= MAX) return;
    app.open_tabs[app.open_count] = .{ .kind = .addon, .addon_surface = surface };
    app.active_tab = app.open_count;
    app.open_count += 1;
    reveal_end(app);
}

// Open (or focus) the Runner tab. There is one; it shows the collection or folder picked last.
pub fn open_runner(app: *App) void {
    for (app.open_tabs[0..app.open_count], 0..) |*t, i| {
        if (t.kind == .runner) {
            app.active_tab = i;
            app.nav_open_request = true; // the phone shell drills into the page, as for a request
            return;
        }
    }
    if (app.open_count >= MAX) return tab_limit_toast(app);
    app.nav_open_request = true;
    app.open_tabs[app.open_count] = .{ .kind = .runner };
    app.active_tab = app.open_count;
    app.open_count += 1;
    reveal_end(app);
}

// Set the active variables tab's variant ("" = defaults). No-op on a non-variables tab.
pub fn set_active_variant(app: *App, variant_id: []const u8) void {
    if (app.active_tab >= app.open_count) return;
    const t = &app.open_tabs[app.active_tab];
    if (t.kind != .variables) return;
    const n = @min(variant_id.len, t.variant.len);
    @memcpy(t.variant[0..n], variant_id[0..n]);
    t.variant_len = n;
}

// A new tab appends at the end; jump the strip's pan there so it is visible.
// The kit clamps the excess to its real max on the next render.
fn reveal_end(app: *App) void {
    app.tab_scroll_x = 1e9;
}

// The user-facing tab close (the strip X and the context-menu Close). Prompts to
// save when the tab holds unsaved work (a dirty saved request, or a draft with typed
// content), else closes at once. The tab is activated first so the confirm's Save /
// Discard act on the editor pool. Bulk closes (all/others/left/right) skip the prompt.
pub fn request_close(app: *App, index: usize) void {
    if (index >= app.open_count) return;
    if (has_unsaved(app, index)) {
        app.active_tab = index;
        app.tab_close = .{ .open = true, .index = index };
    } else close(app, index);
}

// Whether closing this tab would lose unsaved work. OpenTab.dirty carries both cases
// (a saved tab's working copy, or a draft's typed content), kept current by the
// workbench for the active tab and seeded on open/restore for the rest.
fn has_unsaved(app: *const App, index: usize) bool {
    const t = &app.open_tabs[index];
    return t.kind == .request and t.dirty;
}

pub fn close(app: *App, index: usize) void {
    if (index >= app.open_count) return;
    const closing = app.open_tabs[index]; // a value copy: its id survives the shift below
    if (closing.kind == .variables) scope_auth.commit(app); // an auth edit still in its field
    if (closing.kind == .runner) runner.closed(app);
    // Drop the tab's on-disk working copy: a draft's own file, or a saved tab's
    // unsaved-edit copy (a no-op if it has none). Closing discards unsaved edits.
    // forget_if_loaded first, so the next switch's outgoing-flush can't rewrite it.
    if (closing.kind == .request) {
        app.save_queued.forget(closing.request_id());
        app.editors.forget_if_loaded(closing.request_id());
        draft_store.delete(app.sys, closing.request_id());
        app.open_tabs[index].free_response(app.sys.gpa); // drop the last send's result
    }
    var i = index;
    while (i + 1 < app.open_count) : (i += 1) app.open_tabs[i] = app.open_tabs[i + 1];
    app.active_tab = active_after_close(app.active_tab, app.open_count, index);
    app.open_count -= 1;
}

// The active tab once the tab at `index` of `count` has closed: the same one where it moved
// to, else the one that took the closed one's place, else the last.
pub fn active_after_close(active: usize, count: usize, index: usize) usize {
    std.debug.assert(count > 0);
    std.debug.assert(index < count);
    const left = count - 1;
    if (left == 0) return 0;
    if (active >= left) return left - 1;
    if (active > index) return active - 1;
    return active;
}

test "a new draft never takes the id of another workspace's draft" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    const io = std.Io.Threaded.global_single_threaded.io();
    var dirbuf: [64]u8 = undefined;
    const home = @import("../../store/test_dir.zig").path(io, "dover-draft-ids", &dirbuf);
    var line: [256]u8 = undefined;
    const text = try std.fmt.bufPrintSentinel(&line, "DOVER_HOME={s}", .{home}, 0);
    var block: [2]?[*:0]const u8 = .{ text.ptr, null };
    const sys: Sys = .{ .gpa = std.testing.allocator, .io = io, .env = .{ .block = .{ .slice = block[0..1 :null] } } };
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    draft_store.save(sys, "draft-1", model.Request.blank);
    draft_store.save(sys, "draft-2", model.Request.blank);
    session_store.save(sys, "ws_a", 0, &.{.{ .kind = .request, .id = "draft-3", .draft = true }}); // no file
    var seq: u32 = 0;
    var buf: [ID]u8 = undefined;
    try std.testing.expectEqualStrings("draft-4", next_draft_id(sys, &seq, &buf).?);
    try std.testing.expectEqual(@as(u32, 4), seq);
}

test "closing a tab keeps the active one, or hands over to the next, or the last" {
    try std.testing.expectEqual(@as(usize, 0), active_after_close(0, 1, 0)); // none left
    try std.testing.expectEqual(@as(usize, 1), active_after_close(2, 4, 0)); // moved down
    try std.testing.expectEqual(@as(usize, 1), active_after_close(1, 4, 3)); // stays
    try std.testing.expectEqual(@as(usize, 1), active_after_close(1, 4, 1)); // the next one
    try std.testing.expectEqual(@as(usize, 2), active_after_close(3, 4, 3)); // the last closed
}

// Close every tab (the all-tabs popover footer).
pub fn close_all(app: *App) void {
    while (app.open_count > 0) close(app, app.open_count - 1);
}

// Close every tab except `index` (the context-menu "Close Others").
pub fn close_others(app: *App, index: usize) void {
    if (index >= app.open_count) return;
    close_right(app, index);
    close_left(app, index);
}

pub fn close_left(app: *App, index: usize) void {
    if (index >= app.open_count) return;
    var n = index;
    while (n > 0) : (n -= 1) close(app, 0);
}

pub fn close_right(app: *App, index: usize) void {
    if (index >= app.open_count) return;
    while (app.open_count > index + 1) close(app, app.open_count - 1);
}

// Reorder (the strip's drag-to-reorder): lift `from` and re-insert it at `to`.
// The active tab follows its request, wherever it lands.
pub fn move(app: *App, from: usize, to: usize) void {
    if (from >= app.open_count or to >= app.open_count or from == to) return;
    const lifted = app.open_tabs[from];
    if (from < to) {
        var i = from;
        while (i < to) : (i += 1) app.open_tabs[i] = app.open_tabs[i + 1];
    } else {
        var i = from;
        while (i > to) : (i -= 1) app.open_tabs[i] = app.open_tabs[i - 1];
    }
    app.open_tabs[to] = lifted;
    if (app.active_tab == from) {
        app.active_tab = to;
    } else if (from < to and app.active_tab > from and app.active_tab <= to) {
        app.active_tab -= 1;
    } else if (to < from and app.active_tab >= to and app.active_tab < from) {
        app.active_tab += 1;
    }
}

// Before the tree swaps: each tab's last response waits for a switch back to `ws`. Kept on
// disk, it comes back from there, so memory lets go; otherwise it is held for the run.
pub fn park_responses(app: *App, ws: []const u8) void {
    std.debug.assert(app.open_count <= MAX);
    std.debug.assert(ws.len > 0);
    for (app.open_tabs[0..app.open_count]) |*t| {
        if (app.settings.keep_responses) t.free_response(app.sys.gpa) else parked.park(app.sys.gpa, ws, t);
    }
}

// The unsaved drafts of a strip about to go. A workspace that never opened keeps no list of its
// tabs, so they move to the one that opens next.
pub const Drafts = struct {
    tabs: [MAX]struct { id: [ID]u8, len: usize, method: model.Method, protocol: model.Protocol } = undefined,
    n: usize = 0,

    pub fn take(self: *Drafts, app: *App) void {
        for (app.open_tabs[0..app.open_count]) |*t| {
            t.free_response(app.sys.gpa);
            if (t.kind != .request or !t.draft) continue;
            const id = t.request_id();
            const d = &self.tabs[self.n];
            d.len = id.len;
            d.method = t.draft_method;
            d.protocol = t.draft_protocol;
            @memcpy(d.id[0..id.len], id);
            self.n += 1;
        }
        std.debug.assert(self.n <= app.open_count);
    }
    pub fn put(self: *const Drafts, app: *App) void {
        if (self.n == 0) return;
        for (self.tabs[0..self.n]) |*d| {
            const id = d.id[0..d.len];
            if (is_open(app, id)) continue;
            if (app.open_count == MAX and !drop_saved(app)) {
                app.toast("Not every draft fit in the open tabs.", .destructive);
                break;
            }
            reopen_draft(app, id, d.method);
            app.open_tabs[app.open_count - 1].draft_protocol = d.protocol;
        }
        session_save(app);
    }
};

fn is_open(app: *const App, id: []const u8) bool {
    for (app.open_tabs[0..app.open_count]) |*t| {
        if (t.kind == .request and std.mem.eql(u8, t.request_id(), id)) return true;
    }
    return false;
}

// Closes the last tab that is neither a draft nor the active one. Its unsaved edits keep their copy
// on disk; a draft is only in its tab.
fn drop_saved(app: *App) bool {
    var i = app.open_count;
    while (i > 0) {
        i -= 1;
        if (app.open_tabs[i].draft or i == app.active_tab) continue;
        app.open_tabs[i].free_response(app.sys.gpa);
        std.mem.copyForwards(OpenTab, app.open_tabs[i .. app.open_count - 1], app.open_tabs[i + 1 .. app.open_count]);
        app.open_count -= 1;
        if (app.active_tab > i) app.active_tab -= 1;
        return true;
    }
    return false;
}

test "drafts move to another strip once each, and a saved tab makes room" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    app.sys = .{ .gpa = gpa, .io = std.testing.io, .env = std.process.Environ.empty };
    for ([_][]const u8{ "draft-1", "r", "draft-2" }, 0..) |id, i| {
        app.open_tabs[i] = .{ .kind = .request, .draft = i != 1, .draft_protocol = .grpc };
        app.open_tabs[i].set(id);
    }
    app.open_count = 3;
    var drafts: Drafts = .{};
    drafts.take(app);
    try std.testing.expectEqual(@as(usize, 2), drafts.n);

    for (app.open_tabs[0..MAX], 0..) |*t, i| {
        var buf: [8]u8 = undefined;
        t.* = .{ .kind = .request };
        t.set(try std.fmt.bufPrint(&buf, "s{d}", .{i}));
    }
    app.open_tabs[0] = .{ .kind = .request, .draft = true };
    app.open_tabs[0].set("draft-1");
    app.open_count = MAX;
    app.active_tab = MAX - 1;
    drafts.put(app);
    try std.testing.expectEqual(MAX, app.open_count);
    try std.testing.expectEqualStrings("s15", app.open_tabs[app.active_tab].request_id());
    try std.testing.expectEqualStrings("s13", app.open_tabs[MAX - 3].request_id());
    try std.testing.expectEqualStrings("draft-2", app.open_tabs[MAX - 1].request_id());
    try std.testing.expect(app.open_tabs[MAX - 1].draft_protocol == .grpc);

    for (app.open_tabs[0..MAX]) |*o| o.draft = true;
    try std.testing.expect(!drop_saved(app));
}

pub fn reset(app: *App) void {
    app.open_count = 0;
    app.active_tab = 0;
}

// Close any request tab whose request no longer exists in the tree (after a delete
// removes it, or a delete of its containing folder/collection).
pub fn prune(app: *App) void {
    var i: usize = 0;
    while (i < app.open_count) {
        const t = &app.open_tabs[i];
        if (t.kind == .request and !t.draft and !request_exists(app.workspace, t.request_id())) {
            close(app, i); // close shifts entries down, so don't advance i
        } else {
            i += 1;
        }
    }
}

fn request_exists(ws: *const model.Workspace, rid: []const u8) bool {
    for (ws.collections) |*c| {
        if (exists_in(c.requests, c.folders, rid)) return true;
    }
    return false;
}

fn exists_in(requests: []const model.Request, folders: []const model.Folder, rid: []const u8) bool {
    for (requests) |*r| if (std.mem.eql(u8, r.id, rid)) return true;
    for (folders) |*folder| if (exists_in(folder.requests, folder.folders, rid)) return true;
    return false;
}

// A collection or folder variables tab only while that node is in this tree: a session saved
// under the wrong workspace (or a node deleted by a sync) would show a tab for nothing.
fn scope_exists(ws: *const model.Workspace, scope: model.Scope, id: []const u8) bool {
    return switch (scope) {
        .collection, .folder => scope_name(ws, id) != null,
        .workspace, .environment => true,
    };
}

test "a restored variables tab needs its collection or folder in this workspace" {
    const folders = [_]model.Folder{.{ .id = "f1", .name = "Posts" }};
    const cols = [_]model.Collection{.{ .id = "c1", .name = "API", .folders = &folders }};
    const ws: model.Workspace = .{ .id = "ws", .name = "W", .collections = &cols };
    try std.testing.expect(scope_exists(&ws, .collection, "c1"));
    try std.testing.expect(scope_exists(&ws, .folder, "f1"));
    try std.testing.expect(!scope_exists(&ws, .collection, "c-elsewhere"));
    try std.testing.expect(scope_exists(&ws, .workspace, ""));
}

// The name of a collection/folder by id, for a scoped variables tab's title.
fn scope_name(ws: *const model.Workspace, id: []const u8) ?[]const u8 {
    for (ws.collections) |c| {
        if (std.mem.eql(u8, c.id, id)) return c.name;
        if (folder_name(c.folders, id)) |n| return n;
    }
    return null;
}
fn folder_name(folders: []const model.Folder, id: []const u8) ?[]const u8 {
    for (folders) |fo| {
        if (std.mem.eql(u8, fo.id, id)) return fo.name;
        if (folder_name(fo.folders, id)) |n| return n;
    }
    return null;
}

// The demo tabs (the seed workspace's), resolved from the seed tabs' request ids.
pub fn seed_demo(app: *App) void {
    reset(app);
    for (seed.tabs) |st| switch (st.kind) {
        .request => if (st.request) |r| open(app, r.id),
        .variables => open_variables(app, .workspace, ""),
        .addon, .runner => {}, // the seed opens neither
    };
    app.active_tab = 0;
    app.tab_scroll_x = 0; // start at the front; open() panned to the end per tab
}

// Persist the active workspace's open tabs + active index for next launch.
pub fn session_save(app: *App) void {
    if (!app.store_ok) return;
    const ws = (app.registry.active_entry() orelse return).id.slice();
    var buf: [MAX]session_store.Tab = undefined;
    // Addon and Runner tabs are transient: they are not persisted, and the
    // saved active index is remapped past any that precede it.
    var n: usize = 0;
    var active: usize = 0;
    for (app.open_tabs[0..app.open_count], 0..) |*t, i| {
        if (t.kind == .addon or t.kind == .runner) continue;
        if (i <= app.active_tab) active = n;
        buf[n] = .{
            .kind = if (t.kind == .variables) .variables else .request,
            .id = t.request_id(),
            .draft = t.draft,
            .method = @tagName(t.draft_method),
            .scope = @tagName(t.scope_type),
            .variant = t.variant_id(),
        };
        n += 1;
    }
    session_store.save(app.sys, ws, active, buf[0..n]);
}

// Reopen the active workspace's saved tabs (its bucket in the session file).
// Returns false (the caller seeds or blanks the tabs) when that workspace has no
// bucket, or every saved tab in it is gone.
pub fn restore_session(app: *App) bool {
    if (!app.store_ok) return false;
    const ws = (app.registry.active_entry() orelse return false).id.slice();
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const s = session_store.bucket(app.sys, arena.allocator(), ws) orelse return false;
    if (s.tabs.len == 0) return false;
    reset(app);
    for (s.tabs) |t| switch (t.kind) {
        .variables => if (scope_exists(app.workspace, std.meta.stringToEnum(model.Scope, t.scope) orelse .workspace, t.id)) {
            open_variables(app, std.meta.stringToEnum(model.Scope, t.scope) orelse .workspace, t.id);
            set_active_variant(app, t.variant); // the tab just opened is now active
        },
        .request => if (t.draft) reopen_draft(app, t.id, std.meta.stringToEnum(model.Method, t.method) orelse .GET) else {
            if (request_exists(app.workspace, t.id)) open(app, t.id); // drop a since-deleted request
        },
    };
    if (app.open_count == 0) return false;
    for (app.open_tabs[0..app.open_count]) |*t| parked.take(ws, t);
    app.active_tab = @min(s.active_tab, app.open_count - 1);
    app.tab_scroll_x = 0; // open() panned to the end per tab; start at the front
    return true;
}

// Reopen a persisted draft tab; its content file already exists (don't blank it).
fn reopen_draft(app: *App, uid: []const u8, method: model.Method) void {
    if (app.open_count >= MAX) return;
    app.open_tabs[app.open_count] = .{ .kind = .request, .draft = true, .draft_method = method };
    app.open_tabs[app.open_count].set(uid);
    // A restored draft is treated as having unsaved content (it was persisted for a
    // reason), so closing it prompts rather than silently discarding. The workbench
    // corrects this once the draft becomes active (empty -> no prompt).
    app.open_tabs[app.open_count].dirty = true;
    app.open_count += 1;
    // Keep draft_seq past a restored "draft-N" so a new draft can't reuse the id.
    if (std.mem.startsWith(u8, uid, "draft-")) {
        const n = std.fmt.parseInt(u32, uid["draft-".len..], 10) catch return;
        if (n > app.draft_seq) app.draft_seq = n;
    }
}

// Flush the editors' content to its tab's on-disk working copy (called on app close and
// before a workspace switch, since a tab edited but never switched away from was not flushed
// by ensure). The tab the editors hold, not the active one: a tab picked in this very frame
// is active before they hold it. A draft always flushes; a saved tab flushes only
// when it was edited and has no overflow field (mirrors the ensure switch rule).
pub fn flush_editors(app: *App) void {
    const id = app.editors.loaded_tab();
    if (id.len == 0) return;
    const t = for (app.open_tabs[0..app.open_count]) |*o| {
        if (o.kind == .request and std.mem.eql(u8, o.request_id(), id)) break o;
    } else return;
    // The dirty flag is the last frame's: what was typed in this one shows in the hash.
    const edited = app.editors.loaded_dirty or app.editors.content_hash() != app.editors.last_flush_hash;
    if (!t.draft and (!edited or app.editors.loaded_overflow)) return;
    app.editors.save_copy(app.sys, id);
}

// The display title for open tab `index`, resolved fresh against the current tree (a
// workspace reload since the frame began leaves nothing stale here). Empty when out of range.
pub fn resolve_title(f: *Frame, app: *App, index: usize) []const u8 {
    if (index >= app.open_count) return "";
    return resolve_one(f, app, &app.open_tabs[index]).title;
}

// Rebuild the resolved model.Tab slice for this frame. App.begin_frame calls it before the
// overlay builds, and tick again after its polls (a sync may reload the tree).
pub fn resolve_all(f: *Frame, app: *App) []const model.Tab {
    const out = f.arena.alloc(model.Tab, app.open_count) catch return &.{};
    for (app.open_tabs[0..app.open_count], 0..) |*t, i| out[i] = resolve_one(f, app, t);
    return out;
}

fn resolve_one(f: *Frame, app: *App, t: *const OpenTab) model.Tab {
    if (t.kind == .addon) {
        const id = std.fmt.allocPrint(f.arena, "addon-{d}", .{t.addon_surface}) catch "addon";
        return .{ .id = id, .kind = .addon, .title = addon.pane_title(app, t.addon_surface) };
    }
    if (t.kind == .runner) return .{ .id = "runner", .kind = .runner, .title = runner.TITLE };
    if (t.kind == .variables) {
        const sid = t.request_id();
        const title = if (t.scope_type == .workspace) "Variables" else scope_name(app.workspace, sid) orelse "Variables";
        const id = std.fmt.allocPrint(f.arena, "vars-{s}-{s}", .{ @tagName(t.scope_type), sid }) catch "tab-variables";
        return .{ .id = id, .kind = .variables, .title = title, .scope_type = t.scope_type, .scope_id = sid, .variant_id = t.variant_id() };
    }
    const rid = t.request_id();
    if (t.draft) {
        // Not in the tree by design; render the blank editable request. The strip
        // chip follows the draft's method (mirrored on the OpenTab).
        return .{ .id = rid, .kind = .request, .draft = true, .title = "Untitled Request", .method = t.draft_method, .protocol = t.draft_protocol, .request = &model.Request.blank, .response = t.response, .sse = t.sse, .viewing_example = t.viewing_example };
    }
    if (find_request(f, app.workspace, rid)) |found| {
        return .{
            .id = rid, // stable id (into the App-owned pool), so the editors key off it correctly
            .kind = .request,
            .title = found.request.name,
            .method = found.request.method,
            .protocol = found.request.protocol,
            .grpc_client_streaming = found.request.grpc.client_streaming,
            .grpc_server_streaming = found.request.grpc.server_streaming,
            .url = found.request.url,
            .crumbs = found.crumbs,
            .request = found.request,
            .dirty = t.dirty, // unsaved-edit dot, persisted per tab (see OpenTab.dirty)
            .response = t.response, // the last send's result (null until a run lands)
            .sse = t.sse,
            .viewing_example = t.viewing_example,
        };
    }
    return .{ .id = rid, .kind = .request, .title = "(unavailable)" };
}

const Found = struct { request: *const model.Request, crumbs: []const []const u8 };

fn find_request(f: *Frame, ws: *const model.Workspace, rid: []const u8) ?Found {
    for (ws.collections) |*c| {
        const trail = f.arena.dupe([]const u8, &.{c.name}) catch return null;
        if (find_in(f, c.requests, c.folders, trail, rid)) |found| return found;
    }
    return null;
}

fn find_in(f: *Frame, requests: []const model.Request, folders: []const model.Folder, trail: []const []const u8, rid: []const u8) ?Found {
    for (requests) |*r| if (std.mem.eql(u8, r.id, rid)) return .{ .request = r, .crumbs = trail };
    for (folders) |*folder| {
        const sub = append(f, trail, folder.name) orelse continue;
        if (find_in(f, folder.requests, folder.folders, sub, rid)) |found| return found;
    }
    return null;
}

fn append(f: *Frame, trail: []const []const u8, name: []const u8) ?[]const []const u8 {
    const out = f.arena.alloc([]const u8, trail.len + 1) catch return null;
    @memcpy(out[0..trail.len], trail);
    out[trail.len] = name;
    return out;
}
