const std = @import("std");
const build_zon = @import("build.zig.zon");
const version_label = @import("src/core/version_label.zig");
// zigui's build-time API (androidApk / iosApp): the dependency key doubles as a build
// import, same as the module. Used only by the `android` and `ios` steps.
const zigui_pkg = @import("zigui");

// Config the mobile import hooks need; androidApk (once per device ABI) and iosApp call them
// with only (b, target, zigui), so build()'s locals reach them through here.
var g_android_optimize: std.builtin.OptimizeMode = .debug;
var g_ios_optimize: std.builtin.OptimizeMode = .debug;
var g_mobile_version: []const u8 = "";
// The build number (-Dbuild): one per release, the same on every platform, only ever going up.
// Releases use YYYYMMDDNN, the date and the day's count (scripts/release.sh).
var g_build: u32 = 0;
var g_mobile_addon: ?std.Build.LazyPath = null;
// The add-on's generated Android notices (its android/notices/notices.zig), given to it as the
// module `addon_android_notices` on Android only; see addon_notices.
var g_android_notices: ?std.Build.LazyPath = null;
var g_app_id: []const u8 = RELEASE_ID;
// -Dseed: the demo fixture (collections, environments, a demo workspace). Defaults to Debug only.
var g_seed: ?bool = null;
var g_dev_tools: ?bool = null;

// The app's id on every platform: bundle id, Android package, the data folder's name, the
// keychain service and the Linux desktop entry. Store ids are permanent once published.
const RELEASE_ID = "app.usedover.dover";
const DEV_ID = RELEASE_ID ++ ".dev";

const Asset = struct { name: []const u8, path: []const u8 };

// Built-in themes ship as .zon token files; fonts + the brand mark embed into the binary so the
// install is a single file (@embedFile can't reach outside the module root, hence anon imports).
// Regenerate a font subset from the full sources in assets/font with fontTools (keep the
// typographic family name, or SemiBold resolves as a separate family and bold breaks on Linux):
//   pyftsubset <full>.ttf --output-file=subset/<full>.ttf --name-IDs='*' --unicodes=\
//   "U+0020-007E,U+00A0-00FF,U+0100-017F,U+0370-03FF,U+0400-04FF,U+2000-206F,\
//    U+20A0-20BF,U+2190-21FF,U+2300-23FF,U+FFFD"
const builtin_themes = [_]Asset{
    .{ .name = "builtin_catppuccin_mocha", .path = "assets/theme/catppuccin-mocha.zon" },
    .{ .name = "builtin_dover_dark", .path = "assets/theme/dover-dark.zon" },
    .{ .name = "builtin_dover_light", .path = "assets/theme/dover-light.zon" },
    .{ .name = "builtin_tokyo_night", .path = "assets/theme/tokyo-night.zon" },
    .{ .name = "builtin_tokyo_night_day", .path = "assets/theme/tokyo-night-day.zon" },
    .{ .name = "builtin_rose_pine", .path = "assets/theme/rose-pine.zon" },
    .{ .name = "builtin_rose_pine_dawn", .path = "assets/theme/rose-pine-dawn.zon" },
};
const bundled_fonts = [_]Asset{
    .{ .name = "font_inter_regular", .path = "assets/font/subset/Inter-Regular.ttf" },
    .{ .name = "font_inter_semibold", .path = "assets/font/subset/Inter-SemiBold.ttf" },
    .{ .name = "font_geistmono_regular", .path = "assets/font/subset/GeistMono-Regular.ttf" },
    .{ .name = "font_geistmono_semibold", .path = "assets/font/subset/GeistMono-SemiBold.ttf" },
};
// The signing tool's update signature test vector, for the updater's tests only.
const update_vector = [_]Asset{
    .{ .name = "update_vector_manifest", .path = "testdata/update/manifest.json" },
    .{ .name = "update_vector_sig", .path = "testdata/update/manifest.sig" },
    .{ .name = "update_vector_pub", .path = "testdata/update/test-only-key.pub" },
    // The one-line install script for Linux and macOS carries its own copy of the release keys.
    .{ .name = "web_install_script", .path = "build/install.sh" },
    .{ .name = "dov_install_script", .path = "build/dov/install.sh" },
    // A Dover Legacy database with test data, encrypted under a test-only master key.
    .{ .name = "legacy_fixture_db", .path = "testdata/legacy/dover.db" },
    .{ .name = "legacy_fixture_master", .path = "testdata/legacy/master.bin" },
};

// The third-party license texts the Settings > About licenses view shows.
const license_texts = [_]Asset{
    .{ .name = "license_agpl", .path = "LICENSE" },
    .{ .name = "license_inter", .path = "licenses/Inter-OFL-1.1.txt" },
    .{ .name = "license_geist_mono", .path = "licenses/GeistMono-OFL-1.1.txt" },
    .{ .name = "license_zig", .path = "licenses/Zig-MIT.txt" },
    .{ .name = "license_zigui", .path = "licenses/zigui-MIT.txt" },
    .{ .name = "license_lucide", .path = "licenses/Lucide-ISC.txt" },
    .{ .name = "license_talas", .path = "licenses/talas-MIT.txt" },
    .{ .name = "license_tokyonight", .path = "licenses/tokyonight-Apache-2.0.txt" },
    .{ .name = "license_rose_pine", .path = "licenses/rose-pine-MIT.txt" },
    .{ .name = "license_catppuccin", .path = "licenses/catppuccin-MIT.txt" },
    .{ .name = "license_dracula", .path = "licenses/dracula-MIT.txt" },
    .{ .name = "license_one_dark_pro", .path = "licenses/one-dark-pro-MIT.txt" },
    .{ .name = "license_github_theme", .path = "licenses/github-vscode-theme-MIT.txt" },
};
const logo_assets = [_]Asset{
    .{ .name = "logo_mark_on_dark_1x", .path = "assets/logo/mark-on-dark@1x.png" },
    .{ .name = "logo_mark_on_dark_2x", .path = "assets/logo/mark-on-dark@2x.png" },
    .{ .name = "logo_mark_on_dark_3x", .path = "assets/logo/mark-on-dark@3x.png" },
    .{ .name = "logo_mark_on_light_1x", .path = "assets/logo/mark-on-light@1x.png" },
    .{ .name = "logo_mark_on_light_2x", .path = "assets/logo/mark-on-light@2x.png" },
    .{ .name = "logo_mark_on_light_3x", .path = "assets/logo/mark-on-light@3x.png" },
    .{ .name = "logo_lockup_on_dark_1x", .path = "assets/logo/lockup-on-dark@1x.png" },
    .{ .name = "logo_lockup_on_dark_2x", .path = "assets/logo/lockup-on-dark@2x.png" },
    .{ .name = "logo_lockup_on_dark_3x", .path = "assets/logo/lockup-on-dark@3x.png" },
    .{ .name = "logo_lockup_on_light_1x", .path = "assets/logo/lockup-on-light@1x.png" },
    .{ .name = "logo_lockup_on_light_2x", .path = "assets/logo/lockup-on-light@2x.png" },
    .{ .name = "logo_lockup_on_light_3x", .path = "assets/logo/lockup-on-light@3x.png" },
};

