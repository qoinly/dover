// The mobile (Android/iOS) shell: a bottom tab bar over tab-root screens, with a native
// push/pop navigator for detail screens, as each platform's own apps navigate. Tapping a
// request pushes a Request screen with a bar and Back (Android Back or the iOS swipe pops it);
// the tab bar shows only at a tab root. Screens reuse the desktop views. App.tick runs the
// shared per-frame work; this builds only the mobile tree over the state it leaves.
const dvex_dialog = @import("../modules/environments/dvex_dialog.zig");
const share_image = @import("../modules/response/share_image.zig");
const watch_sheet = @import("../modules/response/watch_sheet.zig");
const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const file_prompt = @import("../modules/request/file_prompt.zig");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;
const tree_node = @import("../modules/collections/tree_node.zig");
const workbench = @import("../modules/request/workbench.zig");
const fragments_editor = @import("../modules/request/fragments_editor.zig");
const scope_auth = @import("../modules/variables/scope_auth.zig");
const scope_screen = @import("scope_screen.zig");
const collections_list = @import("collections_list.zig");
const scripts_mod = @import("../modules/request/scripts.zig");
const assert_editor = @import("../modules/request/assert_editor.zig");
const url_bar = @import("../modules/request/url_bar.zig");
const request_save = @import("../modules/request/save.zig");
const request_panel = @import("../modules/request/request_panel.zig");
const response_panel = @import("../modules/response/response_panel.zig");
const env_screen = @import("env_screen.zig");
const collections_browser = @import("collections_browser.zig");
const platform = @import("platform.zig");
const overlay = @import("../core/shell/overlay.zig");
const focus_mode = @import("focus_mode.zig");
const find = @import("../core/widget/find.zig");
const history_screen = @import("history_screen.zig");
const code_screen = @import("code_screen.zig");
const live_screen = @import("live_screen.zig");
const settings_screen = @import("settings_screen.zig");
const tabs = @import("../modules/tabs/tabs.zig");
const runner = @import("../modules/runner/runner.zig");
const runner_screen = @import("runner_screen.zig");
const net_send = @import("../net/send.zig");
const empty_state = @import("../core/shell/empty_state.zig");
const switcher = @import("../modules/workspaces/switcher.zig");
const workspace_wait = @import("../modules/workspaces/wait_dialog.zig");
const haptic = @import("haptic.zig");
const launchpad = @import("launchpad.zig");
const model = @import("../model/root.zig");
const color_maps = @import("../core/theme/color_maps.zig");
const addon = @import("addon");
const workspace_sheet = @import("workspace_sheet.zig");
const search_screen = @import("search_screen.zig");
const crud = @import("../modules/collections/crud.zig");
const fonts = @import("../core/theme/fonts.zig");
const var_complete = @import("../modules/request/var_complete.zig");
const completion = @import("../modules/request/completion.zig");
const tests_view = @import("../modules/response/tests_view.zig");
const format = @import("../modules/response/format.zig");

const Tab = enum(usize) { collections, environments, history, settings };

const items = [_]zigui.adaptive.TabBarItem{
    .{ .icon = .folder, .label = "Collections" },
    .{ .icon = .layers, .label = "Envs" }, // the page title keeps the full name
    .{ .icon = .clock, .label = "History" },
    .{ .icon = .gear, .label = "Settings" },
};

var nav: zigui.NavStack = .{};
var tab: usize = 0;
var bar: zigui.adaptive.TabBarState = .{};
var scroll_collections: zigui.ScrollState = .{};
var scroll_environments: zigui.ScrollState = .{};
var scroll_history: zigui.ScrollState = .{};
var scroll_settings: zigui.ScrollState = .{};
var scroll_theme: zigui.ScrollState = .{};

var started = false;

fn root_route(t: usize) []const u8 {
    return switch (@as(Tab, @fromBackingInt(@intCast(t)))) {
        .collections => "collections",
        .environments => "environments",
        .history => "history",
        .settings => "settings",
    };
}
fn root_title(t: usize) []const u8 {
    return switch (@as(Tab, @fromBackingInt(@intCast(t)))) {
        .collections => "Collections",
        .environments => "Environments",
        .history => "History",
        .settings => "Settings",
    };
}

fn select(app: *App, i: usize) void {
    env_screen.flush(app); // persist any in-progress env value edit before leaving the tab
    if (i != tab) {
        if (platform.is_material) tab_fade_t0 = -1; // stamp on the next frame
    }
    if (i != tab) close_search(app); // the search belongs to Collections and holds an index
    tab = i;
    nav.go(root_route(i), root_title(i));
}

// Material's fade-through on a bottom-tab switch (iOS switches tabs instantly): the new
// tab's content fades in from the background.
const TAB_FADE_S: f64 = 0.15;
var tab_fade_t0: f64 = 0;
var tab_fading = false;

fn tab_content(f: *Frame, content: *Node) *Node {
    if (tab_fade_t0 < 0) {
        tab_fade_t0 = f.time;
        tab_fading = true;
    }
    if (!tab_fading) return content;
    const t: f32 = @floatCast(@min((f.time - tab_fade_t0) / TAB_FADE_S, 1.0));
    if (t >= 1) {
        tab_fading = false;
        return content;
    }
    zigui.animate_motion(); // a fade across the page: motion, run at the panel's top rate
    // ease-out: the new tab shows quickly, then settles
    return zigui.layers(&.{ content, zigui.fade_veil(f.theme.background, 1 - t * (2 - t)) });
}

// First-frame setup: touch sizing, and swallow any request-open the session restore did
// at boot so the app opens at the tab root (not drilled into a Request screen).
fn seed_shown(app: *App) void {
    if (started) return;
    started = true;
    tree_node.row_h = 48; // touch-height collection rows on mobile (desktop stays 26)
    tree_node.mobile_style = true; // method as a tinted badge instead of the dense desktop label
    app.nav_open_request = false; // ignore the boot-time open; only user taps drill in
}

// A tree tap opened a request (tabs.open set the flag): drill into the Request screen.
// Flag-driven so re-tapping the already-active request still drills in.
fn maybe_push_request(app: *App) void {
    if (!app.nav_open_request) return;
    app.nav_open_request = false;
    if (app.active_tab >= app.tabs.len) return;
    const t = app.tabs[app.active_tab];
    if (t.kind == .addon) {
        const surface = app.open_tabs[app.active_tab].addon_surface;
        if (!std.mem.eql(u8, nav.current(), "addon")) nav.push("addon", addon.pane_title(app, surface));
        return;
    }
    if (t.kind == .runner) {
        if (!std.mem.eql(u8, nav.current(), runner.ROUTE)) nav.push(runner.ROUTE, runner.TITLE);
        return;
    }
    if (t.kind == .variables) {
        const containers = t.scope_type == .collection or t.scope_type == .folder;
        const title = if (!containers) "Workspace Variables" else if (t.title.len > 0) t.title else "Settings";
        // A request's Auth Edit goes straight to the auth; Settings opens the scope's page.
        const route = if (containers and app.vars_panel.section == .auth) scope_auth.ROUTE else scope_screen.ROUTE;
        if (!std.mem.eql(u8, nav.current(), route)) nav.push(route, title);
        return;
    }
    if (t.kind != .request) return;
    const title = if (t.request) |r| (if (r.name.len > 0) r.name else "Request") else "Request";
    if (!std.mem.eql(u8, nav.current(), "request")) nav.push("request", title);
}

fn is_runner_route(route: []const u8) bool {
    return std.mem.eql(u8, route, runner.ROUTE) or std.mem.eql(u8, route, runner.RESULTS_ROUTE) or
        std.mem.eql(u8, route, runner.DETAIL_ROUTE);
}

// A page the Runner asked for (its results once a run starts, a request's detail): pushed
// over its options. Asked for again while shown, the results stay; from a detail they are
// back under it.
fn runner_nav(app: *App) void {
    const want = app.runner.want orelse return;
    app.runner.want = null;
    if (!runner_up(app)) return;
    const here = nav.current();
    switch (want) {
        .options => {},
        .results => if (std.mem.eql(u8, here, runner.DETAIL_ROUTE)) nav.pop() else if (!std.mem.eql(u8, here, runner.RESULTS_ROUTE))
            nav.push(runner.RESULTS_ROUTE, runner_screen.results_title(app)),
        .detail => if (!std.mem.eql(u8, here, runner.DETAIL_ROUTE)) nav.push(runner.DETAIL_ROUTE, runner_screen.detail_title(app)),
    }
}

// An addon or Runner page on the phone's stack with its tab gone (closed in the panes, then
// folded): popped, or it would draw an empty page under its title.
fn drop_gone_page(app: *App) void {
    const on_addon = std.mem.eql(u8, nav.current(), "addon");
    const on_runner = is_runner_route(nav.current());
    if (!on_addon and !on_runner) return;
    if (on_addon and addon_surface(app) != null) return;
    if (on_runner and runner_up(app)) return;
    std.debug.assert(nav.depth > 1); // a pushed page, never the root
    nav.pop();
    std.debug.assert(nav.depth >= 1);
}

// Set each frame: whether we are in the expanded two-pane layout, so the click handlers
// (which have no Frame) know not to drive the single-pane navigator.
var two_pane = false;
const TWO_PANE_MIN_H: f32 = 480;

// iOS renders the body edge to edge and leaves the safe area to the app, where Android carves
// it off first. Inset the same way here (top and sides always, the bottom unless the layout
// asked to run beneath the navigation bar), so both platforms lay out alike.
pub fn body(f: *Frame, app: *App) *Node {
    show_sent(app);
    sync_fragments(f, app);
    open_script_page(app);
    drop_gone_container(app);
    g_to_bottom = false;
    g_under_nav = false;
    g_scroll_top = 0;
    g_page_bg = null;
    const content = body_content(f, app);
    if (builtin.os.tag != .ios) return content;
    const top = if (g_under_nav) 0 else f.body.origin.y;
    const left = f.body.origin.x;
    const right = f.size.width - (f.body.origin.x + f.body.size.width);
    const bottom = if (g_to_bottom) 0 else f.size.height - (f.body.origin.y + f.body.size.height);
    std.debug.assert(left >= 0);
    std.debug.assert(right >= 0);
    std.debug.assert(bottom >= 0);
    return zigui.col(.{ .grow = 1, .bg = g_page_bg orelse f.theme.background }, &.{
        zigui.col(.{ .height = top, .shrink = 0 }, &.{}),
        zigui.row(.{ .grow = 1 }, &.{
            zigui.col(.{ .width = left, .shrink = 0 }, &.{}),
            zigui.col(.{ .grow = 1 }, &.{content}),
            zigui.col(.{ .width = right, .shrink = 0 }, &.{}),
        }),
        zigui.col(.{ .height = bottom, .shrink = 0 }, &.{}),
    });
}

// Set when this frame's layout runs beneath the navigation bar (extend_body_to_bottom).
var g_to_bottom = false;
// Set when the page runs under the floating iOS nav bar, which then owns the top inset.
var g_under_nav = false;
// The room a root screen's scroll content leaves at its top for the nav bar it scrolls under.
var g_scroll_top: f32 = 0;
// The page's own background, so the safe-area bands around it match it.
var g_page_bg: ?zigui.Rgba = null;

fn body_content(f: *Frame, app: *App) *Node {
    app.tick(f);
    // After tick, on this frame's tabs: the draft check, and a find whose editor left.
    open_assertion(app);
    open_variable(app);
    if (scope_screen.auth_req) {
        scope_screen.auth_req = false;
        if (std.mem.eql(u8, nav.current(), scope_screen.ROUTE)) nav.push(scope_auth.ROUTE, "Auth");
    }
    find.drop_if_unseen(app);
    if (app.url_submit) { // the keyboard's Go in the URL field: as the Send button, both layouts
        app.url_submit = false;
        do_send(app);
        // The overlay was built this frame, before the body opened the picker; draw one
        // more, or the sheet stays unseen (a Return brings no touch to keep frames coming).
        // Here, not in do_send: the FAB calls that from a click, outside any frame.
        if (app.variant_picker.open) zigui.animate();
    }
    // The Android render loop idles when nothing changes, and idle-polling isn't wired on
    // the backend, so a response landing on the worker thread would never be picked up.
    // Keep rendering while a send is in flight so net_send.poll runs and lands the result.
    // A live stream wakes the screen itself, as each event lands and as it ends.
    if (net_send.busy(app) and !live_screen.streaming(app)) zigui.animate();
    if (nav.depth == 0) nav.go(root_route(tab), root_title(tab));
    seed_shown(app);
    focus_mode.update(f, app);
    // Medium width and up (an unfolded foldable in either orientation, a tablet) gets the
    // list beside the detail. A phone turned landscape is wide too but too short for panes,
    // so a compact height keeps the single-pane layout.
    two_pane = is_two_pane(f);
    // Whatever the layout, before either builds: a fold or a turn into one pane mid-exit closes
    // the page at once, before the phone's stack can push it as a page of its own.
    finish_pane_exit(f, app, two_pane);
    app.single_pane = !two_pane;
    // How far the floating buttons reach, for this frame's layout (two panes have none); the
    // request page reads it below, other pages ignore it.
    app.fab_room = fab_room(app);
    collections_browser.open_id = "";
    g_bottom = 0;
    g_bar_in_list = false;
    std.debug.assert(f.size.width > 0);
    std.debug.assert(f.size.height > 0);
    g_clear = zigui.adaptive.tab_bar_clearance();
    // A hardware keyboard's palette (cmd-K) shares the index: it takes over from this screen.
    // First, so a two-pane close in the same frame finds the screen gone and frees nothing.
    if (app.palette.open and search_open) hand_to_palette(app);
    if (two_pane) return expanded(f, app);
    drop_gone_page(app);

    const depth_before = nav.depth;
    if (!overlay_back(app)) zigui.handle_back(&nav); // Android Back, the iOS swipe or the bar's chevron pops
    // A page shown again does not take its field back: the keyboard would rise on its own.
    if (nav.depth < depth_before) app.editors.blur();
    drop_left_draft(app); // a draft left by that pop goes before this frame draws its list
    leave_variable(app); // likewise a variable form's field and blank draft
    maybe_push_request(app);
    runner_nav(app);
    if (settings_screen.open_theme) {
        settings_screen.open_theme = false;
        nav.push("theme", "Appearance");
    }
    if (settings_screen.open_licenses) {
        settings_screen.open_licenses = false;
        nav.push("licenses", "Licenses");
    }

    // Whole pages slide (bar and all), so a push, a pop and the iOS back swipe move each
    // page with its own bar, title and tab bar, as the built-in apps do.
    return zigui.nav_page(f, App, &nav, app, page_for);
}

// The page for the route the navigator is building (it may be the one under a back swipe).
fn page_for(f: *Frame, app: *App, route: []const u8) *Node {
    note_above(app);
    return phone_page(f, app, route, nav.current_depth() <= 1);
}

// The row that opened the page covering this one stays selected while that page covers it.
fn note_above(app: *App) void {
    const ab = nav.above();
    const shown: f32 = if (ab) |a| a.shown else 0;
    const route: []const u8 = if (ab) |a| a.route else "";
    settings_screen.theme_glow = if (std.mem.eql(u8, route, "theme")) shown else 0;
    settings_screen.licenses_glow = if (std.mem.eql(u8, route, "licenses")) shown else 0;
    settings_screen.addon_glow = if (std.mem.eql(u8, route, "addon")) shown else 0;
    collections_browser.glow = if (std.mem.eql(u8, route, "request")) shown else 0;
    collections_browser.glow_id = "";
    if (app.active_tab < app.tabs.len) if (app.tabs[app.active_tab].request) |r| {
        collections_browser.glow_id = r.id;
    };
}

// A phone screen under its bar (zigui.adaptive: the floating iOS nav bar, or the Material app
// bar). A root screen gets the large title, collapsing as its list scrolls under the bar, and
// the tab bar; a pushed one a back button. The Collections root keeps the workspace avatar
// at the bar's end.
fn phone_page(f: *Frame, app: *App, route: []const u8, at_root: bool) *Node {
    if (search_open and at_root and tab == 0) return search_page(f, app);
    const is_response = std.mem.eql(u8, route, "response");
    // iOS: the Collections root's search is a glass button beside the workspace avatar.
    const bar_search = platform.is_cupertino and at_root and tab == 0;
    g_under_nav = true;
    g_to_bottom = false;
    const inset = zigui.adaptive.body_inset(f, at_root);
    g_scroll_top = if (at_root) inset else 0;
    // A docked bar runs the root page edge to edge. The flag holds for the whole frame, the
    // other page of a slide too, so every phone page runs to the bottom: a root page's scroll
    // ends past the system inset, a pushed one pads its own bottom (below).
    const docked = zigui.adaptive.tab_bar_docked;
    // A grouped addon page runs its list under the home indicator, as iOS lists do; its scroll
    // ends with that room instead (addon_screen), measured before the body takes it.
    const runs_under = !at_root and std.mem.eql(u8, route, "addon") and addon_grouped(app);
    g_addon_tail = if (runs_under) sys_inset(f) else 0;
    if (runs_under) g_to_bottom = true;
    if (docked) zigui.extend_body_to_bottom();
    g_bottom = if (docked and at_root) sys_inset(f) else 0;
    std.debug.assert(g_bottom >= 0);
    std.debug.assert(at_root or g_bottom == 0);
    const routed = tab_content(f, dispatch(f, app, route));
    const scroll = if (at_root) root_scroll() else pushed_scroll(app);
    // A screen that scrolls leaves its own room under the bar; a fixed one is placed below it.
    const content = if (scroll != null) routed else zigui.col(.{ .grow = 1 }, &.{
        zigui.col(.{ .height = inset, .shrink = 0 }, &.{}),
        routed,
    });
    // A grouped screen (Settings) fills the whole page, under the bars too.
    const grouped = std.mem.eql(u8, nav.current(), "settings") or std.mem.eql(u8, nav.current(), "theme") or
        std.mem.eql(u8, nav.current(), "licenses") or
        std.mem.eql(u8, nav.current(), collections_list.ROUTE) or (std.mem.eql(u8, nav.current(), "collections") and !two_pane) or
        std.mem.eql(u8, nav.current(), "assertion") or (std.mem.eql(u8, nav.current(), "script") and app.script_stage == .assert) or
        std.mem.eql(u8, nav.current(), "environments") or std.mem.eql(u8, nav.current(), "variable") or
        std.mem.eql(u8, nav.current(), scope_auth.ROUTE) or std.mem.eql(u8, nav.current(), scope_screen.ROUTE) or
        (std.mem.eql(u8, nav.current(), "addon") and addon_grouped(app)) or is_runner_route(nav.current());
    const page_bg = if (grouped) zigui.adaptive.list_background() else f.theme.background;
    g_page_bg = page_bg;
    // A code editor typing over a short window takes the bar's room (focus_mode).
    const focusing = std.mem.eql(u8, route, "request") or std.mem.eql(u8, route, "script");
    const focus = if (focusing) focus_mode.amount() else 0;
    const focus_bar = if (focusing) focus_mode.bar(f, app, .{ 0, 0 }) else null;
    const page_body = if (focus_bar) |b| zigui.col(.{ .grow = 1 }, &.{ b, content }) else content;
    const page = zigui.adaptive.page(f, .{
        .title = if (is_response) response_name(app) else page_title(app, route),
        .subtitle = page_subtitle(f, app, route),
        .large = at_root,
        .scroll = scroll,
        .show_back = !at_root,
        .back_label = "Back",
        .hidden = focus,
        .trailing = if (at_root and tab == 0) workspace_sheet.bar_button(f, app) else null,
        .trailing_width = if (bar_search) workspace_sheet.NAV_BUTTON else 0,
        .actions = if (bar_search)
            search_bar_actions(f, app)
        else if (std.mem.eql(u8, route, collections_list.ROUTE))
            container_actions(f, app)
        else if (std.mem.eql(u8, route, "script") and app.script_stage == .assert)
            assert_actions(f, app)
        else if (is_response)
            response_actions(f, app)
        else if (std.mem.eql(u8, route, "request"))
            request_actions(f, app)
        else if (std.mem.eql(u8, route, "environments") and env_screen.has_active(app))
            env_actions(f, app)
        else if (std.mem.eql(u8, route, runner.RESULTS_ROUTE))
            runner_screen.results_actions(f, app)
        else
            find_actions(f, app, route),
    }, zigui.col(.{ .grow = 1, .bg = page_bg }, &.{page_body}));
    if (!at_root and docked and !runs_under) return zigui.col(.{ .grow = 1 }, &.{
        page,
        zigui.col(.{ .height = sys_inset(f), .shrink = 0, .bg = page_bg }, &.{}),
    });
    if (!at_root) return page;
    g_to_bottom = true; // iOS: the tab bar sits in the home-indicator band
    return zigui.layers(&.{ page, tab_layer(f, f.size.width, app) });
}

