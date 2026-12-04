const std = @import("std");

const VendorLib = struct { lib: *std.Build.Step.Compile, inc: std.Build.LazyPath };

fn applyLibusb(b: *std.Build, c: *std.Build.Step.Compile, use_libusb: bool, vendored: ?VendorLib) void {
    if (vendored) |v| {
        c.addIncludePath(v.inc);
        c.linkLibrary(v.lib);
    } else if (use_libusb) {
        c.linkSystemLibrary("usb-1.0");
    } else {
        c.addIncludePath(b.path("compat"));
    }
}

// The libusb @cImport lives inside the src module; its header include path must
// be on the module itself (not just the linking artifact) so translate-c sees
// it. Linkage is still applied to the artifact via applyLibusb.
fn applyLibusbInclude(b: *std.Build, mod: *std.Build.Module, use_libusb: bool, vendored: ?VendorLib) void {
    if (vendored) |v| {
        mod.addIncludePath(v.inc);
    } else if (!use_libusb) {
        mod.addIncludePath(b.path("compat"));
    }
}

fn addCompletionAssets(b: *std.Build, mod: *std.Build.Module) void {
    const assets = b.createModule(.{ .root_source_file = b.path("completions/assets.zig") });
    mod.addImport("completion_assets", assets);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // -Dlibusb=true (default) compiles a vendored static libusb into every
    // artifact; no system usb-1.0 linkage. -Dlibusb=false keeps the compat
    // stub (dev-only escape hatch — UsbrawDevice then fails fast at open()).
    const use_libusb = b.option(bool, "libusb", "Compile vendored static libusb (default: true)") orelse true;
    const use_wasm = b.option(bool, "wasm", "Link wasm3 runtime (default: true)") orelse true;
    const coverage = b.option(bool, "test-coverage", "Run tests with kcov coverage") orelse false;
    const test_filter = b.option([]const u8, "test-filter", "Substring filter passed to addTest.filters (local dev)");

    // wasm3 is vendored third-party C with intentional UB-prone interpreter
    // patterns (aggressive pointer casts in m3_compile.c/m3_exec.c). The project
    // builds every module with `.sanitize_c = .trap`, which turns the first such
    // UB into SIGILL the moment a wasm function is lazily compiled — this is the
    // real root cause of issue #214 (crash at m3_FindFunction → CompileFunction,
    // not a missing export). Exempt only this third-party translation unit set
    // from UBSan-trap; all first-party code keeps the strict sanitizer.
    const wasm3_c_flags: []const []const u8 = &.{ "-std=c99", "-D_GNU_SOURCE", "-DDEBUG=0", "-Dd_m3HasWASI=0", "-fno-sanitize=undefined" };

    const zon = @import("build.zig.zon");
    const version_override = b.option([]const u8, "version", "Override version string (default: build.zig.zon)");
    const version = version_override orelse zon.version;

    const build_opts = b.addOptions();
    build_opts.addOption(bool, "use_wasm", use_wasm);
    build_opts.addOption(bool, "use_libusb", use_libusb);
    build_opts.addOption([]const u8, "version", version);

    // Vendored static libusb. musl static builds skip libudev (netlink
    // hotplug); sanitize_c is disabled on the C
    // artifact because UBSan-call mode leaves __ubsan_handle_* undefined at the
    // final test link, same treatment wasm3 already gets. The dependency ships
    // its header at libusb/libusb.h; padctl @cIncludes libusb-1.0/libusb.h, so
    // a WriteFiles shim re-exposes it under the expected prefix.
    const vendored: ?VendorLib = if (use_libusb) blk: {
        const dep = b.dependency("libusb", .{});
        const lib = @import("tools/build_libusb.zig").build(b, dep, target, optimize);
        const wf = b.addWriteFiles();
        _ = wf.addCopyFile(dep.path("libusb/libusb.h"), "libusb-1.0/libusb.h");
        break :blk .{ .lib = lib, .inc = wf.getDirectory() };
    } else null;

    const toml_dep = b.dependency("toml", .{ .target = target, .optimize = optimize });
    const toml_mod = toml_dep.module("toml");

    // src module: shared by padctl, padctl-debug, and integration tests
    const src_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    src_mod.addImport("toml", toml_mod);
    src_mod.addImport("build_options", build_opts.createModule());
    addCompletionAssets(b, src_mod);
    applyLibusbInclude(b, src_mod, use_libusb, vendored);
    if (use_wasm) addWasm3(b, src_mod, wasm3_c_flags);

    const exe = b.addExecutable(.{ .name = "padctl", .root_module = src_mod });
    applyLibusb(b, exe, use_libusb, vendored);
    exe.linkLibC();
    b.installArtifact(exe);

    const debug_mod = b.createModule(.{
        .root_source_file = b.path("tools/padctl-debug.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    debug_mod.addImport("src", src_mod);

    const debug_exe = b.addExecutable(.{ .name = "padctl-debug", .root_module = debug_mod });
    applyLibusb(b, debug_exe, use_libusb, vendored);
    debug_exe.linkLibC();
    b.installArtifact(debug_exe);

    const capture_analyse_mod = b.createModule(.{
        .root_source_file = b.path("src/capture/analyse.zig"),
        .target = target,
        .optimize = optimize,
    });
    const capture_toml_gen_mod = b.createModule(.{
        .root_source_file = b.path("src/capture/toml_gen.zig"),
        .target = target,
        .optimize = optimize,
    });
    capture_toml_gen_mod.addImport("analyse", capture_analyse_mod);

    const capture_resolve_mod = b.createModule(.{
        .root_source_file = b.path("src/capture/resolve.zig"),
        .target = target,
        .optimize = optimize,
    });

    const io_hidraw_mod = b.createModule(.{
        .root_source_file = b.path("src/io/hidraw.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    io_hidraw_mod.link_libc = true;

    const capture_mod = b.createModule(.{
        .root_source_file = b.path("tools/padctl-capture.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    capture_mod.addImport("analyse", capture_analyse_mod);
    capture_mod.addImport("toml_gen", capture_toml_gen_mod);
    capture_mod.addImport("hidraw_mod", io_hidraw_mod);
    capture_mod.addImport("capture_resolve", capture_resolve_mod);
    capture_mod.addImport("toml", toml_mod);
    const capture_exe = b.addExecutable(.{ .name = "padctl-capture", .root_module = capture_mod });
    capture_exe.linkLibC();
    b.installArtifact(capture_exe);

    // test: Layer 0 + Layer 1 (CI); refAllDecls in main.zig pulls in debug/render.zig tests
    // test_root.zig sits at repo root so @embedFile("../../...") paths in src/ stay within package.
    const unit_mod = createTestRootModule(b, target, optimize, false, toml_mod, capture_analyse_mod, capture_toml_gen_mod, capture_resolve_mod, build_opts);
    if (use_wasm) addWasm3(b, unit_mod, wasm3_c_flags);
    const test_filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};
    const unit_tests = b.addTest(.{ .root_module = unit_mod, .filters = test_filters });
    applyLibusb(b, unit_tests, use_libusb, vendored);
    unit_tests.linkLibC();
    if (coverage) unit_tests.setExecCmd(&.{ "kcov", "--include-path=src/", "kcov-output", null });
    const test_step = b.step("test", "Run Layer 0 + Layer 1 tests (CI)");
    test_step.dependOn(&addHermeticTestRun(b, unit_tests).step);
    const native_security_step = b.step("test-native-security", "Run native dependency security regressions");
    if (use_libusb) {
        const descriptor_test = @import("tools/build_libusb.zig").descriptorTest(b, b.dependency("libusb", .{}), target, optimize);
        const run_descriptor_test = b.addRunArtifact(descriptor_test);
        native_security_step.dependOn(&run_descriptor_test.step);
        test_step.dependOn(&run_descriptor_test.step);
    }

    // test-tsan: ThreadSanitizer-enabled test run (local dev)
    const tsan_mod = createTestRootModule(b, target, optimize, true, toml_mod, capture_analyse_mod, capture_toml_gen_mod, capture_resolve_mod, build_opts);
    if (use_wasm) addWasm3(b, tsan_mod, wasm3_c_flags);
    const tsan_tests = b.addTest(.{ .root_module = tsan_mod, .filters = test_filters });
    applyLibusb(b, tsan_tests, use_libusb, vendored);
    tsan_tests.linkLibC();
    const tsan_step = b.step("test-tsan", "Run tests with ThreadSanitizer");
    tsan_step.dependOn(&addHermeticTestRun(b, tsan_tests).step);

    // test-safe: ReleaseSafe test run (catches UB under optimization)
    const safe_mod = createTestRootModule(b, target, .ReleaseSafe, false, toml_mod, capture_analyse_mod, capture_toml_gen_mod, capture_resolve_mod, build_opts);
    if (use_wasm) addWasm3(b, safe_mod, wasm3_c_flags);
    const safe_tests = b.addTest(.{ .root_module = safe_mod, .filters = test_filters });
    applyLibusb(b, safe_tests, use_libusb, vendored);
    safe_tests.linkLibC();
    const safe_step = b.step("test-safe", "Run tests with ReleaseSafe (optimized + safety checks)");
    safe_step.dependOn(&addHermeticTestRun(b, safe_tests).step);

    // check-fmt: verify code formatting
    const fmt_step = b.step("check-fmt", "Check code formatting");
    const fmt = b.addFmt(.{ .paths = &.{ "src/", "tools/" }, .check = true });
    fmt_step.dependOn(&fmt.step);

    // check-all: local convenience target (runs test + safe + fmt in one invocation).
    // CI uses three separate `zig build` processes instead — see ci.yml.
    const check_all = b.step("check-all", "Run all checks (test + safe + fmt)");
    check_all.dependOn(test_step);
    check_all.dependOn(safe_step);
    check_all.dependOn(fmt_step);

    // fuzz: continuous fuzzing (zig build fuzz --fuzz)
    const fuzz_step = b.step("fuzz", "Fuzz test (use: zig build fuzz --fuzz)");
    fuzz_step.dependOn(&addHermeticTestRun(b, unit_tests).step);

    // capture L0 tests (analyse pure functions)
    const capture_tests = b.addTest(.{ .root_module = capture_analyse_mod, .filters = test_filters });
    if (coverage) capture_tests.setExecCmd(&.{ "kcov", "--include-path=src/", "kcov-output", null });
    test_step.dependOn(&addHermeticTestRun(b, capture_tests).step);

    const bazzite_setup_tests = b.addSystemCommand(&.{ "bash", "scripts/test-bazzite-setup.sh" });
    const bazzite_setup_test_step = b.step("test-bazzite-setup", "Run Bazzite setup script regression tests");
    bazzite_setup_test_step.dependOn(&bazzite_setup_tests.step);
    test_step.dependOn(&bazzite_setup_tests.step);

    const shell_completion_tests = b.addSystemCommand(&.{ "bash", "scripts/test-shell-completions.sh" });
    const shell_completion_test_step = b.step("test-shell-completions", "Run Bash and optional Zsh completion tests");
    shell_completion_test_step.dependOn(&shell_completion_tests.step);
    test_step.dependOn(&shell_completion_tests.step);

    // cli_smoke: run the just-built artifact, not a possibly stale zig-out binary.
    const smoke_version = b.addRunArtifact(exe);
    smoke_version.addArg("--version");
    smoke_version.expectStdOutEqual(b.fmt("padctl {s} ({s})\n", .{ version, if (use_libusb) "libusb" else "no-libusb" }));
    test_step.dependOn(&smoke_version.step);

    const smoke_help = b.addRunArtifact(exe);
    smoke_help.addArg("--help");
    smoke_help.expectExitCode(0);
    for (&[_][]const u8{
        "install", "uninstall", "scan",           "list-mappings",
        "reload",  "switch",    "output-profile", "status",
        "devices", "doctor",    "dump",           "config",
        "--scope",
    }) |cmd| {
        smoke_help.addCheck(.{ .expect_stdout_match = cmd });
    }
    test_step.dependOn(&smoke_help.step);

    const smoke_validate = b.addRunArtifact(exe);
    smoke_validate.addArgs(&.{ "--validate", "devices/sony/dualsense.toml" });
    smoke_validate.addFileInput(b.path("devices/sony/dualsense.toml"));
    smoke_validate.expectExitCode(0);
    smoke_validate.addCheck(.{ .expect_stdout_match = ": OK" });
    test_step.dependOn(&smoke_validate.step);

    const smoke_validate_inline = b.addRunArtifact(exe);
    smoke_validate_inline.addArg("--validate=devices/sony/dualsense.toml");
    smoke_validate_inline.addFileInput(b.path("devices/sony/dualsense.toml"));
    smoke_validate_inline.expectExitCode(0);
    smoke_validate_inline.addCheck(.{ .expect_stdout_match = ": OK" });
    test_step.dependOn(&smoke_validate_inline.step);

    const smoke_mapping_names = b.addRunArtifact(exe);
    smoke_mapping_names.addArgs(&.{ "list-mappings", "--config-dir=devices/sony", "--names" });
    smoke_mapping_names.addFileInput(b.path("devices/sony/dualsense.toml"));
    smoke_mapping_names.expectExitCode(0);
    smoke_mapping_names.addCheck(.{ .expect_stdout_match = "dualsense" });
    test_step.dependOn(&smoke_mapping_names.step);

    // test-integration: Layer 2 (UHID, requires privilege)
    const integration_step = b.step("test-integration", "Run Layer 2 integration tests (UHID, local)");
    const integ_mod = b.createModule(.{
        .root_source_file = b.path("src/test/uhid_integration_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    integ_mod.addImport("toml", toml_mod);
    integ_mod.addImport("src", src_mod);
    const integ_tests = b.addTest(.{ .root_module = integ_mod, .filters = test_filters });
    applyLibusb(b, integ_tests, use_libusb, vendored);
    integ_tests.linkLibC();
    integration_step.dependOn(&b.addRunArtifact(integ_tests).step);

    // uhid_all_devices: L2 config-driven UHID simulation for all device configs
    const alldev_mod = b.createModule(.{
        .root_source_file = b.path("src/test/uhid_all_devices_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    alldev_mod.addImport("toml", toml_mod);
    alldev_mod.addImport("src", src_mod);
    const alldev_tests = b.addTest(.{ .root_module = alldev_mod, .filters = test_filters });
    applyLibusb(b, alldev_tests, use_libusb, vendored);
    alldev_tests.linkLibC();
    integration_step.dependOn(&b.addRunArtifact(alldev_tests).step);

    // steam_deck_uhid_e2e: Phase 13 Wave 1 T4d — UhidSimulator → hidraw →
    // interpreter end-to-end. Requires /dev/uhid; the harness + tests
    // gracefully skip when it's not available.
    const deck_e2e_mod = b.createModule(.{
        .root_source_file = b.path("src/test/steam_deck_uhid_e2e_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    deck_e2e_mod.addImport("toml", toml_mod);
    deck_e2e_mod.addImport("src", src_mod);
    const deck_e2e_tests = b.addTest(.{ .root_module = deck_e2e_mod, .filters = test_filters });
    applyLibusb(b, deck_e2e_tests, use_libusb, vendored);
    deck_e2e_tests.linkLibC();
    integration_step.dependOn(&b.addRunArtifact(deck_e2e_tests).step);

    // supervisor_uhid_grace_integration: issue-131-A real-kernel validation.
    // Creates a UHID virtual device, attaches via Supervisor, simulates
    // disconnect, and asserts grace-window teardown with deterministic clock.
    const grace_int_mod = b.createModule(.{
        .root_source_file = b.path("src/test/supervisor_uhid_grace_integration_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    grace_int_mod.addImport("toml", toml_mod);
    grace_int_mod.addImport("src", src_mod);
    const grace_int_tests = b.addTest(.{ .root_module = grace_int_mod, .filters = test_filters });
    applyLibusb(b, grace_int_tests, use_libusb, vendored);
    grace_int_tests.linkLibC();
    integration_step.dependOn(&b.addRunArtifact(grace_int_tests).step);

    // shadow_grab_integration: watchdog real-kernel validation.
    // Creates a uinput shadow node, sweeps, and asserts EVIOCGRAB exclusivity.
    // Own test artifact so its test{} blocks execute under test-integration; the
    // check-matrix container has no /dev/uinput so it skips gracefully unless
    // PADCTL_TEST_REQUIRE_UINPUT=1 (set by the privileged e2e job).
    const shadow_int_mod = b.createModule(.{
        .root_source_file = b.path("src/test/shadow_grab_integration_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    shadow_int_mod.addImport("src", src_mod);
    const shadow_int_tests = b.addTest(.{ .root_module = shadow_int_mod, .filters = test_filters });
    applyLibusb(b, shadow_int_tests, use_libusb, vendored);
    shadow_int_tests.linkLibC();
    integration_step.dependOn(&b.addRunArtifact(shadow_int_tests).step);

    // uinput FF integration: real PLAY/STOP ordering and UI_FF_ERASE wiring.
    // Creates FF_RUMBLE uinput devices and drives them through real evdev
    // clients. A hard process watchdog backs up the harness's bounded ioctl
    // cancellation so a kernel handshake regression cannot hang CI forever.
    // Own test artifact like shadow_grab; skips gracefully without /dev/uinput
    // unless PADCTL_TEST_REQUIRE_UINPUT=1 (set by the privileged e2e job).
    const ff_erase_int_mod = b.createModule(.{
        .root_source_file = b.path("src/test/uinput_ff_erase_integration_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    ff_erase_int_mod.addImport("toml", toml_mod);
    ff_erase_int_mod.addImport("src", src_mod);
    const ff_erase_int_tests = b.addTest(.{ .root_module = ff_erase_int_mod, .filters = test_filters });
    applyLibusb(b, ff_erase_int_tests, use_libusb, vendored);
    ff_erase_int_tests.linkLibC();
    ff_erase_int_tests.setExecCmd(&.{
        "timeout",
        "--signal=TERM",
        "--kill-after=2s",
        "30s",
        null,
    });
    integration_step.dependOn(&b.addRunArtifact(ff_erase_int_tests).step);

    // Phase 13 Wave 3 T5f: Layer 1 routing tests — pure pipe2 fixture, no
    // /dev/uhid, no privilege required. Hooks to the main test step so the
    // CI green bar covers the UHID routing switch.
    const routing_mod = b.createModule(.{
        .root_source_file = b.path("src/test/supervisor_uhid_routing_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    routing_mod.addImport("toml", toml_mod);
    routing_mod.addImport("src", src_mod);
    const routing_tests = b.addTest(.{ .root_module = routing_mod, .filters = test_filters });
    applyLibusb(b, routing_tests, use_libusb, vendored);
    routing_tests.linkLibC();
    test_step.dependOn(&addHermeticTestRun(b, routing_tests).step);
    const routing_safe_tests = addSupervisorUhidRoutingTests(b, target, .ReleaseSafe, false, toml_mod, build_opts, use_wasm, wasm3_c_flags, use_libusb, vendored, test_filters);
    safe_step.dependOn(&addHermeticTestRun(b, routing_safe_tests).step);
    const routing_tsan_tests = addSupervisorUhidRoutingTests(b, target, optimize, true, toml_mod, build_opts, use_wasm, wasm3_c_flags, use_libusb, vendored, test_filters);
    tsan_step.dependOn(&addHermeticTestRun(b, routing_tsan_tests).step);

    // uhid_output_dispatch_test and pidff_e2e_test are imported into
    // src/main.zig's test namespace and compiled into the main test artifact.
    // Separate b.addTest artifacts triggered Zig flock deadlock (issue #22453)
    // on the cache manifest.

    // test-e2e: Layer 3 (UHID+uinput full pipeline, requires privilege)
    const e2e_step = b.step("test-e2e", "Run Layer 3 end-to-end tests (UHID+uinput, local)");
    const e2e_mod = b.createModule(.{
        .root_source_file = b.path("src/test/full_pipeline_e2e_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    e2e_mod.addImport("src", src_mod);
    const e2e_tests = b.addTest(.{ .root_module = e2e_mod, .filters = test_filters });
    applyLibusb(b, e2e_tests, use_libusb, vendored);
    e2e_tests.linkLibC();
    e2e_step.dependOn(&b.addRunArtifact(e2e_tests).step);

    // L3 generative e2e: all device configs with mapping layer
    const gen_e2e_mod = b.createModule(.{
        .root_source_file = b.path("src/test/full_e2e_generative_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    gen_e2e_mod.addImport("src", src_mod);
    gen_e2e_mod.addImport("toml", toml_mod);
    const gen_e2e_tests = b.addTest(.{ .root_module = gen_e2e_mod, .filters = test_filters });
    applyLibusb(b, gen_e2e_tests, use_libusb, vendored);
    gen_e2e_tests.linkLibC();
    e2e_step.dependOn(&b.addRunArtifact(gen_e2e_tests).step);

    // test-uhid: UHID kernel-touching tests. Excluded from test/test-safe/test-tsan
    // because opening /dev/uhid triggers hid_hw_open in the kernel; a leaked device
    // parks subsequent runs in D-state indefinitely (SIGKILL has no userspace handler).
    // Requires /dev/uhid + CAP_SYS_ADMIN or input group membership.
    // Do NOT add to check-all — run explicitly before merging UHID-affecting changes.
    const uhid_step = b.step("test-uhid", "Run UHID kernel-touching tests (requires /dev/uhid + privilege)");
    const uhid_mod = b.createModule(.{
        .root_source_file = b.path("test_root_uhid.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    uhid_mod.addImport("toml", toml_mod);
    const uhid_tests = b.addTest(.{ .root_module = uhid_mod, .filters = test_filters });
    applyLibusb(b, uhid_tests, use_libusb, vendored);
    uhid_tests.linkLibC();
    uhid_step.dependOn(&b.addRunArtifact(uhid_tests).step);

    // Native DualSense Edge real-kernel contract. Keep compile and run steps
    // separate so reviewers can typecheck/link the privileged harness without
    // creating a UHID device on the host. The explicit run target is forced:
    // missing /dev/uhid, permission, driver bind, or deadlines are failures.
    const edge_uhid_mod = b.createModule(.{
        .root_source_file = b.path("src/test/dualsense_edge_uhid_integration_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    edge_uhid_mod.addImport("src", src_mod);
    const edge_uhid_tests = b.addTest(.{ .root_module = edge_uhid_mod, .filters = test_filters });
    applyLibusb(b, edge_uhid_tests, use_libusb, vendored);
    edge_uhid_tests.linkLibC();
    edge_uhid_tests.setExecCmd(&.{
        "timeout",
        "--signal=TERM",
        "--kill-after=5s",
        "30s",
        null,
    });

    const edge_uhid_check = b.step("check-edge-uhid", "Compile native DualSense Edge UHID kernel test without running it");
    edge_uhid_check.dependOn(&edge_uhid_tests.step);

    const edge_uhid_step = b.step("test-edge-uhid", "Run native DualSense Edge UHID kernel contract (privileged)");
    const edge_uhid_run = b.addRunArtifact(edge_uhid_tests);
    edge_uhid_run.setEnvironmentVariable("PADCTL_TEST_REQUIRE_UHID", "1");
    edge_uhid_step.dependOn(&edge_uhid_run.step);

    // SDL3's public gamepad contract over the same native Edge route. Force
    // host pkg-config and dynamic linkage: this harness is Linux-host-only,
    // privileged, and deliberately not part of ordinary test aggregates.
    const edge_sdl_mod = b.createModule(.{
        .root_source_file = b.path("src/test/dualsense_edge_sdl_integration_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
    });
    edge_sdl_mod.addImport("src", src_mod);
    const edge_sdl_tests = b.addTest(.{ .root_module = edge_sdl_mod, .filters = test_filters });
    applyLibusb(b, edge_sdl_tests, use_libusb, vendored);
    edge_sdl_tests.root_module.linkSystemLibrary("sdl3", .{
        .use_pkg_config = .force,
        .preferred_link_mode = .dynamic,
        .search_strategy = .mode_first,
    });
    edge_sdl_tests.linkLibC();
    edge_sdl_tests.setExecCmd(&.{
        "timeout",
        "--signal=TERM",
        "--kill-after=5s",
        "40s",
        null,
    });

    const edge_sdl_check = b.step("check-edge-sdl", "Compile SDL3 native DualSense Edge contract without running it");
    edge_sdl_check.dependOn(&edge_sdl_tests.step);

    const edge_sdl_step = b.step("test-edge-sdl", "Run SDL3 native DualSense Edge contract (privileged)");
    const edge_sdl_run = b.addRunArtifact(edge_sdl_tests);
    edge_sdl_run.setEnvironmentVariable("PADCTL_TEST_REQUIRE_UHID", "1");
    edge_sdl_step.dependOn(&edge_sdl_run.step);

    // spike (only available when spike/toml_spike.zig exists)
    if (std.fs.cwd().access("spike/toml_spike.zig", .{})) |_| {
        const spike_mod = b.createModule(.{
            .root_source_file = b.path("spike/toml_spike.zig"),
            .target = target,
            .optimize = optimize,
        });
        spike_mod.addImport("toml", toml_mod);
        const spike_exe = b.addExecutable(.{ .name = "toml-spike", .root_module = spike_mod });
        const spike_step = b.step("spike", "Run TOML spike");
        spike_step.dependOn(&b.addRunArtifact(spike_exe).step);
    } else |_| {}
}

fn createTestRootModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    sanitize_thread: bool,
    toml_mod: *std.Build.Module,
    capture_analyse_mod: *std.Build.Module,
    capture_toml_gen_mod: *std.Build.Module,
    capture_resolve_mod: *std.Build.Module,
    build_opts: *std.Build.Step.Options,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("test_root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
        .sanitize_thread = sanitize_thread,
    });
    mod.addImport("toml", toml_mod);
    mod.addImport("analyse", capture_analyse_mod);
    mod.addImport("toml_gen", capture_toml_gen_mod);
    mod.addImport("capture_resolve", capture_resolve_mod);
    mod.addImport("build_options", build_opts.createModule());
    addCompletionAssets(b, mod);
    return mod;
}

fn createSrcModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    sanitize_thread: bool,
    toml_mod: *std.Build.Module,
    build_opts: *std.Build.Step.Options,
    use_wasm: bool,
    wasm3_c_flags: []const []const u8,
    use_libusb: bool,
    vendored: ?VendorLib,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
        .sanitize_thread = sanitize_thread,
    });
    addCompletionAssets(b, mod);
    mod.addImport("toml", toml_mod);
    mod.addImport("build_options", build_opts.createModule());
    applyLibusbInclude(b, mod, use_libusb, vendored);
    if (use_wasm) addWasm3(b, mod, wasm3_c_flags);
    return mod;
}

fn addSupervisorUhidRoutingTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    sanitize_thread: bool,
    toml_mod: *std.Build.Module,
    build_opts: *std.Build.Step.Options,
    use_wasm: bool,
    wasm3_c_flags: []const []const u8,
    use_libusb: bool,
    vendored: ?VendorLib,
    test_filters: []const []const u8,
) *std.Build.Step.Compile {
    const src_mod = createSrcModule(b, target, optimize, sanitize_thread, toml_mod, build_opts, use_wasm, wasm3_c_flags, use_libusb, vendored);
    const routing_mod = b.createModule(.{
        .root_source_file = b.path("src/test/supervisor_uhid_routing_test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .trap,
        .sanitize_thread = sanitize_thread,
    });
    routing_mod.addImport("toml", toml_mod);
    routing_mod.addImport("src", src_mod);
    const routing_tests = b.addTest(.{ .root_module = routing_mod, .filters = test_filters });
    applyLibusb(b, routing_tests, use_libusb, vendored);
    routing_tests.linkLibC();
    return routing_tests;
}

fn addWasm3(b: *std.Build, mod: *std.Build.Module, c_flags: []const []const u8) void {
    mod.addCSourceFiles(.{
        .root = b.path("third_party/wasm3/source"),
        .files = &.{
            "m3_api_libc.c",
            "m3_api_meta_wasi.c",
            "m3_api_tracer.c",
            "m3_bind.c",
            "m3_code.c",
            "m3_compile.c",
            "m3_core.c",
            "m3_env.c",
            "m3_exec.c",
            "m3_function.c",
            "m3_info.c",
            "m3_module.c",
            "m3_parse.c",
            "m3_validate.c",
        },
        .flags = c_flags,
    });
    mod.addIncludePath(b.path("third_party/wasm3/source"));
}

/// Run a unit-test binary with a scratch HOME/XDG tree and no editor, so no test
/// can read or modify the developer's real config. The tree is a fixed dir under
/// the cache root (stable across builds); tests use tmpDir for their own state.
fn addHermeticTestRun(b: *std.Build, tests: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(tests);
    // Absolute: tests assert on absolute config dirs.
    const home = b.pathFromRoot(b.cache_root.join(b.allocator, &.{"test-home"}) catch @panic("OOM"));
    const runtime = b.pathJoin(&.{ home, "run" });
    std.fs.cwd().makePath(runtime) catch |err| std.debug.panic("cannot create {s}: {s}", .{ runtime, @errorName(err) });
    run.setEnvironmentVariable("HOME", home);
    run.setEnvironmentVariable("XDG_CONFIG_HOME", b.pathJoin(&.{ home, ".config" }));
    run.setEnvironmentVariable("XDG_STATE_HOME", b.pathJoin(&.{ home, ".local/state" }));
    run.setEnvironmentVariable("XDG_DATA_HOME", b.pathJoin(&.{ home, ".local/share" }));
    run.setEnvironmentVariable("XDG_RUNTIME_DIR", runtime);
    run.removeEnvironmentVariable("PADCTL_SOCKET");
    run.removeEnvironmentVariable("EDITOR");
    run.removeEnvironmentVariable("VISUAL");
    return run;
}
