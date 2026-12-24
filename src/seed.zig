const std = @import("std");
const model = @import("model/root.zig");

// The compiled-in demo workspace. First run writes it as the "personal" workspace,
// and the app falls back to it when the store fails to open.

// Two requests carry full sub-tab data (params/headers/body/auth/script) so the
// request panel has something to render; they're referenced both in the tree and
// by the open tabs.
pub const req_list_posts: model.Request = .{
    .id = "req-list-posts",
    .name = "List Posts",
    .method = .GET,
    .url = "https://{{BASE_URL}}/posts",
    .params = &.{
        .{ .id = "p1", .key = "userId", .value = "1" },
        .{ .id = "p2", .key = "_limit", .value = "10" },
        .{ .id = "p3", .key = "_sort", .value = "id", .enabled = false },
    },
    .headers = &.{
        .{ .id = "h1", .key = "Accept", .value = "application/json" },
    },
    .auth = .{ .kind = .bearer, .bearer_token = "{{TOKEN}}" },
    .script = .{ .post_response = "test(\"status is 200\", function () { expect(res).to.have.status(200); });" },
    .examples = &.{
        .{ .id = "ex-list-200", .name = "200 OK", .status = 200, .status_text = "OK", .is_default = true },
    },
};

pub const req_create_post: model.Request = .{
    .id = "req-create-post",
    .name = "Create Post",
    .method = .POST,
    .url = "https://{{BASE_URL}}/posts",
    .headers = &.{
        .{ .id = "ch1", .key = "Content-Type", .value = "application/json" },
    },
    .body = .{ .kind = .json, .raw_text =
    \\{
    \\  "title": "{{POST_TITLE}}",
    \\  "body": "Hello from Dover",
    \\  "userId": 1
    \\}
    },
    .auth = .{ .kind = .bearer, .bearer_token = "{{TOKEN}}" },
};

// A sample run result for the List Posts demo tab, so the response pane has something
// to show before the first real send.
pub const resp_list_posts: model.ResponseRecord = .{
    .status_code = 200,
    .status_text = "OK",
    .duration_ms = 142,
    .size_bytes = 1024,
    .headers = &.{
        .{ .key = "Content-Type", .value = "application/json; charset=utf-8" },
        .{ .key = "Cache-Control", .value = "max-age=43200" },
        .{ .key = "Vary", .value = "Origin, Accept-Encoding" },
        .{ .key = "Access-Control-Allow-Credentials", .value = "true" },
        .{ .key = "X-Powered-By", .value = "Express" },
        .{ .key = "Server", .value = "cloudflare" },
    },
    .body_text =
    \\[
    \\  {
    \\    "userId": 1,
    \\    "id": 1,
    \\    "title": "sunt aut facere repellat provident",
    \\    "completed": false
    \\  },
    \\  {
    \\    "userId": 1,
    \\    "id": 2,
    \\    "title": "qui est esse",
    \\    "completed": true
    \\  }
    \\]
    ,
    .console = &.{
        .{ .level = .log, .stage = "Post", .timestamp_ms = 43_447_142, .args = &.{"Response received in 142ms"} },
    },
    .tests = &.{
        .{ .name = "status is 200", .passed = true, .stage = "Post" },
    },
};

// Whether `ws` is the demo workspace: it holds the demo collection. Its id is fresh per install.
pub fn is_demo(ws: *const model.Workspace) bool {
    for (ws.collections) |c| if (std.mem.eql(u8, c.id, workspace.collections[0].id)) return true;
    return false;
}

pub const workspace: model.Workspace = .{
    .id = "ws-1",
    .name = "Personal Workspace",
    .collections = &.{
        .{
            .id = "col-jsonplaceholder",
            .name = "JSONPlaceholder API",
            .folders = &.{
                .{
                    .id = "folder-posts",
                    .name = "Posts",
                    .requests = &.{
                        req_list_posts,
                        .{ .id = "req-get-post", .name = "Get Post", .method = .GET, .url = "https://{{BASE_URL}}/posts/:id" },
                        req_create_post,
                        .{ .id = "req-delete-post", .name = "Delete Post", .method = .DELETE, .url = "https://{{BASE_URL}}/posts/:id" },
                    },
                },
                .{
                    .id = "folder-users",
                    .name = "Users",
                    .requests = &.{
                        .{ .id = "req-list-users", .name = "List Users", .method = .GET, .url = "https://{{BASE_URL}}/users" },
                        .{ .id = "req-get-user", .name = "Get User", .method = .GET, .url = "https://{{BASE_URL}}/users/:id" },
                    },
                },
            },
            .requests = &.{
                .{ .id = "req-health", .name = "Health Check", .method = .HEAD, .url = "https://{{BASE_URL}}/" },
            },
        },
    },
};

// Tree nodes open on first render so the demo shows its structure.
pub const initial_expanded = [_][]const u8{ "col-jsonplaceholder", "folder-posts", "req-list-posts" };

const posts_crumbs = [_][]const u8{ "JSONPlaceholder API", "Posts" };

// A few open tabs to exercise the tab bar: an active request, a dirty request, and
// a variable tab. Request tabs point at their seed request for sub-tab data.
pub const tabs = [_]model.Tab{
    .{ .id = "tab-list-posts", .kind = .request, .title = "List Posts", .method = .GET, .url = req_list_posts.url, .crumbs = &posts_crumbs, .request = &req_list_posts, .response = &resp_list_posts },
    .{ .id = "tab-create-post", .kind = .request, .title = "Create Post", .method = .POST, .dirty = true, .url = req_create_post.url, .crumbs = &posts_crumbs, .request = &req_create_post },
    .{ .id = "tab-vars", .kind = .variables, .title = "Variables" },
};
