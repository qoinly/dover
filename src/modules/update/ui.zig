const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const Rgba = zigui.Rgba;
const App = @import("../../app.zig").App;
const state = @import("state.zig");
const Pill = state.Pill;
const browser = @import("../response/browser.zig");
const color_maps = @import("../../core/theme/color_maps.zig");
const footer = @import("../../core/shell/footer.zig");
const confirm_dialog = @import("../../core/widget/confirm_dialog.zig");
const modal = @import("../../core/widget/modal.zig");
const send = @import("../../net/send.zig");
const apply = @import("apply.zig");
const stage = @import("stage.zig");
const install = @import("install.zig");
const manifest = @import("manifest.zig");
const upgrade = @import("upgrade.zig");
const handoff = @import("handoff.zig");
const build_options = @import("build_options");

// The updater on screen, desktop only: the Settings > About block, the floating pill and the
// command palette entries. An offer downloads in the background and waits for Restart to Update
// or the next quit; where Dover can't replace itself, Download opens the download page.

pub const DOWNLOAD_URL = "https://usedover.app/download";
const desktop = !(builtin.abi.isAndroid() or builtin.os.tag == .ios);
// A new build counts as healthy once it has drawn its first frame and stayed up this long.
pub const HEALTHY_S: f64 = 10;
// How long Restart to Update waits for a stopped collection run to finish its writes.
const RUN_STOP_S: f64 = 10;

// Desktop main, after setup has read the settings.
pub fn init(app: *App) void {
    if (comptime !desktop) return;
    const st = &app.update;
    st.init(app.sys, st.auto, st.auto_download, st.channel);
    // A Community build that isn't upgrading has no one to hand a sign-in to: the upgrade was
    // cancelled, rolled back, or never finished.
    if (!build_options.addon and !st.upgrading()) handoff.drop(app.sys, app.data_dir());
    if (comptime state.pill_override_honoured) st.forced = forced_from_env(app);
    st.start_chores(app.sys.io, "");
}

// A quit that ends a build on probation which drew its first frame: it started fine.
pub fn quit_healthy(app: *App) void {
    if (comptime !desktop) return;
    app.update.quit_healthy(app.sys);
}

// The process is ending: a staged update is applied once it has gone, without a relaunch.
pub fn at_quit(app: *App) void {
    if (comptime !desktop) return;
    const st = &app.update;
    if (!st.ready or st.handed_off) return;
    var buf: [install.MAX_PATH + 80]u8 = undefined;
    const dir = st.stage_dir(&buf) orelse return;
    st.handed_off = apply.spawn(app.sys, dir, false);
}

// DOVER_UPDATE_PILL=<state> pins the pill to a state, for screenshots of states that are hard to
// reach by hand (downloading, ready). Debug builds only, like DOVER_UPDATE_TEST_PUBKEY.
fn forced_from_env(app: *App) ?Pill {
    const v = app.sys.env.getAlloc(app.sys.gpa, "DOVER_UPDATE_PILL") catch return null;
    defer app.sys.gpa.free(v);
    const p = std.meta.stringToEnum(Pill, v) orelse return null;
    return if (p == .hidden) null else p;
}

// Every frame: land a finished check, and start one that's due or schedule a single redraw for
// when it will be. An idle window draws nothing until then.
pub fn tick(app: *App, f: *Frame) void {
    if (comptime !desktop) return;
    const st = &app.update;
    if (!st.ready) return;
    st.mono = f.time;
    const now = state.now_s(app.sys.io);
    // The overlay was built before this tick: one more frame shows the result in an open Settings.
    if (st.land(app.sys, now, f.time)) zigui.animate();
    if (st.dl_task.state() == .done) {
        if (st.land_download(app.sys.io)) state.save(app.sys, &st.rec);
        zigui.animate();
    }
    probation(app, f.time);
    restart_wait(app);
    notice(app);
    st.track();
    upgrade_tick(app);
    const wait = st.wait_s(now);
    if (wait == 0) return st.start(app.sys, now);
    if (st.want_download()) st.start_download(app.sys);
    if (wait) |w| zigui.request_redraw_after(@floatFromInt(w));
}

// A new build writes healthy once it has been up HEALTHY_S past its first frame: one redraw is
// scheduled for that moment, nothing polls.
fn probation(app: *App, t: f64) void {
    const st = &app.update;
    if (!st.on_probation()) return;
    const t0 = st.first_frame orelse {
        st.first_frame = t;
        return zigui.request_redraw_after(HEALTHY_S);
    };
    const up = t - t0;
    if (up < HEALTHY_S) return zigui.request_redraw_after(HEALTHY_S - up);
    st.mark_healthy(app.sys);
}

// The one notice after an update that didn't take: rolled back, or not installed at all.
fn notice(app: *App) void {
    const r = &app.update.rec;
    if (r.notice.len == 0) return;
    var buf: [160]u8 = undefined;
    const text = if (r.notice_rollback)
        std.fmt.bufPrint(&buf, "Dover {s} didn't start, so the version you had is back", .{r.notice.get()}) catch "The update didn't start, so the version you had is back"
    else
        std.fmt.bufPrint(&buf, "Dover {s} couldn't be installed; this version stays", .{r.notice.get()}) catch "The update couldn't be installed";
    app.toast(text, .destructive);
    r.notice = .{};
    r.notice_rollback = false;
    state.save(app.sys, r);
}

// After the window closes, before the background jobs are drained.
pub fn shutdown(app: *App) void {
    if (comptime !desktop) return;
    app.update.signin.shutdown();
    app.update.shutdown();
}

