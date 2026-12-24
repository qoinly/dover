// The level a variable or variant attaches to. `workspace` holds globals that
// apply under every environment (scope_id is empty, one per store); `environment`
// holds a named environment's own variables (scope_id = the environment id);
// `collection` and `folder` are keyed by the entity id and can carry
// environment-bound variants. Resolution layers them workspace, environment,
// collection, folder; last wins.
pub const Scope = enum { workspace, environment, collection, folder };
