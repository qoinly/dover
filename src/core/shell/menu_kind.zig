// Which floating menu is open (one at a time). Context menus carry their target.
pub const SidebarKind = enum { collection, folder, request, example };

// A sidebar context-menu target: which row (kind + id) the menu was opened on.
// Which of a row's actions a menu shows: all of them (its long press), or a phone screen's bar
// split of a collection or folder: + (add into it) and "..." (act on it).
pub const SidebarPart = enum { all, add, actions };
pub const Sidebar = struct { kind: SidebarKind, id: []const u8, part: SidebarPart = .all };

pub const OpenMenu = union(enum) {
    none,
    workspace,
    env,
    sync, // the titlebar sync-method chip
    branches, // the branch picker, from the chip's branch half
    method, // URL-bar HTTP method
    req_body, // request body-type
    req_auth, // auth-type
    resp_body, // response body-type
    resp_actions, // the response ... actions menu
    resp_pick: usize, // touch: what to do with the response value at this byte offset
    resp_pick_unit: usize, // touch: the watches the value at this byte offset can be the unit of
    resp_header: usize, // touch: what to do with the response header at this index
    watch_pop, // the bar's Watch chip: its popover of watched values (desktop)
    resp_sections, // the response tabs a narrow bar put under "More"
    last_response, // iOS: the held last-response button's menu (open, its checks, copy)
    code_lang, // the code-snippet modal's language picker
    collections_add, // the COLLECTIONS "+" add menu
    vars_variant, // the Variables panel variant switcher
    scope_auth, // a collection's or folder's auth type, in its settings tab
    settings_theme, // the Settings theme picker (renders above the settings modal)
    poll_interval, // the Settings idle poll-interval picker (above the settings modal)
    gql_transport, // the GraphQL subscription transport picker (in the Query tab)
    sidebar: Sidebar,
    tab: usize, // tab index the context menu was opened on
    tabs, // the all-tabs overflow popover (jump to any open tab)
    assert_op: usize, // the Assert tab's operator picker, for the given row index
    grpc_call, // the gRPC service+method picker (in the URL bar)
};
