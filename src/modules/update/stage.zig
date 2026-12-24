const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const addon = @import("addon");
const Sys = @import("../../platform/sys.zig").Sys;
const http = @import("../../net/http/http.zig");
const conn = @import("../../net/http/conn.zig");
const archive = @import("archive.zig");
const install = @import("install.zig");
const manifest = @import("manifest.zig");
const durable = @import("../../platform/durable.zig");

// Download and stage: the offered build is fetched into <cache>/update/<version>/, resuming from
// the bytes already there, checked against the manifest's size and SHA-256, unpacked into the
// sibling <version>.stage/ and checked as a build. Only then does <version>.stage/.ready appear,
// and only a stage with it is ever applied. The whole job runs on a zigui.background thread.
//
// The add-on may provide `update_artifact_url(gpa, io, data_dir, key, out)`, called on this job's
// thread with the job's allocator and Io and the app's data folder, to turn its edition's artifact
// key into a download address in `out`. It answers a union with the tags of Link: the address, or
// that the edition has ended on this machine, or a failure. Only `ok` downloads anything. A build
// without it fetches the public artifact from the feed.

const log = std.log.scoped(.update);

pub const MAX_URL = 512;
pub const MAX_FILE = 128;
pub const MAX_VERSION = 64;
// Unpacked, a build may be this many times its archive, and never past MAX_UNPACKED; beyond
// either the archive is refused. A release build unpacks to about 2.4 times its archive and a
// Debug one to about 4.7, so 8 leaves room for both while the absolute cap still stops a bomb.
pub const UNPACK_RATIO = 8;
pub const MAX_UNPACKED: u64 = 1 << 30;
const MAX_ENTRIES = 4096;
const READY = ".ready";
const STAGE_SUFFIX = ".stage";
const TMP_SUFFIX = ".stage.tmp";
// Stages left this long are dropped at launch, whatever they hold.
pub const STALE_S: i64 = 30 * std.time.s_per_day;

pub const format: archive.Format = if (builtin.os.tag == .macos) .zip else .tar_gz;
pub const Link = union(enum) {
    // The address, in the caller's buffer.
    ok: []const u8,
    // The edition's license has ended: the user may renew it.
    ended,
    failed,
};
pub const UrlHook = fn (gpa: std.mem.Allocator, io: std.Io, data_dir: []const u8, key: []const u8, out: []u8) Link;
pub const has_url_hook = @hasDecl(addon, "update_artifact_url");
const url_hook: ?*const UrlHook = if (has_url_hook) addon_link else null;

// Where Renew in the ended-license notice goes: the add-on's account page, if it names one.
pub const renew_url: ?[]const u8 = if (@hasDecl(addon, "update_renew_url")) addon.update_renew_url else null;

// Where Download goes when Dover can't replace itself: the add-on's own download page, if it names
// one, else the public one.
pub const download_url: ?[]const u8 = if (@hasDecl(addon, "update_download_url")) addon.update_download_url else null;

pub fn download_page(edition: manifest.Edition, own: ?[]const u8, public: []const u8) []const u8 {
    if (edition == .community) return public;
    return own orelse public;
}

// The add-on's own union, read by its tags.
fn addon_link(gpa: std.mem.Allocator, io: std.Io, data_dir: []const u8, key: []const u8, out: []u8) Link {
    return switch (addon.update_artifact_url(gpa, io, data_dir, key, out)) {
        .ok => |u| .{ .ok = u },
        .ended => .ended,
        .failed => .failed,
    };
}

// Where a test's download gets its address, whichever add-on is linked.
pub const TestSource = union(enum) { feed, hook: *const UrlHook };

pub const Reason = enum {
    none,
    offline,
    timeout,
    tls,
    http_status,
    no_space,
    // The download's size or SHA-256 didn't match the manifest.
    mismatch,
    // The archive couldn't be unpacked safely.
    bad_archive,
    // The unpacked build failed its checks (version, bundle id, signature, team).
    bad_build,
    // Some other file error in the cache folder.
    disk,
    // The add-on had no download address for its artifact.
    no_url,
    // The hook says this edition's license has ended on this machine.
    edition_ended,
    canceled,

    // A failure that a retry of the same bytes would repeat: three of them stop the version.
    pub fn counts(r: Reason) bool {
        return r == .mismatch or r == .bad_archive or r == .bad_build;
    }
};

pub const Result = struct {
    reason: Reason = .none,
    status: u16 = 0,
    // For no_space: about how much the stage needs, in MB.
    need_mb: u32 = 0,

    pub fn ok(r: Result) bool {
        return r.reason == .none;
    }
};

pub const ENDED_TEXT = "Your license has ended. Renew it to keep getting updates.";

pub fn reason_text(r: Result, buf: []u8) []const u8 {
    return switch (r.reason) {
        .none => "",
        .offline => "the download server couldn't be reached",
        .timeout => "the download took too long; it continues from where it stopped next time",
        .tls => "the download server's certificate couldn't be verified",
        .http_status => std.fmt.bufPrint(buf, "the download server answered {d}", .{r.status}) catch "the download server answered with an error",
        .no_space => std.fmt.bufPrint(buf, "Not enough space for the update (needs {d} MB)", .{r.need_mb}) catch "Not enough space for the update",
        .mismatch => "the download didn't match the signed update list",
        .bad_archive => "the downloaded archive is damaged",
        .bad_build => "the downloaded build didn't pass its checks",
        .disk => "the update couldn't be saved",
        .no_url => "Couldn't get the download for this edition. Try again.",
        .edition_ended => ENDED_TEXT,
        .canceled => "canceled",
    };
}

