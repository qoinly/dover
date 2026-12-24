const std = @import("std");
const App = @import("../../../app.zig").App;
const model = @import("../../../model/root.zig");
const detect = @import("detect.zig");
const postman = @import("postman.zig");
const dover = @import("dover.zig");
const insomnia = @import("insomnia.zig");
const openapi = @import("openapi.zig");
const bruno = @import("bruno.zig");
const script_convert = @import("script_convert.zig");
const yaml = @import("../../../store/yaml.zig");
const vars_codec = @import("../../../store/vars_codec.zig");
const crypt = @import("../../../store/crypt.zig");
const Store = @import("../../../store/Store.zig");
const VarStore = @import("../../../store/VarStore.zig");
const environments = @import("../../environments/environments.zig");
const values_prompt = @import("../import_values.zig");

// Collection import: read a file, detect its source format, parse it to a Dover
// collection tree, and persist it as a new collection. One parser file per source
// format (see detect.zig for the roster). All-arena, best-effort: any outcome ends in
// a user-facing toast, never a crash.
pub const MAX_BYTES: usize = 16 << 20; // the import ceiling, which an export also keeps under
const READ_LIMIT = std.Io.Limit.limited(MAX_BYTES);

// Whether a file of `len` bytes is one Dover can import: an export over it is refused.
pub fn importable(len: usize) bool {
    return len <= MAX_BYTES;
}

// A parsed collection ready to persist: the root name + its folder/request subtree.
// Slices live in the parse arena; store.import_collection copies them out.
pub const Imported = struct {
    name: []const u8,
    // The source's own id for this collection (a Dover bundle's ref), so its variables can
    // follow it; folders carry theirs in their id. Empty for other formats.
    root_ref: []const u8 = "",
    folders: []const model.Folder = &.{},
    requests: []const model.Request = &.{},
    auth: model.Auth = .{}, // the collection's own auth; requests set to inherit use it
    // Scripts rewritten from another client's API that still hold a call with no Dover
    // equivalent (each starts with a `// dover:` line).
    script_notes: u32 = 0,
};

pub fn run(app: *App, path: []const u8) void {
    if (!app.store_ok) return;
    start(app, path) catch |e| toast_error(app, e);
}

fn toast_error(app: *App, e: anyerror) void {
    app.toast(switch (e) {
        error.Unsupported => "That file isn't a collection format we can import yet.",
        else => "Couldn't import that file.",
    }, .destructive);
}

// A Dover bundle with sealed variable values asks for the passphrase first (the prompt then
// calls finish); anything else imports straight away.
fn start(app: *App, path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = std.Io.Dir.cwd().readFileAlloc(app.sys.io, path, a, READ_LIMIT) catch return error.ReadFailed;
    if (sealed(a, bytes)) return values_prompt.open(app, path);
    return finish(app, path, null);
}

// How many collections the file at `path` brings: a Dover bundle's count, else 1 (every other
// format is one collection). For the confirm's wording only, so a file it can't read says 1.
pub fn collections_in(app: *App, path: []const u8) usize {
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = std.Io.Dir.cwd().readFileAlloc(app.sys.io, path, a, READ_LIMIT) catch return 1;
    // Most files aren't Dover bundles: only one that names its collections is parsed.
    if (std.mem.indexOf(u8, bytes, "\"collections\"") == null or bruno.sniff_bru(bytes)) return 1;
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return 1;
    if (detect.detect(root) != .dover) return 1;
    const list = root.object.get("collections") orelse return 1;
    if (list != .array) return 1;
    return @max(list.array.items.len, 1);
}

fn sealed(a: std.mem.Allocator, bytes: []const u8) bool {
    if (bruno.sniff_bru(bytes)) return false;
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return false;
    return detect.detect(root) == .dover and dover.is_sealed(root);
}

