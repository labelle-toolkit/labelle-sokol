const std = @import("std");
// SDL2 link + the one-line "SDL2 not found" failure (labelle-cli#471 S2).
const sdl2_link = @import("sdl2_link.zig");
// Which emsdk a wasm build uses (external EMSDK vs sokol-zig's emsdk package).
const emsdk_source = @import("emsdk_source.zig");
// C header → Zig bindings. Zig 0.17 removed `@cImport`; translate-c is the
// `translate_c` package now (Aro-based), driven from the build graph.
const Translator = @import("translate_c").Translator;
const builtin = @import("builtin");

/// `stb_c`: Zig bindings for `src/stb_shim.h` (stb_image + stb_truetype
/// declarations), wired onto `mod` as the import `stb_c`. This is what
/// `@cImport(@cInclude("stb_shim.h"))` did inside `src/gfx/texture.zig` before
/// Zig 0.17. The implementations are the `stb_*_impl.c` TUs.
///
/// `@cImport` took its include paths from the module that contained it. A
/// translate-c run does not: it gets its own, so `system_includes` repeats the
/// target's libc headers where Zig ships none (NDK sysroot on Android,
/// emscripten sysroot on wasm); empty elsewhere. `wait_for` is a step that
/// must run before the header is translated (the emsdk setup that populates
/// the emscripten sysroot).
fn addStbBindings(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    system_includes: []const std.Build.LazyPath,
    wait_for: ?*std.Build.Step,
) void {
    const t: Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "stb_c",
        .c_source_file = b.path("src/stb_shim.h"),
        .target = target,
        .optimize = optimize,
    });
    t.addIncludePath(b.path("src"));
    for (system_includes) |p| t.addSystemIncludePath(p);
    if (wait_for) |step| t.run.step.dependOn(step);
    mod.addImport("stb_c", t.mod);
}

/// True when `t` is a native desktop OS (matches the shared SDL source's
/// comptime `is_desktop`): only there are the SDL `extern`s referenced and SDL
/// must be linked. Android/iOS/tvOS/wasm are excluded — they keep their own
/// gamepad path and pull no SDL.
fn targetIsDesktop(t: std.Target) bool {
    if (t.abi == .android or t.abi == .androideabi) return false;
    if (t.cpu.arch.isWasm()) return false;
    return switch (t.os.tag) {
        .macos, .windows, .linux => true,
        else => false,
    };
}

/// macOS Homebrew SDL2 library path for a NATIVE macOS host build (Zig does
/// not search Homebrew by default). Returns null when cross-compiling or on
/// other hosts. On Windows the path is supplied out-of-band via the
/// `LABELLE_SDL2_LIB` env var (see the call site) — Zig ships no default SDL2
/// search path for the MinGW/`windows-gnu` toolchain. No include path is
/// needed on any platform (the shared gamepad source uses `extern fn`).
fn sdlLibPath(b: *std.Build, target_os: std.Target.Os.Tag, host_os: std.Target.Os.Tag) ?[]const u8 {
    if (target_os != .macos or host_os != .macos) return null;
    if (dirExists(b, "/opt/homebrew/lib")) return "/opt/homebrew/lib";
    if (dirExists(b, "/usr/local/lib")) return "/usr/local/lib";
    return null;
}

/// Desktop Linux (not Android) routes gamepad to labelle-core's kernel-native
/// udev/evdev source (core#33 scope 2): the `sdl_gamepad` module is not wired
/// and NO SDL2 is linked there. input.zig gates its `@import("sdl_gamepad")`
/// on the same predicate.
fn targetUsesCoreGamepad(t: std.Target) bool {
    if (t.abi == .android or t.abi == .androideabi) return false;
    return t.os.tag == .linux;
}

/// Host filesystem probe at configure time. Zig 0.17 caches the configure
/// result, so a probe whose answer shapes the graph has to be declared. The
/// declared form (`b.dependOnDirectoryMetadata`) fails the configure with
/// `FileSystemFailure` when the path does not exist, which is exactly the
/// case being asked about, so the probe poisons the configure cache instead:
/// build() runs again on the next `zig build`, as it did on every 0.16 build.
fn dirExists(b: *std.Build, path: []const u8) bool {
    b.graph.poisonCache();
    std.Io.Dir.accessAbsolute(b.graph.io, path, .{}) catch return false;
    return true;
}

/// `<SDK>/usr/include` for an iOS / tvOS / visionOS / watchOS target, for the
/// `stb_c` translation. Zig ships no libc headers for those (it does for
/// macOS), and the generated game hands the SDK to the COMPILER through a
/// libc file on its exe (`backend.hook.zig`), which a translate-c run in this
/// package never sees: `@cImport` used to be part of that compile and got the
/// SDK headers from it. So the SDK is looked up here, the same way (`xcrun
/// --sdk <device|simulator> --show-sdk-path`). Null for every other target,
/// and when there is no Xcode (cross-compiling from a non-Apple host), where
/// the translation then fails on `<stdio.h>` as the C compile itself would.
///
/// The selected Xcode is not in the configure cache key, hence the poison.
fn darwinSdkInclude(b: *std.Build, target: std.Build.ResolvedTarget) ?std.Build.LazyPath {
    const os = target.result.os.tag;
    if (!os.isDarwin() or os == .macos or os == .maccatalyst or os == .driverkit) return null;
    b.graph.poisonCache();
    const sdk = std.zig.system.darwin.getSdk(b.graph.arena, b.graph.io, &target.result) orelse return null;
    return b.graph.cwdRelativePath(b.pathJoin(&.{ sdk, "usr", "include" }));
}

/// An environment variable the configure logic branches on. The configure
/// cache key (Zig 0.17) holds the `-D` options and the target, NOT the
/// environment, so a cached configuration would keep answering with the
/// value from the run that produced it. There is no "depend on this
/// variable" declaration, so reading one poisons the configure cache.
fn configureEnv(b: *std.Build, key: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(key);
}

/// The filesystem `emsdk_source.resolve` probes in a real build. Only a
/// missing path answers false; any other I/O error is a configure failure,
/// never a silent fallback to installing the package emsdk.
const BuildFs = struct {
    b: *std.Build,
    pub fn exists(self: @This(), path: []const u8) bool {
        self.b.graph.poisonCache();
        std.Io.Dir.cwd().access(self.b.graph.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => std.debug.panic("emsdk: cannot probe {s}: {t}", .{ path, err }),
        };
        return true;
    }
};

/// Step names CI greps for (`--summary all`) to assert that a build with a
/// valid EMSDK never installed the emsdk package. Identical to labelle-imgui's
/// sokol bridge, which may create the same steps on the same package.
const emsdk_activate_step_name = "sokol-zig: emsdk activate latest (zig-pkg emsdk)";
const emsdk_install_step_name = "sokol-zig: emsdk install latest (zig-pkg emsdk)";

