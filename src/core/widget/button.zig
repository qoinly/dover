const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");

const is_touch = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// One button call for a screen both builds draw: the desktop's own button, or on a phone the
// platform's capsule (iOS 26, Material 3), its look from the desktop variant. A glyph-only
// button stays a glyph button on a phone too: the capsule carries words.
pub fn button(label: []const u8, o: zigui.ButtonOpts) *zigui.Node {
    if (comptime !is_touch) return zigui.button(label, o);
    if (label.len == 0) return zigui.button(label, o);
    std.debug.assert(o.icon == null or label.len > 0);
    const style: zigui.adaptive.ButtonStyle = switch (o.variant) {
        .default => .prominent,
        .secondary, .outline => .gray,
        .ghost, .link => .plain,
        .destructive => .destructive,
    };
    return zigui.adaptive.button(.{
        .label = label,
        .style = style,
        .size = if (o.size == .lg) .large else .regular,
        .fill = o.fill,
        .disabled = o.disabled or o.loading,
        .on_click = o.on_click,
        .ctx = o.ctx,
    });
}