pub const Job = struct {
    sys: Sys,
    // <cache>/update.
    root_buf: [install.MAX_PATH]u8 = undefined,
    root_len: usize = 0,
    version_buf: [MAX_VERSION]u8 = undefined,
    version_len: usize = 0,
    // The feed's address for the artifact, or the add-on's object key for it.
    loc_buf: [MAX_URL]u8 = undefined,
    loc_len: usize = 0,
    base_buf: [MAX_URL]u8 = undefined,
    base_len: usize = 0,
    size: u64 = 0,
    sha256: [32]u8 = undefined,
    // This install's bundle or binary, for the signing team check.
    running_buf: [install.MAX_PATH]u8 = undefined,
    running_len: usize = 0,
    // The download takes at least this long before it's cut; a bigger file gets longer.
    timeout_ms: u32 = 60_000,
    cancel: conn.Cancel = .{},
    // Bytes of the archive on disk, for the progress bar; read by the UI thread.
    done: std.atomic.Value(u64) = .init(0),
    // The job's own: the last whole percent it woke the UI for.
    shown_pct: u64 = 0,
    // The bytes of this attempt continue ones kept from an earlier one.
    resumed: bool = false,
    // The edition whose artifact this is: anything but the public one asks the add-on's hook.
    edition: manifest.Edition = .community,
    // The app's data folder, for the add-on's hook.
    data_buf: [install.MAX_PATH]u8 = undefined,
    data_len: usize = 0,
    // A download address given up front: an upgrade to the add-on edition gets its short link
    // from the hub (upgrade.zig) before the job starts.
    link_buf: [MAX_URL * 2]u8 = undefined,
    link_len: usize = 0,
    // A test sets it so its download doesn't depend on the add-on linked.
    test_source: if (builtin.is_test) ?TestSource else void = if (builtin.is_test) null else {},

    pub fn root(j: *const Job) []const u8 {
        return j.root_buf[0..j.root_len];
    }
    pub fn version(j: *const Job) []const u8 {
        return j.version_buf[0..j.version_len];
    }
    pub fn loc(j: *const Job) []const u8 {
        return j.loc_buf[0..j.loc_len];
    }
    pub fn running(j: *const Job) ?[]const u8 {
        return if (j.running_len == 0) null else j.running_buf[0..j.running_len];
    }
    pub fn data_dir(j: *const Job) []const u8 {
        return j.data_buf[0..j.data_len];
    }
    pub fn set_link(j: *Job, url: []const u8) error{NameTooLong}!void {
        if (url.len == 0 or url.len > j.link_buf.len) return error.NameTooLong;
        @memcpy(j.link_buf[0..url.len], url);
        j.link_len = url.len;
    }
    pub fn set_data_dir(j: *Job, dir: []const u8) error{NameTooLong}!void {
        if (dir.len > j.data_buf.len) return error.NameTooLong;
        @memcpy(j.data_buf[0..dir.len], dir);
        j.data_len = dir.len;
    }

    pub fn set(j: *Job, root_dir: []const u8, ver: []const u8, base: []const u8, loc_: []const u8, size: u64, sha: [32]u8, running_path: []const u8) error{NameTooLong}!void {
        if (root_dir.len > j.root_buf.len or ver.len > j.version_buf.len or loc_.len > j.loc_buf.len or base.len > j.base_buf.len or running_path.len > j.running_buf.len) return error.NameTooLong;
        @memcpy(j.root_buf[0..root_dir.len], root_dir);
        j.root_len = root_dir.len;
        @memcpy(j.version_buf[0..ver.len], ver);
        j.version_len = ver.len;
        @memcpy(j.loc_buf[0..loc_.len], loc_);
        j.loc_len = loc_.len;
        @memcpy(j.base_buf[0..base.len], base);
        j.base_len = base.len;
        @memcpy(j.running_buf[0..running_path.len], running_path);
        j.running_len = running_path.len;
        j.size = size;
        j.sha256 = sha;
        // A minute, plus the file at 32 KB/s: a slow line still finishes, a stalled one stops.
        const extra = size / 32;
        j.timeout_ms = @intCast(@min(@as(u64, 60_000) + extra, 60 * 60_000));
        j.done.store(0, .release);
        j.shown_pct = 0;
        j.cancel.reset();
    }
};

// The zigui.background entry point.
pub fn run(job: *Job, cancel: *const zigui.background.Cancel) ?Result {
    _ = cancel; // a quit goes through job.cancel, which also shuts the socket
    return stage(job);
}

// The folder names under <cache>/update for one version.
const Names = struct {
    dl: [install.MAX_PATH + 80]u8 = undefined,
    dl_len: usize = 0,
    stage: [install.MAX_PATH + 80]u8 = undefined,
    stage_len: usize = 0,
    tmp: [install.MAX_PATH + 80]u8 = undefined,
    tmp_len: usize = 0,

    fn of(root: []const u8, ver: []const u8) error{NameTooLong}!Names {
        var n: Names = .{};
        n.dl_len = (std.fmt.bufPrint(&n.dl, "{s}/{s}", .{ root, ver }) catch return error.NameTooLong).len;
        n.stage_len = (std.fmt.bufPrint(&n.stage, "{s}/{s}" ++ STAGE_SUFFIX, .{ root, ver }) catch return error.NameTooLong).len;
        n.tmp_len = (std.fmt.bufPrint(&n.tmp, "{s}/{s}" ++ TMP_SUFFIX, .{ root, ver }) catch return error.NameTooLong).len;
        return n;
    }
    fn download(n: *const Names) []const u8 {
        return n.dl[0..n.dl_len];
    }
    fn staged(n: *const Names) []const u8 {
        return n.stage[0..n.stage_len];
    }
    fn temp(n: *const Names) []const u8 {
        return n.tmp[0..n.tmp_len];
    }
};

// The artifact's own file name, from its feed path or object key.
fn file_name(loc: []const u8) ?[]const u8 {
    const name = loc[(std.mem.lastIndexOfScalar(u8, loc, '/') orelse return null) + 1 ..];
    if (name.len == 0 or name.len > MAX_FILE) return null;
    return name;
}

pub fn stage(job: *Job) Result {
    std.debug.assert(job.size > 0);
    std.debug.assert(manifest.valid_semver(job.version()));
    const io = job.sys.io;
    const cwd = std.Io.Dir.cwd();
    const names = Names.of(job.root(), job.version()) catch return .{ .reason = .disk };
    if (ready_payload(io, job.root(), job.version(), &.{}) != null) return .{};
    const name = file_name(job.loc()) orelse return .{ .reason = .no_url };
    cwd.createDirPath(io, names.download()) catch |err| return disk_failure(job, err);

    var pbuf: [install.MAX_PATH + 300]u8 = undefined;
    const part = std.fmt.bufPrint(&pbuf, "{s}/{s}.part", .{ names.download(), name }) catch return .{ .reason = .disk };
    const res = fetch_verified(job, part);
    if (!res.ok()) {
        if (res.reason == .no_space or res.reason.counts()) drop(io, &names);
        return res;
    }

    cwd.deleteTree(io, names.temp()) catch {};
    cwd.createDirPath(io, names.temp()) catch |err| return disk_failure(job, err);
    {
        var dest = cwd.openDir(io, names.temp(), .{}) catch |err| return disk_failure(job, err);
        defer dest.close(io);
        const limits: archive.Limits = .{ .max_bytes = @min(job.size * UNPACK_RATIO, MAX_UNPACKED), .max_entries = MAX_ENTRIES };
        archive.unpack(io, job.sys.gpa, part, dest, format, limits) catch |err| {
            cwd.deleteTree(io, names.temp()) catch {};
            if (is_no_space(err)) return no_space(job, &names);
            log.warn("update {s}: unpack: {s}", .{ job.version(), @errorName(err) });
            drop(io, &names);
            return .{ .reason = .bad_archive };
        };
    }
    var payload_buf: [install.MAX_PATH + 300]u8 = undefined;
    const rel = find_payload(io, names.temp(), &payload_buf) orelse {
        log.warn("update {s}: no {s} in the archive", .{ job.version(), payload_name });
        drop(io, &names);
        return .{ .reason = .bad_archive };
    };
    var abs_buf: [install.MAX_PATH + 600]u8 = undefined;
    const payload = std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ names.temp(), rel }) catch return .{ .reason = .disk };
    install.clear_quarantine(io, job.sys.gpa, payload);
    install.check_staged(io, job.sys.gpa, job.sys.env, payload, job.version(), job.running()) catch |err| {
        log.warn("update {s}: the staged build failed its checks: {s}", .{ job.version(), @errorName(err) });
        drop(io, &names);
        return .{ .reason = .bad_build };
    };
    // A binary's hash goes in the marker, so the apply step can tell it is the very file that
    // passed these checks. A bundle is re-checked whole by codesign instead.
    const sha: ?[32]u8 = if (install.kind == .binary) (hash_file(io, payload) orelse return .{ .reason = .disk }) else null;
    write_ready(job.sys, names.temp(), job.version(), rel, sha) catch |err| return disk_failure(job, err);
    cwd.deleteTree(io, names.staged()) catch {};
    cwd.rename(names.temp(), cwd, names.staged(), io) catch |err| return disk_failure(job, err);
    // The archive is no longer needed once its contents are staged.
    cwd.deleteTree(io, names.download()) catch {};
    log.info("update {s} is staged", .{job.version()});
    return .{};
}

