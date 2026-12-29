const std = @import("std");
const zigui = @import("zigui");
const ta = zigui.kit.textarea;
const model = @import("../../model/root.zig");
const url_query = @import("../../model/url_query.zig");
const code_editor = @import("../../core/widget/code_editor.zig");
const hl = @import("../../core/widget/highlight.zig");
const App = @import("../../app.zig").App;
const pretty = @import("../response/pretty.zig");
const Sys = @import("../../platform/sys.zig").Sys;
const draft_store = @import("../../store/draft_store.zig");
const path_vars_mod = @import("path_vars.zig");

// How long the request body (and GraphQL variables) and each script may get. A buffer starts at
// its text plus ROOM and grows toward the bound as the text does; an edit past the bound is
// refused and the editor says so (limit_note).
pub const REQ_BODY_MAX: usize = 16 << 20;
pub const SCRIPT_MAX: usize = 1 << 20;
// Free room kept past the text of an editable buffer, so a frame's typing or paste (zigui pastes
// at most 4096 bytes) never meets the end before keep_room grows it the next frame.
const ROOM: usize = 16 << 10;
// A Preview re-indent longer than this shows the body as received: indenting a deeply nested
// minified body can multiply it.
const PRETTY_MAX: usize = 2 * model.ResponseRecord.BODY_CAP;
// Rows per params/headers/form table. A browser's "Copy as cURL" carries 15 to 20 headers on
// its own, so 16 refused real pastes; an unused row costs no resident memory (.bss, unread).
pub const MAX_KV = 32;
const KV_ID_CAP = 64; // ids.SAFE_MAX, the longest id the store takes: a Dover Legacy id (a UUID) is longer than one Dover mints

// A single editable key-value row (a params/headers/form entry). key + value are
// real text_inputs; enabled is a toggle. `id` is kept so a save preserves the
// entry's identity; overflow flags mirror the URL's: a stored key/value larger than
// the field holds is shown truncated but saved from the stored value, not lost.
pub const KvRow = struct {
    key: zigui.TextField = .{},
    value: zigui.TextField = .{},
    enabled: bool = true,
    file: bool = false, // multipart body only: this part is a file upload (value = path)
    id: [KV_ID_CAP]u8 = undefined,
    id_len: usize = 0,
    key_overflow: bool = false,
    value_overflow: bool = false,
    // A cut key's or value's stored length, for the note shown in its place (too_long_text).
    key_len: usize = 0,
    value_len: usize = 0,
};

// A draft table: rows[0..count] are live (the pool is .bss-undefined, so count is
// authoritative and the tail is never read).
// `hidden` counts the stored rows past the table's room: they can't be shown or edited here,
// and a save, a send or a working copy carries them on as they were read, never drops them.
// `rest` is those rows, copied when the table was read (the request they came from may be
// reloaded under an open tab); `rest_lost` when there was no memory for the copy, and then the
// tab is saved from the stored request alone, as one with a cut value is.
pub const KvSet = struct {
    rows: [MAX_KV]KvRow = undefined,
    count: usize = 0,
    hidden: usize = 0,
    rest: []const model.KeyValueEntry = &.{},
    rest_lost: bool = false,
};

const ASSERT_OP_CAP = 16;

// A single editable declarative-assertion row: expr + value are text_inputs, op is a
// small string set from the operator dropdown. Mirrors KvRow's overflow/id handling.
pub const AssertRow = struct {
    expr: zigui.TextField = .{},
    value: zigui.TextField = .{},
    op: [ASSERT_OP_CAP]u8 = undefined,
    op_len: usize = 0,
    enabled: bool = true,
    id: [KV_ID_CAP]u8 = undefined,
    id_len: usize = 0,
    expr_overflow: bool = false,
    value_overflow: bool = false,
    expr_len: usize = 0, // stored lengths, for the note a cut one shows instead
    value_len: usize = 0,
    op_rect: [4]f32 = .{ 0, 0, 0, 0 }, // the operator trigger's screen rect, anchor for its dropdown
    expr_rect: [4]f32 = .{ 0, 0, 0, 0 }, // the expression cell's screen rect, anchor for res.* completion

    pub fn op_slice(self: *const AssertRow) []const u8 {
        return self.op[0..self.op_len];
    }
    pub fn set_op(self: *AssertRow, s: []const u8) void {
        const n = @min(s.len, self.op.len);
        @memcpy(self.op[0..n], s[0..n]);
        self.op_len = n;
    }
};

pub const AssertSet = struct {
    rows: [MAX_KV]AssertRow = undefined,
    count: usize = 0,
    // Stored rows past the table's room, carried on as they were read (see KvSet).
    hidden: usize = 0,
    rest: []const model.Assert = &.{},
    rest_lost: bool = false,
};

// Stable-address editor state for the request panel's real textareas (body +
// scripts) and the response body view. Each text buffer comes from `gpa`, sized to its text
// (plus room to type in an editable one) and freed or resized when the text is replaced; the
// textarea kit edits it in place. (Re)seeded when the active tab changes. This whole struct
// is a `.bss` pool in main (demand-paged, off-binary), set up by reset_editor_pool.
const Editors = @This();

gpa: std.mem.Allocator = std.heap.smp_allocator,
// The editors' highlighters, colouring only the rows each one draws, and the theme's colours
// for them, set by highlight().
body_hl: hl.Highlighter = .{ .lang = .json },
gqlvars_hl: hl.Highlighter = .{ .lang = .json },
pre_hl: hl.Highlighter = .{ .lang = .js },
post_hl: hl.Highlighter = .{ .lang = .js },
msg_hl: hl.Highlighter = .{ .lang = .js },
resp_hl: hl.Highlighter = .{ .lang = .json },
colors: [hl.ROLES]zigui.Rgba = undefined,
// The over-the-bound note is up for the edit that hit it; cleared once no editor is full.
limit_shown: bool = false,
body_buf: []u8 = &.{},
body: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } },

pre_buf: []u8 = &.{},
pre: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } },
post_buf: []u8 = &.{},
post: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } },
// gRPC On Message hook (Before Invoke / After Response reuse pre/post).
msg_buf: []u8 = &.{},
msg: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } },
msg_overflow: bool = false,
// GraphQL variables editor (JSON). The query reuses the `body` editor.
gqlvars_buf: []u8 = &.{},
gqlvars: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } },
gqlvars_overflow: bool = false,
// GraphQL WebSocket subscription connection_init: a one-line JSON override. Single-line like the
// bearer/basic fields; empty means the auth credential auto-derives the payload (see net/http/builder).
gqlinit: zigui.TextField = .{},
gqlinit_overflow: bool = false,

resp_buf: []u8 = &.{},
resp: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } },
// The response whose body is currently loaded into `resp`; re-seeds when a new send
// lands on the same tab (set on every seed, so an uninitialized value never matches).
loaded_resp: ?*const model.ResponseRecord = null,
// Bumped whenever `resp`'s text is rewritten (a new response, a Preview reformat): a cache over
// that text keys on this, since the buffer's address never changes.
resp_rev: u64 = 0,
// Decoded image response, when the content-type is an image. Re-decoded when the response
// changes; null otherwise. Null-initialized once at boot (the pool is .bss undefined).
resp_image: ?zigui.ImageSource = null,
// Which form the response buffer currently holds (0 raw, 2 pretty-json, 3 pretty-xml), so
// Preview re-indents once per view change rather than every frame. Reset on response change.
resp_form: u8 = 0,

// Editable request fields (the URL, method, and body kind), seeded per tab
// alongside the body/script buffers.
url: zigui.TextField = .{},
protocol: model.Protocol = .http,
method: model.Method = .GET,
body_kind: model.Body.Kind = .none,
// gRPC draft: the schema file + the selected call. The request message reuses the `body` editor.
grpc_proto: [512]u8 = undefined,
grpc_proto_len: usize = 0,
grpc_service: [128]u8 = undefined,
grpc_service_len: usize = 0,
grpc_method: [128]u8 = undefined,
grpc_method_len: usize = 0,
grpc_client_streaming: bool = false,
grpc_server_streaming: bool = false,
// GraphQL draft: the operation to run (single-line). Query reuses `body`, variables `gqlvars`.
gql_operation: [128]u8 = undefined,
gql_operation_len: usize = 0,
gql_sub_transport: model.GraphQL.SubTransport = .graphql_transport_ws, // subscription transport pick
// Which single-line text_input owns the caret (0 = none): the URL and every KV /
// auth cell share this one register (one native editor at a time). A field renders
// `.focused = focused_input == its id`, its on_focus sets this, a click that misses
// every field blurs it. url_spans / kv_spans recolor the focused field's {{var}} /
// :path tokens live (recomputed each frame; only out[0..n] is read).
focused_input: u32 = 0,
// The one-line fields as the last frame built them, top to bottom: Tab moves along it.
// `ring_built` is the frame in progress; `ring_turn` makes it the one Tab reads.
ring: [RING_MAX]u32 = undefined,
ring_len: usize = 0,
ring_built: [RING_MAX]u32 = undefined,
ring_built_len: usize = 0,
// The table whose rows start at the top of the shared table scroll (kv_editor's set index), as
// the last frame built it: only there can a cell reached by Tab be scrolled into view by its
// row number. NO_TABLE for any other layout (two tables in one scroll, the phone's cards).
reveal_set: u32 = NO_TABLE,
reveal_set_built: u32 = NO_TABLE,
url_spans: [16]ta.TextSpan = undefined,
kv_spans: [16]ta.TextSpan = undefined,
// Editable params/headers/form tables, seeded per tab, emitted on save. The emit
// arrays back the slices apply_to hands to update_request (valid until next seed).
params_set: KvSet = .{},
// The `:name` variables of the URL's path, derived from it as it changes (path_vars.zig).
path_vars: path_vars_mod.PathVars = .{},
header_set: KvSet = .{},
form_set: KvSet = .{},
uploads_set: KvSet = .{}, // GraphQL file uploads: each row's key = variable name, value = file path
params_emit: [MAX_KV]model.KeyValueEntry = undefined,
header_emit: [MAX_KV]model.KeyValueEntry = undefined,
form_emit: [MAX_KV]model.KeyValueEntry = undefined,
uploads_emit: [MAX_KV]model.KeyValueEntry = undefined,
// The hidden rows of every table, copied at the last read; emptied at the next one.
rest_arena: ?std.heap.ArenaAllocator = null,
// Set when a table's shown rows and its rest could not be joined for want of memory: what
// apply_to returned then holds the base's rows for that table, not the tab's.
join_failed: bool = false,
// A table with hidden rows emits its shown rows and then that rest, into these.
params_long: std.ArrayListUnmanaged(model.KeyValueEntry) = .empty,
header_long: std.ArrayListUnmanaged(model.KeyValueEntry) = .empty,
form_long: std.ArrayListUnmanaged(model.KeyValueEntry) = .empty,
uploads_long: std.ArrayListUnmanaged(model.KeyValueEntry) = .empty,
assert_long: std.ArrayListUnmanaged(model.Assert) = .empty,
assert_set: AssertSet = .{},
assert_emit: [MAX_KV]model.Assert = undefined,
// Editable auth: the type (from the Auth type menu) and the credential fields.
auth_kind: model.Auth.Kind = .inherit,
bearer: zigui.TextField = .{},
basic_user: zigui.TextField = .{},
basic_pass: zigui.TextField = .{},
bearer_overflow: bool = false,
basic_user_overflow: bool = false,
basic_pass_overflow: bool = false,
// The stored lengths of the URL and the auth fields, for the note a cut one shows instead.
url_len: usize = 0,
bearer_len: usize = 0,
basic_user_len: usize = 0,
basic_pass_len: usize = 0,
gqlinit_len: usize = 0,
pass_reveal: bool = false, // the Basic password eye toggle (show plaintext)
// A stored field larger than its editor buffer is shown truncated but must NOT be
// saved truncated: on save the stored (full) value is kept for an overflowed
// field, and it does not count toward dirty (it cannot be edited).
url_overflow: bool = false,
// The URL bar shows the request's base with the params table's rows that go out as its query;
// an edit on either side is carried to the other (sync_query). These are the two as they were
// last in step, and the base apply_to hands out (the bar less its query).
q_bar: u64 = 0,
q_table: u64 = 0,
// The table's query would not fit the bar: the bar shows the base alone and the table holds the
// query, which moves only from there until it fits again.
query_hidden: bool = false,
url_base: [@typeInfo(@FieldType(zigui.TextField, "buf")).array.len]u8 = undefined,
body_overflow: bool = false,
pre_overflow: bool = false,
post_overflow: bool = false,

// The loaded tab's id, an owned copy: the tab pool reuses a closed tab's slot in place, so a
// slice into it would match the new tab's id and skip its reseed.
loaded_id: [64]u8 = undefined,
loaded_id_len: usize = 0,
// Whether the currently-loaded tab is an unsaved draft, so a switch flushes its
// editor content to <state>/drafts/<id>.toml. Explicitly reset in main (the .bss
// pool leaves it garbage until then).
loaded_draft: bool = false,
// Whether the loaded tab's editors currently differ from its stored request. The
// workbench recomputes this each frame (after ensure); a switch reads it here to
// persist a working copy only for an actually-edited saved tab. Reset in main.
loaded_dirty: bool = false,
// Whether any editor field overflowed its buffer (an uneditable, truncated value).
// Such a saved tab is never persisted to a working copy: the overflow value cannot
// survive the blank-based apply_to, so it would be lost. Recomputed by the workbench.
loaded_overflow: bool = false,
// Content hash at the last crash-window flush, or at seed so an unedited tab is not rewritten.
// The workbench writes the working copy whenever content_hash differs from it.
last_flush_hash: u64 = 0,
// The loaded saved tab's stored request is gone from this tree (another branch, a pull): its
// working copy belongs to a request that may come back, so a switch away never deletes it.
loaded_absent: bool = false,
// The stored version the loaded saved tab's edits started from (draft_store.request_hash), kept
// beside its working copy so the copy is never applied over a request that changed under it.
loaded_base: u64 = 0,
// The loaded tab's working copy was made against another version of its request (another
// branch), or by a build that didn't record its version: the tab asks whether to keep it.
// `stale_base` is the version the copy names, kept until the person decides; null when unknown.
loaded_stale: bool = false,
stale_base: ?u64 = null,
stale_branch_buf: [200]u8 = undefined,
stale_branch_len: usize = 0,
// The branch working copies are made on, for the note an aside copy carries. Set by the
// workbench from the sync status; empty outside git.
branch_buf: [200]u8 = undefined,
branch_len: usize = 0,

