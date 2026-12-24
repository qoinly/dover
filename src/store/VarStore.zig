const std = @import("std");
const model = @import("../model/root.zig");
const Sys = @import("../platform/sys.zig").Sys;
const builtin = @import("builtin");
const ids = @import("ids.zig");
const fs_name = @import("fs_name.zig");
const crypt = @import("crypt.zig");
const vars_codec = @import("vars_codec.zig");
const keychain = @import("../platform/keychain.zig");
const test_dir = @import("test_dir.zig");
const Vault = @import("Vault.zig");

// The encrypted, local-only variable store for one workspace. Every mutation re-seals the whole
// document to `<data>/vars/<workspace-id>.vars.enc` under the OS keychain key. `resolve` layers
// the scopes workspace, environment, collection, folder; last wins.

sys: Sys,
vault: *Vault, // its arena owns every string and list below, and is zeroed when freed
data_dir: []const u8, // the resolved platform data dir, arena-owned (for reopen + export)
path: []const u8, // <data>/vars/<ws>.vars.enc, arena-owned
key: [crypt.KEY_LEN]u8,
// Made with the store and kept until its file is gone: a sync tells this store from one made
// anew since (a lost file, a start over) by it. "" for the placeholder.
lineage: []const u8,
// Saves since the store opened: auto-sync pushes once it settles.
rev: u64 = 0,
// Which opening this is: a reopen, even of the same workspace, makes a new one with a new vault.
opened: u64 = 0,
active_environment: []const u8, // "" = none
environments: std.ArrayListUnmanaged(model.Environment),
variables: std.ArrayListUnmanaged(model.Variable),
variants: std.ArrayListUnmanaged(model.Variant),
// Forces a variant for some scopes over the environment match. Set per frame or per send and
// never persisted; borrowed, valid only for the resolve call that reads it.
picks: ?[]const Pick = null,
// Vaults a reopen replaced, kept until release_retired: an overlay built before the frame's
// tick (the environment picker) still points at their strings until it is drawn.
retired: std.ArrayListUnmanaged(*Vault) = .empty,
// One writer, the UI thread; one reader off it, a collection run's worker (resolve_copy). Edits
// and reopen hold this while they change the document in memory; the worker holds it while it
// copies what it resolves. UI-thread reads need no lock, as nothing else writes.
mutex: std.atomic.Mutex = .unlocked, // a spinlock: it is only ever held for in-memory work

const VarStore = @This();
const READ_LIMIT = std.Io.Limit.limited(16 << 20); // 16 MB store ceiling
const VARS_EXT = ".vars.enc";

pub const Resolved = struct { value: []const u8, secret: bool };
pub const ScopeRef = struct { scope_type: model.Scope, scope_id: []const u8 };
pub const Map = std.StringHashMapUnmanaged(Resolved);
// A forced variant for one scope. variant_id "" pins the scope to its defaults.
pub const Pick = struct { scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8 };

// Opens and decrypts the workspace's variable file, or an empty store on first run. A corrupt
// file or a wrong key is an error (BadFormat, AuthFailed), never a silent wipe.
pub fn open(sys: Sys, data_dir: []const u8, workspace_id: []const u8, kc: keychain.Keychain) !VarStore {
    const vault = try Vault.create(sys.gpa);
    errdefer vault.destroy();
    const a = vault.allocator();

    if (!ids.one_component(workspace_id)) return error.BadId; // never a path out of vars/
    const vars_dir = try std.fs.path.join(a, &.{ data_dir, "vars" });
    std.Io.Dir.cwd().createDirPath(sys.io, vars_dir) catch {};
    const path = try file_path(a, vars_dir, workspace_id);
    adopt_unescaped(sys, a, vars_dir, workspace_id, path);

    const key = try kc.get_or_create_key(sys);

    var doc: vars_codec.Doc = .{};
    var existed = true;
    if (std.Io.Dir.cwd().readFileAlloc(sys.io, path, sys.gpa, READ_LIMIT)) |framed| {
        defer sys.gpa.free(framed);
        const plain = try crypt.open(sys.gpa, key, framed);
        defer {
            std.crypto.secureZero(u8, @constCast(plain));
            sys.gpa.free(plain);
        }
        doc = try vars_codec.decode(a, plain);
    } else |e| switch (e) {
        error.FileNotFound => existed = false, // first run: empty store
        else => return e,
    }
    const lineage = if (doc.lineage.len > 0) doc.lineage else try new_lineage(a, sys.io);

    var environments: std.ArrayListUnmanaged(model.Environment) = .empty;
    try environments.appendSlice(a, doc.environments);
    var variables: std.ArrayListUnmanaged(model.Variable) = .empty;
    try variables.appendSlice(a, doc.variables);
    var variants: std.ArrayListUnmanaged(model.Variant) = .empty;
    try variants.appendSlice(a, doc.variants);

    const data_dir_owned = try a.dupe(u8, data_dir);

    var store: VarStore = .{
        .sys = sys,
        .vault = vault,
        .data_dir = data_dir_owned,
        .path = path,
        .key = key,
        .lineage = lineage,
        .opened = opens.fetchAdd(1, .monotonic) + 1,
        .active_environment = doc.active_environment,
        .environments = environments,
        .variables = variables,
        .variants = variants,
    };
    // A file without a lineage keeps the one made now, or every start would make another.
    if (existed and doc.lineage.len == 0) store.save() catch {};
    std.debug.assert(store.lineage.len > 0);
    return store;
}

fn new_lineage(a: std.mem.Allocator, io: std.Io) ![]const u8 {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    const out = try a.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(raw.len));
    _ = std.base64.url_safe_no_pad.Encoder.encode(out, &raw);
    std.debug.assert(out.len == 22);
    return out;
}

// A placeholder for a workspace whose file the machine key can't open yet (sealed under a key held
// elsewhere): no data, an all-zero key. The caller keeps vars_ok off so a save can't clobber the
// file, and later `reopen`s it with the real key.
pub fn open_empty(sys: Sys, data_dir: []const u8, workspace_id: []const u8) !VarStore {
    const vault = try Vault.create(sys.gpa);
    errdefer vault.destroy();
    const a = vault.allocator();
    if (!ids.one_component(workspace_id)) return error.BadId; // never a path out of vars/
    const vars_dir = try std.fs.path.join(a, &.{ data_dir, "vars" });
    const path = try file_path(a, vars_dir, workspace_id);
    const data_dir_owned = try a.dupe(u8, data_dir);
    return .{
        .sys = sys,
        .vault = vault,
        .data_dir = data_dir_owned,
        .path = path,
        .key = @splat(0),
        .lineage = "",
        .opened = opens.fetchAdd(1, .monotonic) + 1,
        .active_environment = "",
        .environments = .empty,
        .variables = .empty,
        .variants = .empty,
    };
}

pub fn deinit(self: *VarStore) void {
    self.release_retired();
    self.retired.deinit(self.sys.gpa);
    std.crypto.secureZero(u8, &self.key);
    self.vault.destroy();
}

// Free what reopen replaced. The app calls it at the start of a frame, when the last frame
// is on screen.
pub fn release_retired(self: *VarStore) void {
    std.debug.assert(self.retired.items.len <= self.retired.capacity);
    for (self.retired.items) |v| v.destroy();
    self.retired.clearRetainingCapacity();
    std.debug.assert(self.retired.items.len == 0);
}

// `<vars_dir>/<ws>.vars.enc`, the id escaped when Windows reserves the name (see fs_name).
pub fn file_path(a: std.mem.Allocator, vars_dir: []const u8, workspace_id: []const u8) ![]const u8 {
    std.debug.assert(workspace_id.len > 0);
    const filename = try fs_name.file_name_alloc(a, workspace_id, VARS_EXT);
    const path = try std.fs.path.join(a, &.{ vars_dir, filename });
    std.debug.assert(std.mem.endsWith(u8, path, filename));
    return path;
}

// A reserved id's variables may sit under the plain name, which only non-Windows platforms can
// write: that file moves to the escaped name once, so nothing is lost.
fn adopt_unescaped(
    sys: Sys,
    a: std.mem.Allocator,
    vars_dir: []const u8,
    workspace_id: []const u8,
    path: []const u8,
) void {
    if (builtin.os.tag == .windows) return; // the plain name is the device there, never a file
    if (!fs_name.reserved_name(workspace_id, VARS_EXT)) return;
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(sys.io, path, .{})) |_| return else |_| {}
    const filename = std.mem.concat(a, u8, &.{ workspace_id, VARS_EXT }) catch return;
    const old = std.fs.path.join(a, &.{ vars_dir, filename }) catch return;
    std.debug.assert(!std.mem.eql(u8, old, path));
    cwd.rename(old, cwd, path, sys.io) catch {};
}

// Which workspace's file this store reads. A sync that opens the same file again keeps the
// variables' ids, so an editor's pending edits still name the right variables.
pub fn file_id(self: *const VarStore) u64 {
    std.debug.assert(self.path.len > 0);
    return std.hash.Wyhash.hash(0, self.path);
}

