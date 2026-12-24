const std = @import("std");
const save_guard = @import("../../core/save_guard.zig");
const builtin = @import("builtin");
const zigui = @import("zigui");
const btn = @import("../../core/widget/button.zig"); // the phone's capsule, the desktop's button
const Frame = zigui.Frame;
const Node = zigui.Node;
const App = @import("../../app.zig").App;
const file_pick = @import("../../core/file_pick.zig");
const model = @import("../../model/root.zig");
const modal = @import("../../core/widget/modal.zig");
const ids = @import("../../store/ids.zig");
const dvex = @import("../../store/dvex.zig");
const environments = @import("environments.zig");
const VarStore = @import("../../store/VarStore.zig");
const undo_toast = @import("undo_toast.zig");
const manager = @import("manager.zig");

const PASS_ID: u32 = 6000;
const CONFIRM_ID: u32 = 6001;
const ERR_H: f32 = 16; // one line of 12px error text
const MIN_LEN = 8;

const Mode = enum { export_, import_ };

// A phone shows the dialog as a bottom sheet and saves through the system's picker, from memory.
const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

pub const State = struct {
    open: bool = false,
    mode: Mode = .export_,
    all: bool = true,
    env_id: [ids.SAFE_MAX]u8 = undefined,
    env_id_len: usize = 0,
    env_name: [96]u8 = undefined,
    env_name_len: usize = 0,
    file: [512]u8 = undefined,
    file_len: usize = 0,
    pass: zigui.TextField = .{},
    confirm: zigui.TextField = .{},
    focused: u32 = 0,
    reveal_pass: bool = false,
    reveal_confirm: bool = false,
    err: []const u8 = "",
    // Environments in the file named like ones here: the import asks once what to do with them.
    clashes: usize = 0,
    // The file, opened by the passphrase once, held while the dialog asks about clashes.
    opened: ?dvex.Opened = null,
    sheet: zigui.adaptive.SheetState = .{},
    // Phone: the sealed file waiting for the sheet to go before the save picker opens, and a
    // save in flight whose outcome poll() lands.
    bundle: ?[]u8 = null,
    bundle_name: [128]u8 = undefined,
    bundle_name_len: usize = 0,
    saving: bool = false,

    fn env_id_slice(self: *const State) []const u8 {
        return self.env_id[0..self.env_id_len];
    }
    fn env_name_slice(self: *const State) []const u8 {
        return self.env_name[0..self.env_name_len];
    }
    fn file_path(self: *const State) []const u8 {
        return self.file[0..self.file_len];
    }
};

pub fn open_export(app: *App) void {
    if (!app.vars_ok) return;
    const s = &app.dvex_dialog;
    reset(s);
    s.mode = .export_;
    s.all = true;
    // A phone has no manager selection: the scope offered is the active environment.
    const sel = if (is_mobile) app.var_store.active_environment else app.env_manager.sel_id();
    if (sel.len > 0) {
        copy(&s.env_id, &s.env_id_len, sel);
        if (find_env(app, sel)) |e| copy(&s.env_name, &s.env_name_len, e.name);
    }
    show(s);
}

pub fn open_import(app: *App) void {
    if (!app.vars_ok) return;
    file_pick.open_once(.{ .title = "Import variables", .allowed_extensions = &.{"dvex"}, .filter_name = "Dover variables" }, app, on_dvex_pick);
}

fn on_dvex_pick(ctx: *anyopaque, picked: []const u8, _: []const u8) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const s = &app.dvex_dialog;
    reset(s);
    s.mode = .import_;
    copy(&s.file, &s.file_len, picked);
    show(s);
}

// Phone: the sheet comes up fresh each time it opens.
fn show(s: *State) void {
    s.sheet = .{};
    s.open = true;
}

fn reset(s: *State) void {
    scrub(s);
    s.focused = 0;
    s.reveal_pass = false;
    s.reveal_confirm = false;
    s.err = "";
    s.clashes = 0;
    s.env_id_len = 0;
    s.env_name_len = 0;
    s.file_len = 0;
}

fn close(app: *App) void {
    if (is_mobile and app.dvex_dialog.open) return zigui.adaptive.sheet_dismiss(&app.dvex_dialog.sheet);
    scrub(&app.dvex_dialog);
    app.dvex_dialog.open = false;
}

