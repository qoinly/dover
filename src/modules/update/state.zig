const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const build_options = @import("build_options");
const Sys = @import("../../platform/sys.zig").Sys;
const durable = @import("../../platform/durable.zig");
const paths = @import("../../platform/paths.zig");
const reader = @import("../../store/toml/reader.zig");
const Writer = @import("../../store/toml/writer.zig").Writer;
const feed = @import("feed.zig");
const manifest = @import("manifest.zig");
const stage = @import("stage.zig");
const install = @import("install.zig");
const upgrade = @import("upgrade.zig");

// The updater's state: what this install remembers in <data>/update.state, when the next check is
// due, and the check in flight. The UI thread owns all of it; the background job only reads its
// Job and hands a feed.Result back through the task.
//
// A check runs at launch, then at most once per 24 h plus a random jitter. Nothing polls: the
// view asks wait_s() each frame and schedules one redraw for the due time (ui.zig).

const log = std.log.scoped(.update);
const tail = @import("../../platform/log_safe.zig").path_tail;

const FILE = "update.state";
const READ_LIMIT = std.Io.Limit.limited(16 << 10);
pub const PERIOD_S: i64 = 24 * std.time.s_per_hour;
// Spreads the daily checks of installs started at the same moment.
pub const JITTER_S: i64 = 2 * std.time.s_per_hour;
// A launch soon after the last check doesn't check again; quick restarts would otherwise each ask.
pub const LAUNCH_GAP_S: i64 = std.time.s_per_hour;

// A development build (the .dev app id, or a -dev version) never checks on its own: it reaches
// nobody's feed. A check by hand still works against DOVER_UPDATE_BASE, for testing.
pub const dev_build = std.mem.endsWith(u8, build_options.app_id, ".dev") or
    std.mem.indexOf(u8, build_options.version, "-dev") != null;
const MAX_VERSION = 64;
const NO_BUCKET: u8 = 0xff;

pub const Last = enum { none, up_to_date, available, failed };
pub const Flash = enum { none, up_to_date, failed };
pub const Pill = enum { hidden, checking, up_to_date, available, downloading, ready, failed, edition_ended };
pub const PillAnim = struct {
    shown: Pill = .hidden,
    leaving: bool = false,
    t0: f64 = 0,
    // How far the pill rides above the toasts, easing toward their stack height.
    lift: f32 = 0,
};
// DOVER_UPDATE_PILL forces a pill state in Debug builds only; a release build never reads it.
pub const pill_override_honoured = builtin.mode == .debug;
// How long "Dover is up to date" stays after a check by hand.
pub const UP_TO_DATE_S: f64 = 4;

pub const Text = struct {
    buf: [MAX_VERSION]u8 = undefined,
    len: u8 = 0,

    pub fn get(self: *const Text) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn set(self: *Text, s: []const u8) void {
        std.debug.assert(s.len <= MAX_VERSION);
        @memcpy(self.buf[0..s.len], s);
        self.len = @intCast(s.len);
    }
};

// A path kept in the record: the install the apply step replaced, for a rollback.
pub const Path = struct {
    buf: [install.MAX_PATH]u8 = undefined,
    len: u16 = 0,

    pub fn get(self: *const Path) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn set(self: *Path, s: []const u8) bool {
        if (s.len > self.buf.len) return false;
        @memcpy(self.buf[0..s.len], s);
        self.len = @intCast(s.len);
        return true;
    }
};

// The offered build's artifact, from the verified manifest: its feed path (or object key), size
// and SHA-256. Kept so a download cut by a quit resumes at the next start without a new check.
pub const Art = struct {
    buf: [stage.MAX_URL]u8 = undefined,
    len: u16 = 0,
    size: u64 = 0,
    sha256: [32]u8 = @splat(0),

    pub fn loc(self: *const Art) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn present(self: *const Art) bool {
        return self.len > 0 and self.size > 0;
    }
};

// Failures a retry of the same bytes would repeat (a bad hash, a broken archive, a build that
// fails its checks): after this many for one version, it isn't downloaded again until a newer
// manifest.
pub const MAX_FAILS = 3;
// A new build that starts this many times without reaching healthy is rolled back on the next.
pub const MAX_STARTS = 2;

pub const Record = struct {
    // When the last check finished (unix seconds), 0 for never.
    last_check: i64 = 0,
    // The highest seq of a verified, fresh manifest, one per channel since each counts its own:
    // one below it is a replay.
    highest_seq: u64 = 0,
    highest_seq_beta: u64 = 0,
    // The channel the offer and its artifact came from.
    channel: manifest.Channel = .stable,
    // 0-99, picked once on this machine for the rollout and never sent anywhere.
    bucket: u8 = NO_BUCKET,
    // How the last check ended, and why when it failed.
    last: Last = .none,
    reason: feed.Reason = .none,
    status: u16 = 0,
    // The newer version the feed offered, kept through a later failed check, cleared by an
    // up-to-date one.
    offer: Text = .{},
    offer_critical: bool = false,
    // The version whose pill the user closed: it stays closed until a newer one is offered.
    dismissed: Text = .{},
    art: Art = .{},
    // Download failures counted against `fails_version`, under the manifest seq `fails_seq`.
    fails: u8 = 0,
    fails_version: Text = .{},
    fails_seq: u64 = 0,
    // A version rolled back after it failed to start: never offered again. A newer release clears it.
    bad: Text = .{},
    // A version that was rolled back or couldn't be installed, for the one notice the build that
    // kept running shows.
    notice: Text = .{},
    notice_rollback: bool = false,
    // Probation: the version the apply step installed, into `install`, and how often it started
    // without reaching healthy.
    applied: Text = .{},
    starts: u8 = 0,
    healthy: bool = true,
    install: Path = .{},
    // The Community build version that chose to upgrade to the add-on edition, from Settings >
    // About. Only that build follows it, and only until the add-on build of that version or a
    // newer one is installed.
    upgraded: Text = .{},

    pub fn seq_of(r: *const Record, ch: manifest.Channel) u64 {
        return switch (ch) {
            .stable => r.highest_seq,
            .beta => r.highest_seq_beta,
        };
    }

    pub fn raise_seq(r: *Record, ch: manifest.Channel, seq: u64) void {
        switch (ch) {
            .stable => r.highest_seq = @max(r.highest_seq, seq),
            .beta => r.highest_seq_beta = @max(r.highest_seq_beta, seq),
        }
    }
};

pub fn decode(bytes: []const u8, gpa: std.mem.Allocator) Record {
    return decode_checked(bytes, gpa) orelse .{};
}

// Null when the bytes aren't a record at all (empty, cut short, not TOML, no highest_seq).
fn decode_checked(bytes: []const u8, gpa: std.mem.Allocator) ?Record {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const doc = reader.parse(arena.allocator(), bytes) catch return null;
    if (doc.root.get_int("highest_seq") == null) return null;
    const t = doc.root;
    var r: Record = .{};
    if (t.get_int("last_check")) |n| r.last_check = @max(0, n);
    if (t.get_int("highest_seq")) |n| r.highest_seq = @intCast(@max(0, n));
    if (t.get_int("highest_seq_beta")) |n| r.highest_seq_beta = @intCast(@max(0, n));
    if (t.get_string("channel")) |s| r.channel = std.meta.stringToEnum(manifest.Channel, s) orelse .stable;
    if (t.get_int("bucket")) |n| if (n >= 0 and n < 100) {
        r.bucket = @intCast(n);
    };
    if (t.get_string("last_result")) |s| r.last = std.meta.stringToEnum(Last, s) orelse .none;
    if (t.get_string("last_reason")) |s| r.reason = std.meta.stringToEnum(feed.Reason, s) orelse .none;
    if (t.get_int("last_status")) |n| r.status = std.math.cast(u16, n) orelse 0;
    if (t.get_string("offer")) |s| if (manifest.valid_semver(s)) r.offer.set(s);
    if (t.get_bool("offer_critical")) |b| r.offer_critical = b;
    if (t.get_string("dismissed")) |s| if (manifest.valid_semver(s)) r.dismissed.set(s);
    if (t.get_string("art_loc")) |s| if (s.len <= r.art.buf.len) {
        @memcpy(r.art.buf[0..s.len], s);
        r.art.len = @intCast(s.len);
    };
    if (t.get_int("art_size")) |n| r.art.size = @intCast(@max(0, n));
    if (t.get_string("art_sha256")) |s| {
        if (s.len != 64 or (std.fmt.hexToBytes(&r.art.sha256, s) catch null) == null) r.art = .{};
    } else r.art = .{};
    if (t.get_int("fails")) |n| r.fails = @intCast(std.math.clamp(n, 0, MAX_FAILS));
    if (t.get_string("fails_version")) |s| if (manifest.valid_semver(s)) r.fails_version.set(s);
    if (t.get_int("fails_seq")) |n| r.fails_seq = @intCast(@max(0, n));
    if (t.get_string("bad")) |s| if (manifest.valid_semver(s)) r.bad.set(s);
    if (t.get_string("notice")) |s| if (manifest.valid_semver(s)) r.notice.set(s);
    if (t.get_bool("notice_rollback")) |b| r.notice_rollback = b;
    if (t.get_string("applied")) |s| if (manifest.valid_semver(s)) r.applied.set(s);
    if (t.get_int("starts")) |n| r.starts = @intCast(std.math.clamp(n, 0, 255));
    if (t.get_bool("healthy")) |b| r.healthy = b;
    if (t.get_string("edition_upgrade")) |s| if (s.len > 0 and s.len <= MAX_VERSION) r.upgraded.set(s);
    if (t.get_string("install")) |s| if (std.fs.path.isAbsolute(s)) {
        _ = r.install.set(s);
    };
    if (r.last == .failed and r.reason == .none) r.last = .none;
    if (r.last == .available and r.offer.len == 0) r.last = .none;
    if (r.offer.len == 0) r.art = .{};
    if (r.applied.len == 0 or r.install.len == 0) {
        r.applied = .{};
        r.healthy = true;
        r.starts = 0;
    }
    return r;
}

