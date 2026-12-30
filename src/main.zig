const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const addon = @import("addon");

const App = @import("app.zig").App;
const Editors = @import("modules/request/Editors.zig");
const ta = zigui.kit.textarea;
const theme = @import("core/theme/theme.zig");
const seed = @import("seed.zig");
const removal = @import("modules/workspaces/removal.zig");
const git_probe = @import("modules/request/git_probe.zig");
const top_bar = @import("core/shell/top_bar.zig");
const overlay = @import("core/shell/overlay.zig");
const fonts = @import("core/theme/fonts.zig");
const hud = @import("core/shell/hud.zig");
const build_options = @import("build_options");
const Sys = @import("platform/sys.zig").Sys;
const paths = @import("platform/paths.zig");
const dir_move = @import("platform/dir_move.zig");
const dir_move_addon = @import("platform/dir_move_addon.zig");
const settings_store = @import("store/settings_store.zig");
const pins_store = @import("store/pins_store.zig");
const fragment_store = @import("store/fragment_store.zig");
const history_store = @import("store/history_store.zig");
const parked = @import("modules/tabs/parked.zig");
const response_store = @import("store/response_store.zig");
const kept_responses = @import("modules/response/kept.zig");
const watch = @import("modules/response/watch.zig");
const Store = @import("store/Store.zig");
const VarStore = @import("store/VarStore.zig");
const vars_recovery = @import("store/vars_recovery.zig");
const variant_lock_store = @import("store/variant_lock_store.zig");
const keychain = @import("platform/keychain.zig");
const seed_fixture = @import("store/seed_fixture.zig");
const workspace_registry = @import("store/workspace_registry.zig");
const ids = @import("store/ids.zig");
const git = @import("modules/sync/git.zig");
const model = @import("model/root.zig");
const tabs = @import("modules/tabs/tabs.zig");
const net_http = @import("net/http/http.zig");
const script_run = @import("engine/script_run.zig");
const logo = @import("core/logo.zig");
const environments = @import("modules/environments/environments.zig");
const update_ui = @import("modules/update/ui.zig");
const legacy = @import("modules/legacy/legacy.zig");
const first_launch = @import("platform/first_launch.zig");
const update_apply = @import("modules/update/apply.zig");
const log_file = @import("platform/log_file.zig");
const app_version = @import("core/version_label.zig").label(build_options.version, build_options.build);

// std.log goes to stderr and to the log file in the data folder.
pub const std_options: std.Options = .{ .logFn = log_file.log };
pub const panic = std.debug.FullPanic(on_panic);

fn on_panic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    log_file.flush_if_free();
    std.debug.defaultPanic(msg, first_trace_addr);
}

const SIDEBAR_MIN: f32 = 180;
const SIDEBAR_MAX: f32 = 480;

// The request-editor buffer pool: about 2 MB of textarea state, touched only as rows are used.
// An `undefined` module-level var lands in `.bss`, so it costs runtime memory, not binary size.
// App borrows it by pointer.
pub var editor_pool: Editors = undefined;

// Bundled fonts, embedded subsetted (Latin, Greek, Cyrillic, UI symbols; full sources in
// assets/font/). Inter for the UI (it has the Cmd/Option glyphs the key hints need, unlike
// Geist), Geist Mono for code and URLs. Every platform font stack (DirectWrite, CoreText,
// fontconfig) registers by file path, so the bytes are written to the data dir at startup.
pub const UI_FONT = fonts.ui;
pub const MONO_FONT = fonts.mono;
const BundledFont = struct { file: []const u8, bytes: []const u8 };
const bundled_fonts = [_]BundledFont{
    .{ .file = "Inter-Regular.ttf", .bytes = @embedFile("font_inter_regular") },
    .{ .file = "Inter-SemiBold.ttf", .bytes = @embedFile("font_inter_semibold") },
    .{ .file = "GeistMono-Regular.ttf", .bytes = @embedFile("font_geistmono_regular") },
    .{ .file = "GeistMono-SemiBold.ttf", .bytes = @embedFile("font_geistmono_semibold") },
};