// (Re)load the buffers from the active tab's request + response. Called each
// frame the workbench renders; cheap no-op once loaded. `sys` is null only in
// tests (which never use draft tabs), where draft flush/hydrate is skipped.
pub fn ensure(self: *Editors, sys: ?Sys, tab: model.Tab) void {
    // The pool is a .bss `undefined` block, so loaded_id_len is garbage until the
    // first seed. Clamp the slice so an uninitialized length can't read out of
    // bounds; a garbage length mismatches on length below and reseeds.
    const loaded = self.loaded_id[0..@min(self.loaded_id_len, self.loaded_id.len)];
    if (std.mem.eql(u8, loaded, tab.id)) {
        // Same tab, but a send may have landed a new response since last frame:
        // refresh only the response body view (the request buffers are untouched).
        self.keep_room();
        self.sync_query();
        self.path_vars.sync(self.url.slice()); // rows follow the URL as it is edited
        if (tab.response != self.loaded_resp) {
            self.load_resp(tab.response);
            self.resp_rev +%= 1;
            self.loaded_resp = tab.response;
            self.reseed_image(sys, tab.response);
            self.resp_form = 0;
        }
        return;
    }

    // Only the active tab lives in RAM: write the outgoing tab's working copy before the pool is
    // overwritten. A draft's file is its content; a saved tab keeps a copy only while it has
    // unsaved edits and no overflowed field (which can't round-trip through the blank base).
    if (loaded.len > 0) if (sys) |s| {
        if (self.loaded_draft or (self.loaded_dirty and !self.loaded_overflow)) {
            self.save_copy(s, loaded);
        } else if (!self.loaded_draft and !self.loaded_absent)
            draft_store.delete(s, loaded);
    };

    // Seed the incoming tab. A draft hydrates from its on-disk file; a saved tab from
    // its working copy if one exists (unsaved edits carried across the switch), else
    // the stored request; anything without a request is blank.
    self.loaded_absent = false;
    self.loaded_stale = false;
    if (tab.draft) {
        self.hydrate(sys, tab.id, &model.Request.blank);
    } else if (tab.request) |req| {
        self.hydrate_saved(sys, tab.id, req);
    } else {
        self.seed_from(&model.Request.blank);
        self.loaded_absent = true;
    }
    self.loaded_draft = tab.draft;
    self.loaded_dirty = false; // re-established by the workbench once it computes dirty
    self.loaded_overflow = false;
    self.last_flush_hash = self.content_hash(); // baseline: the just-seeded content is on disk

    self.focused_input = 0; // a fresh tab starts idle (highlighted), not editing
    self.pass_reveal = false; // and a masked password
    self.load_resp(tab.response);
    self.resp_rev +%= 1;
    self.loaded_resp = tab.response;
    self.reseed_image(sys, tab.response);
    self.resp_form = 0;
    const n = @min(tab.id.len, self.loaded_id.len);
    @memcpy(self.loaded_id[0..n], tab.id[0..n]);
    self.loaded_id_len = n;
}

// Decode the response into a GPU image when its content-type is an image; drop any previous
// one. No-op without a Sys (tests) or on a decode failure (the text view stays).
fn reseed_image(self: *Editors, sys: ?Sys, resp: ?*const model.ResponseRecord) void {
    if (self.resp_image) |*img| {
        img.deinit();
        self.resp_image = null;
    }
    const s = sys orelse return;
    const r = resp orelse return;
    if (!is_image_response(r)) return;
    if (zigui.ImageSource.decode(s.gpa, r.body_text)) |img| {
        self.resp_image = img;
    } else |_| {}
}

// The response image again from the response's own body, after its texture went with the GPU
// device (Android drops it with the surface when Dover is left). The body is there for as long
// as the image is: a different response reseeds the image first. A body that no longer decodes
// drops the image, and the view says so.
pub fn keep_image(self: *Editors) void {
    const img = if (self.resp_image) |*p| p else return;
    if (!img.lost()) return;
    const r = self.loaded_resp orelse {
        img.deinit();
        self.resp_image = null;
        return;
    };
    img.reload(r.body_text) catch {
        img.deinit();
        self.resp_image = null;
    };
}

fn is_image_response(r: *const model.ResponseRecord) bool {
    for (r.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.key, "content-type") and std.mem.indexOf(u8, h.value, "image/") != null) return true;
    }
    return false;
}

// Seed all editor buffers from a request (the store request, a draft file, or the
// blank template - blank fields seed empty and clear the overflow flags).
fn seed_from(self: *Editors, req: *const model.Request) void {
    // gRPC reuses the body editor for its request message; GraphQL for its query text.
    const body_src = switch (req.protocol) {
        .grpc => req.grpc.message,
        .graphql => req.graphql.query,
        else => req.body.raw_text,
    };
    // A text past its bound (or a buffer that couldn't be had) loads what fits and is flagged
    // overflowed, so a save keeps the stored text instead of the cut one.
    self.body_overflow = !self.load(&self.body, &self.body_buf, body_src, REQ_BODY_MAX, ROOM);
    const sc = req.script;
    self.pre_overflow = !self.load(&self.pre, &self.pre_buf, sc.pre_request, SCRIPT_MAX, ROOM);
    self.post_overflow = !self.load(&self.post, &self.post_buf, sc.post_response, SCRIPT_MAX, ROOM);
    self.msg_overflow = !self.load(&self.msg, &self.msg_buf, sc.on_message, SCRIPT_MAX, ROOM);
    const vars = req.graphql.variables;
    self.gqlvars_overflow = !self.load(&self.gqlvars, &self.gqlvars_buf, vars, REQ_BODY_MAX, ROOM);
    self.gqlinit_overflow = seed_field(&self.gqlinit, req.graphql.connection_init);
    self.gqlinit_len = req.graphql.connection_init.len;
    // TextField.set asserts len <= its buffer, so clamp; track the overflow.
    const url_n = @min(req.url.len, self.url.buf.len);
    self.url.set(req.url[0..url_n]);
    self.url_overflow = req.url.len > url_n;
    self.url_len = req.url.len;
    self.path_vars.seed(req.path_variables, req.url);
    self.protocol = req.protocol;
    self.method = req.method;
    self.body_kind = req.body.kind;
    self.set_grpc_proto(req.grpc.proto_path);
    self.set_grpc_service(req.grpc.service);
    self.set_grpc_method(req.grpc.method);
    self.grpc_client_streaming = req.grpc.client_streaming;
    self.grpc_server_streaming = req.grpc.server_streaming;
    self.set_gql_operation(req.graphql.operation_name);
    self.gql_sub_transport = req.graphql.sub_transport;
    if (self.rest_arena) |*a| {
        _ = a.reset(.retain_capacity);
    } else self.rest_arena = .init(self.gpa);
    const rest = self.rest_arena.?.allocator();
    // A URL still holding a query (one not read from a file, which comes apart on load) gives
    // its pairs to the table first, as a send would.
    const q: url_query.Normal = if (req.protocol != .grpc and url_query.split(req.url).has_query)
        url_query.normalize(rest, req.url, req.params) catch .{ .url = req.url, .params = req.params }
    else
        .{ .url = req.url, .params = req.params };
    seed_kv(&self.params_set, q.params, rest);
    self.seed_query(q);
    seed_kv(&self.header_set, req.headers, rest);
    seed_kv(&self.form_set, req.body.form_entries, rest);
    seed_kv(&self.uploads_set, req.graphql.uploads, rest);
    seed_assert(&self.assert_set, req.assertions, rest);
    self.auth_kind = req.auth.kind;
    self.bearer_overflow = seed_field(&self.bearer, req.auth.bearer_token);
    self.basic_user_overflow = seed_field(&self.basic_user, req.auth.basic_username);
    self.basic_pass_overflow = seed_field(&self.basic_pass, req.auth.basic_password);
    self.bearer_len = req.auth.bearer_token.len;
    self.basic_user_len = req.auth.basic_username.len;
    self.basic_pass_len = req.auth.basic_password.len;
}

pub const Parts = struct {
    method: model.Method,
    url: []const u8,
    params: []const model.KeyValueEntry = &.{},
    path_variables: []const model.KeyValueEntry = &.{},
    headers: []const model.KeyValueEntry = &.{},
    body: model.Body = .{},
    auth: model.Auth = .{},
};

// Whether `p` fits the editors whole: a part cut to fit would read back as the stored request's
// (the overflow rule), and a row past `rows_max` would be sent with no row to show it.
pub fn parts_fit(p: Parts, rows_max: usize) bool {
    const FIELD = @typeInfo(@FieldType(zigui.TextField, "buf")).array.len;
    if (p.params.len + query_pairs(p.url) > rows_max) return false;
    if (p.headers.len > rows_max or p.body.form_entries.len > rows_max) return false;
    if (p.url.len > FIELD) return false;
    if (p.body.raw_text.len > REQ_BODY_MAX) return false;
    const fields = [_][]const u8{ p.auth.bearer_token, p.auth.basic_username, p.auth.basic_password };
    for (fields) |s| if (s.len > FIELD) return false;
    for ([_][]const model.KeyValueEntry{ p.params, p.path_variables, p.headers, p.body.form_entries }) |rows| {
        for (rows) |e| if (e.key.len > FIELD or e.value.len > FIELD) return false;
    }
    return true;
}

// The keyed pairs of a URL's query, each of which takes a params row.
fn query_pairs(url: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, url_query.split(url).query, '&');
    while (it.next()) |pair| {
        const key = pair[0 .. std.mem.indexOfScalar(u8, pair, '=') orelse pair.len];
        if (key.len > 0) n += 1;
    }
    return n;
}

// Replace what `p` covers and keep the rest (scripts, checks, protocol). The caller checked
// parts_fit(p), and `p` must not point into these editors: every part is copied in.
pub fn set_parts(self: *Editors, p: Parts) void {
    std.debug.assert(parts_fit(p, std.math.maxInt(usize)));
    std.debug.assert(self.protocol == .http);
    const rest = if (self.rest_arena) |*ar| ar.allocator() else blk: {
        self.rest_arena = .init(self.gpa);
        break :blk self.rest_arena.?.allocator();
    };
    self.method = p.method;
    self.url.set(p.url);
    self.url_overflow = false;
    self.url_len = p.url.len;
    self.path_vars.seed(p.path_variables, p.url);
    const q = url_query.normalize(rest, p.url, p.params) catch url_query.Normal{ .url = p.url, .params = p.params };
    seed_kv(&self.params_set, q.params, rest);
    self.seed_query(q);
    seed_kv(&self.header_set, p.headers, rest);
    self.body_kind = p.body.kind;
    self.body_overflow = !self.load(&self.body, &self.body_buf, p.body.raw_text, REQ_BODY_MAX, ROOM);
    seed_kv(&self.form_set, p.body.form_entries, rest);
    self.auth_kind = p.auth.kind;
    self.bearer_overflow = seed_field(&self.bearer, p.auth.bearer_token);
    self.basic_user_overflow = seed_field(&self.basic_user, p.auth.basic_username);
    self.basic_pass_overflow = seed_field(&self.basic_pass, p.auth.basic_password);
    self.bearer_len = p.auth.bearer_token.len;
    self.basic_user_len = p.auth.basic_username.len;
    self.basic_pass_len = p.auth.basic_password.len;
}

// Seed the editors from the tab's on-disk working copy if one exists (unsaved edits),
// else from `fallback` (the stored request, or the blank template for a fresh draft).
pub fn branch(self: *const Editors) []const u8 {
    return self.branch_buf[0..@min(self.branch_len, self.branch_buf.len)];
}

pub fn set_branch(self: *Editors, name: []const u8) void {
    const n = @min(name.len, self.branch_buf.len);
    @memcpy(self.branch_buf[0..n], name[0..n]);
    self.branch_len = n;
}

// A saved tab: its working copy over the stored request. A copy made against another version
// (or one that didn't say which) is still shown, never silently: the tab asks first.
fn hydrate_saved(self: *Editors, sys: ?Sys, uid: []const u8, req: *const model.Request) void {
    self.hydrate(sys, uid, req);
    const s = sys orelse return;
    const base = draft_store.request_hash(s, req.*);
    self.loaded_base = base;
    self.stale_base = null;
    self.stale_branch_len = 0;
    if (!draft_store.exists(s, uid)) return;
    const stored = draft_store.load_base(s, uid);
    if (stored) |b| if (b.hash == base) return;
    self.loaded_stale = true;
    if (stored) |b| {
        self.stale_base = b.hash;
        const n = @min(b.branch().len, self.stale_branch_buf.len);
        @memcpy(self.stale_branch_buf[0..n], b.branch()[0..n]);
        self.stale_branch_len = n;
    }
}

pub fn stale_branch(self: *const Editors) []const u8 {
    return self.stale_branch_buf[0..@min(self.stale_branch_len, self.stale_branch_buf.len)];
}

// Write the loaded tab's working copy: a draft as is; a saved request's with the version its
// edits count from (the one it named, while it is stale and the person hasn't chosen).
pub fn save_copy(self: *Editors, sys: Sys, uid: []const u8) void {
    // On the blank base a table that could not be joined would be written empty, and the copy
    // would then read as an edit that deletes its rows: keep the copy there is instead.
    self.join_failed = false;
    const content = self.apply_to(&model.Request.blank);
    if (self.join_failed) return;
    if (self.loaded_draft) return draft_store.save(sys, uid, content);
    if (self.loaded_absent) return;
    if (self.loaded_stale) {
        if (self.stale_base) |h| return draft_store.save_based(sys, uid, content, h, self.stale_branch());
        return draft_store.save(sys, uid, content);
    }
    draft_store.save_based(sys, uid, content, self.loaded_base, self.branch());
}