// The view first: it drops a form whose variable is gone, and the scroll follows what shows.
fn env_pane(f: *Frame, app: *App, form: bool) *Node {
    const listed = under_bar(env_screen.view(f, app, two_pane, form));
    const scroll = if (form) env_scroll() else &scroll_environments;
    // After the view: a form it still shows has its variable, and only two panes use it.
    std.debug.assert(!two_pane or !env_screen.pane_form_shown() or env_screen.pane_form_open(app));
    std.debug.assert(scroll != &env_screen.form_scroll or two_pane);
    return zigui.scroll(scroll, .{ .grow = 1 }, listed);
}

// The Environments tab's scroll: the list's, or in two panes the open form's own.
fn env_scroll() *zigui.ScrollState {
    const form = two_pane and env_screen.pane_form_shown() and !env_screen.scope_owns_pane;
    const scroll = if (form) &env_screen.form_scroll else &scroll_environments;
    std.debug.assert(form or scroll == &scroll_environments);
    std.debug.assert(!form or scroll == &env_screen.form_scroll);
    return scroll;
}

// The scroll the current root tab's large title collapses with.
fn root_scroll() *zigui.ScrollState {
    return switch (@as(Tab, @fromBackingInt(@intCast(tab)))) {
        .collections => &scroll_collections,
        .environments => env_scroll(),
        .history => &scroll_history,
        .settings => &scroll_settings,
    };
}

// A tab root's scroll content, ending with room for the floating bar it scrolls under.
fn under_bar(content: *Node) *Node {
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = g_scroll_top, .shrink = 0 }, &.{}),
        content,
        zigui.col(.{ .height = g_clear + g_bottom, .shrink = 0 }, &.{}),
    });
}

// The system's bottom inset (gesture handle, 3-button bar, home indicator) that the content
// itself must clear, else 0. On an Android phone root the docked bar fills that band and the
// root's scroll ends past it by this much. A pushed Android page also runs to the bottom but
// pads its own band (phone_page): 0 there. Two panes set it per pane (sheet_begin).
// Controls at the bottom lift by it; surfaces do not.
var g_bottom: f32 = 0;
// The room a tab root's scroll leaves for the tab bar over it; 0 where the bar is beside it.
var g_clear: f32 = 0;

// The tab bar over a room `w` wide: the screen, or on iOS the pane the capsule floats in.
fn tab_layer(f: *Frame, w: f32, app: *App) *Node {
    // Once a sheet has risen over it, the bar is behind the glass; drawing it would show it
    // crisp through the panel (the frost only blurs what precedes the first frost).
    const g = zigui.adaptive.tab_bar_geometry;
    std.debug.assert(w > 0);
    std.debug.assert(w <= f.size.width);
    std.debug.assert(tab < items.len);
    // A docked bar fills the system inset under it; a floating one is lifted by g_bottom.
    const below = if (zigui.adaptive.tab_bar_docked) sys_inset(f) else g_bottom;
    const bar_top = g.height + g.lift + below;
    if (overlay.sheet_shown(app) and zigui.adaptive.sheet_cover(&overlay.sheet_state) >= bar_top)
        return zigui.col(.{ .grow = 1 }, &.{});
    return zigui.adaptive.tab_bar(f, .{
        .items = &items,
        .active = tab,
        .state = &bar,
        .on_select = pick_tab,
        .ctx = app,
        .room_width = w,
        // The page's own ground under a hairline, phone and foldable alike, as WhatsApp sets
        // its bar: the bar reads as the foot of what is above it, not a surface laid over it.
        .in_pane = true,
    });
}

fn page_title(app: *App, route: []const u8) []const u8 {
    std.debug.assert(route.len > 0);
    const pushed = nav.current_title();
    if (std.mem.eql(u8, route, "request")) {
        const open = if (active_request(app)) |shown| shown.request else null;
        return collections_list.request_title(if (open) |r| r.name else null, pushed);
    }
    if (!std.mem.eql(u8, route, collections_list.ROUTE)) return pushed;
    return collections_list.page_title(app.workspace.collections, nav.current_args(), pushed);
}

fn pick_tab(ctx: ?*anyopaque, i: usize) void {
    select(@ptrCast(@alignCast(ctx.?)), i);
}

fn bar_layer(f: *Frame, app: *App, w: f32) *Node {
    return zigui.col(.{ .grow = 1 }, &.{
        tab_layer(f, w, app),
        zigui.col(.{ .height = g_bottom, .shrink = 0 }, &.{}),
    });
}

// Expanded-layout pane sizing + collapse, session-scoped. The three content panes (list /
// request / response) can each collapse to a slim strip, and the two separators between
// them drag to resize.
const COLLAPSED_W: f32 = 44;
const DIVW: f32 = 10;
const MEDIUM_LIST_MIN_W: f32 = 280;
const MEDIUM_DETAIL_MIN_W: f32 = 340;
var list_w: f32 = 360;
var editor_frac: f32 = 0.5;
var list_open = true;
var editor_open = true;
var response_open = true;
// Captured each expanded frame so a drag handler (which only gets a pointer x) can map it
// to a pane size.
var g_rail: f32 = 0;
var g_region_x: f32 = 0;
var g_region_w: f32 = 1;
var g_win_w: f32 = 1;
var panes_hydrated = false;

// Load the persisted pane layout into the live vars once, the first expanded frame.
fn hydrate_panes(app: *App) void {
    if (panes_hydrated) return;
    panes_hydrated = true;
    const s = app.settings;
    list_w = @floatFromInt(s.pane_list_w);
    editor_frac = @as(f32, @floatFromInt(s.pane_editor_pct)) / 100.0;
    list_open = s.pane_list_open;
    editor_open = s.pane_editor_open;
    response_open = s.pane_response_open;
}

fn save_panes(app: *App) void {
    app.settings.pane_list_w = @intFromFloat(std.math.clamp(list_w, 0, 100000));
    app.settings.pane_editor_pct = @intFromFloat(std.math.clamp(editor_frac * 100.0, 0, 100));
    app.settings.pane_list_open = list_open;
    app.settings.pane_editor_open = editor_open;
    app.settings.pane_response_open = response_open;
    app.save_settings();
}

fn drag_list(ctx: ?*anyopaque, x: f32, y: f32) void {
    _ = ctx;
    _ = y;
    list_w = std.math.clamp(x - g_rail, 240, g_win_w * 0.5);
}
fn drag_editor(ctx: ?*anyopaque, x: f32, y: f32) void {
    _ = ctx;
    _ = y;
    editor_frac = std.math.clamp((x - g_region_x) / g_region_w, 0.2, 0.8);
}
// Persist once the drag settles (not every move frame, which would thrash the file).
fn drag_end(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    save_panes(app);
}
fn toggle_list(app: *App) void {
    list_open = !list_open;
    save_panes(app);
}
// Keep at least one of request/response open, so the detail region never becomes two strips.
fn toggle_editor(app: *App) void {
    if (editor_open) {
        if (response_open) editor_open = false;
    } else editor_open = true;
    save_panes(app);
}
fn toggle_response(app: *App) void {
    if (response_open) {
        if (editor_open) response_open = false;
    } else response_open = true;
    save_panes(app);
}

// The expanded (foldable unfolded / tablet / wide) layout: a navigation rail and three
// content panes (list / request / response), each collapsible, with draggable separators.
// A tap selects in place (no push/pop), and the whole thing reflows back to the single-pane
// layout the moment the window narrows, since the tree is rebuilt every frame.
fn expanded(f: *Frame, app: *App) *Node {
    app.nav_open_request = false; // the detail panes follow the active request; no drill-down here
    hydrate_panes(app);
    const t = f.theme;
    const W = f.size.width;
    g_win_w = W;
    // Medium width (an unfolded foldable held upright): a rail would squeeze the list
    // to 240dp of truncated names, so the tabs become a bottom bar under the list, the way
    // WhatsApp sets a foldable, and the detail keeps a phone's width.
    // With the list folded away an Android window has no pane left to hold its docked bar, so
    // it takes the rail, as a wide window does; iOS floats its bar over the window instead.
    const medium = W < 840 and (list_open or !zigui.adaptive.tab_bar_docked);
    g_rail = if (medium) 0 else RAIL_W;
    if (medium) drawer_open = false;
    // The variable form belongs to the side that opened it: moving into or out of a settings
    // tab closes it, so it never shows up on the other side.
    const st_now = scope_tab(app);
    const owns = st_now != null;
    const scope_now = if (st_now) |x| x.scope_id else "";
    const moved = owns != env_screen.scope_owns_pane or !std.mem.eql(u8, scope_now, pane_scope[0..pane_scope_len]);
    if (moved and env_screen.pane_form_shown()) env_screen.close_pane_form(app);
    env_screen.scope_owns_pane = owns;
    pane_scope_len = @min(scope_now.len, pane_scope.len);
    @memcpy(pane_scope[0..pane_scope_len], scope_now[0..pane_scope_len]);
    expanded_back(f, app, W);
    const active = active_request(app);
    if (active) |a| workbench.prepare(f, app, a);
    // The response page over the panes; under Android's back gesture it shrinks over them.
    var resp_peek: ?zigui.PeekDraw = null;
    if (resp_page) switch (pane_draw(f, app, .resp, W)) {
        .plain => return response_page(f, app),
        .peek => |d| resp_peek = d,
        .after => {}, // the exit is over: the panes alone, the page closes next frame
    };
    zigui.extend_body_to_bottom();
    g_to_bottom = true;
    // A docked bar sits under the list and fills the system inset itself; a floating one sits
    // in the list pane over its scroll.
    const docked = medium and zigui.adaptive.tab_bar_docked;
    g_bottom = if (docked) 0 else sys_inset(f);
    if (docked) g_clear = 0;
    std.debug.assert(!docked or g_rail == 0);
    // A docked bar stays under the list, so the sheet runs to the window's foot and clears the
    // system inset itself, as WhatsApp sets a foldable's chat beside its list.
    g_sheet_bottom = if (docked) sys_inset(f) else g_bottom;
    // A folded list leaves the floating bar over the sheet itself (an iPad window between
    // phone and wide), so the sheet's foot, Send included, clears the bar.
    if (medium and !list_open and !docked) g_sheet_bottom += g_clear;
    g_bar_in_list = docked;
    std.debug.assert(g_sheet_bottom >= g_bottom);
    collections_browser.open_id = if (active) |a| a.id else "";
    collections_browser.open_tint = sheet_color(t);

    // Three side-by-side panes only fit on a very wide screen; below that, Request and
    // Response stack in a single detail pane so each keeps a usable width (3 narrow columns
    // would overlap the request fields). The list pane is capped so the detail stays wide.
    const roomy = W >= 1280;
    const lw_cap = if (roomy) W * 0.4 else if (medium) W - DIVW - MEDIUM_DETAIL_MIN_W else @max(W - g_rail - 440, 240);
    const lw_min: f32 = if (medium) MEDIUM_LIST_MIN_W else 240;
    const lw: f32 = if (list_open) std.math.clamp(list_w, lw_min, @max(lw_cap, lw_min)) else COLLAPSED_W;
    std.debug.assert(lw >= COLLAPSED_W);

    var kids: std.ArrayList(*Node) = .empty;
    if (!medium) kids.append(f.arena, nav_rail(f, app)) catch {};
    kids.append(f.arena, list_column(f, app, lw)) catch {};
    kids.append(f.arena, drag_divider(f, app, drag_list, list_open)) catch {};

    const dw = W - g_rail - lw - DIVW; // the detail pane's width: what the rest leaves it
    if (addon_surface(app) != null or runner_up(app)) {
        kids.append(f.arena, addon_detail(f, app, W, lw, dw)) catch {};
    } else if (scope_tab(app)) |st| {
        kids.append(f.arena, scope_detail(f, app, st, dw)) catch {};
    } else {
        kids.append(f.arena, request_detail(f, app, active, W, lw)) catch {};
    }

    const panes = zigui.row(.{ .grow = 1, .bg = t.background }, kids.toOwnedSlice(f.arena) catch &.{});
    const out = if (!medium)
        (if (drawer_open) zigui.layers(&.{ panes, nav_drawer(f, app) }) else panes)
    else
        medium_frame(f, app, panes, docked);
    if (resp_peek) |d| return zigui.pane_peek(W, d, out, response_page(f, app));
    return out;
}

// The request's detail: three columns on a very wide screen, else one sheet.
fn request_detail(f: *Frame, app: *App, active: ?@TypeOf(app.tabs[0]), W: f32, lw: f32) *Node {
    if (W >= 1280) return three_pane(f, app, active, W - g_rail - lw - 2 * DIVW, lw);
    // min_width 0: an over-wide detail (a long URL, a long header) clips inside its pane
    // instead of its min-content width squeezing the list.
    return work_sheet(f, app, active);
}

// An add-on page or the Runner in the detail sheet; under Android's back gesture it shrinks
// over what Back leaves there, and leaves after the pop before its tab closes.
fn addon_detail(f: *Frame, app: *App, W: f32, lw: f32, dw: f32) *Node {
    return switch (pane_draw(f, app, .addon, dw)) {
        .plain => addon_sheet(f, app),
        .peek => |d| blk: {
            const under = addon_under(f, app, W, lw);
            break :blk zigui.pane_peek(dw, d, under, addon_sheet(f, app));
        },
        .after => addon_under(f, app, W, lw),
    };
}

fn addon_sheet(f: *Frame, app: *App) *Node {
    if (addon_surface(app) != null) return page_sheet(f, app, addon_parts);
    std.debug.assert(runner_up(app));
    app.runner.want = null; // the sheet shows the page asked for; there is no stack to push
    return page_sheet(f, app, runner_parts);
}

// What the detail shows once Back has closed the add-on pages (close_addon_pages): the
// Runner's previous page, or the tab that comes up then, built as it will be.
fn addon_under(f: *Frame, app: *App, W: f32, lw: f32) *Node {
    if (runner_up(app) and app.runner.pane_page != .options) {
        const page = app.runner.pane_page;
        defer app.runner.pane_page = page;
        runner.pane_back(app);
        return page_sheet(f, app, runner_parts);
    }
    const saved = app.active_tab;
    defer app.active_tab = saved;
    const next = tab_after_addons(app) orelse {
        app.active_tab = app.open_count; // no tab: the launchpad
        return request_detail(f, app, null, W, lw);
    };
    app.active_tab = next;
    if (addon_surface(app) != null) return page_sheet(f, app, addon_parts);
    if (runner_up(app)) return page_sheet(f, app, runner_parts);
    if (scope_tab(app)) |st| return scope_col(scope_pane(f, app, st, scope_level(app, st)));
    const a = active_request(app) orelse return request_detail(f, app, null, W, lw);
    // Its editors are seeded only once it is active: until then, if another request holds
    // them, the sheet stays blank rather than show that one's text.
    const ed = app.editors;
    const loaded = ed.loaded_id[0..@min(ed.loaded_id_len, ed.loaded_id.len)];
    if (!std.mem.eql(u8, loaded, a.id)) return work_sheet_blank(f);
    return request_detail(f, app, a, W, lw);
}

fn work_sheet_blank(f: *Frame) *Node {
    const base = sheet_begin(f);
    return sheet_end(f, base, zigui.col(.{ .grow = 1 }, &.{}));
}

// The tab active once close_addon_pages has run, as an index now; null when none is left.
fn tab_after_addons(app: *App) ?usize {
    std.debug.assert(app.open_count <= app.open_tabs.len);
    var idx: [tabs.MAX]usize = undefined;
    var n = app.open_count;
    for (0..n) |i| idx[i] = i;
    var active = app.active_tab;
    if (active >= n) return null;
    const T = struct {
        fn drop(ix: *[tabs.MAX]usize, len: *usize, act: *usize, at: usize) void {
            var i = at;
            while (i + 1 < len.*) : (i += 1) ix[i] = ix[i + 1];
            act.* = tabs.active_after_close(act.*, len.*, at);
            len.* -= 1;
        }
    };
    if (runner_up(app)) {
        T.drop(&idx, &n, &active, active);
    } else {
        var left = app.open_count;
        while (left > 0 and n > 0 and app.open_tabs[idx[active]].kind == .addon) : (left -= 1) {
            T.drop(&idx, &n, &active, active);
        }
    }
    return if (n == 0) null else idx[active];
}

// A settings scope in the detail pane; under the back gesture its Auth page or a variable's
// form shrinks over the page Back returns to, and closes after its exit.
fn scope_detail(f: *Frame, app: *App, st: model.Tab, dw: f32) *Node {
    const level = scope_level(app, st);
    const inner = switch (pane_draw(f, app, .scope, dw)) {
        .plain => scope_pane(f, app, st, level),
        .peek => |d| blk: {
            const under = scope_pane(f, app, st, scope_under(app, st, level));
            break :blk zigui.pane_peek(dw, d, under, scope_pane(f, app, st, level));
        },
        .after => scope_pane(f, app, st, scope_under(app, st, level)),
    };
    return scope_col(inner);
}

