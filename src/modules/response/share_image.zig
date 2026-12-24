const std = @import("std");
const save_guard = @import("../../core/save_guard.zig");
const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const Rgba = zigui.Rgba;
const App = @import("../../app.zig").App;
const file_pick = @import("../../core/file_pick.zig");
const model = @import("../../model/root.zig");
const modal = @import("../../core/widget/modal.zig");
const themes = @import("share_themes.zig");
const pretty = @import("pretty.zig");
const format = @import("format.zig");
const fonts = @import("../../core/theme/fonts.zig");
const builtin = @import("builtin");

const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// "Share response as image": a pretty, syntax-highlighted screenshot of the current
// response (window chrome + method/status/time/size + body + Dover watermark) in a picked
// theme, with an optional URL in the chrome. Exports SVG (vector).

const MAX_BODY = 24 * 1024;
const MAX_LINES = 60;

pub const State = struct {
    open: bool = false,
    theme: usize = 0, // an index into share_themes (Dover's themes); open() picks the app's own
    padding: f32 = 4,
    show_url: bool = true,
    slider: zigui.kit.slider.SliderState = .{},
    slider_val: [1]f32 = .{4.0 / 48.0}, // persistent 0..1 slice the slider aliases for its drag handler
    saving: bool = false, // a phone's save waiting on the system picker
    scroll: zigui.ScrollState = .{}, // the preview's
    all_open: bool = false, // the full theme list shows in place of the controls
    all_scroll: zigui.ScrollState = .{},
    strip_scroll: zigui.ScrollState = .{}, // the theme strip, across
    sheet: zigui.adaptive.SheetState = .{}, // a phone's: the platform's bottom sheet
};

// Below this width the preview sits on top and the controls under it, so Save stays in reach
// on a phone.
const NARROW: f32 = 700;

const MAX_PAD: f32 = 48;

pub fn open(app: *App) void {
    if (app.active_tab >= app.open_count) return;
    if (app.open_tabs[app.active_tab].response == null) return;
    app.share_image.theme = themes.index_of(app.theme_id); // the theme the app wears now
    app.share_image.all_open = false;
    // The strip opens on the chosen theme, a chip's width of the one before it in view.
    const at = std.mem.indexOfScalar(usize, strip_order(app), app.share_image.theme) orelse 0;
    app.share_image.strip_scroll = .{ .x = @max(0, @as(f32, @floatFromInt(at)) * (CHIP_W + CHIP_GAP) - CHIP_W / 2) };
    app.share_image.sheet = .{}; // a phone's sheet comes up fresh each time
    app.share_image.open = true;
}

// A phone's sheet slides away first and sheet_gone closes it; elsewhere it closes now.
fn close(app: *App) void {
    if (is_mobile and app.share_image.open) return zigui.adaptive.sheet_dismiss(&app.share_image.sheet);
    app.share_image.open = false;
}

// Phone Back: closes the full theme list first, then the sheet as Cancel does.
pub fn dismiss(app: *App) void {
    if (app.share_image.all_open) return close_all(app);
    close(app);
}

// Phone: the sheet has gone (Cancel, a save, a swipe down or a tap outside).
fn sheet_gone(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.share_image.open = false;
}

fn pick(app: *App, i: usize, _: f32) void {
    app.share_image.theme = @intCast(i);
}

fn set_padding(app: *App, _: usize, v: f32) void {
    app.share_image.padding = @round(v * MAX_PAD); // slider is 0..1
}

fn toggle_url(app: *App) void {
    app.share_image.show_url = !app.share_image.show_url;
}

fn active_resp(app: *App) ?*const model.ResponseRecord {
    if (app.active_tab >= app.open_count) return null;
    return app.open_tabs[app.active_tab].response;
}

fn save_svg(app: *App) void {
    const resp = active_resp(app) orelse return;
    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const svg = build_svg(a, app, resp) catch return app.toast("Couldn't build the image.", .destructive);
    if (is_mobile) {
        // A phone has no path to write to: the system picker saves the bytes, one save at a time,
        // and poll() reads how it went. With another save still waiting, this one would be
        // dropped and that one's outcome read as ours.
        if (save_guard.busy(app)) return app.toast(save_guard.BUSY_TEXT, .default);
        zigui.napi.picker.save_bytes("response.svg", "image/svg+xml", svg);
        app.share_image.saving = true;
        return;
    }
    const exts = [_][]const u8{"svg"};
    var buf: [1024]u8 = undefined;
    const path = file_pick.save_path(.{ .title = "Save response image", .default_filename = "response.svg", .allowed_extensions = &exts, .filter_name = "SVG images" }, &buf);
    if (path.len == 0) return; // cancelled
    std.Io.Dir.cwd().writeFile(app.sys.io, .{ .sub_path = path, .data = svg }) catch return app.toast("Couldn't write the file", .destructive);
    app.share_image.open = false;
    app.toast("Saved SVG", .success);
}

