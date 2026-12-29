const std = @import("std");
const zigui = @import("zigui");
const Frame = zigui.Frame;
const Node = zigui.Node;
const ta = zigui.kit.textarea;
const url_path = @import("../url_path.zig");
const url_elide = @import("url_elide.zig");
const build_options = @import("build_options");

// Token accents, appearance-aware: dark = Catppuccin (green/sky), light = a
// darker green/blue that reads on the Mist surface. defined var = green, path
// var = sky, undefined var = red (only when a live resolver is given).
const d_green = zigui.Rgba.from_hex(0xa6e3a1);
const d_sky = zigui.Rgba.from_hex(0x89dceb);
const d_red = zigui.Rgba.from_hex(0xf38ba8);
const l_green = zigui.Rgba.from_hex(0x15803d); // green-700
const l_sky = zigui.Rgba.from_hex(0x0369a1); // sky-700
const l_red = zigui.Rgba.from_hex(0xb91c1c); // red-700

fn is_light(t: *const zigui.Theme) bool {
    const bg = t.background;
    return (0.299 * bg.r + 0.587 * bg.g + 0.114 * bg.b) > 0.5;
}
fn green_of(t: *const zigui.Theme) zigui.Rgba {
    return if (is_light(t)) l_green else d_green;
}
fn sky_of(t: *const zigui.Theme) zigui.Rgba {
    return if (is_light(t)) l_sky else d_sky;
}
fn red_of(t: *const zigui.Theme) zigui.Rgba {
    return if (is_light(t)) l_red else d_red;
}

pub const Resolved = struct { value: []const u8, secret: bool };
pub const ResolveFn = *const fn (ctx: *anyopaque, name: []const u8) ?Resolved;
pub const NAME_MAX = 96;

// Live variable resolution: color a {{var}} green when it resolves, red when it
// doesn't. The hovered chip publishes its name + rect into caller-owned storage
// (never the frame arena - f.hovered_id outlives it) so the hud can float the value.
pub const HINT_RECTS = 8;

pub const Hint = struct {
    resolve: ResolveFn,
    ctx: *anyopaque,
    // One rect per hovered chip this frame: a {{var}} in two fields gives two chips under the
    // same hover id, and the tooltip must anchor on the one under the pointer.
    rects: *[HINT_RECTS][4]f32,
    rect_count: *usize,
    name: *[NAME_MAX]u8,
    name_len: *usize,
};

// URLs read as code, so render them in the mono family.
const fonts = @import("../theme/fonts.zig");

// The idle text size; a field that swaps to an editor on focus gives the editor the same,
// so focusing it does not resize the text.
pub const SIZE: f32 = 13;

// The box's own inset, and how much further in a desktop editor starts its text: a field
// that swaps to an editor on focus leads its idle text by the difference, so the text holds
// still when the field is pressed.
const PAD: f32 = 10;
pub const EDITOR_LEAD: f32 = zigui.kit.input.PAD - PAD;
const MONO = fonts.mono;

pub const Opts = struct {
    grow: f32 = 1,
    height: f32 = 36,
    basis: ?f32 = null,
    // When set, the box is a click target (idle URL field: click to start editing).
    on_click: ?zigui.ClickFn = null,
    ctx: ?*anyopaque = null,
    // Muted hint shown when the text is empty (the field's placeholder).
    placeholder: []const u8 = "",
    // What a screen reader names the field when its placeholder is an example, not a name;
    // the editor it swaps with takes the same one. Empty uses the placeholder.
    a11y_label: []const u8 = "",
    hint: ?Hint = null,
    // Render without the field's own border/background - for a field already sitting
    // inside a container (the mobile method+URL box), so only one box shows.
    bare: bool = false,
    pad: f32 = PAD,
    // Room before the text, on top of `pad`, on the left only.
    lead: f32 = 0,
    // Literal text color; null = the theme foreground.
    color: ?zigui.Rgba = null,
    truncate: bool = false,
    // A phone form sets its fields in the platform's body text (17pt, system face); the
    // desktop's cells are 13pt mono.
    size: f32 = SIZE,
    font: []const u8 = MONO, // "" is the theme face
    // Given its state, a URL wider than the field is cut in the middle (url_elide.zig).
    elide: ?*Elide = null,
};

// Caller-owned: the text area's rect from the last layout, which sizes the next cut.
pub const Elide = struct {
    rect: [4]f32 = .{ 0, 0, 0, 0 }, // the field's text area
    seen: url_elide.Seen = .{},
    cache: url_elide.Cache = .{},
    debug: bool = false, // log each new plan's inputs (DOVER_DEBUG_ELIDE=1, debug builds)
};

