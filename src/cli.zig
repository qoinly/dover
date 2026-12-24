// dov: the headless collection runner. `dov run` opens a workspace, runs a collection (or folder)
// through the shared engine, prints live per-request progress to stderr, optionally writes a
// junit/json/cli report, and exits 0 (all passed) / 1 (a failure) / 2 (bad usage or load error).
// It never touches the OS keychain: variables come from DOVER_VAR_* / DOVER_SECRET_* env vars.
// Rooted at src/ (not src/cli/) so it can reach the engine, which imports across src/ subtrees.

const std = @import("std");
const engine = @import("engine/root.zig");
const secret = @import("engine/secret.zig");
const Store = @import("store/Store.zig");
const Sys = @import("platform/sys.zig").Sys;
const model = @import("model/root.zig");
const http = @import("net/http/http.zig");
const build_options = @import("build_options");
const paths = @import("platform/paths.zig");
const git = @import("modules/sync/git.zig");
const file_consent = @import("store/file_consent.zig");
const file_gate = @import("net/file_gate.zig");

const USAGE =
    \\dov: run Dover collections from a terminal or CI.
    \\
    \\Usage: dov run --workspace <dir> --collection <name-or-id> [options]
    \\       dov --version
    \\       dov --help
    \\
    \\Options for run:
    \\
    \\  --workspace <dir>     Workspace directory (contains the collections tree).
    \\  --collection <sel>    Collection to run, by name or id.
    \\  --folder <sel>        Run only this folder within the collection.
    \\  --data <file>         Data-driven iteration file (.csv or .json); one run per row.
    \\  --iterations <n>      Repeat count when there is no --data (default 1).
    \\  --delay <ms>          Delay between requests (default 0).
    \\  --reporter <fmt>      cli | junit | json | html (default cli). junit/json/html need --out.
    \\  --out <path>          Write the report to this file.
    \\  --bail                Stop at the first failure.
    \\  --insecure            Skip TLS verification.
    \\  --allow-files         Let requests read the local files they name (uploads, .proto) in a
    \\                        workspace from outside this machine (a git remote, a cloud sync or
    \\                        an import). Without it only files allowed in Dover are read, and a
    \\                        request naming another one fails.
    \\  --timeout <ms>        Per-request timeout (default 30000).
    \\
    \\A request fails when it gets no response, or when a check fails: its Assert tab, or a
    \\test()/expect() in its post-response script.
    \\
    \\Variables: a request's {{name}} resolves from DOVER_VAR_<name> or DOVER_SECRET_<name>.
    \\
;

// A CI run counts a script's test()/expect() results like the Assert tab's checks: a failing one
// fails the request, the report and the exit code. (The app runs them only when its setting is on.)
const SCRIPTS: engine.ScriptToggles = .{};

const Options = struct {
    workspace: ?[]const u8 = null,
    collection: ?[]const u8 = null,
    folder: ?[]const u8 = null,
    data_file: ?[]const u8 = null,
    iterations: u32 = 1,
    delay_ms: u32 = 0,
    reporter: engine.Format = .cli,
    out: ?[]const u8 = null,
    bail: bool = false,
    insecure: bool = false,
    allow_files: bool = false,
    timeout_ms: u32 = 30000,
    help: bool = false,
    version: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const code = run(init) catch |e| blk: {
        std.debug.print("dov: {s}\n", .{@errorName(e)});
        break :blk @as(u8, 2);
    };
    std.process.exit(code);
}