pub fn encode(r: *const Record, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    var w = Writer{ .buf = out, .gpa = gpa };
    try w.int("last_check", r.last_check);
    try w.int("highest_seq", @intCast(@min(r.highest_seq, std.math.maxInt(i64))));
    try w.int("highest_seq_beta", @intCast(@min(r.highest_seq_beta, std.math.maxInt(i64))));
    try w.string("channel", @tagName(r.channel));
    if (r.bucket != NO_BUCKET) try w.int("bucket", r.bucket);
    try w.string("last_result", @tagName(r.last));
    try w.string("last_reason", @tagName(r.reason));
    try w.int("last_status", r.status);
    try w.string("offer", r.offer.get());
    try w.boolean("offer_critical", r.offer_critical);
    try w.string("dismissed", r.dismissed.get());
    try w.string("art_loc", r.art.loc());
    try w.int("art_size", @intCast(@min(r.art.size, std.math.maxInt(i64))));
    try w.string("art_sha256", &std.fmt.bytesToHex(r.art.sha256, .lower));
    try w.int("fails", r.fails);
    try w.string("fails_version", r.fails_version.get());
    try w.int("fails_seq", @intCast(@min(r.fails_seq, std.math.maxInt(i64))));
    try w.string("bad", r.bad.get());
    try w.string("notice", r.notice.get());
    try w.boolean("notice_rollback", r.notice_rollback);
    try w.string("applied", r.applied.get());
    try w.int("starts", r.starts);
    try w.boolean("healthy", r.healthy);
    try w.string("install", r.install.get());
    try w.string("edition_upgrade", r.upgraded.get());
}

// Best effort, like settings: a missing file is a first run. A damaged one also starts from
// defaults, but says so in the log, since it forgets the highest seq seen.
// Temp files a save left beside the record when the app stopped mid-write.
fn sweep_temps(sys: Sys) void {
    const path = paths.file(sys, .data, FILE) catch return;
    defer sys.gpa.free(path);
    std.debug.assert(path.len > FILE.len);
    durable.sweep(sys, path);
}

pub fn load(sys: Sys) Record {
    const path = paths.file(sys, .data, FILE) catch return .{};
    defer sys.gpa.free(path);
    return read_record(sys, path) orelse .{};
}

fn read_record(sys: Sys, path: []const u8) ?Record {
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, READ_LIMIT) catch |err| {
        if (err != error.FileNotFound) log.warn("can't read {s}: {s}; the highest seq seen is lost", .{ FILE, @errorName(err) });
        return null;
    };
    defer sys.gpa.free(bytes);
    return decode_checked(bytes, sys.gpa) orelse {
        log.warn("{s} is damaged; the highest seq seen is lost", .{FILE});
        return null;
    };
}

// A failed write is logged and dropped: the worst case is one extra check. The seq on disk rarely
// goes down: a save keeps the higher of its own and the file's, against another Dover on this data
// or a run that started from a file it couldn't read. Two instances can still race in the few ms
// between read and rename; signatures and expiry hold either way. `r` takes the higher seq.
pub fn save(sys: Sys, r: *Record) void {
    save_impl(sys, r) catch |err| log.warn("can't write {s}: {s}", .{ FILE, @errorName(err) });
}