fn scope_col(inner: *Node) *Node {
    const bg = zigui.adaptive.list_background();
    return zigui.col(.{ .grow = 1, .min_width = 0, .bg = bg }, &.{inner});
}

// What a settings pane shows: its page, the Auth page, or a variable's form.
const ScopeLevel = enum { root, auth, form };

fn scope_level(app: *App, st: model.Tab) ScopeLevel {
    if (env_screen.pane_form_open(app)) return .form;
    const containers = st.scope_type == .collection or st.scope_type == .folder;
    if (containers and app.vars_panel.section == .auth) return .auth;
    return .root;
}

// The level Back returns to from `level` (close_scope_page).
fn scope_under(app: *App, st: model.Tab, level: ScopeLevel) ScopeLevel {
    const containers = st.scope_type == .collection or st.scope_type == .folder;
    return switch (level) {
        .form => if (containers and app.vars_panel.section == .auth) .auth else .root,
        .auth, .root => .root,
    };
}

// What Back closes in the panes, for its predictive peek: a page in the list, the settings
// pane's page, the add-on pages in the sheet, or the response page. The drawer has none.
const PanePage = enum { none, list, scope, addon, resp };

// A page whose close waits for the exit the back gesture started, so it is still there to
// draw, its state alive, until the last frame that shows it; closed on the frame after.
var pane_exit: PanePage = .none;
var pane_exit_drawn = false; // the exit drew this frame (else nothing would end it)

// The page Back closes now, in expanded_back's order.
fn back_target(app: *App) PanePage {
    if (drawer_open) return .none;
    if (resp_page) return .resp;
    if (list_open and list_page_open(app)) return .list;
    if (scope_page_open(app)) return .scope;
    if (addon_surface(app) != null or runner_up(app)) return .addon;
    return .none;
}

// How the pane holding `kind` draws this frame: as usual, the page over the one under it
// (the gesture or the exit after it), or, the exit over, only the page under it.
const PaneDraw = union(enum) { plain, peek: zigui.PeekDraw, after };

fn pane_draw(f: *Frame, app: *App, kind: PanePage, w: f32) PaneDraw {
    std.debug.assert(kind != .none);
    std.debug.assert(w > 0);
    if (pane_exit != .none) {
        if (pane_exit != kind) return .plain;
        pane_exit_drawn = true;
        if (zigui.pane_back(f, &exit_stack, w, false)) |d| return .{ .peek = d };
        zigui.animate(); // the frame that closes the page
        return .after;
    }
    if (back_target(app) != kind) return .plain;
    if (zigui.pane_back(f, &drawer_back, w, true)) |d| return .{ .peek = d };
    return .plain;
}

// A Back in the panes. One that arrives while a page is still leaving takes that page at once
// and is for what is under it. A pop the back gesture committed plays the page's exit first,
// on its own copy of the stack, and closes the page after that.
fn pane_back_pressed(f: *Frame, app: *App) void {
    if (pane_exit != .none) close_exiting(f, app);
    const target = back_target(app);
    if (target == .none) return;
    if (drawer_back.trans_peek != null) {
        pane_exit = target;
        exit_stack = drawer_back;
        pane_exit_drawn = false;
        return;
    }
    close_page(f, app, target);
}

// The exit's own stack: drawer_back goes back to depth 2 at once while the page is open.
var exit_stack: zigui.NavStack = .{};

// Closes the page whose exit has played (or that stopped drawing, so no exit can end it).
fn finish_pane_exit(f: *Frame, app: *App, panes: bool) void {
    if (pane_exit == .none) return;
    const drawn = pane_exit_drawn;
    pane_exit_drawn = false;
    if (panes and drawn and exit_stack.trans_active) return;
    close_exiting(f, app);
}

fn close_exiting(f: *Frame, app: *App) void {
    std.debug.assert(pane_exit != .none);
    const kind = pane_exit;
    pane_exit = .none;
    close_page(f, app, kind);
    std.debug.assert(pane_exit == .none);
}

// Closes what Back closes in the panes, as the page's own way back does.
fn close_page(f: *Frame, app: *App, kind: PanePage) void {
    switch (kind) {
        .none => unreachable,
        .list => if (list_page_open(app)) close_list_page(app),
        .scope => if (scope_page_open(app)) close_scope_page(app),
        .addon => if (addon_surface(app) != null or runner_up(app)) close_addon_pages(f, app),
        .resp => resp_page = false,
    }
}

// Two panes: the phone's settings page in the detail pane, with its Auth page and a variable's
// form opening in place of it, each with a way back.
var scroll_scope_pane: zigui.ScrollState = .{};
fn scope_pane(f: *Frame, app: *App, st: model.Tab, level: ScopeLevel) *Node {
    scope_screen.auth_req = false; // the Auth row switches this pane; there is no page to push
    const containers = st.scope_type == .collection or st.scope_type == .folder;
    // Back names the page it returns to, as iOS does.
    const page = if (!containers) "Workspace Variables" else if (st.title.len > 0) st.title else "Settings";
    if (level == .form) return env_screen.pane_form_with(f, app, page, &env_screen.form_scroll);
    if (level == .auth) {
        if (app.vars_panel.auth.focused == 0) scope_auth.commit(app);
        return zigui.col(.{ .grow = 1 }, &.{
            env_screen.pane_back(f, page, "Auth", zigui.on(App, back_to_scope), app),
            zigui.scroll(&scroll_scope_auth, .{ .grow = 1 }, scope_auth.touch_view(f, app, st.scope_type, st.scope_id)),
        });
    }
    // The pane names the scope it shows, as a phone's page bar does.
    return zigui.scroll(&scroll_scope_pane, .{ .grow = 1 }, zigui.col(.{}, &.{
        zigui.row(.{ .pad = .{ .px = 20 }, .shrink = 0 }, &.{zigui.text(page, .{ .size = if (builtin.os.tag == .ios) 28 else 22, .weight = .bold, .heading = true })}),
        scope_screen.view(f, app, st.scope_type, st.scope_id),
    }));
}

fn back_to_scope(app: *App) void {
    app.vars_panel.section = .variables;
}

// A variable's form or the Auth page open in the settings pane, which Back closes first.
fn scope_page_open(app: *App) bool {
    const st = scope_tab(app) orelse return false;
    if (env_screen.pane_form_open(app)) return true;
    return (st.scope_type == .collection or st.scope_type == .folder) and app.vars_panel.section == .auth;
}

fn close_scope_page(app: *App) void {
    if (env_screen.pane_form_open(app)) return env_screen.close_pane_form(app);
    back_to_scope(app);
}

// The settings scope the pane showed last frame, so a move to another one closes its form.
var pane_scope: [64]u8 = undefined;
var pane_scope_len: usize = 0;

// The active tab when it is a collection's, folder's or the workspace's settings.
fn scope_tab(app: *App) ?model.Tab {
    const i = app.active_tab;
    if (i >= app.tabs.len or app.tabs[i].kind != .variables) return null;
    return app.tabs[i];
}

// Back closes, one per press: an open drawer or the response page, then a page open in the
// list, then an addon page in the sheet; with none, depth 1 lets Back leave the app as usual.
// Only the stacked detail opens the response as a page; three columns show it inline.
fn expanded_back(f: *Frame, app: *App, W: f32) void {
    std.debug.assert(W > 0);
    if (W >= 1280) resp_page = false;
    // A page opened inside the panes (Appearance or a variable's form in the list, an addon
    // page in the sheet) steps back one level, as the phone's navigator does, rather than
    // leaving the app from it. A folded list hides its page, so Back leaves that one be. A page
    // leaving after the gesture is still open, so Back stays with the app until it has gone.
    const raised = drawer_open or back_target(app) != .none;
    if (raised and drawer_back.depth != 2) {
        drawer_back.go("panes", "Panes");
        drawer_back.push("top", "Top");
    } else if (!raised and drawer_back.depth != 1) drawer_back.go("panes", "Panes");
    std.debug.assert(drawer_back.depth == @as(usize, if (raised) 2 else 1));
    if (!overlay_back(app)) zigui.handle_back(&drawer_back);
    const popped = raised and drawer_back.depth == 1;
    if (popped) pane_back_pressed(f, app);
    // The drawer sits over the panes, so a Back closes it first (back_target is none then).
    if (drawer_back.depth == 1 and pane_exit != .resp) {
        drawer_open = false;
        resp_page = false;
    }
    std.debug.assert(drawer_back.depth >= 1);
}

// The tab's page open inside the list pane, which Back closes before anything behind it.
fn list_page_open(app: *App) bool {
    std.debug.assert(tab < items.len);
    std.debug.assert(items.len == std.meta.tags(Tab).len); // every tab index is a Tab
    return switch (@as(Tab, @fromBackingInt(@intCast(tab)))) {
        .settings => settings_screen.open_theme_active() or settings_screen.open_licenses_active(),
        .environments => env_screen.pane_form_open(app) and !env_screen.scope_owns_pane,
        .collections, .history => false,
    };
}

// The addon pages in a row from the active one leave together (the phone leaves its tabs
// open, so they gather), and the tabs resolve again at once, so the sheet does not draw a
// frame from the closed list. A Runner page steps back through its own pages first, and
// leaves alone; a tab of the other kind that comes up next stays.
fn close_addon_pages(f: *Frame, app: *App) void {
    std.debug.assert(addon_surface(app) != null or runner_up(app));
    if (runner_up(app)) {
        if (app.runner.pane_page != .options) return runner.pane_back(app);
        tabs.close(app, app.active_tab);
    } else {
        var left = app.open_count;
        while (left > 0 and addon_surface(app) != null) : (left -= 1) tabs.close(app, app.active_tab);
    }
    app.tabs = tabs.resolve_all(f, app);
    std.debug.assert(app.tabs.len <= app.open_count); // empty only if the arena ran out
}

fn close_list_page(app: *App) void {
    std.debug.assert(list_page_open(app));
    switch (@as(Tab, @fromBackingInt(@intCast(tab)))) {
        .settings => close_settings_page(app),
        .environments => env_screen.close_pane_form(app),
        .collections, .history => unreachable,
    }
    std.debug.assert(!list_page_open(app));
}

// An addon page (opened from Settings) or the Runner takes the sheet in place of a request: a
// header row and the page under it, both built against the sheet's theme.
fn page_sheet(f: *Frame, app: *App, comptime parts: fn (*Frame, *App) runner_screen.SheetParts) *Node {
    const base = sheet_begin(f);
    // The sheet's theme, or the base itself when it could not be made: the ink is the same.
    std.debug.assert(std.meta.eql(f.theme.foreground, base.foreground));
    const p = parts(f, app);
    const sheet = sheet_end(f, base, zigui.col(.{ .grow = 1 }, &.{
        zigui.row(.{ .height = PANE_BAR_H, .shrink = 0, .cross = .center }, &.{p.head}),
        p.body,
    }));
    std.debug.assert(f.theme == base);
    return sheet;
}

// An addon's pages keep a 24dp content edge, so the title ink moves out to meet it.
fn addon_parts(f: *Frame, app: *App) runner_screen.SheetParts {
    const surface = addon_surface(app) orelse 0;
    return .{
        .head = zigui.row(.{ .grow = 1, .cross = .center }, &.{
            zigui.col(.{ .width = SHEET_TITLE_PAD + 8, .shrink = 0 }, &.{}),
            zigui.text(addon.pane_title(app, surface), .{ .size = 15, .weight = .semi_bold, .color = f.theme.foreground }),
        }),
        .body = addon_screen(f, app),
    };
}

fn runner_parts(f: *Frame, app: *App) runner_screen.SheetParts {
    return runner_screen.pane(f, app, SHEET_TITLE_PAD + 8, g_bottom);
}

// Request and response side by side in one sheet: they are one piece of work, the list is
// the shelf. With nothing open there is nothing to split, so the launchpad takes the sheet.
fn three_pane(f: *Frame, app: *App, active: ?@TypeOf(app.tabs[0]), room: f32, lw: f32) *Node {
    std.debug.assert(lw > 0);
    const region = @max(room, 300);
    g_region_x = g_rail + lw + DIVW;
    g_region_w = region;
    var ew: f32 = undefined;
    var rw: f32 = undefined;
    if (!editor_open) {
        ew = COLLAPSED_W;
        rw = region - COLLAPSED_W;
    } else if (!response_open) {
        rw = COLLAPSED_W;
        ew = region - COLLAPSED_W;
    } else {
        ew = std.math.clamp(region * editor_frac, region * 0.2, region * 0.8);
        rw = region - ew;
    }
    std.debug.assert(@abs(ew + rw - region) < 0.01);
    const base = sheet_begin(f);
    if (active == null) return sheet_end(f, base, detail_stacked(f, app, null));
    return sheet_end(f, base, zigui.row(.{ .grow = 1 }, &.{
        editor_column(f, app, active, ew),
        drag_divider(f, app, drag_editor, editor_open and response_open),
        response_column(f, app, active, rw),
    }));
}

// The medium window's tab bar: docked under the list (Android, list_column), or floating in
// the list pane (iOS), where a collapsed list leaves it nowhere to sit, so it takes the window.
fn medium_frame(f: *Frame, app: *App, panes: *Node, docked: bool) *Node {
    const W = f.size.width;
    std.debug.assert(g_rail == 0);
    std.debug.assert(!docked or g_bottom == 0);
    // The list carries the docked bar (list_column); a folded list takes the rail instead.
    std.debug.assert(!docked or list_open);
    if (list_open) return panes;
    return zigui.layers(&.{ panes, bar_layer(f, app, W) });
}

// The system's bottom inset (gesture handle or 3-button bar) under the safe area.
fn sys_inset(f: *Frame) f32 {
    const s = f.size.height - (f.body.origin.y + f.body.size.height);
    std.debug.assert(s >= 0);
    std.debug.assert(s < f.size.height);
    return s;
}

// The detail pane as a sheet laid beside the list: a lighter surface rounded on its list
// side, so the split reads as two planes (a shelf to pick from, a page to work on) rather
// than a line. The subtree builds against a copy of the theme whose background is the
// sheet, so every fill inside blends with it while inputs keep their darker wells.
const SHEET_R: f32 = 24;
fn sheet_color(t: *const zigui.Theme) zigui.Rgba {
    return zigui.mix(t.background, t.foreground, 0.045);
}

fn work_sheet(f: *Frame, app: *App, active: ?@TypeOf(app.tabs[0])) *Node {
    const base = sheet_begin(f);
    return sheet_end(f, base, detail_stacked(f, app, active));
}

// What the sheet's content clears at its foot (see expanded), and g_bottom outside it.
var g_sheet_bottom: f32 = 0;
var g_outer_bottom: f32 = 0;

// Build what goes between these two against the sheet's theme.
fn sheet_begin(f: *Frame) *const zigui.Theme {
    const base = f.theme;
    g_outer_bottom = g_bottom;
    g_bottom = g_sheet_bottom;
    std.debug.assert(g_bottom >= 0);
    std.debug.assert(g_outer_bottom >= 0);
    const sheet_theme = f.arena.create(zigui.Theme) catch return base;
    sheet_theme.* = base.*;
    sheet_theme.background = sheet_color(base);
    f.theme = sheet_theme;
    return base;
}

fn sheet_end(f: *Frame, base: *const zigui.Theme, content: *Node) *Node {
    const bg = f.theme.background;
    f.theme = base;
    g_bottom = g_outer_bottom;
    std.debug.assert(g_bottom >= 0);
    std.debug.assert(g_sheet_bottom >= g_bottom);
    return zigui.col(.{
        .name = "work_sheet",
        .grow = 1,
        .basis = 0,
        .min_width = 0,
        .clip = true,
        .bg = bg,
        // Beside a list's docked bar the sheet meets the window's foot square, so the two
        // panes part along one straight line, as WhatsApp's do.
        .radii = .{ SHEET_R, 0, if (g_bar_in_list) 0 else SHEET_R, 0 },
    }, &.{content});
}

// The detail pane when there is not room for three columns: the request at full height,
// with the response opening as a page of its own (see response_page).
fn detail_stacked(f: *Frame, app: *App, active: ?@TypeOf(app.tabs[0])) *Node {
    const t = f.theme;
    const a = active orelse return zigui.col(.{ .grow = 1 }, &.{
        launchpad.view(f, app, g_rail != 0),
        zigui.col(.{ .height = g_bottom, .shrink = 0 }, &.{}),
    });
    const inner = editor_body(f, app, a, true);
    const head = zigui.row(.{
        .height = PANE_BAR_H,
        .shrink = 0,
        .cross = .center,
        .pad = .{ .px = SHEET_TITLE_PAD },
    }, &.{
        zigui.text("Request", .{ .size = 15, .weight = .semi_bold, .color = t.foreground }),
        zigui.col(.{ .grow = 1 }, &.{}),
        pane_save(f, app) orelse zigui.col(.{}, &.{}),
    });
    return zigui.col(.{ .grow = 1 }, &.{
        focus_mode.collapse(.pane_bar, head),
        // The sheet's own top corners (sheet_end): the bar reads as the card's top.
        focus_mode.bar(f, app, .{ SHEET_R, 0 }) orelse zigui.col(.{}, &.{}),
        inner,
    });
}

// The response as a page over the whole window, like a file opened from a file manager:
// a back arrow returns to the request (Back does too).
var resp_page = false;

fn open_resp_page(app: *App) void {
    _ = app;
    resp_page = true;
}
fn close_resp_page(app: *App) void {
    _ = app;
    resp_page = false;
}

// Under a request's or response's name, the environment its {{variables}} resolve in, so a
// highlighted {{BASE_URL}} says where it points without a trip to the Envs tab.
fn page_subtitle(f: *Frame, app: *App, route: []const u8) []const u8 {
    const env = if (app.vars_ok) app.env_name else "";
    if (std.mem.eql(u8, route, "request")) return if (env.len > 0) env else "No Environment";
    if (std.mem.eql(u8, route, runner.RESULTS_ROUTE)) return runner_screen.results_subtitle(f, app);
    if (!std.mem.eql(u8, route, "response")) return "";
    if (env.len == 0 or std.mem.eql(u8, env, "No Environment")) return "Response";
    return std.fmt.allocPrint(f.arena, "Response \u{00b7} {s}", .{env}) catch "Response";
}

// The name a response page is titled with: its request's.
fn response_name(app: *App) []const u8 {
    const active = active_request(app) orelse return "Response";
    const r = active.request orelse return "Response";
    return if (r.name.len > 0) r.name else "Response";
}

