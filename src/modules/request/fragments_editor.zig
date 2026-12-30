const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const ta = zigui.kit.textarea;
const modal = @import("../../core/widget/modal.zig");
const fonts = @import("../../core/theme/fonts.zig");
const code_editor = @import("../../core/widget/code_editor.zig");
const hl = @import("../../core/widget/highlight.zig");
const fragment_store = @import("../../store/fragment_store.zig");
const net_send = @import("../../net/send.zig");

// A modal editor for a collection's shared GraphQL fragments (`fragments.graphql`). The library is a
// plain file next to the collection; queries reference its `fragment Name on Type {...}` blocks with
// `...Name` and Dover inlines them at send. Loaded on open, written back on close. A phone in
// one pane shows it as a pushed screen (`page`, `as_page`) instead of a modal: leaving that
// screen closes it. Two panes have no page stack on screen, so they keep the modal.

const HINT = "Reusable fragments for this collection. Reference them from any query with ...Name.";

// The editor's buffer starts at the file plus ROOM and doubles toward the store's limit as the
// text grows, so a frame's typing or paste always fits until the limit itself.
const ROOM: usize = 16 << 10;
const TOO_LARGE = std.fmt.comptimePrint(
    "fragments.graphql is over {d} MB; edit it in a text editor.",
    .{fragment_store.MAX_BYTES >> 20},
);
const AT_LIMIT = std.fmt.comptimePrint(
    "Fragments are limited to {d} MB; that edit didn't fit.",
    .{fragment_store.MAX_BYTES >> 20},
);
const MONO = fonts.mono;

pub const State = struct {
    open: bool = false,
    editor: ta.TextAreaState = .{ .buf = .{ .bytes = &.{}, .len = 0 } },
    buf: []u8 = &.{}, // from app.sys.gpa, sized to the text plus room
    limit_shown: bool = false, // the at-the-limit toast is up for the edit that hit it
    hl: hl.Highlighter = .{ .lang = .gql }, // colours the rows in view only
    colors: [hl.ROLES]zigui.Rgba = undefined, // the theme's, set each frame the editor shows
    dir: [1024]u8 = undefined, // the collection directory whose fragments.graphql is being edited
    dir_len: usize = 0,
    as_page: bool = false, // the phone shell sets it each frame: one pane shows the page
};

pub fn open(app: *App) void {
    const rid = net_send.active_rid(app) orelse return;
    // Closing writes the file back, into a folder this version could not read.
    if (!app.store_ok) return app.toast("Fragments can't be edited while the workspace isn't open.", .destructive);
    const dir = app.store.collection_dir(rid) orelse app.store.root;
    const st = &app.fragments_editor;
    const dn = @min(dir.len, st.dir.len);
    @memcpy(st.dir[0..dn], dir[0..dn]);
    st.dir_len = dn;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    // Opened only with the whole file in the buffer: close writes the buffer back, so a cut or
    // unread library would be saved over the real one.
    const src = fragment_store.load_for_edit(app.sys, arena.allocator(), dir) catch |e| {
        const why = if (e == error.TooLarge) TOO_LARGE else "Couldn't read fragments.graphql.";
        app.toast(why, .destructive);
        return;
    };
    const want = @min(fragment_store.MAX_BYTES, src.len + ROOM);
    const buf = app.sys.gpa.realloc(st.buf, want) catch {
        app.toast("Not enough memory to open the fragments.", .destructive);
        return;
    };
    st.buf = buf;
    @memcpy(st.buf[0..src.len], src);
    st.editor.reset(.{ .bytes = st.buf, .len = src.len }); // keeps the last open's line tables
    st.editor.focused = true;
    st.limit_shown = false;
    st.open = true;
    std.debug.assert(st.editor.buf.len == src.len);
    std.debug.assert(st.buf.len <= fragment_store.MAX_BYTES);
}