fn save_impl(sys: Sys, r: *Record) !void {
    const path = try paths.file(sys, .data, FILE);
    defer sys.gpa.free(path);
    if (read_record(sys, path)) |disk| {
        r.raise_seq(.stable, disk.highest_seq);
        r.raise_seq(.beta, disk.highest_seq_beta);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(sys.gpa);
    try encode(r, sys.gpa, &out);
    try durable.write(sys, path, out.items);
}

// An add-on build updates only to its own edition's artifacts, and those need an address from the
// add-on. Without the hook there is no build to offer it, and the public one is never a stand-in.
// Phones have no desktop build to update to, so only desktop builds need it.
comptime {
    if (build_options.addon and manifest.platform() != null and !stage.has_url_hook)
        @compileError("an add-on build's updater needs the add-on's update_artifact_url");
}

// This build, as the manifest names things. The channel is the setting's (State.running_as), not
// the build's: a beta build set to Stable follows Stable.
pub fn running() manifest.Running {
    return .{
        .version = build_options.version,
        .channel = .stable,
        .edition = if (build_options.addon) .addon else .community,
        .platform = manifest.platform(),
    };
}

pub fn now_s(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
}

pub const State = struct {
    // Set by init on desktop; phones never init, and every entry point is then a no-op.
    ready: bool = false,
    // Settings > About "Check for updates automatically".
    auto: bool = true,
    // Settings > About "Update channel".
    channel: manifest.Channel = .stable,
    config: feed.Config = .{},
    rec: Record = .{},
    task: zigui.Task(feed.Result) = .{},
    job: feed.Job = undefined,
    // The launch check hasn't started yet.
    launch_pending: bool = true,
    jitter_s: i64 = 0,
    // The pill's enter and exit, and the frame clock of the last tick (ui.zig).
    anim: PillAnim = .{},
    mono: f64 = 0,
    dev: bool = dev_build,
    // The check in flight was asked for by hand: only such a check shows Checking, Up to date
    // and its failure in the pill. A scheduled one speaks only when it finds an update.
    manual: bool = false,
    // What the last check by hand ended in, and when (frame time), until closed or replaced.
    flash: Flash = .none,
    flash_at: f64 = 0,
    // A download in progress (0-1), and a verified build waiting for a restart.
    progress: ?f32 = null,
    staged: bool = false,
    staged_closed: bool = false,
    // Settings > About "Download updates automatically".
    auto_download: bool = true,
    // Where this Dover runs from, and whether it can replace itself there.
    where: install.Install = .{},
    // <cache>/update, where downloads and stages live.
    root: Path = .{},
    dl_task: zigui.Task(stage.Result) = .{},
    dl_job: stage.Job = undefined,
    // How the last download ended, for the status line and the pill; none when it went well.
    dl_last: stage.Result = .{},
    // No download starts on its own until the next check lands or the user asks: set after a
    // failure, so a broken download isn't retried in a loop.
    dl_hold: bool = false,
    // The download in flight is for a channel left since: it was asked to stop, and whatever it
    // leaves is deleted when it lands.
    discard: bool = false,
    // Deleting old stages and a replaced install, off the UI thread.
    chores_task: zigui.Task(bool) = .{},
    chores: Chores = undefined,
    // Probation: the frame clock of this build's first frame.
    first_frame: ?f64 = null,
    // The apply step was started for this quit; nothing else may start it again.
    handed_off: bool = false,
    // Restart to Update waits, until this frame time, for a stopping collection run.
    restart_by: ?f64 = null,
    // Debug builds only: DOVER_UPDATE_PILL forces a pill state for screenshots (ui.zig).
    forced: ?Pill = null,
    // The upgrade's sign-in, and the short link it brought for the next download.
    signin: upgrade.Flow = .{},
    // Upgrade was pressed: the sign-in opens once a check found the add-on's build.
    sign_in_wanted: bool = false,
    link_buf: [upgrade.URL_MAX]u8 = undefined,
    link_len: usize = 0,

    pub fn init(st: *State, sys: Sys, auto: bool, auto_download: bool, channel: manifest.Channel) void {
        st.* = .{ .auto = auto, .auto_download = auto_download, .channel = channel };
        st.config = feed.config_from_env(sys);
        sweep_temps(sys);
        st.rec = load(sys);
        var rnd: [8]u8 = undefined;
        sys.io.random(&rnd);
        st.jitter_s = @intCast(std.mem.readInt(u32, rnd[0..4], .little) % @as(u32, @intCast(JITTER_S)));
        var dirty = false;
        if (st.rec.bucket == NO_BUCKET) {
            st.rec.bucket = @intCast(std.mem.readInt(u32, rnd[4..8], .little) % 100);
            dirty = true;
        }
        // An upgrade chosen by another build, or one whose build was rolled back, is over.
        if (st.rec.upgraded.len > 0 and (!st.upgrading() or std.mem.eql(u8, st.rec.upgraded.get(), st.rec.bad.get()))) {
            st.rec.upgraded = .{};
            dirty = true;
        }
        // An offer this build already has (it was installed by hand since), or one that was rolled
        // back, is no offer.
        if (st.rec.offer.len > 0 and (!st.offerable(st.rec.offer.get()) or std.mem.eql(u8, st.rec.offer.get(), st.rec.bad.get()))) {
            st.rec.offer = .{};
            st.rec.art = .{};
            if (st.rec.last == .available) st.rec.last = .up_to_date;
            dirty = true;
        }
        // The channel was changed while Dover wasn't running: what the other one offered goes, and
        // its stage with the start's chores.
        if (st.rec.channel != st.channel) {
            st.leave_channel();
            dirty = true;
        }
        if (dirty) save(sys, &st.rec);
        st.where = install.current(sys.io);
        if (paths.dir(sys, .cache)) |cache| {
            defer sys.gpa.free(cache);
            var buf: [install.MAX_PATH]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{s}/update", .{cache})) |r| _ = st.root.set(r) else |_| {}
        } else |err| log.warn("cache dir: {s}; updates won't download", .{@errorName(err)});
        st.refresh_staged(sys.io);
        // An upgrade that staged nothing ends with the run that started it: its sign-in and link
        // don't outlive the process, and this build goes back to the Community feed.
        if (st.upgrading() and !st.staged) {
            st.mark_upgrade(false);
            save(sys, &st.rec);
        }
        st.ready = true;
        std.debug.assert(st.rec.bucket < 100);
    }

    // Checks can run: not turned off on this machine, and this build trusts a key.
    pub fn configured(st: *const State) bool {
        return st.ready and !st.config.disabled and st.config.trusted().len > 0;
    }

    pub fn busy(st: *State) bool {
        return st.task.busy();
    }

    // Check for updates by hand: in a development build only against a feed set for testing.
    pub fn manual_ok(st: *const State) bool {
        return st.configured() and (!st.dev or st.config.base_overridden);
    }

    // Seconds until the next automatic check is due, or null when none is planned.
    pub fn wait_s(st: *State, now: i64) ?i64 {
        if (!st.configured() or st.dev or !st.auto or st.busy()) return null;
        if (st.launch_pending) {
            const last = st.rec.last_check;
            if (last == 0 or last > now or now - last > LAUNCH_GAP_S) return 0;
        }
        // A clock set back must not push the next check out by the difference.
        const base = @min(st.rec.last_check, now);
        return @max(0, base + PERIOD_S + st.jitter_s - now);
    }

    pub fn start(st: *State, sys: Sys, now: i64) void {
        std.debug.assert(st.configured());
        std.debug.assert(!st.busy());
        std.debug.assert(st.rec.bucket < 100);
        st.launch_pending = false;
        st.job = .{
            .sys = sys,
            .config = &st.config,
            .running = st.running_as(),
            .local = .{ .highest_seq = st.rec.seq_of(st.channel), .bucket = st.rec.bucket },
            .now = now,
        };
        st.job.cancel.reset();
        zigui.background.submit(&st.task, &st.job, feed.run);
    }

    // Lands a finished check, if there is one. `mono` is the frame clock, for the pill's timing.
    pub fn land(st: *State, sys: Sys, now: i64, mono: f64) bool {
        const res = st.task.poll() orelse return false;
        st.take(&res, st.job.running.edition, now, mono);
        save(sys, &st.rec);
        return true;
    }

    // A check of a channel left while it ran, or of the edition before an upgrade was chosen, is
    // dropped but for its seq; the next frame checks the one wanted now.
    fn take(st: *State, res: *const feed.Result, edition_checked: manifest.Edition, now: i64, mono: f64) void {
        if (res.channel != st.channel or edition_checked != st.edition()) {
            st.rec.raise_seq(res.channel, res.seq);
            st.manual = false;
            return;
        }
        st.apply(res, now, mono);
    }

    // Settings > About "Update channel". What the old channel offered goes: a download in flight
    // is stopped, and its files and any stage are deleted, so nothing from it installs at quit.
    // Then a check of the new channel is due at once.
    pub fn set_channel(st: *State, sys: Sys, ch: manifest.Channel) void {
        if (ch == st.channel) return;
        st.channel = ch;
        if (!st.ready) return;
        st.leave_channel();
        save(sys, &st.rec);
        if (!st.downloading()) st.start_chores(sys.io, "");
    }

    fn leave_channel(st: *State) void {
        const r = &st.rec;
        r.channel = st.channel;
        r.offer = .{};
        r.offer_critical = false;
        r.art = .{};
        r.last = .none;
        r.reason = .none;
        r.status = 0;
        // No check of this channel yet: the schedule makes the next one due now.
        r.last_check = 0;
        // Failures counted under the other channel's seq end with this channel's first manifest.
        r.fails_seq = 0;
        st.staged = false;
        st.staged_closed = false;
        st.progress = null;
        st.dl_last = .{};
        st.dl_hold = false;
        st.flash = .none;
        if (st.downloading()) {
            st.dl_job.cancel.request();
            st.discard = true;
        }
        std.debug.assert(st.offer() == null and !st.staged);
    }

    // The edition this install updates to: its own, or the add-on one once this Community build
    // chose to upgrade. An add-on build whose license ended stays on its own edition.
    pub fn edition(st: *const State) manifest.Edition {
        if (st.upgrading()) return .addon;
        return running().edition;
    }

    pub fn running_as(st: *const State) manifest.Running {
        var r = running();
        r.edition = st.edition();
        r.channel = st.channel;
        r.upgrade = st.upgrading();
        return r;
    }

    // This Community build chose to upgrade to the add-on edition and hasn't been replaced yet.
    pub fn upgrading(st: *const State) bool {
        return running().edition == .community and st.rec.upgraded.len > 0 and std.mem.eql(u8, st.rec.upgraded.get(), build_options.version);
    }

    // A version worth staging: a newer one, or during an upgrade the add-on build of this one.
    pub fn offerable(st: *const State, v: []const u8) bool {
        if (newer_than_running(v)) return true;
        if (!st.upgrading() or !manifest.valid_semver(v)) return false;
        return manifest.order(v, running().version) == .eq;
    }

    // Upgrade, in Settings > About: from now on this build updates to the add-on edition, starting
    // with the add-on build of the newest version, this one included. What the Community feed
    // offered goes, with its download and stage, and a check of the add-on's build is due at once.
    pub fn choose_upgrade(st: *State, sys: Sys) void {
        st.mark_upgrade(true);
        st.drop_files(sys.io);
        save(sys, &st.rec);
    }

    // Cancel, while an upgrade waits or fails: back to the Community feed.
    pub fn cancel_upgrade(st: *State, sys: Sys) void {
        if (!st.upgrading()) return;
        st.mark_upgrade(false);
        st.drop_files(sys.io);
        save(sys, &st.rec);
    }

    fn mark_upgrade(st: *State, on: bool) void {
        std.debug.assert(running().edition == .community);
        std.debug.assert(build_options.version.len <= MAX_VERSION);
        if (on) st.rec.upgraded.set(build_options.version) else st.rec.upgraded = .{};
        st.clear_offer();
        std.debug.assert(st.upgrading() == on);
    }

    // A download in flight stops and leaves nothing staged; any stage goes with the chores.
    fn drop_files(st: *State, io: std.Io) void {
        if (st.downloading()) {
            st.dl_job.cancel.request();
            st.discard = true;
        } else st.start_chores(io, "");
    }

    fn clear_offer(st: *State) void {
        const r = &st.rec;
        r.offer = .{};
        r.offer_critical = false;
        r.art = .{};
        r.last = .none;
        r.last_check = 0;
        st.staged = false;
        st.staged_closed = false;
        st.progress = null;
        st.dl_last = .{};
        st.dl_hold = false;
        st.flash = .none;
        st.link_len = 0;
    }

    // An upgrade's build has a key the hub turns into a link for this account; it downloads once
    // the sign-in brought that link.
    pub fn needs_link(st: *const State) bool {
        return st.upgrading() and !stage.has_url_hook and st.link_len == 0;
    }

    pub fn set_link(st: *State, url: []const u8) bool {
        if (url.len == 0 or url.len > st.link_buf.len) return false;
        @memcpy(st.link_buf[0..url.len], url);
        st.link_len = url.len;
        return true;
    }

    pub fn apply(st: *State, res: *const feed.Result, now: i64, mono: f64) void {
        defer st.manual = false;
        // A newer manifest may hold a fixed build: earlier failures no longer stop a download,
        // and a check that got through ends the hold of a failed one.
        if (res.outcome != .failed) {
            st.dl_hold = false;
            if (res.seq > st.rec.fails_seq) st.rec.fails = 0;
        }
        if (st.manual) {
            st.flash = switch (res.outcome) {
                .up_to_date => .up_to_date,
                .failed => .failed,
                // Asked for by hand: show the offer again even if its pill was closed before.
                .available => blk: {
                    st.rec.dismissed = .{};
                    break :blk .none;
                },
            };
            st.flash_at = mono;
        }
        // A check that got through, by hand or not, ends an earlier failure's notice.
        if (res.outcome != .failed and st.flash == .failed) st.flash = .none;
        std.debug.assert(res.channel == st.channel);
        const r = &st.rec;
        r.last_check = now;
        r.raise_seq(res.channel, res.seq);
        r.reason = res.reason;
        r.status = res.status;
        switch (res.outcome) {
            .up_to_date => {
                r.last = .up_to_date;
                r.offer = .{};
                r.offer_critical = false;
            },
            .available => if (std.mem.eql(u8, res.version(), r.bad.get())) {
                // Rolled back once: never offered again.
                r.last = .up_to_date;
                r.offer = .{};
                r.art = .{};
                r.offer_critical = false;
            } else {
                // A release past the bad one clears the mark.
                if (r.bad.len > 0 and manifest.valid_semver(r.bad.get()) and manifest.order(res.version(), r.bad.get()) == .gt) r.bad = .{};
                r.last = .available;
                r.offer.set(res.version());
                r.offer_critical = res.critical;
                r.art = .{};
                if (res.art_len > 0) {
                    @memcpy(r.art.buf[0..res.art_len], res.art_buf[0..res.art_len]);
                    r.art.len = res.art_len;
                    r.art.size = res.art_size;
                    r.art.sha256 = res.art_sha256;
                }
            },
            .failed => r.last = .failed,
        }
    }

    // What the floating pill shows now. `mono` is the frame clock.
    pub fn pill(st: *State, mono: f64) Pill {
        if (!st.ready or st.config.disabled) return .hidden;
        if (st.forced) |p| return p;
        if (st.staged and !st.staged_closed) return .ready;
        if (st.progress != null and !st.staged_closed) return .downloading;
        if (st.manual and st.task.state() != .idle) return .checking;
        // An upgrade's build is offered in Settings > About, where its sign-in is.
        if (st.upgrading()) return .hidden;
        if (st.rec.offer.len > 0 and !std.mem.eql(u8, st.rec.offer.get(), st.rec.dismissed.get()))
            return if (st.dl_last.reason == .edition_ended) .edition_ended else .available;
        if (st.flash == .failed) return .failed;
        if (st.flash == .up_to_date and mono - st.flash_at < UP_TO_DATE_S) return .up_to_date;
        return .hidden;
    }

    // The pill's close: hides what it shows until that changes, or for an offer, until a newer
    // version. Returns true when the record changed and wants saving.
    pub fn close_pill(st: *State, mono: f64) bool {
        switch (st.pill(mono)) {
            .hidden, .checking => return false,
            .up_to_date, .failed => st.flash = .none,
            .available, .edition_ended => {
                st.rec.dismissed = st.rec.offer;
                return true;
            },
            .downloading, .ready => st.staged_closed = true,
        }
        st.forced = null;
        return false;
    }

    // Stop a check or a download in flight at quit: its socket is shut so the job returns at once.
    // A cut download resumes from its bytes at the next start.
    pub fn shutdown(st: *State) void {
        if (!st.ready) return;
        if (st.busy()) st.job.cancel.request();
        if (st.dl_task.busy()) st.dl_job.cancel.request();
    }

    // This install can stage an update and swap it in: a platform with an apply step, a folder
    // Dover may write, and a cache folder for the stage.
    pub fn can_stage(st: *const State) bool {
        return install.supported and st.where.can_update() and st.root.len > 0;
    }

    // The offered version failed MAX_FAILS times in a way a retry would repeat.
    pub fn blocked(st: *const State) bool {
        const v = st.offer() orelse return false;
        return st.rec.fails >= MAX_FAILS and std.mem.eql(u8, st.rec.fails_version.get(), v);
    }

    // The offer can be downloaded in the app (else Download opens the website).
    pub fn downloadable(st: *const State) bool {
        return st.offer() != null and st.can_stage() and st.rec.art.present() and !st.blocked();
    }

    pub fn downloading(st: *State) bool {
        return st.dl_task.busy();
    }

    // A download should start on its own now.
    pub fn want_download(st: *State) bool {
        if (!(st.auto_download or st.upgrading()) or st.dl_hold or st.staged or st.downloading()) return false;
        if (st.needs_link()) return false;
        // Chores may be deleting the stage folder a download would write into.
        if (st.chores_task.busy()) return false;
        return st.downloadable();
    }

    pub fn start_download(st: *State, sys: Sys) void {
        std.debug.assert(st.downloadable());
        std.debug.assert(!st.downloading());
        const v = st.offer().?;
        st.dl_job = .{ .sys = sys };
        st.dl_job.edition = st.edition();
        if (st.dl_job.edition != .community) {
            const data = paths.dir(sys, .data) catch |err| {
                log.warn("update {s}: data folder: {s}", .{ v, @errorName(err) });
                st.dl_hold = true;
                return;
            };
            defer sys.gpa.free(data);
            st.dl_job.set_data_dir(data) catch {
                log.warn("update {s}: the data folder's path is too long", .{v});
                st.dl_hold = true;
                return;
            };
        }
        st.dl_job.set(st.root.get(), v, st.config.base(), st.rec.art.loc(), st.rec.art.size, st.rec.art.sha256, st.where.path()) catch {
            log.warn("update {s}: a path is too long to stage it", .{v});
            st.dl_hold = true;
            return;
        };
        if (st.upgrading() and st.link_len > 0) {
            // One link, one download: a retry signs in again for a fresh one.
            st.dl_job.set_link(st.link_buf[0..st.link_len]) catch unreachable;
            st.link_len = 0;
        }
        st.dl_last = .{};
        st.dl_hold = false;
        st.staged_closed = false;
        st.progress = 0;
        zigui.background.submit(&st.dl_task, &st.dl_job, stage.run);
    }

    // The download's progress while it runs, from the bytes on disk.
    pub fn track(st: *State) void {
        if (!st.downloading()) return;
        const size = st.dl_job.size;
        std.debug.assert(size > 0);
        const done = @min(st.dl_job.done.load(.acquire), size);
        st.progress = @floatCast(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(size)));
    }

    // Lands a finished download, if there is one. Returns true when the record changed.
    pub fn land_download(st: *State, io: std.Io) bool {
        const res = st.dl_task.poll() orelse return false;
        st.progress = null;
        if (st.discard) {
            st.discard = false;
            st.dl_last = .{};
            st.refresh_staged(io);
            st.start_chores(io, "");
            return false;
        }
        if (res.ok()) {
            st.dl_last = .{};
            st.refresh_staged(io);
            return false;
        }
        st.dl_last = res;
        st.dl_hold = true;
        if (!res.reason.counts()) return false;
        st.count_failure();
        return true;
    }

    pub fn count_failure(st: *State) void {
        const v = st.offer() orelse return;
        const r = &st.rec;
        if (!std.mem.eql(u8, r.fails_version.get(), v)) {
            r.fails = 0;
            r.fails_version.set(v);
        }
        r.fails = @min(r.fails + 1, MAX_FAILS);
        r.fails_seq = r.highest_seq;
    }

    pub fn refresh_staged(st: *State, io: std.Io) void {
        st.staged = false;
        const v = st.offer() orelse return;
        if (!st.can_stage() or !st.offerable(v)) return;
        st.staged = stage.ready_payload(io, st.root.get(), v, &.{}) != null;
    }

    // The complete stage for the offer, or null.
    pub fn stage_dir(st: *const State, buf: []u8) ?[]const u8 {
        if (!st.staged) return null;
        return stage.stage_dir_of(st.root.get(), st.offer() orelse return null, buf);
    }

    // At start: old stages go, and a replaced install left by a healthy update.
    pub fn start_chores(st: *State, io: std.Io, old: []const u8) void {
        if (st.root.len == 0 or st.chores_task.busy()) return;
        st.set_chores(io, old);
        zigui.background.submit(&st.chores_task, &st.chores, Chores.run);
    }

    fn set_chores(st: *State, io: std.Io, old: []const u8) void {
        st.chores = .{ .io = io };
        st.chores.root = st.root;
        if (st.offer()) |v| st.chores.keep.set(v);
        if (old.len > 0) _ = st.chores.old.set(old);
    }

    pub fn on_probation(st: *const State) bool {
        const r = &st.rec;
        return !r.healthy and r.applied.len > 0 and std.mem.eql(u8, r.applied.get(), running().version);
    }

    // A clean quit of a build on probation that drew its first frame: it started fine, and two
    // quick quits must not read as two failed starts. A crash before the first frame never gets
    // here, so it still counts toward the rollback.
    pub fn quit_healthy(st: *State, sys: Sys) void {
        if (!st.ready or !st.on_probation() or st.first_frame == null) return;
        st.mark_healthy_now(sys, true);
    }

    // This build drew its first frame and stayed up: the update took. The replaced install and
    // the stages go.
    pub fn mark_healthy(st: *State, sys: Sys) void {
        st.mark_healthy_now(sys, false);
    }

    // `inline_chores`: at quit, the deletions run here, as a background job may not finish.
    fn mark_healthy_now(st: *State, sys: Sys, inline_chores: bool) void {
        std.debug.assert(st.on_probation());
        const r = &st.rec;
        r.healthy = true;
        r.starts = 0;
        var buf: [install.MAX_PATH + 8]u8 = undefined;
        const old = std.fmt.bufPrint(&buf, "{s}.old", .{r.install.get()}) catch "";
        // The offer was this very build; nothing of it needs keeping.
        r.offer = .{};
        r.art = .{};
        if (r.last == .available) r.last = .up_to_date;
        const old_path = if (r.install.len > 0) old else "";
        if (!inline_chores) {
            st.start_chores(sys.io, old_path);
        } else if (st.root.len > 0 and !st.chores_task.busy()) {
            st.set_chores(sys.io, old_path);
            _ = st.chores.run(&.{});
        } else if (old_path.len > 0) std.Io.Dir.cwd().deleteTree(sys.io, old_path) catch {};
        r.applied = .{};
        r.install = .{};
        save(sys, r);
        log.info("this update is healthy", .{});
    }

    // The newer version to offer, if any.
    pub fn offer(st: *const State) ?[]const u8 {
        if (!st.ready or st.config.disabled or st.rec.offer.len == 0) return null;
        return st.rec.offer.get();
    }

    pub fn status_line(st: *State, buf: []u8) []const u8 {
        if (st.config.disabled) return "Updates are managed by your organization";
        if (st.config.trusted().len == 0) return "Updates aren't configured in this build";
        if (st.dev and !st.config.base_overridden) return "Updates are off in development builds";
        // An upgrade's download and restart show in its own row.
        if (st.upgrading()) return if (st.busy()) "Checking\u{2026}" else st.last_line(buf);
        if (st.downloading()) {
            const pct: u32 = @intFromFloat(@round((st.progress orelse 0) * 100));
            return std.fmt.bufPrint(buf, "Downloading {s} ({d}%)", .{ st.dl_job.version(), pct }) catch "Downloading the update";
        }
        if (st.busy()) return "Checking\u{2026}";
        if (st.offer()) |v| {
            if (st.staged) return std.fmt.bufPrint(buf, "{s} is ready to install", .{v}) catch "The update is ready to install";
            if (st.dl_last.reason == .no_space or st.dl_last.reason == .no_url or st.dl_last.reason == .edition_ended) return stage.reason_text(st.dl_last, buf);
            if (!st.dl_last.ok() and st.dl_last.reason != .canceled) {
                var rb: [96]u8 = undefined;
                const why = stage.reason_text(st.dl_last, &rb);
                return std.fmt.bufPrint(buf, "Couldn't download {s}: {s}", .{ v, why }) catch "Couldn't download the update";
            }
        }
        return st.last_line(buf);
    }

    fn last_line(st: *State, buf: []u8) []const u8 {
        return switch (st.rec.last) {
            .none => "Not checked yet",
            .up_to_date => "Dover is up to date",
            .available => std.fmt.bufPrint(buf, "{s} is available", .{st.rec.offer.get()}) catch "An update is available",
            .failed => blk: {
                var rb: [64]u8 = undefined;
                const why = feed.reason_text(st.rec.reason, st.rec.status, &rb);
                break :blk std.fmt.bufPrint(buf, "Couldn't check: {s}", .{why}) catch "Couldn't check for updates";
            },
        };
    }
};