// Switches to another workspace's variables. The new store opens first, so a failure leaves the
// current one intact.
pub fn reopen(self: *VarStore, workspace_id: []const u8, kc: keychain.Keychain) !void {
    // Reached from a sync (sealing a shared workspace's variables), with the workspace's
    // manifest id: a shape that is no id of ours names no file here.
    if (!ids.safe(workspace_id)) return error.BadId;
    try self.retired.ensureUnusedCapacity(self.sys.gpa, 1); // room to retire the old vault
    var next = try VarStore.open(self.sys, self.data_dir, workspace_id, kc);
    self.swap(&next);
}

// Close the store to an empty placeholder for `workspace_id`: nothing of the document it held
// is read through it any more, and its key is wiped. The file stays as it is.
pub fn shut(self: *VarStore, workspace_id: []const u8) !void {
    if (!ids.safe(workspace_id)) return error.BadId;
    try self.retired.ensureUnusedCapacity(self.sys.gpa, 1);
    var next = try VarStore.open_empty(self.sys, self.data_dir, workspace_id);
    self.swap(&next);
    std.debug.assert(std.mem.allEqual(u8, &self.key, 0));
}

fn swap(self: *VarStore, next: *VarStore) void {
    self.lock();
    defer self.unlock();
    std.crypto.secureZero(u8, &self.key);
    self.retired.appendAssumeCapacity(self.vault);
    next.retired = self.retired;
    next.rev = self.rev;
    // Field by field, never `self.* = next`: that would overwrite the mutex held right here.
    inline for (@typeInfo(VarStore).@"struct".field_names) |name| {
        if (comptime !std.mem.eql(u8, name, "mutex")) @field(self, name) = @field(next, name);
    }
    std.debug.assert(self.vault == next.vault);
}

// Encrypt the whole document and atomically replace the file (temp then rename).
pub fn save(self: *VarStore) !void {
    // A vault: the encoder grows its buffer, and every copy it leaves behind holds plaintext.
    const scratch = try Vault.create(self.sys.gpa);
    defer scratch.destroy();
    const sa = scratch.allocator();
    const plain = try vars_codec.encode(sa, .{
        .lineage = self.lineage,
        .active_environment = self.active_environment,
        .environments = self.environments.items,
        .variables = self.variables.items,
        .variants = self.variants.items,
    });
    const framed = try crypt.seal(sa, self.sys.io, self.key, plain);
    const cwd = std.Io.Dir.cwd();
    const tmp = try std.fmt.allocPrint(sa, "{s}.tmp", .{self.path});
    try cwd.writeFile(self.sys.io, .{ .sub_path = tmp, .data = framed });
    try cwd.rename(tmp, cwd, self.path, self.sys.io);
    self.rev +%= 1;
}

// A shallow pre-mutation copy of the document lists. The arena only grows, so
// the copied items' strings stay valid for the checkpoint's whole lifetime.
const Checkpoint = struct {
    active_environment: []const u8,
    environments: []model.Environment,
    variables: []model.Variable,
    variants: []model.Variant,

    fn deinit(self: Checkpoint, gpa: std.mem.Allocator) void {
        gpa.free(self.environments);
        gpa.free(self.variables);
        gpa.free(self.variants);
    }
};

fn checkpoint(self: *VarStore) !Checkpoint {
    const gpa = self.sys.gpa;
    const envs = try gpa.dupe(model.Environment, self.environments.items);
    errdefer gpa.free(envs);
    const vars = try gpa.dupe(model.Variable, self.variables.items);
    errdefer gpa.free(vars);
    return .{
        .active_environment = self.active_environment,
        .environments = envs,
        .variables = vars,
        .variants = try gpa.dupe(model.Variant, self.variants.items),
    };
}

// Rewind after a failed mutation or save, so a later save never persists a change the user was
// told had failed. Capacity never shrinks, so restoring the old length cannot fail.
fn restore(self: *VarStore, cp: Checkpoint) void {
    self.active_environment = cp.active_environment;
    self.environments.clearRetainingCapacity();
    self.environments.appendSliceAssumeCapacity(cp.environments);
    self.variables.clearRetainingCapacity();
    self.variables.appendSliceAssumeCapacity(cp.variables);
    self.variants.clearRetainingCapacity();
    self.variants.appendSliceAssumeCapacity(cp.variants);
}

// Every edit below runs under the lock (see edit), then saves without it.