// The download, then its size and SHA-256 over every byte on disk before any of it is unpacked.
// Bytes kept from an earlier attempt may belong to another file on a server that ignored
// If-Range: a resumed download that fails the hash is fetched once more from its first byte
// before the failure counts.
fn fetch_verified(job: *Job, part: []const u8) Result {
    const io = job.sys.io;
    for (0..2) |attempt| {
        job.resumed = false;
        const res = download(job, part);
        if (!res.ok()) return res;
        if (matches(io, part, job.size, &job.sha256)) return res;
        if (attempt == 0 and job.resumed) {
            log.warn("update {s}: a resumed download doesn't match the manifest; fetching it whole", .{job.version()});
            forget_part(io, part);
            continue;
        }
        log.warn("update {s}: the download doesn't match the manifest; deleted", .{job.version()});
        forget_part(io, part);
        return .{ .reason = .mismatch };
    }
    unreachable;
}

fn forget_part(io: std.Io, part: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, part) catch {};
    var vb: [install.MAX_PATH + 320]u8 = undefined;
    std.Io.Dir.cwd().deleteFile(io, validator_path(part, &vb) orelse return) catch {};
}

// Beside <file>.part: the ETag or Last-Modified of the response its bytes came from.
fn validator_path(part: []const u8, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}.validator", .{part}) catch null;
}

fn download(job: *Job, part: []const u8) Result {
    const io = job.sys.io;
    const cwd = std.Io.Dir.cwd();
    const file = cwd.createFile(io, part, .{ .truncate = false, .read = true }) catch |err| return disk_failure(job, err);
    defer file.close(io);
    var have = file.length(io) catch |err| return disk_failure(job, err);
    var vbuf: [install.MAX_PATH + 320]u8 = undefined;
    const vpath = validator_path(part, &vbuf) orelse return .{ .reason = .disk };
    var kept: http.Validator = .{};
    if (have > 0 and have < job.size) {
        var tbuf: [http.Validator.MAX + 1]u8 = undefined;
        const text = cwd.readFile(io, vpath, &tbuf) catch "";
        // Bytes no server can vouch for are not resumed.
        if (!kept.set(text)) {
            file.setLength(io, 0) catch |err| return disk_failure(job, err);
            have = 0;
        }
    }
    if (have > job.size) {
        file.setLength(io, 0) catch |err| return disk_failure(job, err);
    } else if (have == job.size) {
        job.done.store(have, .release);
        return .{};
    }
    const from = if (have > job.size) 0 else have;
    job.done.store(from, .release);

    var url_buf: [MAX_URL * 2]u8 = undefined;
    const url = switch (url_of(job, &url_buf)) {
        .ok => |u| u,
        .ended => return .{ .reason = .edition_ended },
        .failed => return .{ .reason = .no_url },
    };
    var sink: FileSink = .{ .job = job, .file = file, .pos = from, .validator_path = vpath };
    var status: u16 = 0;
    const opts: http.FetchOptions = .{ .from = from, .if_range = kept.get(), .total = job.size, .timeout_ms = job.timeout_ms };
    http.fetch(job.sys, url, opts, &job.cancel, sink.sink(), &status) catch |err| {
        log.warn("update {s}: download: {s} (status {d})", .{ job.version(), @errorName(err), status });
        if (is_no_space(err)) return .{ .reason = .no_space, .need_mb = need_mb(job.size) };
        return .{ .reason = net_reason(err, &job.cancel), .status = status };
    };
    file.sync(io) catch {};
    return .{};
}

fn url_of(job: *Job, buf: []u8) Link {
    if (builtin.is_test) if (job.test_source) |src| return switch (src) {
        .feed => feed_url(job, buf),
        .hook => |h| ask_hook(h, job, buf),
    };
    if (job.edition == .community) return feed_url(job, buf);
    if (job.link_len > 0) {
        if (job.link_len > buf.len) return .failed;
        @memcpy(buf[0..job.link_len], job.link_buf[0..job.link_len]);
        return .{ .ok = buf[0..job.link_len] };
    }
    if (url_hook) |h| return ask_hook(h, job, buf);
    return .failed;
}

fn ask_hook(h: *const UrlHook, job: *Job, buf: []u8) Link {
    const link = h(job.sys.gpa, job.sys.io, job.data_dir(), job.loc(), buf);
    if (link == .ok) std.debug.assert(link.ok.len <= buf.len);
    return link;
}

fn feed_url(job: *Job, buf: []u8) Link {
    const url = std.fmt.bufPrint(buf, "{s}{s}", .{ job.base_buf[0..job.base_len], job.loc() }) catch return .failed;
    return .{ .ok = url };
}

const FileSink = struct {
    job: *Job,
    file: std.Io.File,
    pos: u64,
    validator_path: []const u8,
    validator: http.Validator = .{},

    fn sink(s: *FileSink) http.Sink {
        return .{ .ctx = s, .begin = begin, .write = write, .validator = &s.validator };
    }

    fn begin(ctx: *anyopaque, at: u64) anyerror!void {
        const s: *FileSink = @ptrCast(@alignCast(ctx));
        std.debug.assert(at <= s.pos);
        const io = s.job.sys.io;
        // The server sent the whole file again: what was kept is dropped.
        if (at != s.pos) try s.file.setLength(io, at);
        s.job.resumed = at > 0;
        if (at == 0) {
            if (s.validator.len > 0) {
                try durable.write(s.job.sys, s.validator_path, s.validator.get());
            } else std.Io.Dir.cwd().deleteFile(io, s.validator_path) catch {};
        }
        s.pos = at;
        s.job.done.store(at, .release);
    }

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const s: *FileSink = @ptrCast(@alignCast(ctx));
        try s.file.writePositionalAll(s.job.sys.io, bytes, s.pos);
        s.pos += bytes.len;
        std.debug.assert(s.pos <= s.job.size);
        s.job.done.store(s.pos, .release);
        // One redraw per whole percent: the bar moves without a timer polling it.
        const pct = s.pos * 100 / s.job.size;
        if (pct != s.job.shown_pct) {
            s.job.shown_pct = pct;
            zigui.background.nudge();
        }
    }
};

