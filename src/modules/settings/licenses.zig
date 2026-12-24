const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const browser = @import("../response/browser.zig");
const c = @import("common.zig");
const build_options = @import("build_options");
const addon = @import("addon");

// Dover's own license and the works it includes, shown under Settings > About on desktop
// and mobile. THIRD_PARTY_NOTICES.md lists the same works. The texts are embedded here,
// once, so a store build that ships no loose files still carries them.
const repo_url = "https://github.com/qoinly/dover";
// The source of the running version: its tag, or the repo itself for a dev (-suffix) build,
// which has no tag.
pub const source_url = if (std.mem.indexOfScalar(u8, build_options.version, '-') == null)
    repo_url ++ "/tree/v" ++ build_options.version
else
    repo_url;
pub const app_license_name = "GNU Affero General Public License v3.0";
pub const no_warranty = "Dover is free software: you can share and change it under the GNU AGPL-3.0. " ++
    "It comes with no warranty; see the license for details.";

pub const Work = struct {
    name: []const u8,
    copyright: []const u8,
    license: []const u8,
    text: []const u8,
    // `text` is zlib-compressed, inflated the first time it is shown (a long notice).
    deflated: bool = false,
};

// Dover itself, under the AGPL; its full text opens from the Dover row.
pub const app = Work{
    .name = "Dover",
    .copyright = "© 2026 Qoinly",
    .license = "AGPL-3.0",
    .text = @embedFile("license_agpl"),
};
// The license_open index that stands for Dover's own license.
pub const app_index = works.len;

pub const works = own_works ++ addon_works;

const own_works = [_]Work{
    .{ .name = "Inter", .copyright = "© 2016 The Inter Project Authors", .license = "OFL-1.1", .text = @embedFile("license_inter") },
    .{ .name = "Geist Mono", .copyright = "© 2024 The Geist Project Authors", .license = "OFL-1.1", .text = @embedFile("license_geist_mono") },
    .{ .name = "Zig standard library", .copyright = "© Zig contributors", .license = "MIT", .text = @embedFile("license_zig") },
    .{ .name = "zigui", .copyright = "© 2026 Qoinly", .license = "MIT", .text = @embedFile("license_zigui") },
    .{ .name = "Lucide", .copyright = "© Lucide Icons and Contributors, Cole Bemis", .license = "ISC", .text = @embedFile("license_lucide") },
    .{ .name = "talas", .copyright = "© 2026 Qoinly", .license = "MIT", .text = @embedFile("license_talas") },
    .{ .name = "Tokyo Night", .copyright = "folke/tokyonight.nvim", .license = "Apache-2.0", .text = @embedFile("license_tokyonight") },
    .{ .name = "Rosé Pine", .copyright = "© 2023 Rosé Pine", .license = "MIT", .text = @embedFile("license_rose_pine") },
    .{ .name = "Catppuccin", .copyright = "© 2021 Catppuccin", .license = "MIT", .text = @embedFile("license_catppuccin") },
    .{ .name = "Dracula", .copyright = "© 2023 Dracula Theme", .license = "MIT", .text = @embedFile("license_dracula") },
    .{ .name = "One Dark Pro", .copyright = "© 2013-2022 Binaryify", .license = "MIT", .text = @embedFile("license_one_dark_pro") },
    .{ .name = "GitHub VS Code Theme", .copyright = "© 2020 Primer", .license = "MIT", .text = @embedFile("license_github_theme") },
};

// Works an add-on builds in (its own libraries), listed after Dover's: `addon.licenses`, each with
// the fields of Work, `deflated` optional.
const addon_count = if (@hasDecl(addon, "licenses")) addon.licenses.len else 0;
const addon_works: [addon_count]Work = blk: {
    var out: [addon_count]Work = undefined;
    if (addon_count > 0) for (addon.licenses, 0..) |e, i| {
        const deflated = @hasField(@TypeOf(e), "deflated") and e.deflated;
        out[i] = .{
            .name = e.name,
            .copyright = e.copyright,
            .license = e.license,
            .text = e.text,
            .deflated = deflated,
        };
    };
    break :blk out;
};