fn lock(self: *VarStore) void {
    var spins: u32 = 0;
    while (!self.mutex.tryLock()) {
        spins +%= 1;
        // Held only for in-memory work, so a short spin; past it, let the holder run.
        if (spins % 128 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }
}
fn unlock(self: *VarStore) void {
    self.mutex.unlock();
}

fn Payload(comptime f: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload;
}

// Run the in-memory change `f` under the lock, rewinding it on failure, then seal and write the
// file without the lock: the UI thread is the only writer, so nothing changes the document while
// it saves, and the worker only reads. A failed save rewinds under the lock again, so memory
// never says something the disk does not.
fn edit(self: *VarStore, comptime f: anytype, args: anytype) !Payload(f) {
    const gpa = self.sys.gpa;
    self.lock();
    const cp = self.checkpoint() catch |err| {
        self.unlock();
        return err;
    };
    defer cp.deinit(gpa);
    const out = @call(.auto, f, .{self} ++ args) catch |err| {
        self.restore(cp);
        self.unlock();
        return err;
    };
    self.unlock();
    self.save() catch |err| {
        self.lock();
        defer self.unlock();
        self.restore(cp);
        return err;
    };
    return out;
}

pub fn set_active_environment(self: *VarStore, env_id: []const u8) !void {
    return self.edit(set_active_environment_in, .{env_id});
}

pub fn add_environment(self: *VarStore, name: []const u8, color: []const u8) ![]const u8 {
    return self.edit(add_environment_in, .{ name, color });
}

pub fn rename_environment(self: *VarStore, id: []const u8, name: []const u8) !void {
    return self.edit(rename_environment_in, .{ id, name });
}

pub fn recolor_environment(self: *VarStore, id: []const u8, color: []const u8) !void {
    return self.edit(recolor_environment_in, .{ id, color });
}

pub fn remove_environment(self: *VarStore, id: []const u8) !void {
    return self.edit(remove_environment_in, .{id});
}

var opens = std.atomic.Value(u64).init(0);

// What a removal took, to put back while nothing else changed. Its lists live in the vault's
// arena (they hold values, secrets too), so they go with the store's opening.
pub const Undo = struct {
    cp: Checkpoint,
    opened: u64,
    rev: u64,
};

// The lists as they are, copied into the vault (they hold values, secrets among them), for undo_edit.
fn vault_checkpoint(self: *VarStore) !Checkpoint {
    const a = self.vault.allocator();
    const cp: Checkpoint = .{
        .active_environment = self.active_environment,
        .environments = try a.dupe(model.Environment, self.environments.items),
        .variables = try a.dupe(model.Variable, self.variables.items),
        .variants = try a.dupe(model.Variant, self.variants.items),
    };
    std.debug.assert(cp.variables.len == self.variables.items.len);
    return cp;
}

// Removes the environment, keeping what it takes for undo_edit.
pub fn remove_environment_undoable(self: *VarStore, id: []const u8) !Undo {
    const cp = try self.vault_checkpoint();
    try self.edit(remove_environment_in, .{id});
    std.debug.assert(self.environments.items.len < cp.environments.len);
    return .{ .cp = cp, .opened = self.opened, .rev = self.rev };
}

pub const ImportUndo = struct { sum: ImportSummary, undo: Undo };

pub fn import_merge_undoable(self: *VarStore, doc: vars_codec.Doc, clash: Clash) !ImportUndo {
    const cp = try self.vault_checkpoint();
    const sum = try self.import_merge(doc, clash);
    std.debug.assert(self.environments.items.len >= cp.environments.len);
    return .{ .sum = sum, .undo = .{ .cp = cp, .opened = self.opened, .rev = self.rev } };
}

// Puts the variables back as they were before an undoable edit. False once they changed since, or
// the store was opened again: an undo never writes over a later edit.
pub fn undo_edit(self: *VarStore, u: *const Undo) !bool {
    if (u.opened != self.opened or u.rev != self.rev) return false;
    std.debug.assert(u.opened > 0);
    try self.edit(undo_removal_in, .{&u.cp});
    return true;
}

fn undo_removal_in(self: *VarStore, cp: *const Checkpoint) !void {
    const a = self.vault.allocator();
    try self.environments.ensureTotalCapacity(a, cp.environments.len);
    try self.variables.ensureTotalCapacity(a, cp.variables.len);
    try self.variants.ensureTotalCapacity(a, cp.variants.len);
    self.restore(cp.*);
}

pub fn add_var(self: *VarStore, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8, key: []const u8, value: []const u8, secret: bool) ![]const u8 {
    return self.edit(add_var_in, .{ scope_type, scope_id, variant_id, key, value, secret });
}

pub fn update_var(self: *VarStore, id: []const u8, key: []const u8, value: []const u8, enabled: bool, secret: bool) !void {
    return self.edit(update_var_in, .{ id, key, value, enabled, secret });
}

pub fn remove_var(self: *VarStore, id: []const u8) !void {
    return self.edit(remove_var_in, .{id});
}

pub fn add_variant(self: *VarStore, scope_type: model.Scope, scope_id: []const u8, name: []const u8, environment_ids: []const []const u8) ![]const u8 {
    return self.edit(add_variant_in, .{ scope_type, scope_id, name, environment_ids });
}

pub fn rename_variant(self: *VarStore, id: []const u8, name: []const u8) !void {
    return self.edit(rename_variant_in, .{ id, name });
}

pub fn set_variant_envs(self: *VarStore, id: []const u8, environment_ids: []const []const u8) !void {
    return self.edit(set_variant_envs_in, .{ id, environment_ids });
}

pub fn remove_variant(self: *VarStore, id: []const u8) !void {
    return self.edit(remove_variant_in, .{id});
}

// Set or unset (null) environment-level values in one edit and one save: what scripts wrote.
// A set updates the environment's row for that key, or adds one; an unset removes it.
pub fn set_env_values(self: *VarStore, env_id: []const u8, over: []const EnvOver) !void {
    std.debug.assert(env_id.len > 0);
    if (over.len == 0) return;
    return self.edit(set_env_values_in, .{ env_id, over });
}

// What an import does with an environment named like one already here.
pub const Clash = enum { update, keep_both };

pub fn import_merge(self: *VarStore, doc: vars_codec.Doc, clash: Clash) !ImportSummary {
    return self.edit(import_merge_in, .{ doc, clash });
}

// How many of the doc's environments are named like one here.
pub fn name_clashes(self: *const VarStore, doc: vars_codec.Doc) usize {
    var n: usize = 0;
    for (doc.environments) |env| {
        if (self.env_named(env.name) != null) n += 1;
    }
    std.debug.assert(n <= doc.environments.len);
    return n;
}

// With two environments here of that name, the active one, else the first.
fn env_named(self: *const VarStore, name: []const u8) ?[]const u8 {
    var first: ?[]const u8 = null;
    for (self.environments.items) |e| if (eql(e.name, name)) {
        if (eql(e.id, self.active_environment)) return e.id;
        first = first orelse e.id;
    };
    return first;
}

// "Production 2", "Production 3", ...: the first name no environment here has.
fn free_name(self: *const VarStore, a: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (self.env_named(name) == null) return a.dupe(u8, name);
    var n: usize = 2;
    while (true) : (n += 1) {
        const tried = try std.fmt.allocPrint(a, "{s} {d}", .{ name, n });
        if (self.env_named(tried) == null) return tried;
    }
}

// Where an imported collection or folder landed: its scope's new type and id.
pub const ScopeTarget = struct { scope_type: model.Scope, id: []const u8 };
pub const ScopeMap = std.StringHashMapUnmanaged(ScopeTarget);

// A collection bundle's variables, attached to the collections it brought (see
// import_bundle_in). `scopes` maps each collection/folder id the bundle named to where it
// landed; rows for a scope not in it are dropped.
pub fn import_bundle(self: *VarStore, doc: vars_codec.Doc, scopes: *const ScopeMap) !ImportSummary {
    return self.edit(import_bundle_in, .{ doc, scopes });
}

pub fn replace_from_text(self: *VarStore, text: []const u8) !void {
    // Decoded before the lock (up to the 16 MB ceiling): only this thread allocates from the
    // arena, and it only grows, so the worker's reads under the lock are not disturbed.
    const doc = try vars_codec.decode(self.vault.allocator(), text);
    return self.edit(replace_doc_in, .{doc});
}

fn set_active_environment_in(self: *VarStore, env_id: []const u8) !void {
    self.active_environment = try self.vault.allocator().dupe(u8, env_id);
}

fn add_environment_in(self: *VarStore, name: []const u8, color: []const u8) ![]const u8 {
    const a = self.vault.allocator();
    const id = try self.gen_id(.environment);
    try self.environments.append(a, .{ .id = id, .name = try a.dupe(u8, name), .color = try a.dupe(u8, color) });
    return id;
}

fn rename_environment_in(self: *VarStore, id: []const u8, name: []const u8) !void {
    for (self.environments.items) |*env| if (eql(env.id, id)) {
        env.name = try self.vault.allocator().dupe(u8, name);
        return;
    };
    return error.NotFound;
}

fn recolor_environment_in(self: *VarStore, id: []const u8, color: []const u8) !void {
    for (self.environments.items) |*env| if (eql(env.id, id)) {
        env.color = try self.vault.allocator().dupe(u8, color);
        return;
    };
    return error.NotFound;
}

// Removes the environment and cascades: its variables, its binding in every
// variant, and the active pointer if it was the one removed.
fn remove_environment_in(self: *VarStore, id: []const u8) !void {
    const before = self.environments.items.len;
    var i: usize = 0;
    while (i < self.environments.items.len) {
        if (eql(self.environments.items[i].id, id)) _ = self.environments.orderedRemove(i) else i += 1;
    }
    if (self.environments.items.len == before) return error.NotFound;

    self.drop_vars(.environment, id, null);
    for (self.variants.items) |*vt| try self.unbind_env(vt, id);
    if (eql(self.active_environment, id)) self.active_environment = "";
}

// Adds a variable to a scope (variant_id "" = the scope's defaults). Returns the id.
fn add_var_in(self: *VarStore, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8, key: []const u8, value: []const u8, secret: bool) ![]const u8 {
    const a = self.vault.allocator();
    const id = try self.gen_id(.variable);
    try self.variables.append(a, .{
        .id = id,
        .scope_type = scope_type,
        .scope_id = try a.dupe(u8, scope_id),
        .variant_id = try a.dupe(u8, variant_id),
        .key = try a.dupe(u8, key),
        .value = try a.dupe(u8, value),
        .secret = secret,
        .sort_order = self.next_var_sort(scope_type, scope_id, variant_id),
    });
    return id;
}

fn update_var_in(self: *VarStore, id: []const u8, key: []const u8, value: []const u8, enabled: bool, secret: bool) !void {
    const a = self.vault.allocator();
    for (self.variables.items) |*v| if (eql(v.id, id)) {
        v.key = try a.dupe(u8, key);
        v.value = try a.dupe(u8, value);
        v.enabled = enabled;
        v.secret = secret;
        return;
    };
    return error.NotFound;
}

fn remove_var_in(self: *VarStore, id: []const u8) !void {
    for (self.variables.items, 0..) |v, i| if (eql(v.id, id)) {
        _ = self.variables.orderedRemove(i);
        return;
    };
    return error.NotFound;
}

fn set_env_values_in(self: *VarStore, env_id: []const u8, over: []const EnvOver) !void {
    const a = self.vault.allocator();
    for (over) |o| {
        const at: ?usize = for (self.variables.items, 0..) |v, i| {
            if (v.scope_type == .environment and eql(v.scope_id, env_id) and eql(v.key, o.key)) break i;
        } else null;
        const value = o.value orelse {
            if (at) |i| _ = self.variables.orderedRemove(i);
            continue;
        };
        if (at) |i| {
            self.variables.items[i].value = try a.dupe(u8, value);
            continue;
        }
        try self.variables.append(a, .{
            .id = try self.gen_id(.variable),
            .scope_type = .environment,
            .scope_id = try a.dupe(u8, env_id),
            .variant_id = "",
            .key = try a.dupe(u8, o.key),
            .value = try a.dupe(u8, value),
            .secret = false,
            .sort_order = self.next_var_sort(.environment, env_id, ""),
        });
    }
}

// An empty environment_ids list is a valid state here and in set_variant_envs:
// the variant is inert (match_variant never selects it, values fall back to the
// scope defaults) until the user binds an environment; the UI labels it so.
fn add_variant_in(self: *VarStore, scope_type: model.Scope, scope_id: []const u8, name: []const u8, environment_ids: []const []const u8) ![]const u8 {
    const a = self.vault.allocator();
    const id = try self.gen_id(.variant);
    try self.variants.append(a, .{
        .id = id,
        .scope_type = scope_type,
        .scope_id = try a.dupe(u8, scope_id),
        .name = try a.dupe(u8, name),
        .sort_order = self.next_variant_sort(scope_type, scope_id),
        .environment_ids = try dup_ids(a, environment_ids),
    });
    return id;
}

fn rename_variant_in(self: *VarStore, id: []const u8, name: []const u8) !void {
    for (self.variants.items) |*vt| if (eql(vt.id, id)) {
        vt.name = try self.vault.allocator().dupe(u8, name);
        return;
    };
    return error.NotFound;
}

fn set_variant_envs_in(self: *VarStore, id: []const u8, environment_ids: []const []const u8) !void {
    for (self.variants.items) |*vt| if (eql(vt.id, id)) {
        vt.environment_ids = try dup_ids(self.vault.allocator(), environment_ids);
        return;
    };
    return error.NotFound;
}

// Removes the variant and the rows tagged to it (they fall away with the instance).
fn remove_variant_in(self: *VarStore, id: []const u8) !void {
    for (self.variants.items, 0..) |vt, i| if (eql(vt.id, id)) {
        _ = self.variants.orderedRemove(i);
        self.drop_vars(null, null, id);
        return;
    };
    return error.NotFound;
}

pub const ImportSummary = struct {
    environments: usize = 0,
    variables: usize = 0,
    variants: usize = 0,
    filled: usize = 0, // rows already present with an empty value, given the file's
    updated: usize = 0, // environments here an import of the same name updated
};

// Each row is added with a fresh id and the doc's old ids are remapped so its references still
// resolve. An environment named like one here is the one `clash` says: update takes the file's
// rows into it by key (value, enabled, secret) and keeps the keys only here, as it does for the
// workspace, collection and folder rows; keep_both adds it under the next free name
// ("Production 2"). active_environment is not touched.
fn import_merge_in(self: *VarStore, doc: vars_codec.Doc, clash: Clash) !ImportSummary {
    const a = self.vault.allocator();
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var env_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    var vnt_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    var sum: ImportSummary = .{};

    for (doc.environments) |env| {
        if (clash == .update) if (self.env_named(env.name)) |here| {
            // The file's rows land in it by key; the environment keeps its id, so variants still bind it.
            try env_map.put(sa, env.id, here);
            sum.updated += 1;
            continue;
        };
        const new_id = try self.gen_id(.environment);
        try self.environments.append(a, .{ .id = new_id, .name = try self.free_name(a, env.name), .color = try a.dupe(u8, env.color) });
        try env_map.put(sa, env.id, new_id);
        sum.environments += 1;
    }
    std.debug.assert(sum.environments + sum.updated == doc.environments.len);
    for (doc.variants) |vt| {
        if (clash == .update) if (self.variant_named(vt.scope_type, vt.scope_id, vt.name)) |here| {
            try vnt_map.put(sa, vt.id, here);
            continue;
        };
        const new_id = try self.gen_id(.variant);
        try self.variants.append(a, .{
            .id = new_id,
            .scope_type = vt.scope_type,
            .scope_id = try a.dupe(u8, vt.scope_id),
            .name = try a.dupe(u8, vt.name),
            .sort_order = vt.sort_order,
            .environment_ids = try remap_ids(a, vt.environment_ids, env_map),
        });
        try vnt_map.put(sa, vt.id, new_id);
        sum.variants += 1;
    }
    for (doc.variables) |v| {
        const scope_id = if (v.scope_type == .environment) (env_map.get(v.scope_id) orelse v.scope_id) else v.scope_id;
        const variant_id = if (v.variant_id.len > 0) (vnt_map.get(v.variant_id) orelse v.variant_id) else "";
        if (clash == .update) if (self.var_at(v.scope_type, scope_id, variant_id, v.key)) |here| {
            here.value = try a.dupe(u8, v.value);
            here.enabled = v.enabled;
            here.secret = v.secret;
            sum.variables += 1;
            continue;
        };
        try self.variables.append(a, .{
            .id = try self.gen_id(.variable),
            .scope_type = v.scope_type,
            .scope_id = try a.dupe(u8, scope_id),
            .variant_id = try a.dupe(u8, variant_id),
            .key = try a.dupe(u8, v.key),
            .value = try a.dupe(u8, v.value),
            .enabled = v.enabled,
            .secret = v.secret,
            .sort_order = v.sort_order,
        });
        sum.variables += 1;
    }
    return sum;
}

fn variant_named(self: *const VarStore, scope_type: model.Scope, scope_id: []const u8, name: []const u8) ?[]const u8 {
    for (self.variants.items) |vt| if (vt.scope_type == scope_type and eql(vt.scope_id, scope_id) and eql(vt.name, name)) return vt.id;
    return null;
}

fn var_at(self: *VarStore, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8, key: []const u8) ?*model.Variable {
    for (self.variables.items) |*v| if (v.scope_type == scope_type and eql(v.scope_id, scope_id) and eql(v.variant_id, variant_id) and eql(v.key, key)) return v;
    return null;
}

// Environments match by name, so importing the same bundle twice reuses them. Workspace and
// environment rows already present by key keep their value (filled in only when empty);
// collection and folder rows and variants always land on the new scopes, so they reattach
// on every import, conflicts and repeats included.
fn import_bundle_in(self: *VarStore, doc: vars_codec.Doc, scopes: *const ScopeMap) !ImportSummary {
    const a = self.vault.allocator();
    var scratch = std.heap.ArenaAllocator.init(self.sys.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var env_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    var vnt_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    var sum: ImportSummary = .{};

    for (doc.environments) |env| {
        const found = for (self.environments.items) |e| {
            if (std.mem.eql(u8, e.name, env.name)) break e.id;
        } else null;
        const id = found orelse blk: {
            const new_id = try self.gen_id(.environment);
            try self.environments.append(a, .{ .id = new_id, .name = try a.dupe(u8, env.name), .color = try a.dupe(u8, env.color) });
            sum.environments += 1;
            break :blk new_id;
        };
        try env_map.put(sa, env.id, id);
    }
    for (doc.variants) |vt| {
        const target = scopes.get(vt.scope_id) orelse continue;
        const new_id = try self.gen_id(.variant);
        try self.variants.append(a, .{
            .id = new_id,
            .scope_type = target.scope_type,
            .scope_id = try a.dupe(u8, target.id),
            .name = try a.dupe(u8, vt.name),
            .sort_order = vt.sort_order,
            .environment_ids = try remap_ids(a, vt.environment_ids, env_map),
        });
        try vnt_map.put(sa, vt.id, new_id);
        sum.variants += 1;
    }
    for (doc.variables) |v| {
        var scope_type = v.scope_type;
        var scope_id: []const u8 = v.scope_id;
        switch (v.scope_type) {
            .workspace => scope_id = "",
            .environment => scope_id = env_map.get(v.scope_id) orelse continue,
            .collection, .folder => {
                const target = scopes.get(v.scope_id) orelse continue;
                scope_type = target.scope_type;
                scope_id = target.id;
            },
        }
        const variant_id = if (v.variant_id.len > 0) (vnt_map.get(v.variant_id) orelse continue) else "";
        if (scope_type == .workspace or scope_type == .environment) {
            if (self.find_row(scope_type, scope_id, variant_id, v.key)) |row| {
                if (row.value.len == 0 and v.value.len > 0) {
                    row.value = try a.dupe(u8, v.value);
                    sum.filled += 1;
                }
                continue;
            }
        }
        try self.variables.append(a, .{
            .id = try self.gen_id(.variable),
            .scope_type = scope_type,
            .scope_id = try a.dupe(u8, scope_id),
            .variant_id = try a.dupe(u8, variant_id),
            .key = try a.dupe(u8, v.key),
            .value = try a.dupe(u8, v.value),
            .enabled = v.enabled,
            .secret = v.secret,
            .sort_order = v.sort_order,
        });
        sum.variables += 1;
    }
    return sum;
}

fn find_row(self: *VarStore, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8, key: []const u8) ?*model.Variable {
    for (self.variables.items) |*v| {
        if (v.scope_type == scope_type and std.mem.eql(u8, v.scope_id, scope_id) and
            std.mem.eql(u8, v.variant_id, variant_id) and std.mem.eql(u8, v.key, key)) return v;
    }
    return null;
}

fn kept_active(active: []const u8, envs: []const model.Environment) []const u8 {
    for (envs) |e| if (std.mem.eql(u8, e.id, active)) return active;
    return "";
}

// The document a sync carries: everything but what is this device's own (the lineage and
// which environment is active). The bytes carry secrets: the caller wipes them.
pub fn encode_shared(self: *const VarStore, a: std.mem.Allocator) ![]const u8 {
    return vars_codec.encode(a, .{
        .environments = self.environments.items,
        .variables = self.variables.items,
        .variants = self.variants.items,
    });
}

// Replaces the whole document with a synced one. Unlike import_merge, ids are kept verbatim since
// the doc is this workspace's own, so applying it twice is idempotent.
fn replace_doc_in(self: *VarStore, doc: vars_codec.Doc) !void {
    const a = self.vault.allocator();
    // Which environment is active is this device's own choice: a synced document's is not
    // taken, and this store's stays for as long as the document still has that environment.
    self.active_environment = kept_active(self.active_environment, doc.environments);
    self.environments.clearRetainingCapacity();
    try self.environments.appendSlice(a, doc.environments);
    self.variables.clearRetainingCapacity();
    try self.variables.appendSlice(a, doc.variables);
    self.variants.clearRetainingCapacity();
    try self.variants.appendSlice(a, doc.variants);
}

// Ids absent from the map (bindings to environments outside this bundle) are kept.
fn remap_ids(a: std.mem.Allocator, ids_in: []const []const u8, map: std.StringHashMapUnmanaged([]const u8)) ![]const []const u8 {
    const out = try a.alloc([]const u8, ids_in.len);
    for (ids_in, 0..) |id, i| out[i] = try a.dupe(u8, map.get(id) orelse id);
    return out;
}

// The effective variables for a request. `place` is the collection/folder chain, outermost
// first; the workspace and active environment are layered underneath.
pub fn resolve(self: *VarStore, a: std.mem.Allocator, place: []const ScopeRef) !Map {
    return self.resolve_with(a, place, self.picks, &.{});
}

// A write a collection run's script made to the active environment, not yet in the store: the
// run sees it at once, the UI thread persists it later. A null value unsets the key.
pub const EnvOver = struct { key: []const u8, value: ?[]const u8 };

// resolve for another thread: under the lock, with the picks the caller snapshotted (the store's
// own `picks` is UI-frame memory) and the run's pending environment writes layered over the
// environment. Keys and values are copied into `a`, so nothing points into the store after.
pub fn resolve_copy(self: *VarStore, a: std.mem.Allocator, place: []const ScopeRef, picks: []const Pick, over: []const EnvOver) !Map {
    self.lock();
    defer self.unlock();
    var map = try self.resolve_with(a, place, picks, over);
    var it = map.iterator();
    while (it.next()) |e| {
        e.key_ptr.* = try a.dupe(u8, e.key_ptr.*);
        e.value_ptr.value = try a.dupe(u8, e.value_ptr.value);
    }
    std.debug.assert(map.count() <= self.variables.items.len + over.len);
    return map;
}

fn resolve_with(self: *VarStore, a: std.mem.Allocator, place: []const ScopeRef, picks: ?[]const Pick, over: []const EnvOver) !Map {
    var map: Map = .{};
    try self.apply_scope(a, &map, picks, .workspace, "");
    if (self.active_environment.len > 0) {
        try self.apply_scope(a, &map, picks, .environment, self.active_environment);
        // An unset removes the environment's row, so the workspace's own value shows again.
        var ws_level: Map = .{};
        defer ws_level.deinit(a);
        for (over) |o| if (o.value == null) {
            try self.apply_scope(a, &ws_level, picks, .workspace, "");
            break;
        };
        for (over) |o| {
            if (o.value) |v| {
                try map.put(a, o.key, .{ .value = v, .secret = false });
            } else if (ws_level.get(o.key)) |w| {
                try map.put(a, o.key, w);
            } else _ = map.remove(o.key);
        }
    }
    for (place) |ref| try self.apply_scope(a, &map, picks, ref.scope_type, ref.scope_id);
    return map;
}

pub fn resolve_one(self: *VarStore, a: std.mem.Allocator, place: []const ScopeRef, key: []const u8) !?Resolved {
    var map = try self.resolve(a, place);
    defer map.deinit(a);
    return map.get(key); // value slices borrow self's arena, valid while the store lives
}

fn apply_scope(self: *VarStore, a: std.mem.Allocator, map: *Map, picks: ?[]const Pick, scope_type: model.Scope, scope_id: []const u8) !void {
    try self.apply_rows(a, map, scope_type, scope_id, ""); // defaults
    // A pick forces this scope's variant regardless of the active environment; "" pins it to
    // the defaults just applied.
    if (picks) |ps| {
        for (ps) |p| if (p.scope_type == scope_type and eql(p.scope_id, scope_id)) {
            if (p.variant_id.len > 0) try self.apply_rows(a, map, scope_type, scope_id, p.variant_id);
            return;
        };
    }
    if (self.active_environment.len > 0) {
        if (self.match_variant(scope_type, scope_id)) |vid|
            try self.apply_rows(a, map, scope_type, scope_id, vid); // variant overrides
    }
}

fn apply_rows(self: *VarStore, a: std.mem.Allocator, map: *Map, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8) !void {
    for (self.variables.items) |v| {
        if (!v.enabled) continue;
        if (v.scope_type != scope_type or !eql(v.scope_id, scope_id) or !eql(v.variant_id, variant_id)) continue;
        try map.put(a, v.key, .{ .value = v.value, .secret = v.secret });
    }
}

// The variant for (scope, id) bound to the active environment, lowest sort_order
// wins. null when the scope has no matching variant (falls back to defaults).
fn match_variant(self: *VarStore, scope_type: model.Scope, scope_id: []const u8) ?[]const u8 {
    var best_id: ?[]const u8 = null;
    var best_sort: u32 = std.math.maxInt(u32);
    for (self.variants.items) |vt| {
        if (vt.scope_type != scope_type or !eql(vt.scope_id, scope_id)) continue;
        for (vt.environment_ids) |eid| if (eql(eid, self.active_environment)) {
            if (vt.sort_order < best_sort) {
                best_sort = vt.sort_order;
                best_id = vt.id;
            }
            break;
        };
    }
    return best_id;
}

fn gen_id(self: *VarStore, kind: ids.Kind) ![]const u8 {
    var buf: [ids.MAX]u8 = undefined;
    return self.vault.allocator().dupe(u8, ids.new(self.sys.io, kind, &buf));
}

fn next_var_sort(self: *VarStore, scope_type: model.Scope, scope_id: []const u8, variant_id: []const u8) u32 {
    var max: u32 = 0;
    for (self.variables.items) |v| {
        if (v.scope_type == scope_type and eql(v.scope_id, scope_id) and eql(v.variant_id, variant_id))
            max = @max(max, v.sort_order);
    }
    return max + 10;
}

fn next_variant_sort(self: *VarStore, scope_type: model.Scope, scope_id: []const u8) u32 {
    var max: u32 = 0;
    for (self.variants.items) |vt| {
        if (vt.scope_type == scope_type and eql(vt.scope_id, scope_id)) max = @max(max, vt.sort_order);
    }
    return max + 10;
}

// Drops variable rows matching a scope (scope_type+scope_id) or a variant id.
// Pass null for the arm not used.
fn drop_vars(self: *VarStore, scope_type: ?model.Scope, scope_id: ?[]const u8, variant_id: ?[]const u8) void {
    var i: usize = 0;
    while (i < self.variables.items.len) {
        const v = self.variables.items[i];
        const by_scope = scope_type != null and v.scope_type == scope_type.? and eql(v.scope_id, scope_id.?);
        const by_variant = variant_id != null and eql(v.variant_id, variant_id.?);
        if (by_scope or by_variant) _ = self.variables.orderedRemove(i) else i += 1;
    }
}

fn unbind_env(self: *VarStore, vt: *model.Variant, env_id: []const u8) !void {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (vt.environment_ids) |e| if (!eql(e, env_id)) try out.append(self.vault.allocator(), e);
    vt.environment_ids = out.items;
}

fn dup_ids(a: std.mem.Allocator, in: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, in.len);
    for (in, 0..) |s, i| out[i] = try a.dupe(u8, s);
    return out;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const testing = std.testing;

test "var store: no open or reopen builds a path out of vars/" {
    const gpa = testing.allocator;
    const sys: Sys = .{
        .gpa = gpa,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .env = std.process.Environ.empty,
    };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-climb", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};
    var fake = keychain.Fake{};
    const kc = keychain.Keychain{ .fake = &fake };
    var vs = try VarStore.open(sys, data, "ws_test", kc);
    defer vs.deinit();
    try testing.expectError(error.BadId, vs.reopen("../../escaped", kc)); // a sync-driven reopen
    try testing.expectError(error.BadId, VarStore.open(sys, data, "..", kc));
    try testing.expectError(error.BadId, VarStore.open_empty(sys, data, "../x"));
}

test "var store: a reserved workspace id is kept under its escaped name, a plain one is adopted" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-reserved", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};
    var fake = keychain.Fake{};
    const kc = keychain.Keychain{ .fake = &fake };

    var vs = try VarStore.open(sys, data, "nul", kc);
    _ = try vs.add_var(.workspace, "", "", "app", "dover", false);
    try testing.expectEqualStrings("~nul~.vars.enc", std.fs.path.basename(vs.path));
    vs.deinit();
    var pbuf: [128]u8 = undefined;
    _ = try cwd.statFile(sys.io, try std.fmt.bufPrint(&pbuf, "{s}/vars/~nul~.vars.enc", .{data}), .{});

    var plain = try VarStore.open(sys, data, "ws_plain", kc);
    try testing.expectEqualStrings("ws_plain.vars.enc", std.fs.path.basename(plain.path)); // unchanged
    plain.deinit();

    if (builtin.os.tag == .windows) return;
    // A plain-named file for a reserved id moves under the escaped name.
    var obuf: [128]u8 = undefined;
    const escaped = try std.fmt.bufPrint(&pbuf, "{s}/vars/~aux~.vars.enc", .{data});
    const old = try std.fmt.bufPrint(&obuf, "{s}/vars/aux.vars.enc", .{data});
    var seeded = try VarStore.open(sys, data, "ws_seed", kc);
    _ = try seeded.add_var(.workspace, "", "", "kept", "yes", false);
    const seeded_path = try gpa.dupe(u8, seeded.path);
    defer gpa.free(seeded_path);
    seeded.deinit();
    try cwd.rename(seeded_path, cwd, old, sys.io);
    var adopted = try VarStore.open(sys, data, "aux", kc);
    defer adopted.deinit();
    try testing.expectEqual(@as(usize, 1), adopted.variables.items.len);
    try testing.expectEqualStrings("kept", adopted.variables.items[0].key);
    _ = try cwd.statFile(sys.io, escaped, .{});
    try testing.expectError(error.FileNotFound, cwd.statFile(sys.io, old, .{}));
}

test "var store: crud, resolution, and encrypted round trip" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-test", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};

    var fake = keychain.Fake{};
    const kc = keychain.Keychain{ .fake = &fake };

    var vs = try VarStore.open(sys, data, "ws_test", kc);

    const env_prod = try gpa.dupe(u8, try vs.add_environment("Production", "#40a02b"));
    defer gpa.free(env_prod);
    _ = try vs.add_var(.environment, env_prod, "", "base_url", "https://api.prod", false);
    _ = try vs.add_var(.workspace, "", "", "app", "dover", false);
    _ = try vs.add_var(.collection, "col_blog", "", "token", "default-token", true);
    const vnt = try vs.add_variant(.collection, "col_blog", "Prod", &.{env_prod});
    _ = try vs.add_var(.collection, "col_blog", vnt, "token", "prod-token", true);
    try vs.set_active_environment(env_prod);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ra = arena.allocator();
    const place = [_]ScopeRef{.{ .scope_type = .collection, .scope_id = "col_blog" }};

    var map = try vs.resolve(ra, &place);
    try testing.expectEqualStrings("https://api.prod", map.get("base_url").?.value);
    try testing.expectEqualStrings("dover", map.get("app").?.value);
    try testing.expectEqualStrings("prod-token", map.get("token").?.value); // variant overrides default
    try testing.expect(map.get("token").?.secret);

    // With no active environment the prod variant does not apply: the default token.
    try vs.set_active_environment("");
    var map2 = try vs.resolve(ra, &place);
    try testing.expectEqualStrings("default-token", map2.get("token").?.value);

    try vs.set_active_environment(env_prod);
    vs.deinit();

    // No plaintext on disk.
    var encbuf: [128]u8 = undefined;
    const enc_path = try std.fmt.bufPrint(&encbuf, "{s}/vars/ws_test.vars.enc", .{data});
    const framed = try cwd.readFileAlloc(sys.io, enc_path, gpa, READ_LIMIT);
    defer gpa.free(framed);
    try testing.expect(std.mem.startsWith(u8, framed, "DVAR"));
    try testing.expect(std.mem.indexOf(u8, framed, "prod-token") == null);
    try testing.expect(std.mem.indexOf(u8, framed, "base_url") == null);

    // Reopen with the same key: everything survives the encrypted round trip.
    var vs2 = try VarStore.open(sys, data, "ws_test", kc);
    defer vs2.deinit();
    try testing.expectEqual(@as(usize, 1), vs2.environments.items.len);
    try testing.expectEqualStrings("Production", vs2.environments.items[0].name);
    const eid = vs2.environments.items[0].id;
    try testing.expectEqualStrings(env_prod, eid);
    var map3 = try vs2.resolve(ra, &place);
    try testing.expectEqualStrings("prod-token", map3.get("token").?.value);
    try testing.expectEqualStrings("https://api.prod", map3.get("base_url").?.value);

    // A wrong key cannot open the store.
    var fake2 = keychain.Fake{};
    const kc2 = keychain.Keychain{ .fake = &fake2 };
    try testing.expectError(error.AuthFailed, VarStore.open(sys, data, "ws_test", kc2));
}

