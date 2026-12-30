const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const request_panel = @import("request_panel.zig");
const response_panel = @import("../response/response_panel.zig");
const crud = @import("../collections/crud.zig");
const draft_store = @import("../../store/draft_store.zig");
const paste_curl = @import("paste_curl.zig");

// Collapse the request pane down to just its header (breadcrumb 31 + URL bar 52 + sub-tabs 40); the
// section area below the sub-tabs is `.clip`ped, so it hides cleanly instead of bleeding into the
// response pane, and its sections keep their own internal scroll.
const MIN_PANE: f32 = 124;
const RESPONSE_MIN: f32 = 120;
const DEFAULT_PANE: f32 = 340; // the request-pane height once a response is present

// The request-tab workspace: the request pane over the response pane, split by a
// draggable horizontal divider. The request pane is fixed-height (app-owned) and
// the response pane grows.
pub fn view(f: *Frame, app: *App, tab: model.Tab) *Node {
    prepare(f, app, tab);
    // Root on_click blurs the URL field (a text_input does not self-blur like the
    // textareas do); a click landing on any field hits its own hitbox first, so this
    // fires only on a miss. Same pattern as the showcase Input page.
    return zigui.col(.{
        .grow = 1,
        .rect_out = &app.workbench_rect,
        .on_click = zigui.on(App, blur_editors),
        .click_ctx = app,
    }, &.{
        // shrink = 0: a tall response tab would otherwise squeeze this pane and move the divider on
        // a tab switch. The clip keeps a pane collapsed below the panel's min-height from bleeding
        // into the response pane.
        if (app.editors.loaded_stale and !tab.draft) stale_banner(f, app) else zigui.col(.{}, &.{}),
        // An add-on's own tab (a request's versions) takes the whole height while it's open; the
        // response pane and the divider come back, where they were, when another tab is picked.
        if (app.request_addon_tab)
            zigui.col(.{ .grow = 1, .clip = true }, &.{request_panel.view(f, app, tab)})
        else
            zigui.col(.{ .height = pane_h(app.request_pane_h, app.workbench_rect[3]), .shrink = 0, .clip = true }, &.{
                request_panel.view(f, app, tab),
            }),
        if (app.request_addon_tab) zigui.col(.{}, &.{}) else zigui.resize_handle(.{ .orientation = .vertical, .on_drag = zigui.on_drag(App, resize) }),
        if (app.request_addon_tab) zigui.col(.{}, &.{}) else response_panel.view(f, app, tab),
    });
}

// The request pane's height in a workbench `wh` tall: the height the divider was left at, less
// whatever a smaller window no longer has room for, so the response pane keeps its least and
// never runs over the status bar. The divider's place is kept for when the window grows again.
fn pane_h(want: f32, wh: f32) f32 {
    if (wh <= 0) return want; // the first frame, before the workbench was laid out
    return std.math.clamp(want, MIN_PANE, @max(MIN_PANE, wh - RESPONSE_MIN));
}

// Per-frame request-tab bookkeeping shared by the desktop workbench and the mobile
// request screen: seed the editors for the tab, track dirty state, and flush a
// crash-window working copy. Builds no nodes; a layout calls this first.
pub fn prepare(f: *Frame, app: *App, tab: model.Tab) void {
    _ = f;
    if (app.sync.status) |*st| {
        if (!std.mem.eql(u8, app.editors.branch(), st.branch())) app.editors.set_branch(st.branch());
    } else app.editors.branch_len = 0;
    paste_curl.check(app, tab); // before ensure, which would read a pasted command as a URL
    app.editors.ensure(app.sys, tab); // seed the request + response editors for this tab
    if (app.editors.limit_toast()) |note| app.toast(note, .destructive);
    // Only after ensure() has seeded the editors. The tab strip, drawn earlier, reads last
    // frame's value. A draft has no saved version, so it is never dirty.
    app.active_dirty = if (tab.draft) false else if (tab.request) |req| app.editors.dirty_vs(req) else false;
    // Kept on the pool for the next switch: ensure() reads them as the outgoing tab's state to
    // decide whether to write a working copy.
    app.editors.loaded_dirty = app.active_dirty;
    app.editors.loaded_overflow = app.editors.any_overflow();
    // Mirror the active tab's live state onto its OpenTab so the strip (which reads
    // app.tabs, resolved before this runs) picks it up next frame: a draft's method
    // for its chip, a saved tab's dirty flag for its dot (persisted while inactive).
    if (app.active_tab < app.open_count) {
        const ot = &app.open_tabs[app.active_tab];
        if (tab.draft) {
            ot.draft_method = app.editors.method;
            ot.draft_protocol = app.editors.protocol;
            ot.dirty = app.editors.has_content(); // a draft's "unsaved" = has typed content (drives close-confirm, not a dot)
        } else if (tab.request != null) {
            ot.dirty = app.active_dirty;
        } // else deleted: edits it had are still in its working copy, so closing still asks
    }
    // Write the working copy as soon as the content changes, so a crash loses only the last edit
    // (an app killed rather than quit, as on Android, never reaches the exit flush). An edit
    // undone back to the saved request drops the copy. A saved tab whose request is gone from
    // this tree is left alone: its copy waits for the request to come back.
    const h = app.editors.content_hash();
    if (h != app.editors.last_flush_hash and (tab.draft or tab.request != null)) {
        if (tab.draft or (app.active_dirty and !app.editors.loaded_overflow)) {
            app.editors.save_copy(app.sys, tab.id);
            app.editors.last_flush_hash = h;
        } else if (!app.active_dirty) {
            draft_store.delete(app.sys, tab.id);
            app.editors.last_flush_hash = h;
        }
    }
    // GraphQL adaptive split: until the user drags the divider, keep the response pane minimized
    // while there's no response (the "No response yet" pane is wasted space and the query wants the
    // room), then expand it once a response lands. Streaming/HTTP keep their fixed split.
    if (app.editors.protocol == .graphql and !app.request_pane_user_set) {
        const wh = app.workbench_rect[3];
        if (wh > 0) {
            const target: f32 = if (tab.response != null) DEFAULT_PANE else wh - RESPONSE_MIN;
            app.request_pane_h = std.math.clamp(target, MIN_PANE, @max(MIN_PANE, wh - RESPONSE_MIN));
        }
    }
}