// Keep the stale working copy: its edits now count from the version showing, and a save
// overwrites that version.
pub fn keep_stale(self: *Editors, sys: Sys, uid: []const u8) void {
    self.loaded_stale = false;
    if (!self.loaded_overflow) self.save_copy(sys, uid); // a copy can't hold an overflowing value
}

// Drop the stale working copy and show the stored version.
pub fn discard_stale(self: *Editors, sys: Sys, uid: []const u8) void {
    draft_store.delete(sys, uid);
    self.loaded_stale = false;
    self.invalidate();
}

fn hydrate(self: *Editors, sys: ?Sys, uid: []const u8, fallback: *const model.Request) void {
    if (sys) |s| {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        if (draft_store.load(s, arena.allocator(), uid)) |wc| {
            self.seed_from(&wc);
            return;
        }
    }
    self.seed_from(fallback);
}

// Whether any editable field is showing a truncated (overflowed) stored value. Used
// to keep such a tab out of the working-copy path (its full value only lives in the
// store, and would be lost round-tripping through apply_to's blank base).
pub fn any_overflow(self: *const Editors) bool {
    if (self.url_overflow or self.body_overflow or self.pre_overflow or self.post_overflow or self.msg_overflow or self.gqlvars_overflow or self.gqlinit_overflow) return true;
    if (self.bearer_overflow or self.basic_user_overflow or self.basic_pass_overflow) return true;
    if (kv_overflow(&self.params_set) or kv_overflow(&self.header_set) or kv_overflow(&self.form_set) or kv_overflow(&self.uploads_set)) return true;
    if (self.assert_set.rest_lost) return true;
    for (self.assert_set.rows[0..self.assert_set.count]) |*r| if (r.expr_overflow or r.value_overflow) return true;
    return false;
}

fn kv_overflow(set: *const KvSet) bool {
    if (set.rest_lost) return true;
    for (set.rows[0..set.count]) |*r| if (r.key_overflow or r.value_overflow) return true;
    return false;
}

// Whether the editors hold anything beyond a blank request, so closing a draft with
// typed content prompts to save while an untouched new draft closes without a prompt.
pub fn has_content(self: *const Editors) bool {
    return self.url.slice().len > 0 or self.body.buf.slice().len > 0 or
        self.pre.buf.slice().len > 0 or self.post.buf.slice().len > 0 or self.msg.buf.slice().len > 0 or
        self.gqlvars.buf.slice().len > 0 or self.gqlinit.slice().len > 0 or
        self.params_set.count > 0 or self.header_set.count > 0 or self.form_set.count > 0 or self.uploads_set.count > 0 or
        self.assert_set.count > 0 or
        self.bearer.slice().len > 0 or self.basic_user.slice().len > 0 or self.basic_pass.slice().len > 0 or
        self.method != .GET or self.body_kind != .none or self.auth_kind != .inherit or self.protocol != .http;
}

// A fingerprint of every editable field, so the workbench can tell when the active
// tab's content actually changed (and flush a working copy) without re-reading disk.
// Covers exactly what apply_to writes, so it is stable across a flush/hydrate round.
pub fn content_hash(self: *const Editors) u64 {
    var w = std.hash.Wyhash.init(0);
    w.update(&.{ @backingInt(self.method), @backingInt(self.body_kind), @backingInt(self.auth_kind), @backingInt(self.protocol) });
    w.update(self.url.slice());
    // Gate the body exactly as apply_to serializes it (only json/raw persist a body),
    // so the hash is stable across a flush/hydrate round and never reflushes in a loop.
    if (self.body_kind == .json or self.body_kind == .raw) w.update(self.body.buf.slice());
    if (self.protocol == .grpc) {
        w.update(self.grpc_proto_str());
        w.update(self.grpc_service_str());
        w.update(self.grpc_method_str());
        w.update(self.body.buf.slice()); // the gRPC message shares the body editor
    }
    if (self.protocol == .graphql) {
        w.update(self.body.buf.slice()); // the query shares the body editor
        w.update(self.gqlvars.buf.slice());
        w.update(self.gqlinit.slice());
        w.update(self.gql_operation_str());
        w.update(&.{@backingInt(self.gql_sub_transport)});
    }
    w.update(self.pre.buf.slice());
    w.update(self.post.buf.slice());
    w.update(self.msg.buf.slice());
    w.update(self.bearer.slice());
    w.update(self.basic_user.slice());
    w.update(self.basic_pass.slice());
    self.path_vars.hash_into(&w);
    inline for (.{ &self.params_set, &self.header_set, &self.form_set, &self.uploads_set }) |set| {
        w.update(&.{@intCast(set.count)});
        for (set.rows[0..set.count]) |*r| {
            w.update(&.{@intFromBool(r.enabled)});
            w.update(r.key.slice());
            w.update(r.value.slice());
        }
    }
    w.update(&.{@intCast(self.assert_set.count)});
    for (self.assert_set.rows[0..self.assert_set.count]) |*r| {
        w.update(&.{@intFromBool(r.enabled)});
        w.update(r.expr.slice());
        w.update(r.op_slice());
        w.update(r.value.slice());
    }
    return w.final();
}

// Mark the loaded tab as no longer a draft (called when a draft is saved to a
// collection), so the next reseed does not re-flush an orphan draft file.
pub fn mark_saved(self: *Editors) void {
    self.loaded_draft = false;
    self.loaded_dirty = false;
}

// Force the next ensure() to reseed, without flushing (the caller flushes first if needed).
// A request id can repeat across workspaces, so a switch must not trust loaded_id.
pub fn invalidate(self: *Editors) void {
    self.loaded_id_len = 0;
    self.loaded_draft = false;
    self.loaded_dirty = false;
    self.loaded_overflow = false;
    self.last_flush_hash = 0;
}

pub fn loaded_tab(self: *const Editors) []const u8 {
    std.debug.assert(self.loaded_id_len <= self.loaded_id.len);
    return self.loaded_id[0..self.loaded_id_len];
}

// A sync rewrote or removed the stored request `id`. When that is the loaded tab, it is read
// again on its next frame, after its unsaved edits are flushed still counting from the
// version they were made against: the reread shows them and asks. Any other tab is left alone,
// cursor and all.
pub fn reread(self: *Editors, sys: Sys, id: []const u8) void {
    const tab = self.loaded_tab();
    if (tab.len == 0 or !std.mem.eql(u8, tab, id)) return;
    // The dirty flag is the last frame's: what was typed in this one shows in the hash.
    const edited = self.loaded_dirty or self.content_hash() != self.last_flush_hash;
    if (edited and self.loaded_overflow and !self.loaded_draft) return self.ask_in_place();
    if (self.loaded_draft or edited) self.save_copy(sys, tab);
    self.invalidate();
    std.debug.assert(self.loaded_id_len == 0);
}

// Edits holding a value too long for a working copy can't be flushed and read back: they stay
// in the editors, and the tab asks before they are saved over the new version.
fn ask_in_place(self: *Editors) void {
    std.debug.assert(self.loaded_overflow and !self.loaded_draft);
    if (self.loaded_stale) return; // already asking, about the version it named first
    self.loaded_stale = true;
    self.stale_base = self.loaded_base;
    const n = @min(self.branch().len, self.stale_branch_buf.len);
    @memcpy(self.stale_branch_buf[0..n], self.branch()[0..n]);
    self.stale_branch_len = n;
}

// A tab closed: if it is the loaded one, forget it, so the next switch's outgoing flush doesn't
// bring back the working copy close() just deleted.
pub fn forget_if_loaded(self: *Editors, id: []const u8) void {
    const loaded = self.loaded_id[0..@min(self.loaded_id_len, self.loaded_id.len)];
    if (std.mem.eql(u8, loaded, id)) self.invalidate();
}

// Loads `text` into an editor whose buffer is `slot`, resized to the text plus `room` but never
// past `max`; the editor starts over and keeps its line tables for the new text. False when the
// text didn't fit: longer than `max`, or the buffer couldn't grow (it then holds what fits).
fn load(
    self: *Editors,
    st: *ta.TextAreaState,
    slot: *[]u8,
    text: []const u8,
    max: usize,
    room: usize,
) bool {
    const want = @min(max, text.len +| room);
    if (want != slot.len) {
        if (self.gpa.realloc(slot.*, want)) |b| slot.* = b else |_| {}
    }
    const n = @min(text.len, slot.len);
    @memcpy(slot.*[0..n], text[0..n]);
    adopt(st, self.gpa);
    st.reset(.{ .bytes = slot.*, .len = n });
    std.debug.assert(st.buf.bytes.ptr == slot.ptr or slot.len == 0);
    std.debug.assert(n <= max);
    return n == text.len;
}

// Points an editor's line tables at the editors' allocator. Only before it holds any: tables
// from one allocator are never freed through another.
fn adopt(st: *ta.TextAreaState, gpa: std.mem.Allocator) void {
    const empty = st.line_starts.len == 0 and st.vis_starts.len == 0 and st.folds.len == 0;
    // The vtable alone: a stateless allocator (smp_allocator) leaves `ptr` undefined.
    const same = st.alloc.vtable == gpa.vtable;
    std.debug.assert(empty or same);
    std.debug.assert(st.collapsed.bit_length == 0 or same);
    st.alloc = gpa;
}

// The response view holds the body as received, its buffer sized to it.
fn load_resp(self: *Editors, resp: ?*const model.ResponseRecord) void {
    const body = if (resp) |r| r.body_text else "";
    const fits = self.load(&self.resp, &self.resp_buf, body, std.math.maxInt(usize), 0);
    std.debug.assert(fits or self.resp_buf.len < body.len); // short only if it couldn't be had
    std.debug.assert(self.resp.buf.len <= body.len);
}

// The editable buffers, each with its bound.
fn editables(self: *Editors) [5]struct { st: *ta.TextAreaState, slot: *[]u8, max: usize } {
    return .{
        .{ .st = &self.body, .slot = &self.body_buf, .max = REQ_BODY_MAX },
        .{ .st = &self.pre, .slot = &self.pre_buf, .max = SCRIPT_MAX },
        .{ .st = &self.post, .slot = &self.post_buf, .max = SCRIPT_MAX },
        .{ .st = &self.msg, .slot = &self.msg_buf, .max = SCRIPT_MAX },
        .{ .st = &self.gqlvars, .slot = &self.gqlvars_buf, .max = REQ_BODY_MAX },
    };
}

// Keeps ROOM free past the text of each editable buffer, doubling it toward its bound, so the
// next frame's typing always fits until the bound itself is reached. Called once a frame.
fn keep_room(self: *Editors) void {
    for (self.editables()) |e| {
        const len = e.st.buf.len;
        std.debug.assert(len <= e.slot.len);
        if (e.slot.len - len >= ROOM or e.slot.len >= e.max) continue;
        const want = @min(e.max, @max(e.slot.len *| 2, len + ROOM));
        const grown = self.gpa.realloc(e.slot.*, want) catch continue; // full sooner; noted then
        e.slot.* = grown;
        e.st.buf.bytes = grown;
        std.debug.assert(e.st.buf.len == len);
    }
}

// What to tell the user, once, when an edit didn't fit its editor's bound; null otherwise. The
// textarea sets `full` on an insert that didn't fit (keep_room has grown the buffer to its bound
// by then) and clears it on the next one that does, which re-arms the note.
pub fn limit_toast(self: *Editors) ?[]const u8 {
    const hit = for (self.editables()) |e| {
        if (e.st.full) break e;
    } else {
        self.limit_shown = false;
        return null;
    };
    if (self.limit_shown) return null;
    self.limit_shown = true;
    return limit_note(hit.st, hit.max);
}

fn limit_note(st: *const ta.TextAreaState, max: usize) []const u8 {
    std.debug.assert(max == REQ_BODY_MAX or max == SCRIPT_MAX);
    std.debug.assert(st.buf.len <= st.buf.bytes.len);
    const fmt = std.fmt.comptimePrint;
    return if (max == REQ_BODY_MAX)
        fmt("A body is limited to {d} MB; that edit didn't fit.", .{REQ_BODY_MAX >> 20})
    else
        fmt("A script is limited to {d} MB; that edit didn't fit.", .{SCRIPT_MAX >> 20});
}

// Frees every text buffer and line table; the editors read as empty after.
pub fn deinit(self: *Editors) void {
    for (self.editables()) |e| {
        e.st.deinit();
        self.gpa.free(e.slot.*);
        e.slot.* = &.{};
        e.st.* = .{ .buf = .{ .bytes = &.{}, .len = 0 } };
    }
    self.resp.deinit();
    self.gpa.free(self.resp_buf);
    self.resp_buf = &.{};
    self.resp = .{ .buf = .{ .bytes = &.{}, .len = 0 } };
    for (std.enums.values(Which)) |w| self.hl_of(w).deinit(self.gpa);
    self.path_vars.deinit(self.gpa);
    self.params_long.deinit(self.gpa);
    self.header_long.deinit(self.gpa);
    self.form_long.deinit(self.gpa);
    self.uploads_long.deinit(self.gpa);
    self.assert_long.deinit(self.gpa);
    if (self.rest_arena) |*a| a.deinit();
    self.rest_arena = null;
    std.debug.assert(self.body_buf.len == 0 and self.resp_buf.len == 0);
    std.debug.assert(self.resp.buf.len == 0);
}

// Seed a single-line TextField from stored text (clamped); returns the overflow flag.
// What a field cut to fit shows in its place: it can't be edited here, and is saved and sent
// whole, as stored.
pub fn too_long_text(f_arena: std.mem.Allocator, len: usize) []const u8 {
    const kb = @as(f64, @floatFromInt(len)) / 1024.0;
    return std.fmt.allocPrint(f_arena, "Too long to edit here ({d:.1} KB)", .{kb}) catch "Too long to edit here";
}

fn seed_field(field: *zigui.TextField, text: []const u8) bool {
    const n = @min(text.len, field.buf.len);
    field.set(text[0..n]);
    return text.len > n;
}

