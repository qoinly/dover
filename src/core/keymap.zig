const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");

// Rebindable keyboard shortcuts. Each action holds a Chord (the primary modifier + optional
// alt/shift + a key); the shortcut consumers call `match`, and the Settings > Shortcuts panel
// rebinds by capturing a key press into a Chord. Persisted as one string per action in
// settings.toml (`sc_<action> = "cmd+shift+K"`). The tab-nav ranges (next/prev/go-to-tab) are
// fixed and not part of this registry.

pub const Action = enum { new_tab, close_tab, send, save, find, goto_line, palette, new_collection, new_folder, new_request, import_collection, focus_url, switch_workspace };
pub const COUNT = @typeInfo(Action).@"enum".field_names.len;

// A key is either a printable char (uppercased) or Enter. That covers every default binding
// and everything the capture accepts; other keys are rejected during capture.
pub const KeyKind = enum { char, enter };

pub const Chord = struct {
    cmd: bool = true, // the primary modifier (Cmd on macOS, Ctrl elsewhere); always on for a shortcut
    alt: bool = false,
    shift: bool = false,
    kind: KeyKind = .char,
    ch: u8 = 0, // uppercase ASCII when kind == .char
};

pub const Keymap = struct {
    chords: [COUNT]Chord = default_chords(),

    pub fn get(self: *const Keymap, a: Action) Chord {
        return self.chords[@backingInt(a)];
    }
    pub fn set(self: *Keymap, a: Action, c: Chord) void {
        self.chords[@backingInt(a)] = c;
    }
    // A person's own shortcuts, set before switch_workspace existed, keep their keys: it moves to
    // the first free ones on the same letter.
    pub fn settle(self: *Keymap) void {
        const a: Action = .switch_workspace;
        if (self.conflict(self.get(a), a) == null) return;
        for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ false, true }, .{ true, true } }) |m| {
            const c: Chord = .{ .shift = m[0], .alt = m[1], .ch = 'O' };
            if (self.conflict(c, a) == null) return self.set(a, c);
        }
    }
    pub fn reset(self: *Keymap) void {
        self.chords = default_chords();
    }

    // Whether this key event fires `a`. Modifiers must match exactly: Cmd+K is not Cmd+Shift+K.
    pub fn match(self: *const Keymap, a: Action, ev: zigui.KeyEvent) bool {
        const c = self.chords[@backingInt(a)];
        if (ev.mods.cmd != c.cmd or ev.mods.alt != c.alt or ev.mods.shift != c.shift) return false;
        return switch (c.kind) {
            .enter => ev.code == .enter,
            .char => ev.code == .char and ev.ch < 128 and std.ascii.toUpper(@intCast(ev.ch)) == c.ch,
        };
    }

    // The other action already bound to `c` (for conflict reporting on rebind), or null.
    pub fn conflict(self: *const Keymap, c: Chord, except: Action) ?Action {
        inline for (std.meta.tags(Action)) |a| {
            if (a != except and chord_eq(self.get(a), c)) return a;
        }
        return null;
    }
};

fn chord_eq(a: Chord, b: Chord) bool {
    return a.cmd == b.cmd and a.alt == b.alt and a.shift == b.shift and a.kind == b.kind and (a.kind != .char or a.ch == b.ch);
}

fn default_chords() [COUNT]Chord {
    var c: [COUNT]Chord = undefined;
    c[@backingInt(Action.new_tab)] = .{ .ch = 'T' };
    c[@backingInt(Action.close_tab)] = .{ .ch = 'W' };
    c[@backingInt(Action.send)] = .{ .kind = .enter };
    c[@backingInt(Action.save)] = .{ .ch = 'S' };
    c[@backingInt(Action.find)] = .{ .ch = 'F' };
    c[@backingInt(Action.goto_line)] = .{ .ch = 'G' };
    c[@backingInt(Action.palette)] = .{ .ch = 'K' };
    c[@backingInt(Action.new_collection)] = .{ .shift = true, .ch = 'C' };
    c[@backingInt(Action.new_folder)] = .{ .alt = true, .ch = 'N' };
    c[@backingInt(Action.new_request)] = .{ .ch = 'N' };
    c[@backingInt(Action.import_collection)] = .{ .shift = true, .ch = 'I' };
    c[@backingInt(Action.focus_url)] = .{ .ch = 'L' };
    c[@backingInt(Action.switch_workspace)] = .{ .ch = 'O' };
    return c;
}

