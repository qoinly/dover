// The request panel's sub-tab sections. One active at a time (App.request_section).
pub const Section = enum {
    params,
    headers,
    body,
    auth,
    scripts,

    pub fn label(self: Section) []const u8 {
        return switch (self) {
            .params => "Params",
            .headers => "Headers",
            .body => "Body",
            .auth => "Auth",
            .scripts => "Scripts",
        };
    }
};