fn net_reason(err: anyerror, cancel: *conn.Cancel) Reason {
    if (cancel.canceled()) return .canceled;
    return switch (err) {
        error.Timeout => .timeout,
        error.HttpStatus, error.BadRange, error.ContentEncoded => .http_status,
        error.BodyTooLarge, error.SizeMismatch => .mismatch,
        error.OutOfMemory => .disk,
        else => blk: {
            const name = @errorName(err);
            if (std.mem.indexOf(u8, name, "Tls") != null or std.mem.indexOf(u8, name, "Certificate") != null) break :blk .tls;
            break :blk .offline;
        },
    };
}

fn is_no_space(err: anyerror) bool {
    return err == error.NoSpaceLeft or err == error.DiskQuota;
}

fn need_mb(size: u64) u32 {
    // The archive, plus what it unpacks to.
    const bytes = size + @min(size * UNPACK_RATIO, MAX_UNPACKED);
    return @intCast(@min(bytes / (1 << 20) + 1, std.math.maxInt(u32)));
}

fn no_space(job: *Job, names: *const Names) Result {
    drop(job.sys.io, names);
    return .{ .reason = .no_space, .need_mb = need_mb(job.size) };
}

fn disk_failure(job: *Job, err: anyerror) Result {
    if (is_no_space(err)) {
        const names = Names.of(job.root(), job.version()) catch return .{ .reason = .no_space, .need_mb = need_mb(job.size) };
        return no_space(job, &names);
    }
    log.warn("update {s}: {s}", .{ job.version(), @errorName(err) });
    return .{ .reason = .disk };
}

fn drop(io: std.Io, names: *const Names) void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, names.download()) catch {};
    cwd.deleteTree(io, names.temp()) catch {};
    cwd.deleteTree(io, names.staged()) catch {};
}

fn matches(io: std.Io, path: []const u8, size: u64, sha256: *const [32]u8) bool {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    if ((file.length(io) catch return false) != size) return false;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var pos: u64 = 0;
    while (pos < size) {
        const n = file.readPositionalAll(io, &buf, pos) catch return false;
        if (n == 0) return false;
        h.update(buf[0..n]);
        pos += n;
    }
    var got: [32]u8 = undefined;
    h.final(&got);
    return std.crypto.timing_safe.eql([32]u8, got, sha256.*);
}

pub const payload_name = switch (install.kind) {
    .bundle => "Dover.app",
    .binary => "dover",
};

// The payload's path inside an unpacked archive: at its top, or inside its one top folder (the
// Linux tarball's dover-<version>-<os>-<arch>/).
// What a tar or zip made on a Mac can carry beside the real files: AppleDouble "._name" twins
// and a __MACOSX folder. They never count as the archive's top folder.
fn mac_metadata(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "._") or std.mem.eql(u8, name, "__MACOSX");
}

fn find_payload(io: std.Io, dir_path: []const u8, buf: []u8) ?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const want: std.Io.File.Kind = if (install.kind == .bundle) .directory else .file;
    var probe: [install.MAX_PATH + 300]u8 = undefined;
    if (cwd.statFile(io, std.fmt.bufPrint(&probe, "{s}/{s}", .{ dir_path, payload_name }) catch return null, .{ .follow_symlinks = false })) |st| {
        if (st.kind == want) return std.fmt.bufPrint(buf, "{s}", .{payload_name}) catch null;
    } else |_| {}
    var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    // Its own buffer: the result below is printed into `buf`, and a source inside the
    // destination is an aliasing copy.
    var name_buf: [std.Io.Dir.max_name_bytes]u8 = undefined;
    var top: ?[]const u8 = null;
    var count: usize = 0;
    while (it.next(io) catch null) |e| {
        if (mac_metadata(e.name)) continue;
        count += 1;
        if (e.kind == .directory) {
            if (e.name.len > name_buf.len) return null;
            @memcpy(name_buf[0..e.name.len], e.name);
            top = name_buf[0..e.name.len];
        }
    }
    const sub = top orelse return null;
    if (count != 1) return null;
    const st = cwd.statFile(io, std.fmt.bufPrint(&probe, "{s}/{s}/{s}", .{ dir_path, sub, payload_name }) catch return null, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != want) return null;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ sub, payload_name }) catch null;
}

fn write_ready(sys: Sys, dir_path: []const u8, ver: []const u8, rel: []const u8, sha: ?[32]u8) !void {
    var buf: [install.MAX_PATH + 300]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/" ++ READY, .{dir_path});
    var text: [MAX_VERSION + 500]u8 = undefined;
    const body = if (sha) |h|
        try std.fmt.bufPrint(&text, "{s}\n{s}\nsha256={s}\n", .{ ver, rel, std.fmt.bytesToHex(h, .lower) })
    else
        try std.fmt.bufPrint(&text, "{s}\n{s}\n", .{ ver, rel });
    try durable.write(sys, path, body);
}

// The staged payload's absolute path for `ver`, when its stage is complete. `out` may be empty
// for a yes/no answer.
pub fn ready_payload(io: std.Io, root: []const u8, ver: []const u8, out: []u8) ?[]const u8 {
    const names = Names.of(root, ver) catch return null;
    return payload_in(io, names.staged(), ver, out);
}

// The payload of the complete stage at `stage_dir`, checked against `ver` when given.
// The SHA-256 the ready marker of `stage_dir` names for its payload, if it names one.
pub fn ready_sha(io: std.Io, stage_dir: []const u8) ?[32]u8 {
    var pbuf: [install.MAX_PATH + 300]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/" ++ READY, .{stage_dir}) catch return null;
    var tbuf: [MAX_VERSION + 500]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &tbuf) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next();
    _ = lines.next();
    const line = lines.next() orelse return null;
    const key = "sha256=";
    if (!std.mem.startsWith(u8, line, key) or line.len != key.len + 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, line[key.len..]) catch return null;
    return out;
}

