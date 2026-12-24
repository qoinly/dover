const std = @import("std");
const model = @import("../model/root.zig");
const VarStore = @import("VarStore.zig");
const crypt = @import("crypt.zig");
const vars_codec = @import("vars_codec.zig");
const Vault = @import("Vault.zig");

// The passphrase-encrypted export of a workspace's variables (crypt.seal_passphrase),
// the only path by which variables leave a machine.

pub const Scope = union(enum) {
    all,
    environment: []const u8,
};

pub fn export_bundle(vs: *VarStore, a: std.mem.Allocator, passphrase: []const u8, scope: Scope) ![]u8 {
    const doc = try build_doc(a, vs, scope);
    const plain = try vars_codec.encode(a, doc);
    defer std.crypto.secureZero(u8, @constCast(plain)); // never leave the plaintext in `a`
    return crypt.seal_passphrase(a, vs.sys.io, passphrase, plain);
}

fn build_doc(a: std.mem.Allocator, vs: *VarStore, scope: Scope) !vars_codec.Doc {
    switch (scope) {
        .all => return .{
            .active_environment = vs.active_environment,
            .environments = vs.environments.items,
            .variables = vs.variables.items,
            .variants = vs.variants.items,
        },
        .environment => |eid| {
            var found: ?model.Environment = null;
            for (vs.environments.items) |e| if (std.mem.eql(u8, e.id, eid)) {
                found = e;
                break;
            };
            const env = found orelse return error.NotFound;
            var vars: std.ArrayListUnmanaged(model.Variable) = .empty;
            for (vs.variables.items) |v|
                if (v.scope_type == .environment and std.mem.eql(u8, v.scope_id, eid)) try vars.append(a, v);
            return .{
                .environments = try a.dupe(model.Environment, &.{env}),
                .variables = try vars.toOwnedSlice(a),
            };
        },
    }
}

// A file opened once with its passphrase: the doc lives in a vault, so its values are zeroed when
// it is closed. The import asks about name clashes and then imports from the same opening.
pub const Opened = struct {
    vault: *Vault,
    doc: vars_codec.Doc,

    pub fn close(self: *Opened) void {
        self.vault.destroy();
        self.* = undefined;
    }
};

pub fn open(gpa: std.mem.Allocator, io: std.Io, passphrase: []const u8, framed: []const u8) !Opened {
    const plain = try crypt.open_passphrase(gpa, io, passphrase, framed);
    defer {
        std.crypto.secureZero(u8, plain);
        gpa.free(plain);
    }
    const vault = try Vault.create(gpa);
    errdefer vault.destroy();
    const doc = try vars_codec.decode(vault.allocator(), plain);
    std.debug.assert(@intFromPtr(vault) != 0);
    return .{ .vault = vault, .doc = doc };
}

pub fn import_bundle(vs: *VarStore, passphrase: []const u8, framed: []const u8, clash: VarStore.Clash) !VarStore.ImportSummary {
    var o = try open(vs.sys.gpa, vs.sys.io, passphrase, framed);
    defer o.close();
    std.debug.assert(framed.len > 0);
    return vs.import_merge(o.doc, clash);
}

const testing = std.testing;
const keychain = @import("../platform/keychain.zig");
const Sys = @import("../platform/sys.zig").Sys;
const test_dir = @import("test_dir.zig");

fn test_sys(gpa: std.mem.Allocator) Sys {
    return .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .env = std.process.Environ.empty };
}

test "dvex export all round trips into a fresh store and rejects a wrong passphrase" {
    const gpa = testing.allocator;
    const sys = test_sys(gpa);
    const cwd = std.Io.Dir.cwd();
    var srcbuf: [64]u8 = undefined;
    const src_dir = test_dir.path(sys.io, "dover-dvex-src", &srcbuf);
    var dstbuf: [64]u8 = undefined;
    const dst_dir = test_dir.path(sys.io, "dover-dvex-dst", &dstbuf);
    cwd.deleteTree(sys.io, src_dir) catch {};
    cwd.deleteTree(sys.io, dst_dir) catch {};
    defer cwd.deleteTree(sys.io, src_dir) catch {};
    defer cwd.deleteTree(sys.io, dst_dir) catch {};

    var fake_a = keychain.Fake{};
    var src = try VarStore.open(sys, src_dir, "ws", .{ .fake = &fake_a });
    defer src.deinit();

    const prod = try gpa.dupe(u8, try src.add_environment("Production", "green"));
    defer gpa.free(prod);
    _ = try src.add_var(.environment, prod, "", "base_url", "https://api.prod", false);
    _ = try src.add_var(.environment, prod, "", "token", "s3cr3t", true);
    _ = try src.add_var(.workspace, "", "", "app", "dover", false);
    try src.set_active_environment(prod);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bundle = try export_bundle(&src, a, "correct horse", .all);
    try testing.expect(std.mem.startsWith(u8, bundle, "DVEX"));
    try testing.expect(std.mem.indexOf(u8, bundle, "s3cr3t") == null); // encrypted

    // A different machine key on the destination: the passphrase alone opens the bundle.
    var fake_b = keychain.Fake{};
    var dst = try VarStore.open(sys, dst_dir, "ws", .{ .fake = &fake_b });
    defer dst.deinit();

    try testing.expectError(error.AuthFailed, import_bundle(&dst, "wrong pass", bundle, .update));
    try testing.expectEqual(@as(usize, 0), dst.variables.items.len); // failed import changed nothing

    const sum = try import_bundle(&dst, "correct horse", bundle, .update);
    try testing.expectEqual(@as(usize, 1), sum.environments);
    try testing.expectEqual(@as(usize, 3), sum.variables);

    // The imported environment got a fresh id, and its variables repoint to it.
    try testing.expectEqual(@as(usize, 1), dst.environments.items.len);
    const new_env = dst.environments.items[0];
    try testing.expectEqualStrings("Production", new_env.name);
    try testing.expect(!std.mem.eql(u8, new_env.id, prod)); // remapped
    var found_base = false;
    for (dst.variables.items) |v| {
        if (std.mem.eql(u8, v.key, "base_url")) {
            found_base = true;
            try testing.expectEqualStrings("https://api.prod", v.value);
            try testing.expectEqual(model.Scope.environment, v.scope_type);
            try testing.expectEqualStrings(new_env.id, v.scope_id); // repointed to the new env id
        }
        if (std.mem.eql(u8, v.key, "token")) try testing.expect(v.secret);
    }
    try testing.expect(found_base);
}