pub fn check_now(app: *App) void {
    const st = &app.update;
    if (!st.manual_ok() or st.busy()) return;
    st.flash = .none;
    st.manual = true;
    st.start(app.sys, state.now_s(app.sys.io));
}

fn toggle_auto(app: *App) void {
    app.update.auto = !app.update.auto;
    app.save_settings();
}

fn toggle_auto_download(app: *App) void {
    app.update.auto_download = !app.update.auto_download;
    app.save_settings();
}

// Download in the pill or About: in the app where Dover can replace itself, else the website.
pub fn download(app: *App) void {
    const st = &app.update;
    if (st.downloadable()) {
        if (!st.downloading() and !st.staged) st.start_download(app.sys);
        return;
    }
    browser.open_url(app.sys, stage.download_page(app.update.edition(), stage.download_url, DOWNLOAD_URL));
}

// Renew, in the ended-license notice: the add-on's account page.
pub fn renew(app: *App) void {
    const url = stage.renew_url orelse return;
    browser.open_url(app.sys, url);
}

pub fn open_download_page(app: *App) void {
    browser.open_url(app.sys, stage.download_page(app.update.edition(), stage.download_url, DOWNLOAD_URL));
}

// The edition upgrade, a Community build only. Upgrade chooses it and checks for the add-on's
// build; once a check found one, the browser opens for the sign-in. The link the sign-in brings
// starts the download, and Restart to Update installs it like any update.
pub fn can_upgrade(app: *const App) bool {
    const st = &app.update;
    return state.running().edition == .community and st.configured() and (!st.dev or st.config.base_overridden) and st.can_stage();
}

pub fn start_upgrade(app: *App) void {
    const st = &app.update;
    if (!can_upgrade(app) or st.busy() or st.signin.busy()) return;
    if (!st.upgrading()) st.choose_upgrade(app.sys);
    // Try Again checks afresh: the sign-in waits for this check's answer, not the last one's.
    st.rec.last = .none;
    st.signin.phase = .idle;
    st.signin.why = .none;
    st.sign_in_wanted = true;
    if (!st.chores_task.busy()) st.start(app.sys, state.now_s(app.sys.io));
    zigui.background.nudge();
}

pub fn cancel_upgrade(app: *App) void {
    const st = &app.update;
    st.sign_in_wanted = false;
    st.signin.cancel();
    st.signin.phase = .idle;
    st.cancel_upgrade(app.sys);
    handoff.drop(app.sys, app.data_dir());
    zigui.background.nudge();
}

fn open_in_browser(sys: @import("../../platform/sys.zig").Sys, url: []const u8) void {
    browser.open_url(sys, url);
}

// Each frame during an upgrade: a check of the add-on's build waits on the chores that cleared
// the old stage, the sign-in opens once that build is known, and its link starts the download.
fn upgrade_tick(app: *App) void {
    const st = &app.update;
    if (!st.upgrading()) return;
    if (st.sign_in_wanted and !st.busy() and st.rec.last == .none and !st.chores_task.busy()) {
        st.start(app.sys, state.now_s(app.sys.io));
        return;
    }
    if (st.sign_in_wanted and !st.busy() and st.rec.last != .none) {
        // The check landed: with the add-on's build it opens the sign-in, else the row says why.
        st.sign_in_wanted = false;
        zigui.animate();
        if (!st.rec.art.present() or st.offer() == null or st.staged or st.downloading()) return;
        st.signin.begin(app.sys, open_in_browser);
    }
    if (st.signin.phase == .browser) {
        if (st.signin.poll_browser(app.sys, st.rec.art.loc())) zigui.animate() else zigui.request_redraw_after(1);
    }
    if (st.signin.phase == .linking) {
        var buf: [upgrade.URL_MAX]u8 = undefined;
        if (st.signin.take_link(&buf)) |url| {
            keep_handoff(app);
            if (st.set_link(url) and st.downloadable() and !st.downloading() and !st.chores_task.busy()) st.start_download(app.sys);
            zigui.animate();
        } else if (st.signin.phase == .failed) {
            // The hub's final no ends the upgrade at once; its reason stays on the row.
            if (st.signin.why.final()) {
                st.cancel_upgrade(app.sys);
                handoff.drop(app.sys, app.data_dir());
            }
            zigui.animate();
        }
    }
}

// The sign-in the link came with, kept for the build being downloaded (handoff.zig). Without the
// variable store's key there is nothing to seal it with, and the person signs in again there.
fn keep_handoff(app: *App) void {
    const st = &app.update;
    defer st.signin.handoff.wipe();
    if (st.signin.handoff.code_len == 0 or !app.vars_ok) return;
    const v = st.offer() orelse return;
    if (!handoff.save(app.sys, app.data_dir(), app.var_store.key, &st.signin.handoff, v))
        std.log.scoped(.upgrade).warn("couldn't keep the sign-in for the upgraded build", .{});
}