pub fn hash_file(io: std.Io, path: []const u8) ?[32]u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var pos: u64 = 0;
    while (true) {
        const n = file.readPositionalAll(io, &buf, pos) catch return null;
        if (n == 0) break;
        h.update(buf[0..n]);
        pos += n;
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

// The payload is the file whose hash the stage's ready marker names.
pub fn payload_hash_ok(io: std.Io, stage_dir: []const u8, payload: []const u8) bool {
    const want = ready_sha(io, stage_dir) orelse return false;
    const got = hash_file(io, payload) orelse return false;
    return std.crypto.timing_safe.eql([32]u8, want, got);
}

// `stage_dir`, with every link resolved, is a "<version>.stage" folder directly in `root`: an
// apply step started by hand can't be pointed at a build from anywhere else.
pub fn under_root(io: std.Io, root: []const u8, stage_dir: []const u8) bool {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const r = rb[0 .. std.Io.Dir.cwd().realPathFile(io, root, &rb) catch return false];
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const s = sb[0 .. std.Io.Dir.cwd().realPathFile(io, stage_dir, &sb) catch return false];
    const parent = std.fs.path.dirname(s) orelse return false;
    if (!std.mem.eql(u8, parent, r)) return false;
    const base = std.fs.path.basename(s);
    if (!std.mem.endsWith(u8, base, STAGE_SUFFIX)) return false;
    return manifest.valid_semver(base[0 .. base.len - STAGE_SUFFIX.len]);
}

pub fn payload_in(io: std.Io, stage_dir: []const u8, ver: ?[]const u8, out: []u8) ?[]const u8 {
    var pbuf: [install.MAX_PATH + 300]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/" ++ READY, .{stage_dir}) catch return null;
    var tbuf: [MAX_VERSION + 400]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &tbuf) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const v = lines.next() orelse return null;
    const rel = lines.next() orelse return null;
    if (!manifest.valid_semver(v)) return null;
    if (ver) |want| if (!std.mem.eql(u8, v, want)) return null;
    const clean = archive.clean_name(rel) catch return null;
    if (!std.mem.eql(u8, std.fs.path.basenamePosix(clean), payload_name)) return null;
    if (out.len == 0) return "";
    return std.fmt.bufPrint(out, "{s}/{s}", .{ stage_dir, clean }) catch null;
}

// The version a stage folder was made for: "2.1.0" for "<root>/2.1.0.stage".
pub fn stage_version(io: std.Io, stage_dir: []const u8, buf: []u8) ?[]const u8 {
    var pbuf: [install.MAX_PATH + 300]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/" ++ READY, .{stage_dir}) catch return null;
    var tbuf: [MAX_VERSION + 400]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &tbuf) catch return null;
    const v = std.mem.sliceTo(text, '\n');
    if (!manifest.valid_semver(v) or v.len > buf.len) return null;
    @memcpy(buf[0..v.len], v);
    return buf[0..v.len];
}

pub fn stage_dir_of(root: []const u8, ver: []const u8, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}" ++ STAGE_SUFFIX, .{ root, ver }) catch null;
}

// Drops everything under <cache>/update but the download and stage of `keep`, and that too once
// it's older than STALE_S. `keep` is the version on offer, null when none is.
pub fn prune(io: std.Io, root: []const u8, keep: ?[]const u8, now_s: i64) void {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var victims: [64][MAX_VERSION + 16]u8 = undefined;
    var lens: [64]usize = undefined;
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (n == victims.len) break;
        if (keeps(dir, io, e.name, keep, now_s)) continue;
        if (e.name.len > victims[n].len) continue;
        @memcpy(victims[n][0..e.name.len], e.name);
        lens[n] = e.name.len;
        n += 1;
    }
    for (victims[0..n], lens[0..n]) |*v, len| {
        log.info("update cleanup: {s}", .{v[0..len]});
        dir.deleteTree(io, v[0..len]) catch {};
    }
}

fn keeps(dir: std.Io.Dir, io: std.Io, name: []const u8, keep: ?[]const u8, now_s: i64) bool {
    const k = keep orelse return false;
    const base = if (std.mem.endsWith(u8, name, TMP_SUFFIX))
        name[0 .. name.len - TMP_SUFFIX.len]
    else if (std.mem.endsWith(u8, name, STAGE_SUFFIX))
        name[0 .. name.len - STAGE_SUFFIX.len]
    else
        name;
    if (!std.mem.eql(u8, base, k)) return false;
    const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    const age = now_s - @as(i64, @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s)));
    return age < STALE_S;
}

const testing = std.testing;
const test_dir = @import("../../store/test_dir.zig");

