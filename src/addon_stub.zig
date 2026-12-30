const zigui = @import("zigui");

// The `addon` module stub: every hook is a no-op, compiled in when no -Daddon path
// is given. An addon module exports this same surface and receives the app through
// anytype, so neither side imports the other's types; zigui is the shared module.

pub const State = struct {};

// Optional hooks, left out here (the app checks for them with @hasDecl):
//   vars_held_elsewhere(app, ws_id) bool: the workspace's variables are sealed under a key the
//     add-on holds, so this device's key failing to open them is expected; the add-on opens them.
//   vars_recoverable(app, ws_id) bool and recover_vars(app) bool: the add-on can bring variables
//     this device can't open back from its sync. recover_vars runs after the app has started
//     them over (empty) with the user's consent; true when the variables are on their way.
//   stash_and_switch(app, branch): the Bring Changes question offers to put the uncommitted
//     changes aside first; the add-on does, then calls app.branch_switch_picked(). `branch` has
//     name() ("origin/x" for a remote one), short() and is_remote().
//   request_tab_label(app) []const u8 and request_tab_view(f, app, req) ?*zigui.Node: a tab of
//     the add-on's own after a request's Params ... Scripts ("" for none).
//   palette_commands(f, app, out) and palette_select(app, id) bool: commands of the add-on's own
//     in the command palette, as zigui.MenuEntry values (id, label, icon); a pick is handed back.
//   vars_recover_blocker(app, ws_id) ?struct { reason, label } and vars_recover_unblock(app): what
//     has to happen before a restore can work, shown instead of the restore action, and the action
//     that starts it.

// Works the add-on builds in, for Settings > About > Licenses after Dover's own: each with name,
// copyright, license and text, and `deflated = true` when the text is zlib-compressed.
pub const licenses = .{};

// Boot-time setup, called once from main after the app state exists.
pub fn install(app: anytype) void {
    _ = app;
}

// Once per mobile frame, before any view is built: take results that arrived since the last
// frame (a store's answers, say), whichever screen is showing. Request a redraw only when this
// frame took something; never every frame.
pub fn tick(app: anytype) void {
    _ = app;
}

// Extra entries for the titlebar sync menu; append zigui.MenuEntry values to `out`.
pub fn sync_menu(f: anytype, app: anytype, out: anytype) void {
    _ = f;
    _ = app;
    _ = out;
}

// A sync-menu selection the addon owns; true = handled.
pub fn sync_select(app: anytype, id: []const u8) bool {
    _ = app;
    _ = id;
    return false;
}

// Rows for a section of the addon's own at the top of the mobile Settings screen: append
// zigui.MenuEntry values to `out` and return the section's header ("" for no section).
pub fn settings_rows(f: anytype, app: anytype, out: anytype) []const u8 {
    _ = f;
    _ = app;
    _ = out;
    return "";
}

// A tap on one of the addon's settings rows; true = handled.
pub fn settings_select(app: anytype, id: []const u8) bool {
    _ = app;
    _ = id;
    return false;
}

// Extra entries for the workspace menu; append zigui.MenuEntry values to `out`.
pub fn workspace_menu(f: anytype, app: anytype, out: anytype) void {
    _ = f;
    _ = app;
    _ = out;
}

// A workspace-menu selection the addon owns; true = handled.
pub fn workspace_select(app: anytype, id: []const u8) bool {
    _ = app;
    _ = id;
    return false;
}

// After a request save persisted to the store.
pub fn after_save(app: anytype) void {
    _ = app;
}

// A resolving sync left genuine clashes (tab-separated report lines); true = the
// addon surfaced them (its own pane), false = fall back to the default alert.
pub fn sync_conflicts(app: anytype, report: []const u8) bool {
    _ = app;
    _ = report;
    return false;
}

// A sync settled successfully; the addon can refresh any view that depends on it.
pub fn after_sync(app: anytype) void {
    _ = app;
}

// Whether the addon has work in flight tied to the active workspace, so the workspace
// must not be switched, created or removed under it.
pub fn busy(app: anytype) bool {
    _ = app;
    return false;
}

// The open workspace is about to change: true when nothing the addon has in flight must land in
// it first. Asked only for a switch or a create; a removal waits for busy to clear.
pub fn leave_workspace(app: anytype) bool {
    _ = app;
    return true;
}

// A workspace is gone from this device for good: drop anything the addon kept for it.
pub fn workspace_removed(app: anytype, id: []const u8) void {
    _ = app;
    _ = id;
}

// A floating surface (dialog, panel) rendered in the shell's overlay chain.
pub fn view(f: anytype, app: anytype) ?*zigui.Node {
    _ = f;
    _ = app;
    return null;
}

// The edition word for the footer badge and About panel; the stub's own word.
pub fn edition(app: anytype) []const u8 {
    _ = app;
    return "Community";
}

// An add-on may also give a computer's Settings a section of its own, listed before About:
// `settings_section_label(app) []const u8` (empty for none) and `settings_section(f, app)
// *zigui.Node`. The stub declares neither, so Settings lists none.

// An addon-rendered block appended to the Settings > About panel. Null without an addon.
pub fn settings_about(f: anytype, app: anytype) ?*zigui.Node {
    _ = f;
    _ = app;
    return null;
}

// The addon's main-panel pane for `surface` (rendered when the active tab is an addon tab; the
// surface id is the addon's own key). Null here: without an addon no addon tab opens.
pub fn pane(f: anytype, app: anytype, surface: u8) ?*zigui.Node {
    _ = f;
    _ = app;
    _ = surface;
    return null;
}

// The addon tab's strip title for `surface`.
pub fn pane_title(app: anytype, surface: u8) []const u8 {
    _ = app;
    _ = surface;
    return "Addon";
}

// The one-line field with the keyboard in the addon's open pane, 0 when none has it. The app takes
// it away (id 0) while a menu reads the keys, and gives it back after.
pub fn focused_field(app: anytype, surface: u8) u32 {
    _ = app;
    _ = surface;
    return 0;
}
pub fn focus_field(app: anytype, id: u32) void {
    _ = app;
    _ = id;
}

// The addon tab's strip icon for `surface`. Never rendered without an addon (no addon tab
// opens); a placeholder keeps the seam type-complete.
pub fn pane_icon(app: anytype, surface: u8) zigui.Icon {
    _ = app;
    _ = surface;
    return .git_branch;
}