// Phone Back: as Cancel.
pub fn dismiss(app: *App) void {
    close(app);
}

// Phone: the sheet has gone (a button, a swipe, a tap outside). A file sealed by Export is
// handed to the system's save picker now, from memory: no copy of it lands on the app's disk.
fn sheet_gone(ctx: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const s = &app.dvex_dialog;
    scrub(s);
    s.open = false;
    const bundle = s.bundle orelse return;
    s.bundle = null;
    defer app.sys.gpa.free(bundle);
    // The system picker takes one save at a time: with another still waiting, this one would be
    // dropped and that one's outcome read as ours.
    if (save_guard.busy(app)) return app.toast(save_guard.BUSY_TEXT, .default);
    zigui.napi.picker.save_bytes(s.bundle_name[0..s.bundle_name_len], "application/octet-stream", bundle);
    s.saving = true;
}

// Phone: an export's save, once the system picker answers.
pub fn poll(app: *App) void {
    if (comptime !is_mobile) return;
    const s = &app.dvex_dialog;
    if (!s.saving) return;
    const out = zigui.napi.picker.save_outcome() orelse return;
    s.saving = false;
    switch (out) {
        .saved => app.toast("Variables exported", .success),
        .cancelled => {},
        .failed => app.toast("Couldn't save the file.", .destructive),
    }
}

pub fn forget(s: *State, gpa: std.mem.Allocator) void {
    scrub(s);
    if (s.bundle) |b| gpa.free(b); // sealed bytes a phone held for the save picker
    s.bundle = null;
    std.debug.assert(s.opened == null and s.pass.len == 0);
}

// The passphrase sits in these buffers as plaintext; do not leave it there.
fn scrub(s: *State) void {
    if (s.opened) |*o| o.close();
    s.opened = null;
    std.crypto.secureZero(u8, &s.pass.buf);
    std.crypto.secureZero(u8, &s.confirm.buf);
    s.pass.len = 0;
    s.confirm.len = 0;
}

pub fn view(f: *Frame, app: *App) ?*Node {
    if (!app.dvex_dialog.open) return null;
    const s = &app.dvex_dialog;
    if (is_mobile) return zigui.adaptive.sheet(f, .{
        .state = &s.sheet,
        .content = zigui.col(.{}, &.{ header(s), body(f, app, s), footer(s) }),
        .on_dismiss = sheet_gone,
        .ctx = app,
    });
    return modal.centered(f, .{
        .width = 460,
        .on_dismiss = zigui.on(App, close),
        .ctx = app,
    }, &.{
        header(s),
        body(f, app, s),
        footer(s),
    });
}

fn header(s: *State) *Node {
    const exporting = s.mode == .export_;
    return zigui.col(.{ .pad = .{ .px = 20 }, .gap = .{ .px = 4 } }, &.{
        zigui.row(.{ .cross = .center, .justify = .space_between }, &.{
            zigui.text(if (exporting) "Export variables" else "Import variables", .{ .size = 16, .weight = .semi_bold }),
            btn.button("", .{ .variant = .ghost, .size = .icon_sm, .icon = .close, .a11y_label = "Close", .on_click = zigui.on(App, close) }),
        }),
        zigui.text(if (exporting)
            "Encrypt your variables with a passphrase. You'll need it to import them again."
        else if (s.clashes > 0)
            "Some names are already taken here."
        else
            "Enter the passphrase this file was exported with.", .{ .size = 13, .muted = true }),
    });
}