test "a reopen keeps the replaced variables readable until release_retired" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-reopen", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};
    var fake = keychain.Fake{};
    const kc = keychain.Keychain{ .fake = &fake };

    var vs = try VarStore.open(sys, data, "ws_a", kc);
    defer vs.deinit();
    _ = try vs.add_environment("Production", "#40a02b");
    // What an overlay built before the switch holds: the old workspace's strings.
    const old_name = vs.environments.items[0].name;
    try vs.reopen("ws_b", kc);
    try testing.expectEqual(@as(usize, 0), vs.environments.items.len);
    try testing.expectEqualStrings("Production", old_name);
    try testing.expectEqual(@as(usize, 1), vs.retired.items.len);
    vs.release_retired();
    try testing.expectEqual(@as(usize, 0), vs.retired.items.len);
    // One left unreleased is freed by deinit (the testing allocator checks it).
    try vs.reopen("ws_a", kc);
}

test "resolve_copy layers a run's writes over the environment, last write wins, and owns its strings" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-copy", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};
    var fake = keychain.Fake{};
    const kc = keychain.Keychain{ .fake = &fake };
    var vs = try VarStore.open(sys, data, "ws_a", kc);
    defer vs.deinit();
    const env = try gpa.dupe(u8, try vs.add_environment("Dev", ""));
    defer gpa.free(env);
    try vs.set_active_environment(env);
    _ = try vs.add_var(.environment, env, "", "token", "from-store", false);
    _ = try vs.add_var(.environment, env, "", "gone", "x", false);
    _ = try vs.add_var(.workspace, "", "", "host", "ws-level", false);
    _ = try vs.add_var(.environment, env, "", "host", "env-level", false);
    _ = try vs.add_var(.collection, "col_1", "", "token", "collection-wins", false);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const over = [_]EnvOver{
        .{ .key = "token", .value = "first" },
        .{ .key = "token", .value = "second" }, // a later request's write
        .{ .key = "gone", .value = null },
        .{ .key = "host", .value = null },
    };
    const bare = try vs.resolve_copy(a, &.{}, &.{}, &over);
    try testing.expectEqualStrings("second", bare.get("token").?.value);
    try testing.expect(bare.get("gone") == null);
    try testing.expectEqualStrings("ws-level", bare.get("host").?.value); // as once persisted
    // The write sits at the environment's level: a collection's own value still wins over it.
    const place = [_]ScopeRef{.{ .scope_type = .collection, .scope_id = "col_1" }};
    const in_col = try vs.resolve_copy(a, &place, &.{}, &over);
    try testing.expectEqualStrings("collection-wins", in_col.get("token").?.value);

    // Nothing points into the store: its old tree can go and the copy still reads.
    try vs.reopen("ws_b", kc);
    vs.release_retired();
    try testing.expectEqualStrings("second", bare.get("token").?.value);
}

