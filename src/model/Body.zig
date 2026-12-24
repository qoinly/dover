const KeyValueEntry = @import("KeyValueEntry.zig");

pub const Kind = enum { none, json, form, multipart, raw };

kind: Kind = .none,
raw_text: []const u8 = "",
form_entries: []const KeyValueEntry = &.{},

pub fn kind_label(k: Kind) []const u8 {
    return switch (k) {
        .none => "None",
        .json => "JSON",
        .form => "Form URL Encoded",
        .multipart => "Multipart Form",
        .raw => "Raw",
    };
}