// Boot-time resources the app state points into: they must outlive the render
// loop. Every entry keeps one container-scoped, as the registry alone is tens of KB;
// desktop main() frees it on return (App.run blocks until quit), Android and iOS
// never free it (App.run hands the loop to the framework).
pub const Session = struct {
    registry: workspace_registry.Registry = undefined,
    store: ?Store = null,
    vars: ?VarStore = null,
    data_dir: ?[]const u8 = null,

    pub fn deinit(self: *Session, sys: Sys) void {
        if (self.store) |*s| s.deinit();
        if (self.vars) |*v| v.deinit();
        if (self.data_dir) |d| sys.gpa.free(d);
    }
};

var desktop_session: Session = .{};

// The pool is .bss `undefined`, so its tab-tracking fields are garbage until set here: the
// first ensure() must neither flush a garbage draft nor read an out-of-bounds loaded_id.
pub fn reset_editor_pool() void {
    // The editors' buffers and line tables start empty and are allocated as text arrives.
    const empty: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } };
    editor_pool.gpa = std.heap.smp_allocator;
    editor_pool.body_hl = .{ .lang = .json };
    editor_pool.gqlvars_hl = .{ .lang = .json };
    editor_pool.pre_hl = .{ .lang = .js };
    editor_pool.post_hl = .{ .lang = .js };
    editor_pool.msg_hl = .{ .lang = .js };
    editor_pool.resp_hl = .{ .lang = .json };
    editor_pool.limit_shown = false;
    inline for (.{ "body", "pre", "post", "msg", "gqlvars", "resp" }) |name| {
        @field(editor_pool, name ++ "_buf") = &.{};
        @field(editor_pool, name) = empty;
    }
    // Owned storage starts out as none: the pool is undefined, and a null or an empty list read
    // out of it is not one until it is written.
    editor_pool.rest_arena = null;
    editor_pool.ring_len = 0;
    editor_pool.ring_built_len = 0;
    editor_pool.reveal_set = Editors.NO_TABLE;
    editor_pool.reveal_set_built = Editors.NO_TABLE;
    editor_pool.join_failed = false;
    inline for (.{ "params", "header", "form", "uploads", "assert" }) |name| {
        @field(editor_pool, name ++ "_long") = .empty;
        @field(editor_pool, name ++ "_set").count = 0;
        @field(editor_pool, name ++ "_set").hidden = 0;
        @field(editor_pool, name ++ "_set").rest = &.{};
        @field(editor_pool, name ++ "_set").rest_lost = false;
    }
    editor_pool.loaded_id_len = 0;
    editor_pool.loaded_draft = false;
    editor_pool.loaded_dirty = false;
    editor_pool.loaded_overflow = false;
    editor_pool.loaded_absent = false;
    editor_pool.loaded_stale = false;
    editor_pool.stale_base = null;
    editor_pool.loaded_base = 0;
    editor_pool.branch_len = 0;
    editor_pool.last_flush_hash = 0;
    editor_pool.resp_image = null;
    editor_pool.loaded_resp = null;
    editor_pool.resp_form = 0;
    editor_pool.resp_rev = 0;
    Editors.clear_kv(&editor_pool.path_vars.set);
    Editors.clear_kv(&editor_pool.path_vars.next);
    editor_pool.path_vars.stash_len = 0;
    editor_pool.path_vars.url_hash = 0;
    editor_pool.path_vars.emitted = &.{}; // freed before each save's output is kept
}

// The log file under <data>/logs. Before it opens, lines wait in memory; when it can't, the
// app logs to stderr only.
pub fn open_log(sys: Sys) void {
    log_file.set_offset(zigui.napi.time.local(std.Io.Clock.real.now(sys.io).toSeconds()).offset_s);
    if (comptime builtin.mode == .debug) if (sys.env.getAlloc(sys.gpa, "DOVER_LOG_MAX_BYTES")) |v| {
        defer sys.gpa.free(v);
        if (std.fmt.parseInt(u64, v, 10)) |n| log_file.set_max_bytes(n) else |_| {}
    } else |_| {};
    const dir = paths.file(sys, .data, log_file.DIR_NAME) catch |e| {
        std.log.warn("log file: data folder: {s}; logging to stderr only", .{@errorName(e)});
        return;
    };
    defer sys.gpa.free(dir);
    if (!log_file.open(dir)) std.log.warn("log file: can't open it; logging to stderr only", .{});
}

