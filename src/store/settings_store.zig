const std = @import("std");
const Sys = @import("../platform/sys.zig").Sys;
const paths = @import("../platform/paths.zig");
const reader = @import("toml/reader.zig");
const ast = @import("toml/ast.zig");
const writer = @import("toml/writer.zig");
const theme = @import("../core/theme/theme.zig");
const keymap = @import("../core/keymap.zig");
const bad_file = @import("bad_file.zig");
const Channel = @import("../modules/update/manifest.zig").Channel;

// App settings in config/settings.toml. Best-effort both ways: a missing or unreadable file yields
// defaults and a failed write is swallowed, so settings never block the app.

const FILE = "settings.toml";

pub const Settings = struct {
    theme_id: []const u8 = theme.default_id,
    idle_poll_enabled: bool = true,
    idle_poll_ms: u32 = 250,
    // Footer CPU meter: share of all cores (0-100%) rather than per-core (up to ncores*100%).
    cpu_normalized: bool = true,
    sidebar_w: u32 = 260,
    word_wrap: bool = true,
    json_comments: bool = true,
    follow_redirects: bool = true,
    max_redirects: u32 = 5,
    request_timeout_ms: u32 = 30000,
    ssl_verify: bool = true,
    send_cookies: bool = true,
    // Each request's last response, sealed on this device so it is there after a restart.
    keep_responses: bool = true,
    watch_values: bool = true,
    scripts_enabled: bool = true,
    scripts_timeout_ms: u32 = 5000,
    scripts_halt_on_error: bool = false,
    // Wide-layout panes (mobile and foldable): list width, request/response split in percent, and
    // whether each pane is open.
    pane_list_w: u32 = 360,
    pane_editor_pct: u32 = 50,
    pane_list_open: bool = true,
    pane_editor_open: bool = true,
    pane_response_open: bool = true,
    // Settings > About: check for a new Dover at launch and about once a day.
    update_auto_check: bool = true,
    // Settings > About: download an offered update in the background, to install at restart.
    update_auto_download: bool = true,
    // Settings > About: which releases the updater follows.
    update_channel: Channel = .stable,
    keymap: keymap.Keymap = .{},
};

pub fn load(sys: Sys) Settings {
    return load_impl(sys) catch Settings{};
}

pub fn save(sys: Sys, s: Settings) void {
    save_impl(sys, s) catch {};
}

fn load_impl(sys: Sys) !Settings {
    const path = try paths.file(sys, .config, FILE);
    defer sys.gpa.free(path);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, std.Io.Limit.limited(1 << 20));
    defer sys.gpa.free(bytes);

    var arena = std.heap.ArenaAllocator.init(sys.gpa);
    defer arena.deinit();
    const doc = reader.parse(arena.allocator(), bytes) catch |e| {
        if (e != error.OutOfMemory) bad_file.keep(sys, path, "Settings", e);
        return e;
    };
    return decode(doc);
}

