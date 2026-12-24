// A named, colored environment, selectable as the active one from the top bar.
// Metadata only: its variables are `Variable` rows with scope_type = .environment
// and scope_id = this id. Environments live only in the encrypted, local-only
// variable store, so they never enter the git tree.
id: []const u8,
name: []const u8,
// A semantic color KEY (e.g. "green"), not a hex, so it is independent of the app
// theme; resolved to a fixed mid-tone at render (see modules/environments/color.zig).
color: []const u8 = "",
