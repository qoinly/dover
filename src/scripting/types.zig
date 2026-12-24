// Public data types crossing between host and script. No engine dependency: `Input` is
// what the caller feeds a run, `Result` is what it reads back.

pub const default_budget: u64 = 50_000_000;

pub const Stage = enum { pre, post };
pub const Outcome = enum { ok, script_error, timeout };
pub const Level = enum { log, info, warn, err };
pub const WriteOp = enum { set, unset, clear };

pub const KV = struct { key: []const u8, value: []const u8 };

// One console.log/info/warn/error/debug call. Args are pre-stringified in JS (objects via
// JSON.stringify, primitives as text); level + timestamp drive the browser-console-style view.
pub const ConsoleEntry = struct {
    level: Level,
    args: []const []const u8,
    timestamp_ms: i64,
};

// One dover.test(name, fn) outcome; failed carries the assertion message.
pub const TestResult = struct { name: []const u8, passed: bool, error_message: []const u8 = "" };

// Queued dover.environment.set/unset; the host persists it to VarStore after the stage.
pub const EnvWrite = struct { op: WriteOp, key: []const u8, value: []const u8 = "" };

// Queued dover.cookies mutation; the host applies it to the jar. `opts_json` is the raw options
// object ({domain,path,expires,secure,httpOnly,sameSite}) for set; empty otherwise.
pub const CookieWrite = struct { op: WriteOp, name: []const u8 = "", value: []const u8 = "", opts_json: []const u8 = "" };

// The request as the script sees it (dover.request). Pre-stage scripts mutate it; the caller
// reads the mutated state back off the JS object and applies it before sending.
pub const ReqData = struct {
    url: []const u8 = "",
    method: []const u8 = "GET",
    headers: []const KV = &.{},
    body_raw: []const u8 = "",
    body_kind: []const u8 = "",
};

// The response as the post-script sees it (dover.response). Read-only.
pub const RespData = struct {
    code: i32 = 0,
    status_text: []const u8 = "",
    duration_ms: i64 = 0,
    size: usize = 0,
    headers: []const KV = &.{},
    body: []const u8 = "",
};

pub const VarData = struct { name: []const u8, value: []const u8 };
pub const CookieIn = struct { name: []const u8, value: []const u8, domain: []const u8 = "", path: []const u8 = "/" };

pub const Input = struct {
    source: []const u8,
    stage: Stage = .pre,
    now_ms: i64 = 0,
    budget: u64 = default_budget,
    request: ?ReqData = null,
    response: ?RespData = null,
    variables: []const VarData = &.{}, // transient run-scoped (dover.variables)
    environment: []const VarData = &.{}, // active environment (dover.environment); writes queue
    cookies: []const CookieIn = &.{},
};

pub const Result = struct {
    outcome: Outcome,
    err_message: []const u8 = "",
    console: []const ConsoleEntry = &.{},
    tests: []const TestResult = &.{},
    env_writes: []const EnvWrite = &.{},
    cookie_writes: []const CookieWrite = &.{},
    // The request after a pre-stage script's mutations (url/method/headers/body), read back off
    // the JS object; null for post-stage or when nothing ran. The caller applies it before sending.
    request_out: ?ReqData = null,
    // dover.variables after a pre-stage script, for this request's substitution; null otherwise.
    variables_out: ?[]const VarData = null,
};
