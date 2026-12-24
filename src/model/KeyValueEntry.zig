// A single row in a params / headers / form-body table.
id: []const u8,
key: []const u8,
value: []const u8,
enabled: bool = true,
// Multipart body only: when true the part is a file upload and `value` is its path.
file: bool = false,