// The request's name over "Response · <status>", the header of a response page.
fn response_titles(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const active = active_request(app);
    const name = response_name(app);
    var sub: std.ArrayList(*Node) = .empty;
    sub.append(f.arena, zigui.text("Response", .{ .size = 13, .color = t.muted_foreground })) catch {};
    if (active) |a| if (a.response) |r| {
        const failed = r.status_code == 0;
        const status = if (failed) "Failed" else std.fmt.allocPrint(f.arena, "{d} {s}", .{ r.status_code, r.status_text }) catch "";
        sub.append(f.arena, zigui.text("\u{00b7}", .{ .size = 13, .color = t.muted_foreground })) catch {};
        sub.append(f.arena, zigui.text(status, .{ .size = 13, .weight = .semi_bold, .color = if (failed) t.destructive else color_maps.status_color(r.status_code, t) })) catch {};
    };
    return zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 5 } }, &.{
        zigui.text(name, .{ .size = 17, .weight = .semi_bold, .color = t.foreground, .truncate = true }),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 6 } }, sub.toOwnedSlice(f.arena) catch &.{}),
    });
}

fn response_page(f: *Frame, app: *App) *Node {
    const t = f.theme;
    return zigui.col(.{ .grow = 1, .bg = t.background }, &.{
        zigui.row(.{ .height = 72, .shrink = 0, .cross = .center, .gap = .{ .px = 8 }, .pad = .{ .px = PANE_PAD } }, &.{
            icon_btn_icon(f, app, .chevron_left, "Back", close_resp_page, t.foreground),
            response_titles(f, app),
            response_more(f, app) orelse zigui.col(.{}, &.{}),
        }),
        zigui.col(.{ .grow = 1, .max_width = 900 }, &.{response_screen(f, app)}),
    });
}

// The response's ... (save as example, copy, share as image, clear) on a wide layout's response
// page or pane, as the phone's response bar has it; none without a response or on a live stream.
fn response_more(f: *Frame, app: *App) ?*Node {
    const a = active_request(app) orelse return null;
    if (a.response == null or live_screen.shown(app, a)) return null;
    return zigui.row(.{ .rect_out = &app.resp_actions_rect }, &.{
        icon_btn_icon(f, app, .ellipsis, "More actions", overlay.open_resp_actions, f.theme.foreground),
    });
}

fn list_column(f: *Frame, app: *App, w: f32) *Node {
    std.debug.assert(w > 0);
    // A docked bar fills the system inset under the list, so the list never pads for it itself.
    std.debug.assert(!zigui.adaptive.tab_bar_docked or g_rail != 0 or g_bottom == 0);
    if (!list_open) return collapsed_strip(f, app, .list, toggle_list);
    const docked = zigui.adaptive.tab_bar_docked and g_rail == 0;
    std.debug.assert(docked == g_bar_in_list); // the bar goes where expanded left room for it
    const list = list_or_peek(f, app, w);
    if (docked) return zigui.col(.{ .width = w, .shrink = 0 }, &.{zigui.layers(&.{
        zigui.col(.{ .grow = 1 }, &.{
            list,
            zigui.col(.{ .height = g_bar.height + sys_inset(f), .shrink = 0 }, &.{}),
        }),
        tab_layer(f, w, app),
    })});
    if (g_rail != 0) return list;
    return zigui.col(.{ .width = w, .shrink = 0 }, &.{zigui.layers(&.{ list, bar_layer(f, app, w) })});
}

// The page the list pane shows: a Settings page opened in it, or the tab's own list.
const ListPage = enum { root, theme, licenses, env_form };

fn list_page(app: *App) ListPage {
    if (tab == @backingInt(Tab.environments)) {
        const form = env_screen.pane_form_open(app) and !env_screen.scope_owns_pane;
        return if (form) .env_form else .root;
    }
    if (tab != @backingInt(Tab.settings)) return .root;
    if (settings_screen.open_theme_active()) return .theme;
    if (settings_screen.open_licenses_active()) return .licenses;
    return .root;
}

// The list pane, or under Android's back gesture its page (a Settings page, a variable's
// form) shrinking over the list, and after the pop the page leaving before it closes, as on
// the phone; the panes stay put.
fn list_or_peek(f: *Frame, app: *App, w: f32) *Node {
    const page = list_page(app);
    return switch (pane_draw(f, app, .list, w)) {
        .plain => list_card(f, app, w, page),
        .peek => |d| blk: {
            const under = list_card(f, app, w, .root);
            break :blk zigui.pane_peek(w, d, under, list_card(f, app, w, page));
        },
        .after => list_card(f, app, w, .root),
    };
}

// The list pane's bar and content for `page`.
fn list_card(f: *Frame, app: *App, w: f32, page: ListPage) *Node {
    std.debug.assert(w > 0);
    std.debug.assert(page == .root or tab == @backingInt(Tab.settings) or page == .env_form);
    // A variable's form carries its own bar under the list's.
    const leading: ?*Node = if (page == .theme or page == .licenses) back_btn(f, app) else null;
    const title = switch (page) {
        .theme => "Appearance",
        .licenses => "Licenses",
        .root, .env_form => root_title(tab),
    };
    // The Collections list carries the workspace avatar beside its collapse button.
    const trailing: ?*Node = if (tab == 0) workspace_sheet.pane_button(f, app) else null;
    const docked = zigui.adaptive.tab_bar_docked and g_rail == 0;
    // In the docked case the list is a column's child: basis 0 lets it take only the height
    // left above the bar, or it would start at its whole content height and never scroll.
    return zigui.col(.{
        .width = w,
        .shrink = 0,
        .grow = if (docked) 1 else 0,
        .basis = if (docked) 0 else null,
        .bg = f.theme.background,
    }, &.{
        pane_bar_with(f, app, title, leading, .list, toggle_list, list_lead(f, leading == null), trailing),
        list_pane(f, app, page),
    });
}

// The list's title inset; at the window's leading edge (no rail) it also clears an iPad
// window's system controls, which sit in that row.
fn list_lead(f: *Frame, title_first: bool) f32 {
    const pad = if (title_first) SHEET_TITLE_PAD else PANE_PAD;
    std.debug.assert(f.window_controls.left >= 0);
    if (g_rail != 0) return pad;
    return @max(pad, f.window_controls.left);
}

fn editor_column(f: *Frame, app: *App, active: ?@TypeOf(app.tabs[0]), w: f32) *Node {
    if (!editor_open) return collapsed_strip(f, app, .request, toggle_editor);
    const inner = if (active) |a| editor_body(f, app, a, false) else empty_state.view(f, app);
    return zigui.col(.{ .width = w }, &.{
        pane_bar_with(f, app, "Request", null, .request, toggle_editor, SHEET_TITLE_PAD, pane_save(f, app)),
        inner,
    });
}

fn response_column(f: *Frame, app: *App, active: ?@TypeOf(app.tabs[0]), w: f32) *Node {
    if (!response_open) return collapsed_strip(f, app, .response, toggle_response);
    const inner = if (active) |a| response_inner(f, app, a) else placeholder(f, "No request selected");
    return zigui.col(.{ .width = w }, &.{
        pane_bar_with(f, app, "Response", null, .response, toggle_response, SHEET_TITLE_PAD, response_more(f, app)),
        inner,
        zigui.col(.{ .height = g_bottom, .shrink = 0 }, &.{}),
    });
}

const EDITOR_MAX_W: f32 = 720;
const EDITOR_GROW: f32 = 10_000;

fn editor_body(f: *Frame, app: *App, active: @TypeOf(app.tabs[0]), last_link: bool) *Node {
    // Cap the form to a comfortable column so the URL box, key/value fields and Send button
    // do not stretch edge-to-edge in a wide detail pane. The side spacers take what the cap
    // leaves, in halves, so it centers; their tiny weight next to the form's costs it nothing
    // below the cap (justify does not apply to a row with a growing child).
    return zigui.row(.{
        .grow = 1,
        .on_click = zigui.on(App, blur_editors),
        .click_ctx = app,
    }, &.{
        zigui.col(.{ .grow = 1, .basis = 0 }, &.{}),
        zigui.col(.{
            .grow = EDITOR_GROW,
            .basis = 0,
            .max_width = EDITOR_MAX_W,
        }, if (request_panel.mobile_flows(app)) &.{
            zigui.scroll(&app.kv_scroll, .{ .grow = 1 }, zigui.col(.{}, &.{
                url_bar.mobile_header(f, app, active),
                request_panel.mobile_sections_flow(f, app, active),
            })),
            zigui.col(.{ .shrink = 0 }, &.{send_bar(f, app, if (last_link) active.response else null)}),
        } else &.{
            focus_mode.collapse(.url, url_bar.mobile_header(f, app, active)),
            zigui.col(.{ .grow = 1, .basis = 0 }, &.{request_panel.mobile_sections(f, app, active)}),
            zigui.col(.{ .shrink = 0 }, &.{send_bar(f, app, if (last_link) active.response else null)}),
        }),
        zigui.col(.{ .grow = 1, .basis = 0 }, &.{}),
    });
}

// A per-pane header: title, optional leading control, and a trailing collapse toggle.
// Save in the request pane's bar on two panes, where the page bar and its actions aren't.
fn pane_save(f: *Frame, app: *App) ?*Node {
    std.debug.assert(two_pane);
    if (!offers_save(app.active_dirty, if (active_request(app)) |a| a.draft else false)) return null;
    return icon_btn(f, app, .save, "Save request", request_save.save_active);
}

fn pane_bar(f: *Frame, app: *App, title: []const u8, leading: ?*Node, pane: Pane, comptime on_collapse: fn (*App) void, pad: f32) *Node {
    return pane_bar_with(f, app, title, leading, pane, on_collapse, pad, null);
}

// The panes that fold, each named on its own fold and unfold buttons.
const Pane = enum {
    list,
    request,
    response,

    fn hide(self: Pane) []const u8 {
        return switch (self) {
            .list => "Hide list",
            .request => "Hide request",
            .response => "Hide response",
        };
    }

    fn show(self: Pane) []const u8 {
        return switch (self) {
            .list => "Show list",
            .request => "Show request",
            .response => "Show response",
        };
    }
};

// pane_bar with an optional control just before the collapse button.
fn pane_bar_with(f: *Frame, app: *App, title: []const u8, leading: ?*Node, pane: Pane, comptime on_collapse: fn (*App) void, pad: f32, trailing: ?*Node) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    if (leading) |l| kids.append(f.arena, l) catch {};
    kids.append(f.arena, zigui.text(title, .{ .size = 15, .weight = .semi_bold, .color = t.foreground, .truncate = true })) catch {};
    kids.append(f.arena, zigui.col(.{ .grow = 1 }, &.{})) catch {};
    if (trailing) |n| kids.append(f.arena, n) catch {};
    kids.append(f.arena, icon_btn(f, app, .sidebar, pane.hide(), on_collapse)) catch {};
    // The title's ink and the collapse glyph's ink land on the content edges below (16dp in):
    // the button's 34dp box centers an 18dp glyph, so it sits 8dp in from its own edge.
    return zigui.row(.{ .height = PANE_BAR_H, .shrink = 0, .cross = .center }, &.{
        zigui.col(.{ .width = pad, .shrink = 0 }, &.{}),
        zigui.row(.{ .grow = 1, .min_width = 0, .cross = .center, .gap = .{ .px = 8 } }, kids.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .width = PANE_PAD_RIGHT, .shrink = 0 }, &.{}),
    });
}

fn collapsed_strip(f: *Frame, app: *App, pane: Pane, comptime on_expand: fn (*App) void) *Node {
    const t = f.theme;
    std.debug.assert(two_pane); // only the panes fold
    std.debug.assert(t.background.a > 0); // an opaque ground, as the pane had open
    // The pane's own ground: folded, a list keeps the color it had open.
    return zigui.col(.{
        .width = COLLAPSED_W,
        .bg = t.background,
        .cross = .center,
        .gap = .{ .px = 8 },
    }, &.{
        // At the window's leading edge an iPad window's controls take the top corner.
        zigui.col(.{ .height = 8 + if (g_rail == 0) f.window_controls.top else 0 }, &.{}),
        icon_btn(f, app, .sidebar, pane.show(), on_expand),
    });
}

fn icon_btn(
    f: *Frame,
    app: *App,
    ico: zigui.Icon,
    label: []const u8,
    comptime handler: fn (*App) void,
) *Node {
    const t = f.theme;
    return zigui.col(.{
        .semantics = &.{ .label = label },
        .width = 34,
        .height = 34,
        .radius = 17,
        .cross = .center,
        .justify = .center,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
        .on_click = zigui.on(App, handler),
        .click_ctx = app,
    }, &.{zigui.icon(ico, .{ .size = 18, .color = t.muted_foreground })});
}

fn back_btn(f: *Frame, app: *App) *Node {
    return icon_btn_icon(f, app, .chevron_left, "Back", close_settings_page, f.theme.foreground);
}

fn icon_btn_icon(
    f: *Frame,
    app: *App,
    ico: zigui.Icon,
    label: []const u8,
    comptime handler: fn (*App) void,
    col: zigui.Rgba,
) *Node {
    const t = f.theme;
    return zigui.col(.{
        .semantics = &.{ .label = label },
        .width = 34,
        .height = 34,
        .radius = 17,
        .cross = .center,
        .justify = .center,
        .hover_bg = zigui.mix(t.background, t.muted, 0.4),
        .on_click = zigui.on(App, handler),
        .click_ctx = app,
    }, &.{zigui.icon(ico, .{ .size = 20, .color = col })});
}

fn placeholder(f: *Frame, s: []const u8) *Node {
    return zigui.col(.{ .grow = 1, .cross = .center, .justify = .center, .pad = .{ .px = 20 } }, &.{
        zigui.text(s, .{ .size = 13, .color = f.theme.muted_foreground }),
    });
}

fn drag_divider(f: *Frame, app: *App, on_drag: *const fn (?*anyopaque, f32, f32) void, enabled: bool) *Node {
    const t = f.theme;
    return zigui.col(.{
        .width = DIVW,
        .cross = .center,
        .justify = .center,
        .hover_bg = if (enabled) zigui.mix(t.background, t.foreground, 0.08) else null,
        .on_drag = if (enabled) on_drag else null,
        .on_drag_end = if (enabled) drag_end else null,
        .click_ctx = app,
    }, &.{
        zigui.col(.{ .width = 2, .height = 30, .radius = 1, .bg = zigui.mix(t.background, t.foreground, 0.18) }, &.{}),
    });
}

const RailPick = struct { app: *App, idx: usize };

// The rail's menu button opens a drawer over the panes that names each destination. iOS
// keeps the rail icons only, so the list keeps the width a labelled rail would take; Android
// draws the M3 collapsed rail, 96dp with a 56x32 pill and a label under each icon.
const M3_RAIL = zigui.adaptive.tab_bar_docked;
const RAIL_W: f32 = if (M3_RAIL) 96 else 64;
const PANE_PAD: f32 = 12;
// The eye reads an icons-only rail as the gutter up to the list's content (rail + the
// pane's inset), so its icons center there; a labelled one centers in its own box.
const RAIL_CX: f32 = if (M3_RAIL) RAIL_W / 2 else (RAIL_W + PANE_PAD) / 2;
const RAIL_ICON: f32 = if (M3_RAIL) 24 else 22;
const RAIL_PILL_W: f32 = 56;
const RAIL_PILL_H: f32 = 32;
const RAIL_LABEL_GAP: f32 = 4;
const DRAWER_W: f32 = 280;
const PANE_BAR_H: f32 = 56;
// A sheet's content sits 16dp in; a title's ink lands on that edge once its glyph side
// bearing is taken off.
const SHEET_TITLE_PAD: f32 = 15.25;
const PANE_PAD_RIGHT: f32 = 16 - 8 - 1.5; // Lucide draws 1.5dp in from its 18dp box
const RAIL_HEAD_H: f32 = PANE_BAR_H; // the menu button lines up with the pane titles
// An M3 item: the pill, then a 16dp label line 4dp under it.
const RAIL_ITEM_H: f32 = if (M3_RAIL) RAIL_PILL_H + RAIL_LABEL_GAP + 16 else 40;
const RAIL_GAP: f32 = if (M3_RAIL) 12 else 10;
// How far an item's icon center sits above the item's center (the label hangs below it).
const RAIL_ICON_DY: f32 = if (M3_RAIL) RAIL_ITEM_H / 2 - RAIL_PILL_H / 2 else 0;
const RAIL_LEAD: f32 = 10; // extra room between the menu button and the destinations
var drawer_open = false;
var drawer_back: zigui.NavStack = .{};

// While a menu, sheet or dialog is open, Back closes it instead of leaving the app or
// popping the page under it. Returns whether one was open, so the caller skips its own
// Back handling this frame (the depth the last handle_back publishes is what Android reads).
var overlay_back_stack: zigui.NavStack = .{};
var overlay_seen = false; // what overlay_back saw this frame, checked again by the hud

// Android's system Back closes an open find bar before it pops the page. iOS does not: its
// back button and edge swipe leave the page, and the bar goes with it (as the find navigator
// does in the built-in apps), so there find is not an overlay that holds Back.
fn any_overlay(app: *App) bool {
    const find_holds_back = builtin.abi.isAndroid() and app.find.open;
    const search_holds_back = builtin.abi.isAndroid() and search_open;
    return over_find(app) or find_holds_back or search_holds_back;
}

// What draws over the page; an open find bar sits under all of it, so Back reaches it last.
fn over_find(app: *App) bool {
    return app.overlay_active() or app.export_dialog.open or fragments_modal(app) or addon_overlay(app) or
        env_screen.alert_open() or scope_screen.alert_open();
}

// An addon page's own sheet or alert, which Back closes before the page.
fn addon_overlay(app: *App) bool {
    return @hasDecl(addon, "overlay_open") and addon.overlay_open(app);
}

// The Fragments editor as a modal (two panes); as a pushed page, Back pops the page instead.
fn fragments_modal(app: *const App) bool {
    return app.fragments_editor.open and !app.fragments_editor.as_page;
}

fn overlay_back(app: *App) bool {
    overlay_seen = any_overlay(app);
    if (!overlay_seen) {
        if (overlay_back_stack.depth != 1) overlay_back_stack.go("base", "Base");
        return false;
    }
    if (overlay_back_stack.depth != 2) {
        overlay_back_stack.go("base", "Base");
        overlay_back_stack.push("overlay", "Overlay");
    }
    zigui.handle_back(&overlay_back_stack);
    if (overlay_back_stack.depth == 1) {
        close_top_overlay(app);
        // The overlay was already built this frame, before the body; draw one more so
        // the closed sheet does not linger on screen.
        zigui.animate();
    }
    return true;
}