// A non-host arch or a versioned -Dtarget (aarch64-macos.12.0) is a cross-compile to Zig, and
// then it doesn't detect the system SDK: the link fails with "unable to find framework 'IOKit'".
// The SDK path xcrun reports gives the search dirs. Mac hosts only, as is linking for macOS.
fn detectMacosSdk(b: *std.Build) ?[]const u8 {
    const out = std.mem.trim(u8, b.run(&.{ "xcrun", "--show-sdk-path" }), " \t\r\n");
    return if (out.len == 0) null else b.dupe(out);
}

// The frameworks, and the SDK's usr/lib for the libraries they name (CoreFoundation's .tbd names
// /usr/lib/libobjc.A.dylib): without it, a link for an explicit -Dtarget such as
// aarch64-macos.12.0, which the release builds use, cannot resolve them.
fn addMacosSdkPaths(b: *std.Build, m: *std.Build.Module, sdk: []const u8) void {
    m.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk}) });
    m.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk}) });
}

// Which set of app icons a build takes, a folder of assets/icon: the dev id takes the dev set,
// so a dev build beside a release is told apart in the dock (assets/icon/README.md).
fn icon_channel() []const u8 {
    std.debug.assert(g_app_id.len > 0);
    return if (std.mem.endsWith(u8, g_app_id, ".dev")) "dev" else "release";
}

// OS keychain links + the embedded theme/font/logo assets, shared by every dover exe variant.
fn configExe(b: *std.Build, exe: *std.Build.Step.Compile, target: std.Build.ResolvedTarget, macos_sdk: ?[]const u8) void {
    // The variable-store master key lives in the OS keychain (macOS Security externs, Windows DPAPI).
    if (target.result.os.tag == .macos) {
        exe.root_module.linkFramework("Security", .{});
        exe.root_module.linkFramework("CoreFoundation", .{});
        if (macos_sdk) |sdk| addMacosSdkPaths(b, exe.root_module, sdk);
    }
    if (target.result.os.tag == .windows) {
        exe.root_module.linkSystemLibrary("crypt32", .{});
        // GUI app: link as the Windows subsystem so launching from Explorer doesn't pop a console
        // window (the default for a Zig exe is the console subsystem).
        exe.subsystem = .windows;
        // The app icon: Explorer and the taskbar show it, and the window class loads it as
        // resource 1. The resource file is written beside a copy of this channel's .ico.
        const res = b.addWriteFiles();
        const ico = b.fmt("assets/icon/{s}/windows/dover.ico", .{icon_channel()});
        _ = res.addCopyFile(b.path(ico), "dover.ico");
        const rc = res.add("dover.rc", "1 ICON \"dover.ico\"\n");
        exe.root_module.addWin32ResourceFile(.{ .file = rc });
    }
    inline for (builtin_themes ++ bundled_fonts ++ logo_assets ++ license_texts) |a| {
        exe.root_module.addAnonymousImport(a.name, .{ .root_source_file = b.path(a.path) });
    }
}

// Dependency modules are per-optimize; b.dependency caches by args, so the same
// (target, optimize) twice reuses one instance.
fn addDoverExe(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    addon_root: std.Build.LazyPath,
    has_addon: bool,
    version: []const u8,
    app_id: []const u8,
    macos_sdk: ?[]const u8,
    dev_tools: bool,
) *std.Build.Step.Compile {
    // zigui's own dev tools (the press and type scripts, frame stats) follow the app's, so a
    // release-optimized dev build can be driven and measured.
    const zigui_args = .{ .target = target, .optimize = optimize, .dev_tools = dev_tools };
    const zigui = b.dependency("zigui", zigui_args).module("zigui");
    // talas: the pure-Zig JS engine that runs pre/post request scripts.
    const talas = b.dependency("talas", .{ .target = target, .optimize = optimize }).module("talas");
    // The addon seam: `-Daddon=<dir>` swaps the no-op stub for <dir>/addon.zig.
    const addon = b.createModule(.{
        .root_source_file = addon_root,
        .target = target,
        .imports = &.{.{ .name = "zigui", .module = zigui }},
    });
    const options = b.addOptions();
    options.addOption(bool, "addon", has_addon);
    options.addOption(bool, "seed", g_seed orelse (optimize == .debug)); // the dev seed fixture; never in a release
    options.addOption(bool, "dev_tools", dev_tools);
    options.addOption([]const u8, "version", version);
    options.addOption(u32, "build", g_build);
    options.addOption([]const u8, "app_id", app_id);
    const exe = b.addExecutable(.{
        .name = "dover",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zigui", .module = zigui },
                .{ .name = "build_options", .module = options.createModule() },
                .{ .name = "addon", .module = addon },
                .{ .name = "talas", .module = talas },
            },
        }),
    });
    configExe(b, exe, target, macos_sdk);
    return exe;
}