// What the upgrade row says now, and whether it is still working.
fn upgrade_line(st: *state.State) struct { text: []const u8, working: bool } {
    if (st.staged) return .{ .text = "The upgrade is ready. Restart Dover to finish.", .working = false };
    if (st.downloading()) return .{ .text = "Downloading the upgrade\u{2026}", .working = true };
    if (st.signin.phase == .failed) return .{ .text = st.signin.why.text(), .working = false };
    if (st.signin.phase == .browser) return .{ .text = "Sign in in your browser to continue.", .working = true };
    if (st.signin.phase == .linking) return .{ .text = "Getting the download\u{2026}", .working = true };
    if (st.busy() or st.sign_in_wanted) return .{ .text = "Looking for the upgrade\u{2026}", .working = true };
    if (st.rec.last == .failed) return .{ .text = "Couldn't reach the update server. Try again.", .working = false };
    if (st.rec.last == .up_to_date) return .{ .text = "The upgrade isn't available for this computer yet.", .working = false };
    if (st.dl_last.reason == .edition_ended) return .{ .text = "This account's license isn't active. Renew it, then try again.", .working = false };
    if (st.dl_last.reason == .mismatch or st.dl_last.reason == .bad_archive) return .{ .text = "The download was damaged. Try again.", .working = false };
    if (!st.dl_last.ok() and st.dl_last.reason != .canceled) return .{ .text = "The download didn't finish. Try again.", .working = false };
    return .{ .text = "Sign in again to continue the upgrade.", .working = false };
}

fn upgrade_row(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const st = &app.update;
    var actions: std.ArrayList(*Node) = .empty;
    var text_col: std.ArrayList(*Node) = .empty;
    if (!st.upgrading()) {
        text_col.append(f.arena, zigui.text("Upgrade", .{ .size = 13, .color = t.foreground })) catch {};
        const why = if (st.signin.phase == .failed) st.signin.why.text() else "Sign in with the account that holds your license. Dover downloads the upgrade and installs it when you restart.";
        text_col.append(f.arena, zigui.text(why, .{ .size = 12, .muted = true })) catch {};
        actions.append(f.arena, zigui.button("Upgrade", .{ .variant = .outline, .size = .sm, .disabled = st.busy() or st.signin.busy(), .on_click = zigui.on(App, start_upgrade) })) catch {};
    } else {
        const line = upgrade_line(st);
        text_col.append(f.arena, zigui.text("Upgrade", .{ .size = 13, .color = t.foreground })) catch {};
        text_col.append(f.arena, zigui.text(line.text, .{ .size = 12, .muted = true })) catch {};
        if (st.staged) {
            actions.append(f.arena, zigui.button("Restart to Upgrade", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, restart) })) catch {};
        } else if (!line.working) {
            actions.append(f.arena, zigui.button("Try Again", .{ .variant = .default, .size = .sm, .disabled = st.signin.busy(), .on_click = zigui.on(App, start_upgrade) })) catch {};
        }
        if (!st.staged) actions.append(f.arena, zigui.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, cancel_upgrade) })) catch {};
    }
    return zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 20 }, .pad = .{ .px = 12 } }, &.{
        zigui.col(text_fit, text_col.toOwnedSlice(f.arena) catch &.{}),
        zigui.row(.{ .shrink = 0, .cross = .center, .gap = .{ .px = 8 } }, actions.toOwnedSlice(f.arena) catch &.{}),
    });
}

// Restart to Update: never in the middle of a send or a run without asking.
pub fn restart(app: *App) void {
    const st = &app.update;
    if (st.forced == .ready and !st.staged) {
        st.forced = null;
        return;
    }
    if (!st.staged) return;
    if (send.any_busy() or app.run_alive()) {
        confirm_dialog.ask(app, "A request is still running", "Restarting now stops it. Choose Cancel to let it finish, then restart from the update notice.", zigui.on(App, restart_now));
        app.confirm.confirm_label = "Stop and Restart";
        return;
    }
    restart_now(app);
}

// Stops what's running, then restarts once it has: a collection run is asked to stop and
// waited for frame by frame (restart_wait), so the window stays live and says so meanwhile.
fn restart_now(app: *App) void {
    const st = &app.update;
    if (!st.staged or st.restart_by != null) return;
    send.cancel_all();
    if (!app.stop_runs(0)) {
        st.restart_by = st.mono + RUN_STOP_S;
        app.toast("Waiting for the run to stop\u{2026}", .default);
        zigui.background.nudge();
        return;
    }
    restart_go(app);
}

// Each frame while a restart waits on a stopping run: go once it has stopped, give up at the
// deadline. Polls only during that wait, at most RUN_STOP_S.
fn restart_wait(app: *App) void {
    const st = &app.update;
    const by = st.restart_by orelse return;
    if (!app.run_alive()) {
        st.restart_by = null;
        return restart_go(app);
    }
    if (st.mono >= by) {
        st.restart_by = null;
        app.toast("A collection run is still stopping; the update installs when Dover quits", .destructive);
        return;
    }
    zigui.request_redraw_after(0.1);
}

fn restart_go(app: *App) void {
    const st = &app.update;
    var buf: [install.MAX_PATH + 80]u8 = undefined;
    const dir = st.stage_dir(&buf) orelse return;
    var q: Quit = .{ .app = app, .dir = dir };
    if (!apply.hand_off(&q)) app.toast("Couldn't start the update; it will install when Dover quits", .destructive);
}

const Quit = struct {
    app: *App,
    dir: []const u8,

    pub fn spawn(q: *Quit) bool {
        if (!apply.spawn(q.app.sys, q.dir, true)) return false;
        q.app.update.handed_off = true;
        return true;
    }
    pub fn flush(q: *Quit) void {
        q.app.flush_for_quit();
    }
    pub fn shutdown(q: *Quit) void {
        q.app.update.shutdown();
    }
    pub fn exit(_: *Quit) void {
        std.process.exit(0);
    }
};

pub fn close_pill(app: *App) void {
    const st = &app.update;
    if (st.close_pill(st.mono)) state.save(app.sys, &st.rec);
}

