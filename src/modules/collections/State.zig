const std = @import("std");

// Which tree nodes are expanded, and which row is selected. The store rebuilds the tree
// (and its id strings) on every reload, so this state owns copies of the ids in fixed
// buffers; slices into the tree would dangle after a mutation. Ids are a prefix plus 22
// chars, so no allocator is needed.
const MAX_EXPANDED = 128;
const MAX_ID = 64;

const IdBuf = struct {
    bytes: [MAX_ID]u8 = undefined,
    len: u8 = 0,

    fn set(self: *IdBuf, id: []const u8) void {
        const n: u8 = @intCast(@min(id.len, MAX_ID));
        @memcpy(self.bytes[0..n], id[0..n]);
        self.len = n;
    }
    fn eql(self: *const IdBuf, id: []const u8) bool {
        return std.mem.eql(u8, self.bytes[0..self.len], id);
    }
    fn slice(self: *const IdBuf) []const u8 {
        return self.bytes[0..self.len];
    }
};

expanded: [MAX_EXPANDED]IdBuf = undefined,
expanded_len: usize = 0,
selected: IdBuf = .{},
// The active tab's request id the last time selection was synced to it ("" = a non-request tab was
// active). Lets sync_active fire only when the active tab actually changes, so a sidebar click (which
// doesn't change the active tab) still sets its own selection without being immediately overwritten.
synced: IdBuf = .{},
// A collection a create wants shown: the phone's collection browser (cards, not this tree's
// expansion) opens that card once and clears it.
reveal: IdBuf = .{},

pub fn is_expanded(self: *const @This(), id: []const u8) bool {
    for (self.expanded[0..self.expanded_len]) |*e| {
        if (e.eql(id)) return true;
    }
    return false;
}

pub fn toggle(self: *@This(), id: []const u8) void {
    for (self.expanded[0..self.expanded_len], 0..) |*e, i| {
        if (e.eql(id)) {
            self.expanded[i] = self.expanded[self.expanded_len - 1];
            self.expanded_len -= 1;
            return;
        }
    }
    if (self.expanded_len < MAX_EXPANDED) {
        self.expanded[self.expanded_len].set(id);
        self.expanded_len += 1;
    }
}

pub fn expand(self: *@This(), id: []const u8) void {
    if (!self.is_expanded(id)) self.toggle(id);
}

pub fn is_selected(self: *const @This(), id: []const u8) bool {
    return self.selected.eql(id);
}

pub fn select(self: *@This(), id: []const u8) void {
    self.selected.set(id);
}

// Follow the active tab: highlight its request (id) or, for a non-request tab (an addon's or
// Variables, passed as ""), nothing. Only acts when the active tab changed since the last call, so
// selecting a folder for a CRUD action (which leaves the active tab as-is) isn't clobbered.
pub fn sync_active(self: *@This(), active_id: []const u8) void {
    if (self.synced.eql(active_id)) return;
    self.synced.set(active_id);
    if (active_id.len > 0) self.selected.set(active_id) else self.selected.len = 0;
}

pub fn selected_id(self: *const @This()) []const u8 {
    return self.selected.slice();
}

pub fn reveal_card(self: *@This(), collection_id: []const u8) void {
    self.reveal.set(collection_id);
}

// The collection a create asked to show, once; "" when none.
pub fn take_reveal(self: *@This()) []const u8 {
    defer self.reveal.len = 0;
    return self.reveal.slice();
}
