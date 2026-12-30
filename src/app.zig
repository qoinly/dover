const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const metrics = @import("platform/metrics.zig");
const model = @import("model/root.zig");
const seed = @import("seed.zig");
const CollectionsState = @import("modules/collections/State.zig");
const tree_node = @import("modules/collections/tree_node.zig");
const Section = @import("modules/request/section.zig").Section;
const GrpcSection = @import("modules/request/grpc_section.zig").GrpcSection;
const WsSection = @import("modules/request/ws_section.zig").WsSection;
const GraphQLSection = @import("modules/request/graphql_section.zig").GraphQLSection;
const GrpcScriptStage = @import("modules/request/grpc_section.zig").GrpcScriptStage;
const Editors = @import("modules/request/Editors.zig");
const ScriptStage = @import("modules/request/script_stage.zig").ScriptStage;
const completion = @import("modules/request/completion.zig");
const var_complete = @import("modules/request/var_complete.zig");
const gql_complete = @import("modules/request/gql_complete.zig");
const assert_complete = @import("modules/request/assert_complete.zig");
const assert_editor = @import("modules/request/assert_editor.zig");
const response_section = @import("modules/response/response_section.zig");
const browser = @import("modules/response/browser.zig");
const log_actions = @import("modules/settings/log_actions.zig");
const save_example_dialog = @import("modules/response/save_example_dialog.zig");
const share_image = @import("modules/response/share_image.zig");
const code_snippet = @import("modules/request/code_snippet.zig");
const fragments_editor = @import("modules/request/fragments_editor.zig");
const menu_kind = @import("core/shell/menu_kind.zig");
const theme = @import("core/theme/theme.zig");
const fonts = @import("core/theme/fonts.zig");
const confirm_dialog = @import("core/widget/confirm_dialog.zig");
const alert_dialog = @import("core/widget/alert_dialog.zig");
const PaletteState = @import("modules/command_palette/State.zig");
const save_request_dialog = @import("modules/request/save_request_dialog.zig");
const request_save = @import("modules/request/save.zig");
const import_dialog_widget = @import("modules/collections/import_dialog.zig");
const import_values_widget = @import("modules/collections/import_values.zig");
const export_dialog_widget = @import("modules/collections/export/dialog.zig");
const export_exec = @import("modules/collections/export/export.zig");
const file_pick = @import("core/file_pick.zig");
const settings_dialog = @import("modules/settings/dialog.zig");
const cookies_manager = @import("modules/settings/cookies_manager.zig");
const history_view = @import("modules/history/history_view.zig");
const client_certs_manager = @import("modules/settings/client_certs_manager.zig");
const find = @import("core/widget/find.zig");
const variable_input = @import("core/widget/variable_input.zig");
const window_keys = @import("core/shell/window_keys.zig");
const env_manager_dialog = @import("modules/environments/manager.zig");
const kept_responses = @import("modules/response/kept.zig");
const watch_sheet = @import("modules/response/watch_sheet.zig");
const watch_modal = @import("modules/response/watch_modal.zig");
const dvex_dialog_widget = @import("modules/environments/dvex_dialog.zig");
const vars_panel_widget = @import("modules/variables/panel.zig");
const variant_dialog_widget = @import("modules/variables/variant_dialog.zig");
const variant_picker = @import("modules/variables/variant_picker.zig");
const variant_lock_store = @import("store/variant_lock_store.zig");
const sidebar_frame = @import("core/shell/sidebar_frame.zig");
const main_panel = @import("core/shell/main_panel.zig");
const footer = @import("core/shell/footer.zig");
const overlay = @import("core/shell/overlay.zig");
const tab_strip = @import("modules/tabs/tab_strip.zig");
const tab_close_confirm = @import("modules/tabs/tab_close_confirm.zig");
const all_tabs = @import("modules/tabs/all_tabs.zig");
const Sys = @import("platform/sys.zig").Sys;
const settings_store = @import("store/settings_store.zig");
const keymap = @import("core/keymap.zig");
const field_focus = @import("core/widget/field_focus.zig");
const is_phone = builtin.abi.isAndroid() or builtin.os.tag == .ios;
const pins_store = @import("store/pins_store.zig");
const file_consent = @import("store/file_consent.zig");
const file_prompt = @import("modules/request/file_prompt.zig");
const git_probe = @import("modules/request/git_probe.zig");
const Store = @import("store/Store.zig");
const store_index = @import("store/Index.zig");
const VarStore = @import("store/VarStore.zig");
const vars_recovery = @import("store/vars_recovery.zig");
const vars_codec = @import("store/vars_codec.zig");
const git = @import("modules/sync/git.zig");
const addon_mod = @import("addon");
const request_diff_mod = @import("modules/request/request_diff.zig");
const draft_store_mod = @import("store/draft_store.zig");
const sync_mod = @import("modules/sync/sync.zig");
const branch_picker = @import("modules/sync/branch_picker.zig");
const branch_flow = @import("modules/sync/branch_flow.zig");
const remote_add = @import("modules/sync/remote_add.zig");
const branch_job = @import("modules/sync/branch_job.zig");
const git_lock = @import("modules/sync/git_lock.zig");
const git_job = @import("modules/sync/git_job.zig");
const remote_url = @import("modules/sync/remote_url.zig");
const url_elide_mod = @import("core/widget/url_elide.zig");
const changes_mod = @import("modules/sync/changes.zig");
const net_send = @import("net/send.zig");
const net_fetch = @import("net/fetch.zig");
const keychain = @import("platform/keychain.zig");
const merge_mod = @import("store/toml/merge.zig");
const collection_run = @import("net/collection_run.zig");
const runner_mod = @import("modules/runner/runner.zig");
const bad_file = @import("store/bad_file.zig");
const environments = @import("modules/environments/environments.zig");
const switcher_mod = @import("modules/workspaces/switcher.zig");
const removal_mod = @import("modules/workspaces/removal.zig");
const grpc_reflect = @import("net/grpc/reflect_job.zig");
const gql_introspect = @import("net/graphql_introspect.zig");
const clone_dialog_mod = @import("modules/workspaces/clone_dialog.zig");
const legacy = @import("modules/legacy/legacy.zig");
const workspace_registry = @import("store/workspace_registry.zig");
const crud = @import("modules/collections/crud.zig");
const tabs = @import("modules/tabs/tabs.zig");
const scope_auth = @import("modules/variables/scope_auth.zig");
const update_state = @import("modules/update/state.zig");
const update_ui = @import("modules/update/ui.zig");
const handoff = @import("modules/update/handoff.zig");
const build_options = @import("build_options");
const color_maps = @import("core/theme/color_maps.zig");
// The test build has no build number.
const app_build: u32 = if (@hasDecl(build_options, "build")) build_options.build else 0;
const app_version_label = @import("core/version_label.zig").label(build_options.version, app_build);

const Frame = zigui.Frame;
const Node = zigui.Node;

const SIDEBAR_MIN: f32 = 180;
const SIDEBAR_MAX: f32 = 480;