// Phone: the image's save, once the system picker answers. A cancel keeps the dialog open.
pub fn poll(app: *App) void {
    if (comptime !is_mobile) return;
    const s = &app.share_image;
    if (!s.saving) return;
    const out = zigui.napi.picker.save_outcome() orelse return;
    s.saving = false;
    switch (out) {
        .saved => {
            close(app);
            app.toast("Saved SVG", .success);
        },
        .cancelled => {},
        .failed => app.toast("Couldn't save the image.", .destructive),
    }
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.share_image.open) return null;
    const resp = active_resp(app) orelse return null;
    const t = f.theme;
    const th_v = themes.at(app.share_image.theme);
    const th = &th_v;
    if (is_mobile) return sheet_view(f, app, resp, th);
    if (f.size.width < NARROW) return narrow(f, app, resp, th);
    return modal.centered(f, .{
        .width = @min(1160, f.size.width - 64),
        .height = @min(820, f.size.height - 64),
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        header(f, app, "Pretty screenshot of the current response. Pick a theme, then save it as SVG.", 20),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.row(.{ .grow = 1 }, &.{
            // The full theme list opens in place of the controls, the preview still beside it.
            if (app.share_image.all_open) zigui.col(.{ .width = SIDE_W, .pad = .{ .px = 12 } }, &.{all_themes(f, app)}) else side_controls(f, app),
            zigui.col(.{ .width = 1, .bg = t.border }, &.{}),
            // The preview scrolls: a long body would otherwise stretch the dialog past the window and
            // take Save with it.
            zigui.scroll(&app.share_image.scroll, .{ .grow = 1, .bg = zigui.mix(t.background, t.muted, 0.4) }, zigui.col(.{ .pad = .{ .px = 20 }, .cross = .stretch }, &.{
                preview(f, app, resp, th, @min(1160, f.size.width - 64) - SIDE_W - 1 - 40),
            })),
        }),
    });
}

const SIDE_W: f32 = 320;
const CHIP_W: f32 = 64;
const CHIP_H: f32 = 40;
const CHIP_GAP: f32 = 8;
const LABEL_H: f32 = 18;

fn header(f: *Frame, app: *App, line: []const u8, pad: f32) *Node {
    _ = f;
    _ = app;
    return zigui.row(.{ .cross = .flex_start, .pad = .{ .px = pad } }, &.{
        zigui.col(.{ .grow = 1, .gap = .{ .px = 3 } }, &.{
            zigui.text("Share response as image", .{ .size = 16, .weight = .semi_bold }),
            zigui.text(line, .{ .size = 12, .muted = true }),
        }),
        btn.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Close", .on_click = zigui.on(App, close) }),
    });
}

// A phone: the preview first and largest, the controls under it with Save always in sight. The
// full theme list takes the controls' place, the preview still above it.
fn narrow(f: *Frame, app: *App, resp: *const model.ResponseRecord, th: *const themes.Theme) *Node {
    const t = f.theme;
    const w = f.size.width - 24;
    const bottom = if (app.share_image.all_open)
        zigui.col(.{ .height = @round((f.size.height - 48) * 0.5), .shrink = 0, .pad = .{ .px = 12 } }, &.{all_themes(f, app)})
    else
        // shrink 0: the preview above gives way, never the controls and Save.
        zigui.col(.{ .shrink = 0, .pad = .{ .px = 16 }, .gap = .{ .px = 12 }, .cross = .stretch }, &.{
            theme_title(f, app, w - 32),
            strip(f, app),
            padding_row(f, app),
            zigui.toggle(app.share_image.show_url, "Show URL", .{ .on_change = zigui.on(App, toggle_url), .ctx = app }),
            save_button(),
        });
    return modal.centered(f, .{
        .width = w,
        .height = f.size.height - 48,
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        header(f, app, "Pick a theme, then save it as SVG.", 16),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        zigui.scroll(&app.share_image.scroll, .{ .grow = 1, .bg = zigui.mix(t.background, t.muted, 0.4) }, zigui.col(.{ .pad = .{ .px = 12 }, .cross = .stretch }, &.{
            preview(f, app, resp, th, w - 24),
        })),
        zigui.col(.{ .height = 1, .bg = t.border }, &.{}),
        bottom,
    });
}

// The controls under a phone's preview, about: the strip's title and chips, padding, the URL row
// and their gaps. The preview takes the sheet's room above them.
const SHEET_CONTROLS_H: f32 = 236;

