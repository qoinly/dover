const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const crud = @import("../collections/crud.zig");

// Collection / folder / name trail above the URL bar. Ancestors are muted and inert; the request
// name is click-to-rename, an inline editor driven by key capture (see crud.begin_inline).
// Every name may give up width (min_width 0) and ends in an ellipsis, so a long one stays on
// the trail's single line instead of wrapping over the URL bar below.
pub fn view(f: *Frame, app: *App, tab: model.Tab) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    for (tab.crumbs, 0..) |c, i| {
        const shown = shown_crumb(tab.crumbs.len, i) orelse continue;
        const name = if (shown == .gap) "..." else shortened(f.arena, c);
        // An ancestor keeps its (already shortened) width: the request's name gives way.
        kids.append(f.arena, zigui.row(.{ .shrink = 0 }, &.{
            zigui.text(name, .{ .size = 12, .muted = true, .truncate = true }),
        })) catch {};
        kids.append(f.arena, zigui.row(.{ .shrink = 0 }, &.{
            zigui.icon(.chevron_right, .{ .size = 12, .color = t.muted_foreground }),
        })) catch {};
    }
    kids.append(f.arena, leaf(f, app, tab)) catch {};
    return zigui.col(.{}, &.{
        zigui.row(.{ .height = 30, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 4 } }, kids.toOwnedSlice(f.arena) catch &.{}),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
    });
}

// A collection or folder name shows this many characters at most, so a long one leaves the
// request's name its room (the row shrinks every name by its share, and a long ancestor would
// take the request's); and the request's name keeps enough width to show how it starts.
const ANCESTOR_CHARS: usize = 28;
const LEAF_MIN: f32 = 48;

// With more than two ancestors the trail shows the first, one "..." for those between, and
// the last: ancestors keep their width, so a deep path would push the request's name out of a
// narrow pane. Null for an ancestor the "..." stands for.
const Shown = enum { name, gap };

fn shown_crumb(count: usize, i: usize) ?Shown {
    std.debug.assert(i < count);
    if (count <= 2) return .name;
    if (i == 0 or i == count - 1) return .name;
    return if (i == 1) .gap else null;
}

test "a deep path shows its first and last ancestor around one gap" {
    try std.testing.expectEqual(@as(?Shown, .name), shown_crumb(1, 0));
    try std.testing.expectEqual(@as(?Shown, .name), shown_crumb(2, 1));
    try std.testing.expectEqual(@as(?Shown, .name), shown_crumb(3, 0));
    try std.testing.expectEqual(@as(?Shown, .gap), shown_crumb(3, 1));
    try std.testing.expectEqual(@as(?Shown, .name), shown_crumb(3, 2));
    try std.testing.expectEqual(@as(?Shown, .gap), shown_crumb(5, 1));
    try std.testing.expectEqual(@as(?Shown, null), shown_crumb(5, 2));
    try std.testing.expectEqual(@as(?Shown, null), shown_crumb(5, 3));
    try std.testing.expectEqual(@as(?Shown, .name), shown_crumb(5, 4));
}

// `name`, or its first characters and the dots zigui's own truncation ends in, when it is
// longer than an ancestor may be.
fn shortened(arena: std.mem.Allocator, name: []const u8) []const u8 {
    std.debug.assert(ANCESTOR_CHARS > 1);
    var chars: usize = 0;
    var i: usize = 0;
    while (i < name.len and chars < ANCESTOR_CHARS) : (chars += 1) {
        i += std.unicode.utf8ByteSequenceLength(name[i]) catch 1;
    }
    if (i >= name.len) return name;
    std.debug.assert(chars == ANCESTOR_CHARS);
    return std.fmt.allocPrint(arena, "{s}...", .{name[0..i]}) catch name;
}

test "an ancestor's name is cut at whole characters only when it is longer than it may be" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Posts", shortened(a, "Posts"));
    const exact = "abcdefghijklmnopqrstuvwxyz12";
    try std.testing.expectEqual(ANCESTOR_CHARS, exact.len);
    try std.testing.expectEqualStrings(exact, shortened(a, exact));
    try std.testing.expectEqualStrings(exact ++ "...", shortened(a, exact ++ "3"));
    // Three bytes a character: the cut falls between characters, never inside one.
    const cjk = "\u{65e5}\u{672c}\u{8a9e}\u{65e5}\u{672c}\u{8a9e}\u{65e5}\u{672c}\u{8a9e}\u{65e5}" ++
        "\u{672c}\u{8a9e}\u{65e5}\u{672c}\u{8a9e}\u{65e5}\u{672c}\u{8a9e}\u{65e5}\u{672c}" ++
        "\u{8a9e}\u{65e5}\u{672c}\u{8a9e}\u{65e5}\u{672c}\u{8a9e}\u{65e5}\u{672c}\u{8a9e}";
    const cut = shortened(a, cjk);
    try std.testing.expectEqual(ANCESTOR_CHARS * 3 + 3, cut.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}

const Ctx = struct { app: *App, id: []const u8, name: []const u8 };

// A draft stays a muted "Untitled Request" (named at Save); a saved request is
// click-to-rename: idle text with a hover affordance, swapping to an editable box.
fn leaf(f: *Frame, app: *App, tab: model.Tab) *Node {
    const t = f.theme;
    if (tab.draft) return zigui.row(.{ .min_width = LEAF_MIN }, &.{
        zigui.text("Untitled Request", .{ .size = 12, .muted = true, .truncate = true }),
    });

    if (app.crud.inline_open and std.mem.eql(u8, app.crud.target_id(), tab.id)) {
        return zigui.row(.{
            .height = 24,
            .width = 260,
            .cross = .center,
            .pad = .{ .px = 4 },
            .radius = 4,
            .bg = t.background,
            .border = t.primary,
            .on_click = zigui.on(App, keep_editing), // eat the click so the root-blur doesn't commit
        }, &.{
            // The text_input measures to width 0, so it needs a growing wrapper to get a width (an
            // unwidthed field never draws its editor). Same shape as the URL bar's field.
            zigui.col(.{ .grow = 1 }, &.{
                zigui.text_input(&app.crud.name_field, .{ .id = crud.RENAME_INLINE_ID, .focused = true, .frameless = true, .size = .sm }),
            }),
        });
    }

    const c = f.arena.create(Ctx) catch unreachable;
    c.* = .{ .app = app, .id = tab.id, .name = tab.title };
    return zigui.row(.{
        .height = 22,
        .min_width = LEAF_MIN,
        .cross = .center,
        .radius = 4,
        .pad = .{ .px = 4 },
        .hover_bg = zigui.mix(t.background, t.muted, 0.5),
        .on_click = start_edit,
        .click_ctx = c,
    }, &.{
        zigui.text(tab.title, .{ .size = 12, .weight = .medium, .color = t.foreground, .truncate = true }),
    });
}

fn start_edit(ctx: ?*anyopaque) void {
    const c: *Ctx = @ptrCast(@alignCast(ctx.?));
    crud.begin_inline(c.app, c.id, c.name);
}

fn keep_editing(app: *App) void {
    _ = app; // the box's own hitbox eats the click so it keeps editing
}