// Read-only {{VAR}} / :path token highlighter for the idle URL input and KV value
// cells; editing goes through the live text_input (see token_spans). Splits the
// string into literal / {{token}} / :path runs.
pub fn view(f: *Frame, text: []const u8, opts: Opts) *Node {
    const t = f.theme;
    const field = field_semantics(text, opts);
    return zigui.row(.{
        .semantics = if (field) |*named| named else null,
        .grow = opts.grow,
        .basis = opts.basis,
        .height = opts.height,
        .cross = .center,
        .pad = .{ .px = opts.pad },
        .min_width = if (opts.truncate) 0 else null,
        .border = if (opts.bare) null else t.input,
        .border_width = if (opts.bare) 0 else 1,
        .radius = if (opts.bare) 0 else 6,
        .bg = if (opts.bare) null else t.background,
        .on_click = opts.on_click,
        .click_ctx = opts.ctx,
        // Pressed to edit: the text pointer, as over the editor it becomes.
        .cursor = if (opts.on_click != null) .text else null,
    }, &.{
        zigui.col(.{ .width = opts.lead, .shrink = 0 }, &.{}),
        // The runs clip inside the padding: zigui clips at a node's border box, so a clip
        // on the box itself would let a long URL run over its right padding and border.
        zigui.row(.{
            .grow = 1,
            .min_width = 0,
            .clip = true,
            .cross = .center,
            .rect_out = if (opts.elide) |e| &e.rect else null,
        }, if (text.len == 0 and opts.placeholder.len > 0)
            &.{zigui.text(opts.placeholder, .{ .size = opts.size, .muted = true, .font_family = opts.font })}
        else
            elided(f, text, opts)),
    });
}

// To a screen reader the idle field is the text field its editor is: named by its placeholder,
// its whole text the value. Unnamed, it would be its runs one by one, the cut's dots among them.
fn field_semantics(text: []const u8, opts: Opts) ?zigui.Semantics {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    if (opts.on_click == null) return null;
    const name = if (opts.a11y_label.len > 0) opts.a11y_label else opts.placeholder;
    if (name.len == 0) return null;
    std.debug.assert(opts.a11y_label.len == 0 or std.mem.eql(u8, name, opts.a11y_label));
    return .{ .role = .text_field, .label = name, .value = text };
}

// The runs, cut in the middle when the field (as last laid out) is narrower than the text. The
// width is the last layout's, so a frame whose layout may change it asks for one more.
fn elided(f: *Frame, text: []const u8, opts: Opts) []const *Node {
    const e = opts.elide orelse return runs(f, text, opts);
    const w = e.rect[2];
    var mc: Measure = .{ .f = f, .txt = .{ .size = opts.size, .font_family = opts.font } };
    const font = url_elide.font_key(opts.font, opts.size);
    const now: url_elide.Seen = .{
        .w = w,
        .win_w = f.size.width,
        .win_h = f.size.height,
        .font = font,
        .seen = true,
    };
    if (url_elide.needs_frame(e.seen, now)) zigui.request_redraw_after(0);
    e.seen = now;
    const ell_w = measure_run(&mc, ELLIPSIS);
    if (ell_w <= 0) return runs(f, text, opts); // nothing to measure with
    // Each run measured as the text system lays it out (CoreText's advances differ from a
    // fixed character estimate), the ellipsis included.
    const m: url_elide.Metrics = .{
        .measure = measure_any,
        .ctx = &mc,
        .chip_pad = CHIP_PAD,
        .ellipsis_w = ell_w,
    };
    const fresh = e.cache.text_hash != std.hash.Wyhash.hash(0, text) or e.cache.avail != w;
    if (build_options.dev_tools and e.debug and fresh) debug_log(e, text, &mc, m);
    const cut = url_elide.plan_cached(&e.cache, text, w, font, m) orelse
        return runs(f, text, opts);
    std.debug.assert(cut.head_start <= cut.head_end and cut.head_end <= cut.tail_start);
    const head = runs(f, text[cut.head_start..cut.head_end], opts);
    const tail = runs(f, text[cut.tail_start..], opts);
    const out = f.arena.alloc(*Node, head.len + 1 + tail.len) catch return runs(f, text, opts);
    @memcpy(out[0..head.len], head);
    const ell: zigui.TextOpts = .{ .size = opts.size, .muted = true, .font_family = opts.font };
    out[head.len] = zigui.text(ELLIPSIS, ell);
    @memcpy(out[head.len + 1 ..], tail);
    std.debug.assert(out.len > tail.len);
    return out;
}

const Measure = struct { f: *Frame, txt: zigui.TextOpts };