const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

pub fn open_source(a: *App) void {
    if (is_mobile) zigui.napi.links.open_url(source_url) else browser.open_url(a.sys, source_url);
}

fn work_at(index: usize) Work {
    std.debug.assert(index <= app_index);
    return if (index == app_index) app else works[index];
}

const Pick = struct { app: *App, index: usize };

// Show one work's license text, or hide it when it is the one shown.
pub fn toggle(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(p.index <= app_index);
    const s = &p.app.settings;
    s.license_open = if (s.license_open == p.index) null else p.index;
}

pub fn pick(f: *Frame, a: *App, index: usize) ?*anyopaque {
    const p = f.arena.create(Pick) catch return null;
    p.* = .{ .app = a, .index = index };
    return p;
}

// Each text's paragraphs, joined on first open and kept, so an open text is not re-joined
// every frame. They live as long as the app.
var flowed: [app_index + 1]?[]const []const u8 = @splat(null);
var flowed_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn flowed_paragraphs(index: usize) []const []const u8 {
    if (flowed[index]) |p| return p;
    // A failed allocation shows nothing and is not kept, so the next open retries.
    const w = work_at(index);
    const a = flowed_arena.allocator();
    const text = if (w.deflated) inflate(a, w.text) catch return &.{} else w.text;
    const p = paragraphs(a, text) catch return &.{};
    flowed[index] = p;
    return p;
}

// A compressed text, inflated once into the arena that keeps its paragraphs.
fn inflate(a: std.mem.Allocator, z: []const u8) ![]const u8 {
    std.debug.assert(z.len > 0);
    var in: std.Io.Reader = .fixed(z);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var d: std.compress.flate.Decompress = .init(&in, .zlib, &window);
    const text = try d.reader.allocRemaining(a, .limited(4 << 20));
    std.debug.assert(text.len <= 4 << 20);
    return text;
}

// A license text as paragraphs, each on one line, so it wraps to the width it is shown at
// instead of the file's fixed columns. Rule lines are dropped, and a short capitalized
// heading ("PREAMBLE") and a copyright line each stay apart from the text around them.
pub fn paragraphs(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var para: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or is_rule(line)) {
            if (para.items.len > 0) try out.append(a, try para.toOwnedSlice(a));
            continue;
        }
        if (is_copyright(line)) {
            if (para.items.len > 0) try out.append(a, try para.toOwnedSlice(a));
            try out.append(a, line);
            continue;
        }
        if (para.items.len == 0 and is_heading(line)) {
            try out.append(a, line);
            continue;
        }
        if (para.items.len > 0) try para.append(a, ' ');
        try para.appendSlice(a, line);
    }
    if (para.items.len > 0) try out.append(a, para.items);
    return out.items;
}

fn is_rule(line: []const u8) bool {
    if (line.len < 3) return false;
    for (line) |ch| if (ch != '-' and ch != '=' and ch != '_') return false;
    return true;
}

// "Copyright (c) 2016 ...", "Copyright 2024 ...", "Copyright [yyyy] ...", but not a sentence
// that wraps onto a line starting "Copyright Holder(s)".
fn is_copyright(line: []const u8) bool {
    const word = "Copyright ";
    if (!std.mem.startsWith(u8, line, word) or line.len == word.len) return false;
    const next = line[word.len];
    return next == '(' or next == '[' or next == '<' or std.ascii.isDigit(next);
}

fn is_heading(line: []const u8) bool {
    if (line.len > 40) return false;
    var upper = false;
    for (line) |ch| {
        if (std.ascii.isLower(ch) or ch == '.') return false;
        if (std.ascii.isUpper(ch)) upper = true;
    }
    return upper;
}