// The extra module imports for a mobile app root (src/main_android.zig, src/main_ios.zig):
// talas, the addon seam (`-Daddon` or the stub), the build options, and every embedded
// asset (@embedFile resolves these by import name). zigui's androidApk (once per device ABI)
// and iosApp call these with the resolved target so each dependency is built for it.
fn androidImports(b: *std.Build, target: std.Build.ResolvedTarget, zigui: *std.Build.Module) []const std.Build.Module.Import {
    return mobileImports(b, target, zigui, g_android_optimize);
}

fn iosImports(b: *std.Build, target: std.Build.ResolvedTarget, zigui: *std.Build.Module) []const std.Build.Module.Import {
    return mobileImports(b, target, zigui, g_ios_optimize);
}

fn mobileImports(b: *std.Build, target: std.Build.ResolvedTarget, zigui: *std.Build.Module, optimize: std.builtin.OptimizeMode) []const std.Build.Module.Import {
    const talas = b.dependency("talas", .{ .target = target, .optimize = optimize }).module("talas");
    const addon = b.createModule(.{
        .root_source_file = g_mobile_addon orelse b.path("src/addon_stub.zig"),
        .target = target,
        .imports = &.{.{ .name = "zigui", .module = zigui }},
    });
    // Only an Android build gets it: the add-on imports it by name under a comptime Android
    // check, and a name a module doesn't have is fine where it isn't analyzed.
    if (target.result.abi.isAndroid()) if (g_android_notices) |notices| {
        addon.addImport("addon_android_notices", b.createModule(.{ .root_source_file = notices }));
    };
    const options = b.addOptions();
    options.addOption(bool, "addon", g_mobile_addon != null);
    // The seed follows the optimize mode asked for, not the one a mobile target forces.
    options.addOption(bool, "seed", g_seed orelse (g_android_optimize == .debug));
    options.addOption(bool, "dev_tools", g_dev_tools orelse (g_android_optimize == .debug));
    options.addOption([]const u8, "version", g_mobile_version);
    options.addOption(u32, "build", g_build);
    options.addOption([]const u8, "app_id", g_app_id);

    var list: std.ArrayList(std.Build.Module.Import) = .empty;
    list.append(b.allocator, .{ .name = "talas", .module = talas }) catch @panic("OOM");
    list.append(b.allocator, .{ .name = "addon", .module = addon }) catch @panic("OOM");
    list.append(b.allocator, .{ .name = "build_options", .module = options.createModule() }) catch @panic("OOM");
    inline for (builtin_themes ++ bundled_fonts ++ logo_assets ++ license_texts) |a| {
        list.append(b.allocator, .{
            .name = a.name,
            .module = b.createModule(.{ .root_source_file = b.path(a.path) }),
        }) catch @panic("OOM");
    }
    return list.toOwnedSlice(b.allocator) catch @panic("OOM");
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const addon_path = b.option([]const u8, "addon", "path to an addon module root directory (its addon.zig becomes the `addon` module)");
    const has_addon = addon_path != null;
    // Off gives a dev build the same first run as a release: one empty workspace with a fresh id,
    // so several dev installs can sync to one server without claiming the same workspace.
    g_seed = b.option(bool, "seed", "build in the demo fixture (default: Debug only)");
    g_dev_tools = b.option(bool, "dev_tools", "debug overlay, lint, dev logs (default: Debug)");
    // Version is sourced from build.zig.zon; -Dversion overrides it (e.g. a CI-injected tag).
    const version = b.option([]const u8, "version", "override the version from build.zig.zon") orelse build_zon.version;
    // The id channel. Release builds use app.usedover.dover; dev and test builds use
    // app.usedover.dover.dev, so they keep their own data folder and keychain item and install
    // next to a release instead of over it. A clean semver (`1.0.1`) is a release, any
    // pre-release suffix (`1.0.1-dev`, `1.0.1-rc1`) is dev. -Drelease overrides it.
    const has_prerelease = std.mem.indexOfScalar(u8, version, '-') != null;
    const is_release = b.option(bool, "release", "release channel: app id " ++ RELEASE_ID ++ "; default: a clean semver is release, a -suffix (e.g. 1.0.1-dev) is " ++ DEV_ID) orelse
        !has_prerelease;
    const app_id: []const u8 = if (is_release) RELEASE_ID else DEV_ID;
    g_app_id = app_id;
    const build_help = "the build number, the same on every platform (default 0: dev)";
    g_build = b.option(u32, "build", build_help) orelse 0;
    if (g_build > version_label.build_max) std.process.fatal(
        "-Dbuild={d} is past {d}, Play's largest versionCode",
        .{ g_build, version_label.build_max },
    );
    const short_version = version_label.bundle_short(version) orelse
        std.process.fatal("version {s} must start with 1 to 3 dot-separated integers", .{version});
    // macOS codesign identity for `dist`; without it, packaging signs ad-hoc (no cert).
    const sign_id = b.option([]const u8, "sign-id", "macOS codesign identity (default: ad-hoc '-')") orelse "-";

    const addon_root: std.Build.LazyPath = if (addon_path) |ap|
        .{ .cwd_relative = b.fmt("{s}/addon.zig", .{ap}) }
    else
        b.path("src/addon_stub.zig");

    // Mac host and macOS target only; see detectMacosSdk. Zig 0.17 has no b.sysroot, so the SDK
    // reaches the link only through the search paths addMacosSdkPaths adds.
    const macos_sdk: ?[]const u8 =
        if (target.result.os.tag == .macos and b.graph.host.result.os.tag == .macos)
            detectMacosSdk(b)
        else
            null;

    const dev_tools = g_dev_tools orelse (optimize == .debug);
    const exe = addDoverExe(
        b,
        target,
        optimize,
        addon_root,
        has_addon,
        version,
        app_id,
        macos_sdk,
        dev_tools,
    );
    b.installArtifact(exe);
    if (target.result.os.tag == .macos) install_macos_bundle(b, exe, app_id, short_version);

    // `zig build dist -Dtarget=<triple>` packages the target OS's artifact through scripts/dist.sh
    // and build/<os>/. Always ReleaseSmall, whatever -Doptimize says, and never dev_tools: a
    // shipped binary must not read a dev keyfile.
    const dist_exe = addDoverExe(
        b,
        target,
        .small,
        addon_root,
        has_addon,
        version,
        app_id,
        macos_sdk,
        false,
    );
    // Packaging runs on the host: PowerShell on Windows, which may have no bash, bash elsewhere.
    const dist = if (b.graph.host.result.os.tag == .windows) blk: {
        const c = b.addSystemCommand(&.{ "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File" });
        c.addFileArg(b.path("scripts/dist.ps1"));
        break :blk c;
    } else blk: {
        const c = b.addSystemCommand(&.{"bash"});
        c.addFileArg(b.path("scripts/dist.sh"));
        break :blk c;
    };
    dist.addArgs(&.{ version, @tagName(target.result.os.tag), @tagName(target.result.cpu.arch) });
    dist.addFileArg(dist_exe.getEmittedBin());
    dist.setEnvironmentVariable("DOVER_ROOT", b.root.root_dir.path orelse ".");
    dist.setEnvironmentVariable("DOVER_SIGN_ID", sign_id);
    dist.setEnvironmentVariable("DOVER_APP_ID", app_id);
    dist.setEnvironmentVariable("DOVER_BUILD", b.fmt("{d}", .{g_build}));
    dist.setEnvironmentVariable("DOVER_SHORT_VERSION", short_version);
    const dist_step = b.step("dist", "Package a ReleaseSmall distributable release artifact for -Dtarget");
    dist_step.dependOn(&dist.step);

    // On macOS `run` starts the binary inside zig-out/Dover.app, so the running app shows the
    // bundle's id and icon; elsewhere the artifact itself.
    const run_cmd = if (target.result.os.tag == .macos) blk: {
        const c = std.Build.Step.Run.create(b, "run Dover.app");
        c.addFileArg(b.graph.path(.install_prefix, "Dover.app/Contents/MacOS/dover"));
        break :blk c;
    } else b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the desktop app");
    run_step.dependOn(&run_cmd.step);

    // `zig build android` cross-compiles the app .so for both device ABIs and packages a
    // signed APK (needs ANDROID_HOME/JAVA_HOME; see zigui/docs/android.md). The app root is
    // src/main_android.zig; its per-ABI module graph is supplied by androidImports.
    add_android(b, optimize, version, app_id, addon_path, addon_root);

    // `zig build ios` builds Dover.app for the iOS Simulator (macOS host with Xcode only;
    // elsewhere iosApp returns null and no iOS step exists). The app root is
    // src/main_ios.zig, sharing the mobile shell with Android. A Debug build links a
    // symbolizer the simulator SDK lacks, so Debug becomes ReleaseSafe: still bounds- and
    // overflow-checked, unlike the ReleaseSmall zigui's own helper picks.
    g_ios_optimize = if (optimize == .debug) .ReleaseSafe else optimize;
    const ios_parts = addon_ios(b, addon_path);
    if (zigui_pkg.iosApp(b, .{
        .name = "Dover",
        .source = b.path("src/main_ios.zig"),
        .info_plist = ios_info_plist(b, app_id, version),
        .bundle_id = app_id,
        .optimize = g_ios_optimize,
        .extra = iosImports,
        .swift_sources = ios_parts.swift,
        .frameworks = ios_parts.frameworks,
        // The add-on's Swift talks to the app through zigui's napi.swift.
        .include_swift_bridge = ios_parts.swift.len > 0,
        // The semantics lint and layout dump on the simulator (zigui/docs/debugging.md).
        .dev_tools = g_dev_tools orelse false,
        .resources = ios_icons(b),
    })) |launch| {
        b.step("ios-run", "Install + launch Dover.app on the booted iOS Simulator").dependOn(launch);
    }

    // dov: the headless collection runner. Shares the engine (src/engine/*) with the app
    // but links no GUI: its root module omits zigui/addon, so any engine file that reached GUI
    // code would fail to compile. Variables come from the environment; it never opens the
    // keychain store, so no keychain links are needed.
    const runner_talas = b.dependency("talas", .{ .target = target, .optimize = optimize }).module("talas");
    const runner_opts = b.addOptions();
    runner_opts.addOption(bool, "addon", false);
    runner_opts.addOption(bool, "seed", false);
    runner_opts.addOption([]const u8, "version", version);
    runner_opts.addOption([]const u8, "app_id", app_id);
    const run_exe = b.addExecutable(.{
        .name = "dov",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "talas", .module = runner_talas },
                .{ .name = "build_options", .module = runner_opts.createModule() },
            },
        }),
    });
    b.installArtifact(run_exe);
    const runner_run = b.addRunArtifact(run_exe);
    runner_run.addPassthruArgs();
    const runner_step = b.step("runner", "Run the collection runner CLI (dov)");
    runner_step.dependOn(&runner_run.step);

    // Only the dov CLI, for the release artifacts and the Docker image. It links nothing but
    // libc, std and talas, so it cross-compiles cleanly:
    //   zig build runner-dist -Doptimize=ReleaseSmall -Dtarget=<triple>
    // installs zig-out/bin/dov.
    const runner_install = b.addInstallArtifact(run_exe, .{});
    const runner_dist_step = b.step("runner-dist", "Install just the dov CLI (headless, cross-compilable)");
    runner_dist_step.dependOn(&runner_install.step);

    // Tests root at src/tests.zig (the aggregator), not the exe's main.zig: Zig only runs a file's
    // `test` blocks when it is the compilation root or is pulled in by one. The module mirrors the
    // exe's imports so every source file still resolves zigui/addon/build_options/talas.
    const zigui_t = b.dependency("zigui", .{ .target = target, .optimize = optimize }).module("zigui");
    const talas_t = b.dependency("talas", .{ .target = target, .optimize = optimize }).module("talas");
    const addon_t = b.createModule(.{
        .root_source_file = addon_root,
        .target = target,
        .imports = &.{.{ .name = "zigui", .module = zigui_t }},
    });
    const opts_t = b.addOptions();
    opts_t.addOption(bool, "addon", has_addon);
    opts_t.addOption(bool, "seed", g_seed orelse (optimize == .debug));
    opts_t.addOption(bool, "dev_tools", false);
    opts_t.addOption([]const u8, "version", version);
    opts_t.addOption([]const u8, "app_id", app_id);
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui", .module = zigui_t },
            .{ .name = "build_options", .module = opts_t.createModule() },
            .{ .name = "addon", .module = addon_t },
            .{ .name = "talas", .module = talas_t },
        },
    });
    inline for (builtin_themes ++ license_texts ++ update_vector) |a| {
        test_mod.addAnonymousImport(a.name, .{ .root_source_file = b.path(a.path) });
    }
    if (target.result.os.tag == .macos) {
        test_mod.linkFramework("Security", .{});
        test_mod.linkFramework("CoreFoundation", .{});
        if (macos_sdk) |sdk| addMacosSdkPaths(b, test_mod, sdk);
    }
    if (target.result.os.tag == .windows) {
        test_mod.linkSystemLibrary("crypt32", .{});
    }
    const exe_tests = b.addTest(.{ .root_module = test_mod });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
}

