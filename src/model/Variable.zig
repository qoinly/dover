// One variable row: a `{{key}}` reference and its value. The single storage shape
// for every level, tagged by (scope_type, scope_id) and optionally a variant.
// `variant_id` empty means the scope's always-on defaults. `secret` only masks the
// value in the UI; the whole store is encrypted at rest, so there is no separate
// per-value cipher.
const Scope = @import("scope.zig").Scope;

id: []const u8,
scope_type: Scope,
scope_id: []const u8 = "", // "" for the workspace scope (one per store)
variant_id: []const u8 = "", // "" = scope defaults
key: []const u8,
value: []const u8,
enabled: bool = true,
secret: bool = false,
sort_order: u32 = 0,