fn close_top_overlay(app: *App) void {
    if (!over_find(app) and search_open) return close_search(app); // the search screen has no find
    if (!over_find(app)) return find.close(app);
    if (workspace_wait.on_top) return switcher.cancel_wait(app);
    if (app.menu_open()) {
        // A sheet slides away first and closes the menu when it has gone, as a tap outside does.
        if (overlay.sheet_shown(app)) return zigui.adaptive.sheet_dismiss(&overlay.sheet_state);
        return app.close_menu();
    }
    if (env_screen.alert_open()) return env_screen.close_alert();
    if (scope_screen.alert_open()) return scope_screen.close_alert();
    if (comptime @hasDecl(addon, "overlay_back")) if (addon_overlay(app)) return addon.overlay_back(app);
    if (app.confirm.open) {
        app.confirm.open = false;
        return;
    }
    if (app.alert.open) {
        app.alert.open = false;
        return;
    }
    if (app.file_prompt.open) return file_prompt.cancel(app); // the send it held stays unsent
    if (app.crud.rename_open) {
        app.crud.rename_open = false;
        return;
    }
    // Below the dialogs drawn over it, as the overlay stacks them; close saves the library.
    if (fragments_modal(app)) return fragments_editor.close(app);
    // Its sheet goes the way a swipe takes it, so the passphrase is wiped on the way out.
    if (app.dvex_dialog.open) return dvex_dialog.dismiss(app);
    if (app.share_image.open) return share_image.dismiss(app);
    if (watch_sheet.is_open()) return watch_sheet.back(app);
    app.variant_picker.open = false;
    app.import_dialog.open = false;
    app.export_dialog.open = false;
    // Desktop dialogs with no way in on a phone today; listed so Back never sticks on one.
    app.clone_dialog.open = false;
    app.variant_dialog.open = false;
    app.code_snippet.open = false;
    if (app.palette.open) { // as the palette's own close: its index goes with it
        app.palette.open = false;
        app.palette.free_index(app.sys.gpa);
    }
    app.save_dialog.open = false;
    app.save_example_dialog.open = false;
    app.cookies_manager.open = false;
    app.env_manager.open = false;
    app.client_certs.open = false;
    app.tab_close.open = false;
    app.settings.open = false;
}

fn toggle_drawer(_: *App) void {
    drawer_open = !drawer_open;
}
fn close_drawer(_: *App) void {
    drawer_open = false;
}
fn eat_drawer(_: *App) void {}

fn nav_rail(f: *Frame, app: *App) *Node {
    // The open drawer redraws these icons in place; blurred copies under its glass would halo.
    if (drawer_open) return zigui.col(.{ .width = RAIL_W, .shrink = 0, .bg = f.theme.background }, &.{});
    var kids: std.ArrayList(*Node) = .empty;
    // An iPad window's controls take the top leading corner; the rail starts below them.
    const controls = zigui.col(.{ .height = f.window_controls.top, .shrink = 0 }, &.{});
    kids.append(f.arena, controls) catch {};
    kids.append(f.arena, zigui.row(.{ .height = RAIL_HEAD_H, .shrink = 0, .cross = .center, .justify = .center }, &.{
        icon_btn_icon(f, app, .menu, "Menu", toggle_drawer, f.theme.foreground),
    })) catch {};
    kids.append(f.arena, zigui.col(.{ .height = RAIL_LEAD }, &.{})) catch {};
    for (items, 0..) |it, i| {
        if (i == @backingInt(Tab.settings)) kids.append(f.arena, dots(f, 5)) catch {};
        kids.append(f.arena, rail_btn(f, app, it, i)) catch {};
    }
    return zigui.row(.{ .width = RAIL_W, .shrink = 0, .bg = f.theme.background }, &.{
        zigui.col(.{ .width = 2 * RAIL_CX - RAIL_W }, &.{}),
        zigui.col(.{ .grow = 1, .cross = .center, .gap = .{ .px = RAIL_GAP } }, kids.toOwnedSlice(f.arena) catch &.{}),
    });
}

fn rail_btn(f: *Frame, app: *App, it: zigui.adaptive.TabBarItem, i: usize) *Node {
    const t = f.theme;
    const active = i == tab;
    const p = f.arena.create(RailPick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .idx = i };
    if (M3_RAIL) return m3_rail_btn(f, it, active, p);
    return zigui.col(.{
        .width = 48,
        .height = RAIL_ITEM_H,
        .radius = 12,
        .cross = .center,
        .justify = .center,
        .bg = if (active) zigui.mix(t.background, t.primary, 0.16) else null,
        .hover_bg = zigui.mix(t.background, t.foreground, 0.1),
        .on_click = rail_tap,
        .click_ctx = p,
        .semantics = &.{ .label = it.label },
    }, &.{zigui.icon(it.icon, .{ .size = 22, .color = if (active) t.primary else t.muted_foreground, .filled = active })});
}

// The pill and ink as the M3 navigation bar draws them, so the rail and the bar match.
fn m3_rail_btn(f: *Frame, it: zigui.adaptive.TabBarItem, active: bool, p: *RailPick) *Node {
    const t = f.theme;
    std.debug.assert(p.idx < items.len);
    std.debug.assert(active == (p.idx == tab));
    const ink = if (active) t.foreground else t.muted_foreground;
    const pill = zigui.material.nav_pill_color(t);
    return zigui.col(.{
        .width = RAIL_W,
        .height = RAIL_ITEM_H,
        .cross = .center,
        .on_click = rail_tap,
        .click_ctx = p,
    }, &.{
        zigui.row(.{
            .width = RAIL_PILL_W,
            .height = RAIL_PILL_H,
            .shrink = 0,
            .radius = RAIL_PILL_H / 2,
            .cross = .center,
            .justify = .center,
            .bg = if (active) pill else null,
            .hover_bg = zigui.mix(t.background, t.foreground, 0.1),
        }, &.{zigui.icon(it.icon, .{ .size = RAIL_ICON, .color = ink, .filled = active })}),
        zigui.col(.{ .height = RAIL_LABEL_GAP, .shrink = 0 }, &.{}),
        zigui.text(it.label, .{
            .size = 12,
            .weight = if (active) .semi_bold else .medium,
            .color = ink,
            .truncate = true,
        }),
    });
}

fn rail_tap(ctx: ?*anyopaque) void {
    const p: *RailPick = @ptrCast(@alignCast(ctx.?));
    drawer_open = false;
    select(p.app, p.idx);
}

