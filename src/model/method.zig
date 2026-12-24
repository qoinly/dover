pub const Method = enum {
    GET,
    POST,
    PUT,
    PATCH,
    DELETE,
    HEAD,
    OPTIONS,

    pub fn label(self: Method) []const u8 {
        return @tagName(self);
    }
};