// Deleting what an update left behind: stages of versions no longer offered or older than
// stage.STALE_S, and the install a healthy update replaced.
pub const Chores = struct {
    io: std.Io,
    root: Path = .{},
    keep: Text = .{},
    old: Path = .{},

    pub fn run(c: *Chores, cancel: *const zigui.background.Cancel) ?bool {
        _ = cancel;
        if (c.old.len > 0) {
            std.Io.Dir.cwd().deleteTree(c.io, c.old.get()) catch |err| log.warn("can't delete {s}: {s}", .{ tail(c.old.get()), @errorName(err) });
        }
        stage.prune(c.io, c.root.get(), if (c.keep.len > 0) c.keep.get() else null, now_s(c.io));
        return true;
    }
};

fn newer_than_running(v: []const u8) bool {
    const run = running().version;
    if (!manifest.valid_semver(v) or !manifest.valid_semver(run)) return false;
    return manifest.order(v, run) == .gt;
}

const testing = std.testing;
const test_dir = @import("../../store/test_dir.zig");

test "a record round-trips through its file, and junk values fall back" {
    var r: Record = .{ .last_check = 1_797_000_000, .highest_seq = 42, .bucket = 7, .last = .failed, .reason = .http_status, .status = 503, .offer_critical = true };
    r.offer.set("2.1.0");
    r.dismissed.set("2.0.5");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encode(&r, testing.allocator, &out);
    const back = decode(out.items, testing.allocator);
    try testing.expectEqual(r.last_check, back.last_check);
    try testing.expectEqual(r.highest_seq, back.highest_seq);
    try testing.expectEqual(r.bucket, back.bucket);
    try testing.expectEqual(Last.failed, back.last);
    try testing.expectEqual(feed.Reason.http_status, back.reason);
    try testing.expectEqual(@as(u16, 503), back.status);
    try testing.expectEqualStrings("2.1.0", back.offer.get());
    try testing.expect(back.offer_critical);
    try testing.expectEqualStrings("2.0.5", back.dismissed.get());

    const junk = decode("bucket = 100\nhighest_seq = -5\nlast_result = \"maybe\"\noffer = \"../x\"\nlast_status = 70000\n", testing.allocator);
    try testing.expectEqual(NO_BUCKET, junk.bucket);
    try testing.expectEqual(@as(u64, 0), junk.highest_seq);
    try testing.expectEqual(Last.none, junk.last);
    try testing.expectEqual(@as(u8, 0), junk.offer.len);
    try testing.expectEqual(@as(u16, 0), junk.status);
    try testing.expectEqual(Last.none, decode("last_result = \"available\"\n", testing.allocator).last);
    const broken = decode("not toml [", testing.allocator);
    try testing.expectEqual(@as(i64, 0), broken.last_check);
    try testing.expectEqual(NO_BUCKET, broken.bucket);
}