// The settings a parsed file holds; an unknown key is skipped.
fn decode(doc: ast.Doc) Settings {
    var s = Settings{};
    std.debug.assert(s.scripts_enabled); // the defaults a missing key keeps
    // theme_id is canonicalized to a registered theme's own id (built-in, or a custom
    // theme registered before load), which lives for the process, so it outlives the arena.
    if (doc.root.get_string("theme_id")) |id| s.theme_id = theme.canonical_id(id);
    if (doc.root.get_bool("idle_poll_enabled")) |b| s.idle_poll_enabled = b;
    if (doc.root.get_int("idle_poll_ms")) |n| s.idle_poll_ms = clamp_u32(n);
    if (doc.root.get_bool("cpu_normalized")) |b| s.cpu_normalized = b;
    if (doc.root.get_int("sidebar_w")) |n| s.sidebar_w = clamp_u32(n);
    if (doc.root.get_bool("word_wrap")) |b| s.word_wrap = b;
    if (doc.root.get_bool("json_comments")) |b| s.json_comments = b;
    if (doc.root.get_bool("follow_redirects")) |b| s.follow_redirects = b;
    if (doc.root.get_int("max_redirects")) |n| s.max_redirects = clamp_u32(n);
    if (doc.root.get_int("request_timeout_ms")) |n| s.request_timeout_ms = clamp_u32(n);
    if (doc.root.get_bool("ssl_verify")) |b| s.ssl_verify = b;
    if (doc.root.get_bool("send_cookies")) |b| s.send_cookies = b;
    if (doc.root.get_bool("keep_responses")) |b| s.keep_responses = b;
    if (doc.root.get_bool("watch_values")) |b| s.watch_values = b;
    if (doc.root.get_bool("scripts_enabled")) |b| s.scripts_enabled = b;
    if (doc.root.get_int("scripts_timeout_ms")) |n| s.scripts_timeout_ms = clamp_u32(n);
    if (doc.root.get_bool("scripts_halt_on_error")) |b| s.scripts_halt_on_error = b;
    if (doc.root.get_int("pane_list_w")) |n| s.pane_list_w = clamp_u32(n);
    if (doc.root.get_int("pane_editor_pct")) |n| s.pane_editor_pct = clamp_u32(n);
    if (doc.root.get_bool("pane_list_open")) |b| s.pane_list_open = b;
    if (doc.root.get_bool("pane_editor_open")) |b| s.pane_editor_open = b;
    if (doc.root.get_bool("pane_response_open")) |b| s.pane_response_open = b;
    if (doc.root.get_bool("update_auto_check")) |b| s.update_auto_check = b;
    if (doc.root.get_bool("update_auto_download")) |b| s.update_auto_download = b;
    if (doc.root.get_string("update_channel")) |str| s.update_channel = std.meta.stringToEnum(Channel, str) orelse .stable;
    inline for (@typeInfo(keymap.Action).@"enum".field_names) |fld| {
        if (doc.root.get_string("sc_" ++ fld)) |str| {
            if (keymap.parse(str)) |c| s.keymap.set(@field(keymap.Action, fld), c);
        }
    }
    s.keymap.settle();
    std.debug.assert(s.theme_id.len > 0);
    return s;
}

fn save_impl(sys: Sys, s: Settings) !void {
    const path = try paths.file(sys, .config, FILE);
    defer sys.gpa.free(path);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(sys.gpa);
    var w = writer.Writer{ .buf = &buf, .gpa = sys.gpa };
    try w.string("theme_id", s.theme_id);
    try w.boolean("idle_poll_enabled", s.idle_poll_enabled);
    try w.int("idle_poll_ms", @intCast(s.idle_poll_ms));
    try w.boolean("cpu_normalized", s.cpu_normalized);
    try w.int("sidebar_w", @intCast(s.sidebar_w));
    try w.boolean("word_wrap", s.word_wrap);
    try w.boolean("json_comments", s.json_comments);
    try w.boolean("follow_redirects", s.follow_redirects);
    try w.int("max_redirects", @intCast(s.max_redirects));
    try w.int("request_timeout_ms", @intCast(s.request_timeout_ms));
    try w.boolean("ssl_verify", s.ssl_verify);
    try w.boolean("send_cookies", s.send_cookies);
    try w.boolean("keep_responses", s.keep_responses);
    try w.boolean("watch_values", s.watch_values);
    try w.boolean("scripts_enabled", s.scripts_enabled);
    try w.int("scripts_timeout_ms", @intCast(s.scripts_timeout_ms));
    try w.boolean("scripts_halt_on_error", s.scripts_halt_on_error);
    try w.int("pane_list_w", @intCast(s.pane_list_w));
    try w.int("pane_editor_pct", @intCast(s.pane_editor_pct));
    try w.boolean("pane_list_open", s.pane_list_open);
    try w.boolean("pane_editor_open", s.pane_editor_open);
    try w.boolean("pane_response_open", s.pane_response_open);
    try w.boolean("update_auto_check", s.update_auto_check);
    try w.boolean("update_auto_download", s.update_auto_download);
    try w.string("update_channel", @tagName(s.update_channel));
    inline for (@typeInfo(keymap.Action).@"enum".field_names) |fld| {
        var vbuf: [16]u8 = undefined;
        try w.string("sc_" ++ fld, keymap.to_string(s.keymap.get(@field(keymap.Action, fld)), &vbuf));
    }

    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = buf.items });
}

