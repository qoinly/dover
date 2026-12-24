const std = @import("std");
const zigui = @import("zigui");
const model = @import("../../model/root.zig");

// The response body view formats, shared by the meta-bar trigger and its dropdown
// so the label, order, and icon stay in one place.
pub const labels = [_][]const u8{ "JSON", "HTML", "XML", "Markdown", "Text", "Image" };

// Leading glyph per format. Text falls back to the text-align lines, as Lucide has no
// plain "text" glyph.
pub fn icon(label: []const u8) zigui.Icon {
    if (std.mem.eql(u8, label, "JSON")) return .braces;
    if (std.mem.eql(u8, label, "HTML")) return .file_code;
    if (std.mem.eql(u8, label, "XML")) return .code;
    if (std.mem.eql(u8, label, "Markdown")) return .markdown;
    if (std.mem.eql(u8, label, "Image")) return .image;
    return .align_left; // Text
}

// Current format: an explicit override (gRPC's decoded JSON) wins, else derived from Content-Type.
pub fn current(resp: *const model.ResponseRecord) []const u8 {
    if (resp.body_format.len > 0) return resp.body_format;
    for (resp.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.key, "content-type")) {
            if (std.mem.indexOf(u8, h.value, "image/") != null) return "Image";
            if (std.mem.indexOf(u8, h.value, "json") != null) return "JSON";
            if (std.mem.indexOf(u8, h.value, "html") != null) return "HTML";
            if (std.mem.indexOf(u8, h.value, "xml") != null) return "XML";
            return "Text";
        }
    }
    return "Text";
}

// Whether this format has a preview renderer (a pretty/visual view distinct from the raw
// body). Types without one fall back to Raw with the Preview toggle disabled.
pub fn has_preview(label: []const u8) bool {
    return std.mem.eql(u8, label, "JSON") or std.mem.eql(u8, label, "XML") or
        std.mem.eql(u8, label, "HTML") or std.mem.eql(u8, label, "Image");
}