// A source file with the release id swapped for this build's, so a dev build installs as its own
// app. The id must appear exactly once in `marker`, or the file and this code have drifted apart.
fn with_app_id(b: *std.Build, rel_path: []const u8, comptime marker: []const u8, app_id: []const u8) []const u8 {
    const path = b.root.joinString(b.allocator, rel_path) catch @panic("OOM");
    const text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(64 * 1024)) catch
        std.debug.panic("{s} unreadable", .{rel_path});
    // A read here is outside the step graph; this tells the cached graph to reconfigure on an edit.
    b.dependOnFileContents(b.path(rel_path));
    const from = std.fmt.comptimePrint(marker, .{RELEASE_ID});
    if (std.mem.count(u8, text, from) != 1) std.debug.panic("{s} must hold {s} once", .{ rel_path, from });
    const to = std.mem.replaceOwned(u8, b.allocator, from, RELEASE_ID, app_id) catch @panic("OOM");
    return std.mem.replaceOwned(u8, b.allocator, text, from, to) catch @panic("OOM");
}

// A macOS build also installs zig-out/Dover.app: the same binary inside a bundle with the
// packaged app's Info.plist (this build's id, so a dev build is app.usedover.dover.dev) and the
// channel's icon, so the Dock, Cmd+Tab and Finder show it while developing. zig-out/bin/dover
// stays for scripts and dev tools. Not under bin/: `zig build ios` puts the iOS app there.
fn install_macos_bundle(b: *std.Build, exe: *std.Build.Step.Compile, app_id: []const u8, short_version: []const u8) void {
    const install = b.getInstallStep();
    const bin = b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .{ .custom = "Dover.app/Contents/MacOS" } },
        .pdb_dir = .disabled,
        .h_dir = .disabled,
        .implib_dir = .disabled,
    });
    install.dependOn(&bin.step);

    const tpl = "build/macos/Info.plist";
    const path = b.root.joinString(b.allocator, tpl) catch @panic("OOM");
    var text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(64 * 1024)) catch
        std.debug.panic("{s} unreadable", .{tpl});
    b.dependOnFileContents(b.path(tpl));
    const marks = [_][2][]const u8{
        .{ "@APP_ID@", app_id },
        .{ "@SHORT_VERSION@", short_version },
        .{ "@BUILD@", b.fmt("{d}", .{@max(g_build, 1)}) }, // as dist.sh: a dev build reports 1
    };
    for (marks) |m| {
        if (std.mem.count(u8, text, m[0]) != 1) std.debug.panic("{s} must hold {s} once", .{ tpl, m[0] });
        text = std.mem.replaceOwned(u8, b.allocator, text, m[0], m[1]) catch @panic("OOM");
    }
    std.debug.assert(std.mem.indexOfScalar(u8, text, '@') == null);
    const plist = b.addWriteFiles().add("Info.plist", text);
    install.dependOn(&b.addInstallFileWithDir(plist, .prefix, "Dover.app/Contents/Info.plist").step);

    const icns = b.path(b.fmt("assets/icon/{s}/macos/dover.icns", .{icon_channel()}));
    install.dependOn(&b.addInstallFileWithDir(icns, .prefix, "Dover.app/Contents/Resources/dover.icns").step);
}