// The tab's unsaved draft was made against another version of this request (another branch,
// or a build that didn't record its version). It shows, and the person says whether to keep it.
fn stale_banner(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const from = app.editors.stale_branch();
    const text = if (from.len > 0)
        std.fmt.allocPrint(f.arena, "This request changed on this branch. Your unsaved draft was made on {s}, against another version.", .{from}) catch ""
    else
        "This request may have changed since your unsaved draft was made.";
    return zigui.row(.{
        .shrink = 0,
        .cross = .center,
        .gap = .{ .px = 10 },
        .pad = .{ .px = 10 },
        .bg = zigui.mix(t.background, t.primary, 0.10),
        .name = "stale_banner",
    }, &.{
        zigui.icon(.warning, .{ .size = 14, .color = t.primary }),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{
            zigui.text(text, .{ .size = 12 }),
            zigui.text("Choose Keep Editing to save it over this branch's version, or Discard Draft.", .{ .size = 12, .muted = true }),
        }),
        zigui.button("Discard Draft", .{ .variant = .ghost, .size = .sm, .on_click = zigui.on(App, discard_stale), .ctx = app }),
        zigui.button("Keep Editing", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, keep_stale), .ctx = app }),
    });
}

// The phone's form of the stale-draft question: a card at the top of the request.
pub fn stale_card(f: *Frame, app: *App) ?*Node {
    if (!app.editors.loaded_stale) return null;
    const t = f.theme;
    const from = app.editors.stale_branch();
    const text = if (from.len > 0)
        std.fmt.allocPrint(f.arena, "This request changed since your unsaved draft was made on {s}.", .{from}) catch ""
    else
        "This request may have changed since your unsaved draft was made.";
    const btn = @import("../../core/widget/button.zig");
    return zigui.col(.{ .pad = .{ .px = 12 } }, &.{zigui.col(.{
        .gap = .{ .px = 10 },
        .pad = .{ .px = 14 },
        .radius = 14,
        .bg = zigui.mix(t.background, t.primary, 0.12),
        .name = "stale_card",
    }, &.{
        zigui.row(.{ .gap = .{ .px = 8 }, .cross = .flex_start }, &.{
            zigui.icon(.warning, .{ .size = 16, .color = t.primary }),
            zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{
                zigui.text(text, .{ .size = 14 }),
                zigui.text("Choose Keep Editing to save it over this version, or Discard Draft.", .{ .size = 13, .muted = true }),
            }),
        }),
        zigui.row(.{ .gap = .{ .px = 8 } }, &.{
            zigui.col(.{ .grow = 1, .basis = 0 }, &.{btn.button("Discard Draft", .{ .variant = .outline, .on_click = zigui.on(App, discard_stale), .ctx = app })}),
            zigui.col(.{ .grow = 1, .basis = 0 }, &.{btn.button("Keep Editing", .{ .variant = .default, .on_click = zigui.on(App, keep_stale), .ctx = app })}),
        }),
    })});
}

fn stale_tab_id(app: *App) ?[]const u8 {
    if (app.active_tab >= app.open_count) return null;
    return app.open_tabs[app.active_tab].request_id();
}

fn keep_stale(app: *App) void {
    const id = stale_tab_id(app) orelse return;
    app.editors.keep_stale(app.sys, id);
}

fn discard_stale(app: *App) void {
    const id = stale_tab_id(app) orelse return;
    app.editors.discard_stale(app.sys, id);
    if (app.active_tab < app.open_count) app.open_tabs[app.active_tab].dirty = false;
}

fn blur_editors(app: *App) void {
    app.editors.blur();
    // A click that misses the inline rename field commits it.
    // Fires between frames, so the store reload here is safe.
    if (app.crud.inline_open) crud.commit_inline(app);
}

// The handle reports window-space y; the request pane's height is that y minus the
// workbench's top, clamped so neither pane collapses.
fn resize(app: *App, _: f32, y: f32) void {
    const top = app.workbench_rect[1];
    const h = app.workbench_rect[3];
    app.request_pane_h = std.math.clamp(y - top, MIN_PANE, @max(MIN_PANE, h - RESPONSE_MIN));
    app.request_pane_user_set = true; // the user took control: stop auto-sizing
}

test "a request pane left tall gives way when the window shrinks, and comes back when it grows" {
    try std.testing.expectEqual(@as(f32, 700), pane_h(700, 1000));
    try std.testing.expectEqual(@as(f32, 480 - RESPONSE_MIN), pane_h(700, 480));
    try std.testing.expectEqual(MIN_PANE, pane_h(700, 100));
    try std.testing.expectEqual(@as(f32, 340), pane_h(340, 0));
}