test "the rollout bucket is picked once and kept" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    var dbuf: [128]u8 = undefined;
    const home = test_dir.path(testing.io, "update-state", &dbuf);
    defer std.Io.Dir.cwd().deleteTree(testing.io, home) catch {};
    var line: [300]u8 = undefined;
    const kv = try std.fmt.bufPrintSentinel(&line, "DOVER_HOME={s}", .{home}, 0);
    const vars = [_:null]?[*:0]const u8{kv.ptr};
    const sys: Sys = .{ .gpa = testing.allocator, .io = testing.io, .env = .{ .block = .{ .slice = &vars } } };
    var a: State = .{};
    a.init(sys, true, true, .stable);
    try testing.expect(a.rec.bucket < 100);
    try testing.expectEqual(a.rec.bucket, load(sys).bucket);
    for (0..3) |_| {
        var b: State = .{};
        b.init(sys, true, true, .stable);
        try testing.expectEqual(a.rec.bucket, b.rec.bucket);
    }
}

test "a save never lowers the seq on disk, survives a damaged file, and leaves no temp file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    var dbuf: [128]u8 = undefined;
    const home = test_dir.path(testing.io, "update-save", &dbuf);
    defer std.Io.Dir.cwd().deleteTree(testing.io, home) catch {};
    var line: [300]u8 = undefined;
    const kv = try std.fmt.bufPrintSentinel(&line, "DOVER_HOME={s}", .{home}, 0);
    const vars = [_:null]?[*:0]const u8{kv.ptr};
    const sys: Sys = .{ .gpa = testing.allocator, .io = testing.io, .env = .{ .block = .{ .slice = &vars } } };

    var high: Record = .{ .highest_seq = 9, .bucket = 4 };
    save(sys, &high);
    try testing.expectEqual(@as(u64, 9), load(sys).highest_seq);
    // A second writer that started lower (another Dover, or a run that couldn't read the file).
    var low: Record = .{ .highest_seq = 2, .bucket = 4, .last = .up_to_date };
    save(sys, &low);
    try testing.expectEqual(@as(u64, 9), low.highest_seq);
    const back = load(sys);
    try testing.expectEqual(@as(u64, 9), back.highest_seq);
    try testing.expectEqual(Last.up_to_date, back.last);

    const path = try paths.file(sys, .data, FILE);
    defer testing.allocator.free(path);
    for ([_][]const u8{ "", "\x00\x01 not a record", "bucket = 4\n" }) |damaged| {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = damaged });
        try testing.expectEqual(@as(u64, 0), load(sys).highest_seq);
    }
    var fresh: Record = .{ .highest_seq = 3, .bucket = 1 };
    save(sys, &fresh);
    try testing.expectEqual(@as(u64, 3), load(sys).highest_seq);

    const data_dir = std.fs.path.dirname(path).?;
    var dir = try std.Io.Dir.cwd().openDir(testing.io, data_dir, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    while (try it.next(testing.io)) |e| try testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
}