// Everything between a fresh App and the first frame: settings, the active workspace and
// its variables, the last session's tabs. Fills `state` and the caller-owned `s`, whose
// resources the state points into.
// Nothing here fails the boot: every step degrades to a logged warning.
pub fn setup(sys: Sys, state: *App, s: *Session) void {
    for (seed.initial_expanded) |id| state.collections.toggle(id);
    response_store.init_wiping(sys.gpa); // before any send's worker asks for it
    kept_responses.init(sys);
    watch.init(sys);

    // Register custom themes (drop-in .zon under <config>/themes/) before settings load, so a
    // persisted custom theme_id canonicalizes to it instead of falling back to the default.
    theme.load_custom(sys);
    // Before resolving the theme, which reads theme_id. A missing file yields defaults.
    const saved = settings_store.load(sys);
    state.theme_id = saved.theme_id;
    state.keymap = saved.keymap;
    state.idle_poll_enabled = saved.idle_poll_enabled;
    state.idle_poll_ms = saved.idle_poll_ms;
    state.settings.cpu_normalized = saved.cpu_normalized;
    state.sidebar_w = std.math.clamp(@as(f32, @floatFromInt(saved.sidebar_w)), SIDEBAR_MIN, SIDEBAR_MAX);
    state.settings.word_wrap = saved.word_wrap;
    state.settings.json_comments = saved.json_comments;
    state.settings.follow_redirects = saved.follow_redirects;
    state.settings.max_redirects = saved.max_redirects;
    state.settings.request_timeout_ms = saved.request_timeout_ms;
    state.settings.ssl_verify = saved.ssl_verify;
    state.settings.send_cookies = saved.send_cookies;
    state.settings.keep_responses = saved.keep_responses;
    state.settings.watch_values = saved.watch_values;
    state.settings.scripts_enabled = saved.scripts_enabled;
    state.settings.scripts_timeout_ms = saved.scripts_timeout_ms;
    state.settings.scripts_halt_on_error = saved.scripts_halt_on_error;
    state.settings.pane_list_w = saved.pane_list_w;
    state.settings.pane_editor_pct = saved.pane_editor_pct;
    state.settings.pane_list_open = saved.pane_list_open;
    state.settings.pane_editor_open = saved.pane_editor_open;
    state.settings.pane_response_open = saved.pane_response_open;
    state.update.auto = saved.update_auto_check;
    state.update.auto_download = saved.update_auto_download;
    state.update.channel = saved.update_channel;
    state.pins = pins_store.load(sys);
    history_store.load(sys, &state.history);

    // On first run the seed is written as the "personal" workspace under the data dir's repo.
    // If opening fails, the app falls back to the compiled seed.
    workspace_registry.load(sys, &s.registry);
    state.registry = &s.registry;
    state.boot_warning = setup_registry(sys, &s.registry) orelse "";

    s.store = if (s.registry.active_entry()) |e|
        (Store.open(sys, e.path.slice()) catch |err| blk: {
            // Degrade to the compiled seed, but never silently: read-only mode
            // without a reason is undiagnosable.
            std.log.err("store: open workspace '{s}': {s}", .{ e.id.slice(), @errorName(err) });
            if (state.boot_warning.len == 0)
                state.boot_warning = "Couldn't open the workspace; changes won't be saved.";
            break :blk null;
        })
    else
        null;
    if (s.store) |*st| {
        fragment_store.sweep_temps(sys, st.root);
        state.store = st;
        state.workspace = st.workspace;
        state.store_ok = true;
        if (s.registry.active_entry()) |e| {
            state.workspace_name = e.name.slice();
            state.sync_method = git.detect(sys, e.path.slice());
            if (state.sync_method == .git) state.sync.status = git.status(sys, e.path.slice());
        }
        if (st.skipped > 0 and state.boot_warning.len == 0)
            state.boot_warning = "Some workspace files couldn't be read and were skipped (see the log).";
    } else {
        // Reads find nothing; store_ok stays false, which refuses the writes.
        if (s.registry.active_entry()) |e| {
            state.workspace_name = e.name.slice();
            s.store = .unopened(sys, e.path.slice(), e.id.slice(), e.name.slice());
        } else s.store = .unopened(sys, "", "", state.workspace_name);
        state.store = &s.store.?;
        state.workspace = state.store.workspace;
    }

    // The variable store's key comes from the OS keychain. A failed open (no keychain, corrupt
    // file) degrades to vars-off, not a crash.
    s.data_dir = paths.dir(sys, .data) catch |err| blk: {
        std.log.err("data dir: {s}", .{@errorName(err)});
        break :blk null;
    };
    if (s.data_dir) |d| state.set_data_dir(d);
    state.file_consent.load(sys.gpa, sys.io, s.data_dir orelse "");
    // After the data dir is known: the addon reads its state from there during install.
    addon.install(state);
    // Once a run, so a shared log says which build wrote it.
    // Android builds for the linux os tag; its abi is what tells the two apart.
    const os_name = if (builtin.abi.isAndroid()) "android" else @tagName(builtin.os.tag);
    std.log.info("Dover {s}, {s} edition, {s} {t}", .{ app_version, addon.edition(state), os_name, builtin.cpu.arch });
    // After install: a purge tells the addon about workspaces that are gone.
    removal.purge(state);
    var vars_locked = false; // opened as a placeholder (sealed under a key held elsewhere)
    s.vars = if (s.data_dir) |d| blk: {
        const e = s.registry.active_entry() orelse break :blk null;
        break :blk VarStore.open(sys, d, e.id.slice(), .{ .system = {} }) catch |err| {
            // The file may be sealed under a key held elsewhere; keep a placeholder so a later reopen
            // with that key can unlock it. A genuine keychain/store failure leaves vars off.
            vars_locked = true;
            state.note_vars_failure(e.id.slice(), err);
            if (state.vars_problem == .none) {
                std.log.info("varstore: '{s}' is sealed under a key held elsewhere; it opens once that key arrives", .{e.id.slice()});
            } else std.log.err("varstore: open '{s}': {s}", .{ e.id.slice(), @errorName(err) });
            if (state.boot_warning.len == 0)
                state.boot_warning = vars_recovery.warning(state.vars_problem);
            break :blk VarStore.open_empty(sys, d, e.id.slice()) catch null;
        };
    } else null;
    if (s.vars) |*v| {
        state.var_store = v;
        state.vars_ok = !vars_locked;
        state.vars_present = true;
        // The demo seed's requests use {{BASE_URL}}; give the seeded store environments
        // that define it so the collection works out of the box (seed/dev builds only).
        // Not into a locked store: that is an empty placeholder, and saving it would seal
        // over the workspace's real (shared) variables with a key that cannot open them.
        // Nor into a synced one: its variables come from the sync, and seeds there read as edits.
        if (build_options.seed and !vars_locked and !synced_here(state, s.registry.active_entry())) seed_environments(v);
        // Sealed under a key an add-on keeps on this device: opened now, with no wait for a sync.
        if (vars_locked) if (s.registry.active_entry()) |e| {
            _ = state.open_kept_vars(e.id.slice());
        };
    }
    state.note_vars_start();
    environments.sync_name(state); // "No Environment" when vars are unavailable, not the stale default

    // Whether the open workspace's git history came from elsewhere, asked off the UI thread now
    // so the first send finds an answer.
    if (state.store_ok) git_probe.warm(state);

    // Remembered send-time variant picks for the active workspace.
    state.variant_locks = variant_lock_store.Locks.init(sys);
    if (s.registry.active_entry()) |e| state.variant_locks.load(e.id.slice());

    // Reopen the last session's tabs; on first run (no session yet) seed the demo
    // tabs, but only for the seed workspace.
    if (!tabs.restore_session(state)) {
        if (s.registry.active_entry() != null and seed.is_demo(state.workspace)) tabs.seed_demo(state);
    }
}