/// The emsdk setup step (by name) `step` already waits on, if any: the
/// labelle-imgui sokol bridge wires the same install/activate pair onto
/// `sokol_clib`.
fn findEmsdkActivate(step: *std.Build.Step) ?*std.Build.Step {
    for (step.dependencies.items) |dep| {
        if (std.mem.eql(u8, dep.name, emsdk_activate_step_name)) return dep;
    }
    return null;
}

/// Put `inc` on `module`'s system include path so that it is searched BEFORE
/// any sysroot of the package `dep` (sokol-zig adds its emsdk package's
/// sysroot to sokol_clib). Entries are matched by the package they belong to:
/// Zig 0.17 cannot turn a `LazyPath` into a string at configure time. The
/// package entry is left in place, not removed: labelle-imgui's sokol bridge
/// removes it itself and fails the configure when it is not there, and the
/// two may run in either order on the same `sokol_clib`. Searched first is
/// enough: the external sysroot is complete, so nothing falls through.
fn addSystemIncludeBeforePackage(module: *std.Build.Module, dep: *std.Build.Dependency, inc: std.Build.LazyPath) void {
    const graph = module.owner.graph;
    for (module.include_dirs.items, 0..) |dir, i| {
        const from_dep = switch (dir) {
            .path_system => |lp| switch (lp) {
                .dependency => |d| d.dependency.builder == dep.builder,
                else => false,
            },
            else => false,
        };
        if (from_dep) {
            module.include_dirs.insert(graph.arena, i, .{ .path_system = inc.dupe(graph) }) catch @panic("OOM");
            return;
        }
    }
    module.addSystemIncludePath(inc);
}

/// Re-export sokol's emscripten linker helpers so consumers (generated build.zig)
/// can use emLinkStep for WASM builds without a direct sokol dep.
pub const EmLinkOptions = @import("sokol").EmLinkOptions;
pub const emLinkStep = @import("sokol").emLinkStep;

/// Knobs the backend module graph is parameterised by. `register` is the only
/// one that is not a user option: the PRIMARY graph publishes its modules under
/// their public names (consumers do `dep.module("gfx")`), while the extra
/// host-target graph `test-host` builds is anonymous — a second `b.addModule`
/// under the same name would clash.
const BackendOptions = struct {
    with_imgui: bool,
    dont_link_system_libs: bool,
    gamepad_enabled: bool,
    gamepad_hidapi: bool,
    register: bool,
    /// `-Demsdk_expect` (wasm only): fail the configure unless this emsdk
    /// source was chosen.
    emsdk_expect: ?emsdk_source.Expect = null,
};

/// Everything `build()` needs back out of `addBackendGraph`.
const BackendGraph = struct {
    sokol_mod: *std.Build.Module,
    sokol_clib: *std.Build.Step.Compile,
    gfx_mod: *std.Build.Module,
    gfx_core_mod: *std.Build.Module,
    input_mod: *std.Build.Module,
    audio_mod: *std.Build.Module,
    window_mod: *std.Build.Module,
    sdl_gp_mod: ?*std.Build.Module,
};

/// `b.addModule` (published under `name`) or an anonymous `b.createModule`.
fn mkModule(
    b: *std.Build,
    register: bool,
    name: []const u8,
    options: std.Build.Module.CreateOptions,
) *std.Build.Module {
    return if (register) b.addModule(name, options) else b.createModule(options);
}

/// Whether `test-host` may REUSE the artifacts built for the requested
/// `-Dtarget` instead of building a second, host-native graph.
///
/// True only when no target was requested at all (`-Dtarget` absent, or
/// `native`): then the requested graph IS the host graph by construction.
/// Any explicit target — even one spelling the host's own triple and CPU —
/// builds the host graph afresh. That is occasionally redundant and always
/// correct, which is the right trade for a predicate whose failure mode is
/// `test-host` executing a binary the machine cannot run.
///
/// The previous version compared arch/os/abi/cpu model/cpu features and was
/// still wrong (labelle-sokol#23): it ignored `os.version_range`, so
/// `-Dtarget=aarch64-macos.15` on a macOS 14 host counted as "the host" and
/// reused a binary the OS may refuse to execute. Comparing one more field
/// would fix one more case; not comparing is what fixes the class.
fn targetIsHost(t: std.Build.ResolvedTarget) bool {
    return t.query.isNative();
}