// Command palette entries: the pill's actions, reachable from the keyboard.
pub const Command = struct { label: []const u8, icon: zigui.Icon, action: *const fn (*App) void };

pub fn commands(f: *Frame, app: *App) []const Command {
    if (comptime !desktop) return &.{};
    const st = &app.update;
    if (!st.ready) return &.{};
    var out: std.ArrayList(Command) = .empty;
    if (st.staged) {
        out.append(f.arena, .{ .label = "Restart to update", .icon = .arrow_down_circle, .action = restart }) catch {};
    } else if (st.dl_last.reason == .edition_ended and st.offer() != null) {
        if (stage.renew_url != null) out.append(f.arena, .{ .label = "Renew your license", .icon = .creditcard, .action = renew }) catch {};
    } else if (st.offer()) |v| if (!st.downloading() and !st.upgrading()) out.append(f.arena, .{
        .label = std.fmt.allocPrint(f.arena, "Download Dover {s}", .{v}) catch "Download the Dover update",
        .icon = .download,
        .action = download,
    }) catch {};
    if (st.manual_ok() and !st.busy()) out.append(f.arena, .{ .label = "Check for updates", .icon = .arrow_down_circle, .action = check_now }) catch {};
    const shown = st.pill(f.time);
    if (shown != .hidden and shown != .checking) out.append(f.arena, .{ .label = "Hide the update notice", .icon = .close, .action = close_pill }) catch {};
    return out.toOwnedSlice(f.arena) catch &.{};
}

pub fn channel_label(ch: manifest.Channel) []const u8 {
    return switch (ch) {
        .stable => "Stable",
        .beta => "Beta",
    };
}

pub fn set_channel(app: *App, ch: manifest.Channel) void {
    app.update.set_channel(app.sys, ch);
    app.save_settings();
    zigui.background.nudge();
}

const Pick = struct { app: *App, ch: manifest.Channel };

fn pick_channel(p: *Pick) void {
    set_channel(p.app, p.ch);
}

// Stable | Beta, side by side on a sunken track; the chosen one is raised. Each option is a
// radio a screen reader names and presses.
fn channel_segments(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var opts: [2]*Node = undefined;
    for (std.enums.values(manifest.Channel), 0..) |ch, i| {
        const on = ch == app.update.channel;
        const p = f.arena.create(Pick) catch return zigui.text(channel_label(app.update.channel), .{ .size = 13 });
        p.* = .{ .app = app, .ch = ch };
        const sem = f.arena.create(zigui.Semantics) catch return zigui.text(channel_label(app.update.channel), .{ .size = 13 });
        sem.* = .{ .role = .radio, .label = channel_label(ch), .flags = .{ .checked = if (on) .on else .off } };
        opts[i] = zigui.row(.{
            .width = 64,
            .height = 26,
            .radius = 6,
            .cross = .center,
            .justify = .center,
            .bg = if (on) t.background else null,
            .border = if (on) t.border else null,
            .border_width = if (on) 1 else 0,
            .hover_bg = if (on) null else zigui.mix(color_maps.sunken(t), t.foreground, 0.06),
            .on_click = zigui.on(Pick, pick_channel),
            .click_ctx = p,
            .semantics = sem,
        }, &.{zigui.text(channel_label(ch), .{ .size = 13, .weight = if (on) .medium else .normal, .color = if (on) t.foreground else t.muted_foreground })});
    }
    return zigui.row(.{
        .height = 34,
        .pad = .{ .px = 3 },
        .gap = .{ .px = 2 },
        .radius = 8,
        .cross = .center,
        .bg = color_maps.sunken(t),
        .border = t.border,
        .border_width = 1,
        .semantics = &.{ .role = .group, .label = "Update channel" },
    }, f.arena.dupe(*Node, &opts) catch &.{});
}

// The update block above the build facts, bordered like them.
pub fn about_block(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const st = &app.update;
    var rows: std.ArrayList(*Node) = .empty;
    rows.append(f.arena, status_row(f, app)) catch {};
    if (st.configured() and !st.dev) {
        rows.append(f.arena, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
        rows.append(f.arena, zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 20 }, .pad = .{ .px = 12 } }, &.{
            zigui.col(text_fit, &.{
                zigui.text("Check for updates automatically", .{ .size = 13, .color = t.foreground }),
                zigui.text("At launch and about once a day. Nothing about you is sent.", .{ .size = 12, .muted = true }),
            }),
            zigui.toggle(st.auto, "", .{ .a11y_label = "Check for updates automatically", .on_change = zigui.on(App, toggle_auto), .ctx = app }),
        })) catch {};
    }
    if (st.configured() and (!st.dev or st.config.base_overridden) and st.can_stage()) {
        rows.append(f.arena, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
        rows.append(f.arena, zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 20 }, .pad = .{ .px = 12 } }, &.{
            zigui.col(text_fit, &.{
                zigui.text("Download updates automatically", .{ .size = 13, .color = t.foreground }),
                zigui.text("In the background. The update installs when you restart Dover.", .{ .size = 12, .muted = true }),
            }),
            zigui.toggle(st.auto_download, "", .{ .a11y_label = "Download updates automatically", .on_change = zigui.on(App, toggle_auto_download), .ctx = app }),
        })) catch {};
    }
    if (can_upgrade(app)) {
        rows.append(f.arena, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
        rows.append(f.arena, upgrade_row(f, app)) catch {};
    }
    if (st.manual_ok()) {
        rows.append(f.arena, zigui.col(.{ .height = 1, .bg = t.border }, &.{})) catch {};
        rows.append(f.arena, zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 20 }, .pad = .{ .px = 12 } }, &.{
            zigui.col(text_fit, &.{
                zigui.text("Update channel", .{ .size = 13, .color = t.foreground }),
                zigui.text(channel_help(st.channel, state.running().version), .{ .size = 12, .muted = true }),
            }),
            channel_segments(f, app),
        })) catch {};
    }
    return zigui.col(.{ .radius = 8, .border = t.border }, rows.toOwnedSlice(f.arena) catch &.{});
}

