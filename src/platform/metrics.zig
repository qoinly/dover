const std = @import("std");
const builtin = @import("builtin");

pub const Sample = struct {
    rss_bytes: u64 = 0,
    vsz_bytes: u64 = 0,
    cpu_percent: f32 = 0,
};

// Samples the current process's memory + CPU. CPU% is a rate, so it needs two
// reads over a wall-clock interval; keep one Meter across frames and sample it on
// a throttle (~1s) so the percentage is stable and cheap.
pub const Meter = struct {
    prev_cpu_ns: u64 = 0,
    prev_wall_s: f64 = 0,
    seeded: bool = false,

    // wall_s is a monotonic wall clock in seconds (the frame time works).
    pub fn sample(self: *Meter, wall_s: f64) Sample {
        const mem = read_mem();
        const cpu_ns = read_cpu_ns();

        var pct: f32 = 0;
        if (self.seeded) {
            const dc: u64 = cpu_ns -| self.prev_cpu_ns;
            const dw = wall_s - self.prev_wall_s;
            if (dw > 0) {
                const cpu_s = @as(f64, @floatFromInt(dc)) / @as(f64, std.time.ns_per_s);
                pct = @floatCast(cpu_s / dw * 100.0);
            }
        }
        self.prev_cpu_ns = cpu_ns;
        self.prev_wall_s = wall_s;
        self.seeded = true;
        return .{ .rss_bytes = mem.rss, .vsz_bytes = mem.vsz, .cpu_percent = pct };
    }
};

// Logical CPU count, cached (it doesn't change over a run). Used to normalize the raw per-process
// CPU% (which is top-style: 100% == one core, so it can reach ncores*100%) down to a btop/htop-style
// share of the whole machine. Falls back to 1 if the query fails (worst case: no normalization).
var cached_cpu_count: u32 = 0;
pub fn cpu_count() u32 {
    if (cached_cpu_count == 0)
        cached_cpu_count = @intCast(@max(std.Thread.getCpuCount() catch 1, 1));
    return cached_cpu_count;
}

const Mem = struct { rss: u64, vsz: u64 };

// User + system CPU time consumed by this process so far, in nanoseconds.
// getrusage is POSIX, so this path is shared by Linux and macOS.
fn read_cpu_ns() u64 {
    if (builtin.os.tag == .windows) return read_cpu_ns_windows();
    const ru = std.posix.getrusage(std.posix.rusage.SELF);
    return timeval_ns(ru.utime) + timeval_ns(ru.stime);
}

// Windows: GetProcessTimes reports kernel + user time in 100ns FILETIME ticks.
fn read_cpu_ns_windows() u64 {
    var creation: FILETIME = undefined;
    var exit_t: FILETIME = undefined;
    var kernel: FILETIME = undefined;
    var user: FILETIME = undefined;
    if (GetProcessTimes(GetCurrentProcess(), &creation, &exit_t, &kernel, &user) == 0) return 0;
    return (filetime_ticks(kernel) + filetime_ticks(user)) * 100;
}

fn filetime_ticks(ft: FILETIME) u64 {
    return (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
}

fn timeval_ns(tv: std.posix.timeval) u64 {
    const sec: u64 = @intCast(@max(tv.sec, 0));
    const usec: u64 = @intCast(@max(tv.usec, 0));
    return sec * std.time.ns_per_s + usec * std.time.ns_per_us;
}

fn read_mem() Mem {
    return switch (builtin.os.tag) {
        .linux => read_mem_linux(),
        .macos => read_mem_macos(),
        .windows => read_mem_windows(),
        else => .{ .rss = 0, .vsz = 0 },
    };
}

// Windows: the working set is the RSS analogue; pagefile-backed commit is the
// closest virtual-size figure (what Task Manager calls "Commit size").
fn read_mem_windows() Mem {
    var pmc: ProcessMemoryCounters = undefined;
    pmc.cb = @sizeOf(ProcessMemoryCounters);
    if (K32GetProcessMemoryInfo(GetCurrentProcess(), &pmc, @sizeOf(ProcessMemoryCounters)) == 0)
        return .{ .rss = 0, .vsz = 0 };
    return .{ .rss = pmc.WorkingSetSize, .vsz = pmc.PagefileUsage };
}

// /proc/self/statm: total program size and resident set, both in pages.
fn read_mem_linux() Mem {
    var buf: [256]u8 = undefined;
    const fd = std.posix.openat(std.posix.AT.FDCWD, "/proc/self/statm", .{}, 0) catch
        return .{ .rss = 0, .vsz = 0 };
    defer _ = std.os.linux.close(fd);
    const n = std.posix.read(fd, &buf) catch return .{ .rss = 0, .vsz = 0 };
    var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    const size_pages = std.fmt.parseInt(u64, it.next() orelse return .{ .rss = 0, .vsz = 0 }, 10) catch 0;
    const rss_pages = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
    const page = std.heap.pageSize();
    return .{ .rss = rss_pages * page, .vsz = size_pages * page };
}

// macOS: MACH_TASK_BASIC_INFO gives resident + virtual size in bytes.
fn read_mem_macos() Mem {
    const info_count = @sizeOf(MachTaskBasicInfo) / @sizeOf(u32);
    var info: MachTaskBasicInfo = undefined;
    var count: u32 = info_count;
    const rc = task_info(mach_task_self_, MACH_TASK_BASIC_INFO, @ptrCast(&info), &count);
    if (rc != 0) return .{ .rss = 0, .vsz = 0 };
    return .{ .rss = info.resident_size, .vsz = info.virtual_size };
}

const MACH_TASK_BASIC_INFO: u32 = 20;
const MachTimeValue = extern struct { seconds: c_int, microseconds: c_int };
const MachTaskBasicInfo = extern struct {
    virtual_size: u64,
    resident_size: u64,
    resident_size_max: u64,
    user_time: MachTimeValue,
    system_time: MachTimeValue,
    policy: c_int,
    suspend_count: c_int,
};
extern "c" var mach_task_self_: u32;
extern "c" fn task_info(target: u32, flavor: u32, info: *anyopaque, count: *u32) c_int;

const FILETIME = extern struct { dwLowDateTime: u32, dwHighDateTime: u32 };
const ProcessMemoryCounters = extern struct {
    cb: u32,
    PageFaultCount: u32,
    PeakWorkingSetSize: usize,
    WorkingSetSize: usize,
    QuotaPeakPagedPoolUsage: usize,
    QuotaPagedPoolUsage: usize,
    QuotaPeakNonPagedPoolUsage: usize,
    QuotaNonPagedPoolUsage: usize,
    PagefileUsage: usize,
    PeakPagefileUsage: usize,
};
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
extern "kernel32" fn GetProcessTimes(
    process: *anyopaque,
    creation: *FILETIME,
    exit: *FILETIME,
    kernel: *FILETIME,
    user: *FILETIME,
) callconv(.winapi) i32;
// The PSAPI entry point as exported by kernel32 since Win7, so no extra lib.
extern "kernel32" fn K32GetProcessMemoryInfo(
    process: *anyopaque,
    counters: *ProcessMemoryCounters,
    cb: u32,
) callconv(.winapi) i32;
