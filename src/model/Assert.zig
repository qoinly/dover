// A single declarative assertion row: resolve `expr` against the response and compare with
// `op`/`value`. Evaluated natively (no JS engine); results render in the Tests tab like scripted
// tests. See net/assert_eval.zig for the expr grammar and operator set.
id: []const u8,
expr: []const u8, // "res.status", "res.body.user.id", "res.headers.Content-Type"
op: []const u8, // "eq" | "neq" | "gt" | "contains" | "isNotEmpty" | ...
value: []const u8 = "", // expected value as text; the evaluator coerces per op/target type
enabled: bool = true,
