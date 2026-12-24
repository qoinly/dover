// A phone's system save picker takes one save at a time and answers the last one asked: a second
// save started while one waits would be dropped, and its outcome read by the wrong saver. Every
// saver that hands bytes to the picker (a collection or workspace export, a run report, an
// environment's .dvex, a response image) asks here first, and starts only when none waits.

const exporter = @import("../modules/collections/export/export.zig");

// Whether any saver's outcome is still pending. `app` is the App, or anything with its fields.
pub fn busy(app: anytype) bool {
    return exporter.saving() or
        app.runner.export_pending or
        app.dvex_dialog.saving or
        app.share_image.saving;
}

// What a refused save says: the one already waiting goes on.
pub const BUSY_TEXT = "Finish the other save first, then try again.";

const std = @import("std");

test "any one saver waiting holds every other" {
    const Fake = struct {
        runner: struct { export_pending: bool = false } = .{},
        dvex_dialog: struct { saving: bool = false } = .{},
        share_image: struct { saving: bool = false } = .{},
    };
    var app: Fake = .{};
    try std.testing.expect(!busy(&app));
    app.runner.export_pending = true;
    try std.testing.expect(busy(&app));
    app = .{ .dvex_dialog = .{ .saving = true } };
    try std.testing.expect(busy(&app));
    app = .{ .share_image = .{ .saving = true } };
    try std.testing.expect(busy(&app));
    app = .{};
    exporter.set_saving_for_test(true);
    defer exporter.set_saving_for_test(false);
    try std.testing.expect(busy(&app));
}