fn channel_help(ch: manifest.Channel, running: []const u8) []const u8 {
    return switch (ch) {
        .stable => if (std.mem.indexOf(u8, running, "-beta") != null)
            "You keep this beta until a newer stable release comes out."
        else
            "Releases that have been through Beta.",
        .beta => "The next release before it reaches Stable. It may have rough edges.",
    };
}

// Why Download opens the website instead of updating in place, when it does.
pub fn manual_hint(st: *const state.State) ?[]const u8 {
    if (st.can_stage() or !install.supported) return null;
    return switch (st.where.where) {
        .translocated, .disk_image => "Move Dover to Applications in your home folder to update in place.",
        .read_only => if (builtin.os.tag == .macos)
            "Dover can't write to its folder. Move it to Applications in your home folder to update in place."
        else
            "Dover can't write to its folder, so updates come from the download page.",
        else => null,
    };
}

fn status_row(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const st = &app.update;
    const buf = f.arena.alloc(u8, 160) catch return zigui.text("", .{});
    const line = st.status_line(buf);
    const busy = st.busy();
    const upgrading = st.upgrading();
    const glyph: zigui.Icon, const tint: zigui.Rgba = if (busy or (st.downloading() and !upgrading))
        .{ .loader_pinwheel, t.muted_foreground }
    else if (st.staged and !upgrading)
        .{ .check_circle, t.success }
    else if (!st.manual_ok())
        .{ .info, t.muted_foreground }
    else if (st.offer() != null and st.dl_last.reason == .edition_ended)
        .{ .warning, color_maps.warn(t) }
    else switch (st.rec.last) {
        .none => .{ .info, t.muted_foreground },
        .up_to_date => .{ .check_circle, t.success },
        .available => .{ .arrow_down_circle, if (st.rec.offer_critical) color_maps.warn(t) else t.primary },
        .failed => .{ .warning, color_maps.warn(t) },
    };
    var text_col: std.ArrayList(*Node) = .empty;
    text_col.append(f.arena, zigui.text(line, .{ .size = 13, .weight = .medium, .color = t.foreground })) catch {};
    if (st.manual_ok() and st.rec.last_check != 0) text_col.append(f.arena, zigui.text(checked_ago(f, st.rec.last_check, state.now_s(app.sys.io)), .{ .size = 12, .muted = true })) catch {};
    if (st.manual_ok() and st.dev) text_col.append(f.arena, zigui.text("Development build. Updates are checked only when you click Check for Updates.", .{ .size = 12, .muted = true })) catch {};
    if (st.offer() != null) if (manual_hint(st)) |hint| text_col.append(f.arena, zigui.text(hint, .{ .size = 12, .muted = true })) catch {};

    var actions: std.ArrayList(*Node) = .empty;
    if (st.manual_ok()) {
        if (upgrading) {
            // The Upgrade row has the restart and the download.
        } else if (st.staged) {
            actions.append(f.arena, zigui.button("Restart to Update", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, restart) })) catch {};
        } else if (!busy and !st.downloading() and st.offer() != null and st.dl_last.reason == .edition_ended) {
            if (stage.renew_url != null) actions.append(f.arena, zigui.button("Renew", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, renew) })) catch {};
        } else if (!busy and !st.downloading() and st.offer() != null)
            actions.append(f.arena, zigui.button("Download", .{ .variant = .default, .size = .sm, .icon = .download, .on_click = zigui.on(App, download) })) catch {};
        actions.append(f.arena, zigui.button("Check for Updates", .{ .variant = .outline, .size = .sm, .disabled = busy or st.downloading(), .on_click = zigui.on(App, check_now) })) catch {};
    }
    const texts = zigui.col(text_fit, text_col.toOwnedSlice(f.arena) catch &.{});
    const buttons = actions.toOwnedSlice(f.arena) catch &.{};
    const status = zigui.row(.{ .grow = 1, .basis = 0, .min_width = 0, .cross = .center, .gap = .{ .px = ICON_GAP } }, &.{
        zigui.icon(glyph, .{ .size = ICON, .color = tint }),
        texts,
    });
    // The buttons go on a line of their own under the text, lined up with it: beside it they
    // would leave the text a sliver in a narrow window.
    if (buttons.len == 0) return zigui.row(.{ .cross = .center, .pad = .{ .px = 12 } }, &.{status});
    return zigui.col(.{ .gap = .{ .px = 10 }, .pad = .{ .px = 12 } }, &.{
        zigui.row(.{ .cross = .center }, &.{status}),
        zigui.row(.{ .cross = .center }, &.{
            zigui.col(.{ .width = ICON + ICON_GAP, .shrink = 0 }, &.{}),
            zigui.row(.{ .grow = 1, .basis = 0, .min_width = 0, .wrap = true, .cross = .center, .gap = .{ .px = 8 } }, buttons),
        }),
    });
}

const ICON: f32 = 16;
const ICON_GAP: f32 = 10;