test "schedule: at launch, then a day plus jitter after the last check; nothing when off" {
    var st: State = .{ .ready = true, .jitter_s = 600, .dev = false };
    st.config.key_count = 1;
    const now: i64 = 1_797_000_000;
    try testing.expectEqual(@as(?i64, 0), st.wait_s(now));
    st.launch_pending = false;
    st.rec.last_check = now;
    try testing.expectEqual(@as(?i64, PERIOD_S + 600), st.wait_s(now));
    try testing.expectEqual(@as(?i64, 0), st.wait_s(now + PERIOD_S + 600));
    try testing.expectEqual(@as(?i64, 0), st.wait_s(now + 3 * PERIOD_S));
    // The clock went back a week: the wait is a day from now, not a week and a day.
    try testing.expectEqual(@as(?i64, PERIOD_S + 600), st.wait_s(now - 7 * PERIOD_S));
    st.auto = false;
    try testing.expectEqual(@as(?i64, null), st.wait_s(now));
    st.auto = true;
    st.config.disabled = true;
    try testing.expectEqual(@as(?i64, null), st.wait_s(now));
    st.config.disabled = false;
    st.config.key_count = 0;
    try testing.expectEqual(@as(?i64, null), st.wait_s(now));
    try testing.expect(!st.configured());
}

fn result(outcome: feed.Outcome, version: []const u8, seq: u64) feed.Result {
    var r: feed.Result = .{ .outcome = outcome, .seq = seq };
    @memcpy(r.version_buf[0..version.len], version);
    r.version_len = @intCast(version.len);
    if (outcome == .failed) r.reason = .offline;
    return r;
}

test "landing a check: seq only rises, an offer survives a failure" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("Not checked yet", st.status_line(&buf));
    st.apply(&result(.available, "2.1.0", 5), 100, 0);
    try testing.expectEqualStrings("2.1.0 is available", st.status_line(&buf));
    try testing.expectEqual(@as(u64, 5), st.rec.highest_seq);
    st.apply(&result(.failed, "", 0), 300, 0);
    try testing.expectEqual(@as(u64, 5), st.rec.highest_seq);
    try testing.expectEqual(@as(i64, 300), st.rec.last_check);
    try testing.expectEqualStrings("2.1.0", st.offer().?);
    try testing.expectEqualStrings("Couldn't check: the update server couldn't be reached", st.status_line(&buf));
    st.apply(&result(.available, "2.2.0", 6), 400, 0);
    st.apply(&result(.up_to_date, "", 6), 500, 0);
    try testing.expect(st.offer() == null);
    try testing.expectEqualStrings("Dover is up to date", st.status_line(&buf));
    st.config.key_count = 0;
    try testing.expectEqualStrings("Updates aren't configured in this build", st.status_line(&buf));
    st.config.disabled = true;
    try testing.expectEqualStrings("Updates are managed by your organization", st.status_line(&buf));
    try testing.expect(st.offer() == null);
}

test "pill: a scheduled check speaks only of an offer; a check by hand shows its outcome" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    try testing.expectEqual(Pill.hidden, st.pill(0));
    // Scheduled checks: nothing for up to date or a failure.
    st.apply(&result(.up_to_date, "", 1), 100, 1);
    try testing.expectEqual(Pill.hidden, st.pill(1));
    st.apply(&result(.failed, "", 0), 200, 2);
    try testing.expectEqual(Pill.hidden, st.pill(2));
    // By hand: in flight, then up to date for a few seconds.
    st.manual = true;
    st.task.status.store(@backingInt(zigui.background.Status.running), .release);
    try testing.expectEqual(Pill.checking, st.pill(3));
    st.task.status.store(@backingInt(zigui.background.Status.idle), .release);
    st.apply(&result(.up_to_date, "", 1), 300, 10);
    try testing.expect(!st.manual);
    try testing.expectEqual(Pill.up_to_date, st.pill(10 + UP_TO_DATE_S - 0.1));
    try testing.expectEqual(Pill.hidden, st.pill(10 + UP_TO_DATE_S));
    // A failure by hand stays until closed.
    st.manual = true;
    st.apply(&result(.failed, "", 0), 400, 20);
    try testing.expectEqual(Pill.failed, st.pill(1000));
    try testing.expect(!st.close_pill(1000));
    try testing.expectEqual(Pill.hidden, st.pill(1000));
}

test "pill: a newer version found after a failed check by hand is shown, not the failure" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    st.manual = true;
    st.apply(&result(.failed, "", 0), 100, 1);
    try testing.expectEqual(Pill.failed, st.pill(2));
    st.apply(&result(.available, "2.2.0", 8), 200, 3); // the scheduled check
    try testing.expectEqual(Pill.available, st.pill(4));
    try testing.expectEqual(Flash.none, st.flash);
    try testing.expectEqualStrings("2.2.0", st.offer().?);
    // An offer known before the failure still comes first.
    st.manual = true;
    st.apply(&result(.failed, "", 0), 300, 5);
    try testing.expectEqual(Pill.available, st.pill(6));
    try testing.expect(st.close_pill(6));
    try testing.expectEqual(Pill.failed, st.pill(6));
}

test "pill: a closed offer stays closed until a newer version, or a check by hand" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    st.apply(&result(.available, "2.1.0", 5), 100, 0);
    try testing.expectEqual(Pill.available, st.pill(0));
    try testing.expect(st.close_pill(0));
    try testing.expectEqual(Pill.hidden, st.pill(0));
    st.apply(&result(.available, "2.1.0", 6), 200, 0);
    try testing.expectEqual(Pill.hidden, st.pill(0));
    st.apply(&result(.available, "2.2.0", 7), 300, 0);
    try testing.expectEqual(Pill.available, st.pill(0));
    try testing.expect(st.close_pill(0));
    st.manual = true;
    st.apply(&result(.available, "2.2.0", 7), 400, 0);
    try testing.expectEqual(Pill.available, st.pill(0));
    // Downloading and ready, and nothing at all when updates are off.
    st.progress = 0.4;
    try testing.expectEqual(Pill.downloading, st.pill(0));
    st.staged = true;
    try testing.expectEqual(Pill.ready, st.pill(0));
    _ = st.close_pill(0);
    try testing.expectEqual(Pill.available, st.pill(0));
    st.config.disabled = true;
    try testing.expectEqual(Pill.hidden, st.pill(0));
}

test "launch: a check only when the last one is over an hour old, or never ran" {
    var st: State = .{ .ready = true, .jitter_s = 600, .dev = false };
    st.config.key_count = 1;
    const now: i64 = 1_797_000_000;
    st.rec.last_check = now - LAUNCH_GAP_S - 1;
    try testing.expectEqual(@as(?i64, 0), st.wait_s(now));
    // Half an hour after the last check: the launch waits for the daily schedule.
    st.rec.last_check = now - 1800;
    try testing.expectEqual(@as(?i64, PERIOD_S + 600 - 1800), st.wait_s(now));
    st.rec.last_check = now - LAUNCH_GAP_S;
    try testing.expectEqual(@as(?i64, PERIOD_S + 600 - LAUNCH_GAP_S), st.wait_s(now));
    // A last check stamped in the future (a clock set back) is not trusted to skip the launch.
    st.rec.last_check = now + 7 * PERIOD_S;
    try testing.expectEqual(@as(?i64, 0), st.wait_s(now));
    st.rec.last_check = 0;
    try testing.expectEqual(@as(?i64, 0), st.wait_s(now));
}

test "development builds never check on their own, and by hand only against a test feed" {
    var st: State = .{ .ready = true, .dev = true };
    st.config.key_count = 1;
    var buf: [128]u8 = undefined;
    try testing.expectEqual(@as(?i64, null), st.wait_s(1_797_000_000));
    try testing.expect(!st.manual_ok());
    try testing.expectEqualStrings("Updates are off in development builds", st.status_line(&buf));
    st.config.base_overridden = true;
    try testing.expectEqual(@as(?i64, null), st.wait_s(1_797_000_000));
    try testing.expect(st.manual_ok());
    try testing.expectEqualStrings("Not checked yet", st.status_line(&buf));
    st.dev = false;
    st.config.base_overridden = false;
    try testing.expect(st.manual_ok());
}

test "this build is a desktop build of its own edition and channel" {
    const r = running();
    try testing.expectEqualStrings(build_options.version, r.version);
    try testing.expectEqual(build_options.addon, r.edition == .addon);
}