// Warm the shared subsystems that render + sending depend on. Must run after
// App.init (the text system has to be up to register fonts).
pub fn warm_runtime(sys: Sys, state: *App) void {
    register_bundled_fonts(sys);
    // No coding ligatures: the mono editor is a fixed column grid, and REST
    // clients ship ligatures off anyway.
    zigui.set_ligatures(false);
    state.apply_idle_poll();

    // Shared network Io (warm blocking-syscall helper pool, reused across requests) + warm the
    // TLS trust store off the request path. Both best-effort; a racing send waits on the guard.
    net_http.init_io(sys.gpa);
    if (std.Thread.spawn(.{}, net_http.warm_ca, .{sys.gpa})) |t| t.detach() else |_| {}
    // Warm the script engine here (main thread: the engine is single-threaded and every send
    // drives it from the main thread), so the first scripted request pays no register_std warmup.
    script_run.warm(sys.gpa);
    logo.init(sys.gpa); // decode the brand mark PNGs once
}

// `Init.Minimal` hands us the real process environment (for XDG/HOME path
// resolution) without std spinning up its full threaded Io. Filesystem work
// uses the zero-cost global blocking Io, so no signal handlers or worker
// threads run alongside zigui's event loop.
pub fn main(init: std.process.Init.Minimal) !void {
    const sys = Sys{
        .gpa = std.heap.smp_allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = init.environ,
    };

    // Before any window, GPU or keychain work: the apply step of an update runs here and exits,
    // and a new build that keeps failing to start is rolled back to the one before it.
    if (update_apply.main_hook(sys, init.args)) |code| std.process.exit(code);
    if (update_apply.boot(sys) == .exit) return;

    // Before anything opens a folder: a pre-2.0 install's files move to the app-id folders.
    dir_move.run(sys, dir_move_addon.extra);
    open_log(sys);
    defer log_file.flush();

    var state: App = .{};
    state.editors = &editor_pool;
    reset_editor_pool();
    state.sys = sys;

    defer desktop_session.deinit(sys);
    defer state.variant_locks.deinit();
    defer state.file_consent.deinit(sys.gpa);
    defer parked.free_all(sys.gpa); // responses of workspaces switched away from
    setup(sys, &state, &desktop_session);
    update_ui.init(&state);
    // A quit on macOS (Cmd+Q, the close button) ends inside AppKit's terminate:, which calls
    // exit() without returning from app.run; exit still runs atexit handlers.
    if (comptime builtin.os.tag == .macos) {
        quitting = &state;
        _ = atexit(on_exit);
    }

    var app_theme = theme.resolve(theme.effective_id(state.theme_id, zigui.system_dark()));
    app_theme.font_family = UI_FONT;

    var app = try zigui.App.init(.{
        .title = "Dover",
        .app_id = build_options.app_id, // matches the .desktop file the packages install
        .size = .{ 1200, 800 },
        .min_size = .{ 900, 560 },
        .theme = app_theme,
        .feel = .flat,
        .titlebar_height = 44,
        .titlebar_in_fullscreen = true, // the band is the app's top bar
    });
    defer app.deinit();
    // Runs before app.deinit drains the background jobs, on an error from run too: a check in
    // flight has its socket shut instead of holding the quit until its timeout.
    defer update_ui.shutdown(&state);
    // Run from the disk image, Dover offers to move itself to Applications (and starts again
    // from there); run from Applications, it offers to eject the image.
    first_launch.schedule(sys);
    // Dover Legacy found here for the first time: its workspaces are offered once.
    legacy.at_start(&state);

    warm_runtime(sys, &state);

    const ran = app.run(&state, .{
        .body = App.view,
        .titlebar = top_bar.view,
        .overlay = overlay.view,
        .hud = hud.view,
    });
    // Also when the display server went away under the app (error.DisplayLost): the window is
    // gone but drafts and settings are still flushed, then the process exits non-zero.
    quit(&state);
    return ran;
}

