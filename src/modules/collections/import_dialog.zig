const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const modal = @import("../../core/widget/modal.zig");
const file_pick = @import("../../core/file_pick.zig");
const importer = @import("import/import.zig");

// The "Import" modal: a drop zone and a native file picker for a collection export. An OS
// file drop or the picker lands a path here; Import then runs import/import.zig, which
// sniffs the source format and persists a new collection.
pub const State = struct {
    open: bool = false,
    file: [512]u8 = undefined, // the dropped/chosen file path
    file_len: usize = 0,
    // The picker's display name (a picked copy's leaf is filesystem-sanitized).
    name_buf: [256]u8 = undefined,
    name_len: usize = 0,
    collections: usize = 1, // a Dover bundle may bring several; the confirm says how many
    // Touch: the confirm alert, and an Import confirmed there waiting for App.tick to run it
    // (the alert reports while the overlay builds, before the body reads the store).
    alert: zigui.cupertino.PullDownState = .{},
    commit: bool = false,

    fn path(self: *const State) []const u8 {
        return self.file[0..self.file_len];
    }
    fn display_name(self: *const State) []const u8 {
        if (self.name_len > 0) return self.name_buf[0..self.name_len];
        return std.fs.path.basename(self.path());
    }
};

const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// Extensions a collection export can arrive as, for the picker filter and to validate a
// dropped file: OpenAPI and Insomnia v5 are YAML, a single Bruno request is .bru. The format
// itself is sniffed from content. Add an extension only together with its parser, or the
// dialog shows "Ready to import" and then fails as unsupported.
const SUPPORTED_EXT = [_][]const u8{ "json", "yaml", "yml", "bru" };

fn ext_ok(file_path: []const u8) bool {
    const dot_ext = std.fs.path.extension(file_path); // ".json" or ""
    if (dot_ext.len < 2) return false;
    for (SUPPORTED_EXT) |e| if (std.ascii.eqlIgnoreCase(dot_ext[1..], e)) return true;
    return false;
}

// Land a dropped (or picked) file: validate the type, then remember it and open the
// dialog on it. An unsupported type is rejected with a toast, not silently accepted.
pub fn receive(app: *App, file_path: []const u8) void {
    if (!ext_ok(file_path)) {
        app.toast("Only .json, .yaml, or .bru files.", .destructive);
        return;
    }
    const s = &app.import_dialog;
    const n = char_floor(file_path, s.file.len);
    @memcpy(s.file[0..n], file_path[0..n]);
    s.file_len = n;
    s.name_len = 0;
    s.collections = if (is_mobile) importer.collections_in(app, file_path) else 1;
    s.alert = .{};
    s.commit = false;
    s.open = true;
}

fn close(app: *App) void {
    app.import_dialog.open = false;
}

// The "Choose File" picker, filtered to the supported collection exports.
fn choose(app: *App) void {
    file_pick.open_once(.{ .title = "Import Collection", .allowed_extensions = &SUPPORTED_EXT, .filter_name = "Collections" }, app, on_pick);
}

fn on_pick(ctx: *anyopaque, path: []const u8, name: []const u8) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    receive(app, path);
    if (!ext_ok(path)) return; // rejected (toasted); keep any earlier file untouched
    // The picker's own name: the on-disk copy's leaf is filesystem-sanitized.
    const s = &app.import_dialog;
    s.name_len = char_floor(name, s.name_buf.len);
    @memcpy(s.name_buf[0..s.name_len], name[0..s.name_len]);
}

pub fn open(app: *App) void {
    app.import_dialog.file_len = 0; // a fresh open from the menu starts empty
    // Touch: straight to the system document picker (no drop target on a phone); the pick
    // lands through receive, which brings up the confirm alert. A cancelled pick shows nothing.
    if (is_mobile) return choose(app);
    app.import_dialog.open = true;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.import_dialog.open) return null;
    if (is_mobile) return confirm_view(f, app);
    const t = f.theme;
    return modal.centered(f, .{
        .width = 600,
        .height = @min(@as(f32, 460), f.size.height * 0.8),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        header(),
        drop_zone(f, app),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        footer(f, app),
    });
}

fn do_import(app: *App) void {
    if (app.import_dialog.file_len > 0) importer.run(app, app.import_dialog.path());
}

fn footer(f: *Frame, app: *App) *Node {
    var right: std.ArrayList(*Node) = .empty;
    right.append(f.arena, zigui.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) })) catch {};
    // Import is only offered once a file is landed (dropped or picked).
    if (app.import_dialog.file_len > 0)
        right.append(f.arena, zigui.button("Import", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, do_import) })) catch {};
    return zigui.row(.{ .height = 56, .cross = .center, .pad = .{ .px = 20 }, .justify = .flex_end, .gap = .{ .px = 8 } }, right.toOwnedSlice(f.arena) catch &.{});
}