// Ctrl+Q quits Dover on Linux, as it does in most apps there. macOS has Cmd+Q in its app menu and
// Windows has Alt+F4 from the system, so neither takes a key of Dover's own. It is no rebindable
// action: it can't be moved, and no action can take it.
pub const quit_key = builtin.os.tag == .linux and !builtin.abi.isAndroid();

pub fn is_quit(ev: zigui.KeyEvent) bool {
    if (comptime !quit_key) return false;
    if (!ev.mods.cmd or ev.mods.alt or ev.mods.shift) return false;
    return ev.code == .char and ev.ch < 128 and std.ascii.toUpper(@intCast(ev.ch)) == 'Q';
}

// Build a Chord from a captured key event, or null if it can't be a shortcut (needs the primary
// modifier + a letter/digit or Enter).
pub fn capture(ev: zigui.KeyEvent) ?Chord {
    if (!ev.mods.cmd) return null;
    if (ev.code == .enter) return .{ .alt = ev.mods.alt, .shift = ev.mods.shift, .kind = .enter };
    if (ev.code == .char and ev.ch < 128) {
        const u = std.ascii.toUpper(@intCast(ev.ch));
        if (!std.ascii.isAlphanumeric(u)) return null;
        return .{ .alt = ev.mods.alt, .shift = ev.mods.shift, .kind = .char, .ch = u };
    }
    return null;
}

// The chord as kbd-chip labels (platform-aware modifier glyphs), into `arena`.
pub fn chips(c: Chord, arena: std.mem.Allocator) []const []const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    if (c.cmd) list.append(arena, zigui.key_command) catch {};
    if (c.alt) list.append(arena, zigui.key_option) catch {};
    if (c.shift) list.append(arena, zigui.key_shift) catch {};
    switch (c.kind) {
        .enter => list.append(arena, zigui.key_return) catch {},
        .char => list.append(arena, arena.dupe(u8, &.{c.ch}) catch "?") catch {},
    }
    return list.toOwnedSlice(arena) catch &.{};
}

// The chord as its settings string (`cmd+shift+K`); `parse` reads it back.
pub fn to_string(c: Chord, buf: []u8) []const u8 {
    var n: usize = 0;
    if (c.cmd) n += put(buf, n, "cmd+");
    if (c.alt) n += put(buf, n, "alt+");
    if (c.shift) n += put(buf, n, "shift+");
    switch (c.kind) {
        .enter => n += put(buf, n, "Enter"),
        .char => if (n < buf.len) {
            buf[n] = c.ch;
            n += 1;
        },
    }
    return buf[0..n];
}

pub fn parse(s: []const u8) ?Chord {
    var c = Chord{ .cmd = false };
    var key: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, s, '+');
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "cmd")) c.cmd = true else if (std.mem.eql(u8, tok, "alt")) c.alt = true else if (std.mem.eql(u8, tok, "shift")) c.shift = true else key = tok;
    }
    const k = key orelse return null;
    if (std.mem.eql(u8, k, "Enter")) {
        c.kind = .enter;
    } else if (k.len == 1) {
        c.kind = .char;
        c.ch = std.ascii.toUpper(k[0]);
    } else return null;
    if (!c.cmd) return null;
    return c;
}

// The settings.toml key for an action (`sc_new_tab`).
pub fn toml_key(a: Action, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "sc_{s}", .{@tagName(a)}) catch "sc_";
}

fn put(buf: []u8, at: usize, s: []const u8) usize {
    const n = @min(s.len, buf.len - at);
    @memcpy(buf[at .. at + n], s[0..n]);
    return n;
}