// What a plan works from, for checking a platform's layout against its measures.
fn debug_log(e: *const Elide, text: []const u8, mc: *Measure, m: url_elide.Metrics) void {
    const r = e.rect;
    const fmt = "elide rect=({d:.1},{d:.1},{d:.1},{d:.1}) avail={d:.1} full={d:.1} chip_pad={d} " ++
        "ell={d:.1}";
    const full = measure_run(mc, text);
    std.log.info(fmt, .{ r[0], r[1], r[2], r[3], r[2], full, m.chip_pad, m.ellipsis_w });
    var i: usize = 0;
    while (i < text.len) {
        const is_chip = std.mem.startsWith(u8, text[i..], "{{");
        const end = if (is_chip)
            (if (std.mem.indexOfPos(u8, text, i + 2, "}}")) |c| c + 2 else text.len)
        else
            std.mem.indexOfPos(u8, text, i, "{{") orelse text.len;
        const run = text[i..@max(end, i + 1)];
        const kind = if (is_chip) "chip" else "text";
        // The run's size, not its text: a field can hold a token.
        std.log.info("elide run {s} of {d} bytes = {d:.1}", .{ kind, run.len, measure_run(mc, run) });
        i = @max(end, i + 1);
    }
}

fn measure_run(mc: *Measure, s: []const u8) f32 {
    std.debug.assert(mc.txt.size > 0);
    return mc.f.text_width(s, mc.txt);
}

fn measure_any(ctx: ?*anyopaque, s: []const u8) f32 {
    const mc: *Measure = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(s.len > 0);
    return measure_run(mc, s);
}

const CHIP_PAD = 4; // a chip's 2 each side

const ELLIPSIS = "\u{2026}";

// Color spans for the same {{var}} / :path tokens as `runs`, over the raw bytes,
// for the live editor overlay (the focused URL text_input). Fills `out` and returns
// the used prefix; stops at the buffer's end. Green = env var, sky = path var.
pub fn token_spans(f: *Frame, text: []const u8, out: []ta.TextSpan, hint: ?Hint) []const ta.TextSpan {
    const green = green_of(f.theme);
    const sky = sky_of(f.theme);
    const path = url_path.path_span(text);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < out.len) {
        if (i + 1 < text.len and text[i] == '{' and text[i + 1] == '{') {
            if (std.mem.indexOfPos(u8, text, i + 2, "}}")) |c| {
                const unknown = if (hint) |h| h.resolve(h.ctx, text[i + 2 .. c]) == null else false;
                out[n] = .{ .start = @intCast(i), .end = @intCast(c + 2), .color = if (unknown) red_of(f.theme) else green };
                n += 1;
                i = c + 2;
                continue;
            }
        }
        const j = path_var_end(text, path, i);
        if (j > i) {
            out[n] = .{ .start = @intCast(i), .end = @intCast(j), .color = sky };
            n += 1;
            i = j;
            continue;
        }
        i += 1;
    }
    return out[0..n];
}

fn runs(f: *Frame, text: []const u8, opts: Opts) []const *Node {
    var list: std.ArrayList(*Node) = .empty;
    const path = url_path.path_span(text);
    var i: usize = 0;
    var lit: usize = 0;
    while (i < text.len) {
        if (i + 1 < text.len and text[i] == '{' and text[i + 1] == '{') {
            if (std.mem.indexOfPos(u8, text, i + 2, "}}")) |c| {
                flush(f, &list, opts, text[lit..i]);
                list.append(f.arena, var_chip(f, text[i + 2 .. c], text[i .. c + 2], opts)) catch {};
                i = c + 2;
                lit = i;
                continue;
            }
        }
        const j = path_var_end(text, path, i);
        if (j > i) {
            flush(f, &list, opts, text[lit..i]);
            list.append(f.arena, chip(f, text[i..j], sky_of(f.theme), "", null, opts)) catch {};
            i = j;
            lit = i;
            continue;
        }
        i += 1;
    }
    flush(f, &list, opts, text[lit..]);
    return list.toOwnedSlice(f.arena) catch &.{};
}

fn flush(f: *Frame, list: *std.ArrayList(*Node), opts: Opts, lit: []const u8) void {
    if (lit.len == 0) return;
    list.append(f.arena, zigui.text(lit, .{ .size = opts.size, .font_family = opts.font, .color = opts.color, .truncate = opts.truncate })) catch {};
}

// A {{var}} chip: red when a live resolver reports it undefined, else green. Its
// hover_id is the name itself (a slice into the stable editor buffer, so a stale
// f.hovered_id never dangles). The hovered one publishes its name + rect for the hud.
fn var_chip(f: *Frame, name: []const u8, token: []const u8, opts: Opts) *Node {
    var accent = green_of(f.theme);
    var rect: ?*[4]f32 = null;
    if (opts.hint) |h| {
        if (h.resolve(h.ctx, name) == null) accent = red_of(f.theme);
        if (std.mem.eql(u8, f.hovered_id, name)) {
            const n = @min(name.len, h.name.len);
            @memcpy(h.name[0..n], name[0..n]);
            h.name_len.* = n;
            if (h.rect_count.* < HINT_RECTS) {
                rect = &h.rects[h.rect_count.*];
                h.rect_count.* += 1;
            }
        }
    }
    return chip(f, token, accent, name, rect, opts);
}