fn seed_kv(set: *KvSet, entries: []const model.KeyValueEntry, rest: std.mem.Allocator) void {
    const n = @min(entries.len, set.rows.len);
    for (entries[0..n], 0..) |e, i| {
        const row = &set.rows[i];
        const kn = @min(e.key.len, row.key.buf.len);
        row.key.set(e.key[0..kn]);
        row.key_overflow = e.key.len > kn;
        const vn = @min(e.value.len, row.value.buf.len);
        row.value.set(e.value[0..vn]);
        row.value_overflow = e.value.len > vn;
        row.key_len = e.key.len;
        row.value_len = e.value.len;
        row.enabled = e.enabled;
        row.file = e.file;
        const idn = @min(e.id.len, row.id.len);
        @memcpy(row.id[0..idn], e.id[0..idn]);
        row.id_len = idn;
    }
    set.count = n;
    set.hidden = entries.len - n;
    set.rest = &.{};
    set.rest_lost = false;
    if (set.hidden > 0) {
        if (kv_copies(rest, entries[n..])) |copies| {
            set.rest = copies;
        } else set.rest_lost = true;
    }
}

// Look up a stored entry by id, to recover an overflowed (uneditable) key/value.
fn kv_by_id(orig: []const model.KeyValueEntry, id: []const u8) ?model.KeyValueEntry {
    if (id.len == 0) return null;
    for (orig) |e| if (std.mem.eql(u8, e.id, id)) return e;
    return null;
}

// Build the saved entry slice from a draft set into `out`, keeping the stored value
// for an overflowed key/value (matched by id, so a reorder can't cross wires).
// Rows copied whole, so they outlive the request they were read from. Null with no memory.
fn kv_copies(a: std.mem.Allocator, rows: []const model.KeyValueEntry) ?[]const model.KeyValueEntry {
    const out = a.alloc(model.KeyValueEntry, rows.len) catch return null;
    for (rows, out) |r, *o| {
        o.* = r;
        o.id = a.dupe(u8, r.id) catch return null;
        o.key = a.dupe(u8, r.key) catch return null;
        o.value = a.dupe(u8, r.value) catch return null;
    }
    return out;
}

fn assert_copies(a: std.mem.Allocator, rows: []const model.Assert) ?[]const model.Assert {
    const out = a.alloc(model.Assert, rows.len) catch return null;
    for (rows, out) |r, *o| {
        o.* = r;
        o.id = a.dupe(u8, r.id) catch return null;
        o.expr = a.dupe(u8, r.expr) catch return null;
        o.op = a.dupe(u8, r.op) catch return null;
        o.value = a.dupe(u8, r.value) catch return null;
    }
    return out;
}

// The shown rows, then the rows the table had no room for (`rest`), as they were read. When
// that rest could not be kept (`lost`), or there is no memory for the joined list, the stored
// rows (`orig`) stand as they are: an edit is not applied, and nothing is dropped.
fn with_hidden(
    comptime T: type,
    gpa: std.mem.Allocator,
    long: *std.ArrayListUnmanaged(T),
    shown: []const T,
    rest: []const T,
    lost: bool,
    orig: []const T,
    failed: *bool,
) []const T {
    if (lost) return orig;
    if (rest.len == 0) return shown;
    long.clearRetainingCapacity();
    long.ensureTotalCapacity(gpa, shown.len + rest.len) catch {
        failed.* = true;
        return orig;
    };
    long.appendSliceAssumeCapacity(shown);
    long.appendSliceAssumeCapacity(rest);
    std.debug.assert(long.items.len == shown.len + rest.len);
    return long.items;
}

fn emit_kv(set: *const KvSet, out: []model.KeyValueEntry, orig: []const model.KeyValueEntry) []const model.KeyValueEntry {
    // By pointer: slice() must point into the stable pool, not a by-value row copy
    // (whose buffer is a stack local that dangles the moment out[i] retains its slice).
    for (set.rows[0..set.count], 0..) |*row, i| {
        const id = row.id[0..row.id_len];
        const stored: ?model.KeyValueEntry = if (row.key_overflow or row.value_overflow) kv_by_id(orig, id) else null;
        out[i] = .{
            .id = id,
            .key = if (row.key_overflow) (if (stored) |e| e.key else row.key.slice()) else row.key.slice(),
            .value = if (row.value_overflow) (if (stored) |e| e.value else row.value.slice()) else row.value.slice(),
            .enabled = row.enabled,
            .file = row.file,
        };
    }
    return out[0..set.count];
}

// Whether a draft set differs from the stored entries (position-based: a reorder or
// add/remove reads as dirty, which is correct).
fn kv_dirty(set: *const KvSet, orig: []const model.KeyValueEntry) bool {
    if (set.count + set.hidden != orig.len) return true;
    // The rest can't be edited, but the stored request can change under a kept working copy.
    if (!set.rest_lost) for (set.rest, orig[set.count..]) |mine, e| {
        if (mine.enabled != e.enabled or mine.file != e.file) return true;
        if (!std.mem.eql(u8, mine.key, e.key) or !std.mem.eql(u8, mine.value, e.value)) return true;
    };
    for (set.rows[0..set.count], 0..) |*row, i| { // by pointer: a row is 8 KB
        const e = orig[i];
        if (row.enabled != e.enabled) return true;
        if (row.file != e.file) return true;
        if (!row.key_overflow and !std.mem.eql(u8, row.key.slice(), e.key)) return true;
        if (!row.value_overflow and !std.mem.eql(u8, row.value.slice(), e.value)) return true;
    }
    return false;
}

// An empty table, with nothing past its room. A table in the editors' pool (undefined until
// written) is made one of these before its count or its kept rows are read.
pub fn clear_kv(set: *KvSet) void {
    set.count = 0;
    set.hidden = 0;
    set.rest = &.{};
    set.rest_lost = false;
}

// Toggle a row's enabled flag (the On checkbox on_click; ctx = the .bss-stable row).
pub fn toggle_kv(row: *KvRow) void {
    row.enabled = !row.enabled;
}

// Flip a multipart row between a text field and a file upload (the Text/File toggle).
pub fn toggle_file(row: *KvRow) void {
    row.file = !row.file;
}

// Append an empty row to a set (the Add button on_click; ctx = the .bss-stable set).
pub fn add_kv(set: *KvSet) void {
    if (set.count >= set.rows.len) return;
    set.rows[set.count] = .{};
    set.count += 1;
}

// Append a file row (GraphQL uploads: the value is a file path, so the part is always a file).
pub fn add_file_kv(set: *KvSet) void {
    add_kv(set);
    if (set.count > 0) set.rows[set.count - 1].file = true;
}

// Remove row i from a set, shifting the rest down (the trash on_click).
pub fn remove_kv(set: *KvSet, i: usize) void {
    if (i >= set.count) return;
    var j = i;
    while (j + 1 < set.count) : (j += 1) set.rows[j] = set.rows[j + 1];
    set.count -= 1;
}

fn seed_assert(set: *AssertSet, entries: []const model.Assert, rest: std.mem.Allocator) void {
    const n = @min(entries.len, set.rows.len);
    for (entries[0..n], 0..) |e, i| {
        const row = &set.rows[i];
        const en = @min(e.expr.len, row.expr.buf.len);
        row.expr.set(e.expr[0..en]);
        row.expr_overflow = e.expr.len > en;
        const vn = @min(e.value.len, row.value.buf.len);
        row.value.set(e.value[0..vn]);
        row.value_overflow = e.value.len > vn;
        row.expr_len = e.expr.len;
        row.value_len = e.value.len;
        row.set_op(if (e.op.len > 0) e.op else "eq");
        row.enabled = e.enabled;
        const idn = @min(e.id.len, row.id.len);
        @memcpy(row.id[0..idn], e.id[0..idn]);
        row.id_len = idn;
    }
    set.count = n;
    set.hidden = entries.len - n;
    set.rest = &.{};
    set.rest_lost = false;
    if (set.hidden > 0) {
        if (assert_copies(rest, entries[n..])) |copies| {
            set.rest = copies;
        } else set.rest_lost = true;
    }
}

fn assert_by_id(orig: []const model.Assert, id: []const u8) ?model.Assert {
    if (id.len == 0) return null;
    for (orig) |e| if (std.mem.eql(u8, e.id, id)) return e;
    return null;
}

fn emit_assert(set: *const AssertSet, out: []model.Assert, orig: []const model.Assert) []const model.Assert {
    for (set.rows[0..set.count], 0..) |*row, i| {
        const id = row.id[0..row.id_len];
        const stored: ?model.Assert = if (row.expr_overflow or row.value_overflow) assert_by_id(orig, id) else null;
        out[i] = .{
            .id = id,
            .expr = if (row.expr_overflow) (if (stored) |e| e.expr else row.expr.slice()) else row.expr.slice(),
            .op = row.op_slice(),
            .value = if (row.value_overflow) (if (stored) |e| e.value else row.value.slice()) else row.value.slice(),
            .enabled = row.enabled,
        };
    }
    return out[0..set.count];
}

fn assert_dirty(set: *const AssertSet, orig: []const model.Assert) bool {
    if (set.count + set.hidden != orig.len) return true;
    if (!set.rest_lost) for (set.rest, orig[set.count..]) |mine, e| {
        if (mine.enabled != e.enabled or !std.mem.eql(u8, mine.op, e.op)) return true;
        if (!std.mem.eql(u8, mine.expr, e.expr) or !std.mem.eql(u8, mine.value, e.value)) return true;
    };
    for (set.rows[0..set.count], 0..) |*row, i| {
        const e = orig[i];
        if (row.enabled != e.enabled) return true;
        if (!std.mem.eql(u8, row.op_slice(), e.op)) return true;
        if (!row.expr_overflow and !std.mem.eql(u8, row.expr.slice(), e.expr)) return true;
        if (!row.value_overflow and !std.mem.eql(u8, row.value.slice(), e.value)) return true;
    }
    return false;
}

pub fn toggle_assert(row: *AssertRow) void {
    row.enabled = !row.enabled;
}

pub fn add_assert(set: *AssertSet) void {
    if (set.count >= set.rows.len) return;
    set.rows[set.count] = .{};
    set.rows[set.count].set_op("eq");
    set.count += 1;
}

pub fn remove_assert(set: *AssertSet, i: usize) void {
    if (i >= set.count) return;
    var j = i;
    while (j + 1 < set.count) : (j += 1) set.rows[j] = set.rows[j + 1];
    set.count -= 1;
}

pub const Which = enum { body, pre, post, msg, resp, gqlvars };

// Exactly one editor owns the caret. A click on a textarea only sets its own flag, so each
// area's on_focus routes here to clear the others (and the single-line focus register).
pub fn focus(self: *Editors, which: Which) void {
    self.focused_input = 0;
    self.body.focused = which == .body;
    self.pre.focused = which == .pre;
    self.post.focused = which == .post;
    self.msg.focused = which == .msg;
    self.resp.focused = which == .resp;
    self.gqlvars.focused = which == .gqlvars;
}

pub const RING_MAX = 256;
pub const NO_TABLE: u32 = std.math.maxInt(u32);

// A one-line field was built this frame (focused or idle): it takes the next place in the
// Tab order. A field past the room is left out, and Tab stops short of it. A field built twice
// keeps its first place: twice in the order, Tab would turn back at it and never pass.
pub fn ring_note(self: *Editors, id: u32) void {
    std.debug.assert(id != 0);
    if (self.ring_built_len == RING_MAX) return;
    if (std.mem.indexOfScalar(u32, self.ring_built[0..self.ring_built_len], id) != null) return;
    self.ring_built[self.ring_built_len] = id;
    self.ring_built_len += 1;
}

// Between frames: the fields just built become the order Tab moves along.
pub fn ring_turn(self: *Editors) void {
    std.debug.assert(self.ring_built_len <= RING_MAX);
    @memcpy(self.ring[0..self.ring_built_len], self.ring_built[0..self.ring_built_len]);
    self.ring_len = self.ring_built_len;
    self.ring_built_len = 0;
    self.reveal_set = self.reveal_set_built;
    self.reveal_set_built = NO_TABLE;
}

// Tab (or Shift+Tab) from the focused one-line field: focus moves to the next (previous) one
// on screen, round the ends. False when the focused field isn't one of them, or is alone.
pub fn tab_move(self: *Editors, back: bool) bool {
    const next = ring_step(self.ring[0..self.ring_len], self.focused_input, back) orelse return false;
    self.focus_input(next);
    return true;
}

pub fn ring_step(ring: []const u32, focused: u32, back: bool) ?u32 {
    if (focused == 0 or ring.len < 2) return null;
    const at = std.mem.indexOfScalar(u32, ring, focused) orelse return null;
    const next = if (back) (at + ring.len - 1) % ring.len else (at + 1) % ring.len;
    std.debug.assert(next != at);
    return ring[next];
}

test "Tab moves along the fields in the order they were built, round the ends" {
    const ring = [_]u32{ 40, 1000, 1001, 1002, 1003 };
    try std.testing.expectEqual(@as(?u32, 1000), ring_step(&ring, 40, false));
    try std.testing.expectEqual(@as(?u32, 1001), ring_step(&ring, 1000, false));
    try std.testing.expectEqual(@as(?u32, 40), ring_step(&ring, 1003, false));
    try std.testing.expectEqual(@as(?u32, 1003), ring_step(&ring, 40, true));
    try std.testing.expectEqual(@as(?u32, 1000), ring_step(&ring, 1001, true));
}

test "Tab does nothing from a field that isn't on screen, with no field focused, or alone" {
    const ring = [_]u32{ 40, 1000 };
    try std.testing.expectEqual(@as(?u32, null), ring_step(&ring, 60, false));
    try std.testing.expectEqual(@as(?u32, null), ring_step(&ring, 0, false));
    try std.testing.expectEqual(@as(?u32, null), ring_step(ring[0..1], 40, false));
    try std.testing.expectEqual(@as(?u32, null), ring_step(&.{}, 40, true));
}

