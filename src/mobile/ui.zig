// Mobile design tokens: the structural scale for touch. The desktop app runs at a 12px
// base tuned for a mouse; on a phone everything scales up for touch. Sizes are in layout points
// (zigui applies the device scale). Colors come from the active zigui.Theme so every
// theme + light/dark works unchanged; only the structural scale lives here.

// Type ramp.
pub const text_title: f32 = 20; // screen / app-bar title
pub const text_body: f32 = 15; // primary content, list-row name
pub const text_secondary: f32 = 13; // subtitles, muted meta
pub const text_label: f32 = 12; // section labels, mono method labels

// Touch sizing (dp-ish points).
pub const touch_min: f32 = 48; // minimum hit size: rows, buttons, tab items
pub const row_h: f32 = 52; // list-row height
pub const fab: f32 = 56; // Android Send FAB diameter
