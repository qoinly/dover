const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;

// Shared centered-modal recipe for surfaces `zigui.dialog` can't hold (arbitrary
// children): a full-window scrim that dismisses on click, with a centered card
// whose own click is absorbed so it doesn't dismiss. The overlay region already
// renders into full window bounds, so grow=1 fills and centers correctly.
pub const Opts = struct {
    width: f32,
    height: ?f32 = null,
    on_dismiss: ?zigui.ClickFn = null,
    ctx: ?*anyopaque = null,
    // What a screen reader calls the dialog. Without one it is still a dialog, and still the
    // only thing that can be reached while it is up.
    title: []const u8 = "",
    // Escape closes the dialog as a press outside it does (on_dismiss). A dialog that reads
    // Escape itself says no.
    escape: bool = true,
    // A press outside leaves the card up: only Escape and its own buttons use on_dismiss.
    sticky: bool = false,
    // For a small card with no footer: it hardly shows on a dark theme without one.
    border: bool = false,
};

// Set by the overlay before it builds the frame's dialog: whether Escape is the dialog's to
// take (not while a menu is open over it or a shortcut is being recorded).
pub var escape_free: bool = true;
// Whether a dialog took this frame's Escape, for the overlay to mark the key as spent.
pub var escape_took: bool = false;
// Where this frame's dialog card ends, from the window's top, for the hud to float its corner
// pill under it rather than over its buttons (the overlay builds before the hud). Null when no
// dialog of known height is up: a dialog that sizes to its content keeps the pill in its corner.
pub var card_bottom: ?f32 = null;

// The frame's dialog, if Escape may close it: what the reader of a focused field's keys
// calls when that field reports Escape (a field hands its Escape over instead of the key
// arriving here, and reading a field's key takes it, so only its one reader may).
const Top = struct { dismiss: zigui.ClickFn, ctx: ?*anyopaque };
var top: ?Top = null;

// A new frame: no dialog is built yet.
pub fn begin(free: bool) void {
    escape_free = free;
    escape_took = false;
    card_bottom = null;
    top = null;
}

// Close the frame's dialog for an Escape its focused field reported. False when there is
// none to close, so the caller handles the key itself.
pub fn dismiss_top() bool {
    const t = top orelse return false;
    top = null;
    escape_took = true;
    t.dismiss(t.ctx);
    zigui.request_redraw_after(0); // the closed dialog was built this frame: draw one without it
    return true;
}

fn escape_pressed() bool {
    for (zigui.key_presses()) |ev| if (ev.code == .escape) return true;
    return false;
}

// Clicking inside the card must not fall through to the scrim's dismiss. The
// hit-test walks newest-first, so this inner handler wins over the outer scrim.
fn absorb(_: ?*anyopaque) void {}

pub fn centered(f: *Frame, opts: Opts, card_children: []const *Node) *Node {
    const t = f.theme;
    if (opts.height) |h| card_bottom = (f.size.height + h) / 2;
    if (opts.escape and escape_free and !escape_took) if (opts.on_dismiss) |dismiss| {
        top = .{ .dismiss = dismiss, .ctx = opts.ctx };
        if (escape_pressed()) _ = dismiss_top();
    };
    // No border on a card with a footer: zigui has no child clip, so the footer's own bg would
    // cover it at the rounded corners. On a narrow screen the width shrinks to a 16px gutter.
    const w = @min(opts.width, f.size.width - 32);
    const card = zigui.col(.{
        .width = w,
        .height = opts.height,
        .bg = t.popover,
        .radius = 12, // rounded-xl
        .border = if (opts.border) t.border else null,
        .on_click = absorb,
        .click_ctx = opts.ctx,
    }, card_children);
    return zigui.col(.{
        .grow = 1,
        .cross = .center,
        .justify = .center,
        .bg = zigui.Rgba.init(0, 0, 0, 0.10), // bg-black/10; the backdrop-blur adds the rest of the separation
        .on_click = if (opts.sticky) absorb else opts.on_dismiss,
        .click_ctx = opts.ctx,
    }, &.{
        // Lifts the card into the modal top layer, so it draws crisp over the frosted body
        // rather than behind deeply nested body nodes.
        zigui.modal_backdrop(),
        dialog(f, opts, card),
    });
}

// The card as a dialog to a screen reader and to scripts: while it is up, what lies behind it
// is neither read nor pressed, as it is not to a pointer. On a box of its own, which takes no
// click: on the scrim or the card it would make "activate" mean their click.
fn dialog(f: *Frame, opts: Opts, card: *Node) *Node {
    const sem = f.arena.create(zigui.Semantics) catch return card;
    sem.* = .{
        .role = .dialog,
        .label = opts.title,
        .fallback = "Dialog",
        .merge = false,
        .flags = .{ .modal = true },
        .actions = .{ .dismiss = opts.on_dismiss, .ctx = opts.ctx },
    };
    return zigui.col(.{ .semantics = sem }, &.{card});
}