fn run(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const opts = parse_args(a, init) catch {
        std.debug.print("{s}", .{USAGE});
        return 2;
    };
    // Asked for, help and the version go to stdout, where a script can read them.
    if (opts.help) {
        try std.Io.File.stdout().writeStreamingAll(init.io, USAGE);
        return 0;
    }
    if (opts.version) {
        try std.Io.File.stdout().writeStreamingAll(init.io, "dov " ++ build_options.version ++ "\n");
        return 0;
    }
    const workspace = opts.workspace orelse return usage_error("--workspace is required");
    const collection = opts.collection orelse return usage_error("--collection is required");
    if (opts.reporter != .cli and opts.out == null) return usage_error("--reporter junit/json/html needs --out");

    // http.run uses its own shared warm Io (init_io); sys.io drives file reads + timing.
    http.init_io(gpa);
    defer http.deinit_ca(gpa);
    const sys: Sys = .{ .gpa = gpa, .io = init.io, .env = init.minimal.environ };

    var store = Store.open(sys, workspace) catch |e| return load_error("open workspace", workspace, e);
    defer store.deinit();

    const target = resolve_selector(&store, collection, opts.folder) orelse
        return usage_error("no such collection or folder");

    const items = engine.walk(a, &store, target) catch |e| return load_error("read collection", collection, e);
    if (items.len == 0) return usage_error("the collection has no requests to run");

    const overrides = try secret.env_overrides(a, init.environ_map);

    // A workspace from outside this machine reads only files allowed in Dover here (the same
    // consent store, so an approval for this workspace, path and host is honoured), unless
    // --allow-files says the whole run may.
    var consent: file_consent.Store = .{};
    defer consent.deinit(gpa);
    const data_dir = paths.existing(sys, .data) catch "";
    if (dir_exists(sys, data_dir)) consent.load(gpa, sys.io, data_dir) else consent.load_fresh(gpa);
    if (data_dir.len > 0) gpa.free(data_dir);
    const git_remote = git.from_outside(sys, workspace);
    var refused: file_gate.Refused = .{};

    const data: ?[]const engine.DataRow = if (opts.data_file) |path| blk: {
        const text = std.Io.Dir.cwd().readFileAlloc(sys.io, path, a, .limited(16 << 20)) catch |e|
            return load_error("read data file", path, e);
        break :blk engine.parse_data(a, path, text) catch |e| return load_error("parse data file", path, e);
    } else null;

    const cfg: engine.RunConfig = .{
        .items = items,
        .var_store = null, // vars come from env overrides (the CLI never opens the keychain store)
        .overrides = overrides,
        .data = data,
        .iterations = opts.iterations,
        .delay_ms = opts.delay_ms,
        .bail = opts.bail,
        .net = .{
            .verify_tls = !opts.insecure,
            .timeout_ms = opts.timeout_ms,
            .files = file_gate.for_cli(consent.view(), store.workspace.id, git_remote, opts.allow_files, &refused),
            .files_hint = "rerun with --allow-files to send it",
        },
        .scripts = SCRIPTS,
    };

    const sink: engine.Sink = .{ .ctx = undefined, .emit = live_emit };
    const report = engine.run(sys, a, cfg, sink);
    // A request that ran without asserting counts as "no checks", not passed (report.passed
    // stays ok-based for the exit code and JSON schema).
    var p: u32 = 0;
    var fl: u32 = 0;
    var sk: u32 = 0;
    var nc: u32 = 0;
    for (report.results) |r| {
        if (r.protocol_skipped) sk += 1 else if (!r.ok()) fl += 1 else if (r.test_counts().ran > 0) p += 1 else nc += 1;
    }
    if (nc > 0)
        std.debug.print("\n{d} passed, {d} failed, {d} no checks, {d} skipped ({d} total) in {d}ms\n", .{ p, fl, nc, sk, report.total, report.duration_ms })
    else
        std.debug.print("\n{d} passed, {d} failed, {d} skipped ({d} total) in {d}ms\n", .{ p, fl, sk, report.total, report.duration_ms });

    if (opts.out) |path| {
        const now_s: u64 = @intCast(@divTrunc(std.Io.Timestamp.now(sys.io, .real).nanoseconds, std.time.ns_per_s));
        const meta: engine.ReportMeta = .{
            .generated_at = engine.fmt_epoch(a, now_s),
            .collection = collection,
            .version = build_options.version,
        };
        const text = engine.render_report(a, opts.reporter, report, meta) catch |e| return load_error("render report", path, e);
        std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = text }) catch |e| return load_error("write report", path, e);
    }

    return if (report.failed > 0) 1 else 0;
}

fn dir_exists(sys: Sys, path: []const u8) bool {
    if (path.len == 0) return false;
    const st = std.Io.Dir.cwd().statFile(sys.io, path, .{ .follow_symlinks = true }) catch return false;
    return st.kind == .directory;
}

