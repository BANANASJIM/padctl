const std = @import("std");
const padctl_log = @import("log.zig");
const exec = @import("cli/exec.zig");

pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = padctl_log.logFn,
};

fn stdoutWrite(_: void, data: []const u8) error{}!usize {
    return std.posix.write(std.posix.STDOUT_FILENO, data) catch data.len;
}
const stdout_writer: std.io.GenericWriter(void, error{}, stdoutWrite) = .{ .context = {} };

fn stderrWrite(_: void, data: []const u8) error{}!usize {
    return std.posix.write(std.posix.STDERR_FILENO, data) catch data.len;
}
const stderr_writer: std.io.GenericWriter(void, error{}, stderrWrite) = .{ .context = {} };

pub const tools = struct {
    pub const validate = @import("tools/validate.zig");
    pub const docgen = @import("tools/docgen.zig");
};

pub const cli = struct {
    pub const errors = @import("cli/cli_errors.zig");
    pub const install = @import("cli/install.zig");
    pub const scan = @import("cli/scan.zig");
    pub const reload = @import("cli/reload.zig");
    pub const list_mappings = @import("cli/list_mappings.zig");
    pub const socket_client = @import("cli/socket_client.zig");
    pub const error_hint = @import("cli/error_hint.zig");
    pub const perm_hint = @import("cli/perm_hint.zig");
    pub const switch_mapping = @import("cli/switch_mapping.zig");
    pub const output_profile = @import("cli/output_profile.zig");
    pub const status = @import("cli/status.zig");
    pub const doctor = @import("cli/doctor.zig");
    pub const devices = @import("cli/devices.zig");
    pub const dump = @import("cli/dump.zig");
    pub const config = struct {
        pub const list = @import("cli/config/list.zig");
        pub const init = @import("cli/config/init.zig");
        pub const edit = @import("cli/config/edit.zig");
        pub const @"test" = @import("cli/config/test.zig");
    };
};

pub const wasm = struct {
    pub const runtime = @import("wasm/runtime.zig");
    pub const host = @import("wasm/host.zig");
    pub const wasm3_backend = if (@import("build_options").use_wasm)
        @import("wasm/wasm3_backend.zig")
    else
        struct {};
};

pub const core = struct {
    pub const state = @import("core/state.zig");
    pub const interpreter = @import("core/interpreter.zig");
    pub const generic = @import("core/generic.zig");
    pub const remap = @import("core/remap.zig");
    pub const gesture = @import("core/gesture.zig");
    pub const layer = @import("core/layer.zig");
    pub const mapper = @import("core/mapper.zig");
    pub const chord_detector = @import("core/chord_detector.zig");
    pub const stick = @import("core/stick.zig");
    pub const dpad = @import("core/dpad.zig");
    pub const command = @import("core/command.zig");
    pub const macro = @import("core/macro.zig");
    pub const timer_queue = @import("core/timer_queue.zig");
    pub const report_watch = @import("core/report_watch.zig");
    pub const sequence_gate = @import("core/sequence_gate.zig");
    pub const hex_bytes = @import("diagnostics/hex_bytes.zig");
    pub const macro_player = @import("core/macro_player.zig");
    pub const rumble_scheduler = @import("core/rumble_scheduler.zig");
};

pub const io = struct {
    pub const device_io = @import("io/device_io.zig");
    pub const hidraw = @import("io/hidraw.zig");
    pub const usbraw = @import("io/usbraw.zig");
    pub const uinput = @import("io/uinput.zig");
    pub const uhid = @import("io/uhid.zig");
    pub const dualsense_edge_usb = @import("io/dualsense_edge_usb.zig");
    pub const edge_identity = @import("io/edge_identity.zig");
    pub const uhid_descriptor = @import("io/uhid_descriptor.zig");
    pub const uniq = @import("io/uniq.zig");
    pub const ioctl_constants = @import("io/ioctl_constants.zig");
    pub const write_exact = @import("io/write_exact.zig");
    pub const netlink = @import("io/netlink.zig");
    pub const shadow_grab = @import("io/shadow_grab.zig");
    pub const usb_layout = @import("io/usb_layout.zig");
    pub const model_probe = @import("io/model_probe.zig");
    pub const ffb_forwarder = @import("io/ffb_forwarder.zig");
};

// Every new src/test/*.zig file MUST be added to this namespace.
// The test block near the bottom of this file calls refAllDeclsRecursive(@This()),
// which walks nested namespaces and pulls in every declaration as a test artifact.
// A file omitted from this namespace will compile but its tests will silently
// never run under `zig build test`.
//
// refAllDeclsRecursive is required here. The non-recursive refAllDecls only refs
// top-level decls of main.zig — it refs the `testing_support` struct as a type
// but does NOT recurse into its imported test files. As a result, test files
// registered only under testing_support are silently dropped from `zig build test`.
// Verify by adding a deliberately-failing test in
// `src/test/_meta_wiring_check_test.zig` and confirming CI catches it.
pub const testing_support = struct {
    pub const doctor = @import("cli/doctor.zig");
    pub const mock_device_io = @import("test/mock_device_io.zig");
    pub const mock_output = @import("test/mock_output.zig");
    pub const helpers = @import("test/helpers.zig");
    pub const aux_drt = @import("test/aux_drt.zig");
    pub const interpreter_e2e_test = @import("test/interpreter_e2e_test.zig");
    pub const mapper_e2e_test = @import("test/mapper_e2e_test.zig");
    pub const g7_pro_test = @import("test/g7_pro_test.zig");
    pub const gamesir_tarantula_test = @import("test/gamesir_tarantula_test.zig");
    pub const gamesir_native_test = @import("test/gamesir_native_test.zig");
    pub const gamesir_cyclone2_test = @import("test/gamesir_cyclone2_test.zig");
    pub const dpad_hat_e2e_test = @import("test/dpad_hat_e2e_test.zig");
    pub const sony_dpad_test = @import("test/sony_dpad_test.zig");
    pub const scuf_envision_pro_v2_test = @import("test/scuf_envision_pro_v2_test.zig");
    pub const ps5_variants_test = @import("test/ps5_variants_test.zig");
    pub const sinput_test = @import("test/sinput_test.zig");
    pub const flydigi_vader3_pro_test = @import("test/flydigi_vader3_pro_test.zig");
    pub const gyro_stick_e2e_test = @import("test/gyro_stick_e2e_test.zig");
    pub const macro_e2e_test = @import("test/macro_e2e_test.zig");
    pub const macro_gamepad_button_test = @import("test/macro_gamepad_button_test.zig");
    pub const macro_step_delay_test = @import("test/macro_step_delay_test.zig");
    pub const macro_press_sugar_test = @import("test/macro_press_sugar_test.zig");
    pub const macro_axis_dispatch_test = @import("test/macro_axis_dispatch_test.zig");
    pub const macro_pause_release_layer_drain_test = @import("test/macro_pause_release_layer_drain_test.zig");
    pub const capture_e2e_test = @import("test/capture_e2e_test.zig");
    pub const supervisor_e2e_test = @import("test/supervisor_e2e_test.zig");
    pub const wasm_e2e_test = @import("test/wasm_e2e_test.zig");
    pub const validate_e2e_test = @import("test/validate_e2e_test.zig");
    pub const cli_e2e_test = @import("test/cli_e2e_test.zig");
    pub const auto_device_test = @import("test/auto_device_test.zig");
    pub const transform_boundary_test = @import("test/transform_boundary_test.zig");
    pub const bugfix_regression_test = @import("test/bugfix_regression_test.zig");
    pub const doctor_accuracy_test = @import("test/doctor_accuracy_test.zig");
    pub const event_loop_rumble_test = @import("test/event_loop_rumble_test.zig");
    pub const rumble_trace_corpus_test = @import("test/rumble_trace_corpus_test.zig");
    pub const event_loop_ff_erase_test = @import("test/event_loop_ff_erase_test.zig");
    pub const uhid_output_dispatch_test = @import("test/uhid_output_dispatch_test.zig");
    pub const uhid_t1_strict_red_green_test = @import("test/uhid_t1_strict_red_green_test.zig");
    pub const uhid_native_pump_test = @import("test/uhid_native_pump_test.zig");
    pub const dualsense_edge_fixture_test = @import("test/dualsense_edge_fixture_test.zig");
    pub const dualsense_edge_usb_codec_test = @import("test/dualsense_edge_usb_codec_test.zig");
    pub const device_instance_edge_native_test = @import("test/device_instance_edge_native_test.zig");
    pub const dualsense_edge_rumble_test = @import("test/dualsense_edge_rumble_test.zig");
    pub const pidff_e2e_test = @import("test/pidff_e2e_test.zig");
    pub const chord_output_e2e_test = @import("test/chord_output_e2e_test.zig");
    pub const chord_switch_e2e_test = @import("test/chord_switch_e2e_test.zig");
    pub const interpreter_props = @import("test/properties/interpreter_props.zig");
    pub const render_props = @import("test/properties/render_props.zig");
    pub const config_props = @import("test/properties/config_props.zig");
    pub const hidraw_dedup_props = @import("test/properties/hidraw_dedup_props.zig");
    pub const state_props = @import("test/properties/state_props.zig");
    pub const mapper_props = @import("test/properties/mapper_props.zig");
    pub const ipc_props = @import("test/properties/ipc_props.zig");
    pub const transform_props = @import("test/properties/transform_props.zig");
    pub const e2e_pipeline_props = @import("test/properties/e2e_pipeline_props.zig");
    pub const metamorphic_props = @import("test/properties/metamorphic_props.zig");
    pub const contract_props = @import("test/properties/contract_props.zig");
    pub const drt_props = @import("test/properties/drt_props.zig");
    pub const supervisor_sm_props = @import("test/properties/supervisor_sm_props.zig");
    pub const negative_corpus_props = @import("test/properties/negative_corpus_props.zig");
    pub const generative_mapper_props = @import("test/properties/generative_mapper_props.zig");
    pub const regression_corpus_props = @import("test/properties/regression_corpus_props.zig");
    pub const device_specific_props = @import("test/properties/device_specific_props.zig");
    pub const lean_drt_props = @import("test/properties/lean_drt_props.zig");
    pub const transition_coverage_props = @import("test/properties/transition_coverage_props.zig");
    pub const layer_fsm_drt_props = @import("test/properties/layer_fsm_drt_props.zig");
    pub const reference_interp = @import("test/reference_interp.zig");
    pub const gen = @import("test/gen/gen.zig");
    // Surface fixture + simulator harness for unit tests. Integration test with
    // real /dev/uhid lives in its own build target (`zig build test-integration`
    // → steam_deck_uhid_e2e_test).
    pub const steam_deck_fixture = @import("test/fixtures/steam_deck_reports.zig");
    pub const uhid_simulator = @import("test/harness/uhid_simulator.zig");
    pub const uhid_test_cleanup = @import("test/uhid_test_cleanup.zig");
    pub const uhid_gate = @import("test/uhid_gate.zig");
    pub const device_instance_imu_ownership_test = @import("test/device_instance_imu_ownership_test.zig");
    pub const ffb_uhid_guardrail_test = @import("test/ffb_uhid_guardrail_test.zig");
    pub const supervisor_suspended_attach_takeover_test = @import("test/supervisor_suspended_attach_takeover_test.zig");
    pub const supervisor_suspend_output_continuity_test = @import("test/supervisor_suspend_output_continuity_test.zig");
    pub const wedge_instrumentation_test = @import("test/wedge_instrumentation_test.zig");
    pub const libusb_capability_test = @import("test/libusb_capability_test.zig");
    // shadow_grab_integration_test runs as its own `test-integration` artifact
    // (it needs /dev/uinput); the unprivileged `zig build test` run could only
    // ever SkipZigTest it, so it is intentionally NOT registered here.
    // Permanent canary — proves test discovery walks into testing_support.
    // If the discovery mechanism breaks again, this test stops running and
    // we can prove the regression with a deliberate failure.
    pub const _meta_wiring_check_test = @import("test/_meta_wiring_check_test.zig");
};

pub const config = struct {
    pub const device = @import("config/device.zig");
    pub const input_codes = @import("config/input_codes.zig");
    pub const mapping = @import("config/mapping.zig");
    pub const mapping_discovery = @import("config/mapping_discovery.zig");
    pub const presets = @import("config/presets.zig");
    pub const paths = @import("config/paths.zig");
    pub const user_config = @import("config/user_config.zig");
};

pub const debug = struct {
    pub const render = @import("debug/render.zig");
};

pub const event_loop = @import("event_loop.zig");
pub const output_state = @import("output_state.zig");
pub const init_seq = @import("init.zig");
pub const device_instance = @import("device_instance.zig");
pub const supervisor = @import("supervisor.zig");

const DeviceInstance = device_instance.DeviceInstance;
const Supervisor = supervisor.Supervisor;
const Interpreter = core.interpreter.Interpreter;
const DeviceIO = io.device_io.DeviceIO;
const VERSION = @import("build_options").version;
const VERSION_LINE = "padctl " ++ VERSION ++
    (if (@import("build_options").use_libusb) " (libusb)" else " (no-libusb)") ++ "\n";

pub const DumpAction = enum { enable, disable, status, @"export", clear };

fn parseScope(v: []const u8) ?cli.install.LifecycleScope {
    if (std.mem.eql(u8, v, "system")) return .system;
    if (std.mem.eql(u8, v, "user")) return .user;
    if (std.mem.eql(u8, v, "package")) return .package;
    return null;
}

fn inlineOptionValue(arg: []const u8, option: []const u8) ?[]const u8 {
    if (arg.len <= option.len or arg[option.len] != '=') return null;
    if (!std.mem.eql(u8, arg[0..option.len], option)) return null;
    return arg[option.len + 1 ..];
}

fn reportScopeOrLog(err: anyerror, phase_name: []const u8) void {
    switch (err) {
        error.NonRootSystemPrefix => {
            _ = std.posix.write(std.posix.STDERR_FILENO,
                \\error: system-scope install requires root.
                \\  Either run with sudo, or use:
                \\    padctl install --scope=user --prefix="$HOME/.local"
                \\
            ) catch {};
        },
        error.RootUserScopeNoSudoUser => {
            _ = std.posix.write(std.posix.STDERR_FILENO,
                \\error: cannot determine target user for --scope=user under root.
                \\  Run with:  sudo -u <user> padctl install --scope=user
                \\
            ) catch {};
        },
        error.DaemonNotResponding => {},
        else => std.log.err("{s} failed: {}", .{ phase_name, err }),
    }
}