test "a worker resolving in a loop while the UI thread edits, imports and reopens" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-race", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};
    var fake = keychain.Fake{};
    const kc = keychain.Keychain{ .fake = &fake };
    var vs = try VarStore.open(sys, data, "ws_a", kc);
    defer vs.deinit();
    _ = try vs.add_var(.workspace, "", "", "base", "https://a", false);

    const Worker = struct {
        fn loop(store: *VarStore, stop: *std.atomic.Value(bool), seen: *std.atomic.Value(u32)) void {
            while (!stop.load(.acquire)) {
                var arena = std.heap.ArenaAllocator.init(testing.allocator);
                defer arena.deinit();
                const map = store.resolve_copy(arena.allocator(), &.{}, &.{}, &.{}) catch continue;
                // Every value is one the UI thread wrote, never torn or freed bytes.
                var it = map.iterator();
                while (it.next()) |e| {
                    const v = e.value_ptr.value;
                    const known = std.mem.eql(u8, v, "value") or std.mem.eql(u8, v, "https://a") or
                        std.mem.eql(u8, v, "https://b");
                    if (!known) std.debug.panic("torn value {s} for {s}", .{ v, e.key_ptr.* });
                }
                _ = seen.fetchAdd(1, .monotonic);
            }
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var seen: std.atomic.Value(u32) = .init(0);
    const th = try std.Thread.spawn(.{}, Worker.loop, .{ &vs, &stop, &seen });
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        var kbuf: [16]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "k{d}", .{i}) catch unreachable;
        _ = try vs.add_var(.workspace, "", "", key, "value", false);
        if (i % 10 == 5) try vs.replace_from_text("[[variables]]\nid = \"v1\"\nscope_type = \"workspace\"\nkey = \"base\"\nvalue = \"https://b\"\n");
        if (i % 10 == 9) try vs.reopen(if (i % 20 == 9) "ws_b" else "ws_a", kc);
        vs.release_retired(); // what begin_frame does each frame
    }
    stop.store(true, .release);
    th.join();
    try testing.expect(seen.load(.monotonic) > 0);
}