fn header() *Node {
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, &.{
        zigui.row(.{ .cross = .center, .justify = .space_between }, &.{
            zigui.text("Import", .{ .size = 16, .weight = .semi_bold }),
            zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Close", .on_click = zigui.on(App, close) }),
        }),
        zigui.text(
            "Import a collection from Postman, Insomnia, Bruno, or an OpenAPI spec.",
            .{ .size = 13, .muted = true },
        ),
    });
}

// Touch: the picked file in the platform's alert, Import leading to it.
fn confirm_view(f: *Frame, app: *App) *Node {
    const s = &app.import_dialog;
    const name = short_name(f, s.display_name());
    const message = if (s.collections > 1)
        std.fmt.allocPrint(f.arena, "{s} adds {d} collections to this workspace.", .{ name, s.collections }) catch "The file adds its collections to this workspace."
    else
        std.fmt.allocPrint(f.arena, "{s} becomes a new collection in this workspace.", .{name}) catch "The file becomes a new collection in this workspace.";
    return zigui.adaptive.alert(f, .{
        .state = &s.alert,
        .title = if (s.collections > 1) "Import collections?" else "Import collection?",
        .message = message,
        .actions = &.{
            .{ .label = "Cancel", .style = .cancel },
            .{ .label = "Import", .preferred = true },
        },
        .on_pick = confirm_picked,
        .on_close = confirm_closed,
        .ctx = app,
    });
}

// A file name has no spaces to wrap at, so a long one would run past the alert's edge: keep
// its start and its extension, the middle elided, as Files shows it.
fn short_name(f: *Frame, name: []const u8) []const u8 {
    const head = 18;
    const tail = 9;
    if (name.len <= head + tail + 3) return name;
    const start = char_floor(name, head);
    const end = char_ceil(name, name.len - tail);
    return std.fmt.allocPrint(f.arena, "{s}...{s}", .{ name[0..start], name[end..] }) catch name;
}

// The largest length up to `max` that ends on a character boundary: a cut inside a UTF-8
// sequence makes text the platform's text system can not draw.
fn char_floor(text: []const u8, max: usize) usize {
    var n = @min(text.len, max);
    while (n > 0 and n < text.len and text[n] & 0xC0 == 0x80) n -= 1;
    return n;
}

// The first character boundary at or after `at`.
fn char_ceil(text: []const u8, at: usize) usize {
    var n = at;
    while (n < text.len and text[n] & 0xC0 == 0x80) n += 1;
    return n;
}

// Import is noted at the tap and runs once the alert is gone, however it goes (its own
// close, or Back closing the dialog while it fades), so a tapped Import is never lost.
fn confirm_picked(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.import_dialog.commit = index == 1;
}

fn confirm_closed(ctx: ?*anyopaque, picked: ?usize) void {
    _ = picked;
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.import_dialog.open = false;
}

// Runs from App.tick, before the body builds on the store: an import confirmed on touch.
pub fn land_import(app: *App) void {
    const s = &app.import_dialog;
    if (!s.commit or s.open) return;
    s.commit = false;
    if (s.file_len > 0) importer.run(app, s.path());
}

test "a shortened name never cuts a character" {
    const name = "API_\u{30b3}\u{30ec}\u{30af}\u{30b7}\u{30e7}\u{30f3}_\u{30a8}\u{30af}\u{30b9}\u{30dd}\u{30fc}\u{30c8}.json";
    const start = char_floor(name, 18);
    const end = char_ceil(name, name.len - 9);
    try std.testing.expect(std.unicode.utf8ValidateSlice(name[0..start]));
    try std.testing.expect(std.unicode.utf8ValidateSlice(name[end..]));
    try std.testing.expectEqual(@as(usize, 2), char_floor("ab", 5));
}

fn drop_zone(f: *Frame, app: *App) *Node {
    const t = f.theme;
    const got = app.import_dialog.path();
    // The dashed drop target fills the body below the header, inset by a margin. Once a
    // file is dropped, it shows the received file (green) instead of the prompt.
    const body: []const *Node = if (got.len > 0) &.{
        zigui.icon(.check, .{ .size = 34, .color = t.primary }),
        zigui.text(std.fs.path.basename(got), .{ .size = 15, .weight = .medium, .truncate = true }),
        zigui.text("Ready to import", .{ .size = 13, .muted = true }),
        zigui.button("Choose a Different File", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, choose) }),
    } else &.{
        zigui.icon(.file_up, .{ .size = 34, .color = t.muted_foreground }),
        zigui.text("Drop a collection file here", .{ .size = 15, .weight = .medium }),
        zigui.text("or click below to browse", .{ .size = 13, .muted = true }),
        zigui.button("Choose File", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, choose) }),
    };
    return zigui.col(.{ .grow = 1, .pad = .{ .px = 20 } }, &.{
        zigui.col(.{
            .grow = 1,
            .cross = .center,
            .justify = .center,
            .gap = .{ .px = 12 },
            .radius = 8,
            .border = if (got.len > 0) t.primary else t.border,
            .border_width = 2,
            .border_dash = .{ 7, 6 },
        }, body),
    });
}