const Cli = struct {
    allocator: std.mem.Allocator,
    config_path: ?[]const u8 = null,
    config_dir: ?[]const u8 = null,
    mapping_path: ?[]const u8 = null,
    validate_files: std.ArrayList([]const u8) = .{},
    doc_gen: bool = false,
    doc_gen_output: []const u8 = "docs/src/devices",
    install_opts: ?cli.install.InstallOptions = null,
    uninstall_opts: ?cli.install.InstallOptions = null,
    setup_test_udev: bool = false,
    scan: bool = false,
    scan_config_dir: ?[]const u8 = null,
    list_mappings: bool = false,
    list_mappings_config_dir: ?[]const u8 = null,
    list_mappings_names: bool = false,
    reload: bool = false,
    reload_pid: ?[]const u8 = null,
    pid_file: ?[]const u8 = null,
    config_cmd: ?ConfigCmd = null,
    switch_cmd: ?struct { name: ?[]const u8 = null, device_id: ?[]const u8 = null, persist: bool = false } = null,
    output_profile_cmd: ?cli.output_profile.Action = null,
    status_cmd: bool = false,
    doctor_cmd: bool = false,
    devices_cmd: bool = false,
    dump_cmd: ?DumpAction = null,
    dump_period: []const u8 = "1d",
    dump_output_path: ?[]const u8 = null,
    socket_path: []const u8 = cli.socket_client.DEFAULT_SOCKET_PATH,
    socket_explicit: bool = false,

    fn deinit(self: *Cli) void {
        self.validate_files.deinit(self.allocator);
    }
};

const ConfigCmd = union(enum) {
    list,
    init: struct { device: ?[]const u8 },
    edit: ?[]const u8,
    @"test": struct { config: ?[]const u8, mapping: ?[]const u8, raw: bool },
};

fn validateDestdir(destdir: []const u8) error{RelativeDestdir}!void {
    if (destdir.len > 0 and !std.fs.path.isAbsolute(destdir)) return error.RelativeDestdir;
}

fn validateSwitchArgs(persist: bool, device_id: ?[]const u8) error{PersistWithDevice}!void {
    if (persist and device_id != null) return error.PersistWithDevice;
}

fn parseArgs(allocator: std.mem.Allocator) !Cli {
    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();
    _ = args.next(); // skip argv[0]

    var parsed_cli = Cli{ .allocator = allocator };
    var in_validate = false;
    while (args.next()) |arg| {
        if (in_validate and !std.mem.startsWith(u8, arg, "--")) {
            try parsed_cli.validate_files.append(allocator, arg);
            continue;
        }
        in_validate = false;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp();
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            _ = std.posix.write(std.posix.STDOUT_FILENO, VERSION_LINE) catch 0;
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "install")) {
            var opts = cli.install.InstallOptions{};
            // Not deferred — items must survive into run()/uninstall(); process exits after.
            var mapping_list = std.ArrayList([]const u8){};
            while (args.next()) |iarg| {
                if (std.mem.eql(u8, iarg, "--help") or std.mem.eql(u8, iarg, "-h")) {
                    printHelp();
                    std.process.exit(0);
                } else if (std.mem.eql(u8, iarg, "--prefix")) {
                    opts.prefix = args.next() orelse return error.MissingArgValue;
                } else if (inlineOptionValue(iarg, "--prefix")) |value| {
                    opts.prefix = value;
                } else if (std.mem.eql(u8, iarg, "--destdir")) {
                    opts.destdir = args.next() orelse return error.MissingArgValue;
                    validateDestdir(opts.destdir) catch {
                        cli.errors.message(stderr_writer, "--destdir must be an absolute path");
                        return error.UnknownArgument;
                    };
                } else if (inlineOptionValue(iarg, "--destdir")) |value| {
                    opts.destdir = value;
                    validateDestdir(opts.destdir) catch {
                        cli.errors.message(stderr_writer, "--destdir must be an absolute path");
                        return error.UnknownArgument;
                    };
                } else if (std.mem.eql(u8, iarg, "--immutable")) {
                    opts.immutable = true;
                } else if (std.mem.eql(u8, iarg, "--no-immutable")) {
                    opts.no_immutable = true;
                } else if (std.mem.eql(u8, iarg, "--mapping")) {
                    try mapping_list.append(allocator, args.next() orelse return error.MissingArgValue);
                } else if (inlineOptionValue(iarg, "--mapping")) |value| {
                    try mapping_list.append(allocator, value);
                } else if (std.mem.eql(u8, iarg, "--force-mapping")) {
                    opts.force_mapping = true;
                } else if (std.mem.eql(u8, iarg, "--force-binding")) {
                    opts.force_binding = true;
                } else if (std.mem.eql(u8, iarg, "--no-enable")) {
                    opts.no_enable = true;
                } else if (std.mem.eql(u8, iarg, "--no-start")) {
                    opts.no_start = true;
                } else if (std.mem.eql(u8, iarg, "--user-service")) {
                    opts.user_service = true;
                } else if (std.mem.eql(u8, iarg, "--no-user-service")) {
                    opts.user_service = false;
                } else if (std.mem.eql(u8, iarg, "--scope")) {
                    const v = args.next() orelse return error.MissingArgValue;
                    opts.scope = parseScope(v) orelse {
                        cli.errors.message(stderr_writer, "invalid --scope value (expected system|user|package)");
                        return error.UnknownArgument;
                    };
                } else if (inlineOptionValue(iarg, "--scope")) |value| {
                    opts.scope = parseScope(value) orelse {
                        cli.errors.message(stderr_writer, "invalid --scope value (expected system|user|package)");
                        return error.UnknownArgument;
                    };
                } else {
                    cli.errors.unknownArgument(stderr_writer, iarg);
                    return error.UnknownArgument;
                }
            }
            opts.mappings = mapping_list.items;
            parsed_cli.install_opts = opts;
        } else if (std.mem.eql(u8, arg, "uninstall")) {
            var opts = cli.install.InstallOptions{};
            // Not deferred — items must survive into uninstall(); process exits after.
            var mapping_list = std.ArrayList([]const u8){};
            while (args.next()) |iarg| {
                if (std.mem.eql(u8, iarg, "--help") or std.mem.eql(u8, iarg, "-h")) {
                    printHelp();
                    std.process.exit(0);
                } else if (std.mem.eql(u8, iarg, "--prefix")) {
                    opts.prefix = args.next() orelse return error.MissingArgValue;
                } else if (inlineOptionValue(iarg, "--prefix")) |value| {
                    opts.prefix = value;
                } else if (std.mem.eql(u8, iarg, "--destdir")) {
                    opts.destdir = args.next() orelse return error.MissingArgValue;
                    validateDestdir(opts.destdir) catch {
                        cli.errors.message(stderr_writer, "--destdir must be an absolute path");
                        return error.UnknownArgument;
                    };
                } else if (inlineOptionValue(iarg, "--destdir")) |value| {
                    opts.destdir = value;
                    validateDestdir(opts.destdir) catch {
                        cli.errors.message(stderr_writer, "--destdir must be an absolute path");
                        return error.UnknownArgument;
                    };
                } else if (std.mem.eql(u8, iarg, "--immutable")) {
                    opts.immutable = true;
                } else if (std.mem.eql(u8, iarg, "--no-immutable")) {
                    opts.no_immutable = true;
                } else if (std.mem.eql(u8, iarg, "--mapping")) {
                    try mapping_list.append(allocator, args.next() orelse return error.MissingArgValue);
                } else if (inlineOptionValue(iarg, "--mapping")) |value| {
                    try mapping_list.append(allocator, value);
                } else if (std.mem.eql(u8, iarg, "--scope")) {
                    const v = args.next() orelse return error.MissingArgValue;
                    opts.scope = parseScope(v) orelse {
                        cli.errors.message(stderr_writer, "invalid --scope value (expected system|user|package)");
                        return error.UnknownArgument;
                    };
                } else if (inlineOptionValue(iarg, "--scope")) |value| {
                    opts.scope = parseScope(value) orelse {
                        cli.errors.message(stderr_writer, "invalid --scope value (expected system|user|package)");
                        return error.UnknownArgument;
                    };
                } else {
                    cli.errors.unknownArgument(stderr_writer, iarg);
                    return error.UnknownArgument;
                }
            }
            opts.mappings = mapping_list.items;
            parsed_cli.uninstall_opts = opts;
        } else if (std.mem.eql(u8, arg, "setup-test-udev")) {
            parsed_cli.setup_test_udev = true;
        } else if (std.mem.eql(u8, arg, "scan")) {
            parsed_cli.scan = true;
            while (args.next()) |sub_arg| {
                if (std.mem.eql(u8, sub_arg, "--help") or std.mem.eql(u8, sub_arg, "-h")) {
                    printHelp();
                    std.process.exit(0);
                } else if (std.mem.eql(u8, sub_arg, "--config-dir")) {
                    parsed_cli.scan_config_dir = args.next() orelse return error.MissingArgValue;
                } else if (inlineOptionValue(sub_arg, "--config-dir")) |value| {
                    parsed_cli.scan_config_dir = value;
                } else {
                    cli.errors.unknownArgument(stderr_writer, sub_arg);
                    return error.UnknownArgument;
                }
            }
        } else if (std.mem.eql(u8, arg, "list-mappings")) {
            parsed_cli.list_mappings = true;
            while (args.next()) |sub_arg| {
                if (std.mem.eql(u8, sub_arg, "--help") or std.mem.eql(u8, sub_arg, "-h")) {
                    printHelp();
                    std.process.exit(0);
                } else if (std.mem.eql(u8, sub_arg, "--config-dir")) {
                    parsed_cli.list_mappings_config_dir = args.next() orelse return error.MissingArgValue;
                } else if (inlineOptionValue(sub_arg, "--config-dir")) |value| {
                    parsed_cli.list_mappings_config_dir = value;
                } else if (std.mem.eql(u8, sub_arg, "--names")) {
                    parsed_cli.list_mappings_names = true;
                } else {
                    cli.errors.unknownArgument(stderr_writer, sub_arg);
                    return error.UnknownArgument;
                }
            }
        } else if (std.mem.eql(u8, arg, "--config")) {
            parsed_cli.config_path = args.next() orelse return error.MissingArgValue;
        } else if (inlineOptionValue(arg, "--config")) |value| {
            parsed_cli.config_path = value;
        } else if (std.mem.eql(u8, arg, "--config-dir")) {
            parsed_cli.config_dir = args.next() orelse return error.MissingArgValue;
        } else if (inlineOptionValue(arg, "--config-dir")) |value| {
            parsed_cli.config_dir = value;
        } else if (std.mem.eql(u8, arg, "--mapping")) {
            parsed_cli.mapping_path = args.next() orelse return error.MissingArgValue;
        } else if (inlineOptionValue(arg, "--mapping")) |value| {
            parsed_cli.mapping_path = value;
        } else if (std.mem.eql(u8, arg, "--validate")) {
            in_validate = true;
            const first = args.next() orelse return error.MissingArgValue;
            try parsed_cli.validate_files.append(allocator, first);
        } else if (inlineOptionValue(arg, "--validate")) |value| {
            in_validate = true;
            try parsed_cli.validate_files.append(allocator, value);
        } else if (std.mem.eql(u8, arg, "--pid-file")) {
            parsed_cli.pid_file = args.next() orelse return error.MissingArgValue;
        } else if (inlineOptionValue(arg, "--pid-file")) |value| {
            parsed_cli.pid_file = value;
        } else if (std.mem.eql(u8, arg, "--doc-gen")) {
            parsed_cli.doc_gen = true;
        } else if (std.mem.eql(u8, arg, "--output")) {
            parsed_cli.doc_gen_output = args.next() orelse return error.MissingArgValue;
        } else if (inlineOptionValue(arg, "--output")) |value| {
            parsed_cli.doc_gen_output = value;
        } else if (std.mem.eql(u8, arg, "reload")) {
            parsed_cli.reload = true;
            while (args.next()) |sub_arg| {
                if (std.mem.eql(u8, sub_arg, "--help") or std.mem.eql(u8, sub_arg, "-h")) {
                    printHelp();
                    std.process.exit(0);
                } else if (std.mem.eql(u8, sub_arg, "--pid")) {
                    parsed_cli.reload_pid = args.next() orelse return error.MissingArgValue;
                } else if (inlineOptionValue(sub_arg, "--pid")) |value| {
                    parsed_cli.reload_pid = value;
                } else {
                    cli.errors.unknownArgument(stderr_writer, sub_arg);
                    return error.UnknownArgument;
                }
            }
        } else if (std.mem.eql(u8, arg, "config")) {
            const sub = args.next() orelse {
                cli.errors.message(stderr_writer, "config: missing subcommand (list|init|edit|test)");
                return error.UnknownArgument;
            };
            if (isHelpFlag(sub)) {
                printConfigHelp(null);
                std.process.exit(0);
            } else if (std.mem.eql(u8, sub, "list")) {
                parsed_cli.config_cmd = .list;
            } else if (std.mem.eql(u8, sub, "init")) {
                var device: ?[]const u8 = null;
                while (args.next()) |iarg| {
                    if (isHelpFlag(iarg)) {
                        printConfigHelp("init");
                        std.process.exit(0);
                    } else if (std.mem.eql(u8, iarg, "--device")) {
                        device = args.next() orelse return error.MissingArgValue;
                    } else if (inlineOptionValue(iarg, "--device")) |value| {
                        device = value;
                    } else if (cli.config.init.isPresetArg(iarg)) {
                        cli.errors.message(stderr_writer, cli.config.init.preset_removed_message);
                        return error.UnknownArgument;
                    } else {
                        cli.errors.unknownArgument(stderr_writer, iarg);
                        return error.UnknownArgument;
                    }
                }
                parsed_cli.config_cmd = .{ .init = .{ .device = device } };
            } else if (std.mem.eql(u8, sub, "edit")) {
                const next = args.next();
                if (next) |n| {
                    if (isHelpFlag(n)) {
                        printConfigHelp("edit");
                        std.process.exit(0);
                    }
                    if (n.len > 0 and n[0] == '-') {
                        cli.errors.unknownArgument(stderr_writer, n);
                        return error.UnknownArgument;
                    }
                }
                parsed_cli.config_cmd = .{ .edit = next };
            } else if (std.mem.eql(u8, sub, "test")) {
                var test_config: ?[]const u8 = null;
                var test_mapping: ?[]const u8 = null;
                var test_raw = false;
                while (args.next()) |targ| {
                    if (isHelpFlag(targ)) {
                        printConfigHelp("test");
                        std.process.exit(0);
                    } else if (std.mem.eql(u8, targ, "--config")) {
                        test_config = args.next() orelse return error.MissingArgValue;
                    } else if (inlineOptionValue(targ, "--config")) |value| {
                        test_config = value;
                    } else if (std.mem.eql(u8, targ, "--mapping")) {
                        test_mapping = args.next() orelse return error.MissingArgValue;
                    } else if (inlineOptionValue(targ, "--mapping")) |value| {
                        test_mapping = value;
                    } else if (std.mem.eql(u8, targ, "--raw")) {
                        test_raw = true;
                    } else if (targ.len > 0 and targ[0] == '-') {
                        cli.errors.unknownArgument(stderr_writer, targ);
                        return error.UnknownArgument;
                    } else {
                        if (test_mapping != null) {
                            cli.errors.message(stderr_writer, "config test accepts at most one mapping name");
                            return error.UnknownArgument;
                        }
                        test_mapping = targ;
                    }
                }
                parsed_cli.config_cmd = .{ .@"test" = .{ .config = test_config, .mapping = test_mapping, .raw = test_raw } };
            } else {
                cli.errors.unknownSubcommand(stderr_writer, "config", sub);
                return error.UnknownArgument;
            }
        } else if (std.mem.eql(u8, arg, "output-profile")) {
            var output_profile_args: [16][]const u8 = undefined;
            var output_profile_argc: usize = 0;
            while (args.next()) |sub_arg| {
                if (isHelpFlag(sub_arg)) {
                    _ = std.posix.write(std.posix.STDOUT_FILENO, cli.output_profile.help_text) catch 0;
                    std.process.exit(0);
                }
                if (output_profile_argc >= output_profile_args.len) {
                    cli.errors.message(stderr_writer, "too many output-profile arguments");
                    return error.UnknownArgument;
                }
                output_profile_args[output_profile_argc] = sub_arg;
                output_profile_argc += 1;
            }
            parsed_cli.output_profile_cmd = cli.output_profile.parseArgs(output_profile_args[0..output_profile_argc]) catch |err| {
                switch (err) {
                    error.MissingSubcommand => cli.errors.message(stderr_writer, "output-profile requires list, select, or reset"),
                    error.MissingArgument => cli.errors.message(stderr_writer, "output-profile is missing a required argument"),
                    error.MissingDevice => cli.errors.message(stderr_writer, "output-profile select/reset requires --device <name>"),
                    error.UnknownSubcommand => cli.errors.message(stderr_writer, "unknown output-profile subcommand"),
                    error.UnexpectedArgument => cli.errors.message(stderr_writer, "unexpected output-profile argument"),
                }
                return error.UnknownArgument;
            };
        } else if (std.mem.eql(u8, arg, "switch")) {
            var name: ?[]const u8 = null;
            var device_id: ?[]const u8 = null;
            var persist = false;
            while (args.next()) |sub_arg| {
                if (std.mem.eql(u8, sub_arg, "--help") or std.mem.eql(u8, sub_arg, "-h")) {
                    printHelp();
                    std.process.exit(0);
                } else if (std.mem.eql(u8, sub_arg, "--device")) {
                    device_id = args.next() orelse return error.MissingArgValue;
                } else if (inlineOptionValue(sub_arg, "--device")) |value| {
                    device_id = value;
                } else if (std.mem.eql(u8, sub_arg, "--socket")) {
                    parsed_cli.socket_path = args.next() orelse return error.MissingArgValue;
                    parsed_cli.socket_explicit = true;
                } else if (inlineOptionValue(sub_arg, "--socket")) |value| {
                    parsed_cli.socket_path = value;
                    parsed_cli.socket_explicit = true;
                } else if (std.mem.eql(u8, sub_arg, "--persist")) {
                    persist = true;
                } else if (sub_arg[0] == '-') {
                    cli.errors.unknownArgument(stderr_writer, sub_arg);
                    return error.UnknownArgument;
                } else {
                    if (name != null) {
                        cli.errors.message(stderr_writer, "switch accepts at most one mapping name");
                        return error.UnknownArgument;
                    }
                    name = sub_arg;
                }
            }
            parsed_cli.switch_cmd = .{ .name = name, .device_id = device_id, .persist = persist };
        } else if (std.mem.eql(u8, arg, "status")) {
            parsed_cli.status_cmd = true;
            while (args.next()) |sub_arg| {
                if (std.mem.eql(u8, sub_arg, "--help") or std.mem.eql(u8, sub_arg, "-h")) {
                    printHelp();
                    std.process.exit(0);
                } else if (std.mem.eql(u8, sub_arg, "--socket")) {
                    parsed_cli.socket_path = args.next() orelse return error.MissingArgValue;
                    parsed_cli.socket_explicit = true;
                } else if (inlineOptionValue(sub_arg, "--socket")) |value| {
                    parsed_cli.socket_path = value;
                    parsed_cli.socket_explicit = true;
                } else {
                    cli.errors.unknownArgument(stderr_writer, sub_arg);
                    return error.UnknownArgument;
                }
            }
        } else if (std.mem.eql(u8, arg, "doctor")) {
            parsed_cli.doctor_cmd = true;
            while (args.next()) |sub_arg| {
                if (std.mem.eql(u8, sub_arg, "--help") or std.mem.eql(u8, sub_arg, "-h")) {
                    printHelp();
                    std.process.exit(0);
                } else if (std.mem.eql(u8, sub_arg, "--socket")) {
                    parsed_cli.socket_path = args.next() orelse return error.MissingArgValue;
                    parsed_cli.socket_explicit = true;
                } else if (inlineOptionValue(sub_arg, "--socket")) |value| {
                    parsed_cli.socket_path = value;
                    parsed_cli.socket_explicit = true;
                } else {
                    cli.errors.unknownArgument(stderr_writer, sub_arg);
                    return error.UnknownArgument;
                }
            }
        } else if (std.mem.eql(u8, arg, "devices")) {
            parsed_cli.devices_cmd = true;
            while (args.next()) |sub_arg| {
                if (std.mem.eql(u8, sub_arg, "--help") or std.mem.eql(u8, sub_arg, "-h")) {
                    printHelp();
                    std.process.exit(0);
                } else if (std.mem.eql(u8, sub_arg, "--socket")) {
                    parsed_cli.socket_path = args.next() orelse return error.MissingArgValue;
                    parsed_cli.socket_explicit = true;
                } else if (inlineOptionValue(sub_arg, "--socket")) |value| {
                    parsed_cli.socket_path = value;
                    parsed_cli.socket_explicit = true;
                } else {
                    cli.errors.unknownArgument(stderr_writer, sub_arg);
                    return error.UnknownArgument;
                }
            }
        } else if (std.mem.eql(u8, arg, "dump")) {
            // Collect remaining args into a small buffer for parseDumpFromSlice.
            var dump_args: [16][]const u8 = undefined;
            var dump_argc: usize = 0;
            while (args.next()) |da| {
                if (std.mem.eql(u8, da, "--help") or std.mem.eql(u8, da, "-h")) {
                    printHelp();
                    std.process.exit(0);
                }
                if (dump_argc >= dump_args.len) {
                    cli.errors.message(stderr_writer, "too many dump arguments");
                    return error.UnknownArgument;
                }
                dump_args[dump_argc] = da;
                dump_argc += 1;
            }
            const result = parseDumpFromSlice(dump_args[0..dump_argc]) catch |err| switch (err) {
                error.MissingSubcommand => {
                    cli.errors.message(stderr_writer, "dump requires a subcommand: enable, disable, status, export, clear");
                    return error.UnknownArgument;
                },
                error.MissingArgValue => {
                    cli.errors.message(stderr_writer, "dump: missing value for option (expected an argument after --period, --socket, or -o)");
                    return error.UnknownArgument;
                },
                error.UnknownArgument => {
                    cli.errors.message(stderr_writer, "unknown dump argument");
                    return error.UnknownArgument;
                },
            };
            parsed_cli.dump_cmd = result.cmd;
            parsed_cli.dump_period = result.period;
            parsed_cli.dump_output_path = result.output_path;
            if (result.socket_path) |sp| {
                parsed_cli.socket_path = sp;
                parsed_cli.socket_explicit = true;
            }
        } else {
            cli.errors.unknownArgument(stderr_writer, arg);
            return error.UnknownArgument;
        }
    }
    return parsed_cli;
}

fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

fn printConfigHelp(sub: ?[]const u8) void {
    const text = if (sub) |s| blk: {
        if (std.mem.eql(u8, s, "init"))
            break :blk config_init_help;
        if (std.mem.eql(u8, s, "edit"))
            break :blk config_edit_help;
        if (std.mem.eql(u8, s, "test"))
            break :blk config_test_help;
        break :blk config_group_help;
    } else config_group_help;
    _ = std.posix.write(std.posix.STDOUT_FILENO, text) catch 0;
}

const config_init_help =
    \\Usage: padctl config init [--device <name>]
    \\
    \\Interactively create a mapping in ~/.config/padctl/mappings/.
    \\  --device <name>   Skip the device selection prompt
    \\
;

const config_edit_help =
    \\Usage: padctl config edit [name]
    \\
    \\Open a mapping in $VISUAL/$EDITOR; validate on exit.
    \\Omit the name to pick from discovered mappings.
    \\
;

const config_test_help =
    \\Usage: padctl config test [--config <path>] [--mapping <path>] [--raw]
    \\
    \\Live input preview decoded into named button/axis events (Ctrl-C to exit).
    \\  --config <path>    Device config to decode input (default: auto-detect)
    \\  --mapping <path>   Mapping to apply for display
    \\  --raw              Show raw report bytes instead of decoded events
    \\
;

const config_group_help =
    \\Usage: padctl config <list|init|edit|test>
    \\
    \\  list           List XDG-layer device and mapping configs
    \\  init           Interactively create a mapping
    \\  edit [name]    Open a mapping in $VISUAL/$EDITOR
    \\  test           Live input preview decoded into named events
    \\
    \\Run 'padctl config <subcommand> --help' for details.
    \\
;

fn printHelp() void {
    _ = std.posix.write(std.posix.STDOUT_FILENO, help_text) catch 0;
}

pub const help_text =
    \\Usage: padctl [options]
    \\       padctl install [--prefix /usr] [--immutable] [--scope system|user|package] [--mapping <name>...]
    \\       padctl uninstall [--prefix /usr] [--immutable] [--scope system|user|package] [--mapping <name>...]
    \\       padctl scan [--config-dir <dir>]
    \\       padctl list-mappings [--config-dir <dir>] [--names]
    \\       padctl reload [--pid <pid>]
    \\       padctl switch <name> [--device <id>] [--socket <path>]
    \\       padctl output-profile list [--device <name>]
    \\       padctl output-profile select <profile> --device <name>
    \\       padctl output-profile reset --device <name>
    \\       padctl status [--socket <path>]
    \\       padctl devices [--socket <path>]
    \\       padctl doctor [--socket <path>]
    \\       padctl dump <enable|disable|status|export|clear>
    \\       padctl config <list|init|edit|test>
    \\
    \\Subcommands:
    \\  install               Install binary, service, udev rules, and device configs
    \\    --prefix <dir>      Installation prefix (default: /usr)
    \\    --destdir <dir>     Staging root for package builds (default: "")
    \\    --immutable         Use immutable OS file placement (/etc/ for systemd+udev)
    \\    --no-immutable      Force standard install even on detected immutable OS
    \\    --mapping <name>    Install a mapping config to /etc/padctl/mappings/ (repeatable)
    \\    --force-mapping     Overwrite existing mapping files
    \\    --force-binding     Overwrite device bindings in /etc/padctl/config.toml
    \\    --user-service      Force user-scope install (~/.config/systemd/user/)
    \\    --no-user-service   Skip user-service enable/start (even under sudo)
    \\    --no-enable         Skip systemctl enable
    \\    --no-start          Skip systemctl start
    \\    --scope <scope>     Installation scope: system, user, or package
    \\  uninstall             Remove installed files, stop and disable service
    \\    --prefix <dir>      Installation prefix (default: /usr)
    \\    --destdir <dir>     Staging root for package builds (default: "")
    \\    --no-immutable      Force standard uninstall even on detected immutable OS
    \\    --immutable         Also remove immutable-specific files from /etc/
    \\    --mapping <name>    Remove a specific mapping from /etc/padctl/mappings/ (repeatable)
    \\    --scope <scope>     Uninstallation scope: system, user, or package
    \\  scan                  List connected HID devices and config match status
    \\    --config-dir <dir>  Search for device configs here (default: XDG paths)
    \\  list-mappings         List discovered mapping profiles from XDG paths
    \\    --config-dir <dir>  Also show device-specific mappings from this directory
    \\    --names             Print mapping names only, one per line
    \\  reload [--pid <pid>]  Reload device configs; verifies via the control socket (SIGHUP fallback)
    \\  switch [name]         Switch mapping (omit name to re-apply from user config)
    \\    --persist           Copy mapping + config to /etc/padctl/ (survives reboot, uses sudo)
    \\    --device <id>       Apply only to specific device
    \\    --socket <path>     Socket path (default: $XDG_RUNTIME_DIR/padctl.sock or /run/padctl/padctl.sock)
    \\  output-profile        List or persist a device output profile
    \\    list                Show final backend, protocol, and stick range
    \\    select <profile>    Select an exact profile for a device name
    \\    reset               Clear the per-device selection
    \\    --device <name>     Device name (case-insensitive; select/reset require it)
    \\  status                Show daemon status (current mapping, devices)
    \\    --socket <path>     Socket path (default: $XDG_RUNTIME_DIR/padctl.sock or /run/padctl/padctl.sock)
    \\  doctor                Print self-contained diagnostic (daemon/device/hidraw/scope)
    \\    --socket <path>     Socket path (default: $XDG_RUNTIME_DIR/padctl.sock or /run/padctl/padctl.sock)
    \\  devices               List connected devices via daemon
    \\    --socket <path>     Socket path (default: $XDG_RUNTIME_DIR/padctl.sock or /run/padctl/padctl.sock)
    \\  dump enable           Turn on diagnostic logging (persists across reboots)
    \\  dump disable          Turn off diagnostic logging (default)
    \\  dump status           Show dump state, flight recorder buffer, log path, size, and time span
    \\  dump export           Export filtered logs to stdout or file
    \\    --period <duration> Time window: Nm, Nh, or Nd (default: 1d)
    \\    -o <path>           Write to file instead of stdout
    \\  dump clear            Delete all log files (interactive confirmation)
    \\  config list           List XDG-layer device and mapping configs
    \\  config init           Interactively create a mapping in ~/.config/padctl/mappings/
    \\    --device <name>     Skip device selection prompt
    \\  config edit [name]    Open mapping in $VISUAL/$EDITOR; validate on exit
    \\  config test [mapping] Live input preview decoded into named button/axis events (Ctrl-C to exit)
    \\                        [mapping] is a profile name (resolved like switch) or a path with '/'
    \\                        Decoding supports hidraw devices only; vendor-class (libusb) devices show raw bytes
    \\    --config <path>     Device config to decode input (default: auto-detect from XDG device dirs)
    \\    --mapping <path>    Mapping to apply for display
    \\    --raw               Show raw report bytes instead of decoded events
    \\
    \\Options:
    \\  --config <path>     Device config TOML file (required to run)
    \\  --config-dir <dir>  Glob *.toml in dir; discover all matching devices
    \\  --mapping <path>    Mapping config TOML file (optional)
    \\  --validate <path>   Validate device or mapping config and exit (returns 0/1)
    \\  --pid-file <path>   Write PID to file on start, remove on exit
    \\  --doc-gen           Generate Markdown device reference from --config path
    \\  --output <dir>      Output directory for --doc-gen (default: docs/src/devices)
    \\  --help, -h          Show this help
    \\  --version, -V       Show version
    \\
    \\Companion tools:
    \\  padctl-capture        Record a device's HID reports and emit a starter devices/*.toml
    \\                        (run `padctl-capture --help`; see "Adding a new device" in the docs)
    \\