test "removing an environment cascades to its vars and variant bindings" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-cascade", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};

    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, data, "ws_c", .{ .fake = &fake });
    defer vs.deinit();

    const env = try gpa.dupe(u8, try vs.add_environment("Local", ""));
    defer gpa.free(env);
    _ = try vs.add_var(.environment, env, "", "host", "localhost", false);
    const vnt = try gpa.dupe(u8, try vs.add_variant(.collection, "col_x", "Local", &.{env}));
    defer gpa.free(vnt);
    try vs.set_active_environment(env);

    try vs.remove_environment(env);
    try testing.expectEqual(@as(usize, 0), vs.environments.items.len);
    try testing.expectEqual(@as(usize, 0), vs.variables.items.len); // env var gone
    try testing.expectEqualStrings("", vs.active_environment); // active cleared
    // the variant survives but is no longer bound to the removed environment
    try testing.expectEqual(@as(usize, 1), vs.variants.items.len);
    try testing.expectEqual(@as(usize, 0), vs.variants.items[0].environment_ids.len);
}

test "a failed save rolls the document back" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-rollback", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};

    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, data, "ws_r", .{ .fake = &fake });
    defer vs.deinit();

    _ = try vs.add_var(.workspace, "", "", "host", "localhost", false);

    // With the save target broken, every mutation must fail and leave the document as it was.
    const good_path = vs.path;
    var badbuf: [128]u8 = undefined;
    vs.path = try std.fmt.bufPrint(&badbuf, "{s}/missing-dir/x.vars.enc", .{data});

    try testing.expectError(error.FileNotFound, vs.add_var(.workspace, "", "", "port", "8080", false));
    try testing.expectEqual(@as(usize, 1), vs.variables.items.len);

    const vid = vs.variables.items[0].id;
    try testing.expectError(error.FileNotFound, vs.update_var(vid, "host", "changed", true, false));
    try testing.expectEqualStrings("localhost", vs.variables.items[0].value);

    try testing.expectError(error.FileNotFound, vs.remove_var(vid));
    try testing.expectEqual(@as(usize, 1), vs.variables.items.len);

    try testing.expectError(error.FileNotFound, vs.add_environment("Prod", ""));
    try testing.expectEqual(@as(usize, 0), vs.environments.items.len);

    try testing.expectError(error.FileNotFound, vs.set_active_environment("env_x"));
    try testing.expectEqualStrings("", vs.active_environment);

    // With the path back, the store still works.
    vs.path = good_path;
    _ = try vs.add_var(.workspace, "", "", "port", "8080", false);
    try testing.expectEqual(@as(usize, 2), vs.variables.items.len);
}