// Keeps ROOM free past the text, doubling the buffer toward the limit, and says so once when
// an edit didn't fit at the limit. Called each frame the editor shows.
fn keep_room(app: *App) void {
    const st = &app.fragments_editor;
    const len = st.editor.buf.len;
    std.debug.assert(len <= st.buf.len);
    if (st.buf.len - len < ROOM and st.buf.len < fragment_store.MAX_BYTES) {
        const want = @min(fragment_store.MAX_BYTES, @max(st.buf.len *| 2, len + ROOM));
        if (app.sys.gpa.realloc(st.buf, want)) |grown| {
            st.buf = grown;
            st.editor.buf.bytes = grown;
        } else |_| {} // the editor fills sooner and says so below
    }
    if (!st.editor.full) {
        st.limit_shown = false;
    } else if (!st.limit_shown) {
        st.limit_shown = true;
        app.toast(AT_LIMIT, .destructive);
    }
    std.debug.assert(st.editor.buf.bytes.ptr == st.buf.ptr);
}

// Dismiss writes the buffer back: a fragments library edit persists like any file, no Save button.
pub fn close(app: *App) void {
    const st = &app.fragments_editor;
    const text = st.editor.buf.slice();
    if (st.dir_len > 0 and !fragment_store.save(app.sys, st.dir[0..st.dir_len], text)) {
        // Stays open with the text, so it can be saved again or copied out; closing would
        // throw the edits away.
        app.toast("Couldn't save fragments.graphql.", .destructive);
        return;
    }
    st.editor.focused = false;
    st.open = false;
}

fn focus(app: *App) void {
    app.fragments_editor.editor.focused = true;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    const st = &app.fragments_editor;
    if (!st.open or st.as_page) return null;
    keep_room(app);
    const t = f.theme;
    st.colors = code_editor.role_colors(f.theme);
    return modal.centered(f, .{
        .width = 640,
        .height = @min(@as(f32, 520), f.size.height * 0.8),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
        .escape = false, // the editor reads Escape itself (it lets go of a selection first)
    }, &.{
        header(f),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        editor_view(f, app),
    });
}

// The phone's Fragments screen, under its bar: the hint, then the editor filling the rest.
pub fn page(f: *Frame, app: *App) *Node {
    const st = &app.fragments_editor;
    keep_room(app);
    st.colors = code_editor.role_colors(f.theme);
    return zigui.col(.{ .grow = 1, .bg = f.theme.background }, &.{
        zigui.col(.{ .pad = .{ .px = 16 } }, &.{
            zigui.text(HINT, .{ .size = 13, .muted = true }),
        }),
        zigui.col(.{ .height = 1, .bg = f.theme.border }, &.{}),
        editor_view(f, app),
    });
}

fn header(f: *Frame) *Node {
    const t = f.theme;
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, &.{
        zigui.row(.{ .cross = .center, .gap = .{ .px = 9 } }, &.{
            zigui.icon(.braces, .{ .size = 17, .color = t.foreground }),
            zigui.text("Fragments", .{ .size = 16, .weight = .semi_bold }),
            zigui.spacer(),
            zigui.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Close", .on_click = zigui.on(App, close) }),
        }),
        zigui.text(HINT, .{ .size = 12, .muted = true }),
    });
}

fn editor_view(f: *Frame, app: *App) *Node {
    _ = f;
    const st = &app.fragments_editor;
    return zigui.col(.{ .grow = 1, .pad = .{ .px = 10 } }, &.{
        zigui.textarea(&st.editor, .{
            .label = "GraphQL fragments",
            .span_fn = spans_in_view,
            .grow = 1,
            .bordered = false,
            .wrap = app.settings.word_wrap,
            .line_numbers = true,
            .code_edits = true,
            .comments = code_editor.GQL_COMMENTS,
            .font_family = MONO,
            .on_focus = zigui.on(App, focus),
        }),
    });
}

// The textarea's span_fn: colours for the rows in view. Its ctx is the App.
fn spans_in_view(ctx: ?*anyopaque, text: []const u8, from: usize, to: usize) []const ta.TextSpan {
    const app: *App = @ptrCast(@alignCast(ctx orelse return &.{}));
    const st = &app.fragments_editor;
    std.debug.assert(text.ptr == st.editor.buf.bytes.ptr or text.len == 0);
    const spans = st.hl.window(app.sys.gpa, &st.editor.buf, from, to, &st.colors);
    if (st.hl.pending) zigui.animate(); // checkpoints still building: one more frame
    return spans;
}