// A dotted rule between destination groups.
fn dots(f: *Frame, n: usize) *Node {
    const c = zigui.mix(f.theme.background, f.theme.foreground, 0.28);
    var kids: std.ArrayList(*Node) = .empty;
    for (0..n) |_| kids.append(f.arena, zigui.col(.{ .width = 2, .height = 2, .radius = 1, .bg = c }, &.{})) catch {};
    return zigui.row(.{ .height = 6, .cross = .center, .gap = .{ .px = 4 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

// The open drawer: a floating, slightly see-through panel over the left edge. Every
// offset below lands the menu button and each icon exactly where the rail draws them,
// so opening it only adds the labels. A tap outside closes it; the panel eats its own.
const DRAWER_TOP: f32 = DRAWER_INSET; // the same gap above, beside and below the panel
const DRAWER_INSET: f32 = 8;
const DRAWER_MARGIN: f32 = 4; // between the panel edge and a row's pill
const DRAWER_ROW_H: f32 = if (M3_RAIL) 56 else 44; // M3 drawer items are 56dp

fn nav_drawer(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    for (items, 0..) |it, i| {
        if (i == @backingInt(Tab.settings)) rows.append(f.arena, zigui.row(.{
            .height = 6 + DRAWER_ROW_H - RAIL_ITEM_H,
            .cross = .center,
            .justify = .center,
        }, &.{dots(f, 42)})) catch {};
        rows.append(f.arena, drawer_row(f, app, it, i)) catch {};
    }
    const head_h = RAIL_HEAD_H - 2 * DRAWER_TOP;
    const first_top = RAIL_HEAD_H + 2 * RAIL_GAP + RAIL_LEAD +
        (RAIL_ITEM_H - DRAWER_ROW_H) / 2 - RAIL_ICON_DY;
    var bg = zigui.mix(t.background, t.foreground, 0.06);
    bg.a = 0.86;
    var edge = zigui.mix(t.background, t.foreground, 0.14);
    edge.a = 0.6;
    const panel = zigui.col(.{
        .width = DRAWER_W,
        .radius = 24,
        .bg = bg,
        .border = edge,
        .frost = true,
        .on_click = zigui.on(App, eat_drawer),
        .click_ctx = app,
    }, &.{
        zigui.row(.{ .height = head_h, .cross = .center }, &.{
            zigui.col(.{ .width = RAIL_CX - DRAWER_INSET - 17 }, &.{}),
            icon_btn_icon(f, app, .menu, "Menu", toggle_drawer, t.foreground),
        }),
        zigui.col(.{ .height = first_top - DRAWER_TOP - head_h }, &.{}),
        zigui.row(.{}, &.{
            zigui.col(.{ .width = DRAWER_MARGIN }, &.{}),
            zigui.col(.{ .grow = 1, .gap = .{ .px = DRAWER_ROW_GAP } }, rows.toOwnedSlice(f.arena) catch &.{}),
            zigui.col(.{ .width = DRAWER_MARGIN }, &.{}),
        }),
    });
    return zigui.col(.{ .grow = 1, .on_click = zigui.on(App, close_drawer), .click_ctx = app }, &.{
        zigui.col(.{ .height = DRAWER_TOP + f.window_controls.top }, &.{}),
        zigui.row(.{ .grow = 1 }, &.{ zigui.col(.{ .width = DRAWER_INSET }, &.{}), panel }),
        zigui.col(.{ .height = DRAWER_INSET + g_bottom }, &.{}),
    });
}
const DRAWER_ROW_GAP: f32 = RAIL_ITEM_H + RAIL_GAP - DRAWER_ROW_H;

fn drawer_row(f: *Frame, app: *App, it: zigui.adaptive.TabBarItem, i: usize) *Node {
    const t = f.theme;
    const active = i == tab;
    const p = f.arena.create(RailPick) catch return zigui.col(.{}, &.{});
    p.* = .{ .app = app, .idx = i };
    // A lead, not a pad: a pad would also eat the row's height and push the icon off the rail's.
    const lead = RAIL_CX - DRAWER_INSET - DRAWER_MARGIN - RAIL_ICON / 2;
    std.debug.assert(i < items.len);
    std.debug.assert(active == (p.idx == tab));
    return zigui.row(.{
        .height = DRAWER_ROW_H,
        .radius = if (M3_RAIL) DRAWER_ROW_H / 2 else 12,
        .cross = .center,
        .bg = if (active) zigui.mix(t.background, t.foreground, 0.1) else null,
        .hover_bg = zigui.mix(t.background, t.foreground, 0.14),
        .on_click = rail_tap,
        .click_ctx = p,
    }, &.{
        zigui.col(.{ .width = lead, .shrink = 0 }, &.{}),
        zigui.icon(it.icon, .{
            .size = RAIL_ICON,
            .color = if (active) t.primary else t.muted_foreground,
            .filled = active,
        }),
        zigui.col(.{ .width = 16, .shrink = 0 }, &.{}),
        zigui.text(it.label, .{ .size = 16, .weight = if (active) .semi_bold else .normal, .color = t.foreground }),
    });
}

// Back from the settings page open in the list pane: Appearance or Licenses.
fn close_settings_page(app: *App) void {
    _ = app;
    settings_screen.close_theme();
    settings_screen.close_licenses();
}

fn list_pane(f: *Frame, app: *App, page: ListPage) *Node {
    return switch (@as(Tab, @fromBackingInt(@intCast(tab)))) {
        .collections => collections_screen(f, app),
        .environments => env_pane(f, app, page == .env_form),
        .history => zigui.scroll(&scroll_history, .{ .grow = 1 }, under_bar(history_screen.view(f, app))),
        // Each page keeps its own scroll, so Settings is where it was after Back.
        .settings => switch (page) {
            .theme => zigui.scroll(
                &scroll_theme,
                .{ .grow = 1 },
                under_bar(settings_screen.theme_view(f, app)),
            ),
            .licenses => zigui.scroll(
                &settings_screen.licenses_scroll,
                .{ .grow = 1 },
                under_bar(settings_screen.licenses_view(f, app)),
            ),
            .root, .env_form => zigui.scroll(
                &scroll_settings,
                .{ .grow = 1 },
                under_bar(settings_screen.view(f, app)),
            ),
        },
    };
}

// The response column content, mirroring response_screen's states without the navigator.
fn response_inner(f: *Frame, app: *App, active: @TypeOf(app.tabs[0])) *Node {
    if (live_screen.shown(app, active)) return live_screen.view(f, app, active, open_event);
    if (net_send.busy(app) and active.response == null) return sending_view(f);
    if (net_send.busy(app)) return zigui.col(.{ .grow = 1 }, &.{
        zigui.progress_indeterminate(3),
        zigui.col(.{ .grow = 1 }, &.{response_panel.mobile_body(f, app, active)}),
    });
    return response_panel.mobile_body(f, app, active);
}

// The screen for a route. A pure builder (nav_page runs it twice mid-slide), reusing the real
// Dover views single-pane.
fn dispatch(f: *Frame, app: *App, route: []const u8) *Node {
    if (std.mem.eql(u8, route, "request")) return request_screen(f, app);
    if (std.mem.eql(u8, route, "response")) return response_screen(f, app);
    if (std.mem.eql(u8, route, code_screen.ROUTE)) {
        const active = active_request(app) orelse return empty_state.view(f, app);
        return code_screen.view(f, app, active);
    }
    if (std.mem.eql(u8, route, live_screen.EVENT_ROUTE)) {
        const active = active_request(app) orelse return empty_state.view(f, app);
        return live_screen.event_page(f, app, active, nav.current_args());
    }
    if (std.mem.eql(u8, route, "environments"))
        return env_pane(f, app, true); // one pane: the form is a page of its own
    if (std.mem.eql(u8, route, "history"))
        return zigui.scroll(&scroll_history, .{ .grow = 1 }, under_bar(history_screen.view(f, app)));
    if (std.mem.eql(u8, route, "settings"))
        return zigui.scroll(&scroll_settings, .{ .grow = 1 }, under_bar(settings_screen.view(f, app)));
    if (std.mem.eql(u8, route, "theme"))
        return zigui.scroll(&scroll_theme, .{ .grow = 1 }, under_nav(f, settings_screen.theme_view(f, app)));
    if (std.mem.eql(u8, route, "licenses"))
        return zigui.scroll(&settings_screen.licenses_scroll, .{ .grow = 1 }, under_nav(f, settings_screen.licenses_view(f, app)));
    if (std.mem.eql(u8, route, "addon")) return addon_screen(f, app);
    if (is_runner_route(route)) return runner_page(f, app, route);
    if (std.mem.eql(u8, route, scope_auth.ROUTE)) return scope_auth_screen(f, app);
    if (std.mem.eql(u8, route, scope_screen.ROUTE)) return scope_page(f, app);
    if (std.mem.eql(u8, route, "fragments")) return fragments_editor.page(f, app);
    if (std.mem.eql(u8, route, "script")) return script_screen(f, app);
    if (std.mem.eql(u8, route, "variable"))
        return zigui.scroll(&scroll_variable, .{ .grow = 1 }, under_nav(f, env_screen.var_form(f, app, nav.current_args())));
    if (std.mem.eql(u8, route, "assertion")) {
        const active = active_request(app) orelse return empty_state.view(f, app);
        workbench.prepare(f, app, active); // keeps the working copy saved while the form edits it
        const i = std.fmt.parseInt(usize, nav.current_args(), 10) catch 0;
        return zigui.scroll(&scroll_assertion, .{ .grow = 1 }, under_nav(f, assert_editor.touch_edit(f, app, i)));
    }
    if (std.mem.eql(u8, route, collections_list.ROUTE)) {
        const list = collections_list.container(f, app, &nav, nav.current_args());
        return zigui.scroll(container_scroll(), .{ .grow = 1 }, under_nav(f, list));
    }
    return collections_screen(f, app);
}

var scroll_addon: zigui.ScrollState = .{};
var scroll_assertion: zigui.ScrollState = .{};
var scroll_variable: zigui.ScrollState = .{};

var g_addon_tail: f32 = 0; // the home indicator's band a grouped addon page scrolls under

// Whether the open addon page is a grouped list, so the page takes the list's gray.
fn addon_grouped(app: *App) bool {
    if (!@hasDecl(addon, "pane_grouped")) return false;
    const i = app.active_tab;
    if (i >= app.open_count or app.open_tabs[i].kind != .addon) return false;
    return addon.pane_grouped(app.open_tabs[i].addon_surface);
}

// An addon page opened from Settings, drawn by the addon itself.
// A collection's, folder's or the workspace's settings page. The scope is the active tab's.
var scroll_scope: zigui.ScrollState = .{};
fn scope_page(f: *Frame, app: *App) *Node {
    const i = app.active_tab;
    if (i >= app.tabs.len or app.tabs[i].kind != .variables) return empty_state.view(f, app);
    const t = app.tabs[i];
    return zigui.scroll(&scroll_scope, .{ .grow = 1 }, under_nav(f, scope_screen.view(f, app, t.scope_type, t.scope_id)));
}

// A collection's or folder's auth, from its Settings action. The scope is the active tab's.
var scroll_scope_auth: zigui.ScrollState = .{};
fn scope_auth_screen(f: *Frame, app: *App) *Node {
    const i = app.active_tab;
    if (i >= app.tabs.len or app.tabs[i].kind != .variables) return empty_state.view(f, app);
    const t = app.tabs[i];
    if (t.scope_type != .collection and t.scope_type != .folder) return empty_state.view(f, app);
    if (app.vars_panel.auth.focused == 0) scope_auth.commit(app);
    return zigui.scroll(&scroll_scope_auth, .{ .grow = 1 }, under_nav(f, scope_auth.touch_view(f, app, t.scope_type, t.scope_id)));
}

fn addon_screen(f: *Frame, app: *App) *Node {
    const n = app.open_count;
    const i = app.active_tab;
    const page = if (i < n and app.open_tabs[i].kind == .addon) addon.pane(f, app, app.open_tabs[i].addon_surface) else null;
    const content = under_nav(f, page orelse zigui.col(.{}, &.{}));
    // Its list runs under the home indicator, or in two panes to the window's foot (g_bottom
    // is the sheet's own there); the end of the scroll clears it.
    const tail = if (two_pane) g_bottom else g_addon_tail;
    std.debug.assert(tail >= 0);
    std.debug.assert(n <= app.open_tabs.len);
    if (tail == 0) return zigui.scroll(&scroll_addon, .{ .grow = 1 }, content);
    return zigui.scroll(&scroll_addon, .{ .grow = 1 }, zigui.col(.{}, &.{
        content,
        zigui.col(.{ .height = tail, .shrink = 0 }, &.{}),
    }));
}

// A pushed screen's scroll content, starting below the nav bar it scrolls under (0 off iOS).
fn under_nav(f: *Frame, content: *Node) *Node {
    return zigui.col(.{}, &.{
        zigui.col(.{ .height = zigui.adaptive.body_inset(f, false), .shrink = 0 }, &.{}),
        content,
    });
}

// The scroll a pushed screen's content runs under the bar with, when it has one; the bar's
// scroll edge shows only once that content is under it.
// One scroll per stacked collection or folder screen, so going back finds the list as it was;
// a screen opened on another container starts at the top.
var scroll_containers: [8]zigui.ScrollState = @splat(.{});
var scroll_owner: [8][64]u8 = undefined;
var scroll_owner_len: [8]usize = @splat(0);
fn container_scroll() *zigui.ScrollState {
    const d = @min(nav.current_depth(), scroll_containers.len - 1);
    const id = nav.current_args();
    if (!std.mem.eql(u8, scroll_owner[d][0..scroll_owner_len[d]], id)) {
        scroll_containers[d] = .{};
        scroll_owner_len[d] = @min(id.len, scroll_owner[d].len);
        @memcpy(scroll_owner[d][0..scroll_owner_len[d]], id[0..scroll_owner_len[d]]);
    }
    return &scroll_containers[d];
}

// A container screen whose collection or folder is gone (deleted from its own menu, or by a
// sync) leaves the stack instead of showing a dead page with dead buttons.
fn drop_gone_container(app: *App) void {
    if (!std.mem.eql(u8, nav.current(), collections_list.ROUTE)) return;
    if (!collections_list.exists(app, nav.current_args())) nav.pop();
}

fn pushed_scroll(app: *App) ?*zigui.ScrollState {
    if (std.mem.eql(u8, nav.current(), collections_list.ROUTE)) return container_scroll();
    if (std.mem.eql(u8, nav.current(), "theme")) return &scroll_theme;
    if (std.mem.eql(u8, nav.current(), "licenses")) return &settings_screen.licenses_scroll;
    if (std.mem.eql(u8, nav.current(), "addon")) return &scroll_addon;
    if (std.mem.eql(u8, nav.current(), runner.ROUTE)) return &app.runner.options_scroll;
    if (std.mem.eql(u8, nav.current(), runner.RESULTS_ROUTE)) return &app.runner.results_scroll;
    if (std.mem.eql(u8, nav.current(), runner.DETAIL_ROUTE)) return &app.runner.detail_scroll;
    if (std.mem.eql(u8, nav.current(), "assertion")) return &scroll_assertion;
    if (std.mem.eql(u8, nav.current(), "variable")) return &scroll_variable;
    if (std.mem.eql(u8, nav.current(), scope_auth.ROUTE)) return &scroll_scope_auth;
    if (std.mem.eql(u8, nav.current(), scope_screen.ROUTE)) return &scroll_scope;
    return null;
}

var search_field: zigui.TextField = .{};
const SEARCH_ID: u32 = 7400; // and 7401: see search_alt
// iOS clears the field in place by moving the editor to the other of two ids: a new id
// re-seeds the native editor from the (now empty) buffer while the keyboard stays up.
var search_alt: u32 = 0;
fn search_id() u32 {
    return SEARCH_ID + search_alt;
}

// Two panes type in the list pane's own field: its first focus opens the search there.
fn focus_search(app: *App) void {
    if (two_pane and !search_open) return open_search(app); // it focuses the field itself
    app.editors.focus_input(search_id());
}
// The clear inside the iOS field: the text goes, the field keeps the keyboard.
fn erase_search(app: *App) void {
    search_field.len = 0;
    search_alt ^= 1;
    app.editors.focus_input(search_id());
}
fn clear_search(app: *App) void {
    search_field.len = 0;
    // Blur, not refocus: a focused field's native editor re-syncs its own text into the
    // buffer every frame, which would instantly undo the clear.
    app.editors.blur();
}

// The phone's search screen opens over the Collections tab from the iOS bar's glass search button, or from the M3
// search bar at the top of Android's Collections: the field where the bar was, and
// search_screen's hits under it (the desktop palette's search). Closing frees the index.

var search_open = false;
var scroll_search: zigui.ScrollState = .{};

fn open_search(app: *App) void {
    if (search_open) return; // a second tap that reached the bar before the screen drew
    std.debug.assert(!app.palette.open); // the palette and this screen share one index
    search_open = true;
    search_field.len = 0;
    search_alt ^= 1; // a fresh editor, seeded from the empty buffer
    scroll_search = .{};
    search_screen.begin(app);
    focus_search(app);
}

fn close_search(app: *App) void {
    if (!search_open) return;
    search_open = false;
    clear_search(app);
    search_screen.end(app);
    std.debug.assert(search_field.len == 0);
}

// The palette opened over the screen (built before the body this frame) and rebuilt the index
// for itself: the screen goes without freeing it, and the palette's close frees it.
fn hand_to_palette(app: *App) void {
    std.debug.assert(search_open);
    std.debug.assert(app.palette.open);
    search_open = false;
    clear_search(app);
}

fn search_bar_actions(f: *Frame, app: *App) []const zigui.adaptive.BarAction {
    std.debug.assert(platform.is_cupertino);
    const out = f.arena.alloc(zigui.adaptive.BarAction, 2) catch return &.{};
    out[0] = .{ .icon = .search, .label = "Search", .on_click = zigui.on(App, open_search), .ctx = app };
    out[1] = .{ .icon = .plus, .label = "Add", .on_click = zigui.on(App, open_new_menu), .ctx = app, .rect_out = &app.collections_add_rect };
    return out;
}

fn search_page(f: *Frame, app: *App) *Node {
    std.debug.assert(search_open);
    std.debug.assert(!two_pane);
    const ios = platform.is_cupertino;
    const bg = if (ios) zigui.adaptive.list_background() else f.theme.background;
    g_page_bg = bg;
    const head = if (ios) zigui.col(.{
        .height = SEARCH_ROW_H,
        .shrink = 0,
        .justify = .center,
    }, &.{ios_search_bar(f, app)}) else material_search_head(f, app);
    // The list ends clear of the keyboard, so its last rows scroll up from under it.
    const foot = zigui.keyboard_inset() + 16;
    return zigui.col(.{ .grow = 1, .bg = bg }, &.{
        head,
        zigui.scroll(&scroll_search, .{ .grow = 1 }, zigui.col(.{}, &.{
            search_screen.view(f, app, search_field.slice(), &search_actions, close_search),
            zigui.col(.{ .height = foot, .shrink = 0 }, &.{}),
        })),
    });
}

const SEARCH_ROW_H: f32 = 56; // the field's 44pt row, as tall as the nav row it stands in for

// M3's full-screen search view header: 72dp, the back arrow's 48dp button 4 in (its glyph 16
// in), the text 72 in as a toolbar title with a navigation icon, a clear button once it holds
// text, and a divider under it. It keeps the page's color, as the status bar above it does.
const VIEW_HEAD_H: f32 = 72;
const VIEW_TEXT_GAP: f32 = 8; // then the input's own inset: 4 + 48 + 8 + 12 = 72

fn material_search_head(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const id = search_id();
    std.debug.assert(!platform.is_cupertino);
    std.debug.assert(BAR_TRAIL + BAR_BUTTON + VIEW_TEXT_GAP + INPUT_PAD == 72);
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .width = BAR_TRAIL, .shrink = 0 }, &.{})) catch {};
    const back = icon_button(f, .arrow_left, "Back", zigui.on(App, close_search), app, null);
    kids.append(f.arena, back) catch {};
    kids.append(f.arena, zigui.col(.{ .width = VIEW_TEXT_GAP, .shrink = 0 }, &.{})) catch {};
    kids.append(f.arena, zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
        zigui.text_input(&search_field, .{
            .id = id,
            .frameless = true,
            .focused = app.editors.focused_input == id,
            .font_size = 16,
            .placeholder = "Search requests",
            .on_focus = zigui.on(App, focus_search),
        }),
    })) catch {};
    if (search_field.len > 0) {
        const erase = zigui.on(App, erase_search);
        const clear = icon_button(f, .close, "Clear search", erase, app, null);
        kids.append(f.arena, clear) catch {};
    }
    kids.append(f.arena, zigui.col(.{ .width = BAR_TRAIL, .shrink = 0 }, &.{})) catch {};
    return zigui.col(.{ .shrink = 0 }, &.{
        zigui.row(.{ .height = VIEW_HEAD_H, .cross = .center }, kids.items),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

// The palette's commands that mean something on a phone.
const search_actions = [_]search_screen.Action{
    .{ .icon = .file_plus, .label = "New request", .run = new_request },
    .{ .icon = .database, .label = "New collection", .run = new_collection },
    .{ .icon = .folder, .label = "Switch workspace", .run = workspace_sheet.open },
    .{ .icon = .layers, .label = "Environments", .run = go_environments },
    .{ .icon = .sun, .label = "Switch theme", .run = App.toggle_theme },
    .{ .icon = .gear, .label = "Settings", .run = go_settings },
};

fn new_request(app: *App) void {
    _ = crud.dispatch(app, null, "new-request");
}
fn new_collection(app: *App) void {
    _ = crud.dispatch(app, null, "new-collection");
}
fn go_environments(app: *App) void {
    select(app, @backingInt(Tab.environments));
}
fn go_settings(app: *App) void {
    select(app, @backingInt(Tab.settings));
}

// Collections = a native drill-down browser (the nav entry's args carry which folder) under
// the platform's way into search: the iOS bar's glass button, Android's M3 bar, or on two panes
// the list pane's own field, which opens the search screen in place.
fn collections_screen(f: *Frame, app: *App) *Node {
    const q = search_field.slice();
    // An iOS phone searches from the bar's glass button (search_page), so the list stands alone.
    if (platform.is_cupertino and g_scroll_top > 0) {
        return zigui.scroll(&scroll_collections, .{ .grow = 1 }, under_bar(collections_root(f, app)));
    }
    // An Android phone's bar opens that screen too; the bar here only stands at rest.
    if (!two_pane) return zigui.col(.{ .grow = 1 }, &.{
        search_bar(f, app),
        zigui.scroll(&scroll_collections, .{ .grow = 1 }, under_bar(collections_root(f, app))),
    });
    // Two panes keep the field atop the list pane and show the search screen under it.
    const content = if (search_open)
        zigui.scroll(&scroll_search, .{ .grow = 1 }, under_bar(search_screen.view(f, app, q, &search_actions, close_search)))
    else
        zigui.scroll(&scroll_collections, .{ .grow = 1 }, under_bar(collections_root(f, app)));
    return zigui.col(.{ .grow = 1 }, &.{ search_bar(f, app), content });
}

// One pane lists the collections to drill into; two panes (and reordering, which the cards
// carry) keep the card outline beside the detail.
fn collections_root(f: *Frame, app: *App) *Node {
    if (two_pane or app.reorder_id().len > 0) return collections_browser.view(f, app);
    return collections_list.root(f, app, &nav);
}

// M3's search bar: 56dp, fully round, a 24dp glyph 16 in and Body Large text 56 in. Its action,
// the "+" that makes a collection, request or folder, is a 48dp icon button inside at the end,
// as M3 puts a bar's trailing icons; it shows while the bar is at rest. Typing, the clear button
// stands beside the bar instead: a focused field's native editor claims the whole bar for taps.
const BAR_H: f32 = 56;
const BAR_LEAD: f32 = 16;
const BAR_GLYPH: f32 = 24;
const BAR_TEXT_GAP: f32 = 4; // the input insets its text INPUT_PAD more, so it starts 56 in
const INPUT_PAD: f32 = 12; // zigui's text input insets its text this far
const BAR_BUTTON: f32 = 48;
const BAR_TRAIL: f32 = 4; // a trailing button's 24dp glyph then sits 16 in from the end

fn search_bar(f: *Frame, app: *App) *Node {
    if (platform.is_cupertino) return ios_search_bar(f, app);
    const t = f.theme;
    const id = search_id();
    const focused = app.editors.focused_input == id;
    // A phone's bar opens the search screen, so it holds no editor; two panes type in place.
    const opens = !two_pane;
    const at_rest = opens or !search_open; // open, the bar ends on its close button instead
    std.debug.assert(!opens or !search_open); // the screen stands in for the bar while open
    var inside: std.ArrayList(*Node) = .empty;
    inside.append(f.arena, zigui.col(.{ .width = BAR_LEAD, .shrink = 0 }, &.{})) catch {};
    inside.append(f.arena, zigui.icon(.search, .{ .size = BAR_GLYPH, .color = t.muted_foreground })) catch {};
    inside.append(f.arena, zigui.col(.{ .width = BAR_TEXT_GAP, .shrink = 0 }, &.{})) catch {};
    inside.append(f.arena, if (opens) bar_hint(f) else zigui.col(.{ .grow = 1, .min_width = 0 }, &.{
        zigui.text_input(&search_field, .{
            .id = id,
            .frameless = true,
            .focused = focused,
            .font_size = 16,
            .placeholder = "Search requests",
            .on_focus = zigui.on(App, focus_search),
        }),
    })) catch {};
    if (at_rest) {
        const new_menu = zigui.on(App, open_new_menu);
        const add = icon_button(f, .plus, "Add", new_menu, app, &app.collections_add_rect);
        inside.append(f.arena, add) catch {};
    }
    inside.append(f.arena, zigui.col(.{ .width = if (at_rest) BAR_TRAIL else BAR_LEAD, .shrink = 0 }, &.{})) catch {};
    const pill = zigui.row(.{
        .grow = 1,
        .height = BAR_H,
        .cross = .center,
        .radius = BAR_H / 2,
        .bg = zigui.mix(t.background, t.foreground, 0.06),
        .on_click = if (opens) zigui.on(App, open_search) else zigui.on(App, focus_search),
        .click_ctx = app,
        // On a phone the bar opens the search page: it holds an Add button, so it names itself.
        .semantics = if (opens) &.{ .role = .button, .label = "Search requests" } else null,
    }, inside.toOwnedSlice(f.arena) catch &.{});
    if (opens or !search_open) {
        return zigui.row(.{ .pad = .{ .px = 16 }, .cross = .center }, &.{pill});
    }
    std.debug.assert(two_pane);
    return zigui.row(.{ .pad = .{ .px = 16 }, .cross = .center, .gap = .{ .px = 4 } }, &.{
        pill,
        icon_button(f, .close, "Close search", zigui.on(App, close_search), app, null),
    });
}

// The bar's placeholder where a phone has no editor, at the input's own text inset.
fn bar_hint(f: *Frame) *Node {
    std.debug.assert(!platform.is_cupertino);
    std.debug.assert(BAR_LEAD + BAR_GLYPH + BAR_TEXT_GAP + INPUT_PAD == 56);
    return zigui.row(.{ .grow = 1, .min_width = 0, .cross = .center }, &.{
        zigui.col(.{ .width = INPUT_PAD, .shrink = 0 }, &.{}),
        zigui.text("Search requests", .{
            .size = 16,
            .color = f.theme.muted_foreground,
            .truncate = true,
        }),
    });
}

// A 48dp icon button with a 24dp glyph, round on press.
// `label` names it for a screen reader (the glyph alone would read as its icon's name).
fn icon_button(
    f: *Frame,
    glyph: zigui.Icon,
    label: []const u8,
    on: zigui.ClickFn,
    app: *App,
    rect_out: ?*[4]f32,
) *Node {
    const t = f.theme;
    std.debug.assert(BAR_BUTTON >= 48); // the touch target
    std.debug.assert(label.len > 0);
    return zigui.col(.{
        .width = BAR_BUTTON,
        .height = BAR_BUTTON,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .radius = BAR_BUTTON / 2,
        .hover_bg = zigui.mix(t.background, t.foreground, 0.1),
        .on_click = on,
        .click_ctx = app,
        .rect_out = rect_out,
        .semantics = &.{ .label = label },
    }, &.{zigui.icon(glyph, .{ .size = BAR_GLYPH, .color = t.foreground })});
}

// The iOS 27 search field, measured on UISearchController's stacked placement: a 44pt
// capsule 16pt in from the sides, a 17pt glyph and text, the page's fill at rest. Focused it
// turns to glass with a hairline, a clear button joins it once it holds text, and a round
// glass close button beside it ends the search (the "+" stands there otherwise).
fn ios_search_bar(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const id = search_id();
    const focused = app.editors.focused_input == id;
    const active = focused or search_field.len > 0;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.col(.{ .width = 16, .shrink = 0, .cross = .center }, &.{
        zigui.icon(.search, .{ .size = 17, .color = t.foreground }),
    })) catch {};
    kids.append(f.arena, zigui.col(.{ .grow = 1, .min_width = 0 }, &.{zigui.text_input(&search_field, .{
        .id = id,
        .size = .sm,
        .frameless = true,
        .focused = focused,
        .font_size = 17,
        .placeholder = "Search requests",
        .on_focus = zigui.on(App, focus_search),
    })})) catch {};
    // Beside the editor, not under it: the native editor takes the taps on its own rect.
    if (search_field.len > 0) kids.append(f.arena, zigui.col(.{
        .width = 30,
        .height = 44,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .on_click = if (focused) zigui.on(App, erase_search) else zigui.on(App, clear_search),
        .click_ctx = app,
    }, &.{zigui.col(.{
        .width = 17,
        .height = 17,
        .radius = 8.5,
        .cross = .center,
        .justify = .center,
        .bg = ios_glyph_faint(t),
    }, &.{zigui.icon(.close, .{ .size = 10, .color = t.background })})})) catch {};
    const pill = zigui.row(.{
        .grow = 1,
        .height = 44,
        .cross = .center,
        .pad = .{ .px = 14 },
        .radius = 22,
        .bg = if (focused) ios_glass(t) else ios_fill(t),
        .border = if (focused) ios_rim(t) else null,
        .border_width = if (focused) 0.5 else 0,
        .on_click = zigui.on(App, focus_search),
        .click_ctx = app,
    }, kids.toOwnedSlice(f.arena) catch &.{});
    const side = if (active or search_open) zigui.col(.{
        .width = 44,
        .height = 44,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .radius = 22,
        .bg = ios_glass(t),
        .border = ios_rim(t),
        .border_width = 0.5,
        .hover_bg = zigui.mix(t.background, t.foreground, 0.1),
        .on_click = if (search_open) zigui.on(App, close_search) else zigui.on(App, clear_search),
        .click_ctx = app,
    }, &.{zigui.icon(.close, .{ .size = 18, .color = t.foreground })}) else zigui.col(.{
        .width = 44,
        .height = 44,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .radius = 22,
        .bg = ios_fill(t),
        .hover_bg = zigui.mix(t.background, t.foreground, 0.1),
        .on_click = zigui.on(App, open_new_menu),
        .click_ctx = app,
        .rect_out = &app.collections_add_rect, // the iOS menu grows out of this button
    }, &.{zigui.icon(.plus, .{ .size = 20, .color = t.foreground })});
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 10 } }, &.{
        zigui.col(.{ .width = 6, .shrink = 0 }, &.{}),
        pill,
        side,
        zigui.col(.{ .width = 6, .shrink = 0 }, &.{}),
    });
}