;

fn writePidFile(path: []const u8) void {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}\n", .{std.os.linux.getpid()}) catch return;
    var f = std.fs.createFileAbsolute(path, .{ .truncate = true }) catch return;
    defer f.close();
    _ = f.writeAll(s) catch {};
}

fn deletePidFile(path: []const u8) void {
    std.fs.deleteFileAbsolute(path) catch {};
}

fn runFromDir(allocator: std.mem.Allocator, dir_path: []const u8, pid_file: ?[]const u8) void {
    var sup = Supervisor.init(allocator) catch |err| {
        if (err == error.AlreadyRunning) {
            std.log.err("another padctl daemon is already running", .{});
            std.process.exit(1);
        }
        std.log.err("failed to init supervisor: {}", .{err});
        std.process.exit(1);
    };
    defer sup.deinit();

    sup.startFromDir(dir_path) catch |err| {
        std.log.err("failed to scan config dir '{s}': {}", .{ dir_path, err });
        std.process.exit(1);
    };

    if (sup.managed.items.len == 0) {
        std.log.info("no devices found in '{s}', waiting for hot-plug", .{dir_path});
    }

    if (pid_file) |pf| writePidFile(pf);
    defer if (pid_file) |pf| deletePidFile(pf);

    sup.serve(dir_path);
}

fn runFromDirs(allocator: std.mem.Allocator, dirs: []const []const u8, pid_file: ?[]const u8) void {
    var sup = Supervisor.init(allocator) catch |err| {
        if (err == error.AlreadyRunning) {
            std.log.err("another padctl daemon is already running", .{});
            std.process.exit(1);
        }
        std.log.err("failed to init supervisor: {}", .{err});
        std.process.exit(1);
    };
    defer sup.deinit();

    sup.startFromDirs(dirs);

    if (sup.managed.items.len == 0) {
        std.log.info("no devices found in config dirs, waiting for hot-plug", .{});
    }

    if (pid_file) |pf| writePidFile(pf);
    defer if (pid_file) |pf| deletePidFile(pf);

    sup.serveMulti(dirs);
}

const DirectPhysicalCandidate = struct {
    interface_id: u8,
    physical_path: []const u8,
};

fn directNeedsStablePhysicalIdentity(cfg: *const config.device.DeviceConfig) bool {
    const out = cfg.output orelse return false;
    return std.mem.eql(u8, out.backend, "uhid") and
        std.mem.eql(u8, out.protocol, "dualsense-edge-usb");
}

fn requireDirectInterfaceId(interface_id: ?u8) error{UnstablePhysicalIdentity}!u8 {
    return interface_id orelse error.UnstablePhysicalIdentity;
}

fn directInterfaceDeclared(interfaces: []const config.device.InterfaceConfig, interface_id: u8) bool {
    return for (interfaces) |interface| {
        if (interface.id == interface_id) break true;
    } else false;
}

fn selectUniqueDirectPhysicalKey(
    allocator: std.mem.Allocator,
    interfaces: []const config.device.InterfaceConfig,
    candidates: []const DirectPhysicalCandidate,
) ![]u8 {
    var selected: ?[]const u8 = null;
    for (candidates) |candidate| {
        if (!directInterfaceDeclared(interfaces, candidate.interface_id)) continue;

        if (candidate.physical_path.len == 0 or std.fs.path.isAbsolute(candidate.physical_path))
            return error.UnstablePhysicalIdentity;
        if (selected) |existing| {
            // Several declared interfaces on one controller are expected.
            if (!std.mem.eql(u8, existing, candidate.physical_path))
                return error.AmbiguousPhysicalDevices;
        } else {
            selected = candidate.physical_path;
        }
    }
    return allocator.dupe(u8, selected orelse return error.NoMatchingPhysicalDevice);
}

/// The first identity (device, then variants) with a hidraw node present,
/// else the device itself.
fn pluggedIdentity(allocator: std.mem.Allocator, cfg: *const config.device.DeviceConfig) config.device.DeviceConfig {
    for (0..config.device.identityCount(cfg)) |i| {
        const id = config.device.identityAt(cfg, i);
        const vid = std.math.cast(u16, id.device.vid) orelse continue;
        const pid = std.math.cast(u16, id.device.pid) orelse continue;
        const found = io.hidraw.HidrawDevice.discoverAll(allocator, vid, pid) catch continue;
        defer {
            for (found) |path| allocator.free(path);
            allocator.free(found);
        }
        if (found.len > 0) return id;
    }
    return config.device.identityAt(cfg, 0);
}

/// Resolve the single-config native route's stable identity before
/// DeviceInstance opens/claims any interface. A direct invocation cannot
/// choose between two controllers with the same VID:PID, so ambiguity fails
/// closed and directs the user to supervisor mode instead.
fn resolveDirectNativePhysicalKey(
    allocator: std.mem.Allocator,
    cfg: *const config.device.DeviceConfig,
) ![]u8 {
    const vid: u16 = @intCast(cfg.device.vid);
    const pid: u16 = @intCast(cfg.device.pid);
    const paths = try io.hidraw.HidrawDevice.discoverAll(allocator, vid, pid);
    defer {
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    }

    var candidates: std.ArrayList(DirectPhysicalCandidate) = .{};
    defer {
        for (candidates.items) |candidate| allocator.free(candidate.physical_path);
        candidates.deinit(allocator);
    }
    for (paths) |path| {
        // Every matching VID:PID node must be classifiable. Silently dropping
        // one could hide a second physical controller and turn ambiguity into
        // a false unique match.
        const interface_id = try requireDirectInterfaceId(io.hidraw.readInterfaceId(path));
        // Mirror supervisor filtering, but do it before readPhysicalPath so an
        // unrelated interface's incomplete sysfs metadata cannot block the
        // declared device route.
        if (!directInterfaceDeclared(cfg.device.interface, interface_id)) continue;
        const physical_path = try io.hidraw.readPhysicalPath(allocator, path);
        candidates.append(allocator, .{
            .interface_id = interface_id,
            .physical_path = physical_path,
        }) catch |err| {
            allocator.free(physical_path);
            return err;
        };
    }
    return selectUniqueDirectPhysicalKey(allocator, cfg.device.interface, candidates.items);
}

test "direct native identity accepts several declared interfaces on one physical controller" {
    const allocator = std.testing.allocator;
    const interfaces = [_]config.device.InterfaceConfig{
        .{ .id = 1, .class = "vendor" },
        .{ .id = 3, .class = "suppress" },
    };
    const candidates = [_]DirectPhysicalCandidate{
        .{ .interface_id = 1, .physical_path = "usb-0000:10:00.0-3" },
        .{ .interface_id = 3, .physical_path = "usb-0000:10:00.0-3" },
    };
    const key = try selectUniqueDirectPhysicalKey(allocator, &interfaces, &candidates);
    defer allocator.free(key);
    try std.testing.expectEqualStrings("usb-0000:10:00.0-3", key);
}

test "direct native identity rejects two physical controllers" {
    const interfaces = [_]config.device.InterfaceConfig{.{ .id = 1, .class = "vendor" }};
    const candidates = [_]DirectPhysicalCandidate{
        .{ .interface_id = 1, .physical_path = "usb-port-a" },
        .{ .interface_id = 1, .physical_path = "usb-port-b" },
    };
    try std.testing.expectError(
        error.AmbiguousPhysicalDevices,
        selectUniqueDirectPhysicalKey(std.testing.allocator, &interfaces, &candidates),
    );
}

test "direct native identity rejects no declared-interface candidate" {
    const interfaces = [_]config.device.InterfaceConfig{.{ .id = 1, .class = "vendor" }};
    try std.testing.expect(directInterfaceDeclared(&interfaces, 1));
    try std.testing.expect(!directInterfaceDeclared(&interfaces, 2));
    const candidates = [_]DirectPhysicalCandidate{.{ .interface_id = 2, .physical_path = "usb-port-a" }};
    try std.testing.expectError(
        error.NoMatchingPhysicalDevice,
        selectUniqueDirectPhysicalKey(std.testing.allocator, &interfaces, &candidates),
    );
}

test "direct native identity rejects matching path with missing interface metadata" {
    try std.testing.expectError(error.UnstablePhysicalIdentity, requireDirectInterfaceId(null));
    try std.testing.expectEqual(@as(u8, 3), try requireDirectInterfaceId(3));
}

test "direct native identity rejects absolute hidraw fallback" {
    const interfaces = [_]config.device.InterfaceConfig{.{ .id = 1, .class = "vendor" }};
    const candidates = [_]DirectPhysicalCandidate{.{ .interface_id = 1, .physical_path = "/dev/hidraw12" }};
    try std.testing.expectError(
        error.UnstablePhysicalIdentity,
        selectUniqueDirectPhysicalKey(std.testing.allocator, &interfaces, &candidates),
    );
}