// Import the file at `path`. With `passphrase` a Dover bundle's sealed values are opened and
// filled in (error.AuthFailed when it is wrong); without, its variables come in by name with
// empty values.
pub fn finish(app: *App, path: []const u8, passphrase: ?[]const u8) !void {
    // The opened values pass through this arena: it wipes its memory as it frees it.
    var wipe = crypt.Zeroing{ .child = app.sys.gpa };
    var arena = std.heap.ArenaAllocator.init(wipe.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = std.Io.Dir.cwd().readFileAlloc(app.sys.io, path, a, READ_LIMIT) catch return error.ReadFailed;

    // A source yields one or more collections (a Dover workspace bundle carries
    // several); persist each into the current workspace.
    const parsed = try parse_bundle(a, app.sys.io, bytes, passphrase);

    // What a file from elsewhere brings may name local files: they are read only once allowed.
    // The whole workspace asks from then on; an imported request moved later keeps no mark.
    app.file_consent.mark_fed(app.sys.io, app.workspace_id());
    var last_id: []const u8 = "";
    var count: usize = 0;
    var notes: u32 = 0;
    var scopes: VarStore.ScopeMap = .empty;
    {
        app.store.begin_batch(); // one reload per collection, none of them drawn
        defer {
            app.store.end_batch();
            // Collections before a failed one are already in: point at the tree that holds them.
            app.workspace = app.store.workspace;
        }
        for (parsed.items.items) |res| {
            if (res.folders.len == 0 and res.requests.len == 0) continue;
            var ids: Store.IdMap = .{ .a = a };
            last_id = try app.store.import_collection_mapped(res.name, res.root_ref, res.auth, res.folders, res.requests, &ids);
            try add_scopes(a, &scopes, &ids, res.root_ref);
            count += 1;
            notes += res.script_notes;
        }
    }
    if (count == 0) return error.Unsupported;
    var sum: VarStore.ImportSummary = .{};
    if (parsed.vars) |doc| if (app.vars_ok) {
        sum = try app.var_store.import_bundle(doc, &scopes);
        environments.sync_name(app);
    };

    app.collections.select(last_id);
    app.collections.expand(last_id);
    app.import_dialog.open = false;
    app.import_dialog.file_len = 0;
    var buf: [160]u8 = undefined;
    const msg = summary(&buf, count, notes, sum);
    app.toast(msg, if (notes == 0) .success else .default);
}

// The import's toast: what came in, the variables added and the empty ones filled from the
// file, and how many converted scripts still need a hand.
fn summary(buf: []u8, count: usize, notes: u32, sum: VarStore.ImportSummary) []const u8 {
    const what = if (count == 1) "Collection imported" else "Workspace imported";
    var w = std.Io.Writer.fixed(buf);
    w.writeAll(what) catch return what;
    if (sum.variables > 0) w.print(". Added {d} variable{s}", .{ sum.variables, plural(sum.variables) }) catch return what;
    if (sum.filled > 0) w.print("{s} {d} empty value{s} from the file", .{
        if (sum.variables > 0) ", filled" else ". Filled", sum.filled, plural(sum.filled),
    }) catch return what;
    if (notes > 0) w.print(". {d} script{s} need{s} a manual look, marked // dover:", .{
        notes, plural(notes), if (notes == 1) "s" else "",
    }) catch return what;
    return w.buffered();
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

// Maps the bundle's collection and folder ids to where they landed, as variable scopes.
pub fn add_scopes(a: std.mem.Allocator, scopes: *VarStore.ScopeMap, ids: *const Store.IdMap, root_ref: []const u8) !void {
    var it = ids.map.iterator();
    while (it.next()) |kv| {
        const root = std.mem.eql(u8, kv.key_ptr.*, root_ref);
        try scopes.put(a, kv.key_ptr.*, .{ .scope_type = if (root) .collection else .folder, .id = kv.value_ptr.* });
    }
}

pub const Parsed = struct {
    items: std.ArrayList(Imported),
    vars: ?vars_codec.Doc = null, // a Dover bundle's variables, keyed by its own ids
};

// Sniff the source format from the file bytes and parse it to one or more collections.
// The .bru text format is neither JSON nor meaningfully YAML, so it is sniffed first;
// everything else parses as JSON, falling back to YAML (OpenAPI/Insomnia v5), then is
// routed by content (see detect.zig).
pub fn parse_bytes(a: std.mem.Allocator, bytes: []const u8) !std.ArrayList(Imported) {
    return (try parse_bundle(a, std.Io.Threaded.global_single_threaded.io(), bytes, null)).items;
}

pub fn parse_bundle(a: std.mem.Allocator, io: std.Io, bytes: []const u8, passphrase: ?[]const u8) !Parsed {
    var results: std.ArrayList(Imported) = .empty;
    if (bruno.sniff_bru(bytes)) {
        try results.append(a, try converted(a, .bruno, try bruno.parse_bru(a, bytes)));
        return .{ .items = results };
    }
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch
        (yaml.parse(a, bytes) catch return error.Unsupported);
    switch (detect.detect(root)) {
        .dover => {
            var values: dover.Values = .{};
            const opened = if (passphrase != null and dover.is_sealed(root)) blk: {
                values = try dover.unseal(a, io, bytes, root, passphrase.?);
                break :blk &values;
            } else null;
            try results.appendSlice(a, try dover.parse(a, root, opened));
            return .{ .items = results, .vars = try dover.parse_vars(a, root, opened) };
        },
        .postman => try results.append(a, try converted(a, .postman, try postman.parse(a, root))),
        .insomnia => try results.append(a, try converted(a, .insomnia, try insomnia.parse(a, root))),
        .openapi => try results.append(a, try openapi.parse(a, root)),
        .bruno => try results.append(a, try converted(a, .bruno, try bruno.parse(a, root))),
        .unknown => return error.Unsupported,
    }
    return .{ .items = results };
}

// Another client's scripts, rewritten onto dover.* (see script_convert.zig).
fn converted(a: std.mem.Allocator, dialect: script_convert.Dialect, in: Imported) !Imported {
    var out = in;
    const tree = try script_convert.convert_tree(a, dialect, in.folders, in.requests, &out.script_notes);
    out.folders = tree.folders;
    out.requests = tree.requests;
    return out;
}

const testing = std.testing;

test "parse_bytes routes yaml, bru, and json sources end to end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // OpenAPI YAML
    const oa = try parse_bytes(a,
        \\openapi: 3.0.0
        \\info:
        \\  title: Pet API
        \\paths:
        \\  /pets:
        \\    get:
        \\      summary: List pets
    );
    try testing.expectEqual(@as(usize, 1), oa.items.len);
    try testing.expectEqualStrings("Pet API", oa.items[0].name);

    // Bruno single .bru
    const br = try parse_bytes(a,
        \\meta {
        \\  name: Ping
        \\  type: http
        \\}
        \\
        \\get {
        \\  url: https://api/ping
        \\}
    );
    try testing.expectEqual(@as(usize, 1), br.items.len);
    try testing.expectEqualStrings("https://api/ping", br.items[0].requests[0].url);

    // Insomnia v4 JSON
    const ins = try parse_bytes(a,
        \\{ "_type": "export", "__export_format": 4, "resources": [
        \\  { "_id": "wrk", "_type": "workspace", "name": "WS" },
        \\  { "_id": "r", "_type": "request", "parentId": "wrk", "name": "Get", "method": "GET", "url": "https://api/x" } ] }
    );
    try testing.expectEqual(@as(usize, 1), ins.items.len);
    try testing.expectEqualStrings("WS", ins.items[0].name);

    // Unknown
    try testing.expectError(error.Unsupported, parse_bytes(a, "{\"nope\":1}"));
}

test "a sealed bundle parses with the passphrase, refuses a wrong one, and skips to empty values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    const export_dover = @import("../export/dover.zig");
    const col = model.Collection{ .id = "col_1", .name = "C", .requests = &.{.{ .id = "r", .name = "R", .method = .GET, .url = "/" }} };
    const vars: export_dover.Vars = .{ .variables = &.{.{ .id = "v1", .scope_type = .collection, .scope_id = "col_1", .key = "k", .value = "secret-v" }} };
    const bytes = try export_dover.collection_bundle(a, &col, .{ .vars = vars, .seal = .{ .io = io, .passphrase = "pass-word" } });
    try testing.expect(sealed(a, bytes));

    try testing.expectError(error.AuthFailed, parse_bundle(a, io, bytes, "not-it"));
    const skipped = try parse_bundle(a, io, bytes, null);
    try testing.expectEqualStrings("", skipped.vars.?.variables[0].value);
    try testing.expectEqualStrings("col_1", skipped.items.items[0].root_ref);
    const opened = try parse_bundle(a, io, bytes, "pass-word");
    try testing.expectEqualStrings("secret-v", opened.vars.?.variables[0].value);

    // A plain bundle never asks.
    const plain = try export_dover.collection_bundle(a, &col, .{ .vars = vars });
    try testing.expect(!sealed(a, plain));
}