// A token chip carries the field's click target so tapping the chip focuses the field
// too (its hover_id registers a hitbox that would otherwise swallow the tap).
fn chip(f: *Frame, s: []const u8, accent: zigui.Rgba, hover_id: []const u8, rect: ?*[4]f32, opts: Opts) *Node {
    return zigui.row(.{
        .bg = zigui.mix(f.theme.background, accent, 0.18),
        .radius = 4,
        .pad = .{ .px = 2 },
        .cross = .center,
        .hover_id = hover_id,
        .rect_out = rect,
        .on_click = opts.on_click,
        .click_ctx = opts.ctx,
        // A press on a chip edits the field too, so it keeps the field's text pointer.
        .cursor = if (opts.on_click != null) .text else null,
    }, &.{zigui.text(s, .{ .size = opts.size, .color = accent, .font_family = opts.font })});
}

// The end of a `:name` path variable at `i`, or `i`: the same rule the request is sent with,
// so a port (`localhost:8765`) or a `:x` in the query is not coloured as one.
fn path_var_end(text: []const u8, path: ?[2]usize, i: usize) usize {
    std.debug.assert(i < text.len);
    const span = path orelse return i;
    if (i < span[0] or i >= span[1]) return i;
    const end = url_path.name_end(text[0..span[1]], i);
    std.debug.assert(end <= span[1]);
    return end;
}

test "only a path's :name is coloured, not a port, a digit or the query" {
    const url = "http://10.0.2.2:8765/big/:id/:2?x=:q";
    const span = url_path.path_span(url);
    const port = std.mem.indexOf(u8, url, ":8765").?;
    try std.testing.expectEqual(port, path_var_end(url, span, port));
    const id = std.mem.indexOf(u8, url, ":id").?;
    try std.testing.expectEqual(id + 3, path_var_end(url, span, id));
    const two = std.mem.indexOf(u8, url, ":2").?;
    try std.testing.expectEqual(two, path_var_end(url, span, two));
    const q = std.mem.indexOf(u8, url, ":q").?;
    try std.testing.expectEqual(q, path_var_end(url, span, q));
    try std.testing.expectEqual(@as(usize, 1), path_var_end("a:b", url_path.path_span("a:b"), 1));
    const auth = "http://user:pass@host/:p"; // a name-like `:pass` before the path
    try std.testing.expectEqual(@as(usize, 11), path_var_end(auth, url_path.path_span(auth), 11));
}

test "the idle field is one text field named by its placeholder, its chips still buttons" {
    var l = zigui.testing.Layout.init(std.testing.allocator, 400, 100);
    defer l.deinit();
    l.begin(null);
    const Nop = struct {
        fn hit(_: *@This()) void {}
    };
    var nop: Nop = .{};
    const tap = zigui.on(Nop, Nop.hit);
    const url = "https://{{BASE_URL}}/users/:id";
    const named = field_semantics(url, .{
        .on_click = tap,
        .ctx = &nop,
        .placeholder = "Enter URL",
    }).?;
    try l.layout(zigui.row(.{ .on_click = tap, .click_ctx = &nop, .semantics = &named }, &.{
        zigui.text("https://", .{}),
        zigui.row(.{ .on_click = tap, .click_ctx = &nop }, &.{zigui.text("{{BASE_URL}}", .{})}),
        zigui.text("\xe2\x80\xa6", .{}), // U+2026, where the URL is cut
        zigui.text("/:id", .{}),
    }));
    _ = try l.collect_semantics();
    const s = l.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 2), s.count);
    try std.testing.expect(s.elements[0].role == .text_field);
    try std.testing.expectEqualStrings("Enter URL", s.string(s.elements[0].label));
    try std.testing.expectEqualStrings(url, s.string(s.elements[0].value));
    try std.testing.expect(s.elements[1].role == .button);
    try std.testing.expectEqualStrings("{{BASE_URL}}", s.string(s.elements[1].label));
    const spoken = field_semantics(url, .{
        .on_click = tap,
        .ctx = &nop,
        .placeholder = "https://host/path",
        .a11y_label = "URL",
    }).?;
    try std.testing.expectEqualStrings("URL", spoken.label);
    try std.testing.expect(field_semantics(url, .{ .placeholder = "Enter URL" }) == null);
    try std.testing.expect(field_semantics(url, .{ .on_click = tap, .ctx = &nop }) == null);
}