test "direct native identity resolution is native Edge only" {
    const allocator = std.testing.allocator;
    const interfaces = [_]config.device.InterfaceConfig{.{ .id = 1, .class = "vendor" }};
    var cfg = config.device.DeviceConfig{
        .device = .{ .name = "test", .vid = 1, .pid = 2, .interface = &interfaces },
        .report = &.{},
        .output = .{ .backend = "uhid", .protocol = "dualsense-edge-usb" },
    };
    try std.testing.expect(directNeedsStablePhysicalIdentity(&cfg));

    cfg.output.?.protocol = "generic";
    try std.testing.expect(!directNeedsStablePhysicalIdentity(&cfg));
    cfg.output.?.backend = "uinput";
    cfg.output.?.protocol = "dualsense-edge-usb";
    try std.testing.expect(!directNeedsStablePhysicalIdentity(&cfg));
    cfg.output = null;
    try std.testing.expect(!directNeedsStablePhysicalIdentity(&cfg));

    var vader = try config.device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer vader.deinit();
    try std.testing.expect(!directNeedsStablePhysicalIdentity(&vader.value));
    try std.testing.expect(config.device.selectOutputProfile(&vader.value, "dualsense-edge-native"));
    try std.testing.expect(directNeedsStablePhysicalIdentity(&vader.value));
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var parsed = parseArgs(allocator) catch |err| {
        // parseArgs already printed a plain message for named errors. The bare
        // `orelse return MissingArgValue` sites carry no context, so print a
        // generic hint here rather than dumping help via the log formatter.
        if (err == error.MissingArgValue)
            cli.errors.message(stderr_writer, "missing value for an option");
        std.process.exit(1);
    };
    defer parsed.deinit();

    var sock_path_buf: [256]u8 = undefined;
    if (!parsed.socket_explicit) {
        parsed.socket_path = cli.socket_client.resolveSocketPath(&sock_path_buf);
    }

    // install subcommand
    if (parsed.install_opts) |opts| {
        cli.install.run(allocator, opts) catch |err| {
            reportScopeOrLog(err, "install");
            std.process.exit(1);
        };
        std.process.exit(0);
    }

    // uninstall subcommand
    if (parsed.uninstall_opts) |opts| {
        cli.install.uninstall(allocator, opts) catch |err| {
            reportScopeOrLog(err, "uninstall");
            std.process.exit(1);
        };
        std.process.exit(0);
    }

    // setup-test-udev: write udev rule for UHID test devices and reload
    if (parsed.setup_test_udev) {
        cli.install.setupTestUdev();
        std.process.exit(0);
    }

    // scan subcommand
    if (parsed.scan) {
        if (parsed.scan_config_dir) |dir| {
            const dirs = [_][]const u8{dir};
            cli.scan.run(allocator, &dirs, parsed.socket_path, stdout_writer) catch |err| {
                std.log.err("scan failed: {}", .{err});
                std.process.exit(1);
            };
        } else {
            const dirs = config.paths.resolveDeviceConfigDirs(allocator) catch |err| {
                std.log.err("failed to resolve XDG config dirs: {}", .{err});
                std.process.exit(1);
            };
            defer config.paths.freeConfigDirs(allocator, dirs);
            cli.scan.run(allocator, dirs, parsed.socket_path, stdout_writer) catch |err| {
                std.log.err("scan failed: {}", .{err});
                std.process.exit(1);
            };
        }
        std.process.exit(0);
    }

    // list-mappings subcommand
    if (parsed.list_mappings) {
        const result = if (parsed.list_mappings_names)
            cli.list_mappings.runNames(allocator, parsed.list_mappings_config_dir, stdout_writer)
        else
            cli.list_mappings.run(allocator, parsed.list_mappings_config_dir, stdout_writer);
        result catch |err| {
            std.log.err("list-mappings failed: {}", .{err});
            std.process.exit(1);
        };
        std.process.exit(0);
    }

    // reload subcommand
    if (parsed.reload) {
        cli.reload.run(allocator, parsed.reload_pid, parsed.socket_path, stdout_writer, stderr_writer) catch |err| {
            std.log.err("reload failed: {}", .{err});
            std.process.exit(1);
        };
        std.process.exit(0);
    }

    // dump subcommand
    if (parsed.dump_cmd) |dump_action| {
        // dump status: show state + log stats, exit.
        if (dump_action == .status) {
            cli.dump.runStatus(allocator, parsed.socket_path, stdout_writer, stderr_writer);
            std.process.exit(0);
        }

        // dump clear: show stats, prompt, delete.
        if (dump_action == .clear) {
            cli.dump.runClear(allocator, stdout_writer, stderr_writer);
            std.process.exit(0);
        }

        // dump export: filter and output logs, exit.
        if (dump_action == .@"export") {
            cli.dump.runExport(allocator, parsed.socket_path, parsed.dump_period, parsed.dump_output_path, stdout_writer, stderr_writer);
            std.process.exit(0);
        }

        const enable = dump_action == .enable;
        var config_written = false;
        // Malformed user config blocks the persistence chain: user_config.load()
        // refuses to fall through to the system config when the user file is
        // broken, so writing only the system file would not actually take effect
        // on the next daemon restart. Track this and refuse to claim persistence.
        var user_config_blocks_fallback = false;

        // Write to user config first (no sudo needed).
        const cfgpaths = config.paths;
        if (cfgpaths.userConfigDir(allocator)) |user_dir| {
            defer allocator.free(user_dir);
            if (cli.dump.writeDiagnosticsConfig(allocator, user_dir, enable)) {
                config_written = true;
            } else |err| {
                if (err == error.MalformedConfig) {
                    user_config_blocks_fallback = true;
                    stderr_writer.writeAll("error: user config.toml is malformed — fix or remove it before enabling dump persistence\n") catch {};
                } else {
                    std.log.warn("could not write user config: {}", .{err});
                }
            }
        } else |_| {}

        // System config: write to a temp file, then sudo cp to /etc/padctl/.
        // Direct write fails without root (AccessDenied).
        const sys_dir = cfgpaths.systemConfigDir();
        if (user_config_blocks_fallback) {
            // Skip system write entirely regardless of privilege: the daemon
            // won't read it because user_config.load() stops on MalformedConfig
            // in the user file and refuses to fall through to the system file.
            stderr_writer.writeAll("info: skipping system config write — broken user config would mask it\n") catch {};
        } else if (std.os.linux.getuid() == 0) {
            // Already root — write directly.
            if (cli.dump.writeDiagnosticsConfig(allocator, sys_dir, enable)) {
                config_written = true;
            } else |err| {
                if (err == error.MalformedConfig) {
                    stderr_writer.writeAll("error: system config.toml is malformed — fix or remove it\n") catch {};
                } else {
                    std.log.warn("could not write system config: {}", .{err});
                }
            }
        } else {
            // Non-root: write to a unique temp dir (avoids symlink/TOCTOU on
            // a shared /tmp path), sudo cp to system path, then cleanup.
            if (makeTempDir(allocator)) |tmp_dir| {
                defer {
                    // Best-effort cleanup of the temp dir tree.
                    std.fs.deleteTreeAbsolute(tmp_dir) catch {};
                    allocator.free(tmp_dir);
                }
                // Seed tmp_dir with the existing system config (if any)
                // BEFORE writeDiagnosticsConfig runs. writeDiagnosticsConfig
                // reads {dir}/config.toml to preserve [[device]] entries;
                // without the seed it would write a [diagnostics]-only file
                // to tmp_dir, and the sudo cp below would erase any bindings
                // in /etc/padctl/config.toml. /etc/padctl/config.toml is
                // typically world-readable (mode 0644) so no sudo is
                // required to read it; best-effort silent-skip when the
                // file is absent or unreadable.
                {
                    const sys_src = std.fmt.allocPrint(allocator, "{s}/config.toml", .{sys_dir}) catch null;
                    defer if (sys_src) |p| allocator.free(p);
                    const tmp_seed = std.fmt.allocPrint(allocator, "{s}/config.toml", .{tmp_dir}) catch null;
                    defer if (tmp_seed) |p| allocator.free(p);
                    if (sys_src != null and tmp_seed != null) {
                        copyFileBestEffort(sys_src.?, tmp_seed.?) catch {};
                    }
                }
                if (cli.dump.writeDiagnosticsConfig(allocator, tmp_dir, enable)) {
                    const tmp_src = std.fmt.allocPrint(allocator, "{s}/config.toml", .{tmp_dir}) catch null;
                    defer if (tmp_src) |s| allocator.free(s);
                    const sys_dst = std.fmt.allocPrint(allocator, "{s}/config.toml", .{sys_dir}) catch null;
                    defer if (sys_dst) |b| allocator.free(b);
                    if (tmp_src != null and sys_dst != null) {
                        if (runSudoMkdir(allocator, sys_dir, stderr_writer)) {
                            if (runSudoCopy(allocator, tmp_src.?, sys_dst.?, stderr_writer)) {
                                config_written = true;
                            }
                        }
                    }
                } else |err| {
                    if (err == error.MalformedConfig) {
                        stderr_writer.writeAll("error: system config.toml is malformed — fix or remove it\n") catch {};
                    } else {
                        std.log.warn("could not write system config: {}", .{err});
                    }
                }
            } else |err| {
                std.log.warn("could not create temp dir for config write: {}", .{err});
            }
        }

        // Send IPC to running daemon (best-effort).
        var ipc_ok = false;
        const ipc_cmd: []const u8 = if (enable) "DUMP ON\n" else "DUMP OFF\n";
        if (cli.socket_client.connectToSocket(parsed.socket_path)) |sock_fd| {
            defer std.posix.close(sock_fd);
            var resp_buf: [64]u8 = undefined;
            if (cli.socket_client.sendCommand(sock_fd, ipc_cmd, &resp_buf)) |resp| {
                _ = stdout_writer.write(resp) catch {};
                ipc_ok = true;
            } else |_| {
                stderr_writer.writeAll("warning: daemon did not respond\n") catch {};
            }
        } else |_| {
            if (config_written) {
                stderr_writer.writeAll("info: daemon not running; config written, will apply on next start\n") catch {};
            }
        }

        if (!config_written and !ipc_ok) {
            stderr_writer.writeAll("error: could not persist or apply dump setting\n") catch {};
            std.process.exit(1);
        }
        if (!config_written and user_config_blocks_fallback) {
            // IPC may have succeeded (live-only apply), but the setting will
            // be lost on next daemon restart. Surface this loudly so users
            // don't assume the toggle is durable.
            stderr_writer.writeAll("warning: dump setting was NOT persisted across restarts — fix the malformed user config.toml first\n") catch {};
        }
        std.process.exit(0);
    }

    // output-profile only persists user config; it never requests a reload.
    // A daemon not watching that user file needs a later reload/restart.
    if (parsed.output_profile_cmd) |action| {
        std.process.exit(cli.output_profile.run(allocator, action, stdout_writer, stderr_writer));
    }

    // switch subcommand
    if (parsed.switch_cmd) |sw| {
        // Resolve the mapping name: either explicit or from user config.
        const mapping_name: []const u8 = sw.name orelse blk: {
            // Bare `padctl switch --device` is ambiguous: resolveDefaultMapping
            // can't target a specific device. Require an explicit mapping name.
            if (sw.device_id != null) {
                stderr_writer.writeAll("error: provide a mapping name when using --device\n") catch {};
                stderr_writer.writeAll("  usage: padctl switch <name> --device <id>\n") catch {};
                std.process.exit(1);
            }
            // Bare `padctl switch` — read default_mapping from user config.
            // With multiple connected controllers, resolves against the first
            // device in the STATUS response.
            break :blk resolveDefaultMapping(allocator, parsed.socket_path, stderr_writer);
        };

        validateSwitchArgs(sw.persist, sw.device_id) catch {
            stderr_writer.writeAll("error: --persist with --device is not yet supported (multi-device ambiguity)\n") catch {};
            std.process.exit(1);
        };

        const outcome = cli.switch_mapping.run(allocator, mapping_name, sw.device_id, parsed.socket_path, stdout_writer, stderr_writer);
        switch (outcome) {
            .ok => {
                // Auto-save to user config so `padctl switch` (no args) can
                // restore the choice. Skipped when --device targets a specific
                // controller because we can't reliably map a hidraw id to a
                // device name without a device-keyed daemon API.
                if (sw.device_id == null) {
                    saveToUserConfig(allocator, mapping_name, parsed.socket_path, stderr_writer);
                }
                if (sw.persist) {
                    if (!persistToSystemConfig(allocator, mapping_name, parsed.socket_path, stderr_writer)) {
                        std.process.exit(1);
                    }
                }
                std.process.exit(0);
            },
            .no_devices => {
                // Named switch with no --device: persist offline for all recorded devices.
                if (sw.name != null and sw.device_id == null) {
                    const rc = persistDefaultOffline(allocator, mapping_name, stdout_writer, stderr_writer);
                    if (rc != 0) std.process.exit(rc);
                    if (sw.persist and !persistToSystemConfig(allocator, mapping_name, parsed.socket_path, stderr_writer)) {
                        std.process.exit(1);
                    }
                    std.process.exit(0);
                }
                _ = cli.error_hint.hintFor(stderr_writer, "no-devices", "");
                std.process.exit(1);
            },
            .failed => std.process.exit(1),
        }
    }

    // status subcommand
    if (parsed.status_cmd) {
        const rc = cli.status.run(allocator, parsed.socket_path, stdout_writer, stderr_writer);
        std.process.exit(rc);
    }

    // doctor subcommand
    if (parsed.doctor_cmd) {
        const rc = cli.doctor.run(allocator, parsed.socket_path, stdout_writer, stderr_writer);
        std.process.exit(rc);
    }

    // devices subcommand
    if (parsed.devices_cmd) {
        const rc = cli.devices.run(parsed.socket_path, stdout_writer, stderr_writer);
        std.process.exit(rc);
    }

    // config subcommand group
    if (parsed.config_cmd) |cmd| {
        switch (cmd) {
            .list => {
                cli.config.list.run(allocator, stdout_writer) catch |err| {
                    std.log.err("config list failed: {}", .{err});
                    std.process.exit(1);
                };
            },
            .init => |opts| {
                cli.config.init.run(allocator, opts.device) catch |err| {
                    std.log.err("config init failed: {}", .{err});
                    std.process.exit(1);
                };
            },
            .edit => |name| {
                cli.config.edit.run(allocator, name) catch |err| {
                    std.log.err("config edit failed: {}", .{err});
                    std.process.exit(1);
                };
            },
            .@"test" => |opts| {
                cli.config.@"test".run(allocator, opts.config, opts.mapping, opts.raw, stdout_writer) catch |err| {
                    std.log.err("config test failed: {}", .{err});
                    std.process.exit(1);
                };
            },
        }
        std.process.exit(0);
    }

    // --validate mode: validate one or more files and exit
    // Exit 0 = all valid, 1 = validation errors, 2 = file not found / parse error
    if (parsed.validate_files.items.len > 0) {
        var any_error = false;
        var any_parse_fail = false;
        for (parsed.validate_files.items) |path| {
            const errors = tools.validate.validateFile(path, allocator) catch |err| {
                std.log.err("{s}: {}", .{ path, err });
                any_parse_fail = true;
                continue;
            };
            defer tools.validate.freeErrors(errors, allocator);
            for (errors) |e| {
                std.log.err("{s}: {s}", .{ e.file, e.message });
                if (std.mem.indexOf(u8, e.message, "parse/schema error") != null) {
                    any_parse_fail = true;
                } else {
                    any_error = true;
                }
            }
            if (errors.len == 0) {
                _ = std.posix.write(std.posix.STDOUT_FILENO, path) catch 0;
                _ = std.posix.write(std.posix.STDOUT_FILENO, ": OK\n") catch 0;
            }
        }
        if (any_parse_fail) std.process.exit(2);
        if (any_error) std.process.exit(1);
        std.process.exit(0);
    }

    // --doc-gen mode: generate Markdown reference page(s) and exit
    if (parsed.doc_gen) {
        const path = parsed.config_path orelse {
            std.log.err("--doc-gen requires --config <path>", .{});
            std.process.exit(1);
        };
        const inputs = &[_][]const u8{path};
        tools.docgen.runDocGen(allocator, inputs, parsed.doc_gen_output) catch |err| {
            std.log.err("doc-gen failed: {}", .{err});
            std.process.exit(1);
        };
        std.process.exit(0);
    }

    // Bare invocation with no subcommand on an interactive terminal: show a
    // guide instead of silently forking a daemon. systemd starts the daemon
    // with stderr on the journal (not a TTY), so the unit keeps its behavior;
    // any explicit daemon flag (--config-dir/--config/--pid-file) does too.
    if (parsed.config_path == null and parsed.config_dir == null and
        parsed.pid_file == null and parsed.mapping_path == null and
        std.posix.isatty(std.posix.STDERR_FILENO))
    {
        const running = if (cli.socket_client.connectToSocket(parsed.socket_path)) |fd| blk: {
            std.posix.close(fd);
            break :blk true;
        } else |_| false;
        cli.errors.guide(stderr_writer, running);
        std.process.exit(0);
    }

    // Daemon mode logging: two-step init.
    // Step 1: resolve the log path so that early warnings (e.g. malformed
    // config.toml) can persist to the log file via lazy open in logFn.
    padctl_log.initPath(allocator);
    defer padctl_log.deinit();

    // Step 2: load diagnostics config. Warnings during load now persist.
    const log_opts: padctl_log.InitOptions = blk: {
        const user_cfg_mod = @import("config/user_config.zig");
        if (user_cfg_mod.load(allocator)) |pr| {
            var ucpr = pr;
            defer ucpr.deinit();
            break :blk .{
                .dump = ucpr.value.diagnostics.dump,
                .max_log_size_mb = ucpr.value.diagnostics.max_log_size_mb,
            };
        }
        break :blk .{};
    };

    // Step 3: apply config — sets rotation size, dump toggle, opens file if dump on.
    padctl_log.applyConfig(log_opts);

    std.log.info("padctl started, PID={d}, dump={}", .{ std.os.linux.getpid(), padctl_log.isEnabled() });

    // --config-dir mode: glob *.toml, discover all devices, dedup by physical path, hot-reload on SIGHUP
    if (parsed.config_dir) |dir_path| {
        if (parsed.mapping_path != null)
            std.log.warn("--mapping is ignored in daemon mode, use 'padctl switch' instead", .{});
        runFromDir(allocator, dir_path, parsed.pid_file);
        return;
    }

    // Bare invocation: XDG three-layer search — scan ALL accessible config dirs
    if (parsed.config_path == null) {
        if (parsed.mapping_path != null)
            std.log.warn("--mapping is ignored in daemon mode, use 'padctl switch' instead", .{});
        const dirs = config.paths.resolveDeviceConfigDirs(allocator) catch |err| {
            std.log.err("failed to resolve XDG config dirs: {}", .{err});
            std.process.exit(1);
        };
        defer config.paths.freeConfigDirs(allocator, dirs);

        if (dirs.len == 0) {
            std.log.err("no device config dirs found; use --config or --config-dir", .{});
            printHelp();
            std.process.exit(1);
        }

        runFromDirs(allocator, dirs, parsed.pid_file);
        return;
    }

    const config_path = parsed.config_path.?;

    var device_cfg = config.device.parseFile(allocator, config_path) catch |err| {
        std.log.err("failed to load config '{s}': {}", .{ config_path, err });
        std.process.exit(1);
    };
    defer device_cfg.deinit();
    device_cfg.value = pluggedIdentity(allocator, &device_cfg.value);

    const user_cfg_mod = @import("config/user_config.zig");
    var user_cfg_pr = user_cfg_mod.load(allocator);
    defer if (user_cfg_pr) |*pr| pr.deinit();
    if (user_cfg_pr) |*ucpr| {
        if (user_cfg_mod.findOutputProfile(ucpr, device_cfg.value.device.name)) |profile_name| {
            if (config.device.selectOutputProfile(&device_cfg.value, profile_name)) {
                std.log.info("output profile: device \"{s}\" profile \"{s}\"", .{ device_cfg.value.device.name, profile_name });
            } else {
                std.log.warn("output profile \"{s}\" for device \"{s}\" not found; using default output", .{ profile_name, device_cfg.value.device.name });
            }
        }
    }

    var mapping_pr: ?config.mapping.ParseResult = null;
    defer if (mapping_pr) |*pr| pr.deinit();
    const init_mapping: ?*const config.mapping.MappingConfig = blk: {
        if (parsed.mapping_path) |path| {
            mapping_pr = config.mapping.parseFile(allocator, path) catch |err| {
                std.log.err("failed to parse mapping '{s}': {}", .{ path, err });
                std.process.exit(1);
            };
            break :blk &mapping_pr.?.value;
        }
        // No --mapping: try user config default
        if (user_cfg_pr) |*ucpr| {
            if (user_cfg_mod.findDefaultMapping(ucpr, device_cfg.value.device.name)) |name| {
                if (config.mapping_discovery.findMapping(allocator, name) catch null) |mp| {
                    defer allocator.free(mp);
                    mapping_pr = config.mapping.parseFile(allocator, mp) catch |err| blk2: {
                        std.log.warn("failed to parse default mapping '{s}': {}", .{ mp, err });
                        break :blk2 null;
                    };
                    if (mapping_pr) |*pr| break :blk &pr.value;
                } else {
                    std.log.warn("default mapping '{s}' not found in XDG paths", .{name});
                }
            }
        }
        break :blk null;
    };

    const direct_vid: u16 = @intCast(device_cfg.value.device.vid);
    const direct_pid: u16 = @intCast(device_cfg.value.device.pid);
    const direct_phys_key: ?[]u8 = if (directNeedsStablePhysicalIdentity(&device_cfg.value))
        resolveDirectNativePhysicalKey(allocator, &device_cfg.value) catch |err| {
            switch (err) {
                error.NoMatchingPhysicalDevice => std.log.err(
                    "native output requires one matching physical device (VID={x:0>4} PID={x:0>4}), but none with a declared interface was found",
                    .{ direct_vid, direct_pid },
                ),
                error.AmbiguousPhysicalDevices => std.log.err(
                    "native output found multiple physical devices with VID={x:0>4} PID={x:0>4}; direct --config is ambiguous, use --config-dir",
                    .{ direct_vid, direct_pid },
                ),
                error.UnstablePhysicalIdentity => std.log.err(
                    "native output found a matching device but could not derive a stable physical identity; use --config-dir after sysfs settles",
                    .{},
                ),
                else => std.log.err("failed to resolve native physical identity: {}", .{err}),
            }
            std.process.exit(1);
        }
    else
        null;
    defer if (direct_phys_key) |key| allocator.free(key);

    // Generic one-shot output retains its historical null-identity counter
    // fallback. Native Edge receives the unique stable key resolved above.
    var main_uniq_counter: u16 = 1;
    var inst = DeviceInstance.init(allocator, &device_cfg.value, init_mapping, direct_phys_key, &main_uniq_counter, .{}) catch |err| {
        std.log.err("failed to init device: {}", .{err});
        std.process.exit(1);
    };
    defer inst.deinit();

    try inst.run();
}