// The license text block: its paragraphs on a tinted panel.
pub fn text_block(f: *Frame, index: usize, pad: f32, size: f32) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    for (flowed_paragraphs(index)) |p| {
        const head = is_heading(p);
        kids.append(f.arena, zigui.text(p, .{
            .size = size,
            .weight = if (head) .semi_bold else .normal,
            .color = if (head) t.foreground else t.muted_foreground,
        })) catch {};
    }
    return zigui.col(.{
        .pad = .{ .px = pad },
        .gap = .{ .px = 10 },
        .bg = zigui.mix(t.background, t.muted, 0.35),
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

// The desktop Licenses block under the About facts.
pub fn view(f: *Frame, a: *App) *Node {
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    for (works, 0..) |w, i| rows.append(f.arena, work_row(f, a, w, i)) catch {};
    return zigui.col(.{ .gap = .{ .px = 12 } }, &.{
        c.section_head("Licenses", "Dover is free software under the " ++ app_license_name ++ ". Each work it includes keeps its own license."),
        app_card(f, a),
        zigui.col(.{ .radius = 8, .border = t.border, .clip = true }, rows.toOwnedSlice(f.arena) catch &.{}),
    });
}

// Dover's own row, its no-warranty line and the source link, then its license text when open.
fn app_card(f: *Frame, a: *App) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, work_head(f, a, app, app_index)) catch {};
    kids.append(f.arena, c.divider(t)) catch {};
    kids.append(f.arena, zigui.row(.{ .cross = .center, .justify = .space_between, .gap = .{ .px = 12 }, .pad = .{ .px = 12 } }, &.{
        zigui.col(.{ .grow = 1 }, &.{zigui.text(no_warranty, .{ .size = 12, .muted = true })}),
        zigui.button("Source Code", .{ .variant = .outline, .size = .sm, .icon = .code, .on_click = zigui.on(App, open_source) }),
    })) catch {};
    if (a.settings.license_open == app_index) {
        kids.append(f.arena, c.divider(t)) catch {};
        kids.append(f.arena, text_block(f, app_index, 16, 12)) catch {};
    }
    return zigui.col(.{ .radius = 8, .border = t.border, .clip = true }, kids.toOwnedSlice(f.arena) catch &.{});
}

// One work: name and copyright, its license at the end; a click shows the text below it.
fn work_row(f: *Frame, a: *App, w: Work, index: usize) *Node {
    const t = f.theme;
    var kids: std.ArrayList(*Node) = .empty;
    if (index > 0) kids.append(f.arena, c.divider(t)) catch {};
    kids.append(f.arena, work_head(f, a, w, index)) catch {};
    if (a.settings.license_open == index) {
        kids.append(f.arena, c.divider(t)) catch {};
        kids.append(f.arena, text_block(f, index, 16, 12)) catch {};
    }
    return zigui.col(.{}, kids.toOwnedSlice(f.arena) catch &.{});
}

fn work_head(f: *Frame, a: *App, w: Work, index: usize) *Node {
    const t = f.theme;
    const open = a.settings.license_open == index;
    return zigui.row(.{
        .cross = .center,
        .justify = .space_between,
        .gap = .{ .px = 12 },
        .pad = .{ .px = 12 },
        .hover_bg = zigui.mix(t.background, t.muted, 0.35),
        .on_click = toggle,
        .click_ctx = pick(f, a, index),
    }, &.{
        zigui.col(.{ .grow = 1, .gap = .{ .px = 3 } }, &.{
            zigui.text(w.name, .{ .size = 13, .color = t.foreground }),
            zigui.text(w.copyright, .{ .size = 12, .muted = true }),
        }),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 }, .shrink = 0 }, &.{
            zigui.text(w.license, .{ .size = 12, .muted = true }),
            zigui.icon(if (open) .chevron_down else .chevron_right, .{ .size = 14, .color = t.muted_foreground }),
        }),
    });
}