fn live_emit(_: *anyopaque, e: engine.Event) void {
    switch (e) {
        .request_finished => |r| {
            const word = if (r.protocol_skipped) "SKIP" else if (!r.ok()) "FAIL" else if (r.test_counts().ran > 0) "PASS" else "OK";
            std.debug.print("{s}  {s}  {d}  {d}ms\n", .{ word, r.name, r.status_code, r.duration_ms });
            if (r.err) |er| std.debug.print("      {s}\n", .{er});
            for (r.tests) |t| {
                if (!t.passed and !t.skipped) std.debug.print("      {s}  {s}\n", .{ t.name, t.err });
            }
        },
        else => {},
    }
}

fn parse_args(a: std.mem.Allocator, init: std.process.Init) !Options {
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    _ = it.next(); // exe name
    var o: Options = .{};
    // The command comes first: `run`, or --help / --version on their own.
    const cmd = it.next() orelse {
        o.help = true;
        return o;
    };
    if (eql(cmd, "--help") or eql(cmd, "-h") or eql(cmd, "help")) {
        o.help = true;
        return o;
    }
    if (eql(cmd, "--version") or eql(cmd, "version")) {
        o.version = true;
        return o;
    }
    if (!eql(cmd, "run")) return error.BadArgs;
    while (it.next()) |arg| {
        if (eql(arg, "--help") or eql(arg, "-h")) {
            o.help = true;
        } else if (eql(arg, "--version")) {
            o.version = true;
        } else if (eql(arg, "--bail")) {
            o.bail = true;
        } else if (eql(arg, "--insecure")) {
            o.insecure = true;
        } else if (eql(arg, "--allow-files")) {
            o.allow_files = true;
        } else if (eql(arg, "--workspace")) {
            o.workspace = try dupe_next(a, &it);
        } else if (eql(arg, "--collection")) {
            o.collection = try dupe_next(a, &it);
        } else if (eql(arg, "--folder")) {
            o.folder = try dupe_next(a, &it);
        } else if (eql(arg, "--data")) {
            o.data_file = try dupe_next(a, &it);
        } else if (eql(arg, "--out")) {
            o.out = try dupe_next(a, &it);
        } else if (eql(arg, "--iterations")) {
            o.iterations = std.fmt.parseInt(u32, try dupe_next(a, &it), 10) catch return error.BadArgs;
        } else if (eql(arg, "--delay")) {
            o.delay_ms = std.fmt.parseInt(u32, try dupe_next(a, &it), 10) catch return error.BadArgs;
        } else if (eql(arg, "--timeout")) {
            o.timeout_ms = std.fmt.parseInt(u32, try dupe_next(a, &it), 10) catch return error.BadArgs;
        } else if (eql(arg, "--reporter")) {
            const v = try dupe_next(a, &it);
            o.reporter = if (eql(v, "cli")) .cli else if (eql(v, "junit")) .junit else if (eql(v, "json")) .json else if (eql(v, "html")) .html else return error.BadArgs;
        } else return error.BadArgs;
    }
    return o;
}

fn dupe_next(a: std.mem.Allocator, it: *std.process.Args.Iterator) ![]const u8 {
    const v = it.next() orelse return error.BadArgs;
    return a.dupe(u8, v);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// Collection by name/id, then (if given) a folder by name/id within it; returns the id to walk.
fn resolve_selector(store: *Store, coll_sel: []const u8, folder_sel: ?[]const u8) ?[]const u8 {
    for (store.workspace.collections) |*c| {
        if (!eql(c.id, coll_sel) and !eql(c.name, coll_sel)) continue;
        if (folder_sel) |fs| return find_folder_id(c.folders, fs);
        return c.id;
    }
    return null;
}

fn find_folder_id(folders: []const model.Folder, sel: []const u8) ?[]const u8 {
    for (folders) |*f| {
        if (eql(f.id, sel) or eql(f.name, sel)) return f.id;
        if (find_folder_id(f.folders, sel)) |id| return id;
    }
    return null;
}

fn usage_error(msg: []const u8) u8 {
    std.debug.print("dov: {s}\n\n{s}", .{ msg, USAGE });
    return 2;
}

fn load_error(what: []const u8, name: []const u8, e: anyerror) u8 {
    std.debug.print("dov: {s} '{s}': {s}\n", .{ what, name, @errorName(e) });
    return 2;
}