fn body(f: *Frame, app: *App, s: *State) *Node {
    var kids: std.ArrayList(*Node) = .empty;
    if (s.mode == .export_) {
        if (s.env_id_len > 0) kids.append(f.arena, scope_picker(f, app, s)) catch {};
        kids.append(f.arena, field(f, app, "Passphrase", &s.pass, PASS_ID, null)) catch {};
        const mismatch = s.pass.len > 0 and s.confirm.len > 0 and !std.mem.eql(u8, s.pass.slice(), s.confirm.slice());
        kids.append(f.arena, field(f, app, "Confirm passphrase", &s.confirm, CONFIRM_ID, if (mismatch) "Passphrases don't match." else s.err)) catch {};
    } else if (s.clashes > 0) {
        const q = std.fmt.allocPrint(f.arena, "{d} environment{s} in this file {s} the same name as one here. Update takes the file's values and keeps variables that are only here; Keep Both adds the file's as copies.", .{
            s.clashes,
            if (s.clashes == 1) "" else "s",
            if (s.clashes == 1) "has" else "have",
        }) catch "";
        kids.append(f.arena, zigui.text(q, .{ .size = 13 })) catch {};
    } else {
        kids.append(f.arena, file_row(f, s)) catch {};
        kids.append(f.arena, field(f, app, "Passphrase", &s.pass, PASS_ID, s.err)) catch {};
    }
    if (s.clashes > 0 and s.err.len > 0) kids.append(f.arena, zigui.text(s.err, .{ .size = 12, .color = f.theme.destructive })) catch {};
    // A tap beside a field drops its focus. With no field (the clash question) there is nothing
    // to drop, and a clickable box of text alone would read as one button.
    const fields = s.mode == .export_ or s.clashes == 0;
    return zigui.col(.{
        .pad = .{ .px = 20 },
        .gap = .{ .px = 14 },
        .on_click = if (fields) zigui.on(App, blur) else null,
        .click_ctx = app,
    }, kids.toOwnedSlice(f.arena) catch &.{});
}

fn scope_picker(f: *Frame, app: *App, s: *State) *Node {
    const label = std.fmt.allocPrint(f.arena, "This environment ({s})", .{s.env_name_slice()}) catch "This environment";
    return zigui.col(.{ .gap = .{ .px = 6 } }, &.{
        zigui.text("Scope", .{ .size = 12, .muted = true }),
        zigui.row(.{ .gap = .{ .px = 8 } }, &.{
            seg(f, app, "All environments", s.all, zigui.on(App, pick_all)),
            seg(f, app, label, !s.all, zigui.on(App, pick_env)),
        }),
    });
}

fn seg(f: *Frame, app: *App, label: []const u8, on: bool, cb: zigui.ClickFn) *Node {
    const t = f.theme;
    return zigui.row(.{
        .grow = 1,
        .basis = 0,
        .height = 32,
        .cross = .center,
        .justify = .center,
        .radius = 6,
        .border = if (on) t.primary else t.input,
        .border_width = 1,
        .bg = if (on) zigui.mix(t.background, t.primary, 0.14) else null,
        .hover_bg = if (on) null else zigui.mix(t.background, t.muted, 0.5),
        .on_click = cb,
        .click_ctx = app,
    }, &.{
        // Flanking spacers, not Cfg.pad (uniform-only, would clip against the 32px height).
        zigui.col(.{ .width = 10 }, &.{}),
        zigui.row(.{ .grow = 1, .basis = 0, .cross = .center, .justify = .center }, &.{
            zigui.text(label, .{ .size = 12, .weight = if (on) .medium else .normal, .color = if (on) t.foreground else t.muted_foreground, .truncate = true }),
        }),
        zigui.col(.{ .width = 10 }, &.{}),
    });
}

fn pick_all(app: *App) void {
    app.dvex_dialog.all = true;
    app.dvex_dialog.err = "";
}
fn pick_env(app: *App) void {
    app.dvex_dialog.all = false;
    app.dvex_dialog.err = "";
}

fn file_row(f: *Frame, s: *State) *Node {
    const t = f.theme;
    return zigui.col(.{ .gap = .{ .px = 6 } }, &.{
        zigui.text("File", .{ .size = 12, .muted = true }),
        zigui.row(.{ .cross = .center, .gap = .{ .px = 8 }, .pad = .{ .px = 10 }, .height = 34, .radius = 6, .bg = t.muted }, &.{
            zigui.icon(.file_up, .{ .size = 14, .color = t.muted_foreground }),
            zigui.text(std.fs.path.basename(s.file_path()), .{ .size = 13, .truncate = true }),
        }),
    });
}