// A phone: the platform's bottom sheet. The preview first, the controls under it (or the full
// theme list in their place), then Cancel and Save in the sheet's bar.
fn sheet_view(f: *Frame, app: *App, resp: *const model.ResponseRecord, th: *const themes.Theme) *Node {
    const t = f.theme;
    const s = &app.share_image;
    const room = zigui.adaptive.sheet_room(f) - 72 - 76; // less the header and the bar
    const below = if (s.all_open)
        zigui.col(.{ .height = @round(room * 0.5), .shrink = 0, .pad = .{ .px = 12 } }, &.{all_themes(f, app)})
    else
        zigui.col(.{ .shrink = 0, .pad = .{ .px = 16 }, .gap = .{ .px = 12 }, .cross = .stretch }, &.{
            theme_title(f, app, zigui.adaptive.sheet_width(f) - 32),
            strip(f, app),
            padding_row(f, app),
            url_row_touch(f, app),
        });
    const above = if (s.all_open) room * 0.5 - 40 else room - SHEET_CONTROLS_H; // 40: the list's title
    const pv = zigui.scroll(&s.scroll, .{ .bg = zigui.mix(t.background, t.muted, 0.4) }, zigui.col(.{ .pad = .{ .px = 12 }, .cross = .stretch }, &.{
        preview(f, app, resp, th, zigui.adaptive.sheet_width(f) - 24),
    }));
    pv.style.max_height = .{ .px = @max(120, above) };
    return zigui.adaptive.sheet(f, .{
        .state = &s.sheet,
        .content = zigui.col(.{}, &.{
            zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 2 } }, &.{
                zigui.text("Share response as image", .{ .size = 16, .weight = .semi_bold, .color = t.foreground }),
                zigui.text("Pick a theme, then save it as SVG.", .{ .size = 12, .color = t.muted_foreground }),
            }),
            pv,
            below,
            zigui.col(.{ .height = 1, .bg = zigui.mix(t.background, t.foreground, 0.08) }, &.{}),
            zigui.row(.{ .pad = .{ .px = 16 }, .cross = .center, .justify = .space_between }, &.{
                zigui.adaptive.button(.{ .label = "Cancel", .style = .gray, .on_click = zigui.on(App, close), .ctx = app }),
                zigui.adaptive.button(.{ .label = "Save", .on_click = zigui.on(App, save_svg), .ctx = app }),
            }),
        }),
        .on_dismiss = sheet_gone,
        .ctx = app,
    });
}

// Touch: the platform's settings row with a switch.
fn url_row_touch(f: *Frame, app: *App) *Node {
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 12 }, .on_click = zigui.on(App, toggle_url), .click_ctx = app }, &.{
        zigui.text("Show URL", .{ .size = 15, .weight = .medium, .color = f.theme.foreground }),
        zigui.row(.{ .grow = 1 }, &.{}),
        zigui.adaptive.toggle(app.share_image.show_url),
    });
}

// The wide layout's left column: theme, padding, URL, and Save at its foot.
fn side_controls(f: *Frame, app: *App) *Node {
    return zigui.col(.{ .width = SIDE_W, .pad = .{ .px = 20 }, .gap = .{ .px = 14 }, .cross = .stretch }, &.{
        theme_title(f, app, SIDE_W - 40),
        strip(f, app),
        padding_row(f, app),
        zigui.toggle(app.share_image.show_url, "Show URL", .{ .on_change = zigui.on(App, toggle_url), .ctx = app }),
        zigui.col(.{ .grow = 1 }, &.{}),
        save_button(),
    });
}

// "Theme", and when the strip can't show every theme, a way to the full list.
fn theme_title(f: *Frame, app: *App, strip_w: f32) *Node {
    const n = themes.count();
    const fits = @as(f32, @floatFromInt(n)) * (CHIP_W + CHIP_GAP) - CHIP_GAP <= strip_w;
    return zigui.row(.{ .height = 24, .cross = .center, .gap = .{ .px = 8 } }, &.{
        zigui.text("Theme", .{ .size = 12, .weight = .semi_bold, .muted = true }),
        zigui.spacer(),
        if (fits) zigui.col(.{}, &.{}) else zigui.row(.{
            .cross = .center,
            .gap = .{ .px = 2 },
            .on_click = zigui.on(App, open_all),
            .click_ctx = app,
            .semantics = &.{ .role = .button, .label = "All themes" },
        }, &.{
            zigui.text(std.fmt.allocPrint(f.arena, "All {d}", .{n}) catch "All", .{ .size = 12, .weight = .semi_bold, .color = f.theme.primary }),
            zigui.icon(.chevron_right, .{ .size = 14, .color = f.theme.primary }),
        }),
    });
}

fn padding_row(f: *Frame, app: *App) *Node {
    const s = &app.share_image;
    s.slider_val[0] = s.padding / MAX_PAD; // keep the thumb in sync with the padding value
    return zigui.row(.{ .cross = .center, .gap = .{ .px = 12 } }, &.{
        zigui.text("Padding", .{ .size = 12, .weight = .semi_bold, .muted = true }),
        zigui.col(.{ .grow = 1 }, &.{zigui.slider(&s.slider_val, &s.slider, .{ .on_change = zigui.on_at(App, set_padding) })}),
        zigui.text(std.fmt.allocPrint(f.arena, "{d}px", .{@as(u32, @intFromFloat(s.padding))}) catch "", .{ .size = 12, .muted = true }),
    });
}