test "the Tab order is the last finished frame's, and a frame with too many fields drops the rest" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    ed.ring_note(40);
    ed.ring_note(1000);
    try std.testing.expectEqual(@as(usize, 0), ed.ring_len); // not until the frame is done
    ed.ring_turn();
    ed.focused_input = 40;
    try std.testing.expect(ed.tab_move(false));
    try std.testing.expectEqual(@as(u32, 1000), ed.focused_input);
    try std.testing.expect(ed.tab_move(true));
    try std.testing.expectEqual(@as(u32, 40), ed.focused_input);
    ed.ring_turn(); // a frame that built no field: nothing to move to
    try std.testing.expect(!ed.tab_move(false));
    for (0..RING_MAX + 10) |i| ed.ring_note(@intCast(5000 + i));
    try std.testing.expectEqual(@as(usize, RING_MAX), ed.ring_built_len);
    ed.ring_turn();
    for ([_]u32{ 40, 1000, 40, 1001 }) |id| ed.ring_note(id); // one built twice
    try std.testing.expectEqual(@as(usize, 3), ed.ring_built_len);
}

// Focus a single-line text_input by id (URL / KV / auth cell); clears the textareas.
pub fn focus_input(self: *Editors, id: u32) void {
    self.focused_input = id;
    self.body.focused = false;
    self.pre.focused = false;
    self.post.focused = false;
    self.msg.focused = false;
    self.resp.focused = false;
    self.gqlvars.focused = false;
}

// Drop focus from every editor. The textareas also self-blur on a click outside
// (the kit registers text_focus_ctx), but a text_input does not, so a click that
// misses every field routes here (the workbench root's on_click).
pub fn blur(self: *Editors) void {
    self.focused_input = 0;
    self.body.focused = false;
    self.pre.focused = false;
    self.post.focused = false;
    self.resp.focused = false;
    self.gqlvars.focused = false;
}

// Replace the body editor's text (used to drop in a gRPC message template).
pub fn set_body_text(self: *Editors, text: []const u8) void {
    self.body_overflow = !self.load(&self.body, &self.body_buf, text, REQ_BODY_MAX, ROOM);
}

pub fn grpc_proto_str(self: *const Editors) []const u8 {
    return self.grpc_proto[0..self.grpc_proto_len];
}
pub fn grpc_service_str(self: *const Editors) []const u8 {
    return self.grpc_service[0..self.grpc_service_len];
}
pub fn grpc_method_str(self: *const Editors) []const u8 {
    return self.grpc_method[0..self.grpc_method_len];
}
pub fn set_grpc_proto(self: *Editors, s: []const u8) void {
    self.grpc_proto_len = @min(s.len, self.grpc_proto.len);
    @memcpy(self.grpc_proto[0..self.grpc_proto_len], s[0..self.grpc_proto_len]);
}
pub fn set_grpc_service(self: *Editors, s: []const u8) void {
    self.grpc_service_len = @min(s.len, self.grpc_service.len);
    @memcpy(self.grpc_service[0..self.grpc_service_len], s[0..self.grpc_service_len]);
}
pub fn set_grpc_method(self: *Editors, s: []const u8) void {
    self.grpc_method_len = @min(s.len, self.grpc_method.len);
    @memcpy(self.grpc_method[0..self.grpc_method_len], s[0..self.grpc_method_len]);
}

pub fn gql_operation_str(self: *const Editors) []const u8 {
    return self.gql_operation[0..self.gql_operation_len];
}
pub fn set_gql_operation(self: *Editors, s: []const u8) void {
    self.gql_operation_len = @min(s.len, self.gql_operation.len);
    @memcpy(self.gql_operation[0..self.gql_operation_len], s[0..self.gql_operation_len]);
}

// Whether the bar and the params table are one: every protocol but gRPC, whose address has no
// query, while the bar holds the whole URL.
fn query_shared(self: *const Editors) bool {
    return self.protocol != .grpc and !self.url_overflow;
}

// The bar from a seeded request: its base with the rows that go out as the query.
fn seed_query(self: *Editors, req: url_query.Normal) void {
    self.query_hidden = false;
    defer self.mark_query_synced();
    if (!self.query_shared()) return;
    const shown = url_query.full(self.gpa, req.url, req.params) catch return;
    defer self.gpa.free(shown);
    if (shown.len <= self.url.buf.len) return self.url.set(shown);
    // Too long to show whole: the bar shows the base, which stays editable, and the table holds
    // the query.
    self.query_hidden = true;
    const p = url_query.split(req.url);
    const base = url_query.compose(self.gpa, p.base, p.fragment, &.{}) catch return;
    defer self.gpa.free(base);
    if (base.len <= self.url.buf.len) self.url.set(base);
}

fn mark_query_synced(self: *Editors) void {
    self.q_bar = std.hash.Wyhash.hash(0, self.url.slice());
    self.q_table = self.table_hash();
}

// The params rows as they bear on the bar: the order, keys, values and which are on.
fn table_hash(self: *const Editors) u64 {
    var w = std.hash.Wyhash.init(0);
    const set = &self.params_set;
    w.update(std.mem.asBytes(&set.count));
    for (set.rows[0..set.count]) |*row| {
        w.update(&.{@intFromBool(row.enabled)});
        w.update(row.key.slice());
        w.update(&.{0});
        w.update(row.value.slice());
        w.update(&.{0});
    }
    return w.final();
}

// Once a frame: an edit in the bar rewrites the table's rows, an edit in the table rewrites
// the bar's query. The bar is rewritten only from a table edit, so what is typed there stays as
// typed (a bare "key" reads "key=" only after the table next changes).
pub fn sync_query(self: *Editors) void {
    if (!self.query_shared()) return;
    const bar = std.hash.Wyhash.hash(0, self.url.slice());
    if (bar != self.q_bar) {
        // A table the bar can't move keeps the query: the bar shows it again at once, so an
        // edit there is seen to go, never lost unseen at the save. The base keeps its edit.
        if (self.table_follows_bar()) self.bar_to_table() else self.table_to_bar();
    } else if (self.table_hash() != self.q_table) {
        self.table_to_bar();
    }
    self.mark_query_synced();
}

// The table takes the bar's pairs when every row it holds is whole: rows past its room or cut
// to fit could not be matched to the bar, so then only the table moves the query.
fn table_follows_bar(self: *const Editors) bool {
    if (self.query_hidden) return false;
    const set = &self.params_set;
    if (set.hidden > 0) return false;
    for (set.rows[0..set.count]) |*row| if (row.key_overflow or row.value_overflow) return false;
    return true;
}

// The bar's pairs into the rows that go out, in order; a disabled row or one without a key is
// left where it is. A pair keeps the id of a row with its key (the first not yet taken), so a
// pair typed in front never hands its neighbours' ids along (another device merges rows by id);
// the rest take the ids left, in order. Rows left over go, and pairs past the table's room are
// dropped, and the bar is rewritten to show what was kept.
fn bar_to_table(self: *Editors) void {
    const set = &self.params_set;
    const all = url_query.pairs(self.gpa, url_query.split(self.url.slice()).query) catch return;
    defer self.gpa.free(all);
    var keyed: [MAX_KV + 1]url_query.Pair = undefined; // "=v" has no key: never sent, no row
    var n_keyed: usize = 0;
    var dropped = false;
    for (all) |p| if (p.key.len > 0) {
        if (n_keyed == keyed.len) {
            dropped = true;
            break;
        }
        keyed[n_keyed] = p;
        n_keyed += 1;
    };
    const got = keyed[0..n_keyed];
    // The rows the pairs land on, and the ids they hold now.
    var slot: [MAX_KV]usize = undefined;
    var n_slot: usize = 0;
    for (set.rows[0..set.count], 0..) |*row, i| if (row.enabled and row.key.slice().len > 0) {
        slot[n_slot] = i;
        n_slot += 1;
    };
    var ids: [MAX_KV][KV_ID_CAP]u8 = undefined;
    var id_lens: [MAX_KV]usize = undefined;
    var keys: [MAX_KV][]const u8 = undefined;
    for (slot[0..n_slot], 0..) |ri, k| {
        const row = &set.rows[ri];
        ids[k] = row.id;
        id_lens[k] = row.id_len;
        keys[k] = self.gpa.dupe(u8, row.key.slice()) catch "";
    }
    defer for (keys[0..n_slot]) |k| self.gpa.free(k);
    var taken: [MAX_KV]bool = @splat(false);
    var pick: [MAX_KV + 1]?usize = @splat(null);
    for (got, 0..) |p, j| for (0..n_slot) |k| {
        if (!taken[k] and std.mem.eql(u8, keys[k], p.key)) {
            taken[k] = true;
            pick[j] = k;
            break;
        }
    };
    var next_free: usize = 0;
    for (got, 0..) |_, j| if (pick[j] == null) {
        while (next_free < n_slot and taken[next_free]) next_free += 1;
        if (next_free < n_slot) {
            taken[next_free] = true;
            pick[j] = next_free;
        }
    };
    // Write the pairs into the rows in order; rows past them go, pairs past them are added.
    var removed: usize = 0;
    for (slot[0..n_slot], 0..) |ri, k| {
        const at = ri - removed;
        if (k >= got.len) {
            remove_kv(set, at);
            removed += 1;
            continue;
        }
        set_pair_id(&set.rows[at], got[k], if (pick[k]) |s| ids[s][0..id_lens[s]] else "");
    }
    var j = n_slot;
    while (j < got.len) : (j += 1) {
        if (set.count == set.rows.len) {
            dropped = true;
            break;
        }
        add_kv(set);
        set_pair_id(&set.rows[set.count - 1], got[j], if (pick[j]) |s| ids[s][0..id_lens[s]] else "");
    }
    if (dropped) self.table_to_bar();
}

fn set_pair_id(row: *KvRow, p: url_query.Pair, id: []const u8) void {
    set_pair(row, p);
    std.debug.assert(id.len <= row.id.len);
    @memcpy(row.id[0..id.len], id);
    row.id_len = id.len;
}

fn set_pair(row: *KvRow, p: url_query.Pair) void {
    const kn = @min(p.key.len, row.key.buf.len);
    row.key.set(p.key[0..kn]);
    const vn = @min(p.value.len, row.value.buf.len);
    row.value.set(p.value[0..vn]);
    row.key_overflow = false;
    row.value_overflow = false;
}

// The bar's query rewritten from the table; its base and fragment stay as typed. When the whole
// would not fit the bar, the bar shows the base alone (query_hidden) and the table keeps the query.
fn table_to_bar(self: *Editors) void {
    const parts = url_query.split(self.url.slice());
    var rows: [MAX_KV]model.KeyValueEntry = undefined;
    const shown = emit_kv(&self.params_set, &rows, &.{});
    const all = std.mem.concat(self.gpa, model.KeyValueEntry, &.{ shown, self.params_set.rest }) catch return;
    defer self.gpa.free(all);
    const url = url_query.compose(self.gpa, parts.base, parts.fragment, all) catch return;
    defer self.gpa.free(url);
    if (url.len <= self.url.buf.len) {
        self.query_hidden = false;
        return self.url.set(url);
    }
    self.query_hidden = true;
    // A query typed into the bar meanwhile goes at once, so it is seen to go.
    if (parts.has_query) {
        const base = url_query.compose(self.gpa, parts.base, parts.fragment, &.{}) catch return;
        defer self.gpa.free(base);
        self.url.set(base);
    }
}

// The URL as it is stored: the bar less its query (the rows hold it). gRPC's as typed.
fn url_stored(self: *Editors) []const u8 {
    const bar = self.url.slice();
    if (self.protocol == .grpc) return bar;
    const p = url_query.split(bar);
    std.debug.assert(p.base.len + p.fragment.len <= self.url_base.len);
    @memcpy(self.url_base[0..p.base.len], p.base);
    @memcpy(self.url_base[p.base.len..][0..p.fragment.len], p.fragment);
    return self.url_base[0 .. p.base.len + p.fragment.len];
}

// Whether the bar, less its query, is `stored`.
fn url_is(self: *const Editors, stored: []const u8) bool {
    const bar = self.url.slice();
    if (self.protocol == .grpc) return std.mem.eql(u8, bar, stored);
    const p = url_query.split(bar);
    if (stored.len != p.base.len + p.fragment.len) return false;
    return std.mem.startsWith(u8, stored, p.base) and std.mem.endsWith(u8, stored, p.fragment);
}

// The stored request with the editable fields overwritten from the editors, ready
// for store.update_request. Path variables and examples are kept from the stored
// request. The returned slices point into the editor buffers, valid until the next seed.
pub fn apply_to(self: *Editors, req: *const model.Request) model.Request {
    var out = req.*;
    out.protocol = self.protocol; // carried (not user-editable): preserves a draft's chosen protocol through the blank base
    out.method = self.method;
    out.url = if (self.url_overflow) req.url else self.url_stored();
    out.body.kind = self.body_kind;
    out.body.raw_text = if (self.body_kind == .json or self.body_kind == .raw)
        (if (self.body_overflow) req.body.raw_text else self.body.buf.slice())
    else
        "";
    out.script.pre_request = if (self.pre_overflow) req.script.pre_request else self.pre.buf.slice();
    out.script.post_response = if (self.post_overflow) req.script.post_response else self.post.buf.slice();
    out.script.on_message = if (self.msg_overflow) req.script.on_message else self.msg.buf.slice();
    out.params = with_hidden(model.KeyValueEntry, self.gpa, &self.params_long, emit_kv(&self.params_set, &self.params_emit, req.params), self.params_set.rest, self.params_set.rest_lost, req.params, &self.join_failed);
    out.path_variables = self.path_vars.emit(self.gpa, req.path_variables, out.url);
    out.headers = with_hidden(model.KeyValueEntry, self.gpa, &self.header_long, emit_kv(&self.header_set, &self.header_emit, req.headers), self.header_set.rest, self.header_set.rest_lost, req.headers, &self.join_failed);
    out.body.form_entries = with_hidden(model.KeyValueEntry, self.gpa, &self.form_long, emit_kv(&self.form_set, &self.form_emit, req.body.form_entries), self.form_set.rest, self.form_set.rest_lost, req.body.form_entries, &self.join_failed);
    out.assertions = with_hidden(model.Assert, self.gpa, &self.assert_long, emit_assert(&self.assert_set, &self.assert_emit, req.assertions), self.assert_set.rest, self.assert_set.rest_lost, req.assertions, &self.join_failed);
    out.auth.kind = self.auth_kind;
    out.auth.bearer_token = if (self.bearer_overflow) req.auth.bearer_token else self.bearer.slice();
    out.auth.basic_username = if (self.basic_user_overflow) req.auth.basic_username else self.basic_user.slice();
    out.auth.basic_password = if (self.basic_pass_overflow) req.auth.basic_password else self.basic_pass.slice();
    out.grpc = .{
        .proto_path = self.grpc_proto_str(),
        .service = self.grpc_service_str(),
        .method = self.grpc_method_str(),
        // the message shares the body editor; when overflowed it could not be edited, so keep the stored one
        .message = if (self.protocol == .grpc) (if (self.body_overflow) req.grpc.message else self.body.buf.slice()) else req.grpc.message,
        .client_streaming = self.grpc_client_streaming,
        .server_streaming = self.grpc_server_streaming,
    };
    if (self.protocol == .grpc) out.body.raw_text = ""; // the body editor holds the gRPC message, not an HTTP body
    out.graphql = .{
        // the query shares the body editor; the variables have their own editor
        .query = if (self.protocol == .graphql) (if (self.body_overflow) req.graphql.query else self.body.buf.slice()) else req.graphql.query,
        .variables = if (self.protocol == .graphql) (if (self.gqlvars_overflow) req.graphql.variables else self.gqlvars.buf.slice()) else req.graphql.variables,
        .operation_name = if (self.protocol == .graphql) self.gql_operation_str() else req.graphql.operation_name,
        .sub_transport = if (self.protocol == .graphql) self.gql_sub_transport else req.graphql.sub_transport,
        .connection_init = if (self.protocol == .graphql) (if (self.gqlinit_overflow) req.graphql.connection_init else self.gqlinit.slice()) else req.graphql.connection_init,
        .uploads = if (self.protocol == .graphql) with_hidden(model.KeyValueEntry, self.gpa, &self.uploads_long, emit_kv(&self.uploads_set, &self.uploads_emit, req.graphql.uploads), self.uploads_set.rest, self.uploads_set.rest_lost, req.graphql.uploads, &self.join_failed) else req.graphql.uploads,
    };
    if (self.protocol == .graphql) out.body.raw_text = ""; // the body editor holds the query, not an HTTP body
    return out;
}