var quitting: ?*App = null;
const QUIT_RUN_STOP_MS: u64 = 5_000;
extern "c" fn atexit(f: *const fn () callconv(.c) void) c_int;

fn on_exit() callconv(.c) void {
    if (quitting) |state| quit(state);
}

// A normal quit, by whichever path the platform ends the process: drafts, session and settings
// are flushed first, then a staged update is handed to the apply step. Each part runs once.
fn quit(state: *App) void {
    // A run's worker may be saving the variable store; the process ends only after it has.
    if (!state.stop_runs(QUIT_RUN_STOP_MS)) std.log.warn("a collection run was still running at quit", .{});
    state.flush_for_quit();
    update_ui.quit_healthy(state);
    update_ui.at_quit(state);
    log_file.flush();
}

// Write each embedded font into <data>/fonts once (re-written when the bundled
// size changes, e.g. after an app update) and register it by path. A write or
// registration failure degrades to the platform fallback family, never a crash.
fn register_bundled_fonts(sys: Sys) void {
    const dir = paths.dir(sys, .data) catch |e| {
        std.log.warn("fonts: data dir: {s}", .{@errorName(e)});
        return;
    };
    defer sys.gpa.free(dir);
    var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fonts_dir = std.fmt.bufPrint(&dirbuf, "{s}{c}fonts", .{ dir, std.fs.path.sep }) catch return;
    std.Io.Dir.cwd().createDirPath(sys.io, fonts_dir) catch {};
    for (bundled_fonts) |f| {
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&pbuf, "{s}{c}{s}", .{ fonts_dir, std.fs.path.sep, f.file }) catch continue;
        ensure_bytes(sys, path, f.bytes);
        if (!zigui.register_font_file(path)) std.log.warn("fonts: register {s} failed", .{f.file});
    }
}