test "keymap: default, match, capture, string round-trip, conflict" {
    var km = Keymap{};
    // default match
    try std.testing.expect(km.match(.new_tab, .{ .code = .char, .ch = 't', .mods = .{ .cmd = true } }));
    try std.testing.expect(!km.match(.new_tab, .{ .code = .char, .ch = 't', .mods = .{ .cmd = true, .shift = true } })); // exact mods
    try std.testing.expect(km.match(.send, .{ .code = .enter, .mods = .{ .cmd = true } }));

    // capture needs the primary modifier + a valid key
    try std.testing.expect(capture(.{ .code = .char, .ch = 'p', .mods = .{} }) == null);
    const cap = capture(.{ .code = .char, .ch = 'p', .mods = .{ .cmd = true, .shift = true } }).?;
    try std.testing.expectEqual(@as(u8, 'P'), cap.ch);
    try std.testing.expect(cap.shift);

    // rebind + match the new chord
    km.set(.palette, cap);
    try std.testing.expect(km.match(.palette, .{ .code = .char, .ch = 'p', .mods = .{ .cmd = true, .shift = true } }));
    try std.testing.expect(!km.match(.palette, .{ .code = .char, .ch = 'k', .mods = .{ .cmd = true } }));

    // string round-trip
    var buf: [16]u8 = undefined;
    const s = to_string(cap, &buf);
    try std.testing.expectEqualStrings("cmd+shift+P", s);
    const back = parse(s).?;
    try std.testing.expectEqual(cap.ch, back.ch);
    try std.testing.expect(back.cmd and back.shift and !back.alt);
    try std.testing.expectEqualStrings("cmd+Enter", to_string(.{ .kind = .enter }, &buf));

    // conflict: Cmd+T is new_tab, so binding it elsewhere reports the clash
    try std.testing.expectEqual(Action.new_tab, km.conflict(.{ .ch = 'T' }, .palette).?);
    try std.testing.expect(km.conflict(.{ .ch = 'T' }, .new_tab) == null); // except itself
}

test "focus url is the primary modifier and L by default, and conflicts with nothing" {
    const km: Keymap = .{};
    const l: zigui.KeyEvent = .{ .code = .char, .ch = 'l', .mods = .{ .cmd = true } };
    try std.testing.expect(km.match(.focus_url, l));
    const shifted: zigui.KeyEvent = .{
        .code = .char,
        .ch = 'L',
        .mods = .{ .cmd = true, .shift = true },
    };
    try std.testing.expect(!km.match(.focus_url, shifted));
    try std.testing.expectEqual(@as(?Action, null), km.conflict(km.get(.focus_url), .focus_url));
}

test "switch workspace moves off keys a person already gave to something else" {
    var km: Keymap = .{};
    km.settle();
    try std.testing.expect(!km.get(.switch_workspace).shift);
    km.set(.send, .{ .ch = 'O' });
    km.settle();
    try std.testing.expect(km.get(.switch_workspace).shift);
    try std.testing.expectEqual(@as(?Action, null), km.conflict(km.get(.switch_workspace), .switch_workspace));
    try std.testing.expectEqual(@as(u8, 'O'), km.get(.send).ch);
}

test "Ctrl+Q quits on Linux only, and only on its own" {
    const q: zigui.KeyEvent = .{ .code = .char, .ch = 'q', .mods = .{ .cmd = true } };
    try std.testing.expectEqual(quit_key, is_quit(q));
    try std.testing.expectEqual(quit_key, is_quit(.{ .code = .char, .ch = 'Q', .mods = .{ .cmd = true } }));
    try std.testing.expect(!is_quit(.{ .code = .char, .ch = 'q', .mods = .{ .cmd = true, .shift = true } }));
    try std.testing.expect(!is_quit(.{ .code = .char, .ch = 'q', .mods = .{ .cmd = true, .alt = true } }));
    try std.testing.expect(!is_quit(.{ .code = .char, .ch = 'q', .mods = .{} }));
    try std.testing.expect(!is_quit(.{ .code = .char, .ch = 'w', .mods = .{ .cmd = true } }));
    // No default shortcut sits on it.
    const km: Keymap = .{};
    inline for (std.meta.tags(Action)) |a| try std.testing.expect(!km.match(a, q));
}