test "dvex export of one environment carries only that environment" {
    const gpa = testing.allocator;
    const sys = test_sys(gpa);
    const cwd = std.Io.Dir.cwd();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-dvex-one", &dirbuf);
    cwd.deleteTree(sys.io, dir) catch {};
    defer cwd.deleteTree(sys.io, dir) catch {};

    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, dir, "ws", .{ .fake = &fake });
    defer vs.deinit();

    const prod = try gpa.dupe(u8, try vs.add_environment("Production", "green"));
    defer gpa.free(prod);
    const local = try gpa.dupe(u8, try vs.add_environment("Local", "sky"));
    defer gpa.free(local);
    _ = try vs.add_var(.environment, prod, "", "host", "api.prod", false);
    _ = try vs.add_var(.environment, local, "", "host", "localhost", false);
    _ = try vs.add_var(.workspace, "", "", "app", "dover", false);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bundle = try export_bundle(&vs, a, "pw", .{ .environment = prod });

    // Only Production and its one var come across; Local and the workspace var stay out.
    const sum = try import_bundle(&vs, "pw", bundle, .keep_both);
    try testing.expectEqual(@as(usize, 1), sum.environments);
    try testing.expectEqual(@as(usize, 1), sum.variables);
}

test "an export imported back into its own workspace asks once: update merges by key and keeps local rows, keep both names the copy, undo puts it back" {
    const gpa = testing.allocator;
    const sys = test_sys(gpa);
    const cwd = std.Io.Dir.cwd();
    var dirbuf: [64]u8 = undefined;
    const dir = test_dir.path(sys.io, "dover-dvex-clash", &dirbuf);
    cwd.deleteTree(sys.io, dir) catch {};
    defer cwd.deleteTree(sys.io, dir) catch {};
    var fake = keychain.Fake{};
    var vs = try VarStore.open(sys, dir, "ws", .{ .fake = &fake });
    defer vs.deinit();
    const prod = try gpa.dupe(u8, try vs.add_environment("Production", "green"));
    defer gpa.free(prod);
    _ = try vs.add_environment("Local", "sky");
    _ = try vs.add_var(.environment, prod, "", "host", "api.prod", false);
    _ = try vs.add_var(.workspace, "", "", "app", "dover", false);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const bundle = try export_bundle(&vs, arena.allocator(), "pw", .all);

    // The workspace's own values move on after the export; the file still holds the old ones.
    for (vs.variables.items) |*v| if (std.mem.eql(u8, v.key, "host")) {
        v.value = "api.changed";
    };
    _ = try vs.add_var(.environment, prod, "", "only_here", "local", false);
    try testing.expectEqual(@as(usize, 2), blk: {
        var o = try open(gpa, sys.io, "pw", bundle);
        defer o.close();
        break :blk vs.name_clashes(o.doc);
    });

    var o = try open(gpa, sys.io, "pw", bundle);
    defer o.close();
    const got = try vs.import_merge_undoable(o.doc, .update);
    const sum = got.sum;
    try testing.expectEqual(@as(usize, 2), sum.updated);
    try testing.expectEqual(@as(usize, 0), sum.environments);
    try testing.expectEqual(@as(usize, 2), vs.environments.items.len);
    try testing.expectEqual(@as(usize, 3), vs.variables.items.len); // only_here stays
    for (vs.variables.items) |v| {
        if (std.mem.eql(u8, v.key, "host")) {
            try testing.expectEqualStrings("api.prod", v.value);
            try testing.expectEqualStrings(prod, v.scope_id); // the same environment, still bound
        }
    }
    try testing.expect(try vs.undo_edit(&got.undo));
    for (vs.variables.items) |v| {
        if (std.mem.eql(u8, v.key, "host")) try testing.expectEqualStrings("api.changed", v.value);
    }

    const both = try import_bundle(&vs, "pw", bundle, .keep_both);
    try testing.expectEqual(@as(usize, 2), both.environments);
    try testing.expectEqual(@as(usize, 4), vs.environments.items.len);
    var names: usize = 0;
    for (vs.environments.items) |e| {
        if (std.mem.eql(u8, e.name, "Production 2") or std.mem.eql(u8, e.name, "Local 2")) names += 1;
    }
    try testing.expectEqual(@as(usize, 2), names);
}