test "download: three failures a retry would repeat stop the version until a newer manifest" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    st.where.where = .writable;
    _ = st.root.set("/c/update");
    var res = result(.available, "2.1.0", 5);
    res.art_len = 4;
    @memcpy(res.art_buf[0..4], "/a/x");
    res.art_size = 10;
    st.apply(&res, 100, 0);
    try testing.expectEqual(install.supported, st.want_download());
    for (0..MAX_FAILS) |_| {
        st.count_failure();
        st.dl_hold = true;
    }
    try testing.expect(st.blocked() and !st.downloadable() and !st.want_download());
    // The same manifest again: still stopped, though the hold ends.
    st.apply(&res, 200, 0);
    try testing.expect(st.blocked() and !st.want_download());
    // A newer manifest may carry a fixed build.
    res.seq = 6;
    st.apply(&res, 300, 0);
    try testing.expect(!st.blocked());
    try testing.expectEqual(install.supported, st.want_download());
    // A failure that a retry may not repeat holds until the next check, without counting.
    st.dl_hold = true;
    try testing.expect(!st.want_download());
    try testing.expectEqual(@as(u8, 0), st.rec.fails);
    st.auto_download = false;
    st.dl_hold = false;
    try testing.expect(!st.want_download());
}

test "download: no address for this edition says so, asks for a retry, and doesn't count" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    st.where.where = .writable;
    _ = st.root.set("/c/update");
    var res = result(.available, "2.1.0", 5);
    res.art_len = 4;
    @memcpy(res.art_buf[0..4], "/a/x");
    res.art_size = 10;
    st.apply(&res, 100, 0);
    st.dl_last = .{ .reason = .no_url };
    st.dl_hold = true;
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("Couldn't get the download for this edition. Try again.", st.status_line(&buf));
    try testing.expect(!stage.Reason.no_url.counts());
    try testing.expectEqual(@as(u8, 0), st.rec.fails);
}

// The edition that isn't the public one, named by the manifest.
const add_on_edition: manifest.Edition = for (std.enums.values(manifest.Edition)) |e| {
    if (e != .community) break e;
} else unreachable;

fn offered(st: *State, loc: []const u8) void {
    var res = result(.available, "2.1.0", 5);
    res.art_len = @intCast(loc.len);
    @memcpy(res.art_buf[0..loc.len], loc);
    res.art_size = 10;
    st.apply(&res, 100, 0);
}

test "edition ended: the pill and status offer renewal, closing it waits for a newer version" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    st.where.where = .writable;
    _ = st.root.set("/c/update");
    offered(&st, "2.1.0/x.zip");
    try testing.expectEqual(Pill.available, st.pill(0));
    st.dl_last = .{ .reason = .edition_ended };
    st.dl_hold = true;
    try testing.expectEqual(Pill.edition_ended, st.pill(0));
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("Your license has ended. Renew it to keep getting updates.", st.status_line(&buf));
    try testing.expect(!stage.Reason.edition_ended.counts());
    try testing.expectEqual(@as(u8, 0), st.rec.fails);
    // The build stays on its own edition.
    try testing.expectEqual(running().edition, st.edition());
    try testing.expect(!st.want_download());
    try testing.expect(st.close_pill(0));
    try testing.expectEqual(Pill.hidden, st.pill(0));
}

test "upgrade: a Community build follows the add-on feed, same version included, and downloads only with the hub's link" {
    if (running().edition != .community) return error.SkipZigTest;
    var st: State = .{ .ready = true, .dev = false, .auto_download = false };
    st.where.where = .writable;
    _ = st.root.set("/c/update");
    offered(&st, "/v1/artifacts/9.9.9/dover-9.9.9-linux-x86_64.tar.gz");
    st.mark_upgrade(true);
    try testing.expect(st.upgrading());
    try testing.expectEqual(manifest.Edition.addon, st.edition());
    try testing.expect(st.running_as().upgrade);
    try testing.expectEqual(manifest.Edition.addon, st.running_as().edition);
    // What the Community feed offered is gone.
    try testing.expect(st.offer() == null and !st.rec.art.present() and st.rec.last == .none);
    // The add-on build of this very version may be staged, an older one never.
    try testing.expect(st.offerable(build_options.version));
    try testing.expect(!st.offerable("0.0.0-a"));

    // A check finds the add-on build: it waits for the sign-in's link, then downloads unasked.
    offered(&st, "9.9.9/dover-addon-9.9.9-linux-x86_64.tar.gz");
    try testing.expect(st.needs_link() == !stage.has_url_hook);
    try testing.expect(!st.want_download());
    try testing.expect(st.set_link("https://r2.test/9.9.9/dover-addon-9.9.9-linux-x86_64.tar.gz?X-Amz-Expires=300"));
    try testing.expect(!st.needs_link());
    try testing.expectEqual(install.supported, st.want_download());
    try testing.expect(!st.set_link(""));
    try testing.expectEqual(Pill.hidden, st.pill(0));

    // Kept in the record for this build only; another build's choice is not this one's.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encode(&st.rec, testing.allocator, &out);
    var back: State = .{ .ready = true, .dev = false };
    back.rec = decode(out.items, testing.allocator);
    try testing.expect(back.upgrading());
    back.rec.upgraded.set("0.0.1");
    try testing.expect(!back.upgrading());
    try testing.expectEqual(manifest.Edition.community, back.edition());

    // Cancel: back to the Community feed, nothing of the upgrade's offer left.
    st.mark_upgrade(false);
    try testing.expect(!st.upgrading() and st.offer() == null and st.link_len == 0);
    try testing.expectEqual(manifest.Edition.community, st.edition());
}

test "download: nothing is staged where Dover can't replace itself" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    _ = st.root.set("/c/update");
    var res = result(.available, "2.1.0", 5);
    res.art_len = 4;
    @memcpy(res.art_buf[0..4], "/a/x");
    res.art_size = 10;
    st.apply(&res, 100, 0);
    for ([_]install.Where{ .read_only, .translocated, .disk_image, .not_bundled, .unsupported }) |w| {
        st.where.where = w;
        try testing.expect(!st.can_stage() and !st.downloadable() and !st.want_download());
    }
}

test "a rolled-back version is never offered again, and a newer release clears the mark" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    st.rec.bad.set("2.1.0");
    st.apply(&result(.available, "2.1.0", 5), 100, 0);
    try testing.expect(st.offer() == null);
    try testing.expectEqual(Last.up_to_date, st.rec.last);
    st.apply(&result(.available, "2.1.1", 6), 200, 0);
    try testing.expectEqualStrings("2.1.1", st.offer().?);
    try testing.expectEqual(@as(u8, 0), st.rec.bad.len);
}

fn probation_fixture(sys: Sys, home_rel: []const u8, st: *State, old: []u8) ![]const u8 {
    st.* = .{ .ready = true, .dev = false };
    try std.Io.Dir.cwd().createDirPath(sys.io, home_rel);
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const home = hb[0..try std.Io.Dir.cwd().realPathFile(sys.io, home_rel, &hb)];
    var ib: [std.fs.max_path_bytes]u8 = undefined;
    const target = try std.fmt.bufPrint(&ib, "{s}/apps/Dover.app", .{home});
    const o = try std.fmt.bufPrint(old, "{s}.old", .{target});
    try std.Io.Dir.cwd().createDirPath(sys.io, o);
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    _ = st.root.set(try std.fmt.bufPrint(&rb, "{s}/cache/update", .{home}));
    st.rec.applied.set(running().version);
    st.rec.healthy = false;
    _ = st.rec.install.set(target);
    save(sys, &st.rec);
    return o;
}

test "probation: a clean quit after the first frame marks the build healthy, so quick quits never roll it back" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    var dbuf: [128]u8 = undefined;
    const home = test_dir.path(testing.io, "update-quit-healthy", &dbuf);
    defer std.Io.Dir.cwd().deleteTree(testing.io, home) catch {};
    var line: [300]u8 = undefined;
    const kv = try std.fmt.bufPrintSentinel(&line, "DOVER_HOME={s}", .{home}, 0);
    const vars = [_:null]?[*:0]const u8{kv.ptr};
    const sys: Sys = .{ .gpa = testing.allocator, .io = testing.io, .env = .{ .block = .{ .slice = &vars } } };
    var st: State = undefined;
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const old = try probation_fixture(sys, home, &st, &ob);
    st.first_frame = 1;
    st.quit_healthy(sys);
    const back = load(sys);
    try testing.expect(back.healthy and back.applied.len == 0);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, old, .{}));
}