// Whether the editors differ from the stored request. MUST be called only after
// ensure() has seeded the editors for this request (the pool is .bss-undefined, so
// reading an unseeded TextField length would slice out of bounds).
pub fn dirty_vs(self: *const Editors, req: *const model.Request) bool {
    if (self.protocol != req.protocol) return true;
    if (self.method != req.method) return true;
    if (self.body_kind != req.body.kind) return true;
    if (self.protocol == .grpc) {
        if (!std.mem.eql(u8, self.grpc_proto_str(), req.grpc.proto_path)) return true;
        if (!std.mem.eql(u8, self.grpc_service_str(), req.grpc.service)) return true;
        if (!std.mem.eql(u8, self.grpc_method_str(), req.grpc.method)) return true;
        if (!self.body_overflow and !std.mem.eql(u8, self.body.buf.slice(), req.grpc.message)) return true;
    }
    if (self.protocol == .graphql) {
        if (!self.body_overflow and !std.mem.eql(u8, self.body.buf.slice(), req.graphql.query)) return true;
        if (!self.gqlvars_overflow and !std.mem.eql(u8, self.gqlvars.buf.slice(), req.graphql.variables)) return true;
        if (!self.gqlinit_overflow and !std.mem.eql(u8, self.gqlinit.slice(), req.graphql.connection_init)) return true;
        if (!std.mem.eql(u8, self.gql_operation_str(), req.graphql.operation_name)) return true;
        if (self.gql_sub_transport != req.graphql.sub_transport) return true;
    }
    // An overflowed field cannot be edited, so it never counts as dirty (comparing
    // the truncated editor to the full stored value would falsely report dirty).
    if (!self.url_overflow and !self.url_is(req.url)) return true;
    const body_now = if (self.body_kind == .json or self.body_kind == .raw) self.body.buf.slice() else "";
    const body_was = if (req.body.kind == .json or req.body.kind == .raw) req.body.raw_text else "";
    if (!self.body_overflow and !std.mem.eql(u8, body_now, body_was)) return true;
    if (!self.pre_overflow and !std.mem.eql(u8, self.pre.buf.slice(), req.script.pre_request)) return true;
    if (!self.post_overflow and !std.mem.eql(u8, self.post.buf.slice(), req.script.post_response)) return true;
    if (!self.msg_overflow and !std.mem.eql(u8, self.msg.buf.slice(), req.script.on_message)) return true;
    if (kv_dirty(&self.params_set, req.params)) return true;
    if (self.path_vars.dirty(req.path_variables)) return true;
    if (kv_dirty(&self.header_set, req.headers)) return true;
    if (kv_dirty(&self.form_set, req.body.form_entries)) return true;
    if (kv_dirty(&self.uploads_set, req.graphql.uploads)) return true;
    if (assert_dirty(&self.assert_set, req.assertions)) return true;
    if (self.auth_kind != req.auth.kind) return true;
    if (!self.bearer_overflow and !std.mem.eql(u8, self.bearer.slice(), req.auth.bearer_token)) return true;
    if (!self.basic_user_overflow and !std.mem.eql(u8, self.basic_user.slice(), req.auth.basic_username)) return true;
    if (!self.basic_pass_overflow and !std.mem.eql(u8, self.basic_pass.slice(), req.auth.basic_password)) return true;
    return false;
}

// Colours for one editor's rows in view: its highlighter set to `lang` (a change starts it over)
// and the theme's colours, then the span_fn the textarea calls on the frames it draws.
pub fn highlight(self: *Editors, which: Which, lang: hl.Lang, theme: *const zigui.Theme) ta.SpanFn {
    self.colors = code_editor.role_colors(theme);
    const h = self.hl_of(which);
    if (h.lang != lang) {
        h.marks.clearRetainingCapacity();
        h.seq = std.math.maxInt(u64);
        h.lang = lang;
    }
    std.debug.assert(h.lang == lang);
    return switch (which) {
        inline else => |w| window_fn(w),
    };
}

fn hl_of(self: *Editors, which: Which) *hl.Highlighter {
    return switch (which) {
        .body => &self.body_hl,
        .gqlvars => &self.gqlvars_hl,
        .pre => &self.pre_hl,
        .post => &self.post_hl,
        .msg => &self.msg_hl,
        .resp => &self.resp_hl,
    };
}

fn state_of(self: *Editors, which: Which) *ta.TextAreaState {
    return switch (which) {
        .body => &self.body,
        .gqlvars => &self.gqlvars,
        .pre => &self.pre,
        .post => &self.post,
        .msg => &self.msg,
        .resp => &self.resp,
    };
}

// The span_fn for one editor. Its ctx is the App, the textarea's default.
fn window_fn(comptime which: Which) ta.SpanFn {
    return struct {
        fn spans(ctx: ?*anyopaque, text: []const u8, from: usize, to: usize) []const ta.TextSpan {
            const app: *App = @ptrCast(@alignCast(ctx orelse return &.{}));
            const ed = app.editors;
            const st = ed.state_of(which);
            std.debug.assert(text.ptr == st.buf.bytes.ptr or text.len == 0);
            const h = ed.hl_of(which);
            const got = h.window(ed.gpa, &st.buf, from, to, &ed.colors);
            if (h.pending) zigui.animate(); // checkpoints still building: one more frame
            return got;
        }
    }.spans;
}

// Set the response buffer to what Preview should show: re-indented JSON/XML on Preview, the
// raw body otherwise. Cheap: reformats only when the target form changes (view toggle or a
// new response), keyed by `resp_form`.
pub fn apply_resp_view(self: *Editors, resp: ?*const model.ResponseRecord, is_json: bool, is_xml: bool, preview: bool) void {
    const want: u8 = if (preview and is_json) 2 else if (preview and is_xml) 3 else 1;
    if (self.resp_form == want) return;
    const body = if (resp) |r| r.body_text else "";
    const any = std.math.maxInt(usize);
    switch (want) {
        2, 3 => if (!self.load_pretty(body, want == 2)) {
            _ = self.load(&self.resp, &self.resp_buf, body, any, 0);
        },
        else => _ = self.load(&self.resp, &self.resp_buf, body, any, 0),
    }
    self.resp_rev +%= 1;
    self.resp_form = want;
}

// The response view re-indented: the buffer sized to the exact re-indented length (measured
// first). False, with nothing changed, when that is past PRETTY_MAX or can't be had.
fn load_pretty(self: *Editors, body: []const u8, json: bool) bool {
    const size = if (json) pretty.json_len(body) else pretty.xml_len(body);
    if (size > PRETTY_MAX) return false;
    const buf = self.gpa.alloc(u8, size) catch return false;
    self.gpa.free(self.resp_buf);
    self.resp_buf = buf;
    const n = if (json) pretty.json(buf, body) else pretty.xml(buf, body);
    std.debug.assert(n == size);
    adopt(&self.resp, self.gpa);
    self.resp.reset(.{ .bytes = buf, .len = n });
    std.debug.assert(self.resp.buf.len <= PRETTY_MAX);
    return true;
}

test "the URL bar and the params table follow each other, and a save keeps the query in the rows" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const params = [_]model.KeyValueEntry{
        .{ .id = "p1", .key = "userId", .value = "1" },
        .{ .id = "p2", .key = "draft", .value = "yes", .enabled = false },
        .{ .id = "p3", .key = "q", .value = "{{term?&=#}}" },
    };
    const req: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://api/posts#top", .params = &params };
    const tab: model.Tab = .{ .id = "r", .kind = .request, .title = "R", .request = &req };
    ed.ensure(null, tab);
    // The bar shows the rows that go out, before the fragment; the disabled one stays out.
    try std.testing.expectEqualStrings("https://api/posts?userId=1&q={{term?&=#}}#top", ed.url.slice());
    try std.testing.expect(!ed.dirty_vs(&req));

    // A table edit rewrites the bar's query.
    ed.params_set.rows[0].value.set("2");
    ed.ensure(null, tab);
    try std.testing.expectEqualStrings("https://api/posts?userId=2&q={{term?&=#}}#top", ed.url.slice());

    // A bar edit rewrites the rows that go out, keeping ids where a pair lands on its row; a
    // bare key stays as typed in the bar until the table next changes.
    ed.url.set("https://api/posts?userId=3&limit=10&flag#top");
    ed.ensure(null, tab);
    const set = &ed.params_set;
    try std.testing.expectEqual(@as(usize, 4), set.count);
    try std.testing.expectEqualStrings("userId", set.rows[0].key.slice());
    try std.testing.expectEqualStrings("3", set.rows[0].value.slice());
    try std.testing.expectEqualStrings("p1", set.rows[0].id[0..set.rows[0].id_len]);
    try std.testing.expect(!set.rows[1].enabled); // the disabled row stays where it was
    try std.testing.expectEqualStrings("limit", set.rows[2].key.slice());
    try std.testing.expectEqualStrings("p3", set.rows[2].id[0..set.rows[2].id_len]);
    try std.testing.expectEqualStrings("flag", set.rows[3].key.slice());
    try std.testing.expectEqualStrings("", set.rows[3].value.slice());
    try std.testing.expectEqualStrings("https://api/posts?userId=3&limit=10&flag#top", ed.url.slice());

    // Saved: the URL is the base and fragment, the query lives in the rows.
    const out = ed.apply_to(&req);
    try std.testing.expectEqualStrings("https://api/posts#top", out.url);
    try std.testing.expectEqual(@as(usize, 4), out.params.len);
    try std.testing.expect(ed.dirty_vs(&req));

    // Pairs fill the rows that go out in order; rows left over go, and "=v" has no key and makes
    // no row.
    ed.url.set("https://api/posts?limit=10&=v#top");
    ed.ensure(null, tab);
    try std.testing.expectEqual(@as(usize, 2), set.count);
    try std.testing.expectEqualStrings("limit", set.rows[0].key.slice());
    try std.testing.expect(!set.rows[1].enabled);
    // The next table edit writes the bar from the rows: the keyless pair goes.
    Editors.toggle_kv(&set.rows[1]);
    ed.ensure(null, tab);
    try std.testing.expectEqualStrings("https://api/posts?limit=10&draft=yes#top", ed.url.slice());
}

test "with rows past the table's room, the bar's query is the table's and a typed one goes back" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    var rows: [MAX_KV + 1]model.KeyValueEntry = undefined;
    var names: [MAX_KV + 1][4]u8 = undefined;
    for (&rows, &names, 0..) |*r, *n, i| {
        const k = std.fmt.bufPrint(n, "k{d}", .{i}) catch unreachable;
        r.* = .{ .id = "", .key = k, .value = "v" };
    }
    const req: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://h/p", .params = &rows };
    const tab: model.Tab = .{ .id = "r", .kind = .request, .title = "R", .request = &req };
    ed.ensure(null, tab);
    const shown = try std.testing.allocator.dupe(u8, ed.url.slice());
    defer std.testing.allocator.free(shown);
    const last = std.fmt.comptimePrint("k{d}=v", .{MAX_KV});
    try std.testing.expect(std.mem.endsWith(u8, shown, last)); // the row past the room too
    ed.url.set("https://h/q?only=1");
    ed.ensure(null, tab);
    try std.testing.expectEqualStrings("https://h/q", ed.url.slice()[0..11]); // the base edit stays
    try std.testing.expectEqualStrings(shown[11..], ed.url.slice()[11..]); // the query is the table's
}