// A one-thread HTTP server for one file: honours a Range request, and may cut the body after
// `cut` bytes or send other bytes than the file's, to stand in for a broken network or mirror.
const FileServer = struct {
    server: std.Io.net.Server,
    body: []const u8,
    count: usize,
    cut: ?usize = null,
    ignore_range: bool = false,
    ranges: [4]?u64 = @splat(null),
    // Sent as the ETag; empty sends none. An If-Range naming another answers with the whole file.
    etag: []const u8 = "\"v1\"",
    honour_if_range: bool = true,
    if_ranges: [4]bool = @splat(false),

    fn serve(self: *FileServer) void {
        var threaded: std.Io.Threaded = .init(testing.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        for (0..self.count) |i| {
            const stream = self.server.accept(io) catch return;
            defer stream.close(io);
            var rbuf: [2048]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var r = stream.reader(io, &rbuf);
            var w = stream.writer(io, &wbuf);
            _ = r.interface.takeDelimiterInclusive('\n') catch return;
            var from: u64 = 0;
            var stale = false;
            while (r.interface.takeDelimiterInclusive('\n')) |h| {
                if (h.len <= 2) break;
                const p = "Range: bytes=";
                if (std.mem.startsWith(u8, h, p)) from = std.fmt.parseInt(u64, std.mem.trimEnd(u8, h[p.len..], "-\r\n"), 10) catch 0;
                const q = "If-Range: ";
                if (std.mem.startsWith(u8, h, q)) {
                    if (i < self.if_ranges.len) self.if_ranges[i] = true;
                    if (self.honour_if_range and !std.mem.eql(u8, std.mem.trimEnd(u8, h[q.len..], "\r\n"), self.etag)) stale = true;
                }
            } else |_| return;
            if (i < self.ranges.len) self.ranges[i] = from;
            if (self.ignore_range or stale) from = 0;
            const rest = self.body[@intCast(from)..];
            if (from > 0) {
                w.interface.print("HTTP/1.1 206 Partial\r\nContent-Length: {d}\r\nContent-Range: bytes {d}-{d}/{d}\r\n", .{ rest.len, from, self.body.len - 1, self.body.len }) catch return;
            } else w.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n", .{rest.len}) catch return;
            if (self.etag.len > 0) w.interface.print("ETag: {s}\r\n", .{self.etag}) catch return;
            w.interface.writeAll("Connection: close\r\n\r\n") catch return;
            const send = if (self.cut) |c| rest[0..@min(c, rest.len)] else rest;
            w.interface.writeAll(send) catch return;
            w.interface.flush() catch return;
        }
    }
};

const Harness = struct {
    root_buf: [128]u8 = undefined,
    root: []const u8 = "",
    server: FileServer = undefined,
    job: Job = undefined,

    fn init(h: *Harness, body: []const u8, count: usize, sha: [32]u8) !void {
        const io = testing.io;
        h.root = test_dir.path(io, "stage", &h.root_buf);
        try std.Io.Dir.cwd().createDirPath(io, h.root);
        const any = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        h.server = .{ .server = try any.listen(io, .{}), .body = body, .count = count };
        var base: [64]u8 = undefined;
        const b = try std.fmt.bufPrint(&base, "http://127.0.0.1:{d}", .{h.server.server.socket.address.getPort()});
        h.job = .{ .sys = .{ .gpa = testing.allocator, .io = io, .env = .empty } };
        try h.job.set(h.root, "2.1.0", b, "/v1/artifacts/2.1.0/dover-2.1.0-test.bin", body.len, sha, "");
        h.job.timeout_ms = 10_000;
        h.job.test_source = .feed;
    }

    fn deinit(h: *Harness) void {
        h.server.server.deinit(testing.io);
        std.Io.Dir.cwd().deleteTree(testing.io, h.root) catch {};
    }

    // Runs only the download half, as the archive and the build checks have tests of their own.
    fn fetch_once(h: *Harness) !Result {
        const th = try std.Thread.spawn(.{}, FileServer.serve, .{&h.server});
        defer th.join();
        const names = try Names.of(h.job.root(), h.job.version());
        try std.Io.Dir.cwd().createDirPath(testing.io, names.download());
        var buf: [512]u8 = undefined;
        const part = try std.fmt.bufPrint(&buf, "{s}/x.part", .{names.download()});
        return fetch_verified(&h.job, part);
    }

    fn part_len(h: *Harness) u64 {
        var buf: [512]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/2.1.0/x.part", .{h.root}) catch return 0;
        const st = std.Io.Dir.cwd().statFile(testing.io, p, .{}) catch return 0;
        return st.size;
    }
};

fn sha_of(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

const body_8k: [8192]u8 = blk: {
    @setEvalBranchQuota(20_000);
    var b: [8192]u8 = undefined;
    for (&b, 0..) |*c, i| c.* = @truncate(i *% 31 +% 7);
    break :blk b;
};

test "download: a cut connection resumes with a Range request and the whole file matches" {
    var h: Harness = .{};
    try h.init(&body_8k, 1, sha_of(&body_8k));
    defer h.deinit();
    h.server.cut = 3000;
    const first = try h.fetch_once();
    try testing.expectEqual(Reason.offline, first.reason);
    try testing.expectEqual(@as(u64, 3000), h.part_len());
    try testing.expectEqual(@as(u64, 3000), h.job.done.load(.acquire));

    h.server.cut = null;
    h.server.count = 1;
    const second = try h.fetch_once();
    try testing.expect(second.ok());
    try testing.expectEqual(@as(?u64, 3000), h.server.ranges[0]);
    try testing.expectEqual(@as(u64, body_8k.len), h.part_len());
}

// Stands in for an add-on's update_artifact_url: records what it was asked and answers `url`,
// or `empty` when that is empty.
const FakeHook = struct {
    var empty: Link = .failed;
    var url_buf: [96]u8 = undefined;
    var url_len: usize = 0;
    var key_buf: [MAX_URL]u8 = undefined;
    var key_len: usize = 0;
    var dir_buf: [64]u8 = undefined;
    var dir_len: usize = 0;
    var calls: usize = 0;

    fn hook(gpa: std.mem.Allocator, io: std.Io, data_dir: []const u8, key: []const u8, out: []u8) Link {
        _ = gpa;
        _ = io;
        calls += 1;
        @memcpy(key_buf[0..key.len], key);
        key_len = key.len;
        @memcpy(dir_buf[0..data_dir.len], data_dir);
        dir_len = data_dir.len;
        if (url_len == 0 or url_len > out.len) return empty;
        @memcpy(out[0..url_len], url_buf[0..url_len]);
        return .{ .ok = out[0..url_len] };
    }

    fn reset(url: []const u8) void {
        empty = .failed;
        @memcpy(url_buf[0..url.len], url);
        url_len = url.len;
        key_len = 0;
        dir_len = 0;
        calls = 0;
    }
};

test "download: an add-on's hook gives the address, asked with the job's data folder and the artifact key" {
    var h: Harness = .{};
    try h.init(&body_8k, 1, sha_of(&body_8k));
    defer h.deinit();
    try h.job.set_data_dir("/data/dover");
    var ub: [96]u8 = undefined;
    FakeHook.reset(try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/elsewhere/x.bin", .{h.server.server.socket.address.getPort()}));
    // With no feed base, only the hook's address reaches the server.
    h.job.base_len = 0;
    h.job.test_source = .{ .hook = &FakeHook.hook };
    const r = try h.fetch_once();
    try testing.expect(r.ok());
    try testing.expectEqual(@as(usize, 1), FakeHook.calls);
    try testing.expectEqualStrings("/v1/artifacts/2.1.0/dover-2.1.0-test.bin", FakeHook.key_buf[0..FakeHook.key_len]);
    try testing.expectEqualStrings("/data/dover", FakeHook.dir_buf[0..FakeHook.dir_len]);
    try testing.expectEqual(@as(u64, body_8k.len), h.part_len());
}

test "download: a hook with no address fails the download without counting it, and never uses the feed" {
    var h: Harness = .{};
    try h.init(&body_8k, 0, sha_of(&body_8k));
    defer h.deinit();
    FakeHook.reset("");
    h.job.test_source = .{ .hook = &FakeHook.hook };
    const r = try h.fetch_once();
    try testing.expectEqual(Reason.no_url, r.reason);
    try testing.expect(!r.reason.counts());
    try testing.expectEqual(@as(usize, 1), FakeHook.calls);
    try testing.expectEqual(@as(u64, 0), h.part_len());
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("Couldn't get the download for this edition. Try again.", reason_text(r, &buf));
}

test "download: a hook that says the edition ended fails with its own reason, uncounted, and fetches nothing" {
    var h: Harness = .{};
    try h.init(&body_8k, 0, sha_of(&body_8k));
    defer h.deinit();
    FakeHook.reset("");
    FakeHook.empty = .ended;
    h.job.test_source = .{ .hook = &FakeHook.hook };
    const r = try h.fetch_once();
    try testing.expectEqual(Reason.edition_ended, r.reason);
    try testing.expect(!r.reason.counts());
    try testing.expectEqual(@as(usize, 1), FakeHook.calls);
    try testing.expectEqual(@as(u64, 0), h.part_len());
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings(ENDED_TEXT, reason_text(r, &buf));
}

test "download: the public edition's artifact never asks the hook" {
    var h: Harness = .{};
    try h.init(&body_8k, 1, sha_of(&body_8k));
    defer h.deinit();
    // As the app runs it: no test source, so the job's edition picks the address.
    h.job.test_source = null;
    h.job.edition = .community;
    try testing.expect((try h.fetch_once()).ok());
    try testing.expectEqual(@as(u64, body_8k.len), h.part_len());
}

test "download: a server that ignores the Range starts the file over" {
    var h: Harness = .{};
    try h.init(&body_8k, 1, sha_of(&body_8k));
    defer h.deinit();
    h.server.cut = 5000;
    _ = try h.fetch_once();
    h.server.cut = null;
    h.server.ignore_range = true;
    try testing.expect((try h.fetch_once()).ok());
    try testing.expectEqual(@as(u64, body_8k.len), h.part_len());
}

test "download: bytes that don't hash to the manifest's SHA-256 are deleted and counted" {
    var h: Harness = .{};
    var wrong = sha_of(&body_8k);
    wrong[0] ^= 1;
    try h.init(&body_8k, 1, wrong);
    defer h.deinit();
    const r = try h.fetch_once();
    try testing.expectEqual(Reason.mismatch, r.reason);
    try testing.expect(r.reason.counts());
    var pb: [256]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fmt.bufPrint(&pb, "{s}/2.1.0/x.part", .{h.root}), .{}));
}

test "download: a body longer than the manifest's size is refused before it's written" {
    var h: Harness = .{};
    try h.init(&body_8k, 1, sha_of(&body_8k));
    defer h.deinit();
    h.job.size = 4096;
    const r = try h.fetch_once();
    try testing.expectEqual(Reason.mismatch, r.reason);
    try testing.expectEqual(@as(u64, 0), h.part_len());
}

test "stage: a ready marker names its version and a payload inside the stage" {
    const io = testing.io;
    var b: [128]u8 = undefined;
    const root = test_dir.path(io, "stage-ready", &b);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var sb: [256]u8 = undefined;
    const dir = stage_dir_of(root, "2.1.0", &sb).?;
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try testing.expect(ready_payload(io, root, "2.1.0", &.{}) == null);
    const sys: Sys = .{ .gpa = testing.allocator, .io = io, .env = .empty };
    try write_ready(sys, dir, "2.1.0", "top/" ++ payload_name, null);
    var out: [512]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, ready_payload(io, root, "2.1.0", &out).?, "2.1.0.stage/top/" ++ payload_name));
    try testing.expect(ready_payload(io, root, "2.2.0", &out) == null);
    var vb: [64]u8 = undefined;
    try testing.expectEqualStrings("2.1.0", stage_version(io, dir, &vb).?);
    for ([_][]const u8{ "../" ++ payload_name, "/etc/" ++ payload_name, "top/other" }) |bad| {
        try write_ready(sys, dir, "2.1.0", bad, null);
        try testing.expect(ready_payload(io, root, "2.1.0", &out) == null);
    }
}