/// Build the whole sokol backend module graph for `target`.
///
/// Factored out of `build()` so it can be instantiated TWICE: once for the
/// requested `-Dtarget` (the modules consumers import), and — when that target
/// is foreign — a second time for the HOST, so `test-host` has test artifacts
/// it can actually execute (see the `test-host` step). One source of truth, so
/// the two graphs cannot drift.
fn addBackendGraph(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    opts: BackendOptions,
) BackendGraph {
    const is_android = target.result.abi == .android or target.result.abi == .androideabi;
    const sokol_dep = if (is_android)
        b.dependency("sokol", .{
            .target = target,
            .optimize = optimize,
            .with_sokol_imgui = opts.with_imgui,
            // Android shared libraries belong on the final link, never inside
            // the sokol static archive (NDK .so members are not relocatable).
            .dont_link_system_libs = true,
        })
    else
        b.dependency("sokol", .{
            .target = target,
            .optimize = optimize,
            .with_sokol_imgui = opts.with_imgui,
            .with_sokol_imgui_no_app = true,
            .dont_link_system_libs = opts.dont_link_system_libs,
        });
    const sokol_mod = sokol_dep.module("sokol");
    const sokol_clib = sokol_dep.artifact("sokol_clib");

    // Shared windowless-SDL desktop gamepad source (core#28). One copy in
    // `backends/sdl_gamepad/`, shared with the raylib backend. On DESKTOP the
    // sokol input backend routes gamepad state/hotplug here (sokol_app has no
    // desktop gamepad pipeline at all); on Android it keeps
    // `android_gamepad_state.zig` (the existing forwarded-event path); on
    // ios/tvos it keeps the GameController bridge. labelle-core is unified onto
    // this module (it imports core under `labelle_core`) so the `GamepadEvent`
    // types match the engine's across the seam. The sub-package gates its SDL
    // `extern`s behind a comptime desktop check, so the Android/iOS/wasm sokol
    // builds reference no SDL.
    //
    // labelle-core: the sokol input backend has no core dep of its own (it
    // reaches ios state via a C ABI), so the sub-package's OWN labelle-core pin
    // is what flows through here. The generated build does not currently
    // overrideImport core onto the sokol input module, so there is no second
    // core instance to clash with on this backend.
    // Desktop gamepad source toggle (core#28 slice 5). When true (default) the
    // shared SDL desktop gamepad source is wired into `input` + SDL2 linked on
    // desktop; when false (opt-out, `.gamepad = .none`) the `sdl_gamepad`
    // import is absent, no SDL2 is linked, and input.zig's desktop gamepad
    // queries resolve to the disabled path (Android/iOS paths are unaffected).
    // The assembler forwards this via `b.dependency(..., .gamepad_enabled)`.
    // Gated so that when opted out, `labelle_sdl_gamepad` is not even resolved
    // as a dependency (the generated zon no longer declares it).
    const gamepad_enabled = opts.gamepad_enabled;
    const gamepad_hidapi = opts.gamepad_hidapi;

    // Gated on `gamepad_enabled` AND a desktop target: non-desktop sokol builds
    // (Android/iOS/wasm) never use the SDL source, so don't resolve/require it
    // there — Android keeps its JNI gamepad path, iOS its GameController path.
    // Linux desktop is additionally excluded (core#33 scope 2): it routes to
    // labelle-core's udev/evdev source instead, so SDL never enters the graph.
    const sdl_gp_mod: ?*std.Build.Module = if (gamepad_enabled and targetIsDesktop(target.result) and !targetUsesCoreGamepad(target.result)) blk: {
        const core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
        const sdl_gp_dep = b.dependency("labelle_sdl_gamepad", .{ .target = target, .optimize = optimize });
        const m = sdl_gp_dep.module("sdl_gamepad");
        m.addImport("labelle_core", core_dep.module("labelle-core"));
        break :blk m;
    } else null;

    // `build_options` carried into `input.zig` so its comptime gamepad routing
    // knows whether `sdl_gamepad` was wired. When false input.zig does not
    // `@import("sdl_gamepad")` and the desktop gamepad path is disabled.
    const input_opts = b.addOptions();
    input_opts.addOption(bool, "gamepad_enabled", gamepad_enabled);
    input_opts.addOption(bool, "gamepad_hidapi", gamepad_hidapi);

    // ── Gfx backend module ──────────────────────────────────────────
    const gfx_mod = mkModule(b, opts.register, "gfx", .{
        .root_source_file = b.path("src/gfx.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gfx_mod.addImport("sokol", sokol_mod);
    gfx_mod.addIncludePath(b.path("src"));

    // labelle-core: the material seam (labelle-gfx#305, src/gfx/material.zig)
    // uses the contract's `MaterialEffect` / `MaterialUniforms` / `Material`
    // value types — exactly as the bgfx backend does — so the gfx module now
    // carries a core import. Shared with input/window below.
    const gfx_core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
    const gfx_core_mod = gfx_core_dep.module("labelle-core");
    gfx_mod.addImport("labelle-core", gfx_core_mod);

    // When cross-compiling to wasm32-emscripten the C compile of
    // `stb_image_impl.c` cannot find `<stdlib.h>` / `<stdio.h>`
    // because Zig does not ship libc headers for `wasm32-emscripten`
    // — they live in emscripten's sysroot. Plumb that sysroot include
    // path into the gfx module BEFORE adding the C sources so the
    // build graph has it attached when the consuming Compile step
    // collects translation units. Gated on `.emscripten` so the
    // desktop / mobile builds remain untouched (labelle-cli#197,
    // labelle-assembler#141).
    //
    // Note: this MUST run before `addCSourceFile` below. In testing,
    // setting it after the addCSourceFile calls caused emcc to bail
    // with `'stdio.h' file not found`.
    //
    // Which emscripten (same rule as labelle-imgui's sokol bridge and
    // labelle-bgfx, see emsdk_source.zig):
    //
    // - A valid `EMSDK` wins: it has `upstream/emscripten/emcc` + `.emscripten`
    //   (labelle-web 0.3's provider exports EMSDK, EM_CONFIG and PATH in that
    //   shape). gfx's C, the `stb_c` translation and sokol_clib take the
    //   sysroot from it (under `EM_CACHE` when set; a cold one is filled at
    //   configure time) and no install/activate step is created, so sokol-zig's
    //   emsdk package is fetched (it is not a lazy dependency) but never
    //   installed.
    // - Otherwise sokol-zig's OWN emsdk package is used, the one sokol_clib is
    //   already compiled against, so this backend pins no emsdk of its own.
    //   sokol-zig (Zig 0.17 line) no longer installs that package on the first
    //   wasm build: it only offers `emSdkInstallStep` / `zig build
    //   install-emsdk`. So that a cold checkout still builds, the step is wired
    //   in front of sokol_clib (which every consumer links, so it also precedes
    //   the gfx C compile; the `stb_c` translation waits on sokol_clib)
    //   whenever the package is not activated yet (no `.emscripten`), which is
    //   what sokol-zig itself did before. An activated package is left alone.
    //
    // `-Demsdk_expect=external|package` fails the configure unless that source
    // was chosen, so CI can assert which path ran.
    var stb_system_includes: []const std.Build.LazyPath = &.{};
    var stb_wait_for: ?*std.Build.Step = null;
    if (target.result.os.tag == .emscripten) {
        // EMSDK / EM_CACHE, the emsdk layout probes and `ensureSysroot` (which
        // runs embuilder) all happen at configure time (see `configureEnv`).
        const source = emsdk_source.resolve(b.allocator, configureEnv(b, "EMSDK"), .{
            .emcc_name = emsdk_source.emccName(builtin.target.os.tag),
            .em_cache = configureEnv(b, "EM_CACHE"),
        }, BuildFs{ .b = b });
        if (emsdk_source.mismatch(source, opts.emsdk_expect)) |msg| std.debug.panic("emsdk: {s}", .{msg});

        const sokol_emsdk = sokol_dep.builder.dependency("emsdk", .{});
        const sysroot_inc: std.Build.LazyPath = switch (source) {
            .external => |ext| inc: {
                emsdk_source.ensureSysroot(b, ext);
                const inc = b.graph.cwdRelativePath(ext.sysroot);
                // sokol-zig put ITS package's sysroot on sokol_clib. If that
                // package was activated by an earlier build its headers would
                // be found first and mix two SDKs, so ours goes in front.
                addSystemIncludeBeforePackage(sokol_clib.root_module, sokol_emsdk, inc);
                break :inc inc;
            },
            .package => inc: {
                const activated = !std.meta.isError(sokol_emsdk.builder.root.access(b.graph.io, ".emscripten", .{}));
                if (!activated) {
                    // ONE install/activate pair per build graph: two unordered
                    // `emsdk install` runs would work in the same package
                    // directory at once. labelle-imgui's sokol bridge wires the
                    // same pair onto this very `sokol_clib` (and does not look
                    // for an existing one), so:
                    //   - bridge resolved before us: its step is already there;
                    //   - `with_imgui` and no step yet: the bridge comes later
                    //     (`with_imgui` is only ever set together with it, and
                    //     sokol_imgui.c does not compile without its cimgui.h),
                    //     so the step is left to it;
                    //   - no imgui: the step is created here.
                    if (findEmsdkActivate(&sokol_clib.step) == null and !opts.with_imgui) {
                        const step = @import("sokol").emSdkInstallStep(b, sokol_emsdk, .{});
                        step.name = emsdk_activate_step_name;
                        for (step.dependencies.items) |install| install.name = emsdk_install_step_name;
                        sokol_clib.step.dependOn(step);
                    }
                    // Whoever wires it, `sokol_clib` waits on the activation,
                    // so the header translation waits on `sokol_clib`.
                    stb_wait_for = &sokol_clib.step;
                }
                break :inc sokol_emsdk.path("upstream/emscripten/cache/sysroot/include");
            },
        };
        gfx_mod.addSystemIncludePath(sysroot_inc);
        stb_system_includes = b.graph.arena.dupe(std.Build.LazyPath, &.{sysroot_inc}) catch @panic("OOM");
    }

    // `stb_c` for gfx/texture.zig: stb_shim.h translated to Zig. On Android
    // the translation needs the NDK sysroot for Bionic's headers, on wasm the
    // emscripten sysroot resolved above.
    if (is_android) {
        // `resolveNdk` reads ANDROID_NDK_HOME / ANDROID_HOME and probes the NDK
        // on disk. Neither is part of Zig 0.17's configure cache key, so an
        // Android configure is never cached (see `configureEnv`).
        b.graph.poisonCache();
        const n = @import("labelle_android").resolveNdk(b, target, .{});
        stb_system_includes = b.graph.arena.dupe(std.Build.LazyPath, &.{
            b.graph.cwdRelativePath(n.inc_common),
            b.graph.cwdRelativePath(n.inc_arch),
        }) catch @panic("OOM");
    }
    if (darwinSdkInclude(b, target)) |inc| {
        stb_system_includes = b.graph.arena.dupe(std.Build.LazyPath, &.{inc}) catch @panic("OOM");
    }
    addStbBindings(b, gfx_mod, target, optimize, stb_system_includes, stb_wait_for);

    gfx_mod.addCSourceFile(.{ .file = b.path("src/stb_image_impl.c"), .flags = &.{} });
    // Phase 4 font baker (labelle-engine#448). stb_truetype lives next
    // to stb_image and is compiled in the same way — single-header C
    // lib, separate `_impl.c` translation unit defining the
    // implementation macro.
    gfx_mod.addCSourceFile(.{ .file = b.path("src/stb_truetype_impl.c"), .flags = &.{} });

    // ── Input backend module ────────────────────────────────────────
    const input_mod = mkModule(b, opts.register, "input", .{
        .root_source_file = b.path("src/input.zig"),
        .target = target,
        .optimize = optimize,
    });
    input_mod.addImport("sokol", sokol_mod);
    input_mod.addImport("build_options", input_opts.createModule());
    if (sdl_gp_mod) |m| input_mod.addImport("sdl_gamepad", m);

    // Linux desktop core route (core#33 scope 2): input.zig reaches the
    // kernel-native udev/evdev source through a DIRECT labelle-core import
    // (the sokol input backend historically had no core dep of its own — it
    // only existed transitively through sdl_gamepad). The generated build
    // unifies the app's core onto this import (guarded overrideImport in the
    // backend_sokol template section) so event/state types match the engine's.
    if (gamepad_enabled and targetUsesCoreGamepad(target.result)) {
        const core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
        input_mod.addImport("labelle-core", core_dep.module("labelle-core"));
    } else if (is_android) {
        // Android seam adapter (labelle-core#310, Stage 3): `src/android.zig`
        // builds the `core.AndroidBackendContext` literal the generated
        // sokol-Android main registers with core, so it imports `labelle-core`
        // for the `AndroidBackendContext` type. The generated build unifies the
        // app's core onto this import (guarded overrideImport in the
        // backend_sokol template section) so the registered vtable's type
        // matches the engine's `engine.core.AndroidBackendContext`. (Mutually
        // exclusive with the Linux-desktop core route above — Android is never
        // a desktop target.)
        const core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
        input_mod.addImport("labelle-core", core_dep.module("labelle-core"));
    } else if (target.result.os.tag == .ios or target.result.os.tag == .tvos) {
        // iOS/tvOS GameController bridge: input.zig calls the `labelle_gc_*`
        // C ABI that labelle-core's `gamepad_source/ios.zig` exports. Those
        // exports exist only if that file is analyzed, which nothing else
        // guarantees (e.g. `.gamepad = .none`), so input.zig references it
        // through this import (labelle-cli#471 I0). The generated build
        // unifies the app's core onto it, so there is one bridge and one set
        // of exports.
        const core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
        input_mod.addImport("labelle-core", core_dep.module("labelle-core"));
    }

    // Link SDL2 for the shared desktop gamepad source — DESKTOP targets ONLY,
    // and only when the gamepad source is wired (`gamepad_enabled`). Android
    // keeps `android_gamepad_state.zig` (no SDL); iOS/tvOS keep the
    // GameController bridge; wasm has no gamepad. The shared source gates its
    // SDL `extern`s behind a comptime desktop check, so those builds reference
    // no SDL and must not link it. When opted out NO SDL is linked anywhere.
    // No `@cImport`/include path needed (the source uses `extern fn`); on macOS
    // the Homebrew lib path is added.
    if (gamepad_enabled and targetIsDesktop(target.result) and !targetUsesCoreGamepad(target.result)) {
        input_mod.link_libc = true;
        if (sdlLibPath(b, target.result.os.tag, builtin.target.os.tag)) |p| {
            input_mod.addLibraryPath(b.graph.cwdRelativePath(p));
        }
        // Windows: Zig has no default SDL2 search path for the MinGW
        // (`windows-gnu`) toolchain, so honor `LABELLE_SDL2_LIB` — the dir
        // holding the import lib (`libSDL2.dll.a`) from the SDL2 MinGW devel
        // package. `SDL2.dll` must be on PATH (or beside the exe) at runtime.
        // When SDL2 is missing there, the build fails with one line
        // (`sdl2_link.missing_message`) instead of a linker error (cli#471 S2).
        sdl2_link.link(b, input_mod, .{ .honor_env = sdl2HonorEnv(target) });
    } else if (gamepad_enabled and targetUsesCoreGamepad(target.result)) {
        // Linux core route: no SDL, but core's udev source dlopens libudev at
        // runtime via std.DynLib, which needs real dlopen — link libc.
        input_mod.link_libc = true;
    }

    // Android gamepad source (#310 Stage 4): the per-device STATE machine
    // (`android_gamepad_state.zig`) and the InputManager JNI DETECTION glue
    // (`android_gamepad_jni.c`) now live in the shared `../android_gamepad`
    // sub-package, consumed by BOTH the sokol and bgfx Android backends.
    //
    // `input.zig` imports the state module under `android_gamepad` (mapping +
    // quirk table + per-device button/axis state). The JNI glue calls into
    // Android's InputManager to detect controller hotplug/identity;
    // labelle-core's `gamepad_source/android.zig` declares the
    // `extern fn labelle_android_gamepad_init/_shutdown` entry points it
    // defines, and the `export fn labelle_android_on_device_*` callbacks it
    // invokes. The C TU is wrapped in `#ifdef __ANDROID__`, so it emits an
    // empty object on every other target. We pull its source via
    // `dep.path(...)` (cross-package `b.path("..")` is rejected by Zig 0.16)
    // and compile it into THIS module, where the Android NDK sysroot/libc is
    // already wired. Gated on Android so desktop/wasm builds stay linker-free.
    const android_gp_dep = b.dependency("labelle_android_gamepad", .{ .target = target, .optimize = optimize });
    input_mod.addImport("android_gamepad", android_gp_dep.module("android_gamepad"));
    if (is_android) {
        input_mod.link_libc = true;
        input_mod.addCSourceFile(.{
            .file = android_gp_dep.path("src/android_gamepad_jni.c"),
            .flags = &.{},
        });
        // The shared package compiles its own JNI C against its NDK sysroot.
        // Keep the gamepad bridge above independent; only the duplicated
        // launch-intent/debuggable services move here (#27).
        const android_dep = b.dependency("labelle_android", .{ .target = target, .optimize = optimize });
        input_mod.addImport("labelle_android", android_dep.module("labelle_android"));
    }

    // ── Audio backend module ────────────────────────────────────────
    const audio_mod = mkModule(b, opts.register, "audio", .{
        .root_source_file = b.path("src/audio.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    audio_mod.addImport("sokol", sokol_mod);
    if (is_android) {
        const android_dep = b.dependency("labelle_android", .{ .target = target, .optimize = optimize });
        audio_mod.addImport("labelle_android", android_dep.module("labelle_android"));
    }
    audio_mod.addIncludePath(b.path("src"));

    // Shared audio engine (Phase 2 of the pluggable-backends RFC). The WAV
    // decode + PCM mixer + slot management this backend used to reimplement now
    // live in `labelle-audio`; `src/audio.zig` instantiates
    // `labelle_audio.Mixer(SokolSink)`, where `SokolSink` (src/audio/sink.zig)
    // is the sokol_audio device adapted to the shared **f32** `DeviceSink`
    // contract (sokol_audio's stream callback is f32, so the mixer renders
    // straight into it — v0.3.0's f32 path). The generated app build must also
    // wire this dep onto the `audio` module (mirrors bgfx — see report).
    const labelle_audio_dep = b.dependency("labelle_audio", .{ .target = target, .optimize = optimize });
    audio_mod.addImport("labelle-audio", labelle_audio_dep.module("labelle-audio"));

    // Shared OGG/WAV CPU decoder (issue #391). The `decodeAudio` surface the
    // assembler's `writeAudioBackendWiring` calls used to be a hand-rolled
    // dr_wav + stb_vorbis copy living in `src/audio/decode.zig` (+ the four C
    // files below). It now forwards to the shared `labelle-audio-decode` module
    // from the SAME package (pure-Zig WAV via `wav.decode` + OGG via
    // stb_vorbis, which the decode module carries internally).
    //
    // The mixer (`labelle-audio`) AND this decoder (`labelle-audio-decode`)
    // coexist in ONE Compile here — the sokol-specific need (mixer + OGG). That
    // is exactly what v0.4.0 could NOT build ("file exists in modules
    // 'labelle-audio' and 'labelle-audio-decode'"): it packaged wav.zig into
    // both module roots by path. v0.4.1 fixes it — decode reaches wav by NAME
    // through the base module, so every shared file is rooted in exactly one
    // module. The decode module declares `link_libc` (for stb_vorbis); it
    // propagates onto the audio module.
    audio_mod.addImport("labelle-audio-decode", labelle_audio_dep.module("labelle-audio-decode"));

    // ── Window backend module ───────────────────────────────────────
    // `link_libc = true` is required because `screenshot/bmp.zig` writes
    // the BMP file via libc `fopen` / `fwrite` / `fclose` — Zig 0.16
    // dropped the allocator-free `std.fs.cwd()` helper and threading an
    // `Io` through `takeScreenshot` (which is invoked from a deep
    // callback) wasn't worth it for a 60-line writer. See bmp.zig's
    // header comment and the matching libc shims in gfx/texture.zig and
    // audio/legacy.zig (PR #218).
    const window_mod = mkModule(b, opts.register, "window", .{
        .root_source_file = b.path("src/window.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    window_mod.addImport("sokol", sokol_mod);
    // The window frame host drives the gfx material seam's per-frame lifecycle
    // (labelle-gfx#305), so it imports the SAME gfx module instance the game
    // imports — module-level material-queue state is shared.
    window_mod.addImport("gfx", gfx_mod);
    if (is_android) {
        // Standalone cross-checks need the same shared NDK paths as game builds.
        for ([_]*std.Build.Module{ sokol_clib.root_module, sokol_mod, gfx_mod, gfx_core_mod, input_mod, audio_mod, window_mod }) |mod| {
            _ = @import("labelle_android").addAndroidSysroot(b, mod, target);
        }
    }

    return .{
        .sokol_mod = sokol_mod,
        .sokol_clib = sokol_clib,
        .gfx_mod = gfx_mod,
        .gfx_core_mod = gfx_core_mod,
        .input_mod = input_mod,
        .audio_mod = audio_mod,
        .window_mod = window_mod,
        .sdl_gp_mod = sdl_gp_mod,
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Forward dont_link_system_libs for iOS builds — we link frameworks manually.
    const dont_link_system_libs = b.option(bool, "dont_link_system_libs", "Don't link system libraries (for iOS cross-compilation)") orelse false;

    // Opt-in `with_sokol_imgui` switch — only the imgui-plugin path
    // needs sokol_imgui.c compiled. Forcing it on for every project
    // breaks no-gui builds because sokol_imgui.c `#include`s
    // `cimgui.h`, which only the imgui bridge provides on the include
    // path. WASM-without-imgui was the canonical regression
    // (`sokol_imgui.c:8:10: error: 'cimgui.h' file not found`); session
    // smoke testing surfaced it.
    //
    // IMPORTANT: when `with_imgui=true`, the option set passed here
    // MUST match `labelle-imgui/bridges/sokol/build.zig` exactly. Zig
    // keys each `b.dependency("sokol", .{...})` resolution by the
    // option set, so mismatched options produce *two* separately
    // compiled `sokol_clib` artifacts in the same binary — and
    // therefore two copies of the `_sg` static state. Symptom: sgl
    // draws land in the IOSurface pass but simgui draws don't
    // (different state machines). Symmetric option list = one
    // artifact = one `_sg` (labelle-assembler#140). The assembler's
    // generated build.zig flips `with_imgui` on only when the project
    // has the imgui plugin in its gui config.
    //
    // `with_sokol_imgui_no_app` stays unconditional on every target
    // EXCEPT Android because sokol-zig gates its cflag on the outer
    // `with_sokol_imgui` already — it's a harmless no-op when imgui is
    // off, and keeps the option set identical to the bridge's when
    // imgui is on. Android is the exception: the device runs sokol_app
    // natively (no headless preview), and the freshly-fetched sokol-zig
    // hasn't been patched with the option, so passing it trips
    // `error: invalid option: -Dwith_sokol_imgui_no_app`. The matching
    // skip in `labelle-imgui/bridges/sokol/build.zig` keeps the option
    // sets symmetric on Android too (still one `sokol_clib` artifact,
    // one `_sg`). See labelle-assembler#146.
    const with_imgui = b.option(bool, "with_imgui", "Build sokol with sokol_imgui (must match imgui bridge if used)") orelse false;

    // Desktop gamepad source toggle (core#28 slice 5) — see the full rationale
    // at its use site in `addBackendGraph`. Declared here because `b.option` may
    // only be called once per option, and the graph is built up to twice.
    const gamepad_enabled = b.option(bool, "gamepad_enabled", "Wire the shared SDL desktop gamepad source + link SDL2 (default true; false = opt out, no SDL)") orelse true;
    const gamepad_hidapi = b.option(bool, "gamepad_hidapi", "Opt the SDL gamepad source into HIDAPI raw-HID decode (Switch/8BitDo); default false — HIDAPI per-connect init stalls the render thread for seconds on some platforms") orelse false;

    // Which emsdk a wasm build must use, asserted at configure time (see the
    // emscripten block in `addBackendGraph`). Only declared for a wasm target.
    const emsdk_expect: ?emsdk_source.Expect = if (target.result.os.tag == .emscripten) b.option(
        emsdk_source.Expect,
        "emsdk_expect",
        "Fail unless the wasm build uses this emsdk source (external = a valid EMSDK, package = sokol-zig's emsdk package)",
    ) else null;

    const backend_opts: BackendOptions = .{
        .emsdk_expect = emsdk_expect,
        .with_imgui = with_imgui,
        .dont_link_system_libs = dont_link_system_libs,
        .gamepad_enabled = gamepad_enabled,
        .gamepad_hidapi = gamepad_hidapi,
        .register = true,
    };

    // The PRIMARY graph: built for the requested `-Dtarget`, modules published
    // under their public names for consumers.
    const backend = addBackendGraph(b, target, optimize, backend_opts);
    const sokol_mod = backend.sokol_mod;
    const sokol_clib = backend.sokol_clib;
    const gfx_mod = backend.gfx_mod;
    const gfx_core_mod = backend.gfx_core_mod;
    const input_mod = backend.input_mod;
    const audio_mod = backend.audio_mod;
    const window_mod = backend.window_mod;
    const sdl_gp_mod = backend.sdl_gp_mod;

    // ── Re-export the native artifact so consumers can link it ──────
    b.installArtifact(sokol_clib);

    // ── Unit tests ──────────────────────────────────────────────────
    const test_step = b.step("test", "Run sokol backend unit tests (compiles AND executes them; runs are skipped for a foreign -Dtarget)");

    // The audio slot/mixer/decode state-transition tests that used to live in
    // `src/audio_slots.zig` (the #10 unloaded-slot leak lock, #110/#111 slot
    // recycling) moved into the shared `labelle-audio` package along with the
    // mixer + slot management itself (Phase 2 fan-out). They run under
    // `labelle-audio`'s own `zig build test`; the sokol adapter's thin
    // forwarding + the kept OGG/WAV decoder are exercised by `audio_compile_check`
    // / `test-host` below.
    const host_target = b.resolveTargetQuery(.{});
    // Build-hook graph rewriting is pure and runs on the host even when the
    // backend compile checks target Android.
    const hook_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("backend.hook.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(hook_tests).step);

    // Run the ASTC container-parsing tests (#341). `gfx/astc.zig` is pure byte
    // parsing with no sokol dependency, so it EXECUTES on the host (magic
    // detection, block/image dims, ceil-to-block payload sizing, truncation).
    // It's a verbatim copy of the bgfx backend's parser, so this keeps the
    // container handling consistent across backends.
    const astc_run = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gfx/astc.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(astc_run).step);

    // audio.zig's tests (decodeAudio dispatching on file_type, Sound layout
    // invariants, the OGG/WAV decoder) via a test binary off audio_mod. This
    // pulls in the full sokol module graph so it only builds when the host has
    // sokol's system libs installed (libasound, libGL, libX11, libXi,
    // libXcursor on Linux).
    const audio_compile_check = b.addTest(.{ .root_module = audio_mod });

    // gfx.zig's tests — same trick as `audio_compile_check`. Covers the Phase 4
    // font surface (`FontAtlas`, `decodeFont`, `uploadFontAtlas`,
    // `unloadFontAtlas`) plus the material seam (`gfx/material.zig`) and the
    // render-target/post-fx seam, all reached through gfx.zig's `test {}` block
    // (the lazy `if (has_*) ...` re-exports alone do NOT make Zig analyze those
    // files — see #20).
    const gfx_compile_check = b.addTest(.{ .root_module = gfx_mod });

    // input.zig's tests — pulls in sokol_app + (on Android) the JNI
    // gamepad-detection C glue. Regression lock for labelle-assembler#248:
    // verifies the back-key policy, and on the Android target that
    // `android_gamepad_jni.c` links into the input module graph.
    const input_compile_check = b.addTest(.{ .root_module = input_mod });

    // The three checks above declare real assertions, so `test` RUNS them
    // (#21: it used to depend only on the compile steps, which build the test
    // binary without ever executing a single assertion — a failing test exited
    // 0). `skip_foreign_checks` keeps the cross-compile flow working: for a
    // target the host cannot execute (e.g. `-Dtarget=aarch64-linux-android`)
    // the run is skipped and the compile-check alone stands, exactly as before.
    const test_runs = [_]*std.Build.Step.Compile{
        audio_compile_check,
        gfx_compile_check,
        input_compile_check,
    };
    for (test_runs) |check| {
        if (target.result.abi == .android or target.result.abi == .androideabi) {
            const n = @import("labelle_android").resolveNdk(b, target, .{});
            const body = @import("backend.hook.zig").libcTxt(b.allocator, n.inc_common, n.inc_arch, n.lib_path) catch @panic("OOM");
            check.setLibCFile(b.addWriteFiles().add("android-libc.txt", body));
            for ([_][]const u8{ "GLESv3", "EGL", "android", "log" }) |lib| check.root_module.linkSystemLibrary(lib, .{});
        }

        const run = b.addRunArtifact(check);
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    }

    // ── Cross-compile SDL-gating object (core#28) ───────────────────────
    // Emits ONLY the gamepad-routing surface as an object for the requested
    // target, via a standalone module that imports sdl_gamepad but NOT sokol
    // (so it does not drag in sokol_clib, whose C compile needs the Android
    // NDK sysroot). On a non-desktop target the shared source's `is_desktop`
    // is false, so the object must contain NO undefined `SDL_*` symbols —
    // proving the Android sokol path pulls no SDL. Verify with:
    //   zig build gating-obj -Dtarget=aarch64-linux-android
    //   nm -u zig-out/bin/sdl_gamepad_gating.o | grep -E 'SDL_[A-Z]'  # empty
    // Only meaningful when the gamepad source is wired; on opt-out there is no
    // `sdl_gamepad` module to probe, so the step is omitted.
    if (sdl_gp_mod) |m| {
        const gating_obj = b.addObject(.{
            .name = "sdl_gamepad_gating",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/gamepad_gating_probe.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "sdl_gamepad", .module = m },
                },
            }),
        });
        const gating_step = b.step("gating-obj", "Emit the gamepad surface as an object (no sokol_clib) for cross-compile SDL symbol gating");
        gating_step.dependOn(&b.addInstallBinFile(gating_obj.getEmittedBin(), "sdl_gamepad_gating.o").step);
    }

    // Android gamepad STATE (labelle-assembler#250) — the mapping table, quirk
    // routing, and per-device state machine — now live in the shared
    // `../android_gamepad` sub-package (#310 Stage 4). Its pure-Zig unit tests
    // run under `cd backends/android_gamepad && zig build test`, so they are no
    // longer duplicated here; `input_compile_check` above still pulls the state
    // module (imported as `android_gamepad`) into the sokol input graph.

    // Compile-check window.zig — pulls in sokol + the per-backend
    // screenshot readback helpers (`screenshot/metal.zig`, `gl.zig`,
    // `d3d11.zig`, `bmp.zig`). Regression lock for the screenshot
    // implementation (labelle-assembler#213); without this the four
    // helper files were unreached by any test target.
    //
    // COMPILE-ONLY BY DESIGN: window.zig and the screenshot helpers declare no
    // tests — this target exists purely so the files are type-checked and the
    // per-backend readback helpers stay reachable. There is nothing to execute,
    // so no run artifact is wired (#21).
    const window_compile_check = b.addTest(.{ .root_module = window_mod });
    test_step.dependOn(&window_compile_check.step);

    // SDL2 resolution + the one-line missing-SDL2 message (cli#471 S2);
    // `sdl2-link-check` drives the real wiring (CI can force the missing case).
    const sdl2_link_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("sdl2_link.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(sdl2_link_tests).step);
    sdl2_link.addCheckStep(b, target, sdl_gp_mod != null, .{ .honor_env = sdl2HonorEnv(target) });

    // ── `test-host` ──────────────────────────────────────────────────
    //
    // Historical alias, kept so existing invocations and docs keep working.
    // It used to be the ONLY step that executed assertions; since #21 `test`
    // runs them too, so this is now the same set — but forced to the HOST and
    // with no foreign skip: asking for `test-host` explicitly means "actually
    // run them here".
    //
    // "Forced to the host" has to be literal. `audio_compile_check` and friends
    // are built off the modules for the REQUESTED `-Dtarget`, so reusing them
    // under `-Dtarget=aarch64-linux-android` had `test-host` trying to execute
    // Android binaries on the build machine. When the requested target is not
    // the host we therefore build a SECOND, host-target backend graph and test
    // off that — same `addBackendGraph` source of truth, just a different
    // target, and completely independent of the `test` step's
    // `skip_foreign_checks` degradation. When the requested target IS the host
    // (the overwhelmingly common case, including plain `zig build test-host`)
    // the existing artifacts are reused, so nothing is compiled twice.
    const host_checks: [3]*std.Build.Step.Compile = if (targetIsHost(target))
        .{ audio_compile_check, gfx_compile_check, input_compile_check }
    else host_blk: {
        var host_opts = backend_opts;
        host_opts.register = false; // anonymous copies: the names are taken
        // `dont_link_system_libs` is a MOBILE-only escape hatch (iOS links its
        // frameworks by hand). The host graph is a desktop build that genuinely
        // needs sokol's system libs, so carrying the flag over from, say,
        // `-Dtarget=aarch64-linux-android -Ddont_link_system_libs=true` would
        // leave the host test artifacts unlinkable. The requested-target graph
        // keeps the caller's value; only this host copy resets it.
        host_opts.dont_link_system_libs = false;
        const host_backend = addBackendGraph(b, host_target, optimize, host_opts);
        break :host_blk .{
            b.addTest(.{ .root_module = host_backend.audio_mod }),
            b.addTest(.{ .root_module = host_backend.gfx_mod }),
            b.addTest(.{ .root_module = host_backend.input_mod }),
        };
    };

    const test_host_step = b.step(
        "test-host",
        "Run the sokol backend unit tests natively (needs sokol's system libs). Same set as `test`, always built for the host.",
    );
    for (host_checks) |check| test_host_step.dependOn(&b.addRunArtifact(check).step);
    // `astc_run` is already host-targeted by construction.
    test_host_step.dependOn(&b.addRunArtifact(astc_run).step);

    // ── Material golden harness (labelle-gfx#305, Phase 3 — full set) ────────
    // `zig build material-golden`       — render the FIXED 10-column scene
    //     (flash, palette_swap, dissolve, outline + the atlas/tint/threshold
    //     boundary cases, mirroring the bgfx golden) surfaceless-headless and
    //     DIFF it against the committed golden BMP.
    // `zig build material-golden-bless` — regenerate + overwrite the golden.
    //
    // macOS-only: the headless path is raw-Metal (`window.beginHeadless` →
    // `MTLCreateSystemDefaultDevice`), which only links/resolves on Darwin. On a
    // non-macOS host the step is simply absent. The exe links `sokol_clib` (which
    // carries the Metal/QuartzCore framework links) + the gfx/window modules.
    if (target.result.os.tag == .macos) {
        // ── labelle-gfx (TEST/GOLDEN-ONLY) — the real backend-agnostic gfx
        // library, pulled in ONLY to drive its `PostFxDriver` over THIS sokol
        // backend in the post-fx INTEGRATION golden. gfx deps `labelle-core`,
        // sokol deps `labelle-core`, and labelle-gfx is BACKEND-AGNOSTIC (deps
        // core, NOT sokol), so there is no cycle. We MUST override labelle-gfx's
        // own `labelle-core` onto the sokol backend's core module (`gfx_core_mod`,
        // v1.32.0) so the diamond unifies at the SOURCE level — otherwise
        // `PostPass`/`RenderTargetId` from gfx's core instance would not type-check
        // against the sokol backend's core instance and `PostFxDriver(gfx)`
        // wouldn't compile (the same core-unify seam the material seam added).
        // Lazy → only fetched when this macOS golden target is actually built.
        const gfx_lib_mod: ?*std.Build.Module = if (b.dependencyLazy("labelle_gfx", .{ .target = target, .optimize = optimize })) |dep| blk: {
            const m = dep.module("labelle-gfx");
            m.addImport("labelle-core", gfx_core_mod); // unify the core diamond onto sokol's pin
            // labelle-gfx's sub-packages that import core by name must follow,
            // or the compile holds two `labelle-core` modules. With two
            // different core releases that only costs a second copy; when both
            // resolve to the same source tree (`zig build --fork=<core
            // checkout>`, which replaces every core version in the graph) Zig
            // rejects it: "file exists in modules 'labelle_core' and
            // 'labelle-core'". Same as labelle-bgfx.
            for (m.import_table.values()) |sub| {
                if (sub.import_table.contains("labelle-core")) sub.addImport("labelle-core", gfx_core_mod);
            }
            break :blk m;
        } else |_| null;

        const Golden = struct {
            fn make(
                bb: *std.Build,
                t: std.Build.ResolvedTarget,
                o: std.lang.Optimize,
                smod: *std.Build.Module,
                gmod: *std.Build.Module,
                wmod: *std.Build.Module,
                gfx_lib_m: ?*std.Build.Module, // non-null only for the integration golden
                clib: *std.Build.Step.Compile,
                name: []const u8,
                src: []const u8,
                bless: bool,
            ) *std.Build.Step.Run {
                const opts = bb.addOptions();
                opts.addOption(bool, "bless", bless);
                const exe = bb.addExecutable(.{
                    .name = bb.fmt("{s}{s}", .{ name, if (bless) "_bless" else "" }),
                    .root_module = bb.createModule(.{
                        .root_source_file = bb.path(src),
                        .target = t,
                        .optimize = o,
                        .link_libc = true,
                    }),
                });
                exe.root_module.addImport("sokol", smod);
                exe.root_module.addImport("gfx", gmod);
                exe.root_module.addImport("window", wmod);
                if (gfx_lib_m) |glm| exe.root_module.addImport("labelle-gfx", glm);
                exe.root_module.addImport("golden_options", opts.createModule());
                exe.root_module.linkLibrary(clib);
                const run = bb.addRunArtifact(exe);
                // Render/diff writes into the checkout — run from the project root.
                run.setCwd(bb.path("."));
                return run;
            }
        };

        const golden_check = Golden.make(b, target, optimize, sokol_mod, gfx_mod, window_mod, null, sokol_clib, "material_golden", "src/material_golden.zig", false);
        const golden_step = b.step("material-golden", "Diff the full material-effect scene (flash/palette_swap/dissolve/outline) against the committed golden (#305)");
        golden_step.dependOn(&golden_check.step);

        const golden_bless = Golden.make(b, target, optimize, sokol_mod, gfx_mod, window_mod, null, sokol_clib, "material_golden", "src/material_golden.zig", true);
        const golden_bless_step = b.step("material-golden-bless", "Regenerate the material golden BMP (#305)");
        golden_bless_step.dependOn(&golden_bless.step);

        // ── Post-fx golden (bloom→crt, DIRECT applyPostPass) — pins the shaders ──
        const pfx_check = Golden.make(b, target, optimize, sokol_mod, gfx_mod, window_mod, null, sokol_clib, "post_fx_golden", "src/post_fx_golden.zig", false);
        const pfx_step = b.step("post-fx-golden", "Diff the bloom+crt post-fx stack against the committed golden (#305)");
        pfx_step.dependOn(&pfx_check.step);

        const pfx_bless = Golden.make(b, target, optimize, sokol_mod, gfx_mod, window_mod, null, sokol_clib, "post_fx_golden", "src/post_fx_golden.zig", true);
        const pfx_bless_step = b.step("post-fx-golden-bless", "Regenerate the post-fx golden BMP (#305)");
        pfx_bless_step.dependOn(&pfx_bless.step);

        // ── Post-fx INTEGRATION golden (drives the REAL gfx PostFxDriver) ────────
        // The integration proof: exercises the driver's begin/applyPostPass/resolve
        // ping-pong through sokol's DEFERRED plan (executed at flushScene). Diffed
        // against the reference golden `post_fx_golden` blesses. Needs labelle-gfx.
        if (gfx_lib_mod) |gfx_lib_m| {
            const int_check = Golden.make(b, target, optimize, sokol_mod, gfx_mod, window_mod, gfx_lib_m, sokol_clib, "post_fx_integration_golden", "src/post_fx_integration_golden.zig", false);
            const int_step = b.step("post-fx-integration-golden", "Drive the REAL gfx PostFxDriver over sokol (bloom→crt) and diff against the reference golden (#305)");
            int_step.dependOn(&int_check.step);

            const int_bless = Golden.make(b, target, optimize, sokol_mod, gfx_mod, window_mod, gfx_lib_m, sokol_clib, "post_fx_integration_golden", "src/post_fx_integration_golden.zig", true);
            const int_bless_step = b.step("post-fx-integration-golden-bless", "Regenerate the integration golden BMP (#305)");
            int_bless_step.dependOn(&int_bless.step);
        }
    }
}

/// sokol honours `LABELLE_SDL2_LIB` only for a Windows target built on a
/// Windows host (its rule before cli#471 S2, kept as is).
fn sdl2HonorEnv(target: std.Build.ResolvedTarget) bool {
    return target.result.os.tag == .windows and builtin.target.os.tag == .windows;
}