fn save_button() *Node {
    return wide(btn.button("Save SVG", .{ .variant = .default, .size = .sm, .icon = .save, .fill = true, .on_click = zigui.on(App, save_svg) }));
}

// Every theme in one row that scrolls across, the app's own and its kind first. The order holds
// while the dialog is open, so a pick never moves the chips under the finger.
fn strip(f: *Frame, app: *App) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    for (strip_order(app)) |i| kids.append(f.arena, chip(f, app, i)) catch {};
    return zigui.scroll(&app.share_image.strip_scroll, .{ .height = CHIP_H + LABEL_H, .axis = .horizontal }, zigui.row(.{ .gap = .{ .px = CHIP_GAP } }, kids.toOwnedSlice(f.arena) catch &.{}));
}

// The strip holds the first 64 themes in this order; the "All N" list still shows every theme.
var g_order: [64]usize = undefined;

fn strip_order(app: *App) []const usize {
    const n = @min(themes.count(), g_order.len);
    const got = themes.picks(themes.index_of(app.theme_id), g_order[0..n]);
    return g_order[0..got];
}

// A theme as a tiny window: its background, border and three of its JSON hues.
fn mini(f: *Frame, th: themes.Theme, w: f32, h: f32, sel: bool) *Node {
    const t = f.theme;
    var dots: std.ArrayList(*Node) = .empty;
    for ([_]Rgba{ th.key, th.string, th.number }) |c| dots.append(f.arena, zigui.col(.{ .width = 8, .height = 8, .radius = 4, .bg = c }, &.{})) catch {};
    return zigui.row(.{
        .width = w,
        .height = h,
        .shrink = 0,
        .radius = 8,
        .bg = th.window_bg,
        .border = if (sel) t.primary else th.window_border,
        .border_width = if (sel) 2 else 1,
        .cross = .center,
        .justify = .center,
        .gap = .{ .px = 4 },
    }, dots.toOwnedSlice(f.arena) catch &.{});
}

const SwatchCtx = struct { app: *App, i: usize };

fn chip(f: *Frame, app: *App, i: usize) *Node {
    const sel = app.share_image.theme == i;
    const p = f.arena.create(SwatchCtx) catch unreachable;
    p.* = .{ .app = app, .i = i };
    const sem = f.arena.create(zigui.semantics.Semantics) catch unreachable;
    sem.* = .{ .role = .radio, .label = themes.name(i), .flags = .{ .selected = sel } };
    const t = f.theme;
    return zigui.col(.{ .width = CHIP_W, .shrink = 0, .gap = .{ .px = 4 }, .on_click = swatch_click, .click_ctx = p, .semantics = sem }, &.{
        mini(f, themes.at(i), CHIP_W, CHIP_H, sel),
        zigui.text(themes.name(i), .{ .size = 10, .color = if (sel) t.foreground else t.muted_foreground, .truncate = true }),
    });
}

fn swatch_click(ctx: ?*anyopaque) void {
    const p: *SwatchCtx = @ptrCast(@alignCast(ctx.?));
    p.app.share_image.theme = p.i;
}

fn open_all(app: *App) void {
    app.share_image.all_open = true;
    app.share_image.all_scroll = .{};
}

fn close_all(app: *App) void {
    app.share_image.all_open = false;
}

// Every theme, dark then light, each a row with its tiny window and a check on the chosen one.
// Picking one keeps the list open, so themes can be compared against the preview.
fn all_themes(f: *Frame, app: *App) *Node {
    const t = f.theme;
    var rows: std.ArrayList(*Node) = .empty;
    for ([_]bool{ true, false }) |dark| {
        rows.append(f.arena, zigui.row(.{ .height = 28, .cross = .flex_end, .pad = .{ .px = 8 } }, &.{
            zigui.text(if (dark) "Dark" else "Light", .{ .size = 12, .weight = .semi_bold, .muted = true }),
        })) catch {};
        for (0..themes.count()) |i| {
            if (themes.is_dark(i) != dark) continue;
            rows.append(f.arena, list_row(f, app, i)) catch {};
        }
    }
    return zigui.col(.{ .grow = 1, .cross = .stretch }, &.{
        zigui.row(.{ .height = 40, .cross = .center, .gap = .{ .px = 4 } }, &.{
            btn.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .chevron_left, .a11y_label = "Back", .on_click = zigui.on(App, close_all) }),
            zigui.text("All themes", .{ .size = 14, .weight = .semi_bold, .color = t.foreground }),
        }),
        zigui.scroll(&app.share_image.all_scroll, .{ .grow = 1 }, zigui.col(.{ .cross = .stretch }, rows.toOwnedSlice(f.arena) catch &.{})),
    });
}