pub const App = struct {
    // The bundled mono family, for views outside this tree (codes, ids).
    pub const mono_font = fonts.mono;

    // Platform context (allocator, blocking Io, environment) for the store and
    // settings persistence. Set in main before the first frame.
    sys: Sys = undefined,

    // The in-session log of sent requests (the mobile History tab).
    history: @import("history.zig").Log = .{},

    // The workspace store (files on disk). Set in main once the store is open;
    // `workspace` below points into its arena-backed snapshot. `store_ok` gates
    // every mutation so a failed store open degrades to read-only, not a crash: `store` then
    // stands in for it and finds nothing.
    store: *Store = undefined,
    store_ok: bool = false,
    crud: crud.State = .{},
    // The encrypted, per-workspace variable store (environments + scoped variables).
    // Set in main; reopened on workspace switch. `vars_ok` gates access so a failed
    // open (e.g. no keychain) degrades instead of crashing.
    var_store: *VarStore = undefined,
    vars_ok: bool = false,
    // Whether `var_store` points at real storage (set once in main). Distinct from
    // vars_ok: a failed workspace-switch reopen turns vars_ok off (fail closed -
    // the old workspace's secrets must not serve the new one) while the store
    // object stays alive so a later switch can retry and turn vars_ok back on.
    vars_present: bool = false,
    // Why the active workspace's variables didn't open (none while they did, or while the add-on
    // holds their key), and how many older files were set aside beside them.
    vars_problem: vars_recovery.Problem = .none,
    vars_kept: usize = 0,
    // Unavailable at vars_recovery.STUCK_AFTER starts in a row on a phone, where a new key can
    // be made: starting over is offered for that too.
    vars_stuck: bool = false,
    vars_keychain_down: bool = false, // the last failed open was the keychain's (see vars_stuck)
    // Bumped whenever the variable store is replaced under an open panel (a pulled import, or an
    // unlock with a different key). The Variables panel reloads its rows when this changes, so an
    // external replacement shows up without a workspace switch. Not touched by in-panel edits.
    vars_epoch: u64 = 0,
    // A one-shot startup warning (a static literal) surfaced as a toast on the first
    // frame: boot runs before the app/toast system exists, so failures there stash a
    // message here instead of being swallowed. Empty = nothing to report.
    boot_warning: []const u8 = "",
    // The workspace registry (which workspaces exist + the active one). Set in
    // main; the workspace dropdown lists it and switches through it.
    registry: *workspace_registry.Registry = undefined,

    sidebar_w: f32 = 260,
    sidebar_collapsed: bool = false,

    // Active theme id (dark = Dover Dark default; light = Dover Light Mist).
    theme_id: []const u8 = theme.default_id,
    // The system mode the automatic theme was last applied for (null: none applied yet).
    applied_dark: ?bool = null,

    // Rebindable keyboard shortcuts (persisted). `shortcut_capture` = the action currently
    // waiting for a new chord in Settings > Shortcuts (null = not capturing).
    keymap: keymap.Keymap = .{},
    shortcut_capture: ?keymap.Action = null,

    // Adaptive idle polling: Dover owns the value; applied at startup and toggleable
    // at runtime via the command palette.
    idle_poll_enabled: bool = true,
    idle_poll_ms: u32 = 250,

    // Top-bar state. Defaults until main loads the workspace and environment; the
    // rects anchor the top-bar dropdowns.
    workspace_name: []const u8 = "Personal Workspace",
    workspace_rect: [4]f32 = .{ 0, 0, 0, 0 },
    env_name: []const u8 = "Production",
    env_rect: [4]f32 = .{ 0, 0, 0, 0 },
    // How the active workspace syncs. Detected once per workspace open/switch (a
    // child-process probe is too slow for per-frame), rendered by the top-bar chip.
    sync_method: git.Method = .local,
    sync_rect: [4]f32 = .{ 0, 0, 0, 0 },
    sync: sync_mod.State = .{},
    // A save asked for while git was at work, made once it is done.
    save_queued: request_save.Queued = .{},
    // The add-on's own request tab is showing in place of the request sections.
    request_addon_tab: bool = false,
    branches: branch_picker.State = .{},
    branch_flow: branch_flow.State = .{},
    remote_add: remote_add.State = .{},
    addon_state: addon_mod.State = .{},
    // The latest collection run, going or done; null before the first.
    active_run: ?*collection_run.RunState = null,
    // Finished past runs, oldest first, so the Runner can revisit them (a bounded ring; the oldest
    // is freed when it overflows). A run is archived here (not retired) once it's done.
    run_hist: std.ArrayList(*collection_run.RunState) = .empty,
    // The history run the Runner shows, or null for the active/latest.
    viewed_run: ?*collection_run.RunState = null,
    runs_started: u32 = 0,
    runner: runner_mod.State = .{},
    // The data dir root, captured at boot for anything that persists outside a
    // workspace (workspaces sync over git; per-machine files must not).
    data_dir_buf: [512]u8 = undefined,
    data_dir_len: usize = 0,
    // The files this device allowed requests from elsewhere to read (loaded in main's setup).
    file_consent: file_consent.Store = .{},
    clone_dialog: clone_dialog_mod.State = .{},
    legacy: legacy.State = .{},

    // The collection tree. Main points this at the store's snapshot once the store
    // opens; it stays the compiled seed if the store fails to open.
    workspace: *const model.Workspace = &seed.workspace,
    collections: CollectionsState = .{},
    tree_scroll: zigui.ScrollState = .{},
    tree_drag: tree_node.DragState = .{}, // sidebar drag-to-reparent
    tree_ctx: tree_node.CtxPool = .{}, // stable click/drag contexts (see CtxPool)

    // Open tabs. `open_tabs` is the owned pool (identities: a request id per tab);
    // `tabs` is the resolved-for-this-frame view that App.view rebuilds from the
    // pool against the active workspace, so every tab reader sees fresh data.
    open_tabs: [tabs.MAX]tabs.OpenTab = undefined,
    open_count: usize = 0,
    // Monotonic counter for synthetic draft-tab ids (draft-1, draft-2, ...).
    draft_seq: u32 = 0,
    tabs: []const model.Tab = &.{},
    active_tab: usize = 0,
    // Set when a request is opened from the tree (tabs.open); the mobile shell consumes
    // it to drill into the Request screen. Ignored on desktop.
    nav_open_request: bool = false,
    // The collection card in reorder mode on mobile (drag handles shown), or none.
    reorder_buf: [64]u8 = undefined,
    reorder_len: usize = 0,
    // Tab-strip kit state + horizontal pan. The strip scrolls once tabs hit the
    // kit's min width instead of shrinking forever; opening a tab jumps the pan
    // to the end so the new tab is visible (the kit clamps the excess).
    tab_strip_state: zigui.TabBarState = .{},
    tab_scroll_x: f32 = 0,
    tabs_rect: [4]f32 = .{ 0, 0, 0, 0 }, // the overflow "all tabs" chevron anchor
    all_tabs: all_tabs.State = .{}, // the all-tabs popover: list scroll + search query
    // Whether the active request tab has unsaved edits. Computed in the workbench
    // after the editors are seeded (reading them before that would slice the
    // .bss-undefined pool out of bounds); the tab strip shows the dirty dot.
    active_dirty: bool = false,

    // Request panel: the active sub-tab, the request|response split height, and the
    // laid-out rects for the method popup and the split-drag math.
    request_section: Section = .params,
    grpc_section: GrpcSection = .message,
    ws_section: WsSection = .message,
    graphql_section: GraphQLSection = .query,
    graphql_vars_open: bool = false, // the GraphQL Variables drawer starts collapsed (query gets the room)
    graphql_vars_h: f32 = 180, // the variables editor height when the drawer is open (drag to resize)
    graphql_pane_rect: [4]f32 = .{ 0, 0, 0, 0 }, // the query+variables container, to size the drawer from a drag
    graphql_docs_scroll: zigui.ScrollState = .{}, // the Docs (schema explorer) scroll
    grpc_script_stage: GrpcScriptStage = .before,
    completion: completion.State = .{}, // inline code-completion for the scripts editor
    var_complete: var_complete.State = .{}, // {{var}} / {{$fn}} completion for single-line fields
    gql_complete: gql_complete.State = .{}, // schema-driven completion for the GraphQL query editor
    assert_complete: assert_complete.State = .{}, // res.* completion for the Assert Expression cells
    assert_cell_focus: [32]assert_editor.CellFocus = undefined, // stable on_focus ctxs (16 rows × expr/value)
    request_pane_h: f32 = 340,
    request_pane_user_set: bool = false, // the user dragged the request/response divider: stop auto-sizing it

    workbench_rect: [4]f32 = .{ 0, 0, 0, 0 },
    url_elide: variable_input.Elide = .{}, // the idle URL field's width, for its middle ellipsis
    method_rect: [4]f32 = .{ 0, 0, 0, 0 },
    gql_transport_rect: [4]f32 = .{ 0, 0, 0, 0 }, // the GraphQL transport dropdown trigger anchor
    auth_rect: [4]f32 = .{ 0, 0, 0, 0 },
    grpc_call_rect: [4]f32 = .{ 0, 0, 0, 0 }, // gRPC service+method picker anchor (URL bar)
    grpc_call_state: zigui.kit.select.SelectState = .{}, // the picker is a scrollable, searchable select
    grpc_call_scroll: f32 = 0,
    grpc_call_query: zigui.TextField = .{}, // the picker's search box
    grpc_badge_rect: [4]f32 = .{ 0, 0, 0, 0 }, // gRPC call-type badge anchor; hovering it shows the call-type legend
    vars_variant_rect: [4]f32 = .{ 0, 0, 0, 0 }, // the Variables panel variant-switcher trigger
    // The hovered {{var}} chips' rects, for the value tooltip.
    var_hint_rects: [variable_input.HINT_RECTS][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    var_hint_rect_n: usize = 0,
    var_hint_name: [96]u8 = undefined, // its var name (written by the hovered chip, read by the hud)
    var_hint_name_len: usize = 0,
    // Real editable textareas for the body + scripts. Heap-allocated (set in
    // main) so the ~200 KB of editor buffers don't bake into `App`'s default: an
    // inline value would emit that whole default as a `.data` const in the binary.
    // On the heap it costs runtime memory only, not binary size.
    editors: *Editors = undefined,
    // The multipart row a file pick is for, while the picker is up (a phone's lands frames later).
    upload_pick_row: ?*Editors.KvRow = null,
    script_stage: ScriptStage = .pre,
    // Touch: a Scripts row was tapped; the phone shell pushes that stage's editor page.
    script_page: bool = false,
    // Scroll offset for the KV grid (params/headers/form). Shared: only the active
    // section renders, so one state is enough (like response_scroll).
    kv_scroll: zigui.ScrollState = .{},
    auth_scroll: zigui.ScrollState = .{}, // clips the auth form so a shrunk pane can't bleed it
    assert_scroll: zigui.ScrollState = .{},
    // Touch: the assertion a row or + asked to edit (the shell pushes its form), and the form's
    // Enabled switch.
    assert_open: ?usize = null,
    // Set by the form's Delete and Convert: its assertion is gone, so the form leaves the stack
    // (the index it was opened with now names the next assertion).
    assert_close: bool = false,
    // A copy of the assertion Delete or Convert just removed, at its old index: the form sliding
    // out after it still shows what was there, not the assertion that moved into its place.
    // Cleared when a form opens.
    assert_gone: ?Editors.AssertRow = null,
    assert_gone_at: usize = 0,
    // The row the bar's + just made, until its form is left: only that one is a draft the
    // phone drops when it is left untouched. An assertion opened from the list never is.
    assert_draft: ?usize = null,
    // Set each frame by the phone shell: one pane, so a Scripts stage opens as a pushed page.
    // Two panes draw no page stack and keep the desktop stage tabs.
    single_pane: bool = false,
    assert_switch: zigui.adaptive.SwitchState = .{},
    assert_op_state: zigui.kit.select.SelectState = .{}, // Assert operator picker (scrollable, searchable select)
    assert_op_scroll: f32 = 0,
    assert_op_query: zigui.TextField = .{}, // the picker's search box

    // Response panel: the active sub-tab + body view mode.
    response_section: response_section.ResponseSection = .body,
    response_view: response_section.ResponseView = .preview,
    // Manual body-format override chosen from the meta-bar dropdown; null = auto-detect from
    // Content-Type. Reset to null when a fresh response lands.
    response_body_type: ?[]const u8 = null,
    response_scroll: zigui.ScrollState = .{},
    req_body_rect: [4]f32 = .{ 0, 0, 0, 0 },
    // Set each frame by the phone shell: how far the floating Send (and the last response's
    // button over it) reach up from the body's foot, so a panel can end above them. 0 when
    // none float there (two panes, no request).
    fab_room: f32 = 0,
    // Touch: the keyboard's Go in the URL field, for the shell to send as its Send button does.
    url_submit: bool = false,
    resp_body_rect: [4]f32 = .{ 0, 0, 0, 0 },
    resp_latency_rect: [4]f32 = .{ 0, 0, 0, 0 }, // duration text/clock, anchors the timeline hover HUD
    resp_size_rect: [4]f32 = .{ 0, 0, 0, 0 }, // size text/icon, anchors the size-breakdown hover HUD
    resp_actions_rect: [4]f32 = .{ 0, 0, 0, 0 }, // the response ... button, anchors its actions menu
    resp_pick_rect: [4]f32 = .{ 0, 0, 0, 0 }, // touch: the tapped spot in the body, anchors its menu

    // Overlays: which menu is open + the shared menu kit state + a cursor/ellipsis
    // anchor for context menus. Toasts live in the hud region.
    menu: menu_kind.OpenMenu = .none,
    // An Escape closed a menu or a dialog this frame: that key is spent, so nothing app-level
    // (the find bar's own Escape) acts on it too. Read and cleared by the frame's key handling.
    escape_spent: bool = false,
    // The focused single-line field's caret, a byte offset (field_focus.zig).
    field_caret: usize = 0,
    held_field: field_focus.Held = .{},
    menu_state: zigui.MenuState = .{},
    menu_anchor: [4]f32 = .{ 0, 0, 0, 0 },
    collections_add_rect: [4]f32 = .{ 0, 0, 0, 0 },
    toasts: [3]zigui.ToastSlot = .{ .{}, .{}, .{} },
    // The window y of a bar the body pins to its foot this frame, if any: toasts float above
    // it instead of over its buttons. Set again each frame by the view that draws the bar.
    toast_floor: f32 = 0,
    // Owned backing storage for toast text, indexed like `toasts`. The hud layer
    // borrows slot.text across frames, so it must point at App-owned bytes -
    // never at a caller's transient buffer (a freed allocPrint message read on a
    // later frame is a use-after-free).
    toast_bufs: [3][160]u8 = undefined,
    toast_seq: u32 = 0, // the post order, so the iOS banner shows the latest

    // Modal dialogs (rendered by overlay.view as a priority chain, most-modal
    // first). Each is a stable-address embedded state, like menu_state.
    confirm: confirm_dialog.State = .{},
    alert: alert_dialog.State = .{},
    palette: PaletteState = .{},
    pins: pins_store.Pins = .{},
    save_dialog: save_request_dialog.State = .{},
    save_example_dialog: save_example_dialog.State = .{},
    share_image: share_image.State = .{},
    code_snippet: code_snippet.State = .{},
    fragments_editor: fragments_editor.State = .{},
    import_dialog: import_dialog_widget.State = .{},
    import_values: import_values_widget.State = .{}, // a sealed bundle's passphrase prompt
    export_dialog: export_dialog_widget.State = .{},
    settings: settings_dialog.State = .{},
    cookies_manager: cookies_manager.State = .{},
    history_view: history_view.State = .{},
    client_certs: client_certs_manager.State = .{},
    find: find.State = .{},
    env_manager: env_manager_dialog.State = .{},
    dvex_dialog: dvex_dialog_widget.State = .{},
    vars_panel: vars_panel_widget.State = .{},
    variant_dialog: variant_dialog_widget.State = .{},
    variant_picker: variant_picker.State = .{},
    tab_close: tab_close_confirm.State = .{},
    file_prompt: file_prompt.State = .{},
    git_probe: git_probe.State = .{},
    // Remembered send-time variant picks for the active workspace (init in main,
    // reloaded on workspace switch). Drives the picker's skip + the URL-bar badge.
    variant_locks: variant_lock_store.Locks = undefined,

    // The update check: its schedule, the last result, and the titlebar chip's sheet. Desktop only;
    // a phone never inits it.
    update: update_state.State = .{},
    // The quit flush ran (flush_for_quit).
    quit_flushed: bool = false,

    // Live process resource meter for the footer, sampled on a ~1s throttle.
    meter: metrics.Meter = .{},
    meter_sample: metrics.Sample = .{},
    meter_last_t: f64 = -1,

    // The body region: [sidebar | main] split over a thin footer.
    pub fn view(f: *Frame, app: *App) *Node {
        app.tick(f);
        // Resolve {{var}} in the URL bar / hover against the active request's locked
        // variant this frame (send applies the same picks); cleared after the tree builds.
        var frame_pick_buf: [8]VarStore.Pick = undefined;
        if (app.vars_ok) app.var_store.picks = variant_picker.frame_picks(f, app, &frame_pick_buf);
        defer if (app.vars_ok) {
            app.var_store.picks = null;
        };
        return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{
            body_split(f, app),
            footer.view(f, app),
        });
    }

    // The first thing a frame builds (the overlay, before the titlebar and body) calls this.
    // app.tabs lives in the frame arena, which the loop has just reset: until this frame
    // resolves it again it points into freed memory, and the overlay, the menus it lands and
    // the code snippet all read tabs before tick. tick resolves again after its polls, which
    // may reload the store.
    pub fn begin_frame(app: *App, f: *Frame) void {
        std.debug.assert(app.open_count <= app.open_tabs.len);
        // The last frame is on screen: the trees reloads replaced during it can go now.
        if (app.store_ok) app.store.release_retired();
        if (app.vars_present) app.var_store.release_retired();
        app.tabs = tabs.resolve_all(f, app);
        std.debug.assert(app.tabs.len == app.open_count or app.tabs.len == 0);
    }

    // Background jobs whose result poll() lands on a frame. A loop that idles without input
    // (Android, macOS) draws no frame for them, so tick keeps waking while one is pending.
    fn jobs_pending(app: *const App) bool {
        // A landing job's failure alert must count as an overlay, or the wake below misses it.
        std.debug.assert(!app.alert.open or app.overlay_active());
        std.debug.assert(!app.confirm.open or app.overlay_active());
        return sync_mod.pending() or branch_job.pending() or git_job.pending() or grpc_reflect.pending() or gql_introspect.pending() or
            clone_dialog_mod.pending() or legacy.pending();
    }

    // A job still out is checked again in 0.1s, not every frame: a slow peer costs a few wakes
    // a second, not a full-rate redraw. The overlay was built before this tick, so a dialog a
    // poll opened (a failure alert), or a result landed under an open sheet, needs one more frame.
    fn land_bad_file(app: *App) void {
        var buf: [256]u8 = undefined;
        const notice = bad_file.take(&buf) orelse return;
        std.debug.assert(notice.len > 0);
        app.toast(notice, .destructive);
    }

    fn wake_for_jobs(app: *const App, jobs_were: bool, overlay_was: bool) void {
        const jobs_are = jobs_pending(app);
        std.debug.assert(!app.variant_picker.open or app.overlay_active());
        if (jobs_are) zigui.request_redraw_after(0.1);
        if ((jobs_were and !jobs_are) or app.overlay_active() != overlay_was) zigui.animate();
    }

    // Per-frame orchestration shared by every shell layout (desktop + mobile): land
    // finished background work, resolve the open tabs for this frame, then run the
    // keyboard + completion handling. Builds no nodes; a layout calls this first, then
    // renders its own tree over the app.tabs / completion state it leaves set up.
    pub fn tick(app: *App, f: *Frame) void {
        // Ctrl+Q on Linux quits as closing the window does, whatever has focus or is open; while
        // Settings records a shortcut, the key goes to the recording instead.
        if (comptime keymap.quit_key) if (app.shortcut_capture == null) for (zigui.key_presses()) |ev| {
            if (keymap.is_quit(ev)) zigui.request_quit();
        };
        overlay.land(app); // a touch menu's pick, reported while the overlay built
        crud.land_rename(app); // a touch rename, picked while the overlay built
        import_dialog_widget.land_import(app); // a touch import, confirmed while the overlay built
        import_values_widget.land(app); // its passphrase or skip, chosen in the touch alert
        // Land a finished background sync first: it may reload the store, and the
        // tab resolve below must see the same snapshot the rest of the frame does.
        app.follow_system_theme();
        const overlay_was = app.overlay_active();
        const jobs_were = jobs_pending(app);
        sync_mod.poll(app);
        branch_flow.poll(app, f);
        git_job.poll(app);
        remote_add.poll(app);
        net_send.poll(app);
        collection_run.reap(); // free detached runs whose worker has exited
        land_bad_file(app); // a hand-edited file that didn't parse was kept aside: say so once
        collection_run.land_env(app); // what runs' scripts set, in the order they set it
        grpc_reflect.poll(app);
        gql_introspect.poll(app);
        git_probe.land(app); // whether the workspace's git history came from elsewhere
        clone_dialog_mod.poll(app);
        legacy.poll(app);
        file_pick.poll(app.sys); // land an async file pick on a phone (Android SAF, iOS document picker)
        export_exec.poll(app); // land an async export save (the mobile save pickers)
        runner_mod.poll(app); // likewise a run report's save
        dvex_dialog_widget.poll(app); // and a variables export's
        share_image.poll(app); // and a response image's
        log_actions.tick(app, f.time); // the log file's waiting lines, and a phone's log save
        update_ui.tick(app, f); // land a finished update check, start or schedule the next one
        @import("modules/workspaces/switcher.zig").tick(app, f.time); // a workspace action waiting on a sync
        wake_for_jobs(app, jobs_were, overlay_was);
        kept_responses.tick(app); // a restored or reopened tab's last response, from disk
        // Resolve the open tabs again after the polls above (a sync may have reloaded the
        // tree), before the keyboard handler and the strip read app.tabs.
        app.tabs = tabs.resolve_all(f, app);
        net_send.land_picked(app); // a send confirmed in the variant picker, on this frame's tabs
        app.sync_sidebar_selection(); // keep the sidebar highlight on the active tab's request
        app.var_hint_name_len = 0; // re-published each frame by the hovered {{var}} chip, if any
        // A chip built but never drawn would leave last frame's rect for its slot.
        for (app.var_hint_rects[0..app.var_hint_rect_n]) |*r| r.* = .{ 0, 0, 0, 0 };
        app.var_hint_rect_n = 0;
        app.toast_floor = 0; // likewise by a view with a bar at its foot
        // Surface a stashed startup warning once (boot ran before toasts existed).
        if (app.boot_warning.len > 0) {
            app.toast(app.boot_warning, .destructive);
            app.boot_warning = "";
        }
        // An OS file drop (drag a collection file onto the window) opens the Import
        // dialog on that file. Parsing the collection is still a separate step.
        if (zigui.dropped_files()) |drop| if (drop.paths.len > 0) import_dialog_widget.receive(app, drop.paths[0]);
        // While a menu/dropdown/modal is up, drop the body's single-line editor focus
        // so its native text field (a real view over the surface on macOS) stops
        // drawing over the overlay. Only focused_input, not the textareas (kit-drawn,
        // no native bleed), and not dialog fields (their own TextFields).
        if (comptime !is_phone) field_focus.tick(f, app);
        if (app.overlay_active()) app.editors.focused_input = 0;
        // Before the completion ticks, so a popup that opens this frame still sets its own.
        env_manager_dialog.keep_tab(&app.env_manager);
        // The fields the last frame built are the order Tab moves along in this one.
        app.editors.ring_turn();
        // Completion popups close while an overlay owns the keyboard, which mutes the editor.
        if (app.overlay_active()) app.completion.nav.open = false else completion.tick(app);
        completion.snippet_tick(app); // Tab through an accepted function's argument placeholders
        if (app.overlay_active()) app.var_complete.nav.open = false else var_complete.tick(app);
        if (app.overlay_active()) app.gql_complete.nav.open = false else gql_complete.tick(app);
        // assert_complete runs AFTER var_complete so its set_field_intercept wins for the expr cell.
        if (app.overlay_active()) app.assert_complete.nav.open = false else assert_complete.tick(app);
        // Switching tabs abandons a pending inline rename (its field is no longer
        // shown), so it can't keep eating keys for an off-screen edit.
        if (app.crud.inline_open and !(app.active_tab < app.tabs.len and
            std.mem.eql(u8, app.tabs[app.active_tab].id, app.crud.target_id()))) app.crud.inline_open = false;
        // A stale rebind capture (Settings closed mid-capture) must never keep muting shortcuts.
        if (!app.settings.open) app.shortcut_capture = null;
        // Window minimize/hide answer to the keyboard even while a modal owns the rest (but not
        // while rebinding a shortcut, so Cmd+M/H can be captured).
        if (app.shortcut_capture == null) window_keys.shortcut();
        // The palette handles its own keys in the overlay chain (built before the
        // body, so open/type/close render the frame the key arrived). While it, a
        // name field, the inline rename, or a shortcut-rebind capture is up, the app-level
        // shortcuts stay dead.
        scope_auth.frame_end(app);
        const key_spent = app.escape_spent;
        app.escape_spent = false;
        if (app.overlay_active() or app.shortcut_capture != null or key_spent) {
            // any menu/modal (or a shortcut-rebind capture) owns the keyboard; nothing app-level
            // runs but the dialog fields' own Enter and Tab
            find.overlay_specials(app);
            save_request_dialog.enter_save(f, app);
        } else if (app.crud.inline_open) {
            crud.handle_inline_keys(f, app); // Enter/Esc/typing; a commit re-resolves app.tabs
        } else {
            request_save.shortcut(f, app);
            find.shortcut(f, app);
            net_send.shortcut(app);
            tab_strip.handle_keys(f, app);
            // Collections "+" shortcuts (the ones shown in that menu): create / import.
            var made_draft = false;
            for (zigui.key_presses()) |ev| {
                if (app.keymap.match(.new_collection, ev)) _ = crud.dispatch(app, null, "new-collection");
                if (app.keymap.match(.new_folder, ev)) _ = crud.dispatch(app, null, "new-folder");
                if (app.keymap.match(.new_request, ev)) {
                    _ = crud.dispatch(app, null, "new-request");
                    made_draft = true;
                }
                if (app.keymap.match(.import_collection, ev)) import_dialog_widget.open(app);
            }
            if (made_draft) app.tabs = tabs.resolve_all(f, app); // the draft is one past the top-of-frame slice
        }
        // The dirty dot is per active request tab, set by the workbench (which runs
        // only for request tabs). Clear it when the active tab is not a request, so
        // it does not linger on the variables tab.
        if (app.active_tab >= app.tabs.len or app.tabs[app.active_tab].kind != .request) app.active_dirty = false;
    }

    pub fn toggle_sidebar(app: *App) void {
        app.sidebar_collapsed = !app.sidebar_collapsed;
    }

    // The addon-facing surface: an addon only touches the app through anytype, so
    // anything it needs from internal modules is exposed here as a thin method.
    pub fn sync_start_quiet(app: *App) void {
        sync_mod.start_quiet(app);
    }

    pub fn sync_start_resolving(app: *App) void {
        sync_mod.start_resolving(app);
    }

    pub fn sync_start_resolving_quiet(app: *App) void {
        sync_mod.start_resolving_quiet(app);
    }

    pub fn sync_resolve_apply(app: *App, resolutions: []const u8) void {
        sync_mod.start_resolving_with(app, resolutions);
    }

    // Open the addon's main-panel pane (the addon triggers this from its own UI).
    pub fn open_addon_pane(app: *App, surface: u8) void {
        tabs.open_addon(app, surface);
    }

    // Let the user pick a file: the desktop dialog, or the system picker on a phone, where
    // `on_pick` fires frames later with a readable copy. `ctx` must outlive the pick.
    pub fn pick_file(app: *App, opts: zigui.Window.FilePickerOptions, ctx: *anyopaque, on_pick: file_pick.OnPick) void {
        _ = app;
        file_pick.open(opts, ctx, on_pick);
    }

    // The collection id of the active request tab (for "run this collection"), or null when the
    // active tab isn't a request or its collection can't be resolved.
    pub fn active_collection_id(app: *App) ?[]const u8 {
        const rid = net_send.active_rid(app) orelse return null;
        return app.store.collection_id_of(rid);
    }

    // Keep the sidebar highlight on the active tab's request; a non-request tab (an addon's or
    // Variables) highlights nothing. Run once per frame; sync_active no-ops until the tab changes.
    pub fn sync_sidebar_selection(app: *App) void {
        app.collections.sync_active(net_send.active_rid(app) orelse "");
    }

    // The hub sign-in the Community build handed to this build when it upgraded to it, if one is
    // waiting (modules/update/handoff.zig). The caller drops it with hub_handoff_done once the hub
    // has answered, whatever it said.
    pub const HubHandoff = handoff.Handoff;

    pub fn hub_handoff(app: *App, out: *handoff.Handoff) bool {
        if (!app.vars_ok) return false;
        return switch (handoff.take(app.sys, app.data_dir(), app.var_store.key, build_options.version, out)) {
            .ok => true,
            .none => false,
            .unreadable => blk: {
                handoff.drop(app.sys, app.data_dir());
                break :blk false;
            },
        };
    }

    pub fn hub_handoff_done(app: *App) void {
        handoff.drop(app.sys, app.data_dir());
    }

    pub fn data_dir(app: *const App) []const u8 {
        return app.data_dir_buf[0..app.data_dir_len];
    }

    pub fn set_data_dir(app: *App, dir: []const u8) void {
        const n = @min(dir.len, app.data_dir_buf.len);
        @memcpy(app.data_dir_buf[0..n], dir[0..n]);
        app.data_dir_len = n;
    }

    // Fetch a URL and return the body (or null). A generic one-shot GET; blocking, so callers
    // run it on their own thread.
    pub fn fetch_url(app: *App, a: std.mem.Allocator, url: []const u8, max_len: usize) ?[]const u8 {
        return net_fetch.get(app.sys, a, url, max_len);
    }

    // A generic one-shot HTTP request returning {status, body} (or null on transport failure).
    // Blocking, so callers run it on their own thread.
    pub fn http_request(app: *App, a: std.mem.Allocator, method: std.http.Method, url: []const u8, headers: []const net_fetch.Header, body: []const u8, max_len: usize) ?net_fetch.Response {
        return net_fetch.request(app.sys, a, method, url, headers, body, max_len);
    }

    // http_request that says why there was no answer: .ok {status, body, retry_after_s} or
    // .failed {kind, err_name, ms}. Blocking, so callers run it on their own thread.
    pub fn http_request_result(
        app: *App,
        a: std.mem.Allocator,
        method: std.http.Method,
        url: []const u8,
        headers: []const net_fetch.Header,
        body: []const u8,
        max_len: usize,
    ) net_fetch.Result {
        return net_fetch.request_result(app.sys, a, method, url, headers, body, max_len);
    }

    // What the footer and About show: "v2.0.2 (build 2026122501)".
    pub fn version_label(_: *const App) []const u8 {
        return app_version_label;
    }

    // The hue the app's warnings use on theme `t` (amber on a light theme, peach on a dark one).
    pub fn warn_color(_: *const App, t: *const zigui.Theme) zigui.Rgba {
        return color_maps.warn(t);
    }

    // Look for a newer Dover now: the update check on a computer, the download page on a phone,
    // where the store updates the app.
    pub fn check_for_updates(app: *App) void {
        const mobile = comptime builtin.abi.isAndroid() or builtin.os.tag == .ios;
        if (mobile) return app.open_url(update_ui.DOWNLOAD_URL);
        update_ui.check_now(app);
    }

    // Subscribe to a long-lived Server-Sent Events stream. Returns a handle the caller polls for
    // events (snapshot) and phase, then close()s; null on setup failure. A worker thread does the
    // blocking read, so this returns immediately.
    pub fn sse_subscribe(app: *App, url: []const u8, headers: []const net_fetch.Header) ?*net_fetch.Sub {
        return net_fetch.subscribe(app.sys, url, headers);
    }

    // Opaque-handle wrappers so a caller that can't name `net_fetch.Sub` (the addon, across the module
    // seam) can still drive a subscription: hold the pointer sse_subscribe returns as `?*anyopaque`
    // and pass it back here. Count = events ever received (a cheap change signal); live = still
    // connecting or streaming; close frees it.
    pub fn sse_events(app: *App, handle: ?*anyopaque) usize {
        _ = app;
        const sub: *net_fetch.Sub = @ptrCast(@alignCast(handle orelse return 0));
        return sub.events_received();
    }
    pub fn sse_live(app: *App, handle: ?*anyopaque) bool {
        _ = app;
        const sub: *net_fetch.Sub = @ptrCast(@alignCast(handle orelse return false));
        return switch (sub.phase()) {
            .connecting, .streaming => true,
            .done, .failed => false,
        };
    }
    // Copy the most recent event's data payload into `out`, returning its length (0 if none). Lets the
    // caller inspect what arrived (e.g. a change marker) without allocating.
    pub fn sse_last_data(app: *App, handle: ?*anyopaque, out: []u8) usize {
        _ = app;
        const sub: *net_fetch.Sub = @ptrCast(@alignCast(handle orelse return 0));
        return sub.last_data(out);
    }
    // Once a stream is no longer live: the status its answer had (0 when none came) and that
    // answer's Retry-After in seconds, so a refused stream can wait as long as the server asks.
    pub fn sse_status(app: *App, handle: ?*anyopaque) u16 {
        _ = app;
        const sub: *net_fetch.Sub = @ptrCast(@alignCast(handle orelse return 0));
        return sub.status();
    }
    pub fn sse_retry_after(app: *App, handle: ?*anyopaque) ?u32 {
        _ = app;
        const sub: *net_fetch.Sub = @ptrCast(@alignCast(handle orelse return null));
        return sub.retry_after_s();
    }
    pub fn sse_close(app: *App, handle: ?*anyopaque) void {
        _ = app;
        const sub: *net_fetch.Sub = @ptrCast(@alignCast(handle orelse return));
        sub.close();
    }

    // The OS keychain machine key, for encrypting data at rest. Null if the keychain is unavailable.
    pub fn keychain_key(app: *App) ?[keychain.KEY_LEN]u8 {
        const kc: keychain.Keychain = .{ .system = {} };
        return kc.get_or_create_key(app.sys) catch null;
    }

    // The active workspace's variables/environments as the plaintext document a sync carries (which
    // environment is active stays on this device), or null if unavailable.
    // The bytes carry secrets: the caller must wipe them (secureZero) once done with them.
    pub fn export_vars(app: *App, a: std.mem.Allocator) ?[]const u8 {
        if (!app.vars_ok) return null;
        return app.var_store.encode_shared(a) catch null;
    }

    // The open variable store's lineage: the same for as long as its file lasts, another for a
    // store made anew. "" while the variables are unavailable.
    // Advances on every saved change to the active workspace's variables, and when the store is
    // replaced or reopened.
    pub fn vars_rev(app: *App) u64 {
        const epoch = app.vars_epoch << 32;
        std.debug.assert(epoch >> 32 == app.vars_epoch & 0xffff_ffff);
        if (!app.vars_ok) return epoch;
        std.debug.assert(app.vars_present);
        return epoch +% app.var_store.rev;
    }

    pub fn vars_lineage(app: *App) []const u8 {
        if (!app.vars_ok) return "";
        std.debug.assert(app.vars_present);
        std.debug.assert(app.var_store.lineage.len > 0);
        return app.var_store.lineage;
    }

    // Replace the active workspace's variables with `bytes` (a synced source of truth) and re-seal.
    // Idempotent; false on failure (leaves the prior vars intact).
    pub fn import_vars(app: *App, bytes: []const u8) bool {
        if (!app.vars_ok) return false;
        app.file_consent.mark_fed(app.sys.io, app.workspace_id()); // a value may name a file path
        app.var_store.replace_from_text(bytes) catch return false;
        app.vars_epoch +%= 1; // the store was replaced: tell the panel to reload
        environments.sync_name(app); // the active environment may have been renamed, or be gone
        return true;
    }

    // Re-seal the active workspace's (already-open) variables under a caller-supplied key. Used to move
    // a workspace's vars from the machine key to a workspace key held elsewhere. False on failure.
    pub fn rekey_vars(app: *App, key: [keychain.KEY_LEN]u8) bool {
        if (!app.vars_ok) return false;
        std.crypto.secureZero(u8, &app.var_store.key);
        app.var_store.key = key;
        app.var_store.save() catch return false;
        return true;
    }

    // Open the active workspace's variables with a caller-supplied key (when they are sealed under a key
    // held elsewhere, not the machine keychain). Sets vars availability accordingly; false on failure.
    pub fn open_vars_with(app: *App, key: [keychain.KEY_LEN]u8) bool {
        if (!app.vars_present) return false;
        app.reopen_vars(app.workspace.id, .{ .provided = key }) catch return false;
        return true;
    }

    // Every replacement of the variable store goes through here. A failure turns variables
    // off. Either way what points into the store (the environment name, the panel) is pointed
    // at what is there now. Safe during a collection run: VarStore.reopen swaps under its lock.
    pub fn reopen_vars(app: *App, ws_id: []const u8, kc: keychain.Keychain) !void {
        std.debug.assert(app.vars_present);
        std.debug.assert(ws_id.len > 0);
        defer {
            environments.sync_name(app);
            app.vars_epoch +%= 1; // the store was replaced (or turned off): the panel reloads
        }
        app.var_store.reopen(ws_id, kc) catch |err| {
            app.vars_ok = false;
            // A key the caller supplied says nothing about this device's.
            if (kc == .system) {
                app.note_vars_failure(ws_id, err);
                if (app.open_kept_vars(ws_id)) return;
            }
            return err;
        };
        app.vars_ok = true;
        app.vars_problem = .none;
        app.vars_kept = app.count_kept_vars(ws_id);
    }

    // Close the active workspace's variables to whatever key opened them: they open again only
    // with a key this device still has. For an add-on whose key for them was just taken away.
    pub fn lock_vars(app: *App) void {
        if (!app.vars_present or !app.vars_ok) return;
        // A failed reopen leaves the store it had in place, behind vars_ok: shut that too.
        app.reopen_vars(app.workspace.id, .{ .system = {} }) catch {
            app.var_store.shut(app.workspace.id) catch {};
        };
    }

    // `ws_id`'s variables are sealed under a key held elsewhere: an add-on that keeps that key
    // on this device opens them with it (through reopen_vars), so they need no network to open.
    pub fn open_kept_vars(app: *App, ws_id: []const u8) bool {
        std.debug.assert(ws_id.len > 0);
        if (!app.vars_present or app.vars_problem != .none) return false;
        if (!@hasDecl(addon_mod, "vars_open_kept")) return false;
        if (!addon_mod.vars_open_kept(app, ws_id)) return false;
        std.debug.assert(app.vars_ok);
        return true;
    }

    // At startup, after the variables were opened or not: count a start where the keychain gave
    // no key, so one that keeps failing (and only on a phone, which can make a new key) is
    // offered a start over too.
    pub fn note_vars_start(app: *App) void {
        if (app.data_dir_len == 0) return;
        var buf: [1024]u8 = undefined;
        const dir = std.fmt.bufPrint(&buf, "{s}/vars", .{app.data_dir()}) catch return;
        std.debug.assert(dir.len > 0);
        if (app.vars_ok) return vars_recovery.clear_unavailable_starts(app.sys, dir);
        // Any other failure ends the run of keychain failures.
        if (app.vars_problem != .unavailable or !app.vars_keychain_down)
            return vars_recovery.clear_unavailable_starts(app.sys, dir);
        const n = vars_recovery.count_unavailable_start(app.sys, dir);
        app.vars_stuck = keychain.can_reset and n >= vars_recovery.STUCK_AFTER;
    }

    // A failed open of `ws_id`'s variables with this device's key: what the user can do now.
    pub fn note_vars_failure(app: *App, ws_id: []const u8, err: anyerror) void {
        std.debug.assert(ws_id.len > 0);
        const held = if (@hasDecl(addon_mod, "vars_held_elsewhere"))
            addon_mod.vars_held_elsewhere(app, ws_id)
        else
            false;
        app.vars_problem = vars_recovery.classify(err, held);
        app.vars_keychain_down = vars_recovery.counts_as_stuck(err);
        app.vars_kept = app.count_kept_vars(ws_id);
        std.debug.assert(app.vars_problem != .none or held);
    }

    // `ws_id`'s variable file, in `buf`.
    fn vars_path(app: *App, ws_id: []const u8, buf: []u8) ![]const u8 {
        std.debug.assert(ws_id.len > 0);
        if (app.data_dir_len == 0) return error.NoDataDir;
        var fba = std.heap.FixedBufferAllocator.init(buf);
        const a = fba.allocator();
        const dir = try std.fs.path.join(a, &.{ app.data_dir(), "vars" });
        const path = try VarStore.file_path(a, dir, ws_id);
        std.debug.assert(path.len > dir.len);
        return path;
    }

    fn count_kept_vars(app: *App, ws_id: []const u8) usize {
        var buf: [1024]u8 = undefined;
        const path = app.vars_path(ws_id, &buf) catch return 0;
        return vars_recovery.count_set_aside(app.sys, path);
    }

    // Whether the add-on can bring the active workspace's unopened variables back (from its sync).
    pub fn can_recover_vars(app: *App) bool {
        if (comptime !@hasDecl(addon_mod, "recover_vars")) return false;
        comptime std.debug.assert(@hasDecl(addon_mod, "vars_recoverable"));
        if (!vars_recovery.can_start_over(app.vars_problem, false)) return false;
        return addon_mod.vars_recoverable(app, app.workspace.id);
    }

    // What has to happen before the add-on can restore (say, this device must be let back in), in
    // the add-on's words, with the action that starts it; null when nothing stands in the way.
    pub fn vars_recover_blocker(app: *App) ?vars_recovery.Blocker {
        if (comptime !@hasDecl(addon_mod, "vars_recover_blocker")) return null;
        if (!app.can_recover_vars()) return null;
        const b = addon_mod.vars_recover_blocker(app, app.workspace.id) orelse return null;
        std.debug.assert(b.reason.len > 0 and b.label.len > 0);
        return .{ .reason = b.reason, .label = b.label };
    }

    pub fn unblock_recover_vars(app: *App) void {
        if (comptime !@hasDecl(addon_mod, "vars_recover_unblock")) return;
        addon_mod.vars_recover_unblock(app);
    }

    // Starts over as start_vars_fresh does (so only after the user agreed), then has the add-on
    // bring the variables back into the empty store from its sync.
    pub fn recover_vars(app: *App) bool {
        if (comptime !@hasDecl(addon_mod, "recover_vars")) return false;
        if (!app.can_recover_vars()) return false;
        if (app.vars_recover_blocker() != null) return false; // the button isn't offered then
        if (!app.start_vars_fresh()) return false;
        std.debug.assert(app.vars_ok);
        return addon_mod.recover_vars(app);
    }

    // Starts the active workspace over with empty variables, after the user agreed: the file this
    // device can't open is kept aside under a new name, and a lost phone key is replaced. False
    // when it couldn't (the toast says so); nothing is deleted either way.
    pub fn start_vars_fresh(app: *App) bool {
        if (!app.vars_present) return false;
        if (!vars_recovery.can_start_over(app.vars_problem, app.vars_stuck)) return false;
        const ws_id = app.workspace.id;
        std.debug.assert(ws_id.len > 0);
        var buf: [1024]u8 = undefined;
        const path = app.vars_path(ws_id, &buf) catch return false;
        const ns = std.Io.Timestamp.now(app.sys.io, .real).nanoseconds;
        const now: i64 = @intCast(@divFloor(ns, std.time.ns_per_ms));
        vars_recovery.set_aside(app.sys, path, now) catch |err| {
            std.log.err("varstore: set aside '{s}': {s}", .{ std.fs.path.basename(path), @errorName(err) });
            return false;
        };
        if (app.vars_problem == .lost_key or app.vars_problem == .unavailable) {
            var k = keychain.reset_system_key() catch return false;
            std.crypto.secureZero(u8, &k); // the store reads it back from the keychain
        }
        app.reopen_vars(ws_id, .{ .system = {} }) catch return false;
        std.debug.assert(app.vars_problem == .none);
        app.vars_stuck = false;
        app.note_vars_start(); // open now: the count of failed starts begins again
        return true;
    }

    // Ensure the active workspace's variables end up sealed under `key`: open them if they already are,
    // otherwise re-seal the machine-key vars under it (moving a just-promoted workspace onto the key).
    // False if neither the key nor the machine key opens a local file (nothing to seal).
    pub fn seal_vars_under(app: *App, key: [keychain.KEY_LEN]u8) bool {
        if (app.open_vars_with(key)) return true;
        app.reopen_vars(app.workspace.id, .{ .system = {} }) catch return false;
        return app.rekey_vars(key);
    }

    // A semantic 3-way merge of TOML documents: the reconciled text, or null if fields genuinely
    // clash (the caller resolves those separately). Allocated in `a`.
    pub fn toml_merge(app: *App, a: std.mem.Allocator, base: []const u8, ours: []const u8, theirs: []const u8) ?[]const u8 {
        _ = app;
        const r = merge_mod.merge(a, base, ours, theirs, &.{}) catch return null;
        return switch (r) {
            .merged => |m| m,
            .conflicts => null,
        };
    }

    // Like toml_merge, but reports its clashes for a UI to resolve. `resolutions_text` carries
    // `scope\tkey\tmine|theirs` picks (empty on the first pass). Returns the merged text if every
    // difference reconciled; else null, writing the unresolved field clashes to `report_out` as
    // `scope\tkey\tmine\ttheirs` lines. Allocated in `a`.
    pub fn toml_merge_report(app: *App, a: std.mem.Allocator, base: []const u8, ours: []const u8, theirs: []const u8, resolutions_text: []const u8, report_out: *[]const u8) ?[]const u8 {
        _ = app;
        const r = merge_mod.merge_report(a, base, ours, theirs, resolutions_text);
        report_out.* = r.conflicts_text;
        return r.merged;
    }

    pub fn workspace_id(app: *App) []const u8 {
        return app.workspace.id;
    }

    // A monotonic counter that advances on every committed change to the active workspace's contents.
    // Observers compare it across frames to notice edits without inspecting the tree.
    pub fn store_rev(app: *App) u64 {
        return app.store.rev;
    }

    // The active workspace's own name, from its manifest.
    pub fn active_workspace_name(app: *App) []const u8 {
        return app.workspace.name;
    }

    // List the active workspace by its manifest's name, after something other than a rename
    // here changed it (the manifest arrived from another device).
    pub fn adopt_workspace_name(app: *App) void {
        const name = std.mem.trim(u8, app.workspace.name, " ");
        if (name.len == 0) return;
        const i = app.registry.find(app.registry.active_id.slice()) orelse return;
        const e = &app.registry.entries[i];
        if (std.mem.eql(u8, e.name.slice(), name)) return;
        e.name.set(name);
        app.workspace_name = e.name.slice();
        workspace_registry.save(app.sys, app.registry);
    }

    // The switcher's name for workspace `id`, "" when there is none here.
    pub fn workspace_name_of(app: *App, id: []const u8) []const u8 {
        std.debug.assert(id.len > 0);
        const i = app.registry.find(id) orelse return "";
        std.debug.assert(i < app.registry.len);
        return app.registry.entries[i].name.slice();
    }

    pub fn has_workspace(app: *App, id: []const u8) bool {
        return app.registry.find(id) != null;
    }

    // Why `id` can't be added here, for the caller to show when import_workspace refuses it:
    // the list holding the most workspaces Dover keeps. Null when that isn't the reason.
    pub fn workspace_full_reason(app: *App, id: []const u8) ?[]const u8 {
        std.debug.assert(id.len > 0);
        std.debug.assert(app.registry.len <= workspace_registry.MAX);
        if (app.registry.find(id) != null) return null; // already here: nothing to add
        if (app.registry.len < workspace_registry.MAX) return null;
        return switcher_mod.FULL_MSG;
    }

    // An entry for workspace `id` in the switcher, without switching to it, so several can arrive at
    // once and the open tabs stay. True when it's there (made now or before).
    pub fn add_workspace(app: *App, id: []const u8, name: []const u8) bool {
        std.debug.assert(id.len > 0);
        if (app.registry.find(id) != null) return true;
        workspace_registry.create_with_id(app.sys, app.registry, app.registry.repo.slice(), id, name) catch return false;
        std.debug.assert(app.registry.find(id) != null);
        return true;
    }

    // Create a local workspace with a caller-supplied id + name and open it, or open the one that
    // has that id, so a workspace fetched from elsewhere exists before its objects are written in.
    // `.deferred`: it opens once the running sync lands; `.refused`: it did not.
    pub fn import_workspace(app: *App, id: []const u8, name: []const u8) switcher_mod.Switch {
        if (switcher_mod.run_blocks(app)) return .refused; // before the entry exists
        if (app.registry.find(id) == null) {
            workspace_registry.create_with_id(app.sys, app.registry, app.registry.repo.slice(), id, name) catch
                return .refused;
        }
        return switcher_mod.switch_to(app, id);
    }

    // Whether workspace `id` opens by itself once the sync it waits for lands (a switch that
    // answered .deferred, and was not cancelled since).
    pub fn workspace_opening(_: *App, id: []const u8) bool {
        std.debug.assert(id.len > 0);
        return switcher_mod.opens(id);
    }

    // Removes the workspace this install started with when nobody ever put anything in it and
    // it is not the one open (to the trash, with Undo, like Remove). False when it was kept:
    // any doubt keeps it. For a caller that just brought the person's real workspaces here.
    pub fn drop_untouched_workspace(app: *App, id: []const u8) bool {
        std.debug.assert(id.len > 0);
        return removal_mod.drop_pristine(app, id);
    }

    // One object in the workspace tree: its stable id, its parent's id ("" for the workspace), its
    // kind, its sibling ordering key, and its serialized bytes exactly as stored on disk.
    pub const WsObject = struct {
        id: []const u8,
        parent_id: []const u8,
        kind: []const u8, // "workspace" | "collection" | "folder" | "request"
        seq: u32,
        bytes: []const u8,
    };

    // Enumerate every object in the active workspace (a generic structural snapshot: backup, export,
    // indexing). Each carries its serialized bytes. Allocated in `a`; null if the store isn't open.
    pub fn workspace_objects(app: *App, a: std.mem.Allocator) ?[]const WsObject {
        if (!app.store_ok) return null;
        const io = app.sys.io;
        var list: std.ArrayList(WsObject) = .empty;
        var it = app.store.index.map.iterator();
        while (it.next()) |e| {
            const entry = e.value_ptr.*;
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, entry.path, a, .limited(1 << 22)) catch continue;
            list.append(a, .{
                .id = a.dupe(u8, e.key_ptr.*) catch continue,
                .parent_id = a.dupe(u8, entry.parent_id) catch continue,
                .kind = @tagName(entry.kind),
                .seq = entry.seq,
                .bytes = bytes,
            }) catch continue;
        }
        return list.toOwnedSlice(a) catch null;
    }

    // Bracket many apply_object / delete_object calls made in one go (a snapshot applied
    // object by object): the store then keeps one tree for the frame, not one per object.
    pub fn begin_objects_batch(app: *App) void {
        if (app.store_ok) app.store.begin_batch();
    }

    pub fn end_objects_batch(app: *App) void {
        if (app.store_ok) app.store.end_batch();
    }

    // Write an object into the active workspace under a caller-supplied id (create, or overwrite/
    // relocate in place). `bytes` is its serialized TOML. `kind` is one of the WsObject kind strings.
    // The counterpart to workspace_objects (restore/import/apply a snapshot). False on failure.
    pub fn apply_object(app: *App, id: []const u8, parent_id: []const u8, kind: []const u8, bytes: []const u8) bool {
        if (!app.store_ok) return false;
        const k = std.meta.stringToEnum(store_index.Kind, kind) orelse return false;
        // What another device wrote may name local files: they are read only once allowed here.
        app.file_consent.mark_fed(app.sys.io, app.workspace_id());
        app.store.upsert_by_id(id, parent_id, k, bytes) catch return false;
        app.workspace = app.store.workspace; // the reload replaced the snapshot; keep the cached pointer fresh
        app.editors.reread(app.sys, id); // the open request, when it is the one just rewritten
        return true;
    }

    // Remove an object from the active workspace by id (with its subtree, for a container). False on
    // failure (e.g. no such id).
    pub fn delete_object(app: *App, id: []const u8) bool {
        if (!app.store_ok) return false;
        app.store.delete(id) catch return false;
        app.workspace = app.store.workspace; // the reload replaced the snapshot; keep the cached pointer fresh
        // The open request went with it, by itself or inside the container that was deleted.
        const open = app.editors.loaded_tab();
        const stored = !app.editors.loaded_draft and !app.editors.loaded_absent;
        if (open.len > 0 and stored and app.store.index.lookup(open) == null) app.editors.reread(app.sys, open);
        return true;
    }

    // Start a run of a collection or folder and show it: the run before it moves to the
    // history, or, still going, finishes in the background. False when it couldn't start; a
    // toast says why.
    pub fn start_collection_run(app: *App, target_id: []const u8, opts: collection_run.Options) bool {
        const rs = collection_run.start(app, target_id, opts) catch |e| {
            app.toast(switch (e) {
                error.NotFound => "That collection or folder is gone.",
                error.NoRequests => "There are no requests here to run.",
                error.OutOfMemory => "Couldn't start the run.",
            }, .destructive);
            return false;
        };
        app.runs_started +%= 1;
        rs.seq = app.runs_started;
        app.viewed_run = null; // a new run: view it, not a past one
        if (app.active_run) |old| {
            if (old.alive.load(.acquire)) collection_run.retire(old) // still running: free async, don't archive
            else app.archive_run(old);
        }
        app.active_run = rs;
        return true;
    }

    const MAX_HISTORY = 8;

    // Move a finished run into the history ring, freeing the oldest when it overflows.
    fn archive_run(app: *App, rs: *collection_run.RunState) void {
        app.run_hist.append(app.sys.gpa, rs) catch {
            collection_run.retire(rs); // couldn't archive; free it async rather than leak
            return;
        };
        while (app.run_hist.items.len > MAX_HISTORY) {
            const oldest = app.run_hist.orderedRemove(0);
            oldest.destroy(); // its worker exited before it was archived, so freeing is safe
        }
    }

    // The run the Runner shows: the selected history run, else the active/latest.
    pub fn shown_run(app: *App) ?*collection_run.RunState {
        return app.viewed_run orelse app.active_run;
    }

    // Runs the Runner can show, newest first: index 0 = active/latest, 1..N = history (newest first).
    pub fn run_count(app: *App) usize {
        return (if (app.active_run != null) @as(usize, 1) else 0) + app.run_hist.items.len;
    }

    pub fn run_at(app: *App, i: usize) ?*collection_run.RunState {
        const hi = app.run_hist.items.len;
        if (app.active_run) |a| {
            if (i == 0) return a;
            if (i <= hi) return app.run_hist.items[hi - i]; // history newest-first after the active slot
            return null;
        }
        if (i < hi) return app.run_hist.items[hi - 1 - i];
        return null;
    }

    // Show run `i` (0 = latest). Index 0 tracks the active run (viewed_run stays null).
    pub fn select_run(app: *App, i: usize) void {
        app.viewed_run = if (i == 0 and app.active_run != null) null else app.run_at(i);
    }

    // The active run is still going.
    pub fn run_going(app: *App) bool {
        const rs = app.active_run orelse return false;
        return !rs.snapshot().done;
    }

    // Stop every collection run and wait, at most `ms`, for its worker to finish writing. For a
    // quit: the process must not end in the middle of a variable store save.
    pub fn stop_runs(app: *App, ms: u64) bool {
        return collection_run.stop_and_wait(app.active_run, ms);
    }

    // A collection run's worker (this one, or one left running when another started) is
    // still going, reading and writing the variable store.
    pub fn run_alive(app: *App) bool {
        return collection_run.any_alive(app.active_run);
    }

    // Stop the active run: aborts the in-flight request and halts before the next one.
    pub fn run_stop(app: *App) void {
        if (app.active_run) |rs| rs.request_stop();
    }

    // A git job on a worker for an add-on: remote_list, remote_add (name, url), remote_remove
    // (name), fetch (remote), push (remote, branch, "" or "upstream"), pull (remote, branch),
    // stash_list, stash_show (ref), stash_push (message), stash_apply / stash_pop / stash_drop
    // (ref "stash@{N}", its commit id), commit (message, workspace paths one per line), push_upstream,
    // range_log (remote, local branch, remote branch or "" for one not pushed yet), remote_status,
    // stash_files, show_two (revision, revision, workspace path, and its path at the second revision
    // when it moved), file_log (workspace path).
    // Whether it started, and why not: `busy` only while other git work runs, `failed` when the
    // job couldn't be set up.
    pub fn git_job_start(app: *App, op: git_job.Op, args: []const []const u8) git_job.Start {
        return git_job.start(app, op, args);
    }

    // The finished job's outcome and output, once; null until it lands.
    pub fn git_job_take(app: *App) ?git_job.Result {
        _ = app;
        return git_job.take();
    }

    // Whether any git job (a sync, a branch switch, an add-on's job) is at work.
    pub fn git_busy(app: *App) bool {
        _ = app;
        return git_lock.held();
    }

    pub fn git_url_problem(app: *App, url: []const u8) ?[]const u8 {
        _ = app;
        return remote_url.url_problem(url);
    }

    pub fn git_url_kind(app: *App, url: []const u8) ?remote_url.Kind {
        _ = app;
        return remote_url.kind(url);
    }

    // `text` cut to `head...tail` so it fits `avail` points in `font` at `size`, the way the URL
    // bar elides: a URL keeps its host and the end of its path. Whole when it fits.
    pub fn url_elided(app: *App, f: *zigui.Frame, text: []const u8, avail: f32, size: f32, font: []const u8) []const u8 {
        _ = app;
        const Measure = struct {
            f: *zigui.Frame,
            txt: zigui.TextOpts,
            fn run(ctx: ?*anyopaque, s_: []const u8) f32 {
                const m: *@This() = @ptrCast(@alignCast(ctx.?));
                return m.f.text_width(s_, m.txt);
            }
        };
        var mc: Measure = .{ .f = f, .txt = .{ .size = size, .font_family = font } };
        const ell = "\u{2026}";
        const m: url_elide_mod.Metrics = .{ .measure = Measure.run, .ctx = &mc, .chip_pad = 4, .ellipsis_w = f.text_width(ell, mc.txt) };
        const cut = url_elide_mod.plan(text, avail, m) orelse return text;
        return std.fmt.allocPrint(f.arena, "{s}" ++ ell ++ "{s}", .{ text[cut.head_start..cut.head_end], text[cut.tail_start..] }) catch text;
    }

    pub fn git_remote_name_problem(app: *App, name: []const u8) ?[]const u8 {
        _ = app;
        return remote_url.name_problem(name);
    }

    // Read the branch list again (into app.branches.list) on a worker.
    pub fn git_branches_refresh(app: *App) void {
        branch_flow.refresh_list(app);
    }

    // The workspace-relative path of a request's file, into `buf`; null when it isn't stored.
    pub fn request_rel_path(app: *App, request_id: []const u8, buf: []u8) ?[]const u8 {
        if (!app.store_ok) return null;
        const e = app.store.index.lookup(request_id) orelse return null;
        if (e.kind != .request) return null;
        const root = app.store.root;
        if (!std.mem.startsWith(u8, e.path, root) or e.path.len <= root.len + 1) return null;
        const rel = e.path[root.len + 1 ..];
        if (rel.len > buf.len) return null;
        @memcpy(buf[0..rel.len], rel);
        // git wants forward slashes, whatever the platform writes.
        for (buf[0..rel.len]) |*c| if (c.* == '\\') {
            c.* = '/';
        };
        return buf[0..rel.len];
    }

    // Two versions of a request file (TOML text; "" for none) as field-by-field rows.
    pub fn request_diff(app: *App, a: std.mem.Allocator, before_text: []const u8, after_text: []const u8) []const request_diff_mod.Row {
        _ = app;
        const before = decode_request_text(a, before_text) orelse model.Request{ .id = "", .name = "", .method = .GET, .url = "" };
        const after = decode_request_text(a, after_text) orelse model.Request{ .id = "", .name = "", .method = .GET, .url = "" };
        return request_diff_mod.diff(a, &before, &after);
    }

    fn decode_request_text(a: std.mem.Allocator, text: []const u8) ?model.Request {
        if (text.len == 0) return null;
        const doc = @import("store/toml/reader.zig").parse(a, text) catch return null;
        return @import("store/codec.zig").decode_request(a, doc) catch null;
    }

    // Whether a request has edits not saved yet: its tab marked unsaved, or a kept draft.
    pub fn request_has_unsaved(app: *App, request_id: []const u8) bool {
        for (app.open_tabs[0..app.open_count]) |*t| if (t.kind == .request and std.mem.eql(u8, t.request_id(), request_id) and t.dirty) return true;
        return draft_store_mod.exists(app.sys, request_id);
    }

    // Whether a header, parameter or field name says it carries a credential (api_key,
    // Authorization, a session cookie, ...), the same test the export uses to blank values.
    pub fn credential_name(app: *App, name: []const u8) bool {
        _ = app;
        return @import("modules/collections/export/dover.zig").credential_name(name);
    }

    // A URL as it may be shown, its literal password and credential query values "(hidden)".
    pub fn shown_url(app: *App, a: std.mem.Allocator, url: []const u8) []const u8 {
        _ = app;
        return @import("modules/collections/export/dover.zig").shown_url(a, url);
    }

    // Put an older version of a request (its TOML text) into its tab as unsaved edits, for the
    // person to review and save, or discard. False when the text isn't a request.
    pub fn request_restore(app: *App, request_id: []const u8, text: []const u8) bool {
        if (!app.store_ok) return false;
        var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
        defer arena.deinit();
        const old = decode_request_text(arena.allocator(), text) orelse return false;
        const e = app.store.index.lookup(request_id) orelse return false;
        if (e.kind != .request) return false;
        const stored_text = std.Io.Dir.cwd().readFileAlloc(app.sys.io, e.path, arena.allocator(), .limited(4 << 20)) catch return false;
        const stored = decode_request_text(arena.allocator(), stored_text) orelse return false;
        var copy = old;
        copy.id = request_id;
        // Counted from the version stored now, so a save writes it over that.
        const base = draft_store_mod.request_hash(app.sys, stored);
        draft_store_mod.save_based(app.sys, request_id, copy, base, app.editors.branch());
        tabs.open(app, request_id);
        for (app.open_tabs[0..app.open_count]) |*t| if (t.kind == .request and std.mem.eql(u8, t.request_id(), request_id)) {
            t.dirty = true;
        };
        app.editors.invalidate();
        return true;
    }

    // The color the app draws an HTTP method in, for an add-on's own rows.
    pub fn method_color(app: *App, m: model.Method, th: *const zigui.Theme) zigui.Rgba {
        _ = app;
        return @import("core/theme/color_maps.zig").method_color(m, th);
    }

    // Switch to the branch last picked in the branch picker (an add-on that dealt with the
    // uncommitted changes first, as Stash & Switch does).
    pub fn branch_switch_picked(app: *App) void {
        branch_flow.switch_to(app, &app.branch_flow.target);
    }

    // Switch the active git workspace to `branch` (a branch the add-on was handed), then reload it.
    pub fn branch_switch(app: *App, branch: anytype) void {
        branch_flow.switch_to(app, branch);
    }

    // Whether git is at work on the workspace: a sync, a branch switch, or another git job.
    pub fn sync_busy(app: *App) bool {
        _ = app;
        return git_lock.held();
    }

    // Recent history of the active workspace repo as tab-separated lines
    // (hash, relative age, subject), newest first. Empty when not a git workspace.
    pub fn sync_log_text(app: *App, buf: []u8) []const u8 {
        if (app.sync_method != .git) return "";
        const e = app.registry.active_entry() orelse return "";
        return git.log_text(app.sys, e.path.slice(), buf);
    }

    pub fn sync_commit_diff(app: *App, hash: []const u8, buf: []u8) []const u8 {
        if (app.sync_method != .git) return "";
        const e = app.registry.active_entry() orelse return "";
        return git.commit_diff(app.sys, e.path.slice(), hash, buf);
    }

    pub fn sync_working_diff(app: *App, buf: []u8) []const u8 {
        if (app.sync_method != .git) return "";
        const e = app.registry.active_entry() orelse return "";
        return git.working_diff(app.sys, e.path.slice(), buf);
    }

    // The method of the request stored at a workspace path, as the working tree has it; null when
    // the file isn't there or isn't a request.
    pub fn sync_request_method(app: *App, path: []const u8) ?model.Method {
        if (app.sync_method != .git or !changes_mod.plain_path(path)) return null;
        const e = app.registry.active_entry() orelse return null;
        var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
        defer arena.deinit();
        var pbuf: [1024]u8 = undefined;
        const full = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ e.path.slice(), path }) catch return null;
        const text = std.Io.Dir.cwd().readFileAlloc(app.sys.io, full, arena.allocator(), .limited(1 << 16)) catch return null;
        const doc = @import("store/toml/reader.zig").parse(arena.allocator(), text) catch return null;
        const m = doc.root.get_string("method") orelse return null;
        return std.meta.stringToEnum(model.Method, m);
    }

    // A workspace file's text as the working tree has it, into `buf` (cut at its size); "" when
    // the file isn't there or the path isn't a plain workspace path.
    pub fn sync_working_text(app: *App, path: []const u8, buf: []u8) []const u8 {
        if (app.sync_method != .git or !changes_mod.plain_path(path)) return "";
        const e = app.registry.active_entry() orelse return "";
        var pbuf: [1024]u8 = undefined;
        const full = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ e.path.slice(), path }) catch return "";
        var file = std.Io.Dir.cwd().openFile(app.sys.io, full, .{}) catch return "";
        defer file.close(app.sys.io);
        var reader = file.reader(app.sys.io, &.{});
        const n = reader.interface.readSliceShort(buf) catch return "";
        return buf[0..n];
    }

    pub fn sync_entity_name(app: *App, path: []const u8, buf: []u8) []const u8 {
        if (app.sync_method != .git) return "";
        const e = app.registry.active_entry() orelse return "";
        return git.entity_name(app.sys, e.path.slice(), path, buf);
    }

    // Flip between the dark (Dover Dark) and light (Mist) themes at runtime, preserving
    // the bundled UI font (a resolved spec carries no font_family).
    pub fn toggle_theme(app: *App) void {
        const now_light = std.mem.eql(u8, app.theme_id, theme.light_id);
        app.theme_id = if (now_light) theme.default_id else theme.light_id;
        var th = theme.resolve(app.theme_id);
        th.font_family = fonts.ui;
        zigui.set_theme(th);
        app.save_settings();
    }

    pub fn set_theme_id(app: *App, id: []const u8) void {
        app.theme_id = id;
        app.apply_theme();
        app.save_settings();
    }

    fn apply_theme(app: *App) void {
        const dark = zigui.system_dark();
        app.applied_dark = dark;
        var th = theme.resolve(theme.effective_id(app.theme_id, dark));
        th.font_family = fonts.ui;
        zigui.set_theme(th);
    }

    // The automatic theme follows the system: a mode switch (Control Center, a schedule)
    // repaints, and this swaps the theme on that frame.
    fn follow_system_theme(app: *App) void {
        if (!std.mem.eql(u8, app.theme_id, theme.system_id)) return;
        const dark = zigui.system_dark() orelse return;
        if (app.applied_dark) |was| if (was == dark) return;
        app.apply_theme();
    }

    // Apply the current idle-poll config to the runtime (startup + on change).
    pub fn apply_idle_poll(app: *App) void {
        zigui.set_idle_poll(app.idle_poll_enabled, app.idle_poll_ms);
    }

    pub fn toggle_idle_poll(app: *App) void {
        app.idle_poll_enabled = !app.idle_poll_enabled;
        app.apply_idle_poll();
        app.save_settings();
        app.toast(if (app.idle_poll_enabled) "Idle polling on" else "Idle polling off", .default);
    }

    pub fn toggle_cpu_normalized(app: *App) void {
        app.settings.cpu_normalized = !app.settings.cpu_normalized;
        app.save_settings();
        app.toast(if (app.settings.cpu_normalized) "CPU shown across all cores" else "CPU shown per core", .default);
    }

    // What a quit writes before the process ends: the unsaved edits in the editors (a draft, or an
    // edited saved tab's working copy), the open-tab session (so a relaunch reopens where you left
    // off), and settings (the sidebar width resizes too often to save per drag tick).
    // Once per process: a Restart to Update flushes before it exits, and the exit's own quit
    // path then finds nothing left to do.
    pub fn flush_for_quit(app: *App) void {
        if (app.quit_flushed) return;
        app.quit_flushed = true;
        scope_auth.commit(app);
        tabs.flush_editors(app);
        tabs.session_save(app);
        app.save_settings();
        dvex_dialog_widget.forget(&app.dvex_dialog, app.sys.gpa); // an open file's values and its passphrase
    }

    // Persist the current app settings to config/settings.toml. Best-effort:
    // settings never block the app, so a failed write is silently ignored.
    pub fn save_settings(app: *App) void {
        settings_store.save(app.sys, .{
            .theme_id = app.theme_id,
            .idle_poll_enabled = app.idle_poll_enabled,
            .idle_poll_ms = app.idle_poll_ms,
            .cpu_normalized = app.settings.cpu_normalized,
            .sidebar_w = @intFromFloat(@round(app.sidebar_w)),
            .word_wrap = app.settings.word_wrap,
            .json_comments = app.settings.json_comments,
            .follow_redirects = app.settings.follow_redirects,
            .max_redirects = app.settings.max_redirects,
            .request_timeout_ms = app.settings.request_timeout_ms,
            .ssl_verify = app.settings.ssl_verify,
            .send_cookies = app.settings.send_cookies,
            .keep_responses = app.settings.keep_responses,
            .watch_values = app.settings.watch_values,
            .scripts_enabled = app.settings.scripts_enabled,
            .scripts_timeout_ms = app.settings.scripts_timeout_ms,
            .scripts_halt_on_error = app.settings.scripts_halt_on_error,
            .pane_list_w = app.settings.pane_list_w,
            .pane_editor_pct = app.settings.pane_editor_pct,
            .pane_list_open = app.settings.pane_list_open,
            .pane_editor_open = app.settings.pane_editor_open,
            .pane_response_open = app.settings.pane_response_open,
            .update_auto_check = app.update.auto,
            .update_auto_download = app.update.auto_download,
            .update_channel = app.update.channel,
            .keymap = app.keymap,
        });
    }

    pub fn net_toggle_follow(app: *App) void {
        app.settings.follow_redirects = !app.settings.follow_redirects;
        app.save_settings();
    }
    pub fn net_toggle_ssl(app: *App) void {
        app.settings.ssl_verify = !app.settings.ssl_verify;
        app.save_settings();
    }
    pub fn net_toggle_cookies(app: *App) void {
        app.settings.send_cookies = !app.settings.send_cookies;
        app.save_settings();
    }
    pub fn net_redirects_inc(app: *App) void {
        app.settings.max_redirects = @min(50, app.settings.max_redirects + 1);
        app.save_settings();
    }
    pub fn net_redirects_dec(app: *App) void {
        app.settings.max_redirects -|= 1;
        app.save_settings();
    }
    pub const net_timeout_max_ms: u32 = 300000;
    pub fn net_timeout_inc(app: *App) void {
        app.net_timeout_up();
        app.save_settings();
    }
    pub fn net_timeout_dec(app: *App) void {
        app.net_timeout_down();
        app.save_settings();
    }
    // A step without the save, for a stepper that saves once its press is over.
    pub fn net_timeout_up(app: *App) void {
        app.settings.request_timeout_ms = @min(net_timeout_max_ms, app.settings.request_timeout_ms + 5000);
    }
    pub fn net_timeout_down(app: *App) void {
        app.settings.request_timeout_ms -|= 5000;
    }

    pub fn scripts_toggle_enabled(app: *App) void {
        app.settings.scripts_enabled = !app.settings.scripts_enabled;
        app.save_settings();
    }
    pub fn scripts_toggle_halt(app: *App) void {
        app.settings.scripts_halt_on_error = !app.settings.scripts_halt_on_error;
        app.save_settings();
    }
    pub fn scripts_timeout_inc(app: *App) void {
        app.settings.scripts_timeout_ms = @min(30000, app.settings.scripts_timeout_ms + 500);
        app.save_settings();
    }
    pub fn scripts_timeout_dec(app: *App) void {
        app.settings.scripts_timeout_ms = @max(100, app.settings.scripts_timeout_ms -| 500);
        app.save_settings();
    }

    pub fn reorder_id(app: *const App) []const u8 {
        return app.reorder_buf[0..app.reorder_len];
    }
    pub fn set_reorder(app: *App, id: []const u8) void {
        app.reorder_len = @min(id.len, app.reorder_buf.len);
        @memcpy(app.reorder_buf[0..app.reorder_len], id[0..app.reorder_len]);
    }

    pub fn close_menu(app: *App) void {
        app.menu = .none;
    }

    // Open a web address in the browser: a phone's, or the computer's default one.
    pub fn open_url(app: *App, url: []const u8) void {
        std.debug.assert(url.len > 0);
        const mobile = comptime builtin.abi.isAndroid() or builtin.os.tag == .ios;
        if (mobile) zigui.napi.links.open_url(url) else browser.open_url(app.sys, url);
    }

    // Write the active tab's HTML response to a cache file and open it in the system browser.
    pub fn open_response_in_browser(app: *App) void {
        if (app.active_tab >= app.open_count) return;
        const resp = app.open_tabs[app.active_tab].response orelse return;
        browser.open_html(app.sys, resp.body_text, resp.url);
    }

    // The palette or a menu that filters as you type reads the keys itself: a field in the body
    // still focused would keep them. Desktop only, as a phone's sheets have fields of their own.
    pub fn keyboard_taken(app: *const App) bool {
        if (comptime is_phone) return false;
        return app.palette.open or app.menu == .workspace or app.menu == .branches or app.menu == .tabs;
    }

    // Any dropdown, context menu, or modal is up (something is drawn over the body).
    pub fn overlay_active(app: *const App) bool {
        return app.menu_open() or app.dialog_open();
    }

    fn dialog_open(app: *const App) bool {
        return app.palette.open or app.save_dialog.open or app.save_example_dialog.open or app.share_image.open or
            watch_sheet.is_open() or watch_modal.is_open() or
            app.import_dialog.open or app.import_values.open or app.settings.open or app.cookies_manager.open or
            app.history_view.open or app.env_manager.open or app.confirm.open or app.crud.rename_open or
            app.tab_close.open or app.variant_picker.open or app.client_certs.open or app.alert.open or
            app.file_prompt.open or app.branch_flow.ask_open or app.branch_flow.create_open or
            app.branch_flow.unsaved_open or app.branch_flow.unclean_open or app.remote_add.open or
            app.clone_dialog.open or app.legacy.step != .closed or app.variant_dialog.open or app.code_snippet.open or
            app.export_dialog.open or app.dvex_dialog.open or switcher_mod.wait_shown() or
            // The fragments editor as a dialog (as a page it is the body itself).
            (app.fragments_editor.open and !app.fragments_editor.as_page);
    }

    // A dialog covers the body. A right or middle press goes past a box that takes only left ones,
    // so what lies under a dialog asks before it acts on one.
    pub fn dialog_covers(app: *App) bool {
        const addons = @hasDecl(addon_mod, "dialog_open") and addon_mod.dialog_open(app);
        return app.dialog_open() or addons;
    }

    pub fn menu_open(app: *const App) bool {
        return std.meta.activeTag(app.menu) != .none;
    }

    // The text is copied (and truncated) into the slot's App-owned buffer, so callers may pass
    // transient or heap-allocated strings. Reuses the first free slot.
    pub fn toast(app: *App, text: []const u8, variant: zigui.ToastVariant) void {
        for (&app.toasts, 0..) |*s, i| {
            if (!s.active) return app.toast_into(i, text, variant);
        }
        app.toast_into(0, text, variant);
    }

    // A toast with an action at its right edge ("Undo"); `label` is a static literal and `ctx`
    // must outlive the toast.
    pub fn toast_action(app: *App, text: []const u8, variant: zigui.ToastVariant, label: []const u8, on_action: zigui.ClickFn, ctx: *anyopaque) void {
        var i: usize = 0;
        while (i < app.toasts.len and app.toasts[i].active) : (i += 1) {}
        if (i == app.toasts.len) i = 0;
        app.toast_into(i, text, variant);
        app.toasts[i].action = label;
        app.toasts[i].on_action = on_action;
        app.toasts[i].action_ctx = ctx;
    }

    fn toast_into(app: *App, i: usize, text: []const u8, variant: zigui.ToastVariant) void {
        std.debug.assert(i < app.toasts.len);
        const kept = fit_toast(&app.toast_bufs[i], text);
        std.debug.assert(kept.ptr == &app.toast_bufs[i]);
        app.toast_seq +%= 1;
        app.toasts[i] = .{ .active = true, .text = kept, .variant = variant, .seq = app.toast_seq };
    }
};