test "paragraphs: a hard-wrapped text joins into one line per paragraph" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = "MIT License\n\nCopyright (c) X\n  \nPermission is\n   hereby granted.\n" ++
        "-----\nPREAMBLE\nThe goals\nof it.\n\nTHE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT\nWARRANTY.\n";
    const got = try paragraphs(arena.allocator(), text);
    try std.testing.expectEqual(@as(usize, 6), got.len);
    try std.testing.expectEqualStrings("MIT License", got[0]);
    try std.testing.expectEqualStrings("Copyright (c) X", got[1]);
    try std.testing.expectEqualStrings("Permission is hereby granted.", got[2]);
    try std.testing.expectEqualStrings("PREAMBLE", got[3]);
    try std.testing.expectEqualStrings("The goals of it.", got[4]);
    try std.testing.expectEqualStrings("THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY.", got[5]);
}

test "paragraphs: a copyright line never joins the text after it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = "   Version 3\n Copyright (C) 2007 Free Software Foundation, Inc. <https://fsf.org/>\n" ++
        " Everyone is permitted to copy\n and distribute.\n\nreleased by the\nCopyright Holder(s) under it.\n";
    const got = try paragraphs(arena.allocator(), text);
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings("Version 3", got[0]);
    try std.testing.expectEqualStrings("Copyright (C) 2007 Free Software Foundation, Inc. <https://fsf.org/>", got[1]);
    try std.testing.expectEqualStrings("Everyone is permitted to copy and distribute.", got[2]);
    try std.testing.expectEqualStrings("released by the Copyright Holder(s) under it.", got[3]);
}

test "paragraphs: every word of every text survives the re-flow, in order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (works ++ [_]Work{app}) |w| {
        const got = try paragraphs(arena.allocator(), w.text);
        var want_lines = std.mem.splitScalar(u8, w.text, '\n');
        var want_words = std.mem.tokenizeAny(u8, "", " ");
        var p: usize = 0;
        var have_words = std.mem.tokenizeAny(u8, "", " ");
        while (true) {
            const want = next_word(&want_lines, &want_words) orelse break;
            const have = while (true) {
                if (have_words.next()) |h| break h;
                if (p == got.len) return error.TestUnexpectedResult;
                have_words = std.mem.tokenizeAny(u8, got[p], " ");
                p += 1;
            };
            try std.testing.expectEqualStrings(want, have);
        }
        while (have_words.next()) |_| return error.TestUnexpectedResult;
        try std.testing.expectEqual(got.len, p);
    }
}

// The next word of a text, skipping the rule lines the re-flow drops.
fn next_word(lines: *std.mem.SplitIterator(u8, .scalar), words: *std.mem.TokenIterator(u8, .any)) ?[]const u8 {
    while (true) {
        if (words.next()) |w| return w;
        const raw = lines.next() orelse return null;
        const line = std.mem.trim(u8, raw, " \t\r");
        words.* = std.mem.tokenizeAny(u8, if (is_rule(line)) "" else line, " \t\r");
    }
}

test "every work carries its license text" {
    try std.testing.expect(std.mem.indexOf(u8, app.text, "GNU AFFERO GENERAL PUBLIC LICENSE") != null);
    for (works) |w| try std.testing.expect(std.mem.indexOf(u8, w.text, "License") != null or
        std.mem.indexOf(u8, w.text, "LICENSE") != null);
}

test "a compressed notice inflates to its text, and flows like any other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var z: [57]u8 = undefined;
    _ = try std.fmt.hexToBytes(&z, "78daf3f30ff17476e5e27254c8c9cf4b57c8cb2fc94c4ed5e12a2f4a2c" ++
        "28484d51482c51c82c2956c82fcf5328cf4c29c9d0e3020081d81004");
    const text = try inflate(arena.allocator(), &z);
    const want = "NOTICE\n\nA long notice,\nwrapped at its own width.\n";
    try std.testing.expectEqualStrings(want, text);
    const p = try paragraphs(arena.allocator(), text);
    try std.testing.expectEqualStrings("A long notice, wrapped at its own width.", p[p.len - 1]);
    try std.testing.expectError(error.ReadFailed, inflate(arena.allocator(), z[0 .. z.len - 6]));
}

test "a build with no add-on licenses lists Dover's own works only" {
    if (@hasDecl(addon, "licenses") and addon.licenses.len > 0) return error.SkipZigTest;
    try std.testing.expectEqual(own_works.len, works.len);
}