// The home screen icon: this channel's files (assets/icon/README.md) under the names iOS
// looks for, the base names ios/Info.plist lists followed by the scale.
fn ios_icons(b: *std.Build) []const zigui_pkg.IOSResource {
    const sizes = [_]struct { px: u16, name: []const u8 }{
        .{ .px = 120, .name = "AppIcon60x60@2x.png" },
        .{ .px = 180, .name = "AppIcon60x60@3x.png" },
        .{ .px = 152, .name = "AppIcon76x76@2x~ipad.png" },
        .{ .px = 167, .name = "AppIcon83.5x83.5@2x~ipad.png" },
    };
    const out = b.allocator.alloc(zigui_pkg.IOSResource, sizes.len) catch @panic("OOM");
    for (sizes, out) |s, *res| {
        const path = b.fmt("assets/icon/{s}/ios/AppIcon-{d}.png", .{ icon_channel(), s.px });
        res.* = .{ .file = b.path(path), .name = s.name };
    }
    std.debug.assert(out.len == sizes.len);
    return out;
}

fn ios_info_plist(b: *std.Build, app_id: []const u8, version: []const u8) std.Build.LazyPath {
    const text = with_app_id(b, "ios/Info.plist", "<string>{s}</string>", app_id);
    const short = version_label.bundle_short(version).?; // checked when the options were read
    const stamped = with_version(b, "ios/Info.plist", text, short);
    return b.addWriteFiles().add("Info.plist", stamped);
}

// Fills the one @VERSION@ and the one @BUILD@ a manifest or plist holds, so no platform carries
// a version of its own. Each must appear exactly once, or the file and this code have drifted.
fn with_version(
    b: *std.Build,
    rel_path: []const u8,
    text: []const u8,
    version: []const u8,
) []const u8 {
    std.debug.assert(version.len > 0);
    for ([_][]const u8{ "@VERSION@", "@BUILD@" }) |mark| {
        if (std.mem.count(u8, text, mark) != 1)
            std.debug.panic("{s} must hold {s} once", .{ rel_path, mark });
    }
    const code = b.fmt("{d}", .{version_label.bundle_build(g_build)});
    const a = b.allocator;
    const with_v = std.mem.replaceOwned(u8, a, text, "@VERSION@", version) catch @panic("OOM");
    const out = std.mem.replaceOwned(u8, a, with_v, "@BUILD@", code) catch @panic("OOM");
    std.debug.assert(std.mem.indexOf(u8, out, "@BUILD@") == null);
    return out;
}

