// A named instance of a collection or folder scope's variables. Bound to one or
// more environments: the variant contributes only when the active environment is
// in `environment_ids` (a prod-bound variant cannot ride a local environment), and
// a variant must keep at least one environment. A scope with no matching variant
// falls back to its defaults (the variant_id = "" rows).
const Scope = @import("scope.zig").Scope;

id: []const u8,
scope_type: Scope,
scope_id: []const u8,
name: []const u8,
sort_order: u32 = 0,
environment_ids: []const []const u8 = &.{},