const ELLIPSIS = "\u{2026}";

// Copies text into dst, or, when it doesn't fit, as much as ends on a word break followed
// by an ellipsis. A wide toast shows the whole buffer: a bare byte cut reads as a sentence
// stopping mid-word, and one inside a multi-byte char draws a replacement glyph.
fn fit_toast(dst: []u8, text: []const u8) []const u8 {
    std.debug.assert(dst.len > ELLIPSIS.len);
    if (text.len <= dst.len) {
        @memcpy(dst[0..text.len], text);
        return dst[0..text.len];
    }
    var cut = dst.len - ELLIPSIS.len;
    while (cut > 0 and text[cut] & 0xC0 == 0x80) cut -= 1; // never split a codepoint
    // Prefer the last space, unless it would throw away more than half of what fits.
    if (std.mem.lastIndexOfScalar(u8, text[0..cut], ' ')) |sp| {
        if (sp > cut / 2) cut = sp;
    }
    while (cut > 0 and text[cut - 1] == ' ') cut -= 1;
    std.debug.assert(cut + ELLIPSIS.len <= dst.len);
    @memcpy(dst[0..cut], text[0..cut]);
    @memcpy(dst[cut..][0..ELLIPSIS.len], ELLIPSIS);
    const out = dst[0 .. cut + ELLIPSIS.len];
    std.debug.assert(std.mem.endsWith(u8, out, ELLIPSIS));
    return out;
}

