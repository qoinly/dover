// The response pane's sub-tabs (one active at a time, App.response_section).
pub const ResponseSection = enum {
    body,
    headers,
    cookies,
    console,
    tests,

    pub fn label(self: ResponseSection) []const u8 {
        return switch (self) {
            .body => "Body",
            .headers => "Headers",
            .cookies => "Cookies",
            .console => "Console",
            .tests => "Tests",
        };
    }
};

// Body view mode: pretty Preview vs Raw.
pub const ResponseView = enum { preview, raw };
