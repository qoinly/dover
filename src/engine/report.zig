// Renders a RunReport into one of the runner's output formats. Pure: text in, text out, no I/O.
// `cli` is the human summary, `junit` JUnit XML for CI, `json` the RunReport with stable keys,
// `html` a standalone page.

const std = @import("std");
const model = @import("../model/root.zig");
const runner = @import("runner.zig");

const RunReport = runner.RunReport;
const RequestResult = @import("run_one.zig").RequestResult;
const RR = model.ResponseRecord;

pub const Format = enum { cli, junit, json, html };

// Optional context for the HTML report header. The pure renderers can't read a clock or the store,
// so the caller fills these; empty fields are omitted.
pub const ReportMeta = struct {
    generated_at: []const u8 = "",
    environment: []const u8 = "",
    collection: []const u8 = "",
    version: []const u8 = "",
};

pub fn render(a: std.mem.Allocator, format: Format, report: RunReport, meta: ReportMeta) ![]const u8 {
    return switch (format) {
        .cli => cli(a, report),
        .junit => junit(a, report),
        .json => json(a, report),
        .html => html(a, report, meta),
    };
}

// Format epoch seconds as "YYYY-MM-DD HH:MM UTC" for the report header. Pure (no clock); the caller
// reads the clock and passes the seconds.
pub fn fmt_epoch(a: std.mem.Allocator, secs: u64) []const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(),
    }) catch "";
}

pub fn cli(a: std.mem.Allocator, report: RunReport) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var passed: u32 = 0;
    var failed: u32 = 0;
    var skipped: u32 = 0;
    var neutral: u32 = 0;
    for (report.results) |r| {
        // A request that ran without asserting anything is "OK", not a claimed "PASS".
        const ran = r.test_counts().ran;
        const word = if (r.protocol_skipped) "SKIP" else if (!r.ok()) "FAIL" else if (ran > 0) "PASS" else "OK";
        if (r.protocol_skipped) skipped += 1 else if (!r.ok()) failed += 1 else if (ran > 0) passed += 1 else neutral += 1;
        try out.print(a, "{s}  {s}  {d}  {d}ms\n", .{ word, r.name, r.status_code, r.duration_ms });
        if (r.err) |e| try out.print(a, "      {s}\n", .{e});
        for (r.tests) |t| {
            if (t.passed or t.skipped) continue;
            try out.print(a, "      {s}  {s}\n", .{ t.name, t.err });
        }
    }
    if (neutral > 0)
        try out.print(a, "\n{d} passed, {d} failed, {d} no checks, {d} skipped ({d} total) in {d}ms\n", .{ passed, failed, neutral, skipped, report.total, report.duration_ms })
    else
        try out.print(a, "\n{d} passed, {d} failed, {d} skipped ({d} total) in {d}ms\n", .{ passed, failed, skipped, report.total, report.duration_ms });
    return out.items;
}