test {
    // refAllDeclsRecursive walks nested namespaces (notably `testing_support`)
    // so any `pub const x = @import("test/...")` inside is picked up. Without
    // the `Recursive` variant, files registered only under testing_support are
    // silently dropped from `zig build test`.
    @setEvalBranchQuota(20000);
    std.testing.refAllDeclsRecursive(@This());
    _ = @import("core/rumble_scheduler.zig");
    _ = @import("io/uniq.zig");
    _ = @import("test/bugfix_regression_test.zig");
    // uhid_uniq_pairing_test is EXCLUDED: it opens /dev/uhid and triggers
    // hid_hw_open in the kernel, which can deadlock under SIGKILL/OOM (the
    // SIGTERM handler has no SIGKILL path). Run via: zig build test-uhid
    _ = @import("test/macro_gamepad_button_test.zig");
    _ = @import("test/macro_axis_dispatch_test.zig");
    _ = @import("test/macro_e2e_test.zig");
    _ = @import("test/properties/config_props.zig");
    _ = @import("test/properties/contract_props.zig");
    _ = @import("test/properties/device_specific_props.zig");
    _ = @import("test/properties/drt_props.zig");
    _ = @import("test/properties/e2e_pipeline_props.zig");
    _ = @import("test/properties/generative_mapper_props.zig");
    _ = @import("test/properties/hidraw_dedup_props.zig");
    _ = @import("test/properties/interpreter_props.zig");
    _ = @import("test/properties/ipc_props.zig");
    _ = @import("test/properties/mapper_props.zig");
    _ = @import("test/properties/metamorphic_props.zig");
    _ = @import("test/properties/negative_corpus_props.zig");
    _ = @import("test/properties/regression_corpus_props.zig");
    _ = @import("test/properties/render_props.zig");
    _ = @import("test/properties/state_props.zig");
    _ = @import("test/properties/supervisor_sm_props.zig");
    _ = @import("test/properties/transform_props.zig");
    _ = @import("test/gen/config_gen.zig");
    _ = @import("test/gen/mapper_oracle.zig");
    _ = @import("test/gen/sequence_gen.zig");
    _ = @import("test/gen/shrink.zig");
    _ = @import("test/gen/transition_id.zig");
}

test "validateDestdir: relative path is rejected" {
    try std.testing.expectError(error.RelativeDestdir, validateDestdir("relative/path"));
    try std.testing.expectError(error.RelativeDestdir, validateDestdir("subdir"));
    try std.testing.expectError(error.RelativeDestdir, validateDestdir("./subdir"));
}

test "validateDestdir: absolute path is accepted" {
    try validateDestdir("/tmp/staging");
    try validateDestdir("/");
}

test "validateDestdir: empty string is accepted (no --destdir given)" {
    try validateDestdir("");
}

test "validateSwitchArgs: persist with device_id is rejected" {
    try std.testing.expectError(error.PersistWithDevice, validateSwitchArgs(true, "hidraw0"));
}

test "validateSwitchArgs: persist without device is accepted" {
    try validateSwitchArgs(true, null);
}

test "validateSwitchArgs: device without persist is accepted" {
    try validateSwitchArgs(false, "hidraw0");
}

/// Resolve the default mapping name from the user's config.toml for the
/// currently connected device (queried from daemon STATUS). Used by bare
/// `padctl switch` (no mapping name given).
fn resolveDefaultMapping(allocator: std.mem.Allocator, socket_path: []const u8, err_writer: anytype) []const u8 {
    const socket_client = @import("cli/socket_client.zig");
    const user_config_mod = @import("config/user_config.zig");
    const paths_mod = @import("config/paths.zig");

    const fd = socket_client.connectToSocket(socket_path) catch {
        socket_client.reportConnectFailure(err_writer, socket_path);
        std.process.exit(1);
    };
    defer std.posix.close(fd);
    var resp_buf: [4096]u8 = undefined;
    const resp = socket_client.sendCommand(fd, "STATUS\n", &resp_buf) catch {
        err_writer.writeAll("error: daemon did not respond to STATUS query\n") catch {};
        std.process.exit(1);
    };
    const device_name = parseDeviceFromStatus(resp) orelse {
        err_writer.writeAll("error: no devices connected\n") catch {};
        std.process.exit(1);
    };

    // Try user config first, distinguishing malformed from absent.
    var result: user_config_mod.ParseResult = blk: {
        if (paths_mod.userConfigDir(allocator) catch null) |ud| {
            defer allocator.free(ud);
            const from_user = user_config_mod.loadFromDir(allocator, ud) catch {
                // MalformedConfig: distinct message, not "no config found".
                err_writer.writeAll("error: config.toml is malformed — fix it or pass a mapping name explicitly\n") catch {};
                err_writer.writeAll("  usage: padctl switch <name>\n") catch {};
                std.process.exit(1);
            };
            if (from_user) |r| break :blk r;
        }
        // User file absent or HOME not set; try system fallback.
        const sys_dir = paths_mod.systemConfigDir();
        const from_sys = user_config_mod.loadFromDir(allocator, sys_dir) catch null;
        break :blk from_sys orelse {
            err_writer.writeAll("error: no config.toml found; provide a mapping name explicitly\n") catch {};
            err_writer.writeAll("  usage: padctl switch <name>\n") catch {};
            std.process.exit(1);
        };
    };
    return user_config_mod.findDefaultMapping(&result, device_name) orelse {
        err_writer.print("error: no default_mapping in config.toml for device \"{s}\"\n", .{device_name}) catch {};
        err_writer.writeAll("  usage: padctl switch <name>\n") catch {};
        std.process.exit(1);
    };
}

/// Save the current mapping choice to ~/.config/padctl/config.toml so that
/// bare `padctl switch` can restore it next time.
fn canonicalMappingName(allocator: std.mem.Allocator, mapping_name: []const u8) ![]u8 {
    if (mapping_name.len == 0 or mapping_name[0] != '/')
        return allocator.dupe(u8, mapping_name);

    const base = std.fs.path.basename(mapping_name);
    if (std.mem.endsWith(u8, base, ".toml"))
        return allocator.dupe(u8, base[0 .. base.len - ".toml".len]);
    return allocator.dupe(u8, base);
}

fn saveToUserConfig(allocator: std.mem.Allocator, mapping_name: []const u8, socket_path: []const u8, _: anytype) void {
    const socket_client = @import("cli/socket_client.zig");
    const paths = @import("config/paths.zig");

    const fd = socket_client.connectToSocket(socket_path) catch return;
    defer std.posix.close(fd);
    var resp_buf: [4096]u8 = undefined;
    const resp = socket_client.sendCommand(fd, "STATUS\n", &resp_buf) catch return;
    const device_name = parseDeviceFromStatus(resp) orelse return;

    const user_dir = paths.userConfigDir(allocator) catch return;
    defer allocator.free(user_dir);

    const persisted_name = canonicalMappingName(allocator, mapping_name) catch return;
    defer allocator.free(persisted_name);

    // Ensure dir exists.
    std.fs.makeDirAbsolute(user_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return,
    };

    writeConfigToml(allocator, user_dir, device_name, persisted_name) catch {
        std.log.warn("could not save to ~/.config/padctl/config.toml (file may be malformed)", .{});
        return;
    };
}

/// Interactive --persist: confirm with user, elevate via sudo, copy mapping
/// file + config.toml to /etc/padctl/ so the binding survives reboot.
fn persistToSystemConfig(allocator: std.mem.Allocator, mapping_name: []const u8, socket_path: []const u8, err_writer: anytype) bool {
    const paths = @import("config/paths.zig");
    const mapping_discovery = @import("config/mapping_discovery.zig");

    _ = socket_path;

    // Interactive confirmation.
    err_writer.writeAll("\n--persist will copy your mapping and config to /etc/padctl/\n") catch {};
    err_writer.writeAll("so the daemon auto-applies it on every boot (requires sudo).\n") catch {};
    err_writer.writeAll("Continue? [y/N]: ") catch {};

    var input_buf: [16]u8 = undefined;
    const n = std.posix.read(std.posix.STDIN_FILENO, &input_buf) catch 0;
    const choice: u8 = if (n > 0) input_buf[0] else 'n';
    if (choice != 'y' and choice != 'Y') {
        err_writer.writeAll("Aborted.\n") catch {};
        return false;
    }

    var ok = true;

    // Ensure destination directories exist.
    if (!runSudoMkdir(allocator, "/etc/padctl/mappings", err_writer)) ok = false;

    // Copy mapping file to /etc/padctl/mappings/
    const mapping_path = mapping_discovery.findMapping(allocator, mapping_name) catch null;
    defer if (mapping_path) |p| allocator.free(p);
    if (mapping_path) |src| {
        const dst = std.fmt.allocPrint(allocator, "/etc/padctl/mappings/{s}.toml", .{mapping_name}) catch null;
        if (dst) |d| {
            defer allocator.free(d);
            if (!runSudoCopy(allocator, src, d, err_writer)) ok = false;
        } else ok = false;
    } else {
        err_writer.writeAll("warning: mapping file for '") catch {};
        err_writer.writeAll(mapping_name) catch {};
        err_writer.writeAll("' not found, skipping mapping copy\n") catch {};
        ok = false;
    }

    // Copy user config.toml to /etc/padctl/config.toml
    const user_dir = paths.userConfigDir(allocator) catch null;
    defer if (user_dir) |d| allocator.free(d);
    if (user_dir) |d| {
        const user_config = std.fmt.allocPrint(allocator, "{s}/config.toml", .{d}) catch null;
        defer if (user_config) |p| allocator.free(p);
        if (user_config) |src| {
            if (std.fs.accessAbsolute(src, .{})) |_| {
                if (!runSudoCopy(allocator, src, "/etc/padctl/config.toml", err_writer)) ok = false;
            } else |_| {
                err_writer.writeAll("warning: no user config.toml to copy\n") catch {};
                ok = false;
            }
        }
    }

    if (ok) {
        err_writer.writeAll("Mapping persisted to /etc/padctl/ (survives reboot).\n") catch {};
    } else {
        err_writer.writeAll("Persistence incomplete — check the errors above.\n") catch {};
    }
    return ok;
}

/// Copy `src` to `dst` without invoking sudo. Returns FileNotFound when
/// `src` is absent; other errors propagate. Used to seed a user-owned
/// temp dir with the current system config before calling
/// writeDiagnosticsConfig so device bindings survive the round-trip.
fn copyFileBestEffort(src: []const u8, dst: []const u8) !void {
    var sf = try std.fs.openFileAbsolute(src, .{});
    defer sf.close();
    var df = try std.fs.createFileAbsolute(dst, .{ .truncate = true });
    defer df.close();
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try sf.read(&buf);
        if (n == 0) break;
        try df.writeAll(buf[0..n]);
    }
}

fn runSudoCopy(allocator: std.mem.Allocator, src: []const u8, dst: []const u8, err_writer: anytype) bool {
    const result = exec.run(allocator, &.{ "sudo", "cp", src, dst }, .{ .stdin = .Inherit }) catch {
        err_writer.writeAll("error: failed to run sudo cp\n") catch {};
        return false;
    };
    if (!result.exitedZero()) {
        err_writer.writeAll("error: sudo cp returned non-zero\n") catch {};
        return false;
    }
    return true;
}

