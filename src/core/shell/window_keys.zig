const zigui = @import("zigui");

// Window controls by keyboard, mirroring the caption buttons: the primary modifier + M
// minimizes, primary + H hides (the app on macOS, a minimize elsewhere). Runs every frame
// regardless of overlays, so the window always responds.
pub fn shortcut() void {
    for (zigui.key_presses()) |ev| {
        if (!ev.mods.cmd or ev.code != .char) continue;
        switch (ev.ch) {
            'm', 'M' => zigui.minimize(),
            'h', 'H' => zigui.hide(),
            else => {},
        }
    }
}