fn list_row(f: *Frame, app: *App, i: usize) *Node {
    const t = f.theme;
    const sel = app.share_image.theme == i;
    const p = f.arena.create(SwatchCtx) catch unreachable;
    p.* = .{ .app = app, .i = i };
    const sem = f.arena.create(zigui.semantics.Semantics) catch unreachable;
    sem.* = .{ .role = .radio, .label = themes.name(i), .flags = .{ .selected = sel } };
    return zigui.row(.{
        .height = 48,
        .cross = .center,
        .gap = .{ .px = 12 },
        .pad = .{ .px = 8 },
        .radius = 8,
        .bg = if (sel) zigui.mix(t.background, t.primary, 0.12) else null,
        .on_click = swatch_click,
        .click_ctx = p,
        .semantics = sem,
    }, &.{
        mini(f, themes.at(i), 44, 30, false),
        zigui.text(themes.name(i), .{ .size = 14, .color = t.foreground, .truncate = true }),
        zigui.spacer(),
        if (sel) zigui.icon(.check, .{ .size = 16, .color = t.primary }) else zigui.col(.{}, &.{}),
    });
}

// Full-width button: a Btn leaf has a definite measured width that a cross-stretch parent
// won't widen, so grow it along a row's main (horizontal) axis instead.
fn wide(b: *Node) *Node {
    b.style.flex_grow = 1;
    return zigui.row(.{}, &.{b});
}

// The live preview, as zigui nodes.

// `width`: the preview box's, which the method, status, time, size and sent line fits into.
fn preview(f: *Frame, app: *App, resp: *const model.ResponseRecord, th: *const themes.Theme, width: f32) *Node {
    const s = &app.share_image;
    const method = if (app.active_tab < app.open_count) @tagName(app.editors.method) else "GET";
    const status = std.fmt.allocPrint(f.arena, "{d} {s}", .{ resp.status_code, resp.status_text }) catch "";

    var chrome: std.ArrayList(*Node) = .empty;
    chrome.append(f.arena, dot(0xFF5F57)) catch {};
    chrome.append(f.arena, dot(0xFEBC2E)) catch {};
    chrome.append(f.arena, dot(0x28C840)) catch {};
    if (s.show_url) chrome.append(f.arena, zigui.row(.{ .grow = 1, .bg = th.url_bar_bg, .radius = 6, .pad = .{ .px = 8 }, .cross = .center }, &.{
        zigui.text(resp.url, .{ .size = 11, .font_family = fonts.mono, .color = th.url_bar_text, .truncate = true }),
    })) catch {};

    return zigui.col(.{ .bg = th.backdrop, .pad = .{ .px = s.padding }, .radius = 10 }, &.{
        zigui.col(.{ .bg = th.window_bg, .radius = 10, .border = th.window_border, .border_width = 1 }, &.{
            zigui.row(.{ .height = 40, .cross = .center, .pad = .{ .px = 12 }, .gap = .{ .px = 8 }, .bg = th.chrome_bg }, chrome.toOwnedSlice(f.arena) catch &.{}),
            zigui.col(.{ .height = 1, .bg = th.chrome_border }, &.{}),
            zigui.col(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 12 } }, &.{
                meta_row(f, resp, th, method, status, width - 2 * s.padding - 2 - 32),
                body_lines(f, app, resp, th),
                zigui.row(.{ .cross = .center }, &.{
                    zigui.spacer(),
                    zigui.text("Dover", .{ .size = 10, .weight = .semi_bold, .color = th.watermark_text }),
                }),
            }),
        }),
    });
}

const META_GAP: f32 = 8;
const META_ROW_GAP: f32 = 6;

// The method, status, time and size, then the sent time at the right. No item ever breaks inside:
// when they don't fit `room` across, the row breaks between items, the sent time on a line of its
// own at the left when it is the one that doesn't fit.
fn meta_row(f: *Frame, resp: *const model.ResponseRecord, th: *const themes.Theme, method: []const u8, status: []const u8, room: f32) *Node {
    const small: zigui.TextOpts = .{ .size = 11, .color = th.watermark_text };
    const pill_txt: zigui.TextOpts = .{ .size = 11, .weight = .semi_bold, .font_family = fonts.mono };
    const dur = format.duration(f.arena, resp.duration_ms);
    const size = format.size(f.arena, resp.size_bytes);
    const sent = sent_stamp(f, resp);
    const Item = struct { node: *Node, w: f32 };
    const items = [_]Item{
        .{ .node = pill(method, themes.method_color(method), th.pill_text), .w = f.text_width(method, pill_txt) + 12 },
        .{ .node = pill(status, themes.status_color(resp.status_code), th.pill_text), .w = f.text_width(status, pill_txt) + 12 },
        .{ .node = zigui.text(dur, small), .w = f.text_width(dur, small) },
        .{ .node = zigui.text(size, small), .w = f.text_width(size, small) },
    };
    const sent_w = if (sent.len == 0) 0 else f.text_width(sent, small);
    // Lay the items into lines greedily; the sent time joins the last line when it fits there.
    var lines: std.ArrayList(*Node) = .empty;
    var line: std.ArrayList(*Node) = .empty;
    var used: f32 = 0;
    for (items) |it| {
        const need = if (line.items.len == 0) it.w else used + META_GAP + it.w;
        if (line.items.len > 0 and need > room) {
            lines.append(f.arena, meta_line(f, line.items)) catch {};
            line = .empty;
            used = it.w;
        } else used = need;
        line.append(f.arena, it.node) catch {};
    }
    if (sent.len > 0 and used + META_GAP * 2 + sent_w <= room) {
        line.append(f.arena, zigui.spacer()) catch {};
        line.append(f.arena, zigui.text(sent, small)) catch {};
        lines.append(f.arena, meta_line(f, line.items)) catch {};
    } else {
        lines.append(f.arena, meta_line(f, line.items)) catch {};
        if (sent.len > 0) lines.append(f.arena, zigui.text(sent, small)) catch {};
    }
    return zigui.col(.{ .gap = .{ .px = META_ROW_GAP } }, lines.toOwnedSlice(f.arena) catch &.{});
}