pub fn junit(a: std.mem.Allocator, report: RunReport) ![]const u8 {
    const multi = for (report.results) |r| {
        if (r.iteration > 0) break true;
    } else false;

    var body: std.ArrayList(u8) = .empty;
    var total_failures: u32 = 0;
    var total_errors: u32 = 0;
    for (report.results) |r| {
        var suite_name_buf: std.ArrayList(u8) = .empty;
        try suite_name_buf.appendSlice(a, r.name);
        if (multi) try suite_name_buf.print(a, " [iter {d}]", .{r.iteration});
        const suite_name = suite_name_buf.items;

        var cases: std.ArrayList(u8) = .empty;
        var tests: u32 = 0;
        var failures: u32 = 0;
        var skipped: u32 = 0;
        var errors: u32 = 0;

        if (r.protocol_skipped) {
            tests += 1;
            skipped += 1;
            try open_case(a, &cases, r.name, suite_name);
            try cases.appendSlice(a, "><skipped/></testcase>");
        } else if (r.err) |e| {
            tests += 1;
            errors += 1;
            try open_case(a, &cases, "request", suite_name);
            try cases.appendSlice(a, "><error message=\"");
            try xml(a, &cases, e);
            try cases.appendSlice(a, "\"/></testcase>");
        } else if (r.tests.len == 0) {
            tests += 1; // a bare request that ran: one passing case so the suite isn't empty
            try open_case(a, &cases, "request", suite_name);
            try cases.appendSlice(a, "/>");
        } else {
            for (r.tests) |t| {
                tests += 1;
                if (t.skipped) {
                    skipped += 1;
                    try open_case(a, &cases, t.name, suite_name);
                    try cases.appendSlice(a, "><skipped/></testcase>");
                } else if (!t.passed) {
                    failures += 1;
                    try open_case(a, &cases, t.name, suite_name);
                    try cases.appendSlice(a, "><failure message=\"");
                    try xml(a, &cases, t.err);
                    try cases.appendSlice(a, "\"/></testcase>");
                } else {
                    try open_case(a, &cases, t.name, suite_name);
                    try cases.appendSlice(a, "/>");
                }
            }
        }
        total_failures += failures;
        total_errors += errors;

        try body.appendSlice(a, "  <testsuite name=\"");
        try xml(a, &body, suite_name);
        try body.print(a, "\" tests=\"{d}\" failures=\"{d}\" errors=\"{d}\" skipped=\"{d}\">\n    ", .{ tests, failures, errors, skipped });
        try body.appendSlice(a, cases.items);
        try body.appendSlice(a, "\n  </testsuite>\n");
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try out.print(a, "<testsuites tests=\"{d}\" failures=\"{d}\" errors=\"{d}\" skipped=\"{d}\" time=\"{d}.{d:0>3}\">\n", .{
        report.total, total_failures, total_errors, report.skipped, report.duration_ms / 1000, report.duration_ms % 1000,
    });
    try out.appendSlice(a, body.items);
    try out.appendSlice(a, "</testsuites>\n");
    return out.items;
}

fn open_case(a: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, classname: []const u8) !void {
    try buf.appendSlice(a, "<testcase name=\"");
    try xml(a, buf, name);
    try buf.appendSlice(a, "\" classname=\"");
    try xml(a, buf, classname);
    try buf.appendSlice(a, "\"");
    // caller closes with either "/>" (empty) or ">...</testcase>"
}

fn xml(a: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try buf.appendSlice(a, "&amp;"),
        '<' => try buf.appendSlice(a, "&lt;"),
        '>' => try buf.appendSlice(a, "&gt;"),
        '"' => try buf.appendSlice(a, "&quot;"),
        '\'' => try buf.appendSlice(a, "&apos;"),
        else => try buf.append(a, c),
    };
}

const JTest = struct { name: []const u8, passed: bool, skipped: bool, err: []const u8 };
const JResult = struct {
    id: []const u8,
    name: []const u8,
    iteration: u32,
    status_code: u16,
    duration_ms: u32,
    size_bytes: usize,
    err: ?[]const u8,
    protocol_skipped: bool,
    tests: []const JTest,
};
const JReport = struct {
    passed: u32,
    failed: u32,
    skipped: u32,
    total: u32,
    duration_ms: u64,
    results: []const JResult,
};

pub fn json(a: std.mem.Allocator, report: RunReport) ![]const u8 {
    const results = try a.alloc(JResult, report.results.len);
    for (report.results, 0..) |r, i| {
        const tests = try a.alloc(JTest, r.tests.len);
        for (r.tests, 0..) |t, j| tests[j] = .{ .name = t.name, .passed = t.passed, .skipped = t.skipped, .err = t.err };
        results[i] = .{
            .id = r.id,
            .name = r.name,
            .iteration = r.iteration,
            .status_code = r.status_code,
            .duration_ms = r.duration_ms,
            .size_bytes = r.size_bytes,
            .err = r.err,
            .protocol_skipped = r.protocol_skipped,
            .tests = tests,
        };
    }
    const doc: JReport = .{
        .passed = report.passed,
        .failed = report.failed,
        .skipped = report.skipped,
        .total = report.total,
        .duration_ms = report.duration_ms,
        .results = results,
    };
    return std.json.Stringify.valueAlloc(a, doc, .{ .whitespace = .indent_2 });
}