fn runSudoMkdir(allocator: std.mem.Allocator, dir: []const u8, err_writer: anytype) bool {
    const result = exec.run(allocator, &.{ "sudo", "mkdir", "-p", dir }, .{ .stdin = .Inherit }) catch {
        err_writer.writeAll("error: sudo mkdir failed\n") catch {};
        return false;
    };
    return result.exitedZero();
}

/// Create a unique, exclusive temp directory owned by the current user.
/// Using `mkdir` (exclusive) + random suffix avoids symlink/TOCTOU races on a
/// shared predictable path like `/tmp/padctl-dump-config`. Mode 0o700 keeps
/// the tree private even though the config.toml contents are non-sensitive.
/// Caller owns and must free the returned path.
fn makeTempDir(allocator: std.mem.Allocator) ![]u8 {
    const tmp = std.posix.getenv("TMPDIR") orelse "/tmp";
    var rand_bytes: [8]u8 = undefined;
    var attempts: u32 = 0;
    while (attempts < 16) : (attempts += 1) {
        std.crypto.random.bytes(&rand_bytes);
        const suffix = std.mem.readInt(u64, &rand_bytes, .little);
        const path = try std.fmt.allocPrint(allocator, "{s}/padctl-dump-{x}", .{ tmp, suffix });
        std.posix.mkdir(path, 0o700) catch |err| {
            allocator.free(path);
            if (err == error.PathAlreadyExists) continue;
            return err;
        };
        return path;
    }
    return error.TempDirCreationFailed;
}

/// Write a config.toml with a single device binding. Reads the existing
/// file so every section ([diagnostics], [supervisor], [chord_switch],
/// unrelated [[device]] entries) survives the round-trip; only the target
/// device's mapping is updated. Delegates to `user_config.writeAtomic` for
/// atomic .tmp+rename so a crash mid-write never truncates the live config.
fn writeConfigToml(
    allocator: std.mem.Allocator,
    dir: []const u8,
    device_name: []const u8,
    mapping_name: []const u8,
) !void {
    const user_config_mod = @import("config/user_config.zig");

    // MalformedConfig must NOT be swallowed — a broken hand-edited
    // config.toml would lose unrelated bindings if we overwrite it.
    var existing = user_config_mod.loadFromDir(allocator, dir) catch |err| switch (err) {
        error.MalformedConfig => return error.MalformedConfig,
    };
    defer if (existing) |*e| e.deinit();

    const old_devices = if (existing) |e| e.value.device else null;
    const old_count = if (old_devices) |d| d.len else 0;

    var has_target = false;
    if (old_devices) |devs| {
        for (devs) |d| {
            if (std.ascii.eqlIgnoreCase(d.name, device_name)) {
                has_target = true;
                break;
            }
        }
    }

    const new_count = if (has_target) old_count else old_count + 1;
    var new_devices = try allocator.alloc(user_config_mod.DeviceEntry, new_count);
    defer allocator.free(new_devices);

    var idx: usize = 0;
    if (old_devices) |devs| {
        for (devs) |d| {
            if (std.ascii.eqlIgnoreCase(d.name, device_name)) {
                new_devices[idx] = .{ .name = device_name, .default_mapping = mapping_name, .output_profile = d.output_profile };
            } else {
                new_devices[idx] = d;
            }
            idx += 1;
        }
    }
    if (!has_target) {
        new_devices[idx] = .{ .name = device_name, .default_mapping = mapping_name };
    }

    const cfg = user_config_mod.UserConfig{
        .version = if (existing) |e| e.value.version else null,
        .device = new_devices,
        .diagnostics = if (existing) |e| e.value.diagnostics else .{},
        .supervisor = if (existing) |e| e.value.supervisor else .{},
        .chord_switch = if (existing) |e| e.value.chord_switch else null,
    };

    const config_path = try std.fmt.allocPrint(allocator, "{s}/config.toml", .{dir});
    defer allocator.free(config_path);
    try user_config_mod.writeAtomic(allocator, config_path, &cfg);
}

/// #460: with no controller connected, record `mapping_name` as the default
/// for every device already in the user config so it applies on next connect.
/// Returns a process exit code.
fn persistDefaultOffline(allocator: std.mem.Allocator, mapping_name: []const u8, out_writer: anytype, err_writer: anytype) u8 {
    const mapping_discovery = @import("config/mapping_discovery.zig");
    const paths = @import("config/paths.zig");
    const error_hint_mod = @import("cli/error_hint.zig");

    const resolved = mapping_discovery.findMapping(allocator, mapping_name) catch null;
    defer if (resolved) |p| allocator.free(p);
    if (resolved == null) {
        _ = error_hint_mod.hintFor(err_writer, "mapping-not-found", mapping_name);
        return 1;
    }
    if (!validateMappingFileForOfflineSwitch(allocator, resolved.?, mapping_name, err_writer)) return 1;

    const user_dir = paths.userConfigDir(allocator) catch {
        err_writer.writeAll("error: could not write ~/.config/padctl/config.toml\n") catch {};
        return 1;
    };
    defer allocator.free(user_dir);

    std.fs.makeDirAbsolute(user_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => {
            err_writer.writeAll("error: could not write ~/.config/padctl/config.toml\n") catch {};
            return 1;
        },
    };

    const result = writeDefaultForOfflineConfig(allocator, user_dir, paths.systemConfigDir(), mapping_name) catch |err| switch (err) {
        error.MalformedConfig => {
            err_writer.writeAll("error: config.toml is malformed — fix or remove it first\n") catch {};
            return 1;
        },
        else => {
            err_writer.writeAll("error: could not write ~/.config/padctl/config.toml\n") catch {};
            return 1;
        },
    };

    if (result.count == 0) {
        err_writer.writeAll("warning: no controller connected and no devices recorded yet.\n") catch {};
        err_writer.writeAll("hint: connect your controller once so padctl records it, then run `padctl switch <name>` again.\n") catch {};
        return 1;
    }

    out_writer.print("set default mapping to \"{s}\" for {d} recorded device(s)\n", .{ mapping_name, result.count }) catch {};
    if (result.source == .system) {
        err_writer.writeAll("info: seeded user config from /etc/padctl/config.toml\n") catch {};
    }
    err_writer.writeAll("warning: no controller connected; it will apply when the controller is next connected.\n") catch {};
    return 0;
}

fn validateMappingFileForOfflineSwitch(
    allocator: std.mem.Allocator,
    mapping_path: []const u8,
    mapping_name: []const u8,
    err_writer: anytype,
) bool {
    const mapping_cfg = @import("config/mapping.zig");
    const error_hint_mod = @import("cli/error_hint.zig");

    var parsed_mapping = mapping_cfg.parseFile(allocator, mapping_path) catch {
        _ = error_hint_mod.hintFor(err_writer, "mapping-parse-failed", mapping_name);
        return false;
    };
    parsed_mapping.deinit();
    return true;
}

const OfflineConfigSource = enum { none, user, system };

const OfflineConfigResult = struct {
    count: usize,
    source: OfflineConfigSource,
};

fn writeDefaultForOfflineConfig(
    allocator: std.mem.Allocator,
    user_dir: []const u8,
    system_dir: []const u8,
    mapping_name: []const u8,
) !OfflineConfigResult {
    const user_config_mod = @import("config/user_config.zig");

    var user_existing = user_config_mod.loadFromDir(allocator, user_dir) catch |err| switch (err) {
        error.MalformedConfig => return error.MalformedConfig,
    };
    defer if (user_existing) |*e| e.deinit();
    if (user_existing) |*e| {
        return .{
            .count = try writeDefaultFromParsedDevices(allocator, user_dir, e, mapping_name),
            .source = .user,
        };
    }

    var system_existing = user_config_mod.loadFromDir(allocator, system_dir) catch |err| switch (err) {
        error.MalformedConfig => return error.MalformedConfig,
    };
    defer if (system_existing) |*e| e.deinit();
    if (system_existing) |*e| {
        return .{
            .count = try writeDefaultFromParsedDevices(allocator, user_dir, e, mapping_name),
            .source = .system,
        };
    }

    return .{ .count = 0, .source = .none };
}

/// Set default_mapping = mapping_name for ALL recorded [[device]] entries in
/// {dir}/config.toml, preserving every other section. Returns the count of
/// entries updated (0 when none recorded). Pure w.r.t. XDG — unit-testable.
fn writeDefaultForAllDevices(allocator: std.mem.Allocator, dir: []const u8, mapping_name: []const u8) !usize {
    const user_config_mod = @import("config/user_config.zig");

    var existing = user_config_mod.loadFromDir(allocator, dir) catch |err| switch (err) {
        error.MalformedConfig => return error.MalformedConfig,
    };
    defer if (existing) |*e| e.deinit();

    if (existing) |*e| {
        return writeDefaultFromParsedDevices(allocator, dir, e, mapping_name);
    }
    return 0;
}

fn writeDefaultFromParsedDevices(
    allocator: std.mem.Allocator,
    dir: []const u8,
    existing: anytype,
    mapping_name: []const u8,
) !usize {
    const user_config_mod = @import("config/user_config.zig");

    const devs = existing.value.device orelse return 0;
    if (devs.len == 0) return 0;
    const new_devices = try allocator.alloc(user_config_mod.DeviceEntry, devs.len);
    defer allocator.free(new_devices);

    for (devs, 0..) |d, i| {
        new_devices[i] = .{ .name = d.name, .default_mapping = mapping_name, .output_profile = d.output_profile };
    }

    const cfg = user_config_mod.UserConfig{
        .version = existing.value.version,
        .device = new_devices,
        .diagnostics = existing.value.diagnostics,
        .supervisor = existing.value.supervisor,
        .chord_switch = existing.value.chord_switch,
    };

    const config_path = try std.fmt.allocPrint(allocator, "{s}/config.toml", .{dir});
    defer allocator.free(config_path);
    try user_config_mod.writeAtomic(allocator, config_path, &cfg);

    return devs.len;
}

fn parseDeviceFromStatus(resp: []const u8) ?[]const u8 {
    // Format: "STATUS device=NAME state=active\n"
    const prefix = "STATUS device=";
    var it = std.mem.splitScalar(u8, resp, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) {
            const rest = line[prefix.len..];
            if (std.mem.indexOf(u8, rest, " state=")) |end| {
                return rest[0..end];
            }
        }
    }
    return null;
}

/// Parse dump subcommand and options from an argument slice. Testable
/// variant of the inline dump-parsing block in parseArgs.
pub fn parseDumpFromSlice(args: []const []const u8) !struct {
    cmd: ?DumpAction = null,
    period: []const u8 = "1d",
    output_path: ?[]const u8 = null,
    socket_path: ?[]const u8 = null,
} {
    var result: @TypeOf(parseDumpFromSlice(args) catch unreachable) = .{};
    // Distinct errors so the caller can produce accurate messages: missing
    // the `dump <sub>` token is not the same as a trailing flag with no value.
    if (args.len == 0) return error.MissingSubcommand;
    const sub = args[0];
    if (std.mem.eql(u8, sub, "enable")) {
        result.cmd = .enable;
    } else if (std.mem.eql(u8, sub, "disable")) {
        result.cmd = .disable;
    } else if (std.mem.eql(u8, sub, "status")) {
        result.cmd = .status;
    } else if (std.mem.eql(u8, sub, "export")) {
        result.cmd = .@"export";
    } else if (std.mem.eql(u8, sub, "clear")) {
        result.cmd = .clear;
    } else {
        return error.UnknownArgument;
    }
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--period")) {
            i += 1;
            if (i >= args.len) return error.MissingArgValue;
            result.period = args[i];
        } else if (inlineOptionValue(args[i], "--period")) |value| {
            result.period = value;
        } else if (std.mem.eql(u8, args[i], "-o")) {
            i += 1;
            if (i >= args.len) return error.MissingArgValue;
            result.output_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--socket")) {
            i += 1;
            if (i >= args.len) return error.MissingArgValue;
            result.socket_path = args[i];
        } else if (inlineOptionValue(args[i], "--socket")) |value| {
            result.socket_path = value;
        } else {
            return error.UnknownArgument;
        }
    }
    return result;
}

// --- CLI tests ---

const testing = std.testing;

test "main: parseDumpFromSlice: enable" {
    const r = try parseDumpFromSlice(&.{"enable"});
    try testing.expectEqual(@as(@TypeOf(r.cmd), .enable), r.cmd);
    try testing.expectEqualStrings("1d", r.period);
    try testing.expectEqual(@as(?[]const u8, null), r.output_path);
}

test "main: parseDumpFromSlice: disable" {
    const r = try parseDumpFromSlice(&.{"disable"});
    try testing.expectEqual(@as(@TypeOf(r.cmd), .disable), r.cmd);
}

test "main: parseDumpFromSlice: status" {
    const r = try parseDumpFromSlice(&.{"status"});
    try testing.expectEqual(@as(@TypeOf(r.cmd), .status), r.cmd);
}

test "main: parseDumpFromSlice: export with period and output" {
    const r = try parseDumpFromSlice(&.{ "export", "--period", "2h", "-o", "/tmp/out.log" });
    try testing.expectEqual(@as(@TypeOf(r.cmd), .@"export"), r.cmd);
    try testing.expectEqualStrings("2h", r.period);
    try testing.expectEqualStrings("/tmp/out.log", r.output_path.?);
}

test "main: parseDumpFromSlice: accepts inline long option values" {
    const r = try parseDumpFromSlice(&.{ "export", "--period=30m", "--socket=/tmp/padctl.sock" });
    try testing.expectEqualStrings("30m", r.period);
    try testing.expectEqualStrings("/tmp/padctl.sock", r.socket_path.?);
}

test "main: inlineOptionValue matches exact long option" {
    try testing.expectEqualStrings("user", inlineOptionValue("--scope=user", "--scope").?);
    try testing.expectEqualStrings("", inlineOptionValue("--scope=", "--scope").?);
    try testing.expect(inlineOptionValue("--scoped=user", "--scope") == null);
    try testing.expect(inlineOptionValue("--scope", "--scope") == null);
}

test "main: parseDumpFromSlice: export default period" {
    const r = try parseDumpFromSlice(&.{"export"});
    try testing.expectEqual(@as(@TypeOf(r.cmd), .@"export"), r.cmd);
    try testing.expectEqualStrings("1d", r.period);
}

test "main: parseDumpFromSlice: clear" {
    const r = try parseDumpFromSlice(&.{"clear"});
    try testing.expectEqual(@as(@TypeOf(r.cmd), .clear), r.cmd);
}

test "main: parseDumpFromSlice: missing subcommand" {
    try testing.expectError(error.MissingSubcommand, parseDumpFromSlice(&.{}));
}

test "main: parseDumpFromSlice: missing value for --period" {
    try testing.expectError(error.MissingArgValue, parseDumpFromSlice(&.{ "export", "--period" }));
}

