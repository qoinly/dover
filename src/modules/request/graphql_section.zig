// The GraphQL pane's sub-tabs (App.graphql_section). The Query tab stacks the query editor over the
// variables editor (GraphiQL-style); Headers/Auth/Scripts carry the HTTP request details.
pub const GraphQLSection = enum {
    query,
    docs,
    files,
    headers,
    auth,
    scripts,

    pub fn label(self: GraphQLSection) []const u8 {
        return switch (self) {
            .query => "Query",
            .docs => "Docs",
            .files => "Files",
            .headers => "Headers",
            .auth => "Auth",
            .scripts => "Scripts",
        };
    }
};
