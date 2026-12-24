// `inherit` takes the auth of the nearest folder or collection above that sets one; at the top
// of the chain it sends nothing, like `none`.
pub const Kind = enum {
    inherit,
    none,
    bearer,
    basic,

    // A credential of its own, rather than none or what is above.
    pub fn sets_own(k: Kind) bool {
        return k == .bearer or k == .basic;
    }
};

kind: Kind = .inherit,
bearer_token: []const u8 = "",
basic_username: []const u8 = "",
basic_password: []const u8 = "",

pub fn kind_label(k: Kind) []const u8 {
    return switch (k) {
        .inherit => "Inherit",
        .none => "No Auth",
        .bearer => "Bearer Token",
        .basic => "Basic Auth",
    };
}

// The auth a request sends: its own, or for `inherit` the first non-inherit entry walking
// `parents` from the innermost (last) to the outermost (first). Nothing set anywhere is `none`.
pub fn resolve(own: @This(), parents: []const @This()) @This() {
    if (own.kind != .inherit) return own;
    var i = parents.len;
    while (i > 0) {
        i -= 1;
        if (parents[i].kind != .inherit) return parents[i];
    }
    return .{ .kind = .none };
}

const std = @import("std");

test "resolve: own wins, else nearest parent, else none" {
    const Auth = @This();
    const col: Auth = .{ .kind = .bearer, .bearer_token = "col" };
    const folder: Auth = .{ .kind = .basic, .basic_username = "u" };
    const pass: Auth = .{};
    const own: Auth = .{ .kind = .bearer, .bearer_token = "own" };
    try std.testing.expectEqualStrings("own", resolve(own, &.{ col, folder }).bearer_token);
    try std.testing.expectEqual(Kind.basic, resolve(.{}, &.{ col, folder }).kind);
    try std.testing.expectEqualStrings("col", resolve(.{}, &.{ col, pass }).bearer_token);
    try std.testing.expectEqual(Kind.none, resolve(.{}, &.{ pass, pass }).kind);
    try std.testing.expectEqual(Kind.none, resolve(.{}, &.{}).kind);
    try std.testing.expectEqual(Kind.none, resolve(.{ .kind = .none }, &.{col}).kind);
}