test "probation: a run that never drew a frame stays on probation at quit, and counts toward the rollback" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    var dbuf: [128]u8 = undefined;
    const home = test_dir.path(testing.io, "update-quit-crash", &dbuf);
    defer std.Io.Dir.cwd().deleteTree(testing.io, home) catch {};
    var line: [300]u8 = undefined;
    const kv = try std.fmt.bufPrintSentinel(&line, "DOVER_HOME={s}", .{home}, 0);
    const vars = [_:null]?[*:0]const u8{kv.ptr};
    const sys: Sys = .{ .gpa = testing.allocator, .io = testing.io, .env = .{ .block = .{ .slice = &vars } } };
    var st: State = undefined;
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const old = try probation_fixture(sys, home, &st, &ob);
    st.quit_healthy(sys);
    const back = load(sys);
    try testing.expect(!back.healthy);
    try testing.expectEqualStrings(running().version, back.applied.get());
    _ = try std.Io.Dir.cwd().statFile(testing.io, old, .{});
}

test "seq: each channel keeps its own highest, on disk too" {
    var r: Record = .{ .highest_seq = 40, .bucket = 1 };
    r.raise_seq(.beta, 5);
    r.raise_seq(.beta, 3);
    r.raise_seq(.stable, 12);
    try testing.expectEqual(@as(u64, 40), r.seq_of(.stable));
    try testing.expectEqual(@as(u64, 5), r.seq_of(.beta));
    r.channel = .beta;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encode(&r, testing.allocator, &out);
    const back = decode(out.items, testing.allocator);
    try testing.expectEqual(@as(u64, 40), back.highest_seq);
    try testing.expectEqual(@as(u64, 5), back.highest_seq_beta);
    try testing.expectEqual(manifest.Channel.beta, back.channel);
    // A record from before channels: stable, nothing seen on beta.
    const old = decode("highest_seq = 7\n", testing.allocator);
    try testing.expectEqual(manifest.Channel.stable, old.channel);
    try testing.expectEqual(@as(u64, 0), old.highest_seq_beta);
    try testing.expectEqual(manifest.Channel.stable, decode("highest_seq = 7\nchannel = \"nightly\"\n", testing.allocator).channel);
}

fn beta_result(outcome: feed.Outcome, version: []const u8, seq: u64) feed.Result {
    var r = result(outcome, version, seq);
    r.channel = .beta;
    return r;
}

test "channel: a switch drops the other channel's offer and stage, so nothing of it installs at quit" {
    if (!install.supported) return error.SkipZigTest;
    const io = testing.io;
    var dbuf: [128]u8 = undefined;
    const home = test_dir.path(io, "update-channel", &dbuf);
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    var rb: [256]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "{s}/update", .{home});
    var st: State = .{ .ready = true, .dev = false, .launch_pending = false };
    st.config.key_count = 1;
    st.where.where = .writable;
    _ = st.root.set(root);
    var res = result(.available, "2.1.0", 5);
    res.art_len = 4;
    @memcpy(res.art_buf[0..4], "/a/x");
    res.art_size = 10;
    st.take(&res, st.edition(), 100, 0);
    // A complete stage of the stable offer.
    var sb: [300]u8 = undefined;
    const sdir = stage.stage_dir_of(root, "2.1.0", &sb).?;
    try std.Io.Dir.cwd().createDirPath(io, sdir);
    var mb: [320]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&mb, "{s}/.ready", .{sdir}), .data = "2.1.0\n" ++ stage.payload_name ++ "\n" });
    st.refresh_staged(io);
    var qb: [install.MAX_PATH + 80]u8 = undefined;
    try testing.expect(st.staged and st.stage_dir(&qb) != null);

    st.channel = .beta;
    st.leave_channel();
    try testing.expect(st.offer() == null and !st.staged and st.stage_dir(&qb) == null);
    try testing.expectEqual(manifest.Channel.beta, st.rec.channel);
    try testing.expectEqual(manifest.Channel.beta, st.running_as().channel);
    try testing.expect(!st.rec.art.present());
    try testing.expectEqual(Last.none, st.rec.last);
    // The new channel's check is due at once.
    try testing.expectEqual(@as(?i64, 0), st.wait_s(1_797_000_000));
    // The start's chores keep only the offer's stage: with none, the old stage goes.
    st.set_chores(io, "");
    _ = st.chores.run(&.{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, sdir, .{}));
    st.refresh_staged(io);
    try testing.expect(!st.staged);

    // A stable check that was out during the switch lands: only its seq is kept.
    st.take(&result(.available, "2.2.0", 9), st.edition(), 200, 0);
    try testing.expect(st.offer() == null);
    try testing.expectEqual(@as(u64, 9), st.rec.seq_of(.stable));
    try testing.expectEqual(@as(i64, 0), st.rec.last_check);
    // The beta check: its own seq, which may well be below stable's.
    st.take(&beta_result(.available, "2.2.0-beta.1", 3), st.edition(), 300, 0);
    try testing.expectEqualStrings("2.2.0-beta.1", st.offer().?);
    try testing.expectEqual(@as(u64, 3), st.rec.seq_of(.beta));
    try testing.expectEqual(@as(u64, 9), st.rec.seq_of(.stable));
}

test "channel: a download for the channel left is stopped, and what it leaves isn't staged" {
    if (!install.supported) return error.SkipZigTest;
    const io = testing.io;
    var dbuf: [128]u8 = undefined;
    const home = test_dir.path(io, "update-channel-dl", &dbuf);
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    var rb: [256]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "{s}/update", .{home});
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    st.where.where = .writable;
    _ = st.root.set(root);
    var res = result(.available, "2.1.0", 5);
    res.art_len = 4;
    @memcpy(res.art_buf[0..4], "/a/x");
    res.art_size = 10;
    st.take(&res, st.edition(), 100, 0);
    // The download is running when the channel changes.
    st.dl_job = .{ .sys = .{ .gpa = testing.allocator, .io = io, .env = .empty } };
    st.dl_task.status.store(@backingInt(zigui.background.Status.running), .release);
    st.progress = 0.5;
    st.channel = .beta;
    st.leave_channel();
    try testing.expect(st.discard and st.dl_job.cancel.canceled());
    try testing.expect(st.progress == null and !st.want_download());
    // It finished its stage just before the stop took.
    var sb: [300]u8 = undefined;
    const sdir = stage.stage_dir_of(root, "2.1.0", &sb).?;
    try std.Io.Dir.cwd().createDirPath(io, sdir);
    var mb: [320]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&mb, "{s}/.ready", .{sdir}), .data = "2.1.0\n" ++ stage.payload_name ++ "\n" });
    st.dl_task.result = .{};
    st.dl_task.status.store(@backingInt(zigui.background.Status.done), .release);
    try testing.expect(!st.land_download(io));
    try testing.expect(!st.discard and !st.staged and st.dl_last.ok() and !st.dl_hold);
    while (st.chores_task.busy()) std.Thread.yield() catch {};
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, sdir, .{}));
}

test "channel: on a start with the other channel set than the record's, its offer is dropped" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    var dbuf: [128]u8 = undefined;
    const home = test_dir.path(testing.io, "update-channel-start", &dbuf);
    defer std.Io.Dir.cwd().deleteTree(testing.io, home) catch {};
    var line: [300]u8 = undefined;
    const kv = try std.fmt.bufPrintSentinel(&line, "DOVER_HOME={s}", .{home}, 0);
    const vars = [_:null]?[*:0]const u8{kv.ptr};
    const sys: Sys = .{ .gpa = testing.allocator, .io = testing.io, .env = .{ .block = .{ .slice = &vars } } };
    var rec: Record = .{ .highest_seq = 4, .bucket = 2, .last = .available, .last_check = 1_797_000_000 };
    rec.offer.set("9.0.0");
    save(sys, &rec);
    var a: State = .{};
    a.init(sys, true, true, .stable);
    try testing.expectEqualStrings("9.0.0", a.offer().?);
    var b: State = .{};
    b.init(sys, true, true, .beta);
    try testing.expect(b.offer() == null);
    try testing.expectEqual(manifest.Channel.beta, b.rec.channel);
    const disk = load(sys);
    try testing.expectEqual(manifest.Channel.beta, disk.channel);
    try testing.expectEqual(@as(usize, 0), disk.offer.len);
    try testing.expectEqual(@as(u64, 4), disk.highest_seq);
}

test "DOVER_UPDATES=off: no check, no offer, nothing staged to install, and no channel to pick" {
    var st: State = .{ .ready = true, .dev = false };
    st.config.key_count = 1;
    st.where.where = .writable;
    _ = st.root.set("/c/update");
    st.apply(&result(.available, "2.1.0", 5), 100, 0);
    try testing.expect(st.manual_ok() and st.offer() != null);
    st.config.disabled = true;
    try testing.expect(!st.configured() and !st.manual_ok());
    try testing.expectEqual(@as(?i64, null), st.wait_s(1_797_000_000));
    try testing.expect(st.offer() == null and !st.downloadable() and !st.want_download());
    st.refresh_staged(testing.io);
    var buf: [install.MAX_PATH + 80]u8 = undefined;
    try testing.expect(!st.staged and st.stage_dir(&buf) == null);
    try testing.expectEqual(Pill.hidden, st.pill(0));
    var line: [128]u8 = undefined;
    try testing.expectEqualStrings("Updates are managed by your organization", st.status_line(&line));
}