test "cleanup: only the offered version's download and stage stay, and not past 30 days" {
    const io = testing.io;
    var b: [128]u8 = undefined;
    const root = test_dir.path(io, "stage-prune", &b);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var rd = blk: {
        try std.Io.Dir.cwd().createDirPath(io, root);
        break :blk try std.Io.Dir.cwd().openDir(io, root, .{});
    };
    defer rd.close(io);
    for ([_][]const u8{ "2.0.5", "2.0.5.stage", "2.1.0", "2.1.0.stage", "2.1.0.stage.tmp", "junk" }) |name| try rd.createDirPath(io, name);
    const now = @import("state.zig").now_s(io);
    prune(io, root, "2.1.0", now);
    for ([_][]const u8{ "2.1.0", "2.1.0.stage", "2.1.0.stage.tmp" }) |name| _ = try rd.statFile(io, name, .{});
    for ([_][]const u8{ "2.0.5", "2.0.5.stage", "junk" }) |name| try testing.expectError(error.FileNotFound, rd.statFile(io, name, .{}));
    // A month on, even the offered version's stage goes.
    prune(io, root, "2.1.0", now + STALE_S + 1);
    try testing.expectError(error.FileNotFound, rd.statFile(io, "2.1.0.stage", .{}));
    // Nothing on offer: everything goes.
    try rd.createDirPath(io, "2.2.0.stage");
    prune(io, root, null, now);
    try testing.expectError(error.FileNotFound, rd.statFile(io, "2.2.0.stage", .{}));
}

test "reasons read as plain words, and only the ones a retry would repeat count" {
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("Not enough space for the update (needs 37 MB)", reason_text(.{ .reason = .no_space, .need_mb = 37 }, &buf));
    try testing.expect(!Reason.offline.counts() and !Reason.no_space.counts() and !Reason.timeout.counts());
    try testing.expect(Reason.mismatch.counts() and Reason.bad_build.counts());
    try testing.expectEqual(@as(u32, 37), need_mb(4 << 20));
    try testing.expectEqual(@as(u32, 1025 + 200), need_mb(200 << 20));
    try testing.expectEqualStrings("x.zip", file_name("/v1/artifacts/2.1.0/x.zip").?);
}

const body_8k_b: [8192]u8 = blk: {
    @setEvalBranchQuota(20_000);
    var b: [8192]u8 = undefined;
    for (&b, 0..) |*c, i| c.* = @truncate(i *% 17 +% 3);
    break :blk b;
};

test "download: a resume names the first response's ETag, and a file changed since comes whole" {
    var h: Harness = .{};
    try h.init(&body_8k, 1, sha_of(&body_8k_b));
    defer h.deinit();
    h.server.cut = 3000;
    _ = try h.fetch_once();
    try testing.expectEqual(@as(u64, 3000), h.part_len());
    // The release was replaced on the server: another file, another ETag.
    h.server.cut = null;
    h.server.body = &body_8k_b;
    h.server.etag = "\"v2\"";
    const r = try h.fetch_once();
    try testing.expect(r.ok());
    try testing.expectEqual(@as(?u64, 3000), h.server.ranges[0]);
    try testing.expect(h.server.if_ranges[0]);
    try testing.expectEqual(@as(u64, body_8k_b.len), h.part_len());
}

test "download: a resume onto other bytes from a server that ignores If-Range is fetched whole once, uncounted" {
    var h: Harness = .{};
    try h.init(&body_8k, 1, sha_of(&body_8k_b));
    defer h.deinit();
    h.server.cut = 3000;
    _ = try h.fetch_once();
    h.server.cut = null;
    h.server.body = &body_8k_b;
    h.server.honour_if_range = false;
    h.server.count = 2;
    const r = try h.fetch_once();
    try testing.expect(r.ok());
    try testing.expectEqual(@as(?u64, 3000), h.server.ranges[0]);
    try testing.expectEqual(@as(?u64, 0), h.server.ranges[1]);
    try testing.expectEqual(@as(u64, body_8k_b.len), h.part_len());
}