// The field at rest: the foreground over the page, as iOS's tertiary fill.
fn ios_fill(t: *const zigui.Theme) zigui.Rgba {
    var c = t.foreground;
    c.a = if (t.background.is_light()) 0.06 else 0.11;
    return c;
}
// Focused, and the close button: a near-clear glass over the page.
fn ios_glass(t: *const zigui.Theme) zigui.Rgba {
    if (!t.background.is_light()) {
        var c = t.foreground;
        c.a = 0.14;
        return c;
    }
    return .{ .r = 1, .g = 1, .b = 1, .a = 0.75 };
}
fn ios_rim(t: *const zigui.Theme) zigui.Rgba {
    var c = t.foreground;
    c.a = 0.16;
    return c;
}
fn ios_glyph_faint(t: *const zigui.Theme) zigui.Rgba {
    var c = t.foreground;
    c.a = 0.45;
    return c;
}

// A collection or folder screen's bar: + adds into it (it is the selection while on top), and
// "..." holds what its row's long press would (rename, export, variables, delete).
var container_more_rect: [4]f32 = .{ 0, 0, 0, 0 };
// A Scripts stage's editor, full height; the request's editors are already seeded for it.
fn script_screen(f: *Frame, app: *App) *Node {
    const active = active_request(app) orelse return empty_state.view(f, app);
    workbench.prepare(f, app, active);
    return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{scripts_mod.page(f, app)});
}

// The response's find (over its body), then its ... (save as example, copy, share, clear),
// a pull-down from the bar.
fn response_actions(f: *Frame, app: *App) []const zigui.adaptive.BarAction {
    if (active_request(app)) |a| if (live_screen.shown(app, a)) return &.{};
    const searchable = find_target(app, "response") != .none;
    const out = f.arena.alloc(zigui.adaptive.BarAction, if (searchable) 2 else 1) catch return &.{};
    var n: usize = 0;
    if (searchable) {
        out[n] = .{ .icon = .search, .label = "Find", .on_click = zigui.on(App, open_find), .ctx = app };
        n += 1;
    }
    out[n] = .{ .icon = .ellipsis, .label = "More actions", .on_click = zigui.on(App, overlay.open_resp_actions), .ctx = app, .rect_out = &app.resp_actions_rect };
    return out[0 .. n + 1];
}

// The text editor a phone screen shows, which its bar's find searches (none: no find button).
fn find_target(app: *App, route: []const u8) find.Target {
    if (std.mem.eql(u8, route, "request")) {
        // gRPC, GraphQL and WebSocket lay out their own sections; HTTP and SSE show Body.
        const p = app.editors.protocol;
        if (p != .http and p != .sse) return .none;
        if (app.request_section != .body) return .none;
        const k = app.editors.body_kind;
        return if (k == .json or k == .raw) .body else .none;
    }
    if (std.mem.eql(u8, route, "script")) return switch (app.script_stage) {
        .pre => .pre,
        .post => .post,
        .assert => .none,
    };
    if (std.mem.eql(u8, route, "response") and app.response_section == .body) {
        if (net_send.busy(app)) return .none; // the spinner, or a body about to be replaced
        const active = active_request(app) orelse return .none;
        const resp = active.response orelse return .none;
        return if (response_panel.body_searchable(app, resp)) .resp else .none;
    }
    return .none;
}

fn find_actions(f: *Frame, app: *App, route: []const u8) []const zigui.adaptive.BarAction {
    if (find_target(app, route) == .none) return &.{};
    const out = f.arena.alloc(zigui.adaptive.BarAction, 1) catch return &.{};
    out[0] = .{ .icon = .search, .label = "Find", .on_click = zigui.on(App, open_find), .ctx = app };
    return out;
}

// The request's find, when its body is searchable, then Save while there is something to
// save, then Code.
fn request_actions(f: *Frame, app: *App) []const zigui.adaptive.BarAction {
    const find_one = find_actions(f, app, "request");
    const saves = offers_save(app.active_dirty, if (active_request(app)) |a| a.draft else false);
    const n = find_one.len + @intFromBool(saves) + 1;
    const out = f.arena.alloc(zigui.adaptive.BarAction, n) catch return find_one;
    @memcpy(out[0..find_one.len], find_one);
    if (saves) out[find_one.len] = .{ .icon = .save, .label = "Save request", .on_click = zigui.on(App, request_save.save_active), .ctx = app };
    out[n - 1] = code_screen.bar_action(app, open_code);
    return out;
}

// A phone has no key for Save: the bar offers it for a saved request with edits not yet in
// the workspace, and for a request that has no place in it yet.
fn offers_save(dirty: bool, draft: bool) bool {
    return dirty or draft;
}

test "a phone's request bar offers Save for unsaved edits and for a request not yet in the workspace" {
    try std.testing.expect(offers_save(true, false));
    try std.testing.expect(offers_save(false, true));
    try std.testing.expect(!offers_save(false, false));
}

fn open_code(app: *App) void {
    code_screen.opened(app);
    if (!std.mem.eql(u8, nav.current(), code_screen.ROUTE)) nav.push(code_screen.ROUTE, code_screen.TITLE);
}

fn open_find(app: *App) void {
    find.open_on(app, find_target(app, nav.current()));
}

fn env_actions(f: *Frame, app: *App) []const zigui.adaptive.BarAction {
    const out = f.arena.alloc(zigui.adaptive.BarAction, 1) catch return &.{};
    out[0] = .{ .icon = .plus, .label = "Add variable", .on_click = zigui.on(App, env_screen.add_variable), .ctx = app };
    return out;
}

// A variable row or the + asked for a variable's form (its id rides in the page's args); a
// form whose variable is gone (deleted from it) leaves the stack.
fn open_variable(app: *App) void {
    const close = env_screen.close_req;
    env_screen.close_req = false;
    if (std.mem.eql(u8, nav.current(), "variable")) {
        if (close or !env_screen.var_exists(app, nav.current_args())) nav.pop();
    }
    leave_variable(app);
    if (env_screen.open_len == 0) return;
    const id = env_screen.open_req[0..env_screen.open_len];
    env_screen.open_len = 0;
    if (two_pane) return; // the pane shows the form in place
    env_screen.reset_form();
    scroll_variable = .{};
    nav.push_with("variable", "Variable", id);
}

// The variable form on top of the stack, last frame: its leave is noticed once it is gone.
var form_id: [64]u8 = undefined;
var form_len: usize = 0;

// The form just left the stack (Back, the swipe, a delete, a tab switch): save its field and
// drop a blank new variable, once. The id is the one the page was pushed with. Runs again
// right after this frame's Back, so a dropped draft never draws in the list under it.
fn leave_variable(app: *App) void {
    const on_form = std.mem.eql(u8, nav.current(), "variable");
    if (!on_form and form_len > 0) {
        env_screen.leave_form(app, form_id[0..form_len]);
        form_len = 0;
    }
    if (!on_form) return;
    const a = nav.current_args();
    const n = @min(a.len, form_id.len);
    @memcpy(form_id[0..n], a[0..n]);
    form_len = n;
}

fn assert_actions(f: *Frame, app: *App) []const zigui.adaptive.BarAction {
    const out = f.arena.alloc(zigui.adaptive.BarAction, 1) catch return &.{};
    out[0] = .{ .icon = .plus, .label = "Add assertion", .on_click = zigui.on(App, assert_editor.touch_add), .ctx = app };
    return out;
}

fn container_actions(f: *Frame, app: *App) []const zigui.adaptive.BarAction {
    const out = f.arena.alloc(zigui.adaptive.BarAction, 2) catch return &.{};
    out[0] = .{ .icon = .plus, .label = "Add", .on_click = zigui.on(App, open_container_add), .ctx = app, .rect_out = &container_add_rect };
    out[1] = .{ .icon = .ellipsis, .label = "More actions", .on_click = zigui.on(App, open_container_menu), .ctx = app, .rect_out = &container_more_rect };
    return out;
}

var container_add_rect: [4]f32 = .{ 0, 0, 0, 0 };

fn open_container_add(app: *App) void {
    open_container_part(app, .add, container_add_rect);
}

fn open_container_menu(app: *App) void {
    open_container_part(app, .actions, container_more_rect);
}

fn open_container_part(app: *App, part: @import("../core/shell/menu_kind.zig").SidebarPart, anchor: [4]f32) void {
    const id = nav.current_args();
    if (id.len == 0 or !app.store_ok) return;
    const e = app.store.index.lookup(id) orelse return;
    app.menu_anchor = anchor;
    overlay.open_sidebar_part(app, if (e.kind == .folder) .folder else .collection, id, part);
}

fn open_new_menu(app: *App) void {
    app.menu = .collections_add;
    app.menu_state.reset();
    overlay.reset_sheet();
}

// The active tab is the Runner.
fn runner_up(app: *App) bool {
    if (app.active_tab >= app.open_count) return false;
    return app.open_tabs[app.active_tab].kind == .runner;
}

// A Runner page pushed on the phone's stack. Its tab gone, the page pops on the next frame.
fn runner_page(f: *Frame, app: *App, route: []const u8) *Node {
    if (!runner_up(app)) return zigui.col(.{ .grow = 1 }, &.{});
    const inset = zigui.adaptive.body_inset(f, false);
    if (std.mem.eql(u8, route, runner.RESULTS_ROUTE)) {
        // A docked bar's band is the page's own (phone_page); a floating one's is the home indicator.
        const foot = if (zigui.adaptive.tab_bar_docked) 0 else sys_inset(f);
        return runner_screen.results_page(f, app, inset, foot, false);
    }
    if (std.mem.eql(u8, route, runner.DETAIL_ROUTE)) return runner_screen.detail_page(f, app, inset);
    return runner_screen.options_page(f, app, inset);
}

// The surface of the active tab when it is an addon page.
fn addon_surface(app: *App) ?u8 {
    if (app.active_tab >= app.open_count) return null;
    const tab_ = app.open_tabs[app.active_tab];
    return if (tab_.kind == .addon) tab_.addon_surface else null;
}

fn active_request(app: *App) ?@TypeOf(app.tabs[0]) {
    if (app.tabs.len == 0 or app.active_tab >= app.tabs.len) return null;
    const active = app.tabs[app.active_tab];
    if (active.kind != .request) return null;
    return active;
}

// The mobile request screen: a stacked method+URL header and the section editor, with
// Send as the floating button over it: single column, touch sized, no desktop tab strip /
// split / inline send. workbench.prepare does the editor bookkeeping (ensure/dirty/crash-flush)
// the desktop workbench would, so the screen stays fully functional.
fn request_screen(f: *Frame, app: *App) *Node {
    const active = active_request(app) orelse return empty_state.view(f, app);
    workbench.prepare(f, app, active);
    return zigui.col(.{
        .grow = 1,
        .bg = f.theme.background,
        .on_click = zigui.on(App, blur_editors),
        .click_ctx = app,
    }, &.{
        focus_mode.collapse(.url, url_bar.mobile_header(f, app, active)),
        focus_mode.collapse(.stale, workbench.stale_card(f, app) orelse zigui.col(.{}, &.{})),
        request_panel.mobile_sections(f, app, active),
    });
}

// The iOS banner's swipe, kept across frames: a swipe lands after its frame is gone.
var banner_state: zigui.cupertino.BannerState = .{};

// The non-modal top layer: the Send FAB on the Request screen (the hud is drawn last, so the
// FAB takes clicks while the rest falls through to the body) and the feedback, a banner on
// iOS and a toast stack elsewhere. It also floats over sheets and dialogs, so feedback from
// inside one (an import rejected, an item deleted) is never silently dropped.
pub fn hud(f: *Frame, app: *App) ?*Node {
    // A sheet or dialog opened after the body handled Back this frame (a menu action runs
    // later in the frame). Draw once more so Back is wired to it before the next press.
    if (any_overlay(app) != overlay_seen) zigui.animate();
    // Above the soft keyboard while it is up, so Send stays one tap away mid-edit; the
    // keyboard's own eased inset carries the buttons up and down with it.
    const foot = f.size.height - (f.body.origin.y + f.body.size.height);
    std.debug.assert(foot >= 0);
    const inset = @max(foot, zigui.keyboard_inset());
    std.debug.assert(inset <= f.size.height);
    var layers: std.ArrayList(*Node) = .empty;
    // Focus mode leaves the room to the editor; the code keys ride the keyboard under the FAB.
    const fab = fab_visible(app) and focus_mode.amount() <= 0;
    const keys = zigui.code_keys(f);
    const keys_h: f32 = if (keys != null) zigui.code_keys_height else 0;
    const last = if (fab) (if (active_request(app)) |a| a.response else null) else null;
    // Riding the keyboard, the buttons stand where a focused field would be scrolled to;
    // the field is revealed above them instead.
    const stack: f32 = if (last != null) FAB_SIZE + FAB_GAP + FAB_MINI else FAB_SIZE;
    if (fab) zigui.keyboard_riders(stack + FAB_PAD + keys_h);
    if (keys) |k| layers.append(f.arena, k) catch {};
    if (fab) layers.append(f.arena, zigui.col(.{ .grow = 1, .justify = .flex_end }, &.{
        zigui.row(.{ .justify = .flex_end, .pad = .{ .px = FAB_PAD - (FAB_HIT - FAB_SIZE) / 2 } }, &.{
            zigui.col(.{ .cross = .center }, if (last) |r| &.{
                response_fab(f, app, r),
                zigui.col(.{ .height = FAB_GAP - (FAB_HIT - FAB_MINI) / 2 - (FAB_HIT - FAB_SIZE) / 2, .shrink = 0 }, &.{}),
                send_fab(f, app),
            } else &.{send_fab(f, app)}),
        }),
        zigui.col(.{ .height = inset + if (inset > foot) keys_h else 0 }, &.{}),
    })) catch {};
    // The {{var}} popup at the URL / field caret, over the page and clear of the keyboard.
    if (var_complete.hud(f, app)) |n| layers.append(f.arena, n) catch {};
    // The script editor's completions at its caret, as on the desktop.
    if (completion.hud(f, app)) |n| layers.append(f.arena, n) catch {};
    const any_toast = for (app.toasts) |s| {
        if (s.active) break true;
    } else false;
    // iOS: feedback drops in as a banner under the status bar, the way the system shows a
    // notification while the app is open, clear of the tab bar and the Send button.
    if (any_toast and platform.is_cupertino) {
        if (zigui.cupertino.banners(f, .{
            .state = &banner_state,
            .slots = &app.toasts,
            .top = f.body.origin.y + 1,
        })) |n| layers.append(f.arena, n) catch {};
    } else if (any_toast) {
        // Clear whatever sits at the bottom: the FAB, else the root tab bar, else just the
        // system inset.
        // A keyboard up covers the tab bar, so the stack only clears the keyboard then.
        const bar_up = inset == foot and (if (two_pane) g_rail == 0 else nav.depth <= 1);
        const below: f32 = if (fab) stack + FAB_PAD * 2 else if (bar_up) zigui.adaptive.tab_bar_clearance() else 0;
        layers.append(f.arena, zigui.toasts(.{
            .slots = &app.toasts,
            .bottom_inset = inset + below,
            .center = true,
            .width = f.size.width - 32,
        })) catch {};
    }
    if (layers.items.len == 0) return null;
    return zigui.layers(layers.toOwnedSlice(f.arena) catch &.{});
}

// Measured off Telegram's chat list: the main FAB, the smaller one stacked above it, the
// gap between them, and the margin from the screen edge.
const FAB_SIZE: f32 = 44;
const FAB_MINI: f32 = 34;
const FAB_GAP: f32 = 10;
const FAB_PAD: f32 = 16;
// Android asks for 48dp touch targets; both FABs take taps across this much, centered on
// the disc, while the discs keep their size and the gaps above stay measured disc to disc.
const FAB_HIT: f32 = 48;

// How far the floating buttons reach up from the body's foot on the Request screen: the Send
// FAB, and the last response's disc stacked over it. Kept while a sheet hides them, so the
// layout under it holds still. It does not follow the top route: a request page sliding out
// under the Response screen, or back in under a swipe, keeps its panel where it was.
fn fab_room(app: *App) f32 {
    std.debug.assert(FAB_SIZE > 0);
    std.debug.assert(FAB_MINI < FAB_SIZE);
    if (two_pane) return 0;
    const active = active_request(app) orelse return 0;
    const send = FAB_PAD + FAB_SIZE;
    return if (active.response != null) send + FAB_GAP + FAB_MINI else send;
}

fn fab_visible(app: *App) bool {
    if (two_pane) return false; // the expanded layout has its own Send bar in the request pane
    if (!std.mem.eql(u8, nav.current(), "request")) return false;
    if (active_request(app) == null) return false;
    return !app.overlay_active(); // hide the FAB while a sheet/menu/dialog is up
}

fn open_last_response(_: *App) void {
    if (!std.mem.eql(u8, nav.current(), "response")) nav.push("response", "Response");
}

// The mini button's tooltip: which response it opens, the same outcome its dot shows.
fn explain_last_response(app: *App) void {
    const active = active_request(app) orelse return;
    const r = active.response orelse return;
    std.debug.assert(active.kind == .request);
    haptic.hold();
    if (r.status_code == 0) return app.toast("Last send failed. Tap to see why.", .default);
    const c = tests_view.count(r.tests);
    var mem: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    const took = format.duration(fba.allocator(), r.duration_ms);
    var buf: [160]u8 = undefined;
    const failed = "Last response: {d} {s}, {d} of {d} checks failed. Tap to open it.";
    const plain = "Last response: {d} {s} in {s}. Tap to open it.";
    const text = if (c.fail > 0)
        std.fmt.bufPrint(&buf, failed, .{ r.status_code, r.status_text, c.fail, c.total() }) catch
            "Last response: checks failed. Tap to open it."
    else
        std.fmt.bufPrint(&buf, plain, .{ r.status_code, r.status_text, took }) catch
            "Last response. Tap to open it.";
    std.debug.assert(text.len <= buf.len);
    app.toast(text, .default);
}

var last_fab_rect: [4]f32 = .{ 0, 0, 0, 0 };
var last_fab_screen_w: f32 = 0;
// The menu lifts a row-shaped card (zigui's context menu widens its preview to the screen),
// so the outcome reads as a line at the button's height, not squeezed into the disc.
const PREVIEW_H: f32 = 60;
const PREVIEW_EDGE: f32 = 16;

fn hold_last_response(app: *App) void {
    const active = active_request(app) orelse return;
    std.debug.assert(active.kind == .request);
    if (active.response == null) return;
    std.debug.assert(last_fab_rect[2] > 0); // drawn: the press landed on it
    haptic.hold();
    const r = last_fab_rect;
    const w = @max(last_fab_screen_w - 2 * PREVIEW_EDGE, r[2]);
    app.menu_anchor = .{ PREVIEW_EDGE, r[1] + (r[3] - PREVIEW_H) / 2, w, PREVIEW_H };
    overlay.last_response_pick = last_response_pick;
    overlay.open_last_response(app, last_preview);
}