// A row's text column takes the room the row leaves it and wraps there: without basis 0 and a 0
// floor it is laid out at its unwrapped width first, squeezed after, and its height is the
// squeezed text's (a word a line).
const text_fit: zigui.Config = .{ .grow = 1, .basis = 0, .min_width = 0, .gap = .{ .px = 3 } };

fn checked_ago(f: *Frame, last: i64, now: i64) []const u8 {
    if (last == 0) return "Never checked";
    const d = @max(0, now - last);
    if (d < 60) return "Last checked just now";
    const n, const unit: []const u8 = if (d < 3600)
        .{ @divFloor(d, 60), "minute" }
    else if (d < 2 * 86400)
        .{ @divFloor(d, 3600), "hour" }
    else
        .{ @divFloor(d, 86400), "day" };
    return std.fmt.allocPrint(f.arena, "Last checked {d} {s}{s} ago", .{ n, unit, if (n == 1) "" else "s" }) catch "";
}

const ENTER_S: f64 = 0.24;
const EXIT_S: f64 = 0.18;
const SLIDE: f32 = 14;
// The toasts' own edge margin and gap, so the pill lines up with them and sits above their stack.
const EDGE: f32 = 24;
const TOAST_GAP: f32 = 10;
const UNDER_DIALOG: f32 = 8;
const PILL_H: f32 = 44; // the 28 pt orb and its 8 pt padding
const TOAST_H: f32 = 44;
const TOAST_H_WRAPPED: f32 = 62;
const TOAST_ONE_LINE = 56; // characters that fit one line of the widest desktop toast, about

// The floating update pill, bottom right over every page and above any toasts. Hud layer; null
// while hidden. It slides and fades in and out, then draws nothing more until something changes.
pub fn view(f: *Frame, app: *App) ?*Node {
    if (comptime !desktop) return null;
    const st = &app.update;
    if (!st.ready) return null;
    const a = &st.anim;
    const now = f.time;
    // Under an open dialog only when it fits there; a dialog too tall for that keeps it hidden.
    const fits = if (modal.card_bottom) |y| y + UNDER_DIALOG + PILL_H <= f.size.height else true;
    const want: Pill = if (fits) st.pill(now) else .hidden;
    if (want != .hidden) {
        if (a.shown == .hidden or a.leaving) {
            a.t0 = now;
            a.leaving = false;
        }
        a.shown = want;
    } else if (a.shown != .hidden and !a.leaving) {
        a.leaving = true;
        a.t0 = now;
    }
    if (a.shown == .hidden) return null;
    if (want == .up_to_date) zigui.request_redraw_after(@max(0.05, st.flash_at + state.UP_TO_DATE_S - now));

    var k: f32 = 1;
    if (a.leaving) {
        const e = (now - a.t0) / EXIT_S;
        if (e >= 1) {
            a.shown = .hidden;
            a.leaving = false;
            return null;
        }
        k = 1 - ease(e);
        zigui.animate();
    } else if (now - a.t0 < ENTER_S) {
        k = ease((now - a.t0) / ENTER_S);
        zigui.animate();
    }
    // Rise over the toast stack, easing when a toast comes or goes. The toasts draw themselves
    // after the views are built, so their heights here are the kit's, by text length.
    const target = toast_stack(app);
    if (@abs(target - a.lift) > 0.5) {
        a.lift += (target - a.lift) * 0.3;
        zigui.animate();
    } else a.lift = target;
    // The toast layer animates while a toast is up, but draws nothing after the last one ends:
    // one redraw then lets the pill settle back down.
    if (toast_end(app, now)) |at| zigui.request_redraw_after(at - now);

    const drop = (1 - k) * SLIDE;
    // With a dialog up, it sits just under the dialog's card, clear of its footer buttons.
    if (modal.card_bottom) |y| return zigui.col(.{ .grow = 1, .cross = .flex_end }, &.{
        zigui.col(.{ .height = y + UNDER_DIALOG + drop }, &.{}),
        zigui.row(.{}, &.{ capsule(f, app, a.shown, k), zigui.col(.{ .width = EDGE }, &.{}) }),
    });
    return zigui.col(.{ .grow = 1, .justify = .flex_end, .cross = .flex_end }, &.{
        zigui.row(.{}, &.{ capsule(f, app, a.shown, k), zigui.col(.{ .width = EDGE }, &.{}) }),
        zigui.col(.{ .height = @max(0, footer.HEIGHT + EDGE + a.lift - drop) }, &.{}),
    });
}

fn toast_stack(app: *const App) f32 {
    var h: f32 = 0;
    for (app.toasts) |s| if (s.active) {
        h += (if (s.text.len > TOAST_ONE_LINE) TOAST_H_WRAPPED else TOAST_H) + TOAST_GAP;
    };
    return h;
}

// When the nearest toast on screen has gone, a hair after the kit's own end so the redraw
// lands on a frame with the toast already off.
fn toast_end(app: *const App, now: f64) ?f64 {
    var end: ?f64 = null;
    for (&app.toasts) |*s| if (zigui.toast_end_s(s)) |gone| {
        const at = @max(now, gone) + 0.02;
        end = if (end) |e| @min(e, at) else at;
    };
    std.debug.assert(!std.math.isNan(now)); // the frame clock
    std.debug.assert(end == null or end.? > now); // the margin keeps it past now
    return end;
}

fn ease(e: f64) f32 {
    const x: f32 = @floatCast(std.math.clamp(e, 0, 1));
    return 1 - (1 - x) * (1 - x) * (1 - x);
}