test "a shut store holds nothing and no key, and its file opens again as it was" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-shut", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};

    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, data, "ws_shut", .{ .fake = &fake });
    defer vs.deinit();
    _ = try vs.add_var(.workspace, "", "", "token", "secret", true);
    try testing.expect(!std.mem.allEqual(u8, &vs.key, 0));

    try vs.shut("ws_shut");
    try testing.expectEqual(@as(usize, 0), vs.variables.items.len);
    try testing.expect(std.mem.allEqual(u8, &vs.key, 0));

    try vs.reopen("ws_shut", .{ .fake = &fake });
    try testing.expectEqual(@as(usize, 1), vs.variables.items.len);
    try testing.expectEqualStrings("secret", vs.variables.items[0].value);
}

test "replace_from_text swaps in a document verbatim and is idempotent" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-replace", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};

    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, data, "ws_rep", .{ .fake = &fake });
    defer vs.deinit();
    _ = try vs.add_var(.workspace, "", "", "stale", "gone", false);

    // A canonical doc built independently, encoded, then applied.
    const doc: vars_codec.Doc = .{
        .active_environment = "env_p",
        .environments = &.{.{ .id = "env_p", .name = "Prod", .color = "#000" }},
        .variables = &.{.{ .id = "var_1", .scope_type = .environment, .scope_id = "env_p", .variant_id = "", .key = "token", .value = "secret", .enabled = true, .secret = true, .sort_order = 0 }},
    };
    const text = try vars_codec.encode(gpa, doc);
    defer gpa.free(text);

    const opened = vs.opened;
    const rev = vs.rev;
    try vs.replace_from_text(text);
    // A pulled sync is an edit of the same store: an open grid keeps what is typed in it.
    try testing.expectEqual(opened, vs.opened);
    try testing.expect(vs.rev > rev);
    try testing.expectEqual(@as(usize, 1), vs.variables.items.len); // the stale row is gone
    try testing.expectEqualStrings("var_1", vs.variables.items[0].id); // id kept verbatim
    try testing.expectEqualStrings("secret", vs.variables.items[0].value);
    // Another device's active environment is not this one's.
    try testing.expectEqualStrings("", vs.active_environment);

    // This device's own choice outlives a pull that still has the environment, is not in what
    // a sync carries, and ends when a pull no longer has it.
    try vs.set_active_environment("env_p");
    try vs.replace_from_text(text);
    try testing.expectEqualStrings("env_p", vs.active_environment);
    const shared = try vs.encode_shared(gpa);
    defer gpa.free(shared);
    try testing.expect(std.mem.indexOf(u8, shared, "active_environment") == null);
    try testing.expect(std.mem.indexOf(u8, shared, "env_p") != null);
    const other = try vars_codec.encode(gpa, .{ .active_environment = "env_q", .environments = &.{.{ .id = "env_q", .name = "Stage", .color = "#111" }} });
    defer gpa.free(other);
    try vs.replace_from_text(other);
    try testing.expectEqualStrings("", vs.active_environment);
    try vs.replace_from_text(text); // back to the first document for what follows

    // Idempotent: applying the same doc again yields the same single row, no duplication.
    try vs.replace_from_text(text);
    try testing.expectEqual(@as(usize, 1), vs.variables.items.len);

    // Persisted: a fresh open sees the replaced doc.
    var vs2 = try VarStore.open(sys, data, "ws_rep", .{ .fake = &fake });
    defer vs2.deinit();
    try testing.expectEqualStrings("var_1", vs2.variables.items[0].id);
}

test "a provided key seals the vars so only that key opens them" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-provided", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};

    var dek: [keychain.KEY_LEN]u8 = undefined;
    sys.io.random(&dek);

    { // seal under the provided key
        var vs = try VarStore.open(sys, data, "ws_prov", .{ .provided = dek });
        defer vs.deinit();
        _ = try vs.add_var(.workspace, "", "", "host", "internal.acme", false);
    }
    // the right key opens it
    {
        var vs = try VarStore.open(sys, data, "ws_prov", .{ .provided = dek });
        defer vs.deinit();
        try testing.expectEqualStrings("internal.acme", vs.variables.items[0].value);
    }
    // a different key does not
    var wrong: [keychain.KEY_LEN]u8 = undefined;
    sys.io.random(&wrong);
    try testing.expectError(error.AuthFailed, VarStore.open(sys, data, "ws_prov", .{ .provided = wrong }));
    // and the machine keychain (a different key) does not either
    var fake = keychain.Fake{};
    try testing.expectError(error.AuthFailed, VarStore.open(sys, data, "ws_prov", .{ .fake = &fake }));
}

test "re-sealing machine-key vars under a provided key keeps values and locks out the machine key" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-reseal", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};

    var fake = keychain.Fake{};
    { // the initial local state: sealed under the machine key, with a secret value
        var vs = try VarStore.open(sys, data, "ws_reseal", .{ .fake = &fake });
        defer vs.deinit();
        _ = try vs.add_var(.workspace, "", "", "API_TOKEN", "supersecret-abc123", true);
    }

    // Re-seal it under a DEK the exact way App.seal_vars_under's fallback does: reopen with the machine
    // key (which loads the whole doc, values included), swap in the DEK, save.
    var dek: [keychain.KEY_LEN]u8 = undefined;
    sys.io.random(&dek);
    {
        var vs = try VarStore.open(sys, data, "ws_reseal", .{ .fake = &fake });
        defer vs.deinit();
        vs.key = dek;
        try vs.save();
    }

    // The machine key can no longer open it (now sealed under the DEK).
    try testing.expectError(error.AuthFailed, VarStore.open(sys, data, "ws_reseal", .{ .fake = &fake }));

    // The DEK opens it and the value survived the re-seal intact.
    {
        var vs = try VarStore.open(sys, data, "ws_reseal", .{ .provided = dek });
        defer vs.deinit();
        try testing.expectEqualStrings("API_TOKEN", vs.variables.items[0].key);
        try testing.expectEqualStrings("supersecret-abc123", vs.variables.items[0].value);
    }
}