// What an add-on brings to the iOS app, read from <addon>/ios when it has one:
//   swift/*.swift   Swift compiled with the app (it reaches the app's Zig through napi.swift)
//   frameworks      the system frameworks its code uses, one name per line
const IosParts = struct {
    swift: []const std.Build.LazyPath = &.{},
    frameworks: []const []const u8 = &.{},
};

fn addon_ios(b: *std.Build, addon_path: ?[]const u8) IosParts {
    const addon = addon_path orelse return .{};
    std.debug.assert(addon.len > 0);
    const io = b.graph.io;
    const root = b.fmt("{s}/ios", .{addon});
    var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch return .{};
    defer dir.close(io);
    b.dependOnDirectoryContents(.{ .cwd_relative = root });
    var parts: IosParts = .{};
    if (dir.openDir(io, "swift", .{ .iterate = true })) |opened| {
        var swift_dir = opened;
        defer swift_dir.close(io);
        // A Swift file added later reconfigures the build, as a change to one already listed does.
        b.dependOnDirectoryContents(.{ .cwd_relative = b.fmt("{s}/swift", .{root}) });
        parts.swift = addon_swift(b, swift_dir, root);
    } else |_| {}
    if (dir.readFileAlloc(io, "frameworks", b.allocator, .limited(4096))) |text| {
        b.dependOnFileContents(.{ .cwd_relative = b.fmt("{s}/frameworks", .{root}) });
        var names: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeAny(u8, text, " \t\r\n");
        while (lines.next()) |name| {
            if (!framework_name(name)) std.debug.panic("ios/frameworks: \"{s}\" isn't a framework name", .{name});
            names.append(b.allocator, name) catch @panic("OOM");
        }
        parts.frameworks = names.items;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => std.debug.panic("ios/frameworks unreadable: {t}", .{err}),
    }
    return parts;
}

// Every .swift file in the add-on's ios/swift, sorted so the build doesn't depend on the
// directory's order.
fn addon_swift(b: *std.Build, dir: std.Io.Dir, root: []const u8) []const std.Build.LazyPath {
    std.debug.assert(root.len > 0);
    const io = b.graph.io;
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| std.debug.panic("ios/swift unreadable: {t}", .{err})) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".swift")) continue;
        names.append(b.allocator, b.dupe(e.name)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    const paths = b.allocator.alloc(std.Build.LazyPath, names.items.len) catch @panic("OOM");
    for (names.items, paths) |name, *path| path.* = .{ .cwd_relative = b.fmt("{s}/swift/{s}", .{ root, name }) };
    std.debug.assert(paths.len == names.items.len);
    return paths;
}