fn body_split(f: *Frame, app: *App) *Node {
    if (app.sidebar_collapsed) return main_panel.view(f, app);
    return zigui.row(.{ .grow = 1 }, &.{
        sidebar_frame.view(f, app),
        zigui.resize_handle(.{ .on_drag = zigui.on_drag(App, resize_sidebar) }),
        main_panel.view(f, app),
    });
}

// The sidebar sits at the window's left edge, so the drag cursor x is its new width.
fn resize_sidebar(app: *App, x: f32, _: f32) void {
    app.sidebar_w = std.math.clamp(x, SIDEBAR_MIN, SIDEBAR_MAX);
}

test "toast copies transient text into App-owned storage" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};

    const msg = try std.fmt.allocPrint(gpa, "Imported {d} variables in {d} environment(s)", .{ 7, 2 });
    app.toast(msg, .success);
    gpa.free(msg); // caller frees immediately; the slot must not care

    try std.testing.expect(app.toasts[0].active);
    try std.testing.expectEqualStrings("Imported 7 variables in 2 environment(s)", app.toasts[0].text);
    try std.testing.expectEqual(@intFromPtr(&app.toast_bufs[0]), @intFromPtr(app.toasts[0].text.ptr));

    // Overlong text truncates instead of overflowing the slot buffer.
    const long_arr: [300]u8 = @splat('x');
    const long: []const u8 = &long_arr;
    app.toast(long, .destructive);
    try std.testing.expectEqual(app.toast_bufs[1].len, app.toasts[1].text.len);
    try std.testing.expect(std.mem.endsWith(u8, app.toasts[1].text, ELLIPSIS));
}

