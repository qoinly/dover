const zigui = @import("zigui");

// Settings dialog state (leaf: no panel imports, so panels + the shell can both
// reference it without a cycle). Lives on App as `settings`.
pub const Section = enum {
    appearance,
    network,
    performance,
    scripts,
    shortcuts,
    search,
    files,
    // The add-on's own section (addon.settings_section), listed only when it has one.
    addon,
    about,
};

pub const State = struct {
    open: bool = false,
    section: Section = .appearance,
    theme_rect: [4]f32 = .{ 0, 0, 0, 0 }, // theme-picker trigger anchor
    poll_rect: [4]f32 = .{ 0, 0, 0, 0 }, // poll-interval picker trigger anchor
    word_wrap: bool = true,
    json_comments: bool = true,
    // Footer CPU meter mode: true = normalized across all cores (btop/htop), false = per-core (top).
    cpu_normalized: bool = true,
    // Network defaults applied to outgoing requests.
    follow_redirects: bool = true,
    max_redirects: u32 = 5,
    request_timeout_ms: u32 = 30000, // 0 disables the timeout
    ssl_verify: bool = true,
    send_cookies: bool = true,
    keep_responses: bool = true,
    // Watch Value: watched response values recorded on each send (off: none recorded or shown).
    watch_values: bool = true,
    // Scripts (dover.* pre/post JavaScript).
    scripts_enabled: bool = true,
    scripts_timeout_ms: u32 = 5000, // per-stage cap; mapped to the engine's instruction budget
    scripts_halt_on_error: bool = false,
    // Wide-layout pane state (the two-pane list-detail): list pane width, request/response
    // split percentage, and each pane's collapsed state.
    pane_list_w: u32 = 360,
    pane_editor_pct: u32 = 50,
    pane_list_open: bool = true,
    pane_editor_open: bool = true,
    pane_response_open: bool = true,
    // The third-party work whose license text is shown under About.
    license_open: ?usize = null,
    scroll: zigui.ScrollState = .{},
};