fn framework_name(name: []const u8) bool {
    std.debug.assert(name.len > 0);
    if (name.len > 64 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

// `zig build android` and `android-run`, with whatever the add-on brings to the APK.
fn add_android(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    version: []const u8,
    app_id: []const u8,
    addon_path: ?[]const u8,
    addon_root: std.Build.LazyPath,
) void {
    std.debug.assert(version.len > 0);
    std.debug.assert(app_id.len > 0);
    g_android_optimize = optimize;
    g_mobile_version = version;
    if (addon_path != null) g_mobile_addon = addon_root;
    // androidApk registers the `android` build step itself and returns the launch step
    // (adb install + start); wire that under `android-run` for `zig build android-run`.
    const parts = addon_android(b, addon_path, app_id);
    if (zigui_pkg.androidApk(b, .{
        .name = "dover",
        .source = b.path("src/main_android.zig"),
        .manifest = android_manifest(b, app_id, addon_path != null, parts),
        .package_name = app_id,
        .optimize = optimize,
        .out_name = "dover.apk",
        .bundle_name = "dover.aab",
        .extra = androidImports,
        .include_secure_store = true, // seal the variable-store master key in the Keystore
        .include_share_provider = true, // Share Log hands the log file to the app picked
        // Only an add-on scans QR codes; without one the APK asks for no camera.
        .include_qr_scanner = addon_path != null,
        .extra_java_dirs = parts.java_dirs,
        // The add-on's Java talks to the app through zigui's napi.java.
        .include_java_bridge = parts.java_dirs.len > 0,
        .extra_jars = parts.jars,
        .extra_res = app_res(b, parts.res),
        // Libraries come with more code than the app calls; R8 drops the rest.
        .shrink = parts.jars.len > 0,
        .pg_confs = if (parts.jars.len > 0) parts.rules else &.{},
    })) |launch| {
        b.step("android-run", "Install + launch the APK on a device/emulator").dependOn(launch);
    }
    // A Debug build trusts development keys, so the release app id never builds a Debug APK: a
    // store upload must come out optimized. Only these steps fail; configuring for any other
    // step (a desktop dist with a release version, the tests) is untouched.
    if (std.mem.eql(u8, app_id, RELEASE_ID) and optimize == .debug) {
        const refuse = b.addFail("the release app id builds Android only optimized: pass -Doptimize=ReleaseSmall, or keep a -dev version");
        if (b.top_level_steps.get("android")) |s| s.step.dependOn(&refuse.step);
        if (b.top_level_steps.get("android-run")) |s| s.step.dependOn(&refuse.step);
    }
    refuse_bundle(b, optimize, app_id);
}

// The Play upload bundle is the store build: the release app id, optimized, without dev tools,
// with a build number for its versionCode. Anything else fails `android-bundle` only.
fn refuse_bundle(b: *std.Build, optimize: std.builtin.OptimizeMode, app_id: []const u8) void {
    std.debug.assert(app_id.len > 0);
    const step = b.top_level_steps.get("android-bundle") orelse return;
    const reason: ?[]const u8 = if (!std.mem.eql(u8, app_id, RELEASE_ID))
        "android-bundle builds the release app id only: use a clean version (or -Drelease)"
    else if (optimize == .debug)
        "android-bundle builds optimized only: pass -Doptimize=ReleaseSmall"
    else if (g_dev_tools orelse false)
        "android-bundle builds without dev tools: drop -Ddev_tools"
    else if (g_seed orelse false)
        "android-bundle builds without the demo fixture: drop -Dseed"
    else if (g_build == 0)
        "android-bundle needs -Dbuild=YYYYMMDDNN, the versionCode Play orders uploads by"
    else
        null;
    if (reason) |r| step.step.dependOn(&b.addFail(r).step);
}

// Dover's own resources (the backup rules the manifest names), then the add-on's libraries'.
fn app_res(b: *std.Build, libs: []const zigui_pkg.AndroidRes) []const zigui_pkg.AndroidRes {
    const all = b.allocator.alloc(zigui_pkg.AndroidRes, libs.len + 2) catch @panic("OOM");
    all[0] = .{ .package = "app.usedover.dover.res", .dir = b.path("android/res") };
    // The launcher icon the manifest names: this channel's mipmaps (assets/icon/README.md).
    const icons = b.fmt("assets/icon/{s}/android/res", .{icon_channel()});
    all[1] = .{ .package = "app.usedover.dover.icon", .dir = b.path(icons) };
    @memcpy(all[2..], libs);
    std.debug.assert(all.len == libs.len + 2);
    std.debug.assert(all[0].package.len > 0);
    return all;
}

// What an add-on brings to the APK, read from <addon>/android when it has one:
//   java/             Java package trees, compiled with the app
//   libs/<name>/      a library: classes.jar; res/ with a `package` file naming its R
//                     package; proguard.txt
//   rules.pro         R8 rules for the add-on's Java (what native code reaches by name)
//   uses.xml          manifest lines before <application> (permissions, <queries>)
//   application.xml   manifest lines inside <application> (activities, meta-data)
// ${applicationId} in either manifest part becomes this build's app id.
const AndroidParts = struct {
    java_dirs: []const std.Build.LazyPath = &.{},
    jars: []const std.Build.LazyPath = &.{},
    res: []const zigui_pkg.AndroidRes = &.{},
    rules: []const std.Build.LazyPath = &.{},
    uses: []const u8 = "",
    application: []const u8 = "",
};

const ANDROID_LIBS_MAX = 256;

fn addon_android(b: *std.Build, addon_path: ?[]const u8, app_id: []const u8) AndroidParts {
    const addon = addon_path orelse return .{};
    std.debug.assert(addon.len > 0);
    std.debug.assert(app_id.len > 0);
    const io = b.graph.io;
    b.dependOnDirectoryContents(.{ .cwd_relative = addon });
    const root = b.fmt("{s}/android", .{addon});
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return .{};
    defer dir.close(io);
    b.dependOnDirectoryContents(.{ .cwd_relative = root });
    var parts: AndroidParts = .{
        .uses = addon_manifest_part(b, dir, root, "uses.xml", app_id),
        .application = addon_manifest_part(b, dir, root, "application.xml", app_id),
    };
    if (dir.access(io, "java", .{})) |_| {
        parts.java_dirs = b.allocator.dupe(std.Build.LazyPath, &.{
            .{ .cwd_relative = b.fmt("{s}/java", .{root}) },
        }) catch @panic("OOM");
    } else |_| {}
    var rules: std.ArrayList(std.Build.LazyPath) = .empty;
    if (dir.access(io, "rules.pro", .{})) |_| {
        const rule: std.Build.LazyPath = .{ .cwd_relative = b.fmt("{s}/rules.pro", .{root}) };
        rules.append(b.allocator, rule) catch @panic("OOM");
    } else |_| {}
    addon_libs(b, dir, root, &parts, &rules);
    parts.rules = rules.items;
    g_android_notices = addon_notices(b, dir, root);
    return parts;
}

// The add-on's license notices for the libraries it brings, generated with them into
// android/notices/notices.zig. Missing (a checkout that hasn't fetched the libraries yet), it is
// a module whose use is a compile error saying so: an Android build fails with that message,
// and the desktop and iOS builds, which never use it, build as usual.
fn addon_notices(b: *std.Build, android: std.Io.Dir, root: []const u8) std.Build.LazyPath {
    std.debug.assert(root.len > 0);
    std.debug.assert(g_android_notices == null);
    if (android.access(b.graph.io, "notices/notices.zig", .{})) |_| {
        return .{ .cwd_relative = b.fmt("{s}/notices/notices.zig", .{root}) };
    } else |_| {}
    const missing =
        \\pub const works = @compileError("the add-on's android/notices is missing: fetch its " ++
        \\    "Android libraries first, which writes the notices with them");
        \\
    ;
    return b.addWriteFiles().add("notices.zig", missing);
}

fn addon_libs(
    b: *std.Build,
    android: std.Io.Dir,
    root: []const u8,
    parts: *AndroidParts,
    rules: *std.ArrayList(std.Build.LazyPath),
) void {
    std.debug.assert(root.len > 0);
    std.debug.assert(parts.jars.len == 0 and parts.res.len == 0);
    const io = b.graph.io;
    var libs = android.openDir(io, "libs", .{ .iterate = true }) catch return;
    defer libs.close(io);
    b.dependOnDirectoryContents(.{ .cwd_relative = b.fmt("{s}/libs", .{root}) });
    var jars: std.ArrayList(std.Build.LazyPath) = .empty;
    var res: std.ArrayList(zigui_pkg.AndroidRes) = .empty;
    var it = libs.iterate();
    while (it.next(io) catch @panic("libs unreadable")) |entry| {
        if (entry.kind != .directory) continue;
        if (jars.items.len == ANDROID_LIBS_MAX) @panic("too many libs");
        addon_lib(b, libs, root, entry.name, &jars, &res, rules);
    }
    parts.jars = jars.items;
    parts.res = res.items;
}

// One library under libs/: classes.jar always, res/ and its `package` file together or not at
// all, proguard.txt when it has one. A half-present library stops the build here, naming it,
// instead of failing later in aapt2 or javac or leaving its resources out.
fn addon_lib(
    b: *std.Build,
    libs: std.Io.Dir,
    root: []const u8,
    name: []const u8,
    jars: *std.ArrayList(std.Build.LazyPath),
    res: *std.ArrayList(zigui_pkg.AndroidRes),
    rules: *std.ArrayList(std.Build.LazyPath),
) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(root.len > 0);
    const io = b.graph.io;
    const lib = b.fmt("{s}/libs/{s}", .{ root, name });
    // A file the configure step reads must exist to be tracked; the lib's entries catch one
    // appearing or going later.
    b.dependOnDirectoryContents(.{ .cwd_relative = lib });
    libs.access(io, b.fmt("{s}/classes.jar", .{name}), .{}) catch
        std.debug.panic("android lib {s}: no classes.jar", .{name});
    jars.append(b.allocator, .{ .cwd_relative = b.fmt("{s}/classes.jar", .{lib}) }) catch
        @panic("OOM");
    if (libs.access(io, b.fmt("{s}/proguard.txt", .{name}), .{})) |_| {
        const rule: std.Build.LazyPath = .{ .cwd_relative = b.fmt("{s}/proguard.txt", .{lib}) };
        rules.append(b.allocator, rule) catch @panic("OOM");
    } else |_| {}
    const has_res = if (libs.access(io, b.fmt("{s}/res", .{name}), .{})) |_| true else |_| false;
    const package_path = b.fmt("{s}/package", .{name});
    const text = libs.readFileAlloc(io, package_path, b.allocator, .limited(256)) catch |err|
        switch (err) {
            error.FileNotFound => null,
            else => std.debug.panic("android lib {s}: package unreadable: {t}", .{ name, err }),
        };
    if (has_res != (text != null))
        std.debug.panic("android lib {s}: res/ and package come together or not at all", .{name});
    const package = std.mem.trim(u8, text orelse return, &std.ascii.whitespace);
    if (!java_package(package))
        std.debug.panic("android lib {s}: \"{s}\" isn't a Java package", .{ name, package });
    b.dependOnFileContents(.{ .cwd_relative = b.fmt("{s}/package", .{lib}) });
    res.append(b.allocator, .{
        .package = package,
        .dir = .{ .cwd_relative = b.fmt("{s}/res", .{lib}) },
    }) catch @panic("OOM");
}

// Two or more dot-joined identifiers of ASCII letters, digits and underscores, none starting
// with a digit: the names aapt2 accepts for an R package.
fn java_package(name: []const u8) bool {
    std.debug.assert(name.len <= 256);
    var segments: usize = 0;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |seg| : (segments += 1) {
        if (seg.len == 0 or std.ascii.isDigit(seg[0])) return false;
        for (seg) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    std.debug.assert(segments <= name.len + 1);
    return segments >= 2;
}

fn addon_manifest_part(
    b: *std.Build,
    android: std.Io.Dir,
    root: []const u8,
    name: []const u8,
    app_id: []const u8,
) []const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(app_id.len > 0);
    const text = android.readFileAlloc(b.graph.io, name, b.allocator, .limited(64 * 1024)) catch
        return "";
    b.dependOnFileContents(.{ .cwd_relative = b.fmt("{s}/{s}", .{ root, name }) });
    const placeholder = "${applicationId}";
    return std.mem.replaceOwned(u8, b.allocator, text, placeholder, app_id) catch @panic("OOM");
}

// The APK manifest for this build's id, with zigui's share provider under this id. An add-on scans
// QR codes, so its manifest adds the camera permission and zigui's QR scanner activity, built from
// the one file so the two never drift apart. An add-on's own manifest parts go in after them.
fn android_manifest(
    b: *std.Build,
    app_id: []const u8,
    camera: bool,
    parts: AndroidParts,
) std.Build.LazyPath {
    const path = "android/AndroidManifest.xml";
    const unstamped = with_app_id(b, path, "package=\"{s}\"", app_id);
    const base = with_version(b, path, unstamped, g_mobile_version);
    const camera_uses = if (camera) CAMERA_USES else "";
    const camera_app = if (camera) CAMERA_ACTIVITY else "";
    const share = b.fmt(SHARE_PROVIDER, .{app_id});
    const perm_at = std.mem.indexOf(u8, base, "    <application") orelse
        @panic("manifest has no <application>");
    const end_at = std.mem.lastIndexOf(u8, base, "    </application>") orelse
        @panic("manifest has no </application>");
    std.debug.assert(perm_at < end_at);
    const text = std.mem.concat(b.allocator, u8, &.{
        base[0..perm_at],      camera_uses,    parts.uses,
        base[perm_at..end_at], share,          camera_app,
        parts.application,     base[end_at..],
    }) catch @panic("OOM");
    std.debug.assert(text.len > base.len);
    return b.addWriteFiles().add("AndroidManifest.xml", text);
}

const SHARE_PROVIDER =
    \\        <!-- Serves a file the app shares (the log) to the app the user picks; only that
    \\             app reads it, through the share's grant. -->
    \\        <provider
    \\            android:name="io.qoinly.zigui.ZiguiShareProvider"
    \\            android:authorities="{s}.zigui.share"
    \\            android:exported="false"
    \\            android:grantUriPermissions="true" />
    \\
;

const CAMERA_USES =
    \\    <!-- Scanning a QR code; optional, so camera-less devices install. -->
    \\    <uses-permission android:name="android.permission.CAMERA" />
    \\    <uses-feature android:name="android.hardware.camera.any" android:required="false" />
    \\
    \\
;

const CAMERA_ACTIVITY =
    \\        <!-- zigui's camera QR scanner (napi.qr); configChanges keep it open across a
    \\             turn or a fold. -->
    \\        <activity
    \\            android:name="io.qoinly.zigui.ZiguiQrScanActivity"
    \\            android:exported="false"
    \\            android:configChanges="
++ "orientation|screenSize|screenLayout|smallestScreenSize|keyboardHidden" ++
    \\"
    \\            android:theme="@android:style/Theme.Black.NoTitleBar" />
    \\
;