test "an overlong toast is cut at a word break and ends with an ellipsis" {
    var buf: [160]u8 = undefined;
    const text = comptime repeat("Camera access is off. ", 10);
    const out = fit_toast(&buf, text);
    try std.testing.expect(out.len <= buf.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expect(std.mem.endsWith(u8, out, "off." ++ ELLIPSIS));
    try std.testing.expect(std.mem.startsWith(u8, text, out[0 .. out.len - ELLIPSIS.len]));
}

fn repeat(comptime s: []const u8, comptime n: usize) []const u8 {
    std.debug.assert(s.len > 0);
    var out: []const u8 = "";
    for (0..n) |_| out = out ++ s;
    std.debug.assert(out.len == s.len * n);
    return out;
}

test "a toast cut landing inside a multi-byte char backs off to its start" {
    var buf: [160]u8 = undefined;
    // 2 bytes each, so byte 157 is the second half of one.
    const text = comptime repeat("\u{e9}", 100);
    const out = fit_toast(&buf, text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expectEqual(@as(usize, 156 + ELLIPSIS.len), out.len);
    const short = fit_toast(&buf, "\u{e9}t\u{e9}");
    try std.testing.expectEqualStrings("\u{e9}t\u{e9}", short);
}

test "a refused workspace names a full list only when that is why" {
    const gpa = std.testing.allocator;
    const app = try gpa.create(App);
    defer gpa.destroy(app);
    app.* = .{};
    var reg: workspace_registry.Registry = .{};
    app.registry = &reg;
    try std.testing.expect(app.workspace_full_reason("ws_new") == null); // room left
    var id_buf: [16]u8 = undefined;
    for (0..workspace_registry.MAX) |i| {
        const id = if (i == 0) "ws_here" else try std.fmt.bufPrint(&id_buf, "ws_{d}", .{i});
        reg.add(id, "Here", "/tmp/here");
    }
    try std.testing.expectEqual(workspace_registry.MAX, reg.len);
    const reason = app.workspace_full_reason("ws_new").?;
    try std.testing.expectEqualStrings(switcher_mod.FULL_MSG, reason);
    try std.testing.expect(app.workspace_full_reason("ws_here") == null); // already in the list
}