// `err` null: the field has no line for an error. Otherwise the line is always there, empty
// until something is wrong, so an error doesn't grow the dialog and move its buttons.
fn field(f: *Frame, app: *App, label: []const u8, tf: *zigui.TextField, id: u32, err: ?[]const u8) *Node {
    const s = &app.dvex_dialog;
    const fc = f.arena.create(FieldCtx) catch return zigui.col(.{}, &.{});
    fc.* = .{ .app = app, .id = id };
    var kids: std.ArrayList(*Node) = .empty;
    kids.append(f.arena, zigui.text(label, .{ .size = 12, .muted = true })) catch {};
    // on_focus and on_reveal_toggle both receive `.ctx`, so both callbacks must be typed for it.
    kids.append(f.arena, zigui.text_input(tf, .{
        .id = id,
        .size = .default,
        .placeholder = "",
        .a11y_label = label,
        .focused = s.focused == id,
        .on_focus = zigui.on(FieldCtx, field_focus),
        .ctx = fc,
        .kind = .password,
        .reveal = revealed(s, id),
        .on_reveal_toggle = zigui.on(FieldCtx, field_reveal),
        .invalid = if (err) |e| e.len > 0 else false,
    })) catch {};
    if (err) |e| kids.append(f.arena, zigui.col(.{ .height = ERR_H, .shrink = 0 }, &.{
        zigui.text(e, .{ .size = 12, .color = f.theme.destructive, .truncate = true }),
    })) catch {};
    return zigui.col(.{ .gap = .{ .px = 6 } }, kids.toOwnedSlice(f.arena) catch &.{});
}

const FieldCtx = struct { app: *App, id: u32 };
fn field_focus(fc: *FieldCtx) void {
    fc.app.dvex_dialog.focused = fc.id;
    fc.app.dvex_dialog.err = "";
}
fn field_reveal(fc: *FieldCtx) void {
    const s = &fc.app.dvex_dialog;
    if (fc.id == CONFIRM_ID) s.reveal_confirm = !s.reveal_confirm else s.reveal_pass = !s.reveal_pass;
}
fn revealed(s: *State, id: u32) bool {
    return if (id == CONFIRM_ID) s.reveal_confirm else s.reveal_pass;
}
fn blur(app: *App) void {
    app.dvex_dialog.focused = 0;
}

fn footer(s: *State) *Node {
    const exporting = s.mode == .export_;
    if (!exporting and s.clashes > 0) return zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .flex_end, .gap = .{ .px = 8 } }, &.{
        btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) }),
        btn.button("Keep Both", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, keep_both) }),
        btn.button("Update", .{ .variant = .default, .size = .sm, .on_click = zigui.on(App, update) }),
    });
    return zigui.row(.{ .height = 60, .cross = .center, .pad = .{ .px = 20 }, .justify = .flex_end, .gap = .{ .px = 8 } }, &.{
        btn.button("Cancel", .{ .variant = .outline, .size = .sm, .on_click = zigui.on(App, close) }),
        btn.button(if (exporting) "Export" else "Import", .{
            .variant = .default,
            .size = .sm,
            .on_click = if (exporting) zigui.on(App, do_export) else zigui.on(App, do_import),
        }),
    });
}

// Enter in a passphrase field: from the first of two, on to the confirm; else what the
// dialog's main button does. True when it took the key.
pub fn field_special(app: *App, k: zigui.FieldKey) bool {
    const s = &app.dvex_dialog;
    if (!s.open or k != .enter) return false;
    if (s.focused != PASS_ID and s.focused != CONFIRM_ID) return false;
    std.debug.assert(s.mode == .export_ or s.mode == .import_);
    if (s.mode == .export_) {
        if (s.focused == PASS_ID and s.confirm.len == 0) {
            s.focused = CONFIRM_ID;
            return true;
        }
        do_export(app);
    } else if (s.clashes == 0) do_import(app);
    return true;
}