fn meta_line(f: *Frame, kids: []const *Node) *Node {
    return zigui.row(.{ .cross = .center, .gap = .{ .px = META_GAP } }, f.arena.dupe(*Node, kids) catch &.{});
}

fn dot(color: u32) *Node {
    return zigui.col(.{ .width = 11, .height = 11, .radius = 6, .bg = Rgba.from_hex(color) }, &.{});
}

fn pill(label: []const u8, bg: Rgba, text: Rgba) *Node {
    return zigui.row(.{ .bg = bg, .radius = 5, .pad = .{ .px = 6 }, .cross = .center }, &.{
        zigui.text(label, .{ .size = 11, .weight = .semi_bold, .color = text, .font_family = fonts.mono }),
    });
}

fn sent_stamp(f: *Frame, resp: *const model.ResponseRecord) []const u8 {
    if (resp.sent_at == 0) return "Sent";
    return std.fmt.allocPrint(f.arena, "Sent {s}", .{format.iso_datetime(f.arena, resp.sent_at)}) catch "Sent";
}

// The body, pretty-printed + JSON-highlighted, capped to MAX_LINES.
fn body_lines(f: *Frame, app: *App, resp: *const model.ResponseRecord, th: *const themes.Theme) *Node {
    const body = pretty_body(f.arena, resp.body_text);
    var rows: std.ArrayList(*Node) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        if (n >= MAX_LINES) {
            rows.append(f.arena, zigui.text("...", .{ .size = 12, .font_family = fonts.mono, .color = th.punct })) catch {};
            break;
        }
        rows.append(f.arena, line_spans(f, line, th)) catch {};
        n += 1;
    }
    _ = app;
    return zigui.col(.{ .bg = th.body_bg }, rows.toOwnedSlice(f.arena) catch &.{});
}

fn line_spans(f: *Frame, line: []const u8, th: *const themes.Theme) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    var toks = Tokenizer{ .src = line };
    while (toks.next()) |tok| {
        kids.append(f.arena, zigui.text(tok.text, .{ .size = 12, .font_family = fonts.mono, .color = cat_color(tok.cat, th) })) catch {};
    }
    if (kids.items.len == 0) kids.append(f.arena, zigui.text(" ", .{ .size = 12, .font_family = fonts.mono })) catch {};
    return zigui.row(.{}, kids.toOwnedSlice(f.arena) catch &.{});
}

fn pretty_body(a: std.mem.Allocator, src: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    const capped = if (src.len > MAX_BODY) src[0..MAX_BODY] else src;
    if (trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '[')) {
        const buf = a.alloc(u8, capped.len * 2 + 64) catch return capped;
        const n = pretty.json(buf, capped);
        return buf[0..n];
    }
    return capped;
}

// The JSON tokenizer behind both the preview and the SVG.

const Cat = enum { key, string, number, boolean, nul, punct, plain };
const Tok = struct { text: []const u8, cat: Cat };

fn cat_color(c: Cat, th: *const themes.Theme) Rgba {
    return switch (c) {
        .key => th.key,
        .string => th.string,
        .number => th.number,
        .boolean => th.boolean,
        .nul => th.nul,
        .punct => th.punct,
        .plain => th.body_text,
    };
}