test "a header, a param, the URL and the auth fields too long to edit keep their stored length" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const cap = @typeInfo(@FieldType(zigui.TextField, "buf")).array.len;
    var long: [cap + 1024]u8 = undefined;
    @memset(&long, 'x');
    const headers = [_]model.KeyValueEntry{.{ .id = "h", .key = "X-Big", .value = &long }};
    const req: model.Request = .{
        .id = "r",
        .name = "R",
        .method = .GET,
        .url = &long,
        .headers = &headers,
        .auth = .{ .kind = .bearer, .bearer_token = &long },
        .graphql = .{ .connection_init = &long },
        .assertions = &.{.{ .id = "a", .expr = &long, .op = "eq", .value = &long }},
    };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    try std.testing.expect(ed.gqlinit_overflow);
    try std.testing.expectEqual(long.len, ed.gqlinit_len);
    try std.testing.expect(ed.assert_set.rows[0].expr_overflow and ed.assert_set.rows[0].value_overflow);
    try std.testing.expectEqual(long.len, ed.assert_set.rows[0].expr_len);
    try std.testing.expectEqual(long.len, ed.assert_set.rows[0].value_len);
    try std.testing.expect(ed.url_overflow and ed.bearer_overflow);
    try std.testing.expect(ed.header_set.rows[0].value_overflow);
    try std.testing.expectEqual(long.len, ed.header_set.rows[0].value_len);
    try std.testing.expectEqual(long.len, ed.url_len);
    try std.testing.expectEqual(long.len, ed.bearer_len);
    // Whatever the cut fields hold, a save keeps the stored values whole.
    ed.header_set.rows[0].value.set("cut");
    const out = ed.apply_to(&req);
    try std.testing.expectEqual(long.len, out.headers[0].value.len);
    try std.testing.expectEqual(long.len, out.url.len);
    try std.testing.expectEqual(long.len, out.auth.bearer_token.len);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Too long to edit here (5.0 KB)", too_long_text(arena.allocator(), long.len));
}

test "a pair typed in front in the bar keeps each row's id with its key" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const params = [_]model.KeyValueEntry{
        .{ .id = "pa", .key = "a", .value = "1" },
        .{ .id = "pb", .key = "b", .value = "2" },
    };
    const req: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://h/p", .params = &params };
    const tab: model.Tab = .{ .id = "r", .kind = .request, .title = "R", .request = &req };
    ed.ensure(null, tab);
    ed.url.set("https://h/p?z=0&a=1&b=2");
    ed.ensure(null, tab);
    const set = &ed.params_set;
    try std.testing.expectEqual(@as(usize, 3), set.count);
    const want = [_][2][]const u8{ .{ "z", "" }, .{ "a", "pa" }, .{ "b", "pb" } };
    for (want, set.rows[0..3]) |w, *row| {
        try std.testing.expectEqualStrings(w[0], row.key.slice());
        try std.testing.expectEqualStrings(w[1], row.id[0..row.id_len]);
    }
}

test "a query too long for the bar stays in the table, and the base stays editable and saved" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const cap = @typeInfo(@FieldType(zigui.TextField, "buf")).array.len;
    var long: [cap]u8 = undefined;
    @memset(&long, 'x');
    const params = [_]model.KeyValueEntry{
        .{ .id = "p1", .key = "big", .value = long[0 .. cap - 64] },
        .{ .id = "p2", .key = "more", .value = long[0..200] },
    };
    const req: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://h/p", .params = &params };
    const tab: model.Tab = .{ .id = "r", .kind = .request, .title = "R", .request = &req };
    ed.ensure(null, tab);
    try std.testing.expect(ed.query_hidden);
    try std.testing.expect(!ed.url_overflow);
    try std.testing.expectEqualStrings("https://h/p", ed.url.slice());
    // A base edit: the rows stay as they were, and the new base is what is saved.
    ed.url.set("https://h/q");
    ed.ensure(null, tab);
    try std.testing.expectEqual(@as(usize, 2), ed.params_set.count);
    try std.testing.expectEqualStrings("more", ed.params_set.rows[1].key.slice());
    // A query typed into the bar meanwhile goes at once, never lost unseen at the save.
    ed.url.set("https://h/q?typed=1");
    ed.ensure(null, tab);
    try std.testing.expectEqualStrings("https://h/q", ed.url.slice());
    const out = ed.apply_to(&req);
    try std.testing.expectEqualStrings("https://h/q", out.url);
    try std.testing.expectEqual(@as(usize, 2), out.params.len);
    // A table edit that brings it back under the bar shows the query again.
    Editors.toggle_kv(&ed.params_set.rows[0]);
    ed.ensure(null, tab);
    try std.testing.expect(!ed.query_hidden);
    try std.testing.expect(std.mem.startsWith(u8, ed.url.slice(), "https://h/q?more=xxx"));
}

test "a request opened with its query still in the URL shows it once, in the rows" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const params = [_]model.KeyValueEntry{.{ .id = "p1", .key = "a", .value = "1" }};
    const req: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://h/p?a=1&b=2", .params = &params };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    try std.testing.expectEqualStrings("https://h/p?a=1&b=2", ed.url.slice());
    try std.testing.expectEqual(@as(usize, 2), ed.params_set.count);
    const out = ed.apply_to(&req);
    try std.testing.expectEqualStrings("https://h/p", out.url);
}

test "content_hash detects edits and is stable across a flush/hydrate round trip" {
    const codec = @import("../../store/codec.zig");
    const reader = @import("../../store/toml/reader.zig");
    const writer = @import("../../store/toml/writer.zig");
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const params = [_]model.KeyValueEntry{.{ .id = "p1", .key = "userId", .value = "1", .enabled = true }};
    const req: model.Request = .{
        .id = "r",
        .name = "R",
        .method = .POST,
        .url = "https://api/x",
        .body = .{ .kind = .json, .raw_text = "{\n  \"a\": 1\n}" },
        .params = &params,
        .auth = .{ .kind = .bearer, .bearer_token = "tok" },
    };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    const h0 = ed.content_hash();
    try std.testing.expectEqualStrings("https://api/x?userId=1", ed.url.slice()); // the bar shows the row

    // An edit changes the hash (so the workbench would flush).
    ed.url.set("https://api/y?userId=1");
    try std.testing.expect(ed.content_hash() != h0);
    ed.url.set("https://api/x?userId=1"); // revert
    try std.testing.expectEqual(h0, ed.content_hash());

    // The working-copy round trip (apply_to -> encode -> decode -> reseed) must leave
    // the hash unchanged, else the crash-window flush would rewrite the file forever.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = ed.apply_to(&model.Request.blank);
    var buf: std.ArrayList(u8) = .empty;
    var w = writer.Writer{ .buf = &buf, .gpa = a };
    try codec.encode_request(&w, out, 0);
    const doc = try reader.parse(a, buf.items);
    const back = try codec.decode_request(a, doc);
    ed.ensure(null, .{ .id = "r2", .kind = .request, .title = "R", .request = &back });
    try std.testing.expectEqual(h0, ed.content_hash());
}

test "opening a request whose stored path variables the URL no longer names is not an edit" {
    const codec = @import("../../store/codec.zig");
    const writer = @import("../../store/toml/writer.zig");
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const vars = [_]model.KeyValueEntry{
        .{ .id = "v1", .key = "stale", .value = "x" },
        .{ .id = "v2", .key = "id", .value = "42", .enabled = false },
    };
    const req: model.Request = .{
        .id = "r",
        .name = "R",
        .method = .GET,
        .url = "https://api/items/:id/:extra",
        .path_variables = &vars,
    };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    try std.testing.expect(!ed.dirty_vs(&req));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var before: std.ArrayList(u8) = .empty;
    var wb = writer.Writer{ .buf = &before, .gpa = a };
    try codec.encode_request(&wb, req, 0);
    var after: std.ArrayList(u8) = .empty;
    var wa = writer.Writer{ .buf = &after, .gpa = a };
    try codec.encode_request(&wa, ed.apply_to(&req), 0);
    try std.testing.expectEqualStrings(before.items, after.items); // byte for byte
}

test "oversized body and URL are preserved on save, not truncated, and do not crash" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const big_body = try std.testing.allocator.alloc(u8, REQ_BODY_MAX + 100);
    defer std.testing.allocator.free(big_body);
    @memset(big_body, 'x');
    const long_url_arr: [@typeInfo(@FieldType(zigui.TextField, "buf")).array.len + 144]u8 = @splat('u');
    const long_url: []const u8 = &long_url_arr; // longer than the URL field holds
    const req: model.Request = .{
        .id = "r",
        .name = "R",
        .method = .POST,
        .url = long_url,
        .body = .{ .kind = .json, .raw_text = big_body },
    };
    // ensure must not panic on a URL longer than its field, and must flag the overflows.
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    try std.testing.expect(ed.url_overflow);
    try std.testing.expect(ed.body_overflow);
    try std.testing.expect(!ed.dirty_vs(&req)); // overflowed fields do not read as dirty

    // save keeps the full stored values for the overflowed fields.
    const out = ed.apply_to(&req);
    try std.testing.expectEqualStrings(long_url, out.url);
    try std.testing.expectEqualStrings(big_body, out.body.raw_text);
    try std.testing.expectEqual(model.Method.POST, out.method);
}

test "KV draft edits (edit value, toggle enabled, add, remove) flow through apply_to" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const params = [_]model.KeyValueEntry{
        .{ .id = "p1", .key = "userId", .value = "1", .enabled = true },
        .{ .id = "p2", .key = "_limit", .value = "10", .enabled = true },
        .{ .id = "p3", .key = "_sort", .value = "id", .enabled = false },
    };
    const req: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/x", .params = &params };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    try std.testing.expectEqual(@as(usize, 3), ed.params_set.count);
    try std.testing.expect(!ed.dirty_vs(&req)); // seeded == stored

    // Edit row 0's value, toggle row 2 enabled, drop row 1, add a fresh row.
    ed.params_set.rows[0].value.set("42");
    Editors.toggle_kv(&ed.params_set.rows[2]); // false -> true
    Editors.remove_kv(&ed.params_set, 1); // drop _limit
    Editors.add_kv(&ed.params_set);
    ed.params_set.rows[2].key.set("page");
    ed.params_set.rows[2].value.set("2");

    try std.testing.expect(ed.dirty_vs(&req));
    const out = ed.apply_to(&req);
    try std.testing.expectEqual(@as(usize, 3), out.params.len);
    try std.testing.expectEqualStrings("userId", out.params[0].key);
    try std.testing.expectEqualStrings("42", out.params[0].value);
    try std.testing.expectEqualStrings("_sort", out.params[1].key);
    try std.testing.expect(out.params[1].enabled); // toggled on
    try std.testing.expectEqualStrings("page", out.params[2].key);
    try std.testing.expectEqualStrings("2", out.params[2].value);
    try std.testing.expect(out.params[2].enabled); // a fresh row defaults enabled
}

test "assertion draft edits (seed, edit, op, add, remove) flow through apply_to without phantom rows" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const asserts = [_]model.Assert{
        .{ .id = "a1", .expr = "res.status", .op = "eq", .value = "200" },
        .{ .id = "a2", .expr = "res.body.id", .op = "isNotEmpty" },
    };
    const req: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/x", .assertions = &asserts };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    try std.testing.expectEqual(@as(usize, 2), ed.assert_set.count); // seeded exactly, no extras
    try std.testing.expect(!ed.dirty_vs(&req));
    // apply_to round-trips the two rows unchanged.
    {
        const out = ed.apply_to(&req);
        try std.testing.expectEqual(@as(usize, 2), out.assertions.len);
        try std.testing.expectEqualStrings("res.status", out.assertions[0].expr);
        try std.testing.expectEqualStrings("eq", out.assertions[0].op);
        try std.testing.expectEqualStrings("isNotEmpty", out.assertions[1].op);
    }
    // Edit value, change an op, add a row, remove one.
    ed.assert_set.rows[0].value.set("201");
    ed.assert_set.rows[1].set_op("isEmpty");
    Editors.add_assert(&ed.assert_set);
    ed.assert_set.rows[2].expr.set("res.responseTime");
    ed.assert_set.rows[2].set_op("lt");
    ed.assert_set.rows[2].value.set("500");
    try std.testing.expect(ed.dirty_vs(&req));
    const out = ed.apply_to(&req);
    try std.testing.expectEqual(@as(usize, 3), out.assertions.len);
    try std.testing.expectEqualStrings("201", out.assertions[0].value);
    try std.testing.expectEqualStrings("isEmpty", out.assertions[1].op);
    try std.testing.expectEqualStrings("res.responseTime", out.assertions[2].expr);
    try std.testing.expectEqualStrings("lt", out.assertions[2].op);
    Editors.remove_assert(&ed.assert_set, 0);
    try std.testing.expectEqual(@as(usize, 2), ed.assert_set.count);
    try std.testing.expectEqualStrings("res.body.id", ed.assert_set.rows[0].expr.slice());
}