fn do_export(app: *App) void {
    const s = &app.dvex_dialog;
    const pass = s.pass.slice();
    if (pass.len == 0) return set_err(s, "Enter a passphrase.");
    if (pass.len < MIN_LEN) return set_err(s, "Use at least 8 characters.");
    if (s.confirm.len == 0) return set_err(s, "Confirm your passphrase.");
    if (!std.mem.eql(u8, pass, s.confirm.slice())) return; // the confirm field already shows the mismatch

    var arena = std.heap.ArenaAllocator.init(app.sys.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const scope: dvex.Scope = if (s.all) .all else .{ .environment = s.env_id_slice() };
    const bundle = dvex.export_bundle(app.var_store, a, pass, scope) catch {
        return set_err(s, "Couldn't encrypt the variables.");
    };
    const base = if (s.all) app.workspace_name else s.env_name_slice();
    const suggested = std.fmt.allocPrint(a, "{s}.dvex", .{slug(a, base)}) catch "variables.dvex";
    if (is_mobile) {
        // Sealed already; held until the sheet has gone, then saved through the system picker.
        if (s.saving or s.bundle != null) return;
        s.bundle = app.sys.gpa.dupe(u8, bundle) catch return set_err(s, "Couldn't encrypt the variables.");
        copy(&s.bundle_name, &s.bundle_name_len, suggested);
        return close(app);
    }
    var pbuf: [1024]u8 = undefined;
    const picked = file_pick.save_path(.{
        .title = "Export variables",
        .default_filename = suggested,
        .allowed_extensions = &.{"dvex"},
        .filter_name = "Dover variables",
    }, &pbuf);
    if (picked.len == 0) return;
    std.Io.Dir.cwd().writeFile(app.sys.io, .{ .sub_path = picked, .data = bundle }) catch {
        return set_err(s, "Couldn't write the file.");
    };
    close(app);
    app.toast("Variables exported", .success);
}

fn do_import(app: *App) void {
    const s = &app.dvex_dialog;
    if (s.pass.len == 0) return set_err(s, "Enter the passphrase.");
    const gpa = app.sys.gpa;
    const framed = std.Io.Dir.cwd().readFileAlloc(app.sys.io, s.file_path(), gpa, std.Io.Limit.limited(16 << 20)) catch {
        return set_err(s, "Couldn't read the file.");
    };
    defer gpa.free(framed);
    if (s.opened) |*o| o.close();
    s.opened = dvex.open(gpa, app.sys.io, s.pass.slice(), framed) catch |e| {
        s.opened = null;
        return set_err(s, switch (e) {
            error.AuthFailed => "Wrong passphrase, or the file is corrupt.",
            error.BadFormat => "That isn't a Dover variables file.",
            else => "Couldn't import the file.",
        });
    };
    s.clashes = app.var_store.name_clashes(s.opened.?.doc);
    if (s.clashes == 0) run_import(app, .update);
}

fn update(app: *App) void {
    run_import(app, .update);
}

fn keep_both(app: *App) void {
    run_import(app, .keep_both);
}

fn run_import(app: *App, clash: VarStore.Clash) void {
    const s = &app.dvex_dialog;
    const doc = (s.opened orelse return).doc;
    std.debug.assert(s.pass.len > 0);
    // An imported value may be a file path a request reads: the workspace asks from now on.
    app.file_consent.mark_fed(app.sys.io, app.workspace_id());
    manager.settle(app);
    const got = app.var_store.import_merge_undoable(doc, clash) catch {
        s.clashes = 0;
        return set_err(s, "Couldn't import the file.");
    };
    environments.sync_name(app);
    close(app);
    const sum = got.sum;
    var buf: [96]u8 = undefined;
    const msg = if (sum.updated > 0)
        std.fmt.bufPrint(&buf, "Imported {d} variables, updating {d} environment{s}", .{ sum.variables, sum.updated, if (sum.updated == 1) "" else "s" }) catch "Variables imported"
    else
        std.fmt.bufPrint(&buf, "Imported {d} variables in {d} environment{s}", .{ sum.variables, sum.environments, if (sum.environments == 1) "" else "s" }) catch "Variables imported";
    undo_toast.offer(app, msg, got.undo, "", imported_undone);
}

fn imported_undone(app: *App, _: []const u8) void {
    environments.sync_name(app);
}

fn set_err(s: *State, msg: []const u8) void {
    s.err = msg;
}

fn find_env(app: *App, id: []const u8) ?model.Environment {
    for (app.var_store.environments.items) |e| if (std.mem.eql(u8, e.id, id)) return e;
    return null;
}

fn copy(buf: []u8, len: *usize, val: []const u8) void {
    const n = @min(val.len, buf.len);
    @memcpy(buf[0..n], val[0..n]);
    len.* = n;
}

fn slug(a: std.mem.Allocator, name: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var dash = false;
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            out.append(a, std.ascii.toLower(c)) catch return "variables";
            dash = false;
        } else if (!dash) {
            out.append(a, '-') catch return "variables";
            dash = true;
        }
    }
    const trimmed = std.mem.trim(u8, out.items, "-");
    return if (trimmed.len == 0) "variables" else trimmed;
}