test "a bundle's variables reattach to each import, environments by name, kept values kept" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-bundle", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};
    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, data, "ws_bundle", .{ .fake = &fake });
    defer vs.deinit();

    const prod = try gpa.dupe(u8, try vs.add_environment("Prod", "green"));
    defer gpa.free(prod);
    _ = try vs.add_var(.environment, prod, "", "token", "keep-me", true);
    _ = try vs.add_var(.environment, prod, "", "empty", "", false);

    const doc: vars_codec.Doc = .{
        .environments = &.{ .{ .id = "env_old", .name = "Prod" }, .{ .id = "env_stage", .name = "Stage" } },
        .variants = &.{.{ .id = "vnt_old", .scope_type = .folder, .scope_id = "fld_old", .name = "Prod auth", .environment_ids = &.{"env_old"} }},
        .variables = &.{
            .{ .id = "a", .scope_type = .environment, .scope_id = "env_old", .key = "token", .value = "from-file" },
            .{ .id = "b", .scope_type = .environment, .scope_id = "env_old", .key = "empty", .value = "filled" },
            .{ .id = "c", .scope_type = .environment, .scope_id = "env_stage", .key = "base", .value = "s" },
            .{ .id = "d", .scope_type = .collection, .scope_id = "col_old", .key = "col_key", .value = "1" },
            .{ .id = "e", .scope_type = .folder, .scope_id = "fld_old", .variant_id = "vnt_old", .key = "user", .value = "2" },
            .{ .id = "f", .scope_type = .folder, .scope_id = "fld_gone", .key = "orphan", .value = "3" },
        },
    };
    var scopes: ScopeMap = .empty;
    defer scopes.deinit(gpa);
    try scopes.put(gpa, "col_old", .{ .scope_type = .collection, .id = "col_new1" });
    try scopes.put(gpa, "fld_old", .{ .scope_type = .folder, .id = "fld_new1" });
    const first = try vs.import_bundle(doc, &scopes);

    try testing.expectEqual(@as(usize, 2), vs.environments.items.len); // Prod reused, Stage added
    try testing.expectEqualStrings("keep-me", vs.find_row(.environment, prod, "", "token").?.value);
    try testing.expectEqualStrings("filled", vs.find_row(.environment, prod, "", "empty").?.value);
    try testing.expectEqual(@as(usize, 1), first.filled);
    try testing.expectEqual(@as(usize, 3), first.variables); // base, col_key and user; no orphan
    try testing.expectEqualStrings("1", vs.find_row(.collection, "col_new1", "", "col_key").?.value);
    try testing.expect(vs.find_row(.folder, "fld_gone", "", "orphan") == null);
    try testing.expectEqual(@as(usize, 1), vs.variants.items.len);
    const vnt = vs.variants.items[0];
    try testing.expectEqualStrings("fld_new1", vnt.scope_id);
    try testing.expectEqualStrings(prod, vnt.environment_ids[0]);
    try testing.expectEqualStrings("2", vs.find_row(.folder, "fld_new1", vnt.id, "user").?.value);

    // The same bundle again, landing as a second copy: its rows attach to the copy, and the
    // environments and their rows are not duplicated.
    const before = vs.variables.items.len;
    scopes.clearRetainingCapacity();
    try scopes.put(gpa, "col_old", .{ .scope_type = .collection, .id = "col_new2" });
    try scopes.put(gpa, "fld_old", .{ .scope_type = .folder, .id = "fld_new2" });
    _ = try vs.import_bundle(doc, &scopes);
    try testing.expectEqual(@as(usize, 2), vs.environments.items.len);
    try testing.expectEqual(before + 2, vs.variables.items.len);
    try testing.expectEqualStrings("1", vs.find_row(.collection, "col_new2", "", "col_key").?.value);
    try testing.expectEqualStrings("1", vs.find_row(.collection, "col_new1", "", "col_key").?.value);
    try testing.expectEqual(@as(usize, 2), vs.variants.items.len);
    try testing.expectEqualStrings("fld_new2", vs.variants.items[1].scope_id);

    // A folder exported as a collection: its own rows become the new collection's.
    scopes.clearRetainingCapacity();
    try scopes.put(gpa, "fld_old", .{ .scope_type = .collection, .id = "col_from_folder" });
    _ = try vs.import_bundle(doc, &scopes);
    try testing.expectEqualStrings("2", vs.find_row(.collection, "col_from_folder", vs.variants.items[2].id, "user").?.value);
}

test "a store keeps its lineage through edits, reopens and imports, and one made anew gets another" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-lineage", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};
    var fake = keychain.Fake{};

    var vs = try VarStore.open(sys, data, "ws_lin", .{ .fake = &fake });
    defer vs.deinit();
    var first: [22]u8 = undefined;
    try testing.expectEqual(first.len, vs.lineage.len);
    @memcpy(&first, vs.lineage);
    try testing.expectEqual(@as(u64, 0), vs.rev);
    _ = try vs.add_var(.workspace, "", "", "k", "v", false);
    try testing.expectEqual(@as(u64, 1), vs.rev);

    // A synced document carries none, and importing it keeps this store's own.
    const text = try vars_codec.encode(gpa, .{ .variables = &.{.{ .id = "kv_1", .scope_type = .workspace, .scope_id = "", .variant_id = "", .key = "k", .value = "w", .enabled = true, .secret = false, .sort_order = 0 }} });
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "lineage") == null);
    try vs.replace_from_text(text);
    try testing.expectEqualStrings(&first, vs.lineage);
    try testing.expectEqual(@as(u64, 2), vs.rev);

    var again = try VarStore.open(sys, data, "ws_lin", .{ .fake = &fake });
    defer again.deinit();
    try testing.expectEqualStrings(&first, again.lineage);
    try testing.expectEqualStrings("w", again.variables.items[0].value);

    try cwd.deleteFile(sys.io, vs.path);
    var anew = try VarStore.open(sys, data, "ws_lin", .{ .fake = &fake });
    defer anew.deinit();
    try testing.expect(!std.mem.eql(u8, &first, anew.lineage));
}

test "a store file from before lineages gets one the first time it opens, and keeps it" {
    const gpa = testing.allocator;
    const sys: Sys = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const data = test_dir.path(sys.io, "dover-vars-lineage-old", &dirbuf);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(sys.io, data) catch {};
    defer cwd.deleteTree(sys.io, data) catch {};
    var fake = keychain.Fake{};

    {
        var old = try VarStore.open(sys, data, "ws_old", .{ .fake = &fake });
        defer old.deinit();
        _ = try old.add_var(.workspace, "", "", "k", "v", false);
        old.lineage = ""; // what an older build wrote
        try old.save();
    }
    var one = try VarStore.open(sys, data, "ws_old", .{ .fake = &fake });
    defer one.deinit();
    var two = try VarStore.open(sys, data, "ws_old", .{ .fake = &fake });
    defer two.deinit();
    try testing.expectEqual(@as(usize, 22), one.lineage.len);
    try testing.expectEqualStrings(one.lineage, two.lineage);
    try testing.expectEqualStrings("v", two.variables.items[0].value);
}

test "an environment's removal comes back whole on undo, but never over a later edit or another opening" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-vars-env-undo", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    var fake = keychain.Fake{};
    const kc = keychain.Keychain{ .fake = &fake };
    var vs = try VarStore.open(sys, dir, "ws_u", kc);
    defer vs.deinit();
    const prod = try vs.add_environment("Production", "red");
    _ = try vs.add_var(.environment, prod, "", "BASE", "https://p", true);
    const vid = try vs.add_variant(.workspace, "", "Live", &.{prod});
    try vs.set_active_environment(prod);
    const vars_before = vs.variables.items.len;

    const u = try vs.remove_environment_undoable(prod);
    try testing.expectEqual(@as(usize, 0), vs.environments.items.len);
    try testing.expect(try vs.undo_edit(&u));
    try testing.expectEqualStrings("Production", vs.environments.items[0].name);
    try testing.expectEqual(vars_before, vs.variables.items.len);
    try testing.expectEqualStrings(prod, vs.active_environment);
    for (vs.variants.items) |vt| if (eql(vt.id, vid)) try testing.expectEqual(@as(usize, 1), vt.environment_ids.len);

    const again = try vs.remove_environment_undoable(prod);
    _ = try vs.add_environment("Staging", "blue"); // a later edit
    try testing.expect(!try vs.undo_edit(&again));
    try testing.expectEqual(@as(usize, 1), vs.environments.items.len);
    const third = try vs.remove_environment_undoable(vs.environments.items[0].id);
    const file = vs.file_id();
    try vs.reopen("ws_u", kc); // the same workspace, opened again
    try testing.expect(!try vs.undo_edit(&third));
    try testing.expectEqual(file, vs.file_id());
    try vs.reopen("ws_other", kc);
    try testing.expect(file != vs.file_id());
}

test "an update import lands in the active environment when two here share its name, merging by key" {
    const sys: Sys = .{ .gpa = testing.allocator, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-vars-twin-names", &dirbuf);
    std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(sys.io, dir) catch {};
    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, dir, "ws_t", .{ .fake = &fake });
    defer vs.deinit();
    _ = try vs.add_environment("Prod", "red");
    const second = try testing.allocator.dupe(u8, try vs.add_environment("Prod", "blue"));
    defer testing.allocator.free(second);
    _ = try vs.add_var(.environment, second, "", "HOST", "old", false);
    _ = try vs.add_var(.environment, second, "", "MINE", "kept", false);
    try vs.set_active_environment(second);
    const doc: vars_codec.Doc = .{
        .environments = &.{.{ .id = "e1", .name = "Prod", .color = "red" }},
        .variables = &.{.{ .id = "v1", .scope_type = .environment, .scope_id = "e1", .key = "HOST", .value = "new" }},
    };
    const sum = try vs.import_merge(doc, .update);
    try testing.expectEqual(@as(usize, 1), sum.updated);
    try testing.expectEqual(@as(usize, 2), vs.variables.items.len);
    for (vs.variables.items) |v| {
        try testing.expectEqualStrings(second, v.scope_id);
        if (std.mem.eql(u8, v.key, "HOST")) try testing.expectEqualStrings("new", v.value);
        if (std.mem.eql(u8, v.key, "MINE")) try testing.expectEqualStrings("kept", v.value);
    }
}
