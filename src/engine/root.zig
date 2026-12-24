// The engine's public surface: run one saved request, or enumerate a collection/folder into the
// ordered items to run, plus the runner and reporters built on them. Both the desktop app and the
// dov CLI reach the engine through relative imports of these files; there is no shared
// named module.

const run_one_mod = @import("run_one.zig");
const enumerate_mod = @import("enumerate.zig");
const runner_mod = @import("runner.zig");

pub const RunItem = run_one_mod.RunItem;
pub const RequestResult = run_one_mod.RequestResult;
pub const NetOpts = run_one_mod.NetOpts;
pub const run_one = run_one_mod.run_one;
pub const skips = run_one_mod.skip_protocol;

pub const walk = enumerate_mod.walk;
pub const target_name = enumerate_mod.target_name;

pub const RunConfig = runner_mod.RunConfig;
pub const RunReport = runner_mod.RunReport;
pub const Event = runner_mod.Event;
pub const Sink = runner_mod.Sink;
pub const DataKV = runner_mod.DataKV;
pub const DataRow = runner_mod.DataRow;
pub const ScriptToggles = runner_mod.ScriptToggles;
pub const run = runner_mod.run;

pub const Format = @import("report.zig").Format;
pub const ReportMeta = @import("report.zig").ReportMeta;
pub const render_report = @import("report.zig").render;
pub const fmt_epoch = @import("report.zig").fmt_epoch;
pub const parse_data = @import("data.zig").parse;