fn clamp_u32(n: i64) u32 {
    return @intCast(std.math.clamp(n, 0, std.math.maxInt(u32)));
}

test "a settings file from an older version, with a key no longer read, still loads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const old = "scripts_run_chai = true\nscripts_halt_on_error = true\n" ++
        "scripts_timeout_ms = 7000\n";
    const s = decode(try reader.parse(arena.allocator(), old));
    try std.testing.expect(s.scripts_halt_on_error);
    try std.testing.expectEqual(@as(u32, 7000), s.scripts_timeout_ms);
    const off = decode(try reader.parse(arena.allocator(), "scripts_run_chai = false\n"));
    try std.testing.expect(off.scripts_enabled);
}

test "a settings file that doesn't parse is kept aside, and saving writes a fresh one" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var env_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    // DOVER_HOME, not XDG_CONFIG_HOME: macOS ignores XDG and would write under HOME.
    const home = try std.fmt.bufPrintSentinel(&env_buf, "DOVER_HOME={s}", .{dir}, 0);
    const vars = [_:null]?[*:0]const u8{ "HOME=/nonexistent", home.ptr };
    const env: std.process.Environ = .{ .block = .{ .slice = &vars } };
    const sys: Sys = .{ .gpa = testing.allocator, .io = io, .env = env };
    const path = try paths.file(sys, .config, FILE);
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    const hand_edited = "word_wrap = false\ntheme_id = \"\\q\"\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = hand_edited });

    const s = load(sys);
    try testing.expect(s.word_wrap); // the defaults, since the file didn't parse
    save(sys, s);

    var out: [256]u8 = undefined;
    try testing.expect(bad_file.take(&out) != null);
    const folder = std.fs.path.dirname(path).?;
    var parent = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer parent.close(io);
    var it = parent.iterate();
    var kept = false;
    while (try it.next(io)) |e| {
        if (!std.mem.startsWith(u8, e.name, FILE ++ ".bad-")) continue;
        var b: [64]u8 = undefined;
        try testing.expectEqualStrings(hand_edited, try parent.readFile(io, e.name, &b));
        kept = true;
    }
    try testing.expect(kept);
    var b: [4096]u8 = undefined;
    const fresh = try std.Io.Dir.cwd().readFile(io, path, &b);
    try testing.expect(std.mem.indexOf(u8, fresh, "\\q") == null);
}

test "the update channel is Stable by default, kept across a save, and a value it doesn't know reads as Stable" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(Channel.stable, (Settings{}).update_channel);
    try testing.expectEqual(Channel.stable, decode(try reader.parse(a, "word_wrap = true\n")).update_channel);
    try testing.expectEqual(Channel.beta, decode(try reader.parse(a, "update_channel = \"beta\"\n")).update_channel);
    try testing.expectEqual(Channel.stable, decode(try reader.parse(a, "update_channel = \"nightly\"\n")).update_channel);
    try testing.expectEqual(Channel.stable, decode(try reader.parse(a, "update_channel = 1\n")).update_channel);

    if (@import("builtin").os.tag == .windows) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var env_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const home = try std.fmt.bufPrintSentinel(&env_buf, "DOVER_HOME={s}", .{dir}, 0);
    const vars = [_:null]?[*:0]const u8{ "HOME=/nonexistent", home.ptr };
    const sys: Sys = .{ .gpa = testing.allocator, .io = io, .env = .{ .block = .{ .slice = &vars } } };
    const path = try paths.file(sys, .config, FILE);
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try testing.expectEqual(Channel.stable, load(sys).update_channel);
    save(sys, .{ .update_channel = .beta });
    try testing.expectEqual(Channel.beta, load(sys).update_channel);
    save(sys, .{});
    try testing.expectEqual(Channel.stable, load(sys).update_channel);
}
