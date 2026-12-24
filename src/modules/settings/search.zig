const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const model = @import("../../model/root.zig");
const c = @import("common.zig");

// Search settings: the command palette searches live over the current workspace, so unlike a
// database-backed index there is nothing to rebuild. The card reports what is in scope.
const Counts = struct { collections: usize = 0, folders: usize = 0, requests: usize = 0 };

fn walk_folder(fld: model.Folder, cts: *Counts) void {
    cts.folders += 1;
    cts.requests += fld.requests.len;
    for (fld.folders) |sub| walk_folder(sub, cts);
}

fn tally(app: *App) Counts {
    var cts = Counts{};
    for (app.store.workspace.collections) |col| {
        cts.collections += 1;
        cts.requests += col.requests.len;
        for (col.folders) |fld| walk_folder(fld, &cts);
    }
    return cts;
}

pub fn view(f: *Frame, app: *App) *Node {
    const cts = tally(app);
    return zigui.col(.{ .pad = .{ .px = 24 }, .gap = .{ .px = 16 } }, &.{
        c.section_head("Search", "The command palette (Cmd K) searches live over the current workspace, so results stay current with no index to rebuild."),
        stats_card(f, cts),
        zigui.text("Covers collections, folders, requests, and environments.", .{ .size = 12, .muted = true }),
    });
}

fn stats_card(f: *Frame, cts: Counts) *Node {
    const t = f.theme;
    return zigui.row(.{ .border = t.border, .border_width = 1, .radius = 8, .pad = .{ .px = 16 } }, &.{
        stat(f, "Collections", cts.collections),
        stat(f, "Folders", cts.folders),
        stat(f, "Requests", cts.requests),
    });
}

fn stat(f: *Frame, label: []const u8, n: usize) *Node {
    return zigui.col(.{ .grow = 1, .gap = .{ .px = 2 } }, &.{
        zigui.text(std.fmt.allocPrint(f.arena, "{d}", .{n}) catch "0", .{ .size = 18, .weight = .semi_bold }),
        zigui.text(label, .{ .size = 12, .muted = true }),
    });
}