test "download: bytes kept without a validator are not resumed" {
    var h: Harness = .{};
    try h.init(&body_8k, 1, sha_of(&body_8k));
    defer h.deinit();
    h.server.etag = "";
    h.server.cut = 3000;
    _ = try h.fetch_once();
    try testing.expectEqual(@as(u64, 3000), h.part_len());
    h.server.cut = null;
    try testing.expect((try h.fetch_once()).ok());
    try testing.expectEqual(@as(?u64, 0), h.server.ranges[0]);
    try testing.expect(!h.server.if_ranges[0]);
}

test "stage: the ready marker's hash names the very payload that passed the checks" {
    const io = testing.io;
    var b: [128]u8 = undefined;
    const root = test_dir.path(io, "stage-sha", &b);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var sb: [256]u8 = undefined;
    const dir = stage_dir_of(root, "2.1.0", &sb).?;
    try std.Io.Dir.cwd().createDirPath(io, dir);
    var pb: [300]u8 = undefined;
    const payload = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, payload_name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = payload, .data = "the checked build" });
    const sys: Sys = .{ .gpa = testing.allocator, .io = io, .env = .empty };
    try write_ready(sys, dir, "2.1.0", payload_name, hash_file(io, payload).?);
    try testing.expect(payload_hash_ok(io, dir, payload));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = payload, .data = "a swapped-in build" });
    try testing.expect(!payload_hash_ok(io, dir, payload));
    // A marker without a hash vouches for nothing.
    try write_ready(sys, dir, "2.1.0", payload_name, null);
    try testing.expect(!payload_hash_ok(io, dir, payload));
}

test "stage: an apply step only takes a stage folder directly in this install's update cache" {
    const io = testing.io;
    var b: [128]u8 = undefined;
    const base = test_dir.path(io, "stage-root", &b);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const cwd = std.Io.Dir.cwd();
    var rb: [256]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "{s}/cache/update", .{base});
    var p: [5][320]u8 = undefined;
    const good = try std.fmt.bufPrint(&p[0], "{s}/2.1.0.stage", .{root});
    const elsewhere = try std.fmt.bufPrint(&p[1], "{s}/other/2.1.0.stage", .{base});
    const deeper = try std.fmt.bufPrint(&p[2], "{s}/sub/2.1.0.stage", .{root});
    const not_stage = try std.fmt.bufPrint(&p[3], "{s}/2.1.0", .{root});
    const link = try std.fmt.bufPrint(&p[4], "{s}/2.2.0.stage", .{root});
    for ([_][]const u8{ good, elsewhere, deeper, not_stage }) |d| try cwd.createDirPath(io, d);
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = target_buf[0..try cwd.realPathFile(io, elsewhere, &target_buf)];
    cwd.symLink(io, target, link, .{}) catch |err| {
        // Making a link needs a privilege on Windows that an account may lack.
        if (builtin.os.tag == .windows and err == error.PermissionDenied) return error.SkipZigTest;
        return err;
    };
    try testing.expect(under_root(io, root, good));
    try testing.expect(!under_root(io, root, elsewhere));
    try testing.expect(!under_root(io, root, deeper));
    try testing.expect(!under_root(io, root, not_stage));
    try testing.expect(!under_root(io, root, link));
    var dots: [400]u8 = undefined;
    try testing.expect(!under_root(io, root, try std.fmt.bufPrint(&dots, "{s}/../../other/2.1.0.stage", .{root})));
}

test "stage: the payload is found inside the archive's one top folder, the Linux tarball's layout" {
    const io = testing.io;
    var b: [128]u8 = undefined;
    const root = test_dir.path(io, "stage-payload", &b);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const cwd = std.Io.Dir.cwd();
    var pb: [400]u8 = undefined;
    const inside = try std.fmt.bufPrint(&pb, "{s}/dover-2.1.0-linux-x86_64/{s}", .{ root, payload_name });
    if (install.kind == .bundle) try cwd.createDirPath(io, inside) else {
        try cwd.createDirPath(io, std.fs.path.dirname(inside).?);
        try cwd.writeFile(io, .{ .sub_path = inside, .data = "x" });
    }
    var out: [install.MAX_PATH + 300]u8 = undefined;
    try testing.expectEqualStrings("dover-2.1.0-linux-x86_64/" ++ payload_name, find_payload(io, root, &out).?);
    // A tar made on a Mac adds the top folder's AppleDouble twin and maybe __MACOSX: not entries.
    var mb: [400]u8 = undefined;
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&mb, "{s}/._dover-2.1.0-linux-x86_64", .{root}), .data = "x" });
    try cwd.createDirPath(io, try std.fmt.bufPrint(&mb, "{s}/__MACOSX", .{root}));
    try testing.expectEqualStrings("dover-2.1.0-linux-x86_64/" ++ payload_name, find_payload(io, root, &out).?);
    // A second top entry makes the layout ambiguous.
    var sb: [400]u8 = undefined;
    try cwd.createDirPath(io, try std.fmt.bufPrint(&sb, "{s}/other", .{root}));
    try testing.expect(find_payload(io, root, &out) == null);
}

test "stage: a release tarball with a top folder stages whole on Linux" {
    if (install.kind != .binary) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const binary = "\x7fELF" ++ "\x00dover-build-version=2.1.0\x00" ++ "rest of the build";
    const tgz = try archive.make_tar_gz(arena.allocator(), &.{
        .{ .name = "dover-2.1.0-linux-x86_64", .dir = true },
        .{ .name = "dover-2.1.0-linux-x86_64/dover", .data = binary, .mode = 0o755 },
        .{ .name = "dover-2.1.0-linux-x86_64/app.usedover.dover.desktop", .data = "[Desktop Entry]\n" },
    });
    var h: Harness = .{};
    try h.init(tgz, 1, sha_of(tgz));
    defer h.deinit();
    const th = try std.Thread.spawn(.{}, FileServer.serve, .{&h.server});
    const r = stage(&h.job);
    th.join();
    try testing.expect(r.ok());
    var out: [install.MAX_PATH + 300]u8 = undefined;
    const payload = ready_payload(testing.io, h.root, "2.1.0", &out).?;
    try testing.expect(std.mem.endsWith(u8, payload, "2.1.0.stage/dover-2.1.0-linux-x86_64/dover"));
    var sb: [400]u8 = undefined;
    try testing.expect(payload_hash_ok(testing.io, stage_dir_of(h.root, "2.1.0", &sb).?, payload));
}

test "Download opens the add-on's page for its own edition, the public page otherwise" {
    const public = "https://example.org/download";
    const own = "https://hub.example.org/app/download";
    try std.testing.expectEqualStrings(own, download_page(.addon, own, public));
    try std.testing.expectEqualStrings(public, download_page(.addon, null, public));
    try std.testing.expectEqualStrings(public, download_page(.community, own, public));
}