// The HTML report: one standalone file with inline CSS, a summary, then a collapsible card per
// request. Response headers and body appear only when the run kept them (the GUI export does).

const html_head =
    \\<!doctype html><html lang="en"><head><meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width,initial-scale=1"><title>Dover run report</title>
    \\<style>
    \\:root{--bg:#f5f6f8;--card:#fff;--fg:#1b1f24;--muted:#6b7480;--border:#e4e7eb;--code:#f5f6f8;--green:#1a7f37;--red:#cf222e;--blue:#1a56db}
    \\@media (prefers-color-scheme:dark){:root{--bg:#0d1117;--card:#161b22;--fg:#e6edf3;--muted:#8b949e;--border:#30363d;--code:#0d1117;--green:#3fb950;--red:#f85149;--blue:#58a6ff}}
    \\*{box-sizing:border-box}
    \\body{margin:0;font:14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Helvetica,Arial,sans-serif;background:var(--bg);color:var(--fg)}
    \\.wrap{max-width:920px;margin:0 auto;padding:28px 20px 64px}
    \\h1{font-size:20px;margin:0 0 6px}
    \\.meta{color:var(--muted);font-size:13px;margin:0 0 20px;display:flex;flex-wrap:wrap;gap:4px 18px}
    \\.meta b{color:var(--fg);font-weight:600}
    \\.summary{display:flex;flex-wrap:wrap;gap:10px;margin-bottom:14px}
    \\.stat{background:var(--card);border:1px solid var(--border);border-radius:10px;padding:10px 14px;min-width:96px}
    \\.stat .n{font-size:20px;font-weight:600}
    \\.stat .l{font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.04em}
    \\.pass .n{color:var(--green)}.fail .n{color:var(--red)}.neutral .n,.skip .n{color:var(--muted)}
    \\.ratio{display:flex;height:8px;border-radius:5px;overflow:hidden;background:var(--border);margin:0 0 22px}
    \\.req{background:var(--card);border:1px solid var(--border);border-radius:10px;margin-bottom:8px;overflow:hidden}
    \\.req>summary{display:flex;align-items:center;gap:12px;padding:11px 14px;cursor:pointer;list-style:none}
    \\.req>summary::-webkit-details-marker{display:none}
    \\.pill{font:600 11px/1 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;padding:5px 7px;border-radius:5px;min-width:46px;text-align:center}
    \\.c2{background:rgba(35,134,54,.16);color:var(--green)}.c3{background:rgba(26,86,219,.16);color:var(--blue)}.c45,.cerr{background:rgba(207,34,46,.16);color:var(--red)}.cskip{background:rgba(130,130,140,.16);color:var(--muted)}
    \\.name{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    \\.a-ok{color:var(--green)}.a-fail{color:var(--red)}.a-muted{color:var(--muted)}
    \\.time{color:var(--muted);font:12px ui-monospace,monospace}
    \\.body{padding:6px 14px 16px;border-top:1px solid var(--border)}
    \\.sec{font-size:11px;font-weight:600;color:var(--muted);text-transform:uppercase;letter-spacing:.04em;margin:14px 0 6px}
    \\.err-box{background:rgba(207,34,46,.12);color:var(--red);border-radius:8px;padding:10px 12px}
    \\.assert{display:flex;gap:8px;padding:2px 0}
    \\.bar{display:flex;height:9px;border-radius:5px;overflow:hidden;background:var(--border);margin:2px 0 8px}
    \\.legend{display:flex;flex-wrap:wrap;gap:12px}
    \\.legend .it{display:flex;align-items:center;gap:6px;color:var(--muted);font-size:12px}
    \\.dot{width:9px;height:9px;border-radius:2px;display:inline-block}
    \\table.h{width:100%;border-collapse:collapse;font:12px ui-monospace,monospace}
    \\table.h td{padding:1px 8px 1px 0;vertical-align:top}
    \\table.h td.k{color:var(--muted);white-space:nowrap;width:1%}
    \\pre.b{background:var(--code);border:1px solid var(--border);border-radius:8px;padding:10px 12px;overflow:auto;max-height:340px;font:12px ui-monospace,monospace;white-space:pre-wrap;word-break:break-word}
    \\@media print{
    \\  :root{--bg:#fff;--card:#fff;--fg:#111;--muted:#555;--border:#ccc;--code:#f7f7f8}
    \\  .wrap{max-width:none;padding:0}
    \\  .req,.stat{break-inside:avoid}
    \\  .req>summary{cursor:default}
    \\  details>*{display:block}
    \\  pre.b{max-height:none}
    \\  *{-webkit-print-color-adjust:exact;print-color-adjust:exact}
    \\}
    \\</style></head><body><div class="wrap">
;

pub fn html(a: std.mem.Allocator, report: RunReport, meta: ReportMeta) ![]const u8 {
    var passed: u32 = 0;
    var failed: u32 = 0;
    var skipped: u32 = 0;
    var neutral: u32 = 0;
    var sum_ms: u64 = 0;
    var timed: u32 = 0;
    for (report.results) |r| {
        if (r.protocol_skipped) {
            skipped += 1;
        } else {
            sum_ms += r.duration_ms;
            timed += 1;
            if (!r.ok()) failed += 1 else if (r.test_counts().ran > 0) passed += 1 else neutral += 1;
        }
    }
    const avg: u64 = if (timed > 0) sum_ms / timed else 0;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, html_head);
    try out.appendSlice(a, "<h1>Run report</h1>");
    try meta_line(a, &out, meta);
    try out.appendSlice(a, "<div class=\"summary\">");
    try stat(a, &out, "", "Total", report.total);
    try stat(a, &out, "pass", "Passed", passed);
    try stat(a, &out, "fail", "Failed", failed);
    if (neutral > 0) try stat(a, &out, "neutral", "No checks", neutral);
    if (skipped > 0) try stat(a, &out, "skip", "Skipped", skipped);
    try out.print(a, "<div class=\"stat\"><div class=\"n\">{s}</div><div class=\"l\">Duration</div></div>", .{fmt_ms(a, report.duration_ms)});
    try out.print(a, "<div class=\"stat\"><div class=\"n\">{s}</div><div class=\"l\">Avg response</div></div>", .{fmt_ms(a, avg)});
    try out.appendSlice(a, "</div>");
    if (report.total > 0) {
        try out.appendSlice(a, "<div class=\"ratio\">");
        try ratio_seg(a, &out, passed, report.total, "#2da44e");
        try ratio_seg(a, &out, failed, report.total, "#cf222e");
        try ratio_seg(a, &out, neutral, report.total, "#b0b4ba");
        try ratio_seg(a, &out, skipped, report.total, "#7d828b");
        try out.appendSlice(a, "</div>");
    }

    for (report.results) |r| try card(a, &out, r);

    try out.appendSlice(a, "</div></body></html>");
    return out.items;
}

fn stat(a: std.mem.Allocator, out: *std.ArrayList(u8), cls: []const u8, label: []const u8, n: u32) !void {
    try out.print(a, "<div class=\"stat {s}\"><div class=\"n\">{d}</div><div class=\"l\">{s}</div></div>", .{ cls, n, label });
}

fn meta_line(a: std.mem.Allocator, out: *std.ArrayList(u8), meta: ReportMeta) !void {
    if (meta.collection.len == 0 and meta.environment.len == 0 and meta.generated_at.len == 0 and meta.version.len == 0) return;
    try out.appendSlice(a, "<div class=\"meta\">");
    try meta_item(a, out, "Collection", meta.collection);
    try meta_item(a, out, "Environment", meta.environment);
    try meta_item(a, out, "Generated", meta.generated_at);
    try meta_item(a, out, "Dover", meta.version);
    try out.appendSlice(a, "</div>");
}

fn meta_item(a: std.mem.Allocator, out: *std.ArrayList(u8), label: []const u8, value: []const u8) !void {
    if (value.len == 0) return;
    try out.print(a, "<span>{s} <b>", .{label});
    try esc(a, out, value);
    try out.appendSlice(a, "</b></span>");
}

fn ratio_seg(a: std.mem.Allocator, out: *std.ArrayList(u8), n: u32, total: u32, color: []const u8) !void {
    if (n == 0) return;
    const pct = @as(f64, @floatFromInt(n)) * 100.0 / @as(f64, @floatFromInt(total));
    try out.print(a, "<span style=\"width:{d:.3}%;background:{s}\"></span>", .{ pct, color });
}

fn card(a: std.mem.Allocator, out: *std.ArrayList(u8), r: RequestResult) !void {
    const cls = status_class(r);
    const open = if (!r.protocol_skipped and !r.ok()) " open" else "";
    try out.print(a, "<details class=\"req\"{s}><summary><span class=\"pill {s}\">", .{ open, cls });
    if (r.protocol_skipped)
        try out.appendSlice(a, "\u{2014}")
    else if (r.err != null or r.status_code == 0)
        try out.appendSlice(a, "ERR")
    else
        try out.print(a, "{d}", .{r.status_code});
    try out.appendSlice(a, "</span><span class=\"name\">");
    try esc(a, out, r.name);
    if (r.iteration > 0) try out.print(a, " · iter {d}", .{r.iteration});
    try out.appendSlice(a, "</span>");
    try assert_badge(a, out, r);
    if (!r.protocol_skipped) try out.print(a, "<span class=\"time\">{d}ms</span>", .{r.duration_ms});
    try out.appendSlice(a, "</summary><div class=\"body\">");

    if (r.err) |e| {
        try out.appendSlice(a, "<div class=\"sec\">Error</div><div class=\"err-box\">");
        try esc(a, out, e);
        try out.appendSlice(a, "</div>");
    } else if (!r.protocol_skipped) {
        try waterfall(a, out, r.timings);
        try response(a, out, r);
    }
    if (r.tests.len > 0) {
        try out.appendSlice(a, "<div class=\"sec\">Assertions</div>");
        for (r.tests) |t| {
            const acls = if (t.skipped) "a-muted" else if (t.passed) "a-ok" else "a-fail";
            const mark = if (t.skipped) "–" else if (t.passed) "\u{2713}" else "\u{2717}";
            try out.print(a, "<div class=\"assert {s}\"><span>{s}</span><span>", .{ acls, mark });
            try esc(a, out, t.name);
            try out.appendSlice(a, "</span>");
            if (!t.passed and !t.skipped and t.err.len > 0) {
                try out.appendSlice(a, "<span class=\"a-muted\">");
                try esc(a, out, t.err);
                try out.appendSlice(a, "</span>");
            }
            try out.appendSlice(a, "</div>");
        }
    }
    try out.appendSlice(a, "</div></details>");
}

const Phase = struct { label: []const u8, ns: u64, color: []const u8 };

fn waterfall(a: std.mem.Allocator, out: *std.ArrayList(u8), tm: RR.Timings) !void {
    const net_sum = tm.dns_ns + tm.tcp_ns + tm.tls_ns + tm.send_ns + tm.wait_ns + tm.download_ns;
    const proc: u64 = if (tm.total_ns > net_sum) tm.total_ns - net_sum else 0;
    const phases = [_]Phase{
        .{ .label = "Pre-script", .ns = tm.pre_script_ns, .color = "#d17ab8" },
        .{ .label = "DNS", .ns = tm.dns_ns, .color = "#4ab8b3" },
        .{ .label = "TCP", .ns = tm.tcp_ns, .color = "#f29e4d" },
        .{ .label = "TLS", .ns = tm.tls_ns, .color = "#ab82eb" },
        .{ .label = "Send", .ns = tm.send_ns, .color = "#e6cc5c" },
        .{ .label = "Wait (TTFB)", .ns = tm.wait_ns, .color = "#73c77a" },
        .{ .label = "Download", .ns = tm.download_ns, .color = "#66a0f2" },
        .{ .label = "Processing", .ns = proc, .color = "#9999a8" },
        .{ .label = "Post-script", .ns = tm.post_script_ns, .color = "#d17ab8" },
    };
    var total: u64 = 0;
    for (phases) |p| total += p.ns;
    if (total == 0) return;

    try out.appendSlice(a, "<div class=\"sec\">Latency</div><div class=\"bar\">");
    for (phases) |p| {
        if (p.ns == 0) continue;
        const pct = @as(f64, @floatFromInt(p.ns)) * 100.0 / @as(f64, @floatFromInt(total));
        try out.print(a, "<span style=\"width:{d:.3}%;background:{s}\"></span>", .{ pct, p.color });
    }
    try out.appendSlice(a, "</div><div class=\"legend\">");
    for (phases) |p| {
        if (p.ns == 0) continue;
        try out.print(a, "<span class=\"it\"><span class=\"dot\" style=\"background:{s}\"></span>{s} {s}</span>", .{ p.color, p.label, fmt_ns(a, p.ns) });
    }
    try out.appendSlice(a, "</div>");
}

fn response(a: std.mem.Allocator, out: *std.ArrayList(u8), r: RequestResult) !void {
    try out.appendSlice(a, "<div class=\"sec\">Response</div>");
    if (r.headers.len > 0) {
        try out.appendSlice(a, "<table class=\"h\">");
        for (r.headers) |h| {
            try out.appendSlice(a, "<tr><td class=\"k\">");
            try esc(a, out, h.key);
            try out.appendSlice(a, "</td><td>");
            try esc(a, out, h.value);
            try out.appendSlice(a, "</td></tr>");
        }
        try out.appendSlice(a, "</table>");
    }
    if (r.body.len > 0) {
        try out.appendSlice(a, "<pre class=\"b\">");
        try esc(a, out, r.body);
        try out.appendSlice(a, "</pre>");
        if (r.body_truncated) try out.appendSlice(a, "<div class=\"a-muted\" style=\"font-size:11px\">Body truncated.</div>");
    }
}

fn status_class(r: RequestResult) []const u8 {
    if (r.protocol_skipped) return "cskip";
    if (r.err != null or r.status_code == 0) return "cerr";
    return switch (r.status_code / 100) {
        2 => "c2",
        3 => "c3",
        else => "c45",
    };
}

fn assert_badge(a: std.mem.Allocator, out: *std.ArrayList(u8), r: RequestResult) !void {
    if (r.protocol_skipped) {
        try out.appendSlice(a, "<span class=\"a-muted\">skipped</span>");
        return;
    }
    if (r.err != null) {
        try out.appendSlice(a, "<span class=\"a-fail\">error</span>");
        return;
    }
    const tc = r.test_counts();
    if (tc.failed > 0) {
        try out.print(a, "<span class=\"a-fail\">\u{2717} {d}/{d}</span>", .{ tc.failed, tc.ran });
    } else if (tc.ran > 0) {
        try out.print(a, "<span class=\"a-ok\">\u{2713} {d}</span>", .{tc.ran});
    } else {
        try out.appendSlice(a, "<span class=\"a-muted\">no checks</span>");
    }
}

fn fmt_ms(a: std.mem.Allocator, ms: u64) []const u8 {
    if (ms < 1000) return std.fmt.allocPrint(a, "{d} ms", .{ms}) catch "";
    return std.fmt.allocPrint(a, "{d:.2} s", .{@as(f64, @floatFromInt(ms)) / 1000.0}) catch "";
}

fn fmt_ns(a: std.mem.Allocator, ns: u64) []const u8 {
    const us = @as(f64, @floatFromInt(ns)) / 1000.0;
    if (us < 1000) return std.fmt.allocPrint(a, "{d:.0} \u{00b5}s", .{us}) catch "";
    const ms = us / 1000.0;
    if (ms < 10) return std.fmt.allocPrint(a, "{d:.2} ms", .{ms}) catch "";
    if (ms < 1000) return std.fmt.allocPrint(a, "{d:.0} ms", .{ms}) catch "";
    return std.fmt.allocPrint(a, "{d:.2} s", .{ms / 1000.0}) catch "";
}

fn esc(a: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try buf.appendSlice(a, "&amp;"),
        '<' => try buf.appendSlice(a, "&lt;"),
        '>' => try buf.appendSlice(a, "&gt;"),
        '"' => try buf.appendSlice(a, "&quot;"),
        else => try buf.append(a, c),
    };
}

const testing = std.testing;

fn sample(a: std.mem.Allocator) RunReport {
    const pass_tests = a.dupe(RR.TestResult, &.{.{ .name = "status is 200", .passed = true, .stage = "Assert", .err = "" }}) catch unreachable;
    const fail_tests = a.dupe(RR.TestResult, &.{.{ .name = "status is 200", .passed = false, .stage = "Assert", .err = "expected 200, got 401" }}) catch unreachable;
    const results = a.dupe(RequestResult, &.{
        .{ .id = "1", .name = "A & <B>", .status_code = 200, .duration_ms = 12, .tests = pass_tests },
        .{ .id = "2", .name = "Login", .status_code = 401, .duration_ms = 5, .tests = fail_tests },
        .{ .id = "3", .name = "Stream", .protocol_skipped = true },
        .{ .id = "4", .name = "Down", .err = "ConnectionRefused" },
    }) catch unreachable;
    return .{ .results = results, .passed = 1, .failed = 2, .skipped = 1, .total = 4, .duration_ms = 1234 };
}

test "junit: well-formed, escaped, right counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const xmltext = try junit(a, sample(a));
    try testing.expect(std.mem.indexOf(u8, xmltext, "<?xml version=\"1.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, xmltext, "A &amp; &lt;B&gt;") != null); // escaped name
    try testing.expect(std.mem.indexOf(u8, xmltext, "<failure message=\"expected 200, got 401\"") != null);
    try testing.expect(std.mem.indexOf(u8, xmltext, "<skipped/>") != null);
    try testing.expect(std.mem.indexOf(u8, xmltext, "<error message=\"ConnectionRefused\"") != null);
    // the <testcase ...attrs...> opening tag must be closed before its child element
    try testing.expect(std.mem.indexOf(u8, xmltext, "\"><failure") != null);
    try testing.expect(std.mem.indexOf(u8, xmltext, "\"><skipped") != null);
    try testing.expect(std.mem.indexOf(u8, xmltext, "\"><error") != null);
    try testing.expect(std.mem.indexOf(u8, xmltext, "\"<failure") == null); // no '>' missing before a child
    try testing.expect(std.mem.indexOf(u8, xmltext, "time=\"1.234\"") != null);
    try testing.expect(std.mem.endsWith(u8, xmltext, "</testsuites>\n"));
}

test "json: parses back with the schema's keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try json(a, sample(a));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    try testing.expectEqual(@as(i64, 4), parsed.object.get("total").?.integer);
    try testing.expectEqual(@as(i64, 2), parsed.object.get("failed").?.integer);
    const arr = parsed.object.get("results").?.array;
    try testing.expectEqual(@as(usize, 4), arr.items.len);
    try testing.expectEqualStrings("Login", arr.items[1].object.get("name").?.string);
    try testing.expect(arr.items[2].object.get("protocol_skipped").?.bool);
    try testing.expectEqualStrings("ConnectionRefused", arr.items[3].object.get("err").?.string);
}

test "html: self-contained, escaped, summary + per-request cards" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const meta: ReportMeta = .{ .environment = "Red", .collection = "API & Co", .generated_at = "2026-07-27 09:00 UTC", .version = "1.2.3" };
    const text = try html(a, sample(a), meta);
    try testing.expect(std.mem.startsWith(u8, text, "<!doctype html>"));
    try testing.expect(std.mem.endsWith(u8, text, "</body></html>"));
    try testing.expect(std.mem.indexOf(u8, text, "A &amp; &lt;B&gt;") != null); // escaped name
    try testing.expect(std.mem.indexOf(u8, text, "expected 200, got 401") != null); // failing assert message
    try testing.expect(std.mem.indexOf(u8, text, "ConnectionRefused") != null); // transport error
    try testing.expect(std.mem.indexOf(u8, text, ">401<") != null); // the status pill's code
    try testing.expect(std.mem.indexOf(u8, text, "Avg response") != null);
    try testing.expect(std.mem.indexOf(u8, text, "<script") == null); // no scripts, purely static
    // header context (escaped) + dark-mode + print blocks + the ratio bar
    try testing.expect(std.mem.indexOf(u8, text, "API &amp; Co") != null);
    try testing.expect(std.mem.indexOf(u8, text, "2026-07-27 09:00 UTC") != null);
    try testing.expect(std.mem.indexOf(u8, text, "prefers-color-scheme:dark") != null);
    try testing.expect(std.mem.indexOf(u8, text, "@media print") != null);
    try testing.expect(std.mem.indexOf(u8, text, "class=\"ratio\"") != null);
}

test "html: gRPC-shaped timings render a waterfall with Processing, no Send/Wait/Download" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // grpc_call.unary fills only the connection phases + total; the h2 invoke lands in Processing.
    const results = a.dupe(RequestResult, &.{
        .{ .id = "1", .name = "gRPC", .status_code = 200, .duration_ms = 30, .timings = .{
            .dns_ns = 2 * std.time.ns_per_ms,
            .tcp_ns = 3 * std.time.ns_per_ms,
            .tls_ns = 10 * std.time.ns_per_ms,
            .total_ns = 30 * std.time.ns_per_ms,
        } },
    }) catch unreachable;
    const report: RunReport = .{ .results = results, .passed = 0, .failed = 0, .skipped = 0, .total = 1, .duration_ms = 30 };
    const text = try html(a, report, .{});
    try testing.expect(std.mem.indexOf(u8, text, "class=\"bar\"") != null); // the waterfall rendered
    try testing.expect(std.mem.indexOf(u8, text, ">TLS ") != null);
    try testing.expect(std.mem.indexOf(u8, text, ">Processing ") != null); // total - (dns+tcp+tls)
    try testing.expect(std.mem.indexOf(u8, text, ">Wait (TTFB) ") == null); // not measured for gRPC
    try testing.expect(std.mem.indexOf(u8, text, ">Download ") == null);
}

test "fmt_epoch: formats UTC" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // 1_000_000_000 = 2001-09-09 01:46:40 UTC
    try testing.expectEqualStrings("2001-09-09 01:46 UTC", fmt_epoch(arena.allocator(), 1_000_000_000));
}

test "cli: status words + summary line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try cli(a, sample(a));
    try testing.expect(std.mem.indexOf(u8, text, "PASS  A & <B>  200  12ms") != null);
    try testing.expect(std.mem.indexOf(u8, text, "FAIL  Login  401  5ms") != null);
    try testing.expect(std.mem.indexOf(u8, text, "SKIP  Stream") != null);
    try testing.expect(std.mem.indexOf(u8, text, "ConnectionRefused") != null);
    try testing.expect(std.mem.indexOf(u8, text, "1 passed, 2 failed, 1 skipped (4 total) in 1234ms") != null);
}