// The preview the held button lifts into: the outcome its dot only hints at, in words.
fn last_preview(f: *Frame, app: *App) ?*Node {
    const t = f.theme;
    const active = active_request(app) orelse return null;
    const r = active.response orelse return null;
    const c = tests_view.count(r.tests);
    const bad = r.status_code == 0 or c.fail > 0;
    const tint = if (bad) t.destructive else color_maps.status_color(r.status_code, t);
    const head = if (r.status_code == 0)
        "Send failed"
    else
        std.fmt.allocPrint(f.arena, "{d} {s}", .{ r.status_code, r.status_text }) catch "";
    const sub = if (r.status_code == 0)
        "Open it to see why"
    else if (c.fail > 0)
        std.fmt.allocPrint(f.arena, "{d} of {d} checks failed", .{ c.fail, c.total() }) catch ""
    else
        format.duration(f.arena, r.duration_ms);
    return zigui.row(.{
        .grow = 1,
        .height = PREVIEW_H,
        .pad = .{ .px = 16 },
        .gap = .{ .px = 12 },
        .cross = .center,
    }, &.{
        zigui.col(.{ .width = 12, .height = 12, .radius = 6, .bg = tint, .shrink = 0 }, &.{}),
        zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0, .gap = .{ .px = 2 } }, &.{
            zigui.text(head, .{
                .size = 17,
                .weight = .semi_bold,
                .color = t.foreground,
                .truncate = true,
            }),
            zigui.text(sub, .{
                .size = 15,
                .color = if (c.fail > 0) t.destructive else t.muted_foreground,
                .truncate = true,
            }),
        }),
    });
}

fn last_response_pick(app: *App, id: []const u8) void {
    std.debug.assert(id.len > 0);
    if (std.mem.eql(u8, id, "last-copy")) {
        const active = active_request(app) orelse return;
        const r = active.response orelse return;
        zigui.set_clipboard(r.body_text);
        return app.toast("Response copied", .success);
    }
    if (std.mem.eql(u8, id, "last-tests")) app.response_section = .tests;
    std.debug.assert(std.mem.eql(u8, id, "last-open") or std.mem.eql(u8, id, "last-tests"));
    open_last_response(app);
}

// The way back to this request's last response. The disc is small, but its hit area is as
// wide and tall as the Send FAB below it, which also keeps the two centered on one line.
fn response_fab(f: *Frame, app: *App, r: *const model.ResponseRecord) *Node {
    const t = f.theme;
    last_fab_screen_w = f.size.width;
    // A check that failed reads as the response's outcome too, as the failed chip on its page.
    const failed_check = tests_view.count(r.tests).fail > 0;
    const bad = r.status_code == 0 or failed_check;
    const tint = if (bad) t.destructive else color_maps.status_color(r.status_code, t);
    const disc = zigui.mix(t.background, t.foreground, 0.12);
    const DOT: f32 = 10;
    const RING: f32 = DOT + 4;
    // The disc sits inset by OUT on every side of a slightly larger box, so the badge in that
    // box's corner can hang off the rim, clear of the icon, while the disc stays centered.
    const OUT: f32 = 4;
    const box = FAB_MINI + 2 * OUT;
    return zigui.col(.{
        .width = FAB_HIT,
        .height = FAB_HIT,
        .cross = .center,
        .justify = .center,
        .on_click = zigui.on(App, open_last_response),
        // An icon with no label: a long press says what it is, as an M3 tooltip does on
        // Android; on iOS it lifts into a context menu whose preview reads the outcome.
        .on_long_press = if (builtin.abi.isAndroid())
            zigui.on(App, explain_last_response)
        else if (builtin.os.tag == .ios)
            zigui.on(App, hold_last_response)
        else
            null,
        .click_ctx = app,
        .rect_out = &last_fab_rect,
        .semantics = &.{ .label = "Last response" },
    }, &.{zigui.col(.{ .width = box, .height = box, .shrink = 0 }, &.{zigui.layers(&.{
        zigui.col(.{ .width = box, .height = box, .pad = .{ .px = OUT } }, &.{
            zigui.col(.{
                .name = "response_fab",
                .width = FAB_MINI,
                .height = FAB_MINI,
                .cross = .center,
                .justify = .center,
                .radius = FAB_MINI / 2,
                .bg = disc,
                .hover_bg = zigui.mix(disc, t.foreground, 0.08),
            }, &.{zigui.icon(.braces, .{ .size = 18, .color = t.foreground })}),
        }),
        zigui.row(.{ .width = box, .height = box, .justify = .flex_end }, &.{
            zigui.col(.{ .width = RING, .height = RING, .radius = RING / 2, .bg = t.background, .cross = .center, .justify = .center }, &.{
                zigui.col(.{ .width = DOT, .height = DOT, .radius = DOT / 2, .bg = tint }, &.{}),
            }),
        }),
    })})});
}

fn send_fab(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const busy = net_send.busy(app);
    // A compact, icon-only FAB: an extended one with a label reads too large on a phone. A
    // paper plane for Send; a spinner while a request is in flight.
    return zigui.col(.{
        .width = FAB_HIT,
        .height = FAB_HIT,
        .cross = .center,
        .justify = .center,
        .on_click = zigui.on(App, do_send),
        .click_ctx = app,
        // A press while it sends cancels the send.
        .semantics = &.{ .label = if (busy) "Cancel send" else "Send" },
    }, &.{zigui.col(.{
        .name = "send_fab",
        .width = FAB_SIZE,
        .height = FAB_SIZE,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .radius = FAB_SIZE / 2,
        .bg = t.primary,
        .hover_bg = zigui.mix(t.primary, zigui.Rgba.from_hex(0x000000), 0.18), // press-darken
    }, &.{
        if (busy) zigui.spinner(9, t.primary_foreground) else zigui.icon(.send, .{ .size = 20, .color = t.primary_foreground }),
    })});
}

// Send runs on the active request and opens the Response screen; it fills in as
// the response lands (the screen shows "No response yet" until then).
fn do_send(app: *App) void {
    haptic.hold();
    app.editors.blur(); // the keyboard goes down with the send; the response shows next
    net_send.toggle(app);
    // A variant to pick, or a file to allow, first: the Response screen opens once the send
    // goes (show_sent), and a Cancel leaves the user where Send was pressed.
    if (app.variant_picker.open) return;
    if (app.file_prompt.open) return;
    show_response();
}

// A Scripts row asks for its stage's editor as a pushed page.
fn open_script_page(app: *App) void {
    if (!app.script_page) return;
    app.script_page = false;
    if (two_pane) return; // no page stack is drawn there
    if (!std.mem.eql(u8, nav.current(), "script")) nav.push("script", scripts_mod.stage_label(app.script_stage));
}

// The assertion form on top last frame, for drop_left_draft; null once Delete or Convert
// closed it (their row is gone already, and the index now names its neighbour).
var form_row: ?usize = null;
// The tab whose assertions form_row indexes: a frame that leaves the form and also loads
// another request must not drop that request's row at the same index.
var form_tab_buf: [64]u8 = undefined;
var form_tab_len: usize = 0;

// The user left the form (Back, the swipe, the arrow): a draft it left untouched goes,
// whichever page the user went to (see assert_editor.drop_if_blank).
fn drop_left_draft(app: *App) void {
    const on_form = std.mem.eql(u8, nav.current(), "assertion");
    if (!on_form and form_row == null) return; // the common frame: no form, nothing to read
    const tab_id = if (active_request(app)) |t| t.id else "";
    if (on_form) {
        // Another tab under the open form (a keyboard shortcut): the draft was the old tab's.
        const moved = form_row != null and !std.mem.eql(u8, form_tab_buf[0..form_tab_len], tab_id);
        if (moved) app.assert_draft = null;
        form_row = std.fmt.parseInt(usize, nav.current_args(), 10) catch null;
        form_tab_len = @min(tab_id.len, form_tab_buf.len);
        @memcpy(form_tab_buf[0..form_tab_len], tab_id[0..form_tab_len]);
        return;
    }
    const k = form_row.?;
    form_row = null;
    if (!std.mem.eql(u8, form_tab_buf[0..form_tab_len], tab_id)) return;
    assert_editor.drop_if_blank(app, k);
}

// A row or the bar's + asked for an assertion's form (its index rides in the page's args); a
// form whose assertion is gone (deleted, converted) leaves the stack.
fn open_assertion(app: *App) void {
    // Delete or Convert first: their row is gone already, so the index form_row holds now
    // names its neighbour, which a Back landing in the same frame must not drop.
    const close = app.assert_close;
    app.assert_close = false;
    if (close) {
        form_row = null;
        app.assert_draft = null;
    } else drop_left_draft(app);
    // Two panes show the stage tabs instead, which can move to another stage or request; a
    // page left on the stack would come back titled for what it no longer shows.
    if (two_pane and (std.mem.eql(u8, nav.current(), "assertion") or std.mem.eql(u8, nav.current(), "script"))) {
        form_row = null; // a wider window, not the user, closed it: the table keeps the draft
        return nav.pop();
    }
    if (std.mem.eql(u8, nav.current(), "assertion")) {
        const i = std.fmt.parseInt(usize, nav.current_args(), 10) catch return nav.pop();
        if (i >= app.editors.assert_set.count) form_row = null; // gone already: no neighbour goes
        if (close or i >= app.editors.assert_set.count) nav.pop();
    }
    const i = app.assert_open orelse return;
    app.assert_open = null;
    if (two_pane) return;
    // The switch is shared by every form: start it where this assertion is, not mid-slide.
    app.assert_switch = .{};
    scroll_assertion = .{};
    app.assert_gone = null;
    var buf: [20]u8 = undefined;
    const arg = std.fmt.bufPrint(&buf, "{d}", .{i}) catch return;
    nav.push_with("assertion", "Assertion", arg);
}

fn is_two_pane(f: *Frame) bool {
    if (f.size_class() == .compact or f.size.height < TWO_PANE_MIN_H) return false;
    return builtin.os.tag != .ios or f.size.width >= IOS_TWO_PANE_MIN_W;
}

// An iPad window at half the screen (Split View, a windowed app) is ~600pt, medium by size
// class, where two panes cut every tab and row label short; there it takes the phone's single
// pane. Android foldables (673dp and up unfolded) keep the medium split.
const IOS_TWO_PANE_MIN_W: f32 = 720;

// In one pane the Fragments editor is a pushed screen: opening it pushes the screen, and
// leaving the screen (its back button, the edge swipe, Android's Back) closes it, which saves
// the library. Two panes draw no page stack, so there it stays the modal; a window that
// widens while the screen is up hands the open editor over to the modal.
var fragments_pushed = false;
fn sync_fragments(f: *Frame, app: *App) void {
    const wide = is_two_pane(f);
    const st = &app.fragments_editor;
    const on_page = std.mem.eql(u8, nav.current(), "fragments");
    // Kept every frame, not only while open: the overlay builds before this, so an editor
    // opened by a tap must already know it is a page, or the modal shows for a frame.
    st.as_page = !wide;
    if (fragments_pushed and (wide or !on_page)) {
        fragments_pushed = false;
        if (on_page) return nav.pop(); // widened: the modal takes the still-open editor
        if (st.open) fragments_editor.close(app);
        return;
    }
    if (st.open and st.as_page and !fragments_pushed) {
        if (!on_page) nav.push("fragments", "Fragments");
        fragments_pushed = true;
    }
}

// A send confirmed in the variant picker opens the Response screen, as Send does.
fn show_sent(app: *App) void {
    std.debug.assert(!app.file_prompt.in_allow); // runs on the frame, never inside Allow
    std.debug.assert(!(app.file_prompt.sent and app.file_prompt.asked_again));
    if (app.variant_picker.open) return; // the pick sends later and comes back here
    if (app.file_prompt.sent) {
        app.file_prompt.sent = false;
        return show_response();
    }
    if (!app.variant_picker.sent) return;
    app.variant_picker.sent = false;
    if (app.file_prompt.open) return; // the send waits on a file: Allow opens the response
    show_response();
}

fn show_response() void {
    // Three columns show the response inline; the stacked detail opens its page, the way
    // the phone pushes its Response screen.
    if (two_pane) {
        if (g_win_w < 1280) resp_page = true;
        return;
    }
    if (!std.mem.eql(u8, nav.current(), "response")) nav.push("response", "Response");
}

// A full-width primary Send bar pinned at the bottom of the expanded layout's request
// pane (a single pane sends from the FAB). Shorter than the tab bar and centered on its line.
const SEND_H: f32 = 42;
// The line the Send bar centers on: the floating tab bar's, so the two read as one line
// across panes. Away from a docked bar it keeps a 52dp line lifted 1dp; beside one (an
// unfolded foldable's list) it takes the bar's own line (send_line).
const g_bar = zigui.adaptive.tab_bar_geometry;
const SEND_LINE_H: f32 = if (zigui.adaptive.tab_bar_docked) 52 else g_bar.height;
const SEND_LINE_LIFT: f32 = if (zigui.adaptive.tab_bar_docked) 1 else g_bar.lift;
const SEND_INSET: f32 = (SEND_LINE_H - SEND_H) / 2;
// A docked bar under the list beside the sheet; body_content clears it each frame.
var g_bar_in_list = false;

fn send_bar(f: *Frame, app: *App, last: ?*const model.ResponseRecord) *Node {
    const t = f.theme;
    const busy = net_send.busy(app);
    const send = zigui.row(.{
        .grow = 1,
        .basis = 0,
        .min_width = 0,
        .height = SEND_H,
        .cross = .center,
        .justify = .center,
        .gap = .{ .px = 8 },
        .radius = SEND_H / 2,
        .bg = t.primary,
        .on_click = zigui.on(App, do_send),
        .click_ctx = app,
    }, &.{
        if (busy) zigui.spinner(8, t.primary_foreground) else zigui.icon(.send, .{ .size = 16, .color = t.primary_foreground }),
        zigui.text(if (busy) "Sending..." else "Send", .{ .size = 15, .weight = .semi_bold, .color = t.primary_foreground }),
    });
    // Same height and lift as the floating tab bar, so the two read as one line across panes.
    const edge = zigui.col(.{ .width = 6, .shrink = 0 }, &.{});
    const kids: []const *Node = if (last) |r| &.{ edge, last_response_btn(f, app, r), send, edge } else &.{ edge, send, edge };
    return zigui.col(.{ .shrink = 0 }, &.{
        zigui.col(.{ .height = 12 + SEND_INSET, .shrink = 0 }, &.{}),
        zigui.row(.{ .gap = .{ .px = 10 } }, kids),
        zigui.col(.{ .height = send_line_below(), .shrink = 0 }, &.{}),
    });
}

// The room under the Send bar that centers it on its line (see SEND_LINE_H).
fn send_line_below() f32 {
    const line = if (g_bar_in_list) g_bar.height else SEND_LINE_H;
    const lift = if (g_bar_in_list) g_bar.lift else SEND_LINE_LIFT;
    std.debug.assert(g_bottom >= 0);
    std.debug.assert(two_pane or !g_bar_in_list); // only an unfolded list has the bar beside
    return lift + (line - SEND_H) / 2 + g_bottom;
}

// "1.54 s" as "1.54s": in a compact pill the unit reads as part of the number.
fn tight_unit(f: *Frame, s: []const u8) []const u8 {
    return std.mem.replaceOwned(u8, f.arena, s, " ", "") catch s;
}

// The way back to what this request last returned: its status and time, opening the page.
fn last_response_btn(f: *Frame, app: *App, r: *const model.ResponseRecord) *Node {
    const t = f.theme;
    const failed = r.status_code == 0;
    const code = if (failed) "Failed" else std.fmt.allocPrint(f.arena, "{d}", .{r.status_code}) catch "";
    const tint = if (failed) t.destructive else color_maps.status_color(r.status_code, t);
    // An even half beside Send, its contents centered like Send's.
    return zigui.row(.{
        .grow = 1,
        .basis = 0,
        .min_width = 0,
        .height = SEND_H,
        .cross = .center,
        .justify = .center,
        .gap = .{ .px = 8 },
        .pad = .{ .px = 10 },
        .radius = SEND_H / 2,
        .bg = color_maps.sunken(t),
        .border = t.input,
        .border_width = 1,
        .hover_bg = zigui.mix(t.background, t.muted, 0.5),
        .on_click = zigui.on(App, open_resp_page),
        .click_ctx = app,
    }, &.{
        zigui.col(.{ .width = 8, .height = 8, .shrink = 0, .radius = 4, .bg = tint }, &.{}),
        zigui.text(code, .{ .size = 14, .weight = .semi_bold, .color = tint, .font_family = fonts.mono }),
        zigui.col(.{ .width = 6, .shrink = 0 }, &.{}),
        zigui.text(tight_unit(f, format.duration(f.arena, r.duration_ms)), .{ .size = 13, .color = t.muted_foreground, .font_family = fonts.mono }),
        zigui.icon(.chevron_right, .{ .size = 16, .color = t.muted_foreground }),
    });
}

fn blur_editors(app: *App) void {
    app.editors.blur();
}

// The response for the active request, pushed after Send. Reuses the desktop response
// panel full-screen.
fn response_screen(f: *Frame, app: *App) *Node {
    const active = active_request(app) orelse return empty_state.view(f, app);
    // Once the push has slid in, only this screen builds: it loads a response that lands
    // here into the body view itself, as the request screen does.
    workbench.prepare(f, app, active);
    if (live_screen.shown(app, active)) return live_screen.view(f, app, active, open_event);
    // While a send is in flight and no response has landed yet, the FAB is hidden on this
    // screen, so show a live spinner here instead of a bare "No response yet".
    if (net_send.busy(app) and active.response == null) return sending_view(f);
    // A resend over an existing response: a thin indeterminate bar signals the refresh
    // without hiding the data already on screen.
    if (net_send.busy(app)) return zigui.col(.{ .grow = 1 }, &.{
        zigui.progress_indeterminate(3),
        zigui.col(.{ .grow = 1 }, &.{response_panel.mobile_body(f, app, active)}),
    });
    return response_panel.mobile_body(f, app, active);
}

// A live stream's event asked for its own page; its number rides in the page's args.
fn open_event(_: *App, seq: usize) void {
    var buf: [24]u8 = undefined;
    const arg = std.fmt.bufPrint(&buf, "{d}", .{seq}) catch return;
    nav.push_with(live_screen.EVENT_ROUTE, "Event", arg);
}

fn sending_view(f: *Frame) *Node {
    const t = f.theme;
    return zigui.col(.{ .grow = 1, .bg = t.background, .cross = .center, .justify = .center, .gap = .{ .px = 14 } }, &.{
        zigui.spinner(15, t.primary),
        zigui.text("Sending\u{2026}", .{ .size = 15, .weight = .semi_bold, .color = t.foreground }),
    });
}