const Tokenizer = struct {
    src: []const u8,
    i: usize = 0,

    fn next(self: *Tokenizer) ?Tok {
        if (self.i >= self.src.len) return null;
        const start = self.i;
        const c = self.src[self.i];
        // whitespace + structural punctuation
        if (c == ' ' or c == '\t') {
            while (self.i < self.src.len and (self.src[self.i] == ' ' or self.src[self.i] == '\t')) self.i += 1;
            return .{ .text = self.src[start..self.i], .cat = .plain };
        }
        if (c == '{' or c == '}' or c == '[' or c == ']' or c == ',' or c == ':') {
            self.i += 1;
            return .{ .text = self.src[start..self.i], .cat = .punct };
        }
        if (c == '"') {
            self.i += 1;
            while (self.i < self.src.len) : (self.i += 1) {
                if (self.src[self.i] == '\\') {
                    self.i += 1;
                    continue;
                }
                if (self.src[self.i] == '"') {
                    self.i += 1;
                    break;
                }
            }
            // A quoted token followed (after spaces) by ':' is an object key.
            var j = self.i;
            while (j < self.src.len and (self.src[j] == ' ' or self.src[j] == '\t')) j += 1;
            const is_key = j < self.src.len and self.src[j] == ':';
            return .{ .text = self.src[start..self.i], .cat = if (is_key) .key else .string };
        }
        if ((c >= '0' and c <= '9') or c == '-') {
            while (self.i < self.src.len and is_num(self.src[self.i])) self.i += 1;
            return .{ .text = self.src[start..self.i], .cat = .number };
        }
        // bareword: true/false/null else plain
        while (self.i < self.src.len and is_word(self.src[self.i])) self.i += 1;
        if (self.i == start) self.i += 1; // never stall
        const w = self.src[start..self.i];
        const cat: Cat = if (std.mem.eql(u8, w, "true") or std.mem.eql(u8, w, "false"))
            .boolean
        else if (std.mem.eql(u8, w, "null"))
            .nul
        else
            .plain;
        return .{ .text = w, .cat = cat };
    }
};