fn fade(c: Rgba, k: f32) Rgba {
    return Rgba.init(c.r, c.g, c.b, c.a * k);
}

fn absorb(_: ?*anyopaque) void {}

const Action = struct { label: []const u8, icon: ?zigui.Icon = null, run: *const fn (*App) void, primary: bool };

const Look = struct {
    icon: zigui.Icon = .info,
    spin: bool = false,
    tint: Rgba,
    title: []const u8,
    sub: []const u8 = "",
    action: ?Action = null,
    closable: bool = true,
    green: bool = false,
    progress: ?f32 = null,
};

// stage.ENDED_TEXT, split for the pill's title and line.
const ENDED_TITLE = "Your license has ended.";
const ENDED_SUB = "Renew it to keep getting updates.";
comptime {
    std.debug.assert(std.mem.eql(u8, ENDED_TITLE ++ " " ++ ENDED_SUB, stage.ENDED_TEXT));
}

fn look(f: *Frame, app: *App, which: Pill) Look {
    const t = f.theme;
    const st = &app.update;
    const v = st.rec.offer.get();
    const named = v.len > 0;
    return switch (which) {
        .hidden => unreachable,
        .checking => .{ .spin = true, .tint = t.primary, .title = "Checking for updates\u{2026}", .closable = false },
        .up_to_date => .{ .icon = .check_circle, .tint = t.success, .title = "Dover is up to date" },
        .available => .{
            .icon = .arrow_down_circle,
            .tint = if (st.rec.offer_critical) color_maps.warn(t) else t.primary,
            .title = if (!st.can_stage() and install.supported)
                "Update available"
            else if (named) std.fmt.allocPrint(f.arena, "Dover {s} is available", .{v}) catch "A Dover update is available" else "A Dover update is available",
            .sub = available_sub(f, st),
            .action = .{ .label = "Download", .icon = .download, .run = download, .primary = true },
        },
        .downloading => .{
            .icon = .arrow_down_circle,
            .tint = t.primary,
            .title = if (st.upgrading())
                "Downloading the upgrade"
            else if (named) std.fmt.allocPrint(f.arena, "Downloading Dover {s}", .{v}) catch "Downloading the update" else "Downloading the update",
            .progress = st.progress orelse if (st.forced != null) 0.42 else 0,
        },
        .ready => .{
            .icon = .check_circle,
            .tint = t.success,
            .green = true,
            .title = if (st.upgrading())
                "The upgrade is ready"
            else if (named) std.fmt.allocPrint(f.arena, "Dover {s} is ready", .{v}) catch "The update is ready" else "The update is ready",
            .action = .{ .label = if (st.upgrading()) "Restart to Upgrade" else "Restart to Update", .run = restart, .primary = true },
        },
        .failed => .{
            .icon = .warning,
            .tint = color_maps.warn(t),
            .title = "Couldn't check for updates",
            .action = .{ .label = "Retry", .run = check_now, .primary = false },
        },
        .edition_ended => .{
            .icon = .warning,
            .tint = color_maps.warn(t),
            .title = ENDED_TITLE,
            .sub = ENDED_SUB,
            .action = if (stage.renew_url != null) .{ .label = "Renew", .run = renew, .primary = true } else null,
        },
    };
}

// The line under "available": why it isn't downloading, or what's special about it.
fn available_sub(f: *Frame, st: *const state.State) []const u8 {
    if (st.rec.offer_critical) return "An important update";
    if (st.offer() != null and !st.can_stage()) if (manual_hint(st)) |h| return switch (st.where.where) {
        .translocated, .disk_image, .read_only => if (builtin.os.tag == .macos) "Move Dover to ~/Applications to update in place" else h,
        else => h,
    };
    if (st.dl_last.reason == .no_space) return stage.reason_text(st.dl_last, f.arena.alloc(u8, 96) catch return "Not enough space for the update");
    if (!st.dl_last.ok() and st.dl_last.reason != .canceled) return failed_sub(st.dl_last.reason);
    return "";
}

const DAMAGED = "The download was damaged; Download tries again";
const STOPPED = "The download stopped; Download tries again";

// Why the last download didn't finish, for the line under "available": bytes that arrived but
// weren't the update are damaged, not stopped.
fn failed_sub(r: stage.Reason) []const u8 {
    std.debug.assert(r != .none and r != .canceled);
    // The same words as About's status line.
    if (r == .no_url) return stage.reason_text(.{ .reason = .no_url }, &.{});
    const damaged = r == .mismatch or r == .bad_archive;
    std.debug.assert(!damaged or r.counts());
    return if (damaged) DAMAGED else STOPPED;
}

test "on Stable, a beta build says it stays until a newer stable release" {
    try std.testing.expectEqualStrings("You keep this beta until a newer stable release comes out.", channel_help(.stable, "2.1.0-beta.2"));
    try std.testing.expectEqualStrings("Releases that have been through Beta.", channel_help(.stable, "2.1.0"));
    try std.testing.expectEqualStrings("Releases that have been through Beta.", channel_help(.stable, "0.0.0-dev"));
    try std.testing.expect(std.mem.startsWith(u8, channel_help(.beta, "2.1.0-beta.2"), "The next release"));
}

test "a download whose bytes weren't the update reads as damaged, a cut one as stopped" {
    try std.testing.expectEqualStrings(DAMAGED, failed_sub(.mismatch));
    try std.testing.expectEqualStrings(DAMAGED, failed_sub(.bad_archive));
    try std.testing.expectEqualStrings(STOPPED, failed_sub(.offline));
    try std.testing.expectEqualStrings(STOPPED, failed_sub(.timeout));
    try std.testing.expectEqualStrings("Couldn't get the download for this edition. Try again.", failed_sub(.no_url));
}