test "main: parseDumpFromSlice: missing value for -o" {
    try testing.expectError(error.MissingArgValue, parseDumpFromSlice(&.{ "export", "-o" }));
}

test "main: parseDumpFromSlice: missing value for --socket" {
    try testing.expectError(error.MissingArgValue, parseDumpFromSlice(&.{ "status", "--socket" }));
}

test "main: parseDumpFromSlice: unknown subcommand" {
    try testing.expectError(error.UnknownArgument, parseDumpFromSlice(&.{"foobar"}));
}

test "main: parseDeviceFromStatus extracts device name" {
    const resp = "STATUS device=Flydigi Vader 5 Pro state=active\n";
    const name = parseDeviceFromStatus(resp);
    try testing.expect(name != null);
    try testing.expectEqualStrings("Flydigi Vader 5 Pro", name.?);
}

test "main: parseDeviceFromStatus extracts suspended device name" {
    const resp = "STATUS device=Sony DualSense state=suspended\n";
    const name = parseDeviceFromStatus(resp);
    try testing.expect(name != null);
    try testing.expectEqualStrings("Sony DualSense", name.?);
}

test "main: parseDeviceFromStatus returns null for empty response" {
    try testing.expectEqual(@as(?[]const u8, null), parseDeviceFromStatus(""));
    try testing.expectEqual(@as(?[]const u8, null), parseDeviceFromStatus("OK\n"));
}

test "main: parseDeviceFromStatus: bare STATUS response returns null (no devices)" {
    try testing.expectEqual(@as(?[]const u8, null), parseDeviceFromStatus("STATUS\n"));
}

test "main: parseDeviceFromStatus: old 'active=' format returns null (regression guard)" {
    // Supervisor emits 'state=', not 'active='. This ensures the parser uses the correct delimiter.
    try testing.expectEqual(@as(?[]const u8, null), parseDeviceFromStatus("STATUS device=Some Pad active=true\n"));
}

test "main: parseDeviceFromStatus + findDefaultMapping resolves no-arg switch" {
    const allocator = std.testing.allocator;
    const user_config_mod = @import("config/user_config.zig");
    const toml = @import("toml");

    const status_resp = "STATUS device=Flydigi Vader 5 Pro state=active\n";
    const device_name = parseDeviceFromStatus(status_resp);
    try testing.expect(device_name != null);
    try testing.expectEqualStrings("Flydigi Vader 5 Pro", device_name.?);

    const config_str =
        \\[[device]]
        \\name = "Flydigi Vader 5 Pro"
        \\default_mapping = "fps"
    ;
    var parser = toml.Parser(user_config_mod.UserConfig).init(allocator);
    defer parser.deinit();
    var result = try parser.parseString(config_str);
    defer result.deinit();

    const mapping = user_config_mod.findDefaultMapping(&result, device_name.?);
    try testing.expect(mapping != null);
    try testing.expectEqualStrings("fps", mapping.?);
}

test "main: parseDeviceFromStatus + findDefaultMapping: no default_mapping returns null" {
    const allocator = std.testing.allocator;
    const user_config_mod = @import("config/user_config.zig");
    const toml = @import("toml");

    const status_resp = "STATUS device=Unknown Pad state=active\n";
    const device_name = parseDeviceFromStatus(status_resp);
    try testing.expect(device_name != null);

    const config_str =
        \\[[device]]
        \\name = "Flydigi Vader 5 Pro"
        \\default_mapping = "fps"
    ;
    var parser = toml.Parser(user_config_mod.UserConfig).init(allocator);
    defer parser.deinit();
    var result = try parser.parseString(config_str);
    defer result.deinit();

    // Device not in config → returns null → caller emits specific error, not "no devices connected"
    const mapping = user_config_mod.findDefaultMapping(&result, device_name.?);
    try testing.expectEqual(@as(?[]const u8, null), mapping);
}

test "main: parseHexBytes via init_seq" {
    // Smoke-test that init_seq is reachable from main
    const allocator = testing.allocator;
    const bytes = try init_seq.parseHexBytes(allocator, "5aa5 01");
    defer allocator.free(bytes);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x5a, 0xa5, 0x01 }, bytes);
}

// --- T9c Layer 1 integration tests ---

const MockOutput = testing_support.mock_output.MockOutput;

const pipeline_toml =
    \\[device]
    \\name = "T"
    \\vid = 1
    \\pid = 2
    \\[[device.interface]]
    \\id = 0
    \\class = "hid"
    \\[[report]]
    \\name = "r"
    \\interface = 0
    \\size = 3
    \\[report.match]
    \\offset = 0
    \\expect = [0x01]
    \\[report.fields]
    \\left_x = { offset = 1, type = "i16le" }
;

test "main: known frame dispatched to output" {
    const allocator = testing.allocator;

    const parsed = try config.device.parseString(allocator, pipeline_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    var frame: [3]u8 = undefined;
    frame[0] = 0x01;
    std.mem.writeInt(i16, frame[1..3], 750, .little);

    var mock = try testing_support.mock_device_io.MockDeviceIO.init(allocator, &.{&frame});
    defer mock.deinit();
    const dev = mock.deviceIO();

    var loop = try event_loop.EventLoop.initManaged();
    defer loop.deinit();
    try loop.addDevice(dev);

    var out = MockOutput.init(allocator);
    defer out.deinit();

    try mock.signal();

    var devs = [_]DeviceIO{dev};
    const RunCtx = struct {
        loop: *event_loop.EventLoop,
        devs: []DeviceIO,
        interp: *const Interpreter,
        out: *MockOutput,
    };
    var ctx = RunCtx{ .loop = &loop, .devs = &devs, .interp = &interp, .out = &out };
    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(.{ .devices = c.devs, .interpreter = c.interp, .output = c.out.outputDevice(), .poll_timeout_ms = 100 });
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});
    std.Thread.sleep(10 * std.time.ns_per_ms);
    loop.stop();
    thread.join();

    try testing.expect(out.diffs.items.len >= 1);
    try testing.expectEqual(@as(?i16, 750), out.diffs.items[0].ax);
}

test "main: unknown report does not call output.emit" {
    const allocator = testing.allocator;

    const parsed = try config.device.parseString(allocator, pipeline_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    // Wrong magic byte — no report match
    const frame = [_]u8{ 0xFF, 0x00, 0x00 };

    var mock = try testing_support.mock_device_io.MockDeviceIO.init(allocator, &.{&frame});
    defer mock.deinit();
    const dev = mock.deviceIO();

    var loop = try event_loop.EventLoop.initManaged();
    defer loop.deinit();
    try loop.addDevice(dev);

    var out = MockOutput.init(allocator);
    defer out.deinit();

    try mock.signal();

    var devs = [_]DeviceIO{dev};
    const RunCtx = struct {
        loop: *event_loop.EventLoop,
        devs: []DeviceIO,
        interp: *const Interpreter,
        out: *MockOutput,
    };
    var ctx = RunCtx{ .loop = &loop, .devs = &devs, .interp = &interp, .out = &out };
    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(.{ .devices = c.devs, .interpreter = c.interp, .output = c.out.outputDevice(), .poll_timeout_ms = 100 });
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});
    std.Thread.sleep(10 * std.time.ns_per_ms);
    loop.stop();
    thread.join();

    try testing.expectEqual(@as(usize, 0), out.diffs.items.len);
}

test "main: signalfd stop — no fd leak" {
    const allocator = testing.allocator;

    const parsed = try config.device.parseString(allocator, pipeline_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    var mock = try testing_support.mock_device_io.MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();
    const dev = mock.deviceIO();

    var loop = try event_loop.EventLoop.initManaged();
    defer loop.deinit();
    try loop.addDevice(dev);

    var out = MockOutput.init(allocator);
    defer out.deinit();

    var devs = [_]DeviceIO{dev};
    const RunCtx = struct {
        loop: *event_loop.EventLoop,
        devs: []DeviceIO,
        interp: *const Interpreter,
        out: *MockOutput,
    };
    var ctx = RunCtx{ .loop = &loop, .devs = &devs, .interp = &interp, .out = &out };
    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(.{ .devices = c.devs, .interpreter = c.interp, .output = c.out.outputDevice(), .poll_timeout_ms = 100 });
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});
    // Stop immediately without any frames
    std.Thread.sleep(5 * std.time.ns_per_ms);
    loop.stop();
    thread.join();
    // If we reach here without crash, fds are properly managed (GPA would catch leaks)
    try testing.expectEqual(@as(usize, 0), out.diffs.items.len);
}

test "runFromDirs: startFromDirs scans all dirs, not just first" {
    // Verifies that startFromDirs iterates every dir rather than stopping at the first.
    // With no real hidraw devices both dirs will yield zero instances, but the call
    // must not error out after processing only dir1.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);

    const dir1 = try std.fs.path.join(testing.allocator, &.{ root, "dir1" });
    defer testing.allocator.free(dir1);
    try std.fs.makeDirAbsolute(dir1);

    const dir2 = try std.fs.path.join(testing.allocator, &.{ root, "dir2" });
    defer testing.allocator.free(dir2);
    try std.fs.makeDirAbsolute(dir2);

    var sup = try Supervisor.initForTest(testing.allocator);
    defer sup.deinit();

    const dirs = [_][]const u8{ dir1, dir2 };
    sup.startFromDirs(&dirs); // must not stop after dir1
    try testing.expectEqual(@as(usize, 0), sup.managed.items.len);
}

test "writeDefaultForAllDevices: updates all devices, preserves other sections" {
    const allocator = testing.allocator;
    const user_config_mod = @import("config/user_config.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    const seed =
        \\version = 1
        \\
        \\[diagnostics]
        \\dump = true
        \\
        \\[supervisor]
        \\suspend_grace_sec = 30
        \\
        \\[[device]]
        \\name = "Vader 5 Pro"
        \\default_mapping = "fps"
        \\output_profile = "dualsense-edge"
        \\
        \\[[device]]
        \\name = "Sony DualSense"
        \\default_mapping = "default"
    ;
    {
        const f = try tmp.dir.createFile("config.toml", .{});
        defer f.close();
        try f.writeAll(seed);
    }

    const count = try writeDefaultForAllDevices(allocator, dir_path, "nioh");
    try testing.expectEqual(@as(usize, 2), count);

    var result = (try user_config_mod.loadFromDir(allocator, dir_path)).?;
    defer result.deinit();

    const devs = result.value.device orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), devs.len);
    for (devs) |d| {
        try testing.expectEqualStrings("nioh", d.default_mapping.?);
        if (std.ascii.eqlIgnoreCase(d.name, "Vader 5 Pro")) {
            try testing.expectEqualStrings("dualsense-edge", d.output_profile.?);
        }
    }
    // Other sections must survive.
    try testing.expectEqual(true, result.value.diagnostics.dump);
    try testing.expectEqual(@as(i64, 30), result.value.supervisor.suspend_grace_sec);
}

test "writeConfigToml: updates mapping while preserving output_profile" {
    const allocator = testing.allocator;
    const user_config_mod = @import("config/user_config.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    const seed =
        \\version = 1
        \\
        \\[[device]]
        \\name = "Vader 5 Pro"
        \\default_mapping = "fps"
        \\output_profile = "dualsense-edge"
    ;
    {
        const f = try tmp.dir.createFile("config.toml", .{});
        defer f.close();
        try f.writeAll(seed);
    }

    try writeConfigToml(allocator, dir_path, "Vader 5 Pro", "racing");

    var result = (try user_config_mod.loadFromDir(allocator, dir_path)).?;
    defer result.deinit();
    const devs = result.value.device orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), devs.len);
    try testing.expectEqualStrings("racing", devs[0].default_mapping.?);
    try testing.expectEqualStrings("dualsense-edge", devs[0].output_profile.?);
}

test "canonicalMappingName: stores mapping names instead of TOML paths" {
    const allocator = testing.allocator;
    const name = try canonicalMappingName(allocator, "/etc/padctl/mappings/vader5.toml");
    defer allocator.free(name);
    try testing.expectEqualStrings("vader5", name);
}

test "writeDefaultForAllDevices: zero [[device]] entries returns 0" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    const seed =
        \\version = 1
        \\
        \\[diagnostics]
        \\dump = true
    ;
    {
        const f = try tmp.dir.createFile("config.toml", .{});
        defer f.close();
        try f.writeAll(seed);
    }

    const count = try writeDefaultForAllDevices(allocator, dir_path, "nioh");
    try testing.expectEqual(@as(usize, 0), count);
}

test "writeDefaultForAllDevices: no config.toml returns 0" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    const count = try writeDefaultForAllDevices(allocator, dir_path, "nioh");
    try testing.expectEqual(@as(usize, 0), count);
}

test "writeDefaultForOfflineConfig: missing user config seeds devices from system config" {
    const allocator = testing.allocator;
    const user_config_mod = @import("config/user_config.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makeDir("user");
    try tmp.dir.makeDir("system");

    const root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(root);
    const user_dir = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user_dir);
    const system_dir = try std.fs.path.join(allocator, &.{ root, "system" });
    defer allocator.free(system_dir);

    const seed =
        \\version = 1
        \\
        \\[diagnostics]
        \\dump = true
        \\
        \\[[device]]
        \\name = "Vader 5 Pro"
        \\default_mapping = "old"
    ;
    {
        const f = try tmp.dir.createFile("system/config.toml", .{});
        defer f.close();
        try f.writeAll(seed);
    }

    const result = try writeDefaultForOfflineConfig(allocator, user_dir, system_dir, "nioh");
    try testing.expectEqual(@as(usize, 1), result.count);
    try testing.expectEqual(OfflineConfigSource.system, result.source);

    var user_loaded = (try user_config_mod.loadFromDir(allocator, user_dir)).?;
    defer user_loaded.deinit();
    const devs = user_loaded.value.device orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), devs.len);
    try testing.expectEqualStrings("Vader 5 Pro", devs[0].name);
    try testing.expectEqualStrings("nioh", devs[0].default_mapping.?);
    try testing.expectEqual(true, user_loaded.value.diagnostics.dump);

    var system_loaded = (try user_config_mod.loadFromDir(allocator, system_dir)).?;
    defer system_loaded.deinit();
    try testing.expectEqualStrings("old", system_loaded.value.device.?[0].default_mapping.?);
}

test "validateMappingFileForOfflineSwitch: rejects invalid mapping file" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile("bad.toml", .{});
        defer f.close();
        try f.writeAll("[[[broken = not valid toml\n");
    }
    const root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "bad.toml" });
    defer allocator.free(path);

    var buf = std.ArrayList(u8){};
    defer buf.deinit(allocator);

    try testing.expect(!validateMappingFileForOfflineSwitch(allocator, path, "bad", buf.writer(allocator)));
    try testing.expect(std.mem.indexOf(u8, buf.items, "could not be parsed") != null);
}