fn is_num(c: u8) bool {
    return (c >= '0' and c <= '9') or c == '-' or c == '+' or c == '.' or c == 'e' or c == 'E';
}
fn is_word(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

// The SVG export.

const CW: f32 = 7.8; // monospace advance at 13px
const LH: f32 = 20; // body line height

fn build_svg(a: std.mem.Allocator, app: *App, resp: *const model.ResponseRecord) ![]const u8 {
    const s = &app.share_image;
    const th_v = themes.at(s.theme);
    const th = &th_v;
    const body = pretty_body(a, resp.body_text);

    // Geometry: the widest body line sets the width; line count sets the height.
    var maxw: usize = 40;
    var nlines: usize = 0;
    {
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |line| {
            if (nlines >= MAX_LINES) break;
            maxw = @max(maxw, line.len);
            nlines += 1;
        }
    }
    const inner_pad: f32 = 16;
    const chrome_h: f32 = 40;
    const header_h: f32 = 40;
    // Cap the width so one long line can't stretch the image into a sliver; longer lines clip
    // at the window edge (the whole content is clipped to the rounded window below).
    const content_w: f32 = @as(f32, @floatFromInt(maxw)) * CW + inner_pad * 2;
    const win_w: f32 = std.math.clamp(content_w, 680, 900);
    const body_h: f32 = @as(f32, @floatFromInt(nlines)) * LH;
    const win_h: f32 = chrome_h + header_h + body_h + inner_pad * 2 + 24; // + watermark
    const pad = s.padding; // honor the padding directly (0 = window fills, no gradient margin)
    const W = win_w + pad * 2;
    const H = win_h + pad * 2;

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.print(
        \\<svg xmlns="http://www.w3.org/2000/svg" width="{d}" height="{d}" viewBox="0 0 {d} {d}" font-family="ui-monospace,Menlo,Consolas,monospace">
        \\<defs><linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
        \\<stop offset="0" stop-color="{s}"/><stop offset="1" stop-color="{s}"/></linearGradient>
        \\<clipPath id="win"><rect x="{d}" y="{d}" width="{d}" height="{d}" rx="12"/></clipPath></defs>
        \\<rect width="{d}" height="{d}" rx="16" fill="url(#bg)"/>
        \\<rect x="{d}" y="{d}" width="{d}" height="{d}" rx="12" fill="{s}" stroke="{s}"/>
        \\<g clip-path="url(#win)">
        \\<rect x="{d}" y="{d}" width="{d}" height="{d}" fill="{s}"/>
        \\<rect x="{d}" y="{d}" width="{d}" height="1" fill="{s}"/>
        \\
    , .{
        W,                    H,                       W, H,
        hexs(a, th.backdrop), hexs(a, th.backdrop_to),
        pad,   pad,   win_w,                 win_h, // clip rect = the window
        W,     H,     pad,                   pad,
        win_w, win_h, hexs(a, th.window_bg), hexs(a, th.window_border),
        pad, pad, win_w, chrome_h, hexs(a, th.chrome_bg), // chrome (top corners rounded by the clip)
        pad, pad + chrome_h, win_w, hexs(a, th.chrome_border), // chrome bottom border
    });

    // Traffic lights.
    const cy = pad + 20;
    for ([_]u32{ 0xFF5F57, 0xFEBC2E, 0x28C840 }, 0..) |c, i| {
        try w.print("<circle cx=\"{d}\" cy=\"{d}\" r=\"6\" fill=\"#{X:0>6}\"/>\n", .{ pad + 20 + @as(f32, @floatFromInt(i)) * 20, cy, c });
    }
    // URL in the chrome (optional).
    if (s.show_url) {
        try w.print("<text x=\"{d}\" y=\"{d}\" font-size=\"11\" fill=\"{s}\">{s}</text>\n", .{ pad + 84, cy + 4, hexs(a, th.url_bar_text), xml(a, resp.url) });
    }

    // Header row: method + status pills, time, size.
    const hy = pad + chrome_h;
    const method = if (app.active_tab < app.open_count) @tagName(app.editors.method) else "GET";
    try pill_svg(a, w, pad + inner_pad, hy + 10, method, th.pill_text, themes.method_color(method));
    const status = try std.fmt.allocPrint(a, "{d} {s}", .{ resp.status_code, resp.status_text });
    const status_x = pad + inner_pad + @as(f32, @floatFromInt(method.len)) * CW + 22;
    try pill_svg(a, w, status_x, hy + 10, status, th.pill_text, themes.status_color(resp.status_code));
    // time + size, left-aligned just past the status pill (as in the live preview).
    const meta = try std.fmt.allocPrint(a, "{s}   {s}", .{ format.duration(a, resp.duration_ms), format.size(a, resp.size_bytes) });
    const meta_x = status_x + @as(f32, @floatFromInt(status.len)) * CW + 12 + 12;
    try w.print("<text x=\"{d}\" y=\"{d}\" font-size=\"11\" fill=\"{s}\">{s}</text>\n", .{ meta_x, hy + 24, hexs(a, th.watermark_text), meta });
    // Sent timestamp, right-aligned.
    if (resp.sent_at != 0) {
        const sent = try std.fmt.allocPrint(a, "Sent {s}", .{format.iso_datetime(a, resp.sent_at)});
        try w.print("<text x=\"{d}\" y=\"{d}\" text-anchor=\"end\" font-size=\"11\" fill=\"{s}\">{s}</text>\n", .{ pad + win_w - inner_pad, hy + 24, hexs(a, th.watermark_text), xml(a, sent) });
    }

    // Body: one <text> per line, one <tspan> per token.
    var by = pad + chrome_h + header_h + inner_pad + 12;
    var it = std.mem.splitScalar(u8, body, '\n');
    var ln: usize = 0;
    while (it.next()) |line| : (by += LH) {
        if (ln >= MAX_LINES) break;
        ln += 1;
        try w.print("<text x=\"{d}\" y=\"{d}\" font-size=\"13\" xml:space=\"preserve\">", .{ pad + inner_pad, by });
        var toks = Tokenizer{ .src = line };
        while (toks.next()) |tok| {
            try w.print("<tspan fill=\"{s}\">{s}</tspan>", .{ hexs(a, cat_color(tok.cat, th)), xml(a, tok.text) });
        }
        try w.writeAll("</text>\n");
    }

    // Watermark.
    try w.print("<text x=\"{d}\" y=\"{d}\" text-anchor=\"end\" font-size=\"10\" font-weight=\"600\" fill=\"{s}\">Dover</text>\n", .{ pad + win_w - inner_pad, pad + win_h - 12, hexs(a, th.watermark_text) });
    try w.writeAll("</g></svg>\n");
    return aw.written();
}

fn pill_svg(a: std.mem.Allocator, w: anytype, x: f32, y: f32, label: []const u8, text: Rgba, bg: Rgba) !void {
    const pw = @as(f32, @floatFromInt(label.len)) * CW + 12;
    try w.print("<rect x=\"{d}\" y=\"{d}\" width=\"{d}\" height=\"20\" rx=\"5\" fill=\"{s}\"/>", .{ x, y, pw, hexs(a, bg) });
    try w.print("<text x=\"{d}\" y=\"{d}\" font-size=\"11\" font-weight=\"600\" fill=\"{s}\">{s}</text>\n", .{ x + 6, y + 14, hexs(a, text), xml(a, label) });
}

fn hexs(a: std.mem.Allocator, c: Rgba) []const u8 {
    const r: u8 = @intFromFloat(@round(std.math.clamp(c.r, 0, 1) * 255));
    const g: u8 = @intFromFloat(@round(std.math.clamp(c.g, 0, 1) * 255));
    const b: u8 = @intFromFloat(@round(std.math.clamp(c.b, 0, 1) * 255));
    return std.fmt.allocPrint(a, "#{X:0>2}{X:0>2}{X:0>2}", .{ r, g, b }) catch "#000";
}

// XML-escape a text run for SVG content.
fn xml(a: std.mem.Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| switch (c) {
        '&' => out.appendSlice(a, "&amp;") catch {},
        '<' => out.appendSlice(a, "&lt;") catch {},
        '>' => out.appendSlice(a, "&gt;") catch {},
        else => out.append(a, c) catch {},
    };
    return out.items;
}