fn ensure_bytes(sys: Sys, path: []const u8, bytes: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(sys.io, path, .{})) |st| {
        if (st.size == bytes.len) return;
    } else |_| {}
    cwd.writeFile(sys.io, .{ .sub_path = path, .data = bytes }) catch |e|
        std.log.warn("fonts: write {s}: {s}", .{ std.fs.path.basename(path), @errorName(e) });
}

// Populate the registry from the default repo (the data dir's workspaces/ folder):
// discover its workspaces, and on first run bootstrap the seed as "personal". The
// registry's own file (config/workspaces.toml) already loaded the persisted active
// workspace; this only makes sure at least one workspace exists and is active.
// Returns a static warning (surfaced as a first-frame toast) if bootstrap failed,
// else null.
fn setup_registry(sys: Sys, registry: *workspace_registry.Registry) ?[]const u8 {
    const repo = paths.file(sys, .data, "workspaces") catch |e| {
        std.log.err("workspaces dir: {s}", .{@errorName(e)});
        return "Couldn't set up the workspaces folder; changes may not persist.";
    };
    defer sys.gpa.free(repo);
    registry.repo.set(repo);
    workspace_registry.discover(sys, repo, registry);
    if (registry.len == 0) {
        const personal = std.fs.path.join(sys.gpa, &.{ repo, "personal" }) catch |e| {
            std.log.err("bootstrap path: {s}", .{@errorName(e)});
            return "First-run setup failed; no workspace could be created.";
        };
        defer sys.gpa.free(personal);
        // The demo seed is a dev fixture (-Dseed, default only in Debug), but every first run
        // needs a workspace, or nothing made in it could be saved. Without the seed it is an
        // empty one.
        var idbuf: [ids.MAX]u8 = undefined;
        // A fresh id either way: a fixed one would be the same workspace on every install, and
        // a sync would take one install's workspace for another's.
        const id = ids.new(sys.io, .workspace, &idbuf);
        var ws: model.Workspace = if (build_options.seed) seed.workspace else .{ .id = id, .name = workspace_registry.first_name };
        ws.id = id;
        seed_fixture.ensure(sys, personal, ws) catch |e| {
            std.log.err("bootstrap workspace: {s}", .{@errorName(e)});
            return "First-run setup failed; no workspace could be created.";
        };
        // Register it directly rather than re-discovering (which can race a
        // just-written folder), so the first workspace is always present.
        registry.add(ws.id, ws.name, personal);
    }
    if (registry.active_id.slice().len == 0 and registry.len > 0) registry.set_active(registry.entries[0].id.slice());
    workspace_registry.save(sys, registry);
    return null;
}

fn synced_here(state: *App, entry: anytype) bool {
    if (comptime !@hasDecl(addon, "workspace_fed")) return false;
    const e = entry orelse return false;
    const ws = e.id.slice();
    std.debug.assert(ws.len > 0);
    std.debug.assert(state.data_dir_len > 0);
    return addon.workspace_fed(state, ws);
}

// Demo environments for an empty store only, so a user's own edits are never overwritten.
// Best-effort: a failure leaves vars as they were.
fn seed_environments(vs: *VarStore) void {
    if (vs.environments.items.len != 0) return;
    // Each env defines every variable the seed requests reference, so none sends an
    // unresolved {{..}} in a header or body, which a server rejects.
    seed_env(vs, "Production", "red", "jsonplaceholder.typicode.com", true);
    seed_env(vs, "Staging", "orange", "staging.jsonplaceholder.typicode.com", false);
    seed_env(vs, "Local", "green", "localhost:3000", false);
}

fn seed_env(vs: *VarStore, name: []const u8, env_color: []const u8, base_url: []const u8, active: bool) void {
    const id = vs.add_environment(name, env_color) catch return;
    _ = vs.add_var(.environment, id, "", "BASE_URL", base_url, false) catch {};
    _ = vs.add_var(.environment, id, "", "TOKEN", "demo-token-7f3a9c2e", true) catch {};
    _ = vs.add_var(.environment, id, "", "POST_TITLE", "Hello from Dover", false) catch {};
    if (active) vs.set_active_environment(id) catch {};
}