test "an export must fit what an import reads" {
    try testing.expect(importable(MAX_BYTES));
    try testing.expect(!importable(MAX_BYTES + 1));
}

test "the bundle's root becomes a collection scope and its folders folder scopes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var landed: Store.IdMap = .{ .a = a };
    try landed.map.put(a, "fld_root", "col_new");
    try landed.map.put(a, "fld_child", "fld_new");
    var scopes: VarStore.ScopeMap = .empty;
    try add_scopes(a, &scopes, &landed, "fld_root");
    try testing.expectEqual(model.Scope.collection, scopes.get("fld_root").?.scope_type);
    try testing.expectEqualStrings("col_new", scopes.get("fld_root").?.id);
    try testing.expectEqual(model.Scope.folder, scopes.get("fld_child").?.scope_type);
}

test "the import toast reports added and filled variables and scripts to look at" {
    var buf: [160]u8 = undefined;
    try testing.expectEqualStrings("Collection imported", summary(&buf, 1, 0, .{}));
    try testing.expectEqualStrings("Workspace imported. Added 3 variables, filled 1 empty value from the file", summary(&buf, 2, 0, .{ .variables = 3, .filled = 1 }));
    try testing.expectEqualStrings("Collection imported. Filled 2 empty values from the file", summary(&buf, 1, 0, .{ .filled = 2 }));
    try testing.expectEqualStrings("Collection imported. 1 script needs a manual look, marked // dover:", summary(&buf, 1, 1, .{}));
}