test "rows past the table's room are carried through a save as stored, never dropped" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const N = MAX_KV + 5;
    const LAST = std.fmt.comptimePrint("h{d}", .{N - 1});
    var names: [N][8]u8 = undefined;
    var headers: [N]model.KeyValueEntry = undefined;
    var asserts: [N]model.Assert = undefined;
    for (0..N) |i| {
        const name = try std.fmt.bufPrint(&names[i], "h{d}", .{i});
        headers[i] = .{ .id = name, .key = name, .value = "v" };
        asserts[i] = .{ .id = name, .expr = name, .op = "eq", .value = "1" };
    }
    const req: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/x", .headers = &headers, .params = &headers, .assertions = &asserts };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    try std.testing.expectEqual(@as(usize, MAX_KV), ed.header_set.count);
    try std.testing.expectEqual(@as(usize, 5), ed.header_set.hidden);
    try std.testing.expectEqual(@as(usize, 5), ed.assert_set.hidden);
    try std.testing.expect(!ed.dirty_vs(&req)); // opening it is not an edit
    try std.testing.expect(!ed.any_overflow()); // a working copy can hold it: the rest goes along
    {
        const out = ed.apply_to(&req);
        try std.testing.expectEqual(@as(usize, N), out.headers.len);
        try std.testing.expectEqual(@as(usize, N), out.params.len);
        try std.testing.expectEqual(@as(usize, N), out.assertions.len);
        for (out.headers, 0..) |h, i| try std.testing.expectEqualStrings(headers[i].key, h.key);
    }
    // An edit of a shown row and a removed one: the rest follows, whole and in order.
    ed.header_set.rows[0].value.set("edited");
    Editors.remove_kv(&ed.header_set, 1);
    try std.testing.expect(ed.dirty_vs(&req));
    const out = ed.apply_to(&req);
    try std.testing.expectEqual(@as(usize, N - 1), out.headers.len);
    try std.testing.expectEqualStrings("edited", out.headers[0].value);
    try std.testing.expectEqualStrings("h2", out.headers[1].key);
    const at_room = std.fmt.comptimePrint("h{d}", .{MAX_KV});
    try std.testing.expectEqualStrings(at_room, out.headers[MAX_KV - 1].key);
    try std.testing.expectEqualStrings(LAST, out.headers[N - 2].key);
    // The rest is the tab's own: it goes into a working copy made on a blank base, and
    // stays when the request it was read from changes or goes away under the tab.
    {
        const blank: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "" };
        const copy = ed.apply_to(&blank);
        try std.testing.expectEqual(@as(usize, N - 1), copy.headers.len);
        try std.testing.expectEqual(@as(usize, N), copy.assertions.len);
        try std.testing.expectEqualStrings(LAST, copy.headers[N - 2].key);
        // The stored rest changed under the tab: that reads as a difference, not as clean.
        var moved = headers;
        moved[N - 1].value = "other";
        const changed: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/x", .params = &moved, .headers = &headers, .assertions = &asserts };
        try std.testing.expect(!kv_dirty(&ed.params_set, &headers));
        try std.testing.expect(kv_dirty(&ed.params_set, changed.params));
        for (&names) |*name| @memset(name, 'x'); // the stored request's text is gone
        const fewer: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "/x", .headers = headers[0..3] };
        const later = ed.apply_to(&fewer);
        try std.testing.expectEqual(@as(usize, N - 1), later.headers.len);
        const want = std.fmt.comptimePrint("h{d}", .{MAX_KV});
        try std.testing.expectEqualStrings(want, later.headers[MAX_KV - 1].key);
        try std.testing.expectEqualStrings(LAST, later.headers[N - 2].key);
        try std.testing.expectEqualStrings(LAST, later.assertions[N - 1].expr);
    }
    // A request that fits has nothing hidden and takes the plain path.
    const small: model.Request = .{ .id = "s", .name = "S", .method = .GET, .url = "/y", .headers = headers[0..3] };
    ed.ensure(null, .{ .id = "s", .kind = .request, .title = "S", .request = &small });
    try std.testing.expectEqual(@as(usize, 0), ed.header_set.hidden);
    try std.testing.expectEqual(@as(usize, 3), ed.apply_to(&small).headers.len);
}

test "auth draft edits (kind + credentials) flow through apply_to and dirty_vs" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const req: model.Request = .{
        .id = "r",
        .name = "R",
        .method = .GET,
        .url = "/x",
        .auth = .{ .kind = .bearer, .bearer_token = "{{TOKEN}}" },
    };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    try std.testing.expectEqual(model.Auth.Kind.bearer, ed.auth_kind);
    try std.testing.expectEqualStrings("{{TOKEN}}", ed.bearer.slice());
    try std.testing.expect(!ed.dirty_vs(&req)); // seeded == stored

    // Switch to basic and type credentials; the draft reads dirty and saves.
    ed.auth_kind = .basic;
    ed.basic_user.set("admin");
    ed.basic_pass.set("s3cret");
    try std.testing.expect(ed.dirty_vs(&req));
    const out = ed.apply_to(&req);
    try std.testing.expectEqual(model.Auth.Kind.basic, out.auth.kind);
    try std.testing.expectEqualStrings("admin", out.auth.basic_username);
    try std.testing.expectEqualStrings("s3cret", out.auth.basic_password);
    // The bearer token rides along untouched (switching back keeps it).
    try std.testing.expectEqualStrings("{{TOKEN}}", out.auth.bearer_token);
}

test "every rewrite of the response text moves resp_rev, so caches over it refresh" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const req: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://a" };
    const one: model.ResponseRecord = .{ .status_code = 200, .status_text = "OK", .duration_ms = 1, .size_bytes = 9, .body_text = "{\"a\":1}" };
    const two: model.ResponseRecord = .{ .status_code = 200, .status_text = "OK", .duration_ms = 1, .size_bytes = 9, .body_text = "{\"b\":2}" };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req, .response = &one });
    const seeded = ed.resp_rev;
    ed.apply_resp_view(&one, true, false, true); // Preview re-indents in place: same buffer
    try std.testing.expect(ed.resp_rev != seeded);
    const pretty_rev = ed.resp_rev;
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req, .response = &two });
    try std.testing.expect(ed.resp_rev != pretty_rev);
    try std.testing.expectEqualStrings("{\"b\":2}", ed.resp.buf.slice());
}

test "a response far past the old 32 KB view is loaded whole, and a smaller one gives memory back" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    for (0..20_000) |i| try body.print(std.testing.allocator, "  \"line {d}\",\n", .{i});
    try body.appendSlice(std.testing.allocator, "END OF BODY MARKER");
    const big: model.ResponseRecord = .{
        .status_code = 200,
        .status_text = "OK",
        .duration_ms = 1,
        .size_bytes = body.items.len,
        .body_text = body.items,
    };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .response = &big });
    try std.testing.expectEqual(body.items.len, ed.resp.buf.len);
    try std.testing.expect(std.mem.endsWith(u8, ed.resp.buf.slice(), "END OF BODY MARKER"));
    try std.testing.expectEqual(body.items.len, ed.resp_buf.len); // sized to the body, no more
    const small: model.ResponseRecord = .{
        .status_code = 200,
        .status_text = "OK",
        .duration_ms = 1,
        .size_bytes = 2,
        .body_text = "{}",
    };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .response = &small });
    try std.testing.expectEqual(@as(usize, 2), ed.resp_buf.len);
    // Preview re-indents into a buffer of its exact size.
    ed.apply_resp_view(&big, true, false, true);
    try std.testing.expectEqual(ed.resp.buf.len, ed.resp_buf.len);
}

test "a script grows toward its bound and an edit past it is refused with one note" {
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const near = try std.testing.allocator.alloc(u8, SCRIPT_MAX - 10);
    defer std.testing.allocator.free(near);
    @memset(near, 'x');
    const req: model.Request = .{
        .id = "r",
        .name = "R",
        .method = .GET,
        .url = "/x",
        .script = .{ .pre_request = near },
    };
    ed.ensure(null, .{ .id = "r", .kind = .request, .title = "R", .request = &req });
    try std.testing.expect(!ed.pre_overflow);
    try std.testing.expectEqual(SCRIPT_MAX, ed.pre_buf.len); // text plus room, held to the bound
    ed.pre.caret = ed.pre.buf.len;
    ed.pre.insert_at_caret("this is longer than ten bytes");
    try std.testing.expect(ed.pre.full);
    try std.testing.expectEqual(SCRIPT_MAX - 10, ed.pre.buf.len); // nothing cut in silently
    const note = ed.limit_toast() orelse return error.TestExpectedNote;
    try std.testing.expect(std.mem.indexOf(u8, note, "1 MB") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), ed.limit_toast()); // once per hit

    // An empty body starts small and keep_room grows it as the text nears the end.
    const blank: model.Request = .{ .id = "b", .name = "B", .method = .POST, .url = "/x" };
    ed.ensure(null, .{ .id = "b", .kind = .request, .title = "B", .request = &blank });
    try std.testing.expectEqual(ROOM, ed.body_buf.len);
    ed.body.buf.len = ROOM - 10; // as if typed
    ed.ensure(null, .{ .id = "b", .kind = .request, .title = "B", .request = &blank });
    try std.testing.expect(ed.body_buf.len >= 2 * ROOM);
    try std.testing.expectEqual(ed.body_buf.ptr, ed.body.buf.bytes.ptr);
}

fn test_home_sys(dir: []const u8, buf: *[2]?[*:0]const u8, line: *[256]u8) Sys {
    const text = std.fmt.bufPrintSentinel(line, "DOVER_HOME={s}", .{dir}, 0) catch unreachable;
    buf.* = .{ text.ptr, null };
    return .{
        .gpa = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = .{ .block = .{ .slice = buf[0..1 :null] } },
    };
}

test "a working copy whose request is gone from the tree survives switching tabs" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    var dirbuf: [64]u8 = undefined;
    const home = @import("../../store/test_dir.zig").path(std.Io.Threaded.global_single_threaded.io(), "dover-editors-absent", &dirbuf);
    var env_buf: [2]?[*:0]const u8 = undefined;
    var line: [256]u8 = undefined;
    const sys = test_home_sys(home, &env_buf, &line);
    defer std.Io.Dir.cwd().deleteTree(sys.io, home) catch {};
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const edited: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://api/edited" };
    draft_store.save(sys, "r", edited);
    try std.testing.expect(draft_store.exists(sys, "r"));
    // On another branch r doesn't exist: its tab is unavailable, then the person moves on.
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = null });
    const other: model.Request = .{ .id = "o", .name = "O", .method = .GET, .url = "https://api/o" };
    ed.ensure(sys, .{ .id = "o", .kind = .request, .title = "O", .request = &other });
    try std.testing.expect(draft_store.exists(sys, "r"));
}

test "edits open while a sync rewrites the request are kept, and ask before they are saved over it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    var dirbuf: [64]u8 = undefined;
    const home = @import("../../store/test_dir.zig").path(std.Io.Threaded.global_single_threaded.io(), "dover-editors-reread", &dirbuf);
    var env_buf: [2]?[*:0]const u8 = undefined;
    var line: [256]u8 = undefined;
    const sys = test_home_sys(home, &env_buf, &line);
    defer std.Io.Dir.cwd().deleteTree(sys.io, home) catch {};
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const v1: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://api/v1" };
    const v2: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://api/theirs" };

    // Open on v1 and typed into, nothing flushed yet.
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v1 });
    ed.url.set("https://api/mine");
    ed.loaded_dirty = true; // as the workbench sets it each frame
    try std.testing.expect(!draft_store.exists(sys, "r"));

    // A sync that writes some other request leaves this tab as it is.
    ed.reread(sys, "other");
    try std.testing.expectEqualStrings("r", ed.loaded_tab());
    try std.testing.expect(!draft_store.exists(sys, "r"));

    // A sync writes v2 into the store: the edits are still there, and the tab asks.
    ed.reread(sys, "r");
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v2 });
    try std.testing.expectEqualStrings("https://api/mine", ed.url.slice());
    try std.testing.expect(ed.loaded_stale);
    try std.testing.expectEqual(draft_store.request_hash(sys, v1), draft_store.load_base(sys, "r").?.hash);

    // A clean tab just shows what the sync wrote, and a second reread before the frame is a no-op.
    ed.discard_stale(sys, "r");
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v1 });
    ed.reread(sys, "r");
    ed.reread(sys, "r");
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v2 });
    try std.testing.expectEqualStrings("https://api/theirs", ed.url.slice());
    try std.testing.expect(!ed.loaded_stale);
    try std.testing.expect(!draft_store.exists(sys, "r"));

    // Typed in the very frame the sync lands, before the dirty flag caught up: still kept.
    ed.url.set("https://api/just-typed");
    try std.testing.expect(!ed.loaded_dirty);
    ed.reread(sys, "r");
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v1 });
    try std.testing.expectEqualStrings("https://api/just-typed", ed.url.slice());
    try std.testing.expect(ed.loaded_stale);

    // Edits with a value too long for a working copy stay in the editors and ask in place.
    ed.discard_stale(sys, "r");
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v1 });
    ed.url.set("https://api/long");
    ed.loaded_dirty = true;
    ed.loaded_overflow = true;
    ed.reread(sys, "r");
    try std.testing.expectEqualStrings("r", ed.loaded_tab());
    try std.testing.expectEqualStrings("https://api/long", ed.url.slice());
    try std.testing.expect(ed.loaded_stale);
    try std.testing.expect(!draft_store.exists(sys, "r"));
    ed.keep_stale(sys, "r");
    try std.testing.expect(!ed.loaded_stale);
    try std.testing.expect(!draft_store.exists(sys, "r"));
}

test "a working copy made against another version shows, but asks first; keeping it rebases it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no environment block to hand a test on Windows
    var dirbuf: [64]u8 = undefined;
    const home = @import("../../store/test_dir.zig").path(std.Io.Threaded.global_single_threaded.io(), "dover-editors-stale", &dirbuf);
    var env_buf: [2]?[*:0]const u8 = undefined;
    var line: [256]u8 = undefined;
    const sys = test_home_sys(home, &env_buf, &line);
    defer std.Io.Dir.cwd().deleteTree(sys.io, home) catch {};
    var ed: Editors = .{ .gpa = std.testing.allocator };
    defer ed.deinit();
    const v1: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://api/v1" };
    const v2: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://api/v2" };
    const v1_renamed: model.Request = .{ .id = "r", .name = "Renamed", .method = .GET, .url = "https://api/v1" };
    const edits: model.Request = .{ .id = "r", .name = "R", .method = .GET, .url = "https://api/mine" };
    draft_store.save_based(sys, "r", edits, draft_store.request_hash(sys, v1), "main");

    // The same version, even renamed: the edits show, nothing to ask.
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v1_renamed });
    try std.testing.expectEqualStrings("https://api/mine", ed.url.slice());
    try std.testing.expect(!ed.loaded_stale);
    ed.invalidate();

    // Another branch holds v2: the edits show and the tab asks, naming where they were made.
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v2 });
    try std.testing.expectEqualStrings("https://api/mine", ed.url.slice());
    try std.testing.expect(ed.loaded_stale);
    try std.testing.expectEqualStrings("main", ed.stale_branch());
    // Unanswered, a flush keeps the version the copy named.
    ed.save_copy(sys, "r");
    try std.testing.expectEqual(draft_store.request_hash(sys, v1), draft_store.load_base(sys, "r").?.hash);

    // Kept: the copy now counts from v2.
    ed.keep_stale(sys, "r");
    try std.testing.expect(!ed.loaded_stale);
    try std.testing.expectEqual(draft_store.request_hash(sys, v2), draft_store.load_base(sys, "r").?.hash);

    // A copy from a build that recorded no version is asked about too; discarding drops it.
    draft_store.save(sys, "r", edits);
    ed.invalidate();
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v2 });
    try std.testing.expect(ed.loaded_stale);
    ed.discard_stale(sys, "r");
    try std.testing.expect(!draft_store.exists(sys, "r"));
    ed.ensure(sys, .{ .id = "r", .kind = .request, .title = "R", .request = &v2 });
    try std.testing.expectEqualStrings("https://api/v2", ed.url.slice());
}
