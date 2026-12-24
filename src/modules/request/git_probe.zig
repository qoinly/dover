const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const App = @import("../../app.zig").App;
const Sys = @import("../../platform/sys.zig").Sys;
const git = @import("../sync/git.zig");

// Whether the active workspace's git history may hold others' commits (git.from_outside for a
// git workspace, git.shared_repo for one Dover treats as local). Asking means running git, too
// slow for a frame or a send, so a background job answers and the gate reads the last answer.
// A workspace switch, a sync, a reload of the tree from disk or a 30 s age asks again; until
// then the gate goes by the last answer, and with none yet the workspace counts as gated.

const MAX_AGE_NS: i96 = 30 * std.time.ns_per_s;
const SETTLE_STEPS = 30; // a send waits at most 30 x 10 ms for a first answer
const WS_MAX = 64;

const Job = struct {
    sys: Sys = undefined,
    dir_buf: [std.fs.max_path_bytes]u8 = undefined,
    dir_len: u16 = 0,
    home_buf: [std.fs.max_path_bytes]u8 = undefined,
    home_len: u16 = 0,
    git_workspace: bool = false,
    ws_buf: [WS_MAX]u8 = undefined,
    ws_len: u8 = 0,
};

pub const State = struct {
    task: zigui.Task(bool) = .{},
    job: Job = .{},
    // The last answer published, for the workspace it was for and when it came.
    ws_buf: [WS_MAX]u8 = undefined,
    ws_len: u8 = 0,
    answer: bool = true,
    at_ns: i96 = 0,
    stale: bool = true,

    fn ws(self: *const State) []const u8 {
        return self.ws_buf[0..self.ws_len];
    }
};

fn work(job: *Job, _: *const zigui.background.Cancel) ?bool {
    std.debug.assert(job.dir_len > 0);
    const dir = job.dir_buf[0..job.dir_len];
    if (job.git_workspace) return git.from_outside(job.sys, dir);
    return git.shared_repo(job.sys, dir, job.home_buf[0..job.home_len]);
}

fn now_ns(app: *App) i96 {
    return std.Io.Timestamp.now(app.sys.io, .awake).nanoseconds;
}

// The gate's answer: the last one for this workspace (asking again when it is stale), or, with
// none for it yet, gated.
pub fn shared(app: *App) bool {
    const s = &app.git_probe;
    const ws = app.workspace_id();
    const known = s.ws_len > 0 and std.mem.eql(u8, s.ws(), ws);
    if (!known or s.stale or now_ns(app) - s.at_ns > MAX_AGE_NS) ask(app);
    return if (known) s.answer else true;
}

// Before a send: give a first answer for this workspace a moment (bounded), so a local
// workspace doesn't ask about its files only because the probe hadn't come back yet.
pub fn settle(app: *App) void {
    const s = &app.git_probe;
    const ws = app.workspace_id();
    var step: u32 = 0;
    while (step < SETTLE_STEPS) : (step += 1) {
        land(app);
        if (s.ws_len > 0 and std.mem.eql(u8, s.ws(), ws)) return;
        if (!s.task.busy()) ask(app);
        std.Io.sleep(app.sys.io, std.Io.Duration.fromMilliseconds(10), .awake) catch return;
    }
    std.debug.assert(step == SETTLE_STEPS);
}

// A workspace just opened (startup, a switch): ask now, so its first send, preview or run
// finds an answer instead of waiting for one.
pub fn warm(app: *App) void {
    app.git_probe.stale = true;
    ask(app);
}

// The answer may have changed (a sync, the tree reloaded from disk): ask again, keeping the
// last answer meanwhile.
pub fn invalidate(app: *App) void {
    app.git_probe.stale = true;
    ask(app);
}

// Start a job for the active workspace, unless one is out (poll asks again if it went stale).
fn ask(app: *App) void {
    const s = &app.git_probe;
    if (s.task.busy()) return;
    const e = app.registry.active_entry() orelse return;
    const dir = e.path.slice();
    const ws = app.workspace_id();
    if (dir.len == 0 or dir.len > s.job.dir_buf.len or ws.len == 0 or ws.len > WS_MAX) return;
    @memcpy(s.job.dir_buf[0..dir.len], dir);
    s.job.dir_len = @intCast(dir.len);
    @memcpy(s.job.ws_buf[0..ws.len], ws);
    s.job.ws_len = @intCast(ws.len);
    s.job.git_workspace = app.sync_method == .git;
    s.job.home_len = 0;
    const key = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    if (app.sys.env.getAlloc(app.sys.gpa, key)) |home| {
        defer app.sys.gpa.free(home);
        if (home.len <= s.job.home_buf.len) {
            @memcpy(s.job.home_buf[0..home.len], home);
            s.job.home_len = @intCast(home.len);
        }
    } else |_| {}
    s.job.sys = app.sys;
    s.stale = false;
    zigui.background.submit(&s.task, &s.job, work);
}

// Top of frame: publish a finished answer; one that says gated is also kept as a mark.
pub fn land(app: *App) void {
    const s = &app.git_probe;
    const answer = s.task.poll() orelse return;
    const job_ws = s.job.ws_buf[0..s.job.ws_len];
    std.debug.assert(job_ws.len > 0);
    @memcpy(s.ws_buf[0..job_ws.len], job_ws);
    s.ws_len = s.job.ws_len;
    s.answer = answer;
    s.at_ns = now_ns(app);
    if (answer) app.file_consent.mark_fed(app.sys.io, job_ws);
    // A switch or an invalidate while it ran: that answer is for an older question.
    if (s.stale or !std.mem.eql(u8, job_ws, app.workspace_id())) ask(app);
}