fn capsule(f: *Frame, app: *App, which: Pill, k: f32) *Node {
    const t = f.theme;
    const lk = look(f, app, which);
    const base = if (lk.green) t.success else t.popover;
    const ink = if (lk.green) t.success_foreground else t.foreground;
    const soft = if (lk.green) zigui.mix(t.success_foreground, t.success, 0.3) else t.muted_foreground;
    var kids: std.ArrayList(*Node) = .empty;

    const orb_bg = if (lk.green) zigui.mix(t.success, t.success_foreground, 0.22) else zigui.mix(t.popover, lk.tint, 0.18);
    const glyph: *Node = if (lk.spin) zigui.spinner(7, lk.tint) else zigui.icon(lk.icon, .{ .size = 15, .color = fade(if (lk.green) ink else lk.tint, k) });
    kids.append(f.arena, zigui.col(.{ .width = 28, .height = 28, .radius = 14, .shrink = 0, .cross = .center, .justify = .center, .bg = fade(orb_bg, k) }, &.{glyph})) catch {};

    var text: std.ArrayList(*Node) = .empty;
    text.append(f.arena, zigui.text(lk.title, .{ .size = 13, .weight = .medium, .color = fade(ink, k) })) catch {};
    if (lk.sub.len > 0) text.append(f.arena, zigui.text(lk.sub, .{ .size = 11.5, .color = fade(soft, k) })) catch {};
    if (lk.progress) |p| text.append(f.arena, bar(p, lk.tint, base, ink, k)) catch {};
    kids.append(f.arena, zigui.col(.{ .gap = .{ .px = 4 }, .shrink = 1 }, text.toOwnedSlice(f.arena) catch &.{})) catch {};

    if (lk.action) |act| kids.append(f.arena, chip(f, app, act, lk.green, k)) catch {};
    if (lk.closable) {
        kids.append(f.arena, zigui.col(.{
            .width = 24,
            .height = 24,
            .radius = 12,
            .shrink = 0,
            .cross = .center,
            .justify = .center,
            .hover_bg = fade(zigui.mix(base, ink, 0.12), k),
            .on_click = zigui.on(App, close_pill),
            .click_ctx = app,
        }, &.{zigui.icon(.close, .{ .size = 12, .color = fade(soft, k) })})) catch {};
    } else kids.append(f.arena, zigui.col(.{ .width = 6 }, &.{})) catch {};

    return zigui.row(.{
        .pad = .{ .px = 8 },
        .gap = .{ .px = 10 },
        .cross = .center,
        .radius = 22,
        .bg = fade(base, k),
        .border = fade(if (lk.green) zigui.mix(t.success, t.success_foreground, 0.15) else t.border, k),
        .shadow = .{ .color = Rgba.init(0, 0, 0, 0.30 * k), .blur = 18, .y = 6 },
        .backdrop_mask = true,
        .on_click = absorb,
        .click_ctx = app,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// The slim download bar under the title.
fn bar(p: f32, tint: Rgba, base: Rgba, ink: Rgba, k: f32) *Node {
    const w: f32 = 180;
    const fill = std.math.clamp(p, 0, 1) * w;
    return zigui.row(.{ .width = w, .height = 3, .radius = 2, .bg = fade(zigui.mix(base, ink, 0.14), k) }, &.{
        zigui.col(.{ .width = fill, .height = 3, .radius = 2, .bg = fade(tint, k) }, &.{}),
    });
}

fn chip(f: *Frame, app: *App, act: Action, green: bool, k: f32) *Node {
    const t = f.theme;
    const bg: ?Rgba = if (green) t.success_foreground else if (act.primary) t.primary else null;
    const fg = if (green) t.success else if (act.primary) t.primary_foreground else t.foreground;
    const under = bg orelse t.popover;
    var kids: std.ArrayList(*Node) = .empty;
    const a = f.arena;
    const ctx: ?*Fire = a.create(Fire) catch null;
    if (ctx) |c| c.* = .{ .app = app, .run = act.run };
    kids.append(a, zigui.col(.{ .width = if (act.icon != null) 10 else 13 }, &.{})) catch {};
    if (act.icon) |ic| kids.append(a, zigui.icon(ic, .{ .size = 13, .color = fade(fg, k) })) catch {};
    kids.append(a, zigui.text(act.label, .{ .size = 12.5, .weight = .semi_bold, .color = fade(fg, k) })) catch {};
    kids.append(a, zigui.col(.{ .width = 13 }, &.{})) catch {};
    return zigui.row(.{
        .height = 28,
        .radius = 14,
        .gap = .{ .px = 6 },
        .shrink = 0,
        .cross = .center,
        .bg = if (bg) |c| fade(c, k) else null,
        .border = if (bg == null) fade(t.border, k) else null,
        .hover_bg = fade(zigui.mix(under, fg, 0.12), k),
        .on_click = fire,
        .click_ctx = ctx,
    }, kids.toOwnedSlice(a) catch &.{});
}

// The chip's action runs through this: zigui.on needs its function at comptime, the chip's comes
// from the state it shows.
const Fire = struct { app: *App, run: *const fn (*App) void };

fn fire(ctx: ?*anyopaque) void {
    const p: *Fire = @ptrCast(@alignCast(ctx orelse return));
    p.run(p.app);
}
