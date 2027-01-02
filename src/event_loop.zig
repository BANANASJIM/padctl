const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;

const DeviceIO = @import("io/device_io.zig").DeviceIO;
const interpreter_mod = @import("core/interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const OutputDevice = @import("io/uinput.zig").OutputDevice;
const OutputEmitError = @import("io/uinput.zig").EmitError;
const AuxOutputDevice = @import("io/uinput.zig").AuxOutputDevice;
const TouchpadOutputDevice = @import("io/uinput.zig").TouchpadOutputDevice;
const generic = @import("core/generic.zig");
const GenericDeviceState = generic.GenericDeviceState;
const GenericOutputDevice = @import("io/uinput.zig").GenericOutputDevice;
const state = @import("core/state.zig");
const GamepadStateDelta = state.GamepadStateDelta;
const mapper_mod = @import("core/mapper.zig");
const device_cfg = @import("config/device.zig");
const DeviceConfig = device_cfg.DeviceConfig;
const command = @import("core/command.zig");
const fillTemplate = command.fillTemplate;
const applyChecksum = command.applyChecksum;
const Param = command.Param;
const mapping_mod = @import("config/mapping.zig");
const AdaptiveTriggerConfig = mapping_mod.AdaptiveTriggerConfig;
const MappingConfig = @import("config/mapping.zig").MappingConfig;
const wasm_runtime = @import("wasm/runtime.zig");
pub const WasmPlugin = wasm_runtime.WasmPlugin;
const rumble_scheduler_mod = @import("core/rumble_scheduler.zig");
const RumbleScheduler = rumble_scheduler_mod.RumbleScheduler;
const rumble_writer_mod = @import("core/rumble_writer.zig");
const RumbleWriter = rumble_writer_mod.RumbleWriter;
const rumble_log = std.log.scoped(.rumble);
const input_trace = @import("diagnostics/input_trace.zig");
const report_watch = @import("core/report_watch.zig");
const sequence_gate = @import("core/sequence_gate.zig");
const hexBytes = @import("diagnostics/hex_bytes.zig").hex;
const flight_recorder = @import("diagnostics/flight_recorder.zig");
const socket_client = @import("cli/socket_client.zig");
const uhid_mod = @import("io/uhid.zig");
pub const UhidDevice = uhid_mod.UhidDevice;
const OutputReport = uhid_mod.OutputReport;

// Fixed poll slots for the event loop.
pub const Slots = struct {
    pub const signal: usize = 0;
    pub const stop: usize = 1;
    pub const layer_timer: usize = 2;
    pub const rumble_stop: usize = 3;
    pub const macro_timer: usize = 4;
    pub const keepalive: usize = 5;
    pub const sequence_timer: usize = 6;
    pub const device_base: usize = 7;
};

// signal + stop + layer_timer + rumble_stop + macro_timer + keepalive + sequence_timer = 7 fixed; up to 6 device interfaces;
// plus up to three output-side sources and the rumble-writer completion.
pub const FIXED_SLOT_COUNT: usize = 7;
pub const MAX_DEVICE_INTERFACES: usize = 6;
pub const MAX_FDS: usize = FIXED_SLOT_COUNT + MAX_DEVICE_INTERFACES + 4;

const signalfd_siginfo_size = 128;

pub const TimerCallback = struct {
    ptr: *anyopaque,
    on_expired: *const fn (*anyopaque) void,

    pub fn call(self: TimerCallback) void {
        self.on_expired(self.ptr);
    }
};

/// Returns the current CLOCK_MONOTONIC time in nanoseconds.
///
/// Scheduler deadlines and timerfd arm paths use this in preference to
/// `std.time.nanoTimestamp()` because Zig 0.15's nanoTimestamp is backed
/// by CLOCK_REALTIME on Linux. Since padctl's timerfds are created with
/// CLOCK_MONOTONIC, mixing clock sources would cause auto-stop deadlines
/// to fire early, late, or disappear whenever wall time jumps (NTP slew,
/// suspend/resume, manual clock set). CLOCK_MONOTONIC matches the
/// timerfd clock and is immune to wall-time discontinuities.
///
/// clock_gettime(.MONOTONIC) cannot fail on any supported Linux kernel,
/// but we defensively coerce any error to 0 rather than propagating.
pub fn monotonicNs() i128 {
    const ts = posix.clock_gettime(.MONOTONIC) catch return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

/// Consume elapsed monotonic milliseconds since `last_ts.*`, advancing
/// `last_ts.*` only by the whole milliseconds consumed so sub-millisecond
/// remainders carry across high-rate and multi-interface wakeups without
/// rounding up to 1 ms or double-counting frames drained in the same wakeup.
/// Idle gaps >= 100 ms are capped at 100 ms and snap `last_ts.*` to `now`.
fn takeElapsedDtMs(last_ts: *i128, now: i128) u32 {
    if (now <= last_ts.*) return 0;
    const elapsed_ns = now -| last_ts.*;
    if (elapsed_ns < std.time.ns_per_ms) return 0;
    const elapsed_ms: i128 = @divFloor(elapsed_ns, std.time.ns_per_ms);
    if (elapsed_ms >= 100) {
        last_ts.* = now;
        return 100;
    }
    last_ts.* += elapsed_ms * std.time.ns_per_ms;
    return @intCast(elapsed_ms);
}

/// Arm a timerfd for a one-shot timeout (it_interval = 0).
pub fn armTimer(fd: posix.fd_t, timeout_ms: u32) void {
    const spec = linux.itimerspec{
        .it_value = .{
            .sec = @intCast(timeout_ms / 1000),
            .nsec = @intCast((timeout_ms % 1000) * 1_000_000),
        },
        .it_interval = .{ .sec = 0, .nsec = 0 },
    };
    _ = linux.timerfd_settime(fd, .{}, &spec, null);
}

/// Arm or disarm the rumble auto-stop timerfd using an absolute
/// CLOCK_MONOTONIC deadline. `deadline_ns == null` → disarm.
///
/// Uses `TFD_TIMER.ABSTIME` so the kernel handles the delta against its
/// own monotonic clock. No caller-side "now" read is needed, and there
/// is no opportunity for the arm delta to be computed against a
/// different clock than the one the timerfd fires against.
fn armRumbleStopFd(fd: posix.fd_t, deadline_ns: ?i128) void {
    const target = deadline_ns orelse {
        disarmTimer(fd);
        return;
    };
    // Guard: ABSTIME with it_value.{sec,nsec} == 0 would disarm the
    // timer. A deadline in the past (or exactly 0) should still fire
    // ASAP, so clamp to 1ns.
    const target_clamped: i128 = if (target > 0) target else 1;
    const spec = linux.itimerspec{
        .it_value = .{
            .sec = @intCast(@divFloor(target_clamped, std.time.ns_per_s)),
            .nsec = @intCast(@mod(target_clamped, std.time.ns_per_s)),
        },
        .it_interval = .{ .sec = 0, .nsec = 0 },
    };
    const rc = linux.timerfd_settime(fd, .{ .ABSTIME = true }, &spec, null);
    if (rc != 0) {
        const errno = linux.E.init(rc);
        rumble_log.debug("TIMERFD: timerfd_settime FAILED errno={s} deadline={d}", .{
            @tagName(errno), target,
        });
    }
}

/// Returns true when this device's config wants userspace rumble auto-stop.
/// Defaults to true when `[output.force_feedback]` is absent or does not
/// explicitly set `auto_stop`.
fn autoStopEnabled(dcfg: ?*const DeviceConfig) bool {
    const cfg = dcfg orelse return true;
    const out = cfg.output orelse return true;
    const ff = out.force_feedback orelse return true;
    return ff.auto_stop;
}

fn ffTypeFor(dcfg: *const DeviceConfig) []const u8 {
    const output = dcfg.output orelse return "rumble";
    const ff = output.force_feedback orelse return "rumble";
    return ff.type;
}

fn hasPhysicalRumbleCommand(dcfg: *const DeviceConfig) bool {
    const commands = dcfg.commands orelse return false;
    return commands.map.contains(ffTypeFor(dcfg));
}

/// Format scheduler slot state with relative deltas from now_ns.
/// Shows: slots=[0:INF, 1:+250ms, 3:+1200ms] or slots=[empty]
fn fmtSchedulerSlots(slots: [rumble_scheduler_mod.MAX_EFFECTS]i128, now_ns: i128) [256]u8 {
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();
    w.writeAll("slots=[") catch {};
    var any = false;
    for (slots, 0..) |s, i| {
        if (s == 0) continue;
        if (any) w.writeAll(", ") catch {};
        any = true;
        if (s == RumbleScheduler.INFINITE) {
            w.print("{d}:INF", .{i}) catch {};
        } else {
            const delta_ms = @divFloor(s - now_ns, std.time.ns_per_ms);
            w.print("{d}:{s}{d}ms", .{ i, if (delta_ms >= 0) "+" else "", delta_ms }) catch {};
        }
    }
    if (!any) w.writeAll("empty") catch {};
    w.writeAll("]") catch {};
    const written = fbs.getWritten().len;
    if (written < buf.len) buf[written] = 0;
    return buf;
}

fn slotStr(buf: *const [256]u8) []const u8 {
    // Find the null terminator or end of buffer.
    for (buf, 0..) |b, i| {
        if (b == 0) return buf[0..i];
    }
    return buf;
}

/// Write a single rumble frame (strong, weak) to the HID device using the
/// device's `commands.rumble` (or alternate FF type) template. Used by
/// both the uinput-FF-event path and the userspace auto-stop timerfd path.
/// Returns whether a rumble frame was written, skipped as permanently
/// unconfigured, or failed on the HID write path. Callers only retry write
/// failures; scheduler accounting advances independently of emit.
const RUMBLE_MIN_INTERVAL_NS: i128 = rumble_writer_mod.DEFAULT_MIN_WRITE_INTERVAL_NS;
const RUMBLE_RETRY_INTERVAL_NS: i128 = 10_000_000; // 10ms
const RUMBLE_MAX_RETRY_ATTEMPTS: u8 = 3;
/// Idle time after a non-zero frame before the rumble is treated as stuck.
const STUCK_RUMBLE_NS: i128 = 10 * std.time.ns_per_s;

fn commandMinIntervalNs(cmd: *const device_cfg.CommandConfig) u64 {
    return if (cmd.min_interval_ms) |interval_ms|
        @intCast(interval_ms * std.time.ns_per_ms)
    else
        rumble_writer_mod.DEFAULT_MIN_WRITE_INTERVAL_NS;
}

fn rumbleMinIntervalNs(dcfg: ?*const DeviceConfig) i128 {
    const cfg = dcfg orelse return RUMBLE_MIN_INTERVAL_NS;
    const commands = cfg.commands orelse return RUMBLE_MIN_INTERVAL_NS;
    const cmd = commands.map.get(ffTypeFor(cfg)) orelse return RUMBLE_MIN_INTERVAL_NS;
    return @intCast(commandMinIntervalNs(&cmd));
}

const RumbleEmitResult = enum {
    written,
    queued,
    unconfigured,
    permanent_failure,
    write_failed,
    disconnected,
};

fn minDeadline(a: ?i128, b: ?i128) ?i128 {
    if (a) |av| {
        if (b) |bv| return @min(av, bv);
        return av;
    }
    return b;
}

fn elapsedNsForLog(elapsed: i128) u64 {
    if (elapsed <= 0) return 0;
    return @intCast(@min(elapsed, std.math.maxInt(u64)));
}

fn emitRumbleFrame(
    devices: []DeviceIO,
    alloc: std.mem.Allocator,
    dcfg: *const DeviceConfig,
    strong: u16,
    weak: u16,
    tag: []const u8,
    writer: ?*RumbleWriter,
    retry_count: u8,
    generation: u64,
) RumbleEmitResult {
    const cmds = dcfg.commands orelse {
        rumble_log.debug("[{s}] HID_WRITE: rumble unconfigured strong={d} weak={d} reason=missing commands", .{ tag, strong, weak });
        return .unconfigured;
    };
    const ff_type = ffTypeFor(dcfg);
    const cmd = cmds.map.get(ff_type) orelse {
        rumble_log.debug("[{s}] HID_WRITE: rumble unconfigured cmd={s} strong={d} weak={d} reason=missing command", .{ tag, ff_type, strong, weak });
        return .unconfigured;
    };
    const iface_idx = resolveIfaceIdx(dcfg, cmd.interface) orelse {
        rumble_log.debug("[{s}] HID_WRITE: rumble unconfigured cmd={s} strong={d} weak={d} reason=unknown interface", .{ tag, ff_type, strong, weak });
        return .unconfigured;
    };
    if (iface_idx >= devices.len) {
        rumble_log.debug("[{s}] HID_WRITE: rumble unconfigured cmd={s} strong={d} weak={d} iface={d} devices={d} reason=interface out of range", .{
            tag, ff_type, strong, weak, iface_idx, devices.len,
        });
        return .unconfigured;
    }
    const params = [_]Param{
        .{ .name = "strong", .value = strong },
        .{ .name = "weak", .value = weak },
    };
    const bytes = fillTemplate(alloc, cmd.template, &params) catch |err| {
        rumble_log.debug("[{s}] HID_WRITE: template fill FAILED cmd={s} strong={d} weak={d} err={}", .{ tag, ff_type, strong, weak, err });
        if (err == error.OutOfMemory) return .write_failed;
        return .unconfigured;
    };
    defer alloc.free(bytes);
    if (cmd.checksum) |*cs| applyChecksum(bytes, cs);

    var hex_buf: [512]u8 = undefined;
    var hex_fbs = std.io.fixedBufferStream(&hex_buf);
    const hw = hex_fbs.writer();
    for (bytes) |b| {
        hw.print("{x:0>2} ", .{b}) catch break;
    }
    rumble_log.debug("[{s}] HID_WRITE: cmd={s} strong={d} weak={d} iface={d} len={d} frame=[{s}]", .{
        tag, ff_type, strong, weak, iface_idx, bytes.len, hex_fbs.getWritten(),
    });

    if (writer) |w| {
        w.publish(
            devices[iface_idx],
            bytes,
            .{ .strong = strong, .weak = weak },
            retry_count,
            generation,
            commandMinIntervalNs(&cmd),
        ) catch |err| {
            if (err == error.FrameTooLarge) {
                rumble_log.warn("[{s}] HID_WRITE: frame too large cmd={s} strong={d} weak={d} len={d} max={d}; dropping without retry", .{
                    tag,
                    ff_type,
                    strong,
                    weak,
                    bytes.len,
                    rumble_writer_mod.MAX_FRAME_BYTES,
                });
                return .permanent_failure;
            }
            rumble_log.debug("[{s}] HID_WRITE: enqueue FAILED cmd={s} strong={d} weak={d} err={}", .{
                tag, ff_type, strong, weak, err,
            });
            return .write_failed;
        };
        return .queued;
    }

    devices[iface_idx].write(bytes) catch |err| {
        rumble_log.debug("[{s}] HID_WRITE: FAILED cmd={s} strong={d} weak={d} err={}", .{ tag, ff_type, strong, weak, err });
        return switch (err) {
            DeviceIO.WriteError.Disconnected => .disconnected,
            DeviceIO.WriteError.Io => .write_failed,
        };
    };
    return .written;
}

/// Disarm a timerfd by setting all fields to zero.
pub fn disarmTimer(fd: posix.fd_t) void {
    const spec = linux.itimerspec{
        .it_value = .{ .sec = 0, .nsec = 0 },
        .it_interval = .{ .sec = 0, .nsec = 0 },
    };
    const rc = linux.timerfd_settime(fd, .{}, &spec, null);
    if (rc != 0) {
        rumble_log.debug("TIMERFD: disarm FAILED rc={d}", .{rc});
    }
}

/// Best-effort lifecycle drain used after the worker thread has stopped.
/// It clears pending timerfds and emits a zero rumble frame while physical
/// device fds are still open, so later teardown/restart cannot inherit stale
/// layer, macro, or force-feedback state.
fn quiesceTimersAndRumbleImpl(
    self: *EventLoop,
    devices: []DeviceIO,
    alloc: std.mem.Allocator,
    dcfg: ?*const DeviceConfig,
    tag: []const u8,
) void {
    disarmTimer(self.timer_fd);
    disarmTimer(self.macro_timer_fd);
    disarmTimer(self.rumble_stop_fd);
    self.rumble_scheduler = .{};
    self.last_rumble_ns = 0;
    self.nonzero_rumble_since_ns = null;
    self.stuck_rumble_reported = false;
    self.pending_rumble_frame = null;
    self.pending_rumble_deadline_ns = null;
    self.pending_rumble_retry_count = 0;
    self.pending_rumble_generation = 0;
    self.last_emitted_gamepad = null;
    self.seen_imu_this_run = false;
    if (dcfg) |cfg| {
        std.debug.assert(!self.rumble_writer.isRunning());
        _ = emitRumbleFrame(devices, alloc, cfg, 0, 0, tag, null, 0, 0);
    }
}

/// Fire a CHORD_SWITCH command at the daemon's own control socket.
/// Best-effort, fire-and-forget — runs on the device thread, the supervisor
/// performs the actual mapping switch on its own thread. Failure to connect
/// or send is logged at debug only; chord state is reset every modifier
/// release so a missed dispatch is recoverable by the user.
fn dispatchChordSwitch(chord_index: u8) void {
    var path_buf: [256]u8 = undefined;
    const sock_path = socket_client.resolveSocketPath(&path_buf);
    const fd = socket_client.connectToSocket(sock_path) catch return;
    defer posix.close(fd);

    var cmd_buf: [64]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "CHORD_SWITCH {d}\n", .{chord_index}) catch return;
    _ = posix.write(fd, cmd) catch return;
}

pub const EventLoopContext = struct {
    devices: []DeviceIO,
    interpreter: *const Interpreter,
    output: OutputDevice,
    mapper: ?*mapper_mod.Mapper = null,
    aux_output: ?AuxOutputDevice = null,
    touchpad_output: ?TouchpadOutputDevice = null,
    /// Optional IMU companion output. Populated when the UHID backend is active
    /// and `[output.imu]` is present. `emit` receives the same `GamepadState`
    /// as the primary — the IMU encoder reads only accel/gyro axes.
    imu_output: ?OutputDevice = null,
    allocator: ?std.mem.Allocator = null,
    device_config: ?*const DeviceConfig = null,
    mapping_config: ?*const MappingConfig = null,
    poll_timeout_ms: ?u32 = null,
    wasm_plugin: ?WasmPlugin = null,
    wasm_override_report: bool = false,
    generic_state: ?*GenericDeviceState = null,
    generic_output: ?GenericOutputDevice = null,
    /// Device name for log correlation (set from device_config.device.name).
    device_tag: []const u8 = "unknown",
    /// Primary UHID device to drain for UHID_OUTPUT events.
    /// Set when `[output.force_feedback].backend = "uhid"` and `kind = "pid"`.
    uhid_primary: ?*UhidDevice = null,
    test_fail_rumble_writer_start: bool = false,
};

const output_state = @import("output_state.zig");
const buildAdaptiveTriggerParams = output_state.buildAdaptiveTriggerParams;
pub const applyAdaptiveTrigger = output_state.applyAdaptiveTrigger;

/// Resolve a USB interface ID to the devices array index, counting only
/// non-suppress interfaces so routing is independent of TOML ordering.
/// Returns null when the interface ID is unknown or suppress-class.
fn resolveIfaceIdx(dcfg: *const DeviceConfig, iface_id: i64) ?usize {
    return device_cfg.deviceIndexForInterface(dcfg, iface_id);
}

fn logUnmatchedReports(tag: []const u8, interface_id: u8, reason: interpreter_mod.NoMatch, w: *const report_watch.ReportWatch) void {
    const head = "[{s}] interface {d}: {d} reports received, none usable; ";
    const tail = " Last frame ({d} bytes): {f}.";
    switch (reason) {
        .too_short => |r| std.log.warn(
            head ++ "the last one matches [[report]] \"{s}\" but is shorter than its size {d}. If the controller is on " ++
                "and inputs do not work, the firmware likely sends a shorter report." ++ tail,
            .{ tag, interface_id, report_watch.threshold, r.name, r.size, w.last_len, hexBytes(w.last()) },
        ),
        .bad_checksum => |r| std.log.warn(
            head ++ "the last one matches [[report]] \"{s}\" but fails its checksum. If the controller is on " ++
                "and inputs do not work, check [report.checksum]." ++ tail,
            .{ tag, interface_id, report_watch.threshold, r.name, w.last_len, hexBytes(w.last()) },
        ),
        .no_bytes_match => |r| {
            var match_buf: [96]u8 = undefined;
            const match_desc: []const u8 = blk: {
                const ms = r.match orelse break :blk "no match bytes";
                var fbs = std.io.fixedBufferStream(&match_buf);
                const wr = fbs.writer();
                for (ms, 0..) |m, mi| {
                    if (mi > 0) wr.writeAll(" and ") catch {};
                    wr.print("bytes", .{}) catch {};
                    for (m.expect) |b| wr.print(" {x:0>2}", .{@as(u8, @intCast(b))}) catch {};
                    wr.print(" at offset {d}", .{m.offset}) catch {};
                }
                break :blk fbs.getWritten();
            };
            std.log.warn(
                head ++ "none matches a [[report]] (\"{s}\" expects {s}). If the controller is on and inputs " ++
                    "do not work, its report format likely differs from the device config." ++ tail,
                .{ tag, interface_id, report_watch.threshold, r.name, match_desc, w.last_len, hexBytes(w.last()) },
            );
        },
    }
}

pub const EventLoop = struct {
    pollfds: [MAX_FDS]posix.pollfd,
    fd_count: usize,
    device_count: usize,
    report_watch: [MAX_DEVICE_INTERFACES]report_watch.ReportWatch = [_]report_watch.ReportWatch{.{}} ** MAX_DEVICE_INTERFACES,
    sequence_gate: sequence_gate.SequenceGate = .{},
    signal_fd: posix.fd_t,
    stop_r: posix.fd_t,
    stop_w: posix.fd_t,
    // device fds start at Slots.device_base, after the fixed wakeup sources.
    device_base: usize,
    /// Dedicated timerfd for layer hold-trigger arm/disarm (slot 2).
    /// Written by `timer_request` returned from `Mapper.apply()`.
    timer_fd: posix.fd_t,
    /// Dedicated timerfd for userspace rumble auto-stop (slot 3).
    rumble_stop_fd: posix.fd_t,
    /// Dedicated timerfd for macro delay / TimerQueue (slot 4).
    /// Passed to `Mapper.init` so `TimerQueue` arms only this fd, keeping
    /// it independent from the layer-hold `timer_fd`.
    macro_timer_fd: posix.fd_t,
    /// Periodic timerfd for the init keepalive command (slot 5).
    keepalive_fd: posix.fd_t,
    keepalive: ?Keepalive = null,
    /// One-shot timerfd (slot 6): fires when a `sequence` report has gone
    /// quiet for the gate's release delay.
    sequence_timer_fd: posix.fd_t,
    sequence_timer_armed: bool = false,
    synced_layer_gen: u32 = 0,
    output_applied: output_state.Applied = .{},
    /// State machine that tracks per-effect deadlines and decides when
    /// to fire a stop frame. See src/core/rumble_scheduler.zig.
    rumble_scheduler: RumbleScheduler,
    uinput_ff_slot: ?usize,
    /// Slot for the primary UHID fd polled for UHID_OUTPUT events.
    uhid_output_slot: ?usize,
    /// Native protocols keep the UHID fd reader in their dedicated pump;
    /// EventLoop polls only this mailbox wake and performs the physical write.
    native_rumble_slot: ?usize,
    native_rumble_device: ?*UhidDevice,
    rumble_writer_slot: ?usize,
    rumble_writer: RumbleWriter,
    disconnected: bool,
    running: bool,
    gamepad_state: state.GamepadState,
    last_ts: i128,
    last_rumble_ns: i128,
    rumble_generation: u64,
    pending_rumble_frame: ?RumbleScheduler.Frame,
    pending_rumble_deadline_ns: ?i128,
    pending_rumble_retry_count: u8,
    pending_rumble_generation: u64,
    last_heartbeat_ns: i128 = 0,
    /// Monotonic time of the last non-zero physical rumble frame; null after a stop.
    nonzero_rumble_since_ns: ?i128 = null,
    /// True once the current episode was reported; cleared by a zero frame.
    stuck_rumble_reported: bool = false,
    /// Stuck threshold; only tests change it.
    stuck_rumble_ns: i128 = STUCK_RUMBLE_NS,
    /// Last successfully emitted virtual button mask. Diagnostic tracing uses
    /// it to log output edges without flooding dumps with axis-only frames.
    diagnostic_output_buttons: u64 = 0,
    /// Last successfully emitted primary gamepad state for the current run or
    /// device binding. Used to skip redundant non-IMU emits on devices that
    /// also carry an IMU stream while preserving continuous UHID/hidraw
    /// liveness on single-report non-IMU devices.
    last_emitted_gamepad: ?state.GamepadState = null,
    /// True once any IMU-bearing delta (including plugin-synthesized IMU) has
    /// been observed during the current run or device binding.
    seen_imu_this_run: bool = false,

    pub fn init() !EventLoop {
        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, linux.SIG.TERM);
        posix.sigaddset(&mask, linux.SIG.INT);
        posix.sigprocmask(linux.SIG.BLOCK, &mask, null);

        const sig_fd = try posix.signalfd(-1, &mask, 0);
        errdefer posix.close(sig_fd);

        return initWithSigFd(sig_fd);
    }

    /// Init without creating a signalfd — for use under Supervisor.
    /// Signals are managed by the Supervisor; the EventLoop exits only via stop_pipe or disconnect.
    pub fn initManaged() !EventLoop {
        const ioctl = @import("io/ioctl_constants.zig");
        const efd = try posix.eventfd(0, ioctl.EFD_CLOEXEC | ioctl.EFD_NONBLOCK);
        errdefer posix.close(efd);
        return initWithSigFd(efd);
    }

    fn initWithSigFd(sig_fd: posix.fd_t) !EventLoop {
        const pfds = try posix.pipe2(.{ .NONBLOCK = true });
        const stop_r = pfds[0];
        const stop_w = pfds[1];
        errdefer {
            posix.close(stop_r);
            posix.close(stop_w);
        }

        const timer_fd = try posix.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
        errdefer posix.close(timer_fd);

        const rumble_stop_fd = try posix.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
        errdefer posix.close(rumble_stop_fd);

        const macro_timer_fd = try posix.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
        errdefer posix.close(macro_timer_fd);

        const keepalive_fd = try posix.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
        errdefer posix.close(keepalive_fd);
        const sequence_timer_fd = try posix.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
        errdefer posix.close(sequence_timer_fd);

        var loop = EventLoop{
            .pollfds = undefined,
            .fd_count = 0,
            .device_count = 0,
            .signal_fd = sig_fd,
            .stop_r = stop_r,
            .stop_w = stop_w,
            .device_base = 0,
            .timer_fd = timer_fd,
            .rumble_stop_fd = rumble_stop_fd,
            .rumble_scheduler = .{},
            .macro_timer_fd = macro_timer_fd,
            .keepalive_fd = keepalive_fd,
            .sequence_timer_fd = sequence_timer_fd,
            .uinput_ff_slot = null,
            .uhid_output_slot = null,
            .native_rumble_slot = null,
            .native_rumble_device = null,
            .rumble_writer_slot = null,
            .rumble_writer = .{},
            .disconnected = false,
            .running = false,
            .gamepad_state = .{},
            .last_ts = monotonicNs(),
            .last_rumble_ns = 0,
            .rumble_generation = 0,
            .pending_rumble_frame = null,
            .pending_rumble_deadline_ns = null,
            .pending_rumble_retry_count = 0,
            .pending_rumble_generation = 0,
        };

        loop.pollfds[Slots.signal] = .{ .fd = sig_fd, .events = posix.POLL.IN, .revents = 0 };
        loop.pollfds[Slots.stop] = .{ .fd = stop_r, .events = posix.POLL.IN, .revents = 0 };
        loop.pollfds[Slots.layer_timer] = .{ .fd = timer_fd, .events = posix.POLL.IN, .revents = 0 };
        loop.pollfds[Slots.rumble_stop] = .{ .fd = rumble_stop_fd, .events = posix.POLL.IN, .revents = 0 };
        loop.pollfds[Slots.macro_timer] = .{ .fd = macro_timer_fd, .events = posix.POLL.IN, .revents = 0 };
        loop.pollfds[Slots.keepalive] = .{ .fd = keepalive_fd, .events = posix.POLL.IN, .revents = 0 };
        loop.pollfds[Slots.sequence_timer] = .{ .fd = sequence_timer_fd, .events = posix.POLL.IN, .revents = 0 };
        loop.fd_count = FIXED_SLOT_COUNT;
        loop.device_base = Slots.device_base;

        return loop;
    }

    pub fn addDevice(self: *EventLoop, device: DeviceIO) !void {
        if (self.uinput_ff_slot != null or self.uhid_output_slot != null or self.native_rumble_slot != null) return error.DeviceSlotsClosed;
        if (self.device_count >= MAX_DEVICE_INTERFACES) return error.TooManyDevices;

        const slot = self.device_base + self.device_count;
        std.debug.assert(slot == self.fd_count);
        if (slot >= MAX_FDS) return error.TooManyFds;
        self.pollfds[slot] = device.pollfd();
        self.device_count += 1;
        self.fd_count += 1;
    }

    fn deltaHasImu(delta: GamepadStateDelta) bool {
        return delta.gyro_x != null or delta.gyro_y != null or delta.gyro_z != null or
            delta.accel_x != null or delta.accel_y != null or delta.accel_z != null;
    }

    fn emitDeltaOutputs(
        self: *EventLoop,
        ctx: EventLoopContext,
        out_state: state.GamepadState,
        has_imu: bool,
        now: i128,
    ) bool {
        if (has_imu and ctx.wasm_plugin != null and ctx.wasm_override_report) self.seen_imu_this_run = true;
        // Skip unchanged non-IMU frames only when an IMU stream exists to keep
        // stateless hidraw/UHID readers fed; non-IMU devices keep emitting.
        const has_imu_stream = ctx.interpreter.hasImuReport() or self.seen_imu_this_run;
        const skip_unchanged_non_imu = has_imu_stream and !has_imu and
            self.last_emitted_gamepad != null and
            std.meta.eql(self.last_emitted_gamepad.?, out_state);
        if (!skip_unchanged_non_imu) {
            self.emitGamepadOutput(ctx, out_state, now, "input") catch |err| {
                std.log.err("output.emit failed: {}", .{err});
                return false;
            };
        }
        if (has_imu) {
            if (ctx.imu_output) |imu_out| {
                imu_out.emit(out_state) catch |err| {
                    std.log.warn("imu emit failed: {}", .{err});
                };
            }
        }
        if (ctx.touchpad_output) |tp| tp.emitTouch(out_state) catch {};
        return true;
    }

    /// Apply one input delta: state, mapper, then every output. `raw` is the
    /// report it came from (empty for a synthesized neutral frame).
    fn dispatchInputDelta(
        self: *EventLoop,
        ctx: EventLoopContext,
        delta: GamepadStateDelta,
        interface_id: u8,
        raw: []const u8,
        dt_ms: u32,
        now: i128,
    ) void {
        const has_imu = deltaHasImu(delta);
        const input_buttons_before = self.gamepad_state.buttons;
        self.gamepad_state.applyDelta(delta);
        input_trace.logInputEdge(
            ctx.device_tag,
            interface_id,
            input_buttons_before,
            self.gamepad_state.buttons,
            raw,
            now,
        );

        if (ctx.mapper) |m| {
            const events = m.apply(delta, dt_ms, now) catch |err| {
                std.log.err("mapper.apply failed: {}", .{err});
                return;
            };
            if (events.timer_request) |tr| switch (tr) {
                .arm => |ms| armTimer(self.timer_fd, ms),
                .disarm => disarmTimer(self.timer_fd),
            };
            if (events.chord_switch_request) |idx| dispatchChordSwitch(idx);
            if (!self.emitDeltaOutputs(ctx, events.gamepad, has_imu, now)) return;
            if (ctx.aux_output) |ao| {
                if (events.aux.len > 0) ao.emitAux(events.aux.slice()) catch {};
            }
        } else {
            self.gamepad_state.synthesizeDpadAxes();
            _ = self.emitDeltaOutputs(ctx, self.gamepad_state, has_imu, now);
        }
    }

    fn emitGamepadOutput(
        self: *EventLoop,
        ctx: EventLoopContext,
        gamepad: state.GamepadState,
        now_ns: i128,
        cause: []const u8,
    ) OutputEmitError!void {
        try ctx.output.emit(gamepad);
        self.last_emitted_gamepad = gamepad;
        input_trace.logOutputEdge(
            ctx.device_tag,
            cause,
            self.diagnostic_output_buttons,
            gamepad.buttons,
            now_ns,
        );
        self.diagnostic_output_buttons = gamepad.buttons;
    }

    /// Replace pollfd entries for device slots with fds from new DeviceIO
    /// slice. The number of devices must match the original count.
    pub fn rebindDevices(self: *EventLoop, devices: []DeviceIO) !void {
        if (devices.len != self.device_count) return error.DeviceCountMismatch;
        for (devices, 0..) |dev, i| {
            self.pollfds[self.device_base + i] = dev.pollfd();
        }
        self.report_watch = [_]report_watch.ReportWatch{.{}} ** MAX_DEVICE_INTERFACES;
        self.sequence_gate.reset();
        self.disarmSequenceTimer();
        self.last_emitted_gamepad = null;
        self.seen_imu_this_run = false;
    }

    /// `.fresh` for reports without a `sequence` key. Keeps the silence timer
    /// armed while any sequence report is live.
    fn gateSequence(
        self: *EventLoop,
        interp: *const Interpreter,
        cr: *const interpreter_mod.CompiledReport,
        raw: []const u8,
        now: i128,
    ) sequence_gate.Verdict {
        const sq = cr.sequence orelse return .fresh;
        const idx = interp.reportIndex(cr);
        const verdict = self.sequence_gate.observe(idx, raw[sq.offset..][0..sq.size], now);
        if (verdict == .release) {
            if (!self.sequence_gate.anyLive()) self.disarmSequenceTimer();
        } else if (!self.sequence_timer_armed and self.sequence_gate.isLive(idx)) {
            self.armSequenceTimer(self.sequence_gate.release_after_ns);
        }
        return verdict;
    }

    fn armSequenceTimer(self: *EventLoop, ns: i128) void {
        const clamped: i64 = @intCast(@max(ns, 1));
        const spec = linux.itimerspec{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = @divTrunc(clamped, std.time.ns_per_s), .nsec = @rem(clamped, std.time.ns_per_s) },
        };
        if (linux.E.init(linux.timerfd_settime(self.sequence_timer_fd, .{}, &spec, null)) == .SUCCESS)
            self.sequence_timer_armed = true;
    }

    fn disarmSequenceTimer(self: *EventLoop) void {
        disarmTimer(self.sequence_timer_fd);
        self.sequence_timer_armed = false;
    }

    /// No fresh report for the full delay, stale or not: release once through
    /// the same path a stale-triggered release takes.
    fn onSequenceTimer(self: *EventLoop, ctx: EventLoopContext, now: i128) void {
        var expiry: [8]u8 = undefined;
        _ = posix.read(self.sequence_timer_fd, &expiry) catch {};
        self.sequence_timer_armed = false;
        const ex = self.sequence_gate.expire(now);
        if (ex.next_ns) |n| self.armSequenceTimer(n);
        if (!ex.release) return;
        if (ctx.generic_state) |gs| {
            // Zero every value, as quiesceOutputs does for generic devices.
            @memset(gs.values[0..gs.count], 0);
            if (ctx.generic_output) |go| go.emitGeneric(gs) catch {};
        } else {
            self.dispatchInputDelta(ctx, sequence_gate.neutralDelta(), 0, &.{}, takeElapsedDtMs(&self.last_ts, now), now);
        }
    }

    pub fn addUinputFf(self: *EventLoop, fd: posix.fd_t) !void {
        if (self.uinput_ff_slot != null or self.native_rumble_slot != null) return error.OutputSlotAlreadyRegistered;
        const slot = self.fd_count;
        if (slot >= MAX_FDS) return error.TooManyFds;
        self.pollfds[slot] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
        self.uinput_ff_slot = slot;
        self.fd_count += 1;
    }

    /// Register the primary UHID fd for `UHID_OUTPUT` polling.
    /// Only called when `[output.force_feedback].backend = "uhid"` and `kind = "pid"`.
    pub fn addUhidOutput(self: *EventLoop, fd: posix.fd_t) !void {
        if (self.uhid_output_slot != null or self.native_rumble_slot != null) return error.OutputSlotAlreadyRegistered;
        const slot = self.fd_count;
        if (slot >= MAX_FDS) return error.TooManyFds;
        self.pollfds[slot] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
        self.uhid_output_slot = slot;
        self.fd_count += 1;
    }

    /// Register only the native pump's nonblocking mailbox wake. The native
    /// UHID fd itself is deliberately absent from EventLoop so the pump
    /// remains its sole reader from pre-CREATE2 through teardown drain.
    pub fn addNativeUhidRumble(self: *EventLoop, device: *UhidDevice) !void {
        if (!device.hasNativePump()) return error.NativePumpNotRunning;
        if (self.native_rumble_slot != null or self.uinput_ff_slot != null or self.uhid_output_slot != null) {
            return error.OutputSlotAlreadyRegistered;
        }
        const fd = device.rumbleWakeFd();
        if (fd < 0) return error.NativePumpNotRunning;
        const slot = self.fd_count;
        if (slot >= MAX_FDS) return error.TooManyFds;
        self.pollfds[slot] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
        self.native_rumble_slot = slot;
        self.native_rumble_device = device;
        self.fd_count += 1;
    }

    fn startRumbleWriter(self: *EventLoop) !void {
        try self.rumble_writer.start();
        const fd = self.rumble_writer.completionFd();
        if (self.rumble_writer_slot) |slot| {
            self.pollfds[slot] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
            return;
        }
        const slot = self.fd_count;
        if (slot >= MAX_FDS) {
            self.rumble_writer.stop();
            return error.TooManyFds;
        }
        self.pollfds[slot] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
        self.rumble_writer_slot = slot;
        self.fd_count += 1;
    }

    fn nextRumbleGeneration(self: *EventLoop) u64 {
        self.rumble_generation +%= 1;
        if (self.rumble_generation == 0) self.rumble_generation = 1;
        return self.rumble_generation;
    }

    fn recordRumbleWrite(self: *EventLoop, now_ns: i128, frame: RumbleScheduler.Frame) void {
        self.last_rumble_ns = now_ns;
        if (frame.strong == 0 and frame.weak == 0) {
            self.nonzero_rumble_since_ns = null;
            self.stuck_rumble_reported = false;
        } else {
            self.nonzero_rumble_since_ns = now_ns;
        }
    }

    /// Deadline at which an unrelieved non-zero rumble becomes reportable.
    fn stuckRumbleDeadline(self: *const EventLoop) ?i128 {
        if (self.stuck_rumble_reported) return null;
        const since = self.nonzero_rumble_since_ns orelse return null;
        return since + self.stuck_rumble_ns;
    }

    /// Flush once per episode once a non-zero frame has been newest for `stuck_rumble_ns`.
    fn checkStuckRumble(self: *EventLoop, now_ns: i128) void {
        const deadline = self.stuckRumbleDeadline() orelse return;
        if (now_ns < deadline) return;
        self.stuck_rumble_reported = true;
        _ = flight_recorder.flush(.rumble_stuck);
    }

    /// Mark the device gone, stop the loop, and persist the trace window.
    fn markDisconnected(self: *EventLoop) void {
        self.disconnected = true;
        self.running = false;
        _ = flight_recorder.flush(.disconnect);
    }

    fn queuePendingRumble(self: *EventLoop, frame: RumbleScheduler.Frame, deadline_ns: i128, retry_count: u8, generation: u64) void {
        self.pending_rumble_frame = frame;
        self.pending_rumble_deadline_ns = deadline_ns;
        self.pending_rumble_retry_count = retry_count;
        self.pending_rumble_generation = generation;
    }

    fn clearPendingRumble(self: *EventLoop) void {
        self.pending_rumble_frame = null;
        self.pending_rumble_deadline_ns = null;
        self.pending_rumble_retry_count = 0;
        self.pending_rumble_generation = 0;
    }

    fn emitRumbleFrameForContext(
        self: *EventLoop,
        ctx: EventLoopContext,
        frame: RumbleScheduler.Frame,
        now_ns: i128,
        generation: u64,
        retry_count: u8,
    ) RumbleEmitResult {
        const alloc = ctx.allocator orelse {
            rumble_log.debug("[{s}] HID_WRITE: rumble unconfigured strong={d} weak={d} reason=missing allocator", .{ ctx.device_tag, frame.strong, frame.weak });
            self.clearPendingRumble();
            return .unconfigured;
        };
        const dcfg = ctx.device_config orelse {
            rumble_log.debug("[{s}] HID_WRITE: rumble unconfigured strong={d} weak={d} reason=missing device_config", .{ ctx.device_tag, frame.strong, frame.weak });
            self.clearPendingRumble();
            return .unconfigured;
        };
        const writer: ?*RumbleWriter = if (self.rumble_writer.isRunning()) &self.rumble_writer else null;
        const result = emitRumbleFrame(
            ctx.devices,
            alloc,
            dcfg,
            frame.strong,
            frame.weak,
            ctx.device_tag,
            writer,
            retry_count,
            generation,
        );
        if (result == .written or result == .queued) {
            if (result == .written) {
                self.recordRumbleWrite(now_ns, frame);
            }
            self.clearPendingRumble();
        } else if (result == .unconfigured or result == .permanent_failure) {
            self.clearPendingRumble();
        }
        return result;
    }

    fn handleRumbleDisconnect(self: *EventLoop, ctx: EventLoopContext, frame: RumbleScheduler.Frame) void {
        rumble_log.debug("[{s}] HID_WRITE: disconnected while emitting strong={d} weak={d}", .{
            ctx.device_tag, frame.strong, frame.weak,
        });
        self.clearPendingRumble();
        self.markDisconnected();
    }

    fn queueRumbleRetry(self: *EventLoop, ctx: EventLoopContext, frame: RumbleScheduler.Frame, now_ns: i128, generation: u64) void {
        const retry_count: u8 = if (self.pending_rumble_frame) |pending|
            if (pending.strong == frame.strong and pending.weak == frame.weak)
                self.pending_rumble_retry_count +| 1
            else
                1
        else
            1;

        if (retry_count > RUMBLE_MAX_RETRY_ATTEMPTS) {
            rumble_log.warn("[{s}] HID_WRITE: retry limit exceeded strong={d} weak={d}; dropping rumble frame and keeping input loop alive", .{
                ctx.device_tag, frame.strong, frame.weak,
            });
            _ = flight_recorder.flush(.rumble_write_dropped);
            self.clearPendingRumble();
            return;
        }

        self.queuePendingRumble(frame, now_ns + RUMBLE_RETRY_INTERVAL_NS, retry_count, generation);
    }

    fn emitOrQueueRumble(self: *EventLoop, ctx: EventLoopContext, frame: RumbleScheduler.Frame, now_ns: i128, generation: u64) void {
        switch (self.emitRumbleFrameForContext(ctx, frame, now_ns, generation, 0)) {
            .written, .queued, .unconfigured, .permanent_failure => {},
            .write_failed => self.queueRumbleRetry(ctx, frame, now_ns, generation),
            .disconnected => self.handleRumbleDisconnect(ctx, frame),
        }
    }

    fn handleNativeRumbleAt(self: *EventLoop, ctx: EventLoopContext, frame: RumbleScheduler.Frame, now_ns: i128) void {
        const generation = self.nextRumbleGeneration();
        const is_stop = frame.strong == 0 and frame.weak == 0;
        const min_interval_ns = rumbleMinIntervalNs(ctx.device_config);
        if (is_stop) {
            // STOP must not wait behind a throttled non-zero frame: cancel the
            // stale frame and emit zero immediately so rumble cannot stick.
            self.clearPendingRumble();
            self.emitOrQueueRumble(ctx, frame, now_ns, generation);
        } else {
            const elapsed = now_ns - self.last_rumble_ns;
            if (elapsed >= min_interval_ns) {
                self.emitOrQueueRumble(ctx, frame, now_ns, generation);
            } else {
                // The mailbox and this pending slot are both capacity one.
                // A newer native command replaces the older throttled frame
                // without moving the configured physical-write deadline.
                self.queuePendingRumble(frame, self.last_rumble_ns + min_interval_ns, 0, generation);
                rumble_log.debug("[{s}] NATIVE_RUMBLE: THROTTLED elapsed={d}ns", .{
                    ctx.device_tag, elapsedNsForLog(elapsed),
                });
            }
        }
        self.armRumbleTimer(null);
    }

    fn flushPendingRumbleIfDue(self: *EventLoop, ctx: EventLoopContext, now_ns: i128) void {
        const deadline = self.pending_rumble_deadline_ns orelse return;
        if (deadline > now_ns) return;
        const frame = self.pending_rumble_frame orelse {
            self.pending_rumble_deadline_ns = null;
            return;
        };
        const generation = self.pending_rumble_generation;
        const retry_count = self.pending_rumble_retry_count;
        switch (self.emitRumbleFrameForContext(ctx, frame, now_ns, generation, retry_count)) {
            .written, .queued, .unconfigured, .permanent_failure => {},
            .write_failed => self.queueRumbleRetry(ctx, frame, now_ns, generation),
            .disconnected => self.handleRumbleDisconnect(ctx, frame),
        }
    }

    fn handleRumbleWriterCompletion(self: *EventLoop, ctx: EventLoopContext) void {
        const completion = self.rumble_writer.takeCompletion() orelse return;
        const frame = RumbleScheduler.Frame{
            .strong = completion.frame.strong,
            .weak = completion.frame.weak,
        };
        switch (completion.result) {
            .written => {
                self.recordRumbleWrite(completion.completed_ns, frame);
                self.armRumbleTimer(self.rumble_scheduler.nextDeadline());
            },
            .disconnected => self.handleRumbleDisconnect(ctx, frame),
            .write_failed => {
                // A newer logical frame already waiting for its throttle
                // deadline wins over retrying this stale transport failure.
                if (completion.generation == self.rumble_generation and self.pending_rumble_frame == null) {
                    const retry_count = completion.retry_count +| 1;
                    if (retry_count > RUMBLE_MAX_RETRY_ATTEMPTS) {
                        rumble_log.warn("[{s}] HID_WRITE: retry limit exceeded strong={d} weak={d}; dropping rumble frame and keeping input loop alive", .{
                            ctx.device_tag, frame.strong, frame.weak,
                        });
                        _ = flight_recorder.flush(.rumble_write_dropped);
                    } else {
                        self.queuePendingRumble(frame, monotonicNs() + RUMBLE_RETRY_INTERVAL_NS, retry_count, completion.generation);
                    }
                }
                self.armRumbleTimer(self.rumble_scheduler.nextDeadline());
            },
        }
    }

    /// Resend LED / adaptive_trigger state when the active layer changed
    /// (or unconditionally with `force`).
    fn syncOutputState(self: *EventLoop, ctx: EventLoopContext, force: bool) void {
        const alloc = ctx.allocator orelse return;
        const dcfg = ctx.device_config orelse return;
        const mcfg = ctx.mapping_config orelse return;
        const gen: u32 = if (ctx.mapper) |m| m.layer_gen else 0;
        if (!force and gen == self.synced_layer_gen) return;
        self.synced_layer_gen = gen;
        const active = if (ctx.mapper) |m| m.activeLayer() else null;
        output_state.syncLayerOutput(ctx.devices, alloc, dcfg, mcfg, active, &self.output_applied);
    }

    fn armRumbleTimer(self: *EventLoop, scheduler_deadline_ns: ?i128) void {
        // Include the stuck deadline so an idle device still wakes to report it.
        const pending = minDeadline(scheduler_deadline_ns, self.pending_rumble_deadline_ns);
        armRumbleStopFd(self.rumble_stop_fd, minDeadline(pending, self.stuckRumbleDeadline()));
    }

    pub fn run(self: *EventLoop, ctx: EventLoopContext) !void {
        if (ctx.devices.len != self.device_count) {
            self.running = false;
            return error.DeviceCountMismatch;
        }

        self.running = true;
        errdefer self.running = false;
        if (ctx.allocator != null) {
            if (ctx.device_config) |dcfg| {
                if (hasPhysicalRumbleCommand(dcfg)) {
                    if (builtin.is_test and ctx.test_fail_rumble_writer_start) return error.TestRumbleWriterStartFailed;
                    try self.startRumbleWriter();
                }
            }
        }
        defer {
            self.rumble_writer.stop();
            if (self.rumble_writer_slot) |slot| {
                self.pollfds[slot] = .{ .fd = -1, .events = 0, .revents = 0 };
            }
            self.running = false;
        }
        var buf: [512]u8 = undefined;

        // run() is re-entered on startup, mapping switch and reconnect.
        self.syncOutputState(ctx, true);
        self.last_ts = monotonicNs();
        self.last_emitted_gamepad = null;
        self.seen_imu_this_run = false;

        const timeout: ?posix.timespec = if (ctx.poll_timeout_ms) |ms|
            .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) }
        else
            null;

        while (self.running) {
            _ = posix.ppoll(self.pollfds[0..self.fd_count], if (timeout) |*t| t else null, null) catch |err| switch (err) {
                error.SignalInterrupt => continue,
                else => {
                    std.log.err("ppoll failed: {}", .{err});
                    break;
                },
            };

            const now = monotonicNs();

            self.checkStuckRumble(now);

            // Heartbeat: log every 60s to confirm daemon is alive and trigger
            // log file reopen if the file was deleted.
            const heartbeat_interval: i128 = 60 * std.time.ns_per_s;
            if (now - self.last_heartbeat_ns >= heartbeat_interval) {
                self.last_heartbeat_ns = now;
                const slot_buf = fmtSchedulerSlots(self.rumble_scheduler.dumpSlots(), now);
                rumble_log.debug("[{s}] HEARTBEAT: alive {s}", .{ ctx.device_tag, slotStr(&slot_buf) });
            }

            // Check signalfd (slot 0)
            if (self.pollfds[Slots.signal].revents & posix.POLL.IN != 0) {
                var siginfo: [signalfd_siginfo_size]u8 = undefined;
                _ = posix.read(self.signal_fd, &siginfo) catch {};
                break;
            }

            // Check stop pipe (slot 1) — drain byte and return to caller
            if (self.pollfds[Slots.stop].revents & posix.POLL.IN != 0) {
                var drain: [1]u8 = undefined;
                _ = posix.read(self.stop_r, &drain) catch {};
                break;
            }

            // Layer, rumble-stop, and macro timerfds are drained after the
            // physical device fd loop below.

            // Check device fds
            for (ctx.devices, 0..) |dev, i| {
                if (i >= self.device_count) break;
                const slot = self.device_base + i;
                std.debug.assert(slot < self.fd_count);

                const revents = self.pollfds[slot].revents;
                const has_in = revents & posix.POLL.IN != 0;
                const has_hup = revents & (posix.POLL.HUP | posix.POLL.ERR) != 0;

                if (!has_in and has_hup) {
                    const disc_now = monotonicNs();
                    const disc_slots = fmtSchedulerSlots(self.rumble_scheduler.dumpSlots(), disc_now);
                    rumble_log.debug("[{s}] DISCONNECT: HUP/ERR on device slot {d} {s}", .{
                        ctx.device_tag, slot, slotStr(&disc_slots),
                    });
                    self.markDisconnected();
                    break;
                }

                if (!has_in) continue;

                // Drain all available frames from this device
                while (true) {
                    const n = dev.read(&buf) catch |err| switch (err) {
                        error.Again => break,
                        error.Disconnected => {
                            self.markDisconnected();
                            break;
                        },
                        error.Io => break,
                    };
                    if (n == 0) break;

                    const interface_id: u8 = if (ctx.device_config) |dcfg|
                        @intCast((device_cfg.interfaceForDeviceIndex(dcfg, i) orelse continue).id)
                    else
                        @intCast(i);

                    if (ctx.generic_state) |gs| {
                        // Generic path: match report, extract fields, emit directly
                        if (ctx.interpreter.matchReport(interface_id, buf[0..n])) |cr| {
                            if (buf[0..n].len >= @as(usize, @intCast(cr.src.size))) {
                                interpreter_mod.verifyChecksumCompiled(cr, buf[0..n]) catch continue;
                                const verdict = self.gateSequence(ctx.interpreter, cr, buf[0..n], now);
                                if (verdict == .drop) continue;
                                if (verdict == .release) {
                                    // Zero every value, as quiesceOutputs does for generic devices.
                                    @memset(gs.values[0..gs.count], 0);
                                } else {
                                    generic.extractGenericFields(gs, buf[0..n]);
                                }
                                if (ctx.generic_output) |go| go.emitGeneric(gs) catch {};
                            }
                        }
                    } else {
                        // Gamepad path
                        var maybe_delta: ?GamepadStateDelta = blk: {
                            if (ctx.wasm_plugin) |wp| {
                                if (ctx.wasm_override_report) {
                                    var out_buf: [64]u8 = undefined;
                                    switch (wp.processReport(buf[0..n], &out_buf)) {
                                        .override => |d| break :blk d,
                                        .drop => break :blk null,
                                        .passthrough => {},
                                    }
                                }
                            }
                            break :blk ctx.interpreter.processReport(interface_id, buf[0..n]) catch null;
                        };
                        const interpreted = ctx.wasm_plugin == null or !ctx.wasm_override_report;
                        if (interpreted and i < MAX_DEVICE_INTERFACES) {
                            if (ctx.interpreter.firstReportFor(interface_id)) |expected| {
                                if (self.report_watch[i].observe(maybe_delta != null, buf[0..n])) {
                                    const reason = ctx.interpreter.explainNoMatch(interface_id, buf[0..n]) orelse
                                        interpreter_mod.NoMatch{ .no_bytes_match = expected };
                                    logUnmatchedReports(ctx.device_tag, interface_id, reason, &self.report_watch[i]);
                                }
                            }
                            // Stale reports matched; only the delta is withheld.
                            if (maybe_delta != null) {
                                if (ctx.interpreter.matchReport(interface_id, buf[0..n])) |cr| {
                                    maybe_delta = switch (self.gateSequence(ctx.interpreter, cr, buf[0..n], now)) {
                                        .fresh => maybe_delta,
                                        .drop => null,
                                        .release => sequence_gate.neutralDelta(),
                                    };
                                }
                            }
                        }
                        if (maybe_delta) |delta| self.dispatchInputDelta(ctx, delta, interface_id, buf[0..n], takeElapsedDtMs(&self.last_ts, now), now);
                    }
                }
            }

            // Physical writes complete out of band. Consume their transport
            // result only after this cycle's physical input has been drained.
            if (self.rumble_writer_slot) |slot| {
                if (self.pollfds[slot].revents & posix.POLL.IN != 0) {
                    self.handleRumbleWriterCompletion(ctx);
                }
            }

            // Drain native rumble before the shared timerfd. When a mailbox
            // wake and a pending-frame deadline become ready together, the
            // newest native command replaces the stale pending frame before
            // the timer flushes it. EventLoop remains the only physical writer.
            if (self.native_rumble_slot) |slot| {
                if (self.pollfds[slot].revents & posix.POLL.IN != 0) {
                    if (self.native_rumble_device) |device| {
                        device.drainRumbleWake();
                        if (device.takeRumbleCommand()) |rumble_command| {
                            // Physical input/mapping work earlier in this poll
                            // cycle may be expensive. Sample again at the
                            // actual output boundary so last_rumble_ns tracks
                            // physical-write time rather than ppoll wake time.
                            const native_now_ns = monotonicNs();
                            self.handleNativeRumbleAt(ctx, .{
                                .strong = rumble_command.strong,
                                .weak = rumble_command.weak,
                            }, native_now_ns);
                        }
                    }
                }
            }

            // Check rumble auto-stop timerfd (slot 3). This may synchronously
            // write a HID rumble frame, so it follows physical input fds just
            // like the optional output-side FF drains.
            if (self.pollfds[Slots.rumble_stop].revents & posix.POLL.IN != 0) {
                var rs_expiry: [8]u8 = undefined;
                _ = posix.read(self.rumble_stop_fd, &rs_expiry) catch {};
                const now_ns = monotonicNs();
                const result = self.rumble_scheduler.onTimerExpired(now_ns);
                const slot_buf = fmtSchedulerSlots(self.rumble_scheduler.dumpSlots(), now_ns);
                rumble_log.debug("[{s}] TIMERFD: expired now={d} frame={?} next_dl={?d} {s}", .{
                    ctx.device_tag, now_ns, result.frame, result.next_deadline_ns, slotStr(&slot_buf),
                });
                if (result.frame) |frame| {
                    const generation = self.nextRumbleGeneration();
                    self.clearPendingRumble();
                    self.emitOrQueueRumble(ctx, frame, now_ns, generation);
                    if (self.pending_rumble_frame != null) rumble_log.debug("[{s}] TIMERFD: frame FAILED to emit; queued retry", .{ctx.device_tag});
                }
                self.flushPendingRumbleIfDue(ctx, now_ns);
                self.armRumbleTimer(result.next_deadline_ns);
            }

            // Check uinput FF fd after physical input fds. The optional FF fd
            // is appended after device slots, and preserving that priority keeps
            // rumble-heavy games from delaying controller input handling.
            if (self.uinput_ff_slot) |slot| {
                if (self.pollfds[slot].revents & posix.POLL.IN != 0) {
                    const ff_result = ctx.output.pollFf() catch |err| blk: {
                        rumble_log.debug("[{s}] FF_ERROR: pollFf failed err={}", .{ ctx.device_tag, err });
                        break :blk null;
                    };
                    if (ff_result) |ff_ev| {
                        const now_ns = monotonicNs();
                        const min_interval_ns = rumbleMinIntervalNs(ctx.device_config);
                        const is_stop = ff_ev.strong == 0 and ff_ev.weak == 0;
                        const scheduler_on = autoStopEnabled(ctx.device_config);

                        rumble_log.debug("[{s}] FF_EVENT: id={d} strong={d} weak={d} dur={d}ms is_stop={} sched_on={}", .{
                            ctx.device_tag,    ff_ev.effect_id, ff_ev.strong, ff_ev.weak,
                            ff_ev.duration_ms, is_stop,         scheduler_on,
                        });

                        if (is_stop) {
                            if (scheduler_on) {
                                const result = self.rumble_scheduler.onStop(ff_ev.effect_id);
                                const slot_buf = fmtSchedulerSlots(self.rumble_scheduler.dumpSlots(), now_ns);
                                rumble_log.debug("[{s}] FF_STOP: id={d} frame={?} next_dl={?d} {s}", .{
                                    ctx.device_tag,          ff_ev.effect_id,    result.frame,
                                    result.next_deadline_ns, slotStr(&slot_buf),
                                });
                                const frame_to_emit = result.frame orelse if (!result.active_after)
                                    RumbleScheduler.Frame{ .strong = 0, .weak = 0 }
                                else
                                    null;
                                if (frame_to_emit) |frame| {
                                    const generation = self.nextRumbleGeneration();
                                    self.clearPendingRumble();
                                    self.emitOrQueueRumble(ctx, frame, now_ns, generation);
                                    if (self.pending_rumble_frame != null) rumble_log.debug("[{s}] FF_STOP: frame FAILED to emit; queued retry", .{ctx.device_tag});
                                }
                                self.armRumbleTimer(result.next_deadline_ns);
                            } else {
                                rumble_log.debug("[{s}] FF_STOP: auto_stop disabled, direct zero frame", .{ctx.device_tag});
                                const generation = self.nextRumbleGeneration();
                                self.clearPendingRumble();
                                self.emitOrQueueRumble(ctx, .{ .strong = 0, .weak = 0 }, now_ns, generation);
                                if (self.pending_rumble_frame != null) rumble_log.debug("[{s}] FF_STOP: direct zero frame FAILED to emit; queued retry", .{ctx.device_tag});
                                self.armRumbleTimer(null);
                            }
                        } else {
                            if (scheduler_on) {
                                const result = self.rumble_scheduler.onPlay(
                                    ff_ev.effect_id,
                                    ff_ev.strong,
                                    ff_ev.weak,
                                    ff_ev.duration_ms,
                                    now_ns,
                                );
                                const slot_buf = fmtSchedulerSlots(self.rumble_scheduler.dumpSlots(), now_ns);
                                rumble_log.debug("[{s}] FF_PLAY: id={d} dur={d}ms frame={?} next_dl={?d} {s}", .{
                                    ctx.device_tag,          ff_ev.effect_id,    ff_ev.duration_ms, result.frame,
                                    result.next_deadline_ns, slotStr(&slot_buf),
                                });
                                if (result.frame) |frame| {
                                    const generation = self.nextRumbleGeneration();
                                    const elapsed = now_ns - self.last_rumble_ns;
                                    if (elapsed >= min_interval_ns) {
                                        self.emitOrQueueRumble(ctx, frame, now_ns, generation);
                                        if (self.pending_rumble_frame != null) rumble_log.debug("[{s}] FF_PLAY: emitRumbleFrame FAILED id={d}; queued retry", .{ ctx.device_tag, ff_ev.effect_id });
                                    } else {
                                        self.queuePendingRumble(frame, self.last_rumble_ns + min_interval_ns, 0, generation);
                                        rumble_log.debug("[{s}] FF_PLAY: THROTTLED id={d} elapsed={d}ns", .{
                                            ctx.device_tag, ff_ev.effect_id, elapsedNsForLog(elapsed),
                                        });
                                    }
                                }
                                self.armRumbleTimer(result.next_deadline_ns);
                            } else {
                                const generation = self.nextRumbleGeneration();
                                const elapsed = now_ns - self.last_rumble_ns;
                                if (elapsed >= min_interval_ns) {
                                    self.emitOrQueueRumble(ctx, .{ .strong = ff_ev.strong, .weak = ff_ev.weak }, now_ns, generation);
                                    if (self.pending_rumble_frame != null) rumble_log.debug("[{s}] FF_PLAY: emitRumbleFrame FAILED id={d}; queued retry", .{ ctx.device_tag, ff_ev.effect_id });
                                } else {
                                    self.queuePendingRumble(.{ .strong = ff_ev.strong, .weak = ff_ev.weak }, self.last_rumble_ns + min_interval_ns, 0, generation);
                                    rumble_log.debug("[{s}] FF_PLAY: THROTTLED id={d} elapsed={d}ns", .{
                                        ctx.device_tag, ff_ev.effect_id, elapsedNsForLog(elapsed),
                                    });
                                }
                                self.armRumbleTimer(null);
                            }
                        }
                    }
                }
            }

            // Drain UHID_OUTPUT events. Only active when uhid_output_slot is set
            // (backend=uhid, kind=pid). This is also output-side work, so it
            // follows physical input fd handling.
            if (self.uhid_output_slot) |slot| {
                if (self.pollfds[slot].revents & posix.POLL.IN != 0) {
                    if (ctx.uhid_primary) |uhid_dev| {
                        var uhid_buf: [uhid_mod.UHID_EVENT_SIZE]u8 = undefined;
                        while (true) {
                            const report = uhid_dev.pollOutputReport(&uhid_buf) catch break;
                            const r = report orelse break;
                            if (uhid_dev.output_cb) |cb| {
                                cb(uhid_dev.output_ctx.?, r);
                            }
                        }
                    }
                }
            }

            // Layer timerfd (slot 2): drained after device fds so an on-wakeup
            // tap release reaches apply() before PENDING is promoted to ACTIVE.
            // Routes to the layer-only expiry handler so a concurrent macro fd
            // expiry on slot 4 does not cause the layer half to run twice.
            if (self.pollfds[Slots.layer_timer].revents & posix.POLL.IN != 0) {
                var expiry: [8]u8 = undefined;
                _ = posix.read(self.timer_fd, &expiry) catch {};
                if (ctx.mapper) |m| {
                    const events = m.onLayerTimerExpiredAt(now);
                    if (events.gamepad) |gamepad| {
                        self.emitGamepadOutput(ctx, gamepad, now, "layer_timer") catch |err| {
                            std.log.err("output.emit failed: {}", .{err});
                        };
                    }
                    if (events.aux.len > 0) {
                        if (ctx.aux_output) |ao| ao.emitAux(events.aux.slice()) catch {};
                    }
                }
            }

            if (self.pollfds[Slots.keepalive].revents & posix.POLL.IN != 0) {
                self.onKeepalive(ctx.devices);
            }

            if (self.pollfds[Slots.sequence_timer].revents & posix.POLL.IN != 0) {
                self.onSequenceTimer(ctx, now);
            }

            // Macro timerfd (slot 4): separate fd so macro delays cannot be
            // clobbered by layer-hold arm/disarm. Routes to the macro-only
            // expiry handler — must not promote a PENDING layer when a macro
            // `delay` shorter than hold_timeout fires.
            if (self.pollfds[Slots.macro_timer].revents & posix.POLL.IN != 0) {
                var expiry: [8]u8 = undefined;
                _ = posix.read(self.macro_timer_fd, &expiry) catch {};
                if (ctx.mapper) |m| {
                    const events = m.onMacroTimerExpiredEvents(now);
                    if (events.gamepad) |gamepad| {
                        self.emitGamepadOutput(ctx, gamepad, now, "macro_timer") catch |err| {
                            std.log.err("output.emit failed: {}", .{err});
                        };
                    }
                    if (events.aux.len > 0) {
                        if (ctx.aux_output) |ao| ao.emitAux(events.aux.slice()) catch {};
                    }
                }
            }

            self.syncOutputState(ctx, false);
        }
        self.running = false;
    }

    /// Interrupt a blocking ppoll in run() from another thread.
    pub fn stop(self: *EventLoop) void {
        _ = posix.write(self.stop_w, &[_]u8{1}) catch {};
    }

    pub fn quiesceTimersAndRumble(
        self: *EventLoop,
        devices: []DeviceIO,
        alloc: std.mem.Allocator,
        dcfg: ?*const DeviceConfig,
        tag: []const u8,
    ) void {
        quiesceTimersAndRumbleImpl(self, devices, alloc, dcfg, tag);
    }

    pub fn deinit(self: *EventLoop) void {
        self.rumble_writer.stop();
        posix.close(self.signal_fd);
        posix.close(self.stop_r);
        posix.close(self.stop_w);
        posix.close(self.timer_fd);
        posix.close(self.rumble_stop_fd);
        posix.close(self.macro_timer_fd);
        posix.close(self.keepalive_fd);
        posix.close(self.sequence_timer_fd);
    }

    /// Re-send `bytes` (zero-padded to `report_size`) on `devices[dev_idx]`.
    /// With a burst, the first `count` sends are `burst.interval_ms` apart
    /// starting immediately; every later send is `interval_ms` apart.
    pub fn armKeepalive(self: *EventLoop, dev_idx: usize, bytes: []const u8, report_size: usize, interval_ms: u32) void {
        self.armKeepaliveEx(dev_idx, bytes, report_size, interval_ms, null, null);
    }

    pub fn armKeepaliveEx(
        self: *EventLoop,
        dev_idx: usize,
        bytes: []const u8,
        report_size: usize,
        interval_ms: u32,
        counter: ?device_cfg.KeepaliveCounter,
        burst: ?device_cfg.KeepaliveBurst,
    ) void {
        var ka = Keepalive{ .dev_idx = dev_idx, .interval_ms = interval_ms };
        const n = @min(bytes.len, ka.buf.len);
        @memcpy(ka.buf[0..n], bytes[0..n]);
        ka.len = @min(@max(n, report_size), ka.buf.len);
        if (counter) |c| {
            ka.counter_offset = @intCast(c.offset);
            ka.counter_min = @intCast(c.min);
            ka.counter_max = @intCast(c.max);
            ka.next = ka.counter_min;
        }
        var first_ms: u32 = interval_ms;
        if (burst) |b| {
            ka.burst_left = @intCast(b.count);
            ka.burst_interval_ms = @intCast(b.interval_ms);
            first_ms = 1;
        }
        self.keepalive = ka;
        self.armKeepaliveTimer(first_ms);
    }

    fn armKeepaliveTimer(self: *EventLoop, ms: u32) void {
        const ns: i64 = @as(i64, ms) * std.time.ns_per_ms;
        const spec = linux.itimerspec{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = @divTrunc(ns, std.time.ns_per_s), .nsec = @rem(ns, std.time.ns_per_s) },
        };
        _ = linux.timerfd_settime(self.keepalive_fd, .{}, &spec, null);
    }

    pub fn disarmKeepalive(self: *EventLoop) void {
        self.keepalive = null;
        disarmTimer(self.keepalive_fd);
    }

    fn onKeepalive(self: *EventLoop, devices: []DeviceIO) void {
        var expiry: [8]u8 = undefined;
        _ = posix.read(self.keepalive_fd, &expiry) catch {};
        const ka = &(self.keepalive orelse return);
        if (ka.dev_idx >= devices.len) return;
        self.armKeepaliveTimer(ka.step(devices[ka.dev_idx]));
    }
};

const Keepalive = struct {
    dev_idx: usize,
    buf: [64]u8 = .{0} ** 64,
    len: usize = 0,
    write_failed: bool = false,
    interval_ms: u32,
    counter_offset: ?usize = null,
    counter_min: u8 = 0,
    counter_max: u8 = 255,
    next: u8 = 0,
    burst_left: u32 = 0,
    burst_interval_ms: u32 = 0,

    /// Send one packet and return the delay in ms until the next one.
    fn step(self: *Keepalive, dev: DeviceIO) u32 {
        if (self.counter_offset) |off| {
            self.buf[off] = self.next;
            self.next = if (self.next >= self.counter_max) self.counter_min else self.next + 1;
        }
        dev.write(self.buf[0..self.len]) catch |err| {
            if (!self.write_failed) std.log.warn("init keepalive write failed: {}", .{err});
            self.write_failed = true;
            return self.advance();
        };
        self.write_failed = false;
        return self.advance();
    }

    fn advance(self: *Keepalive) u32 {
        if (self.burst_left == 0) return self.interval_ms;
        self.burst_left -= 1;
        return if (self.burst_left == 0) self.interval_ms else self.burst_interval_ms;
    }
};

// --- tests ---

const testing = std.testing;
const MockDeviceIO = @import("test/mock_device_io.zig").MockDeviceIO;
const uinput = @import("io/uinput.zig");

test "event_loop: monotonicNs is backed by CLOCK_MONOTONIC (not wall clock)" {
    // All scheduler deadlines and timerfd arm computations MUST come from
    // CLOCK_MONOTONIC so NTP slews, suspend/resume, and manual wall-clock
    // adjustments cannot make auto-stop deadlines fire early, late, or be
    // lost entirely. Zig 0.15's std.time.nanoTimestamp() returns
    // CLOCK_REALTIME on Linux, so padctl uses this local monotonicNs()
    // helper instead. This test pins the implementation.
    const a = monotonicNs();
    const ts = try posix.clock_gettime(.MONOTONIC);
    const mono: i128 = @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);

    // Our helper and a direct clock_gettime(.MONOTONIC) read must agree
    // within a generous 10ms window (test execution overhead + scheduler
    // jitter). Anything beyond that means monotonicNs is reading a
    // different clock.
    const diff: i128 = if (a > mono) a - mono else mono - a;
    try testing.expect(diff < 10 * std.time.ns_per_ms);

    // Must be strictly positive and monotonically non-decreasing.
    try testing.expect(a > 0);
    const b = monotonicNs();
    try testing.expect(b >= a);
}

test "event_loop: EventLoop.addUinputFf registers fd and increments fd_count" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    const pfds = try posix.pipe2(.{ .NONBLOCK = true });
    defer posix.close(pfds[0]);
    defer posix.close(pfds[1]);

    try loop.addUinputFf(pfds[0]);
    // Fixed slots 0..6 are signalfd, stop_pipe, layer timer_fd,
    // rumble_stop_fd, macro_timer_fd, keepalive_fd, sequence_timer_fd; the FF
    // fd lands right after them.
    try testing.expectEqual(@as(usize, FIXED_SLOT_COUNT + 1), loop.fd_count);
    try testing.expectEqual(@as(usize, 0), loop.device_count);
    try testing.expectEqual(@as(?usize, FIXED_SLOT_COUNT), loop.uinput_ff_slot);
    try testing.expectEqual(pfds[0], loop.pollfds[Slots.device_base].fd);
}

test "event_loop: EventLoop: Disconnected device causes loop to exit without panic" {
    const allocator = testing.allocator;
    var mock = try MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();

    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    const dev = mock.deviceIO();
    try loop.addDevice(dev);

    // Noop OutputDevice
    const NoopOutput = struct {
        fn emit(_: *anyopaque, _: state.GamepadState) uinput.EmitError!void {}
        fn pollFf(_: *anyopaque) uinput.PollFfError!?uinput.FfEvent {
            return null;
        }
        fn close(_: *anyopaque) void {}
        const vtable = uinput.OutputDevice.VTable{ .emit = emit, .poll_ff = pollFf, .close = close };
    };
    var noop_sentinel: u8 = 0;
    const output = uinput.OutputDevice{ .ptr = &noop_sentinel, .vtable = &NoopOutput.vtable };

    const interp_toml =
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
        \\size = 1
    ;
    const config_device = @import("config/device.zig");
    const parsed_dev = try config_device.parseString(allocator, interp_toml);
    defer parsed_dev.deinit();
    const interp = Interpreter.init(&parsed_dev.value);

    var devs = [_]DeviceIO{dev};
    const ctx = EventLoopContext{
        .devices = &devs,
        .interpreter = &interp,
        .output = output,
        .poll_timeout_ms = 100,
    };

    // Inject disconnect before run() — loop should read Disconnected and exit
    try mock.injectDisconnect();

    try loop.run(ctx);
    try testing.expect(!loop.running);
}

test "event_loop: EventLoop.initManaged creates eventfd and timerfds" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    try testing.expect(loop.signal_fd >= 0);
    try testing.expect(loop.timer_fd >= 0);
    try testing.expect(loop.rumble_stop_fd >= 0);
    // slot 0 = eventfd, slot 1 = stop_pipe, slot 2 = layer timer_fd,
    // slot 3 = rumble-stop timerfd, slot 4 = macro timerfd
    try testing.expect(loop.macro_timer_fd >= 0);
    try testing.expect(loop.sequence_timer_fd >= 0);
    try testing.expectEqual(@as(usize, FIXED_SLOT_COUNT), loop.fd_count);
    try testing.expectEqual(@as(usize, 0), loop.device_count);
}

test "event_loop: EventLoop.stop wakes ppoll" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    loop.stop();
    var pfd = [1]posix.pollfd{.{ .fd = loop.stop_r, .events = posix.POLL.IN, .revents = 0 }};
    const ready = try posix.poll(&pfd, 0);
    try testing.expectEqual(@as(usize, 1), ready);
}

test "event_loop: EventLoop.addDevice registers fd" {
    const allocator = testing.allocator;
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    var mock = try MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();
    const dev = mock.deviceIO();

    try loop.addDevice(dev);
    // Fixed slots: 0=signalfd, 1=stop_pipe, 2=layer timer_fd,
    // 3=rumble_stop_fd, 4=macro timerfd, 5=keepalive, 6=sequence timer. First
    // device lands at Slots.device_base.
    try testing.expectEqual(@as(usize, FIXED_SLOT_COUNT + 1), loop.fd_count);
    try testing.expectEqual(@as(usize, 1), loop.device_count);
    try testing.expectEqual(mock.pipe_r, loop.pollfds[Slots.device_base].fd);
}

test "event_loop: EventLoop.addDevice rejects beyond device interface limit" {
    const allocator = testing.allocator;
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    var mocks: [MAX_DEVICE_INTERFACES]MockDeviceIO = undefined;
    for (0..MAX_DEVICE_INTERFACES) |i| {
        mocks[i] = try MockDeviceIO.init(allocator, &.{});
    }
    defer for (0..MAX_DEVICE_INTERFACES) |i| mocks[i].deinit();

    for (0..MAX_DEVICE_INTERFACES) |i| {
        const dev = mocks[i].deviceIO();
        try loop.addDevice(dev);
    }

    try testing.expectEqual(MAX_DEVICE_INTERFACES, loop.device_count);
    try testing.expectEqual(FIXED_SLOT_COUNT + MAX_DEVICE_INTERFACES, loop.fd_count);

    var extra = try MockDeviceIO.init(allocator, &.{});
    defer extra.deinit();
    const extra_dev = extra.deviceIO();
    try testing.expectError(error.TooManyDevices, loop.addDevice(extra_dev));
}

test "event_loop: EventLoop.addDevice rejects after output slots are registered" {
    const allocator = testing.allocator;
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    const pfds = try posix.pipe2(.{ .NONBLOCK = true });
    defer posix.close(pfds[0]);
    defer posix.close(pfds[1]);
    try loop.addUinputFf(pfds[0]);

    var mock = try MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();
    try testing.expectError(error.DeviceSlotsClosed, loop.addDevice(mock.deviceIO()));
}

test "event_loop: EventLoop output slots append after device slots" {
    const allocator = testing.allocator;
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    var mock_a = try MockDeviceIO.init(allocator, &.{});
    defer mock_a.deinit();
    var mock_b = try MockDeviceIO.init(allocator, &.{});
    defer mock_b.deinit();
    try loop.addDevice(mock_a.deviceIO());
    try loop.addDevice(mock_b.deviceIO());

    const ff_pipe = try posix.pipe2(.{ .NONBLOCK = true });
    defer posix.close(ff_pipe[0]);
    defer posix.close(ff_pipe[1]);
    const uhid_pipe = try posix.pipe2(.{ .NONBLOCK = true });
    defer posix.close(uhid_pipe[0]);
    defer posix.close(uhid_pipe[1]);

    try loop.addUinputFf(ff_pipe[0]);
    try loop.addUhidOutput(uhid_pipe[0]);

    try testing.expectEqual(@as(usize, 2), loop.device_count);
    try testing.expectEqual(@as(?usize, Slots.device_base + 2), loop.uinput_ff_slot);
    try testing.expectEqual(@as(?usize, Slots.device_base + 3), loop.uhid_output_slot);
    try testing.expectEqual(@as(usize, FIXED_SLOT_COUNT + 4), loop.fd_count);
    try testing.expectEqual(ff_pipe[0], loop.pollfds[Slots.device_base + 2].fd);
    try testing.expectEqual(uhid_pipe[0], loop.pollfds[Slots.device_base + 3].fd);
}

test "event_loop: EventLoop output slot registration rejects duplicates" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    const ff_pipe = try posix.pipe2(.{ .NONBLOCK = true });
    defer posix.close(ff_pipe[0]);
    defer posix.close(ff_pipe[1]);
    const uhid_pipe = try posix.pipe2(.{ .NONBLOCK = true });
    defer posix.close(uhid_pipe[0]);
    defer posix.close(uhid_pipe[1]);

    try loop.addUinputFf(ff_pipe[0]);
    try testing.expectError(error.OutputSlotAlreadyRegistered, loop.addUinputFf(ff_pipe[0]));

    try loop.addUhidOutput(uhid_pipe[0]);
    try testing.expectError(error.OutputSlotAlreadyRegistered, loop.addUhidOutput(uhid_pipe[0]));
}

test "event_loop: EventLoop.rebindDevices rejects device count mismatch" {
    const allocator = testing.allocator;
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    var mock = try MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();
    try loop.addDevice(mock.deviceIO());

    var empty = [_]DeviceIO{};
    try testing.expectError(error.DeviceCountMismatch, loop.rebindDevices(&empty));
}

test "event_loop: EventLoop.run rejects device count mismatch before polling" {
    const allocator = testing.allocator;
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    var mock = try MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();
    try loop.addDevice(mock.deviceIO());

    const parsed = try device_mod.parseString(allocator, minimal_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    const NoopOutput = struct {
        fn emit(_: *anyopaque, _: state.GamepadState) uinput.EmitError!void {}
        fn pollFf(_: *anyopaque) uinput.PollFfError!?uinput.FfEvent {
            return null;
        }
        fn close(_: *anyopaque) void {}
        const vtable = uinput.OutputDevice.VTable{ .emit = emit, .poll_ff = pollFf, .close = close };
    };
    var noop_sentinel: u8 = 0;
    const output = uinput.OutputDevice{ .ptr = &noop_sentinel, .vtable = &NoopOutput.vtable };

    loop.running = true;
    var empty = [_]DeviceIO{};
    try testing.expectError(error.DeviceCountMismatch, loop.run(.{
        .devices = &empty,
        .interpreter = &interp,
        .output = output,
        .poll_timeout_ms = 1,
    }));
    try testing.expect(!loop.running);
}

test "event_loop: armTimer / disarmTimer: arm then disarm does not leave fd readable" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    armTimer(loop.timer_fd, 5000); // 5 seconds — will not fire during test
    disarmTimer(loop.timer_fd);

    // After disarm, timerfd should not be readable
    var pfd = [1]posix.pollfd{.{ .fd = loop.timer_fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = try posix.poll(&pfd, 0);
    try testing.expectEqual(@as(usize, 0), ready);
}

test "event_loop: quiesceTimersAndRumble disarms layer macro and rumble timers" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    armTimer(loop.timer_fd, 5000);
    armTimer(loop.macro_timer_fd, 5000);
    armRumbleStopFd(loop.rumble_stop_fd, monotonicNs() + 5 * std.time.ns_per_s);
    loop.last_rumble_ns = monotonicNs();
    _ = loop.rumble_scheduler.onPlay(0, 0x8000, 0x4000, 1000, loop.last_rumble_ns);

    loop.quiesceTimersAndRumble(&.{}, testing.allocator, null, "test");

    var pfds = [_]posix.pollfd{
        .{ .fd = loop.timer_fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = loop.macro_timer_fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = loop.rumble_stop_fd, .events = posix.POLL.IN, .revents = 0 },
    };
    const ready = try posix.poll(&pfds, 0);
    try testing.expectEqual(@as(usize, 0), ready);
    try testing.expectEqual(@as(i128, 0), loop.last_rumble_ns);
}

test "event_loop: armTimer: fires after timeout" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    armTimer(loop.timer_fd, 20); // 20ms

    var pfd = [1]posix.pollfd{.{ .fd = loop.timer_fd, .events = posix.POLL.IN, .revents = 0 }};
    // Wait up to 200ms for the timer to fire
    const ready = try posix.poll(&pfd, 200);
    try testing.expectEqual(@as(usize, 1), ready);

    // Consume 8 bytes — must not block
    var expiry: [8]u8 = undefined;
    const n = try posix.read(loop.timer_fd, &expiry);
    try testing.expectEqual(@as(usize, 8), n);
}

test "event_loop: EventLoop timerfd: mapper.onLayerTimerExpired invoked on timer expiry" {
    const allocator = testing.allocator;
    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    var mock = try MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();
    const dev = mock.deviceIO();
    try loop.addDevice(dev);

    // Arm for 20ms, then run the loop
    armTimer(loop.timer_fd, 20);

    const mapper_empty = try mapping_mod.parseString(allocator,
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
    );
    defer mapper_empty.deinit();

    var m = try mapper_mod.Mapper.init(&mapper_empty.value, loop.macro_timer_fd, allocator);
    defer m.deinit();

    // Put layer in PENDING so timer expiry advances it to ACTIVE
    _ = m.layer.onTriggerPress("aim", 200, 0);

    const parsed = try device_mod.parseString(allocator, minimal_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    const MockOut = struct {
        fn outputDevice() uinput.OutputDevice {
            return .{ .ptr = undefined, .vtable = &vtable };
        }
        const vtable = uinput.OutputDevice.VTable{
            .emit = mockEmit,
            .poll_ff = mockPollFf,
            .close = mockClose,
        };
        fn mockEmit(_: *anyopaque, _: state.GamepadState) uinput.EmitError!void {}
        fn mockPollFf(_: *anyopaque) uinput.PollFfError!?uinput.FfEvent {
            return null;
        }
        fn mockClose(_: *anyopaque) void {}
    };

    const RunCtx = struct {
        loop: *EventLoop,
        elc: EventLoopContext,
    };
    var devs = [_]DeviceIO{dev};
    var ctx = RunCtx{
        .loop = &loop,
        .elc = .{ .devices = &devs, .interpreter = &interp, .output = MockOut.outputDevice(), .mapper = &m, .poll_timeout_ms = 100 },
    };

    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(c.elc);
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});
    std.Thread.sleep(150 * std.time.ns_per_ms);
    loop.stop();
    thread.join();

    // Timer expiry should have advanced aim layer from PENDING to ACTIVE
    try testing.expect(m.layer.tap_hold != null);
    try testing.expect(m.layer.tap_hold.?.layer_activated);
}

const MockOutput = @import("test/mock_output.zig").MockOutput;

const device_mod = @import("config/device.zig");

// intentionally minimal; not a vader5 fixture
const minimal_toml =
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

test "event_loop: rumble template OOM queues retry as write failure" {
    const allocator = testing.allocator;

    const rumble_toml =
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
        \\size = 1
        \\[commands.rumble]
        \\interface = 0
        \\template = "00 08 00 {strong:u8} {weak:u8} 00 00 00"
    ;
    const parsed = try device_mod.parseString(allocator, rumble_toml);
    defer parsed.deinit();

    var mock_dev = try MockDeviceIO.init(allocator, &.{});
    defer mock_dev.deinit();
    var devs = [_]DeviceIO{mock_dev.deviceIO()};

    var failing = testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const result = emitRumbleFrame(&devs, failing.allocator(), &parsed.value, 0x8000, 0x4000, "test", null, 0, 0);

    try testing.expectEqual(RumbleEmitResult.write_failed, result);
    try testing.expectEqual(@as(usize, 0), mock_dev.write_log.items.len);
}

test "event_loop: oversized rumble frame is permanent and does not queue retry" {
    const allocator = testing.allocator;

    var template: std.ArrayList(u8) = .{};
    defer template.deinit(allocator);
    for (0..rumble_writer_mod.MAX_FRAME_BYTES + 1) |i| {
        if (i != 0) try template.append(allocator, ' ');
        try template.appendSlice(allocator, "00");
    }
    const rumble_toml = try std.fmt.allocPrint(allocator,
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
        \\size = 1
        \\[commands.rumble]
        \\interface = 0
        \\template = "{s}"
    , .{template.items});
    defer allocator.free(rumble_toml);
    const parsed = try device_mod.parseString(allocator, rumble_toml);
    defer parsed.deinit();

    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    try loop.rumble_writer.start();
    defer loop.rumble_writer.stop();
    var mock_dev = try MockDeviceIO.init(allocator, &.{});
    defer mock_dev.deinit();
    var devices = [_]DeviceIO{mock_dev.deviceIO()};
    const interpreter = Interpreter.init(&parsed.value);
    var output = MockOutput.init(allocator);
    defer output.deinit();
    const ctx = EventLoopContext{
        .devices = &devices,
        .interpreter = &interpreter,
        .output = output.outputDevice(),
        .allocator = allocator,
        .device_config = &parsed.value,
    };

    loop.emitOrQueueRumble(ctx, .{ .strong = 0x8000, .weak = 0x4000 }, monotonicNs(), loop.nextRumbleGeneration());

    try testing.expectEqual(@as(?RumbleScheduler.Frame, null), loop.pending_rumble_frame);
    try testing.expectEqual(@as(?i128, null), loop.pending_rumble_deadline_ns);
    try testing.expectEqual(@as(usize, 0), mock_dev.write_log.items.len);
}

test "event_loop: native throttle honors command cadence while stop cancels pending" {
    const allocator = testing.allocator;
    const rumble_toml =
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
        \\size = 1
        \\[commands.rumble]
        \\interface = 0
        \\template = "00 08 00 {strong:u8} {weak:u8} 00 00 00"
        \\min_interval_ms = 100
    ;
    const parsed = try device_mod.parseString(allocator, rumble_toml);
    defer parsed.deinit();
    const interpreter = Interpreter.init(&parsed.value);

    var mock_dev = try MockDeviceIO.init(allocator, &.{});
    defer mock_dev.deinit();
    var devices = [_]DeviceIO{mock_dev.deviceIO()};
    var output = MockOutput.init(allocator);
    defer output.deinit();

    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    const ctx = EventLoopContext{
        .devices = &devices,
        .interpreter = &interpreter,
        .output = output.outputDevice(),
        .allocator = allocator,
        .device_config = &parsed.value,
        .device_tag = "native-throttle-test",
    };

    const base = monotonicNs();
    loop.last_rumble_ns = base;
    const first = RumbleScheduler.Frame{ .strong = 0x1100, .weak = 0x2200 };
    const latest = RumbleScheduler.Frame{ .strong = 0x6600, .weak = 0x9900 };
    loop.handleNativeRumbleAt(ctx, first, base + std.time.ns_per_ms);
    loop.handleNativeRumbleAt(ctx, latest, base + 2 * std.time.ns_per_ms);

    try testing.expectEqual(@as(usize, 0), mock_dev.write_log.items.len);
    try testing.expectEqual(latest, loop.pending_rumble_frame.?);
    try testing.expectEqual(@as(?i128, base + 100 * std.time.ns_per_ms), loop.pending_rumble_deadline_ns);

    // A zero frame is a safety command: it cancels the stale non-zero frame
    // and writes immediately. Its successful completion starts the next
    // physical cadence window just like every other successful report.
    loop.handleNativeRumbleAt(ctx, .{ .strong = 0, .weak = 0 }, base + 3 * std.time.ns_per_ms);
    try testing.expectEqual(@as(?RumbleScheduler.Frame, null), loop.pending_rumble_frame);
    try testing.expectEqual(@as(?i128, null), loop.pending_rumble_deadline_ns);
    try testing.expectEqual(base + 3 * std.time.ns_per_ms, loop.last_rumble_ns);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, mock_dev.write_log.items);

    loop.handleNativeRumbleAt(ctx, latest, base + 4 * std.time.ns_per_ms);
    try testing.expectEqual(latest, loop.pending_rumble_frame.?);
    loop.flushPendingRumbleIfDue(ctx, base + 13 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 8), mock_dev.write_log.items.len);
    loop.flushPendingRumbleIfDue(ctx, base + 103 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 16), mock_dev.write_log.items.len);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08, 0x00, 0x66, 0x99, 0x00, 0x00, 0x00 }, mock_dev.write_log.items[8..16]);
}

test "event_loop: EventLoop mini: device frame dispatched to interpreter and output" {
    const allocator = testing.allocator;

    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    // frame: match byte 0x01, left_x = 500 (i16le)
    var frame: [3]u8 = undefined;
    frame[0] = 0x01;
    std.mem.writeInt(i16, frame[1..3], 500, .little);

    var mock = try MockDeviceIO.init(allocator, &.{&frame});
    defer mock.deinit();
    const dev = mock.deviceIO();
    try loop.addDevice(dev);

    const parsed = try device_mod.parseString(allocator, minimal_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    var out = MockOutput.init(allocator);
    defer out.deinit();
    const output = out.outputDevice();

    try mock.signal();

    const RunCtx = struct {
        loop: *EventLoop,
        elc: EventLoopContext,
    };
    var devs = [_]DeviceIO{dev};
    var ctx = RunCtx{
        .loop = &loop,
        .elc = .{ .devices = &devs, .interpreter = &interp, .output = output, .poll_timeout_ms = 100 },
    };

    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(c.elc);
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});

    std.Thread.sleep(10 * std.time.ns_per_ms);
    loop.stop();
    thread.join();

    try testing.expectEqual(@as(i16, 500), loop.gamepad_state.ax);
    try testing.expectEqual(@as(usize, 1), out.diffs.items.len);
    try testing.expectEqual(@as(?i16, 500), out.diffs.items[0].ax);
}

test "event_loop: reports that never match a [[report]] are flagged once" {
    const allocator = testing.allocator;

    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    // minimal_toml matches byte 0x01; 0x02 frames never match.
    const unmatched = [_]u8{ 0x02, 0x00, 0x00 };
    var frames: [report_watch.threshold][]const u8 = undefined;
    for (&frames) |*f| f.* = &unmatched;
    var mock = try MockDeviceIO.init(allocator, &frames);
    defer mock.deinit();
    const dev = mock.deviceIO();
    try loop.addDevice(dev);

    const parsed = try device_mod.parseString(allocator, minimal_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    var out = MockOutput.init(allocator);
    defer out.deinit();

    try mock.signal();

    const RunCtx = struct {
        loop: *EventLoop,
        elc: EventLoopContext,
    };
    var devs = [_]DeviceIO{dev};
    var ctx = RunCtx{
        .loop = &loop,
        .elc = .{ .devices = &devs, .interpreter = &interp, .output = out.outputDevice(), .poll_timeout_ms = 100 },
    };
    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(c.elc);
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});
    std.Thread.sleep(20 * std.time.ns_per_ms);
    loop.stop();
    thread.join();

    try testing.expect(loop.report_watch[0].warned);
    try testing.expectEqualSlices(u8, &unmatched, loop.report_watch[0].last());

    var replacement = [_]DeviceIO{dev};
    try loop.rebindDevices(&replacement);
    try testing.expect(!loop.report_watch[0].warned);
}

const sequence_toml =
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
    \\sequence = { offset = 1, size = 1 }
    \\[report.match]
    \\offset = 0
    \\expect = [0x01]
    \\[report.button_group]
    \\source = { offset = 2, size = 1 }
    \\map = { A = 0 }
;

fn runSequenceFrames(frames: []const []const u8, release_after_ns: ?i128, out: *MockOutput, run_ms: u64) !EventLoop {
    const allocator = testing.allocator;
    var loop = try EventLoop.initManaged();
    errdefer loop.deinit();
    if (release_after_ns) |r| loop.sequence_gate.release_after_ns = r;

    var mock = try MockDeviceIO.init(allocator, frames);
    defer mock.deinit();
    const dev = mock.deviceIO();
    try loop.addDevice(dev);

    const parsed = try device_mod.parseString(allocator, sequence_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    try mock.signal();

    const RunCtx = struct {
        loop: *EventLoop,
        elc: EventLoopContext,
    };
    var devs = [_]DeviceIO{dev};
    var ctx = RunCtx{
        .loop = &loop,
        .elc = .{ .devices = &devs, .interpreter = &interp, .output = out.outputDevice(), .poll_timeout_ms = 100 },
    };
    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(c.elc);
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});
    std.Thread.sleep(run_ms * std.time.ns_per_ms);
    loop.stop();
    thread.join();
    return loop;
}

test "event_loop: stale frames with changed button bytes never reach the output" {
    var out = MockOutput.init(testing.allocator);
    defer out.deinit();
    // baseline (dropped), fresh A down, then the dongle replays seq 2 with other buttons.
    const frames = [_][]const u8{
        &.{ 0x01, 0x01, 0x00 },
        &.{ 0x01, 0x02, 0x01 },
        &.{ 0x01, 0x02, 0x00 },
        &.{ 0x01, 0x02, 0x00 },
    };
    var loop = try runSequenceFrames(&frames, null, &out, 20);
    defer loop.deinit();
    try testing.expectEqual(@as(usize, 1), out.diffs.items.len);
    try testing.expectEqual(@as(u64, 1), loop.gamepad_state.buttons);
    try testing.expect(!loop.report_watch[0].warned);
    try testing.expect(loop.report_watch[0].matched_any);
}

test "event_loop: stale run past the threshold releases everything once" {
    var out = MockOutput.init(testing.allocator);
    defer out.deinit();
    const frames = [_][]const u8{
        &.{ 0x01, 0x01, 0x00 },
        &.{ 0x01, 0x02, 0x01 },
        &.{ 0x01, 0x02, 0x01 },
        &.{ 0x01, 0x02, 0x01 },
        &.{ 0x01, 0x03, 0x01 },
    };
    var loop = try runSequenceFrames(&frames, 0, &out, 20);
    defer loop.deinit();
    // press, one release on the first stale frame, press again on the fresh
    // one, then the timer releases it once the frames stop.
    try testing.expectEqual(@as(usize, 4), out.diffs.items.len);
    try testing.expectEqual(@as(?u64, 1), out.diffs.items[0].buttons);
    try testing.expectEqual(@as(?u64, 0), out.diffs.items[1].buttons);
    try testing.expectEqual(@as(?u64, 1), out.diffs.items[2].buttons);
    try testing.expectEqual(@as(?u64, 0), out.diffs.items[3].buttons);
}

test "event_loop: rebind forgets the sequence baseline" {
    var out = MockOutput.init(testing.allocator);
    defer out.deinit();
    const frames = [_][]const u8{&.{ 0x01, 0x01, 0x00 }};
    var loop = try runSequenceFrames(&frames, null, &out, 20);
    defer loop.deinit();
    try testing.expect(loop.sequence_gate.slots[0].has_baseline);
    try testing.expect(loop.sequence_timer_armed);
    var none = [_]DeviceIO{};
    loop.device_count = 0;
    try loop.rebindDevices(&none);
    try testing.expect(!loop.sequence_gate.slots[0].has_baseline);
    try testing.expect(!loop.sequence_timer_armed);
}

test "event_loop: silence past the threshold releases through the timer" {
    const allocator = testing.allocator;
    var out = MockOutput.init(allocator);
    defer out.deinit();
    const frames = [_][]const u8{
        &.{ 0x01, 0x01, 0x00 }, // baseline
        &.{ 0x01, 0x02, 0x01 }, // fresh: A down, then the dongle goes silent
    };
    var loop = try runSequenceFrames(&frames, 30 * std.time.ns_per_ms, &out, 150);
    defer loop.deinit();
    try testing.expectEqual(@as(usize, 2), out.diffs.items.len);
    try testing.expectEqual(@as(?u64, 1), out.diffs.items[0].buttons);
    try testing.expectEqual(@as(?u64, 0), out.diffs.items[1].buttons);
    try testing.expectEqual(@as(u64, 0), loop.gamepad_state.buttons);
    try testing.expect(!loop.sequence_timer_armed);
}

test "event_loop: sequence timer release, then a fresh report recovers (injected time)" {
    const allocator = testing.allocator;
    var out = MockOutput.init(allocator);
    defer out.deinit();
    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    const parsed = try device_mod.parseString(allocator, sequence_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var devs = [_]DeviceIO{};
    const ctx = EventLoopContext{ .devices = &devs, .interpreter = &interp, .output = out.outputDevice() };
    const ms = std.time.ns_per_ms;

    const feed = struct {
        fn run(l: *EventLoop, c: EventLoopContext, raw: []const u8, now: i128) void {
            const cr = c.interpreter.matchReport(0, raw).?;
            const verdict = l.gateSequence(c.interpreter, cr, raw, now);
            if (verdict != .fresh) return;
            const delta = (c.interpreter.processReport(0, raw) catch unreachable).?;
            l.dispatchInputDelta(c, delta, 0, raw, 1, now);
        }
    }.run;

    loop.last_ts = 0;
    feed(&loop, ctx, &.{ 0x01, 0x01, 0x00 }, 0 * ms); // baseline
    feed(&loop, ctx, &.{ 0x01, 0x02, 0x01 }, 10 * ms); // A down
    try testing.expectEqual(@as(u64, 1), loop.gamepad_state.buttons);
    try testing.expect(loop.sequence_timer_armed);

    // Timer fires early: not silent long enough yet, so it re-arms and preserves last_ts.
    loop.onSequenceTimer(ctx, 300 * ms);
    try testing.expectEqual(@as(u64, 1), loop.gamepad_state.buttons);
    try testing.expect(loop.sequence_timer_armed);
    try testing.expectEqual(@as(i128, 0), loop.last_ts);

    loop.onSequenceTimer(ctx, 510 * ms);
    try testing.expectEqual(@as(u64, 0), loop.gamepad_state.buttons);
    try testing.expect(!loop.sequence_timer_armed);
    try testing.expectEqual(@as(usize, 2), out.diffs.items.len);
    try testing.expectEqual(@as(i128, 510 * ms), loop.last_ts);

    // Nothing more to release until a fresh report arrives.
    loop.onSequenceTimer(ctx, 900 * ms);
    try testing.expectEqual(@as(usize, 2), out.diffs.items.len);

    feed(&loop, ctx, &.{ 0x01, 0x03, 0x01 }, 1000 * ms);
    try testing.expectEqual(@as(u64, 1), loop.gamepad_state.buttons);
    try testing.expect(loop.sequence_timer_armed);
    try testing.expectEqual(@as(usize, 3), out.diffs.items.len);
}

test "event_loop: sequence timer is not armed without a sequence report" {
    var out = MockOutput.init(testing.allocator);
    defer out.deinit();
    const allocator = testing.allocator;
    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    const frames = [_][]const u8{&.{ 0x01, 0x05, 0x00 }};
    var mock = try MockDeviceIO.init(allocator, &frames);
    defer mock.deinit();
    const dev = mock.deviceIO();
    try loop.addDevice(dev);
    const parsed = try device_mod.parseString(allocator, minimal_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    try mock.signal();
    const RunCtx = struct {
        loop: *EventLoop,
        elc: EventLoopContext,
    };
    var devs = [_]DeviceIO{dev};
    var ctx = RunCtx{
        .loop = &loop,
        .elc = .{ .devices = &devs, .interpreter = &interp, .output = out.outputDevice(), .poll_timeout_ms = 100 },
    };
    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(c.elc);
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});
    std.Thread.sleep(20 * std.time.ns_per_ms);
    loop.stop();
    thread.join();
    try testing.expect(!loop.sequence_timer_armed);
    try testing.expectEqual(@as(usize, 1), out.diffs.items.len);
}

// --- Adaptive trigger tests ---

test "event_loop: buildAdaptiveTriggerParams: maps left/right values with shift" {
    const at = mapping_mod.AdaptiveTriggerConfig{
        .mode = "feedback",
        .right = .{ .position = 40, .strength = 180 },
        .left = .{ .position = 70, .strength = 200 },
    };
    var buf: [12]Param = undefined;
    const params = buildAdaptiveTriggerParams(&buf, &at);
    try testing.expectEqual(@as(usize, 12), params.len);
    // r_position = 40 << 8
    try testing.expectEqualStrings("r_position", params[0].name);
    try testing.expectEqual(@as(u16, 40 << 8), params[0].value);
    // r_strength = 180 << 8
    try testing.expectEqualStrings("r_strength", params[1].name);
    try testing.expectEqual(@as(u16, 180 << 8), params[1].value);
    // l_position = 70 << 8
    try testing.expectEqualStrings("l_position", params[6].name);
    try testing.expectEqual(@as(u16, 70 << 8), params[6].value);
    // l_strength = 200 << 8
    try testing.expectEqualStrings("l_strength", params[7].name);
    try testing.expectEqual(@as(u16, 200 << 8), params[7].value);
}

test "event_loop: buildAdaptiveTriggerParams: null params default to 0" {
    const at = mapping_mod.AdaptiveTriggerConfig{ .mode = "off" };
    var buf: [12]Param = undefined;
    const params = buildAdaptiveTriggerParams(&buf, &at);
    for (params) |p| {
        try testing.expectEqual(@as(u16, 0), p.value);
    }
}

test "event_loop: fillTemplate: adaptive trigger feedback template produces correct bytes" {
    const allocator = testing.allocator;
    const template = "02 0c 00 00 00 00 00 00 00 00 00 01 {r_position:u8} {r_strength:u8} 00 00 00 00 00 00 00 00 01 {l_position:u8} {l_strength:u8} 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00";
    const at = mapping_mod.AdaptiveTriggerConfig{
        .mode = "feedback",
        .right = .{ .position = 40, .strength = 180 },
        .left = .{ .position = 70, .strength = 200 },
    };
    var buf: [12]Param = undefined;
    const params = buildAdaptiveTriggerParams(&buf, &at);
    const result = try command.fillTemplate(allocator, template, params);
    defer allocator.free(result);

    try testing.expectEqual(@as(usize, 63), result.len);
    // byte 0 = report ID 0x02
    try testing.expectEqual(@as(u8, 0x02), result[0]);
    // byte 1 = valid_flag0 0x0c
    try testing.expectEqual(@as(u8, 0x0c), result[1]);
    // byte 11 = right mode 0x01
    try testing.expectEqual(@as(u8, 0x01), result[11]);
    // byte 12 = r_position = 40
    try testing.expectEqual(@as(u8, 40), result[12]);
    // byte 13 = r_strength = 180
    try testing.expectEqual(@as(u8, 180), result[13]);
    // byte 22 = left mode 0x01
    try testing.expectEqual(@as(u8, 0x01), result[22]);
    // byte 23 = l_position = 70
    try testing.expectEqual(@as(u8, 70), result[23]);
    // byte 24 = l_strength = 200
    try testing.expectEqual(@as(u8, 200), result[24]);
}

test "event_loop: fillTemplate: adaptive trigger off template is all zeros except report ID and flags" {
    const allocator = testing.allocator;
    const template = "02 0c 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00";
    const result = try command.fillTemplate(allocator, template, &.{});
    defer allocator.free(result);

    try testing.expectEqual(@as(usize, 63), result.len);
    try testing.expectEqual(@as(u8, 0x02), result[0]);
    try testing.expectEqual(@as(u8, 0x0c), result[1]);
    for (result[2..]) |b| {
        try testing.expectEqual(@as(u8, 0), b);
    }
}

test "event_loop: applyAdaptiveTrigger: round-trip mapping config to device write" {
    const allocator = testing.allocator;

    const at_toml =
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
        \\size = 1
        \\[commands.adaptive_trigger_feedback]
        \\interface = 0
        \\template = "02 0c 00 00 00 00 00 00 00 00 00 01 {r_position:u8} {r_strength:u8} 00 00 00 00 00 00 00 00 01 {l_position:u8} {l_strength:u8} 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00"
    ;
    const parsed = try device_mod.parseString(allocator, at_toml);
    defer parsed.deinit();

    var mock_dev = try MockDeviceIO.init(allocator, &.{});
    defer mock_dev.deinit();
    var devs = [_]DeviceIO{mock_dev.deviceIO()};

    const at_cfg = mapping_mod.AdaptiveTriggerConfig{
        .mode = "feedback",
        .right = .{ .position = 50, .strength = 128 },
        .left = .{ .position = 90, .strength = 255 },
    };

    applyAdaptiveTrigger(&devs, allocator, &parsed.value, &at_cfg);

    // Should have written 63 bytes
    try testing.expectEqual(@as(usize, 63), mock_dev.write_log.items.len);
    // Verify key bytes
    try testing.expectEqual(@as(u8, 0x02), mock_dev.write_log.items[0]);
    try testing.expectEqual(@as(u8, 0x0c), mock_dev.write_log.items[1]);
    try testing.expectEqual(@as(u8, 50), mock_dev.write_log.items[12]); // r_position
    try testing.expectEqual(@as(u8, 128), mock_dev.write_log.items[13]); // r_strength
    try testing.expectEqual(@as(u8, 90), mock_dev.write_log.items[23]); // l_position
    try testing.expectEqual(@as(u8, 255), mock_dev.write_log.items[24]); // l_strength
}

test "event_loop: applyAdaptiveTrigger: unknown mode silently skips" {
    const allocator = testing.allocator;

    const parsed = try device_mod.parseString(allocator, minimal_toml);
    defer parsed.deinit();

    var mock_dev = try MockDeviceIO.init(allocator, &.{});
    defer mock_dev.deinit();
    var devs = [_]DeviceIO{mock_dev.deviceIO()};

    const at_cfg = mapping_mod.AdaptiveTriggerConfig{ .mode = "nonexistent" };
    applyAdaptiveTrigger(&devs, allocator, &parsed.value, &at_cfg);

    try testing.expectEqual(@as(usize, 0), mock_dev.write_log.items.len);
}

test "event_loop: applyAdaptiveTrigger: custom command_prefix routes correctly" {
    const allocator = testing.allocator;

    const toml_str =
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
        \\size = 1
        \\[commands.my_at_feedback]
        \\interface = 0
        \\template = "aa {r_position:u8} {l_position:u8}"
    ;
    const parsed = try device_mod.parseString(allocator, toml_str);
    defer parsed.deinit();

    var mock_dev = try MockDeviceIO.init(allocator, &.{});
    defer mock_dev.deinit();
    var devs = [_]DeviceIO{mock_dev.deviceIO()};

    const at_cfg = mapping_mod.AdaptiveTriggerConfig{
        .mode = "feedback",
        .command_prefix = "my_at_",
        .right = .{ .position = 10 },
        .left = .{ .position = 20 },
    };
    applyAdaptiveTrigger(&devs, allocator, &parsed.value, &at_cfg);

    try testing.expectEqual(@as(usize, 3), mock_dev.write_log.items.len);
    try testing.expectEqual(@as(u8, 0xaa), mock_dev.write_log.items[0]);
    try testing.expectEqual(@as(u8, 10), mock_dev.write_log.items[1]);
    try testing.expectEqual(@as(u8, 20), mock_dev.write_log.items[2]);
}

test "event_loop: layer LED is applied on enter and base restored on exit" {
    const allocator = testing.allocator;

    const dev_toml =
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
        \\size = 1
        \\[report.button_group]
        \\source = { offset = 0, size = 1 }
        \\map = { A = 0 }
        \\[commands.led]
        \\interface = 0
        \\template = "aa {r:u8} {g:u8} {b:u8}"
    ;
    const map_toml =
        \\[led]
        \\color = "#102030"
        \\[[layer]]
        \\name = "l"
        \\trigger = "A"
        \\activation = "toggle"
        \\[layer.led]
        \\color = "#ff0080"
    ;
    const parsed_dev = try device_mod.parseString(allocator, dev_toml);
    defer parsed_dev.deinit();
    const parsed_map = try mapping_mod.parseString(allocator, map_toml);
    defer parsed_map.deinit();
    const interp = Interpreter.init(&parsed_dev.value);

    var probe = try EventLoop.initManaged();
    var m = try mapper_mod.Mapper.init(&parsed_map.value, probe.macro_timer_fd, allocator);
    defer m.deinit();
    probe.deinit();

    const base = [_]u8{ 0xaa, 0x10, 0x20, 0x30 };
    const layer = [_]u8{ 0xaa, 0xff, 0x00, 0x80 };
    const press = [_]u8{0x01};
    const release = [_]u8{0x00};

    const Runner = struct {
        fn run(a: std.mem.Allocator, frames: []const []const u8, mapper: *mapper_mod.Mapper, dcfg: *const DeviceConfig, mcfg: *const MappingConfig, ip: *const Interpreter) ![]u8 {
            var loop = try EventLoop.initManaged();
            defer loop.deinit();
            var mock = try MockDeviceIO.init(a, frames);
            defer mock.deinit();
            const dev = mock.deviceIO();
            try loop.addDevice(dev);
            var out = MockOutput.init(a);
            defer out.deinit();
            try mock.signal();
            var devs = [_]DeviceIO{dev};
            const elc = EventLoopContext{
                .devices = &devs,
                .interpreter = ip,
                .output = out.outputDevice(),
                .mapper = mapper,
                .allocator = a,
                .device_config = dcfg,
                .mapping_config = mcfg,
                .poll_timeout_ms = 100,
            };
            const T = struct {
                fn go(l: *EventLoop, c: EventLoopContext) void {
                    l.run(c) catch {};
                }
            };
            const thread = try std.Thread.spawn(.{}, T.go, .{ &loop, elc });
            std.Thread.sleep(100 * std.time.ns_per_ms);
            loop.stop();
            thread.join();
            return a.dupe(u8, mock.write_log.items);
        }
    };

    const enter_log = try Runner.run(allocator, &.{ &press, &release }, &m, &parsed_dev.value, &parsed_map.value, &interp);
    defer allocator.free(enter_log);
    try testing.expectEqualSlices(u8, &(base ++ layer), enter_log);

    const exit_log = try Runner.run(allocator, &.{ &press, &release }, &m, &parsed_dev.value, &parsed_map.value, &interp);
    defer allocator.free(exit_log);
    try testing.expectEqualSlices(u8, &(layer ++ base), exit_log);
}

test "event_loop: stuck rumble flushes the flight recorder once per episode" {
    const padctl_log = @import("log.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    padctl_log.setLogPathForTest(try std.fmt.bufPrint(&path_buf, "{s}/padctl.log", .{dir}));
    defer padctl_log.setLogPathForTest("");
    flight_recorder.resetForTest();
    defer flight_recorder.resetForTest();
    flight_recorder.setClockForTest(0);

    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    loop.stuck_rumble_ns = 10 * std.time.ns_per_ms;

    loop.recordRumbleWrite(0, .{ .strong = 0x8000, .weak = 0 });
    flight_recorder.record("trace-1");

    loop.checkStuckRumble(loop.stuck_rumble_ns - 1);
    try testing.expectEqual(@as(usize, 1), flight_recorder.buffered());

    loop.checkStuckRumble(loop.stuck_rumble_ns);
    try testing.expectEqual(@as(usize, 0), flight_recorder.buffered());

    // The episode is reported once; staying stuck does not flush again.
    flight_recorder.setClockForTest(flight_recorder.MIN_FLUSH_INTERVAL_NS);
    flight_recorder.record("trace-2");
    loop.checkStuckRumble(loop.stuck_rumble_ns * 100);
    try testing.expectEqual(@as(usize, 1), flight_recorder.buffered());

    // A zero frame closes the episode; the next non-zero frame re-arms it.
    loop.recordRumbleWrite(loop.stuck_rumble_ns * 100, .{ .strong = 0, .weak = 0 });
    loop.checkStuckRumble(loop.stuck_rumble_ns * 200);
    try testing.expectEqual(@as(usize, 1), flight_recorder.buffered());

    loop.recordRumbleWrite(loop.stuck_rumble_ns * 200, .{ .strong = 1, .weak = 1 });
    loop.checkStuckRumble(loop.stuck_rumble_ns * 201);
    try testing.expectEqual(@as(usize, 0), flight_recorder.buffered());
}

test "event_loop: stuck rumble deadline arms the rumble timerfd on an idle device" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    loop.stuck_rumble_ns = 5 * std.time.ns_per_ms;

    loop.recordRumbleWrite(monotonicNs(), .{ .strong = 0x4000, .weak = 0 });
    loop.armRumbleTimer(null);
    var armed = [1]posix.pollfd{.{ .fd = loop.rumble_stop_fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), try posix.poll(&armed, 500));

    var expiry: [8]u8 = undefined;
    _ = posix.read(loop.rumble_stop_fd, &expiry) catch {};
    loop.recordRumbleWrite(monotonicNs(), .{ .strong = 0, .weak = 0 });
    loop.armRumbleTimer(null);
    var idle = [1]posix.pollfd{.{ .fd = loop.rumble_stop_fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 0), try posix.poll(&idle, 50));
}

test "event_loop: keepalive counter wraps max to min and burst precedes interval" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    var mock = try MockDeviceIO.init(testing.allocator, &.{});
    defer mock.deinit();
    const dev = mock.deviceIO();

    loop.armKeepaliveEx(0, &.{ 0x0f, 0x00, 0x00, 0x02, 0xf2, 0x00 }, 8, 450, .{ .offset = 2, .min = 1, .max = 255 }, .{ .count = 3, .interval_ms = 50 });
    const ka = &loop.keepalive.?;
    var delays: [259]u32 = undefined;
    for (&delays) |*d| d.* = ka.step(dev);

    // 3 burst sends: the first two wait the burst interval, the third starts the regular one.
    try testing.expectEqualSlices(u32, &.{ 50, 50, 450, 450 }, delays[0..4]);
    try testing.expectEqual(@as(usize, 259 * 8), mock.write_log.items.len);
    const log = mock.write_log.items;
    try testing.expectEqualSlices(u8, &.{ 0x0f, 0x00, 1, 0x02, 0xf2, 0x00, 0, 0 }, log[0..8]);
    try testing.expectEqual(@as(u8, 2), log[8 + 2]);
    // send #255 carries 255; send #256 wraps to 1
    try testing.expectEqual(@as(u8, 255), log[254 * 8 + 2]);
    try testing.expectEqual(@as(u8, 1), log[255 * 8 + 2]);
    try testing.expectEqual(@as(u8, 2), log[256 * 8 + 2]);
}

test "event_loop: keepalive timer writes padded command and survives output quiesce" {
    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    var mock = try MockDeviceIO.init(testing.allocator, &.{});
    defer mock.deinit();
    var devs = [_]DeviceIO{mock.deviceIO()};

    loop.armKeepalive(0, &.{ 0x5a, 0xa5 }, 4, 1);
    var pfd = [_]posix.pollfd{.{ .fd = loop.keepalive_fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), try posix.poll(&pfd, 500));
    loop.onKeepalive(&devs);
    try testing.expectEqualSlices(u8, &.{ 0x5a, 0xa5, 0, 0 }, mock.write_log.items);

    // Output quiesce runs after init and on every mapping swap or rebind.
    loop.quiesceTimersAndRumble(&.{}, testing.allocator, null, "test");
    try testing.expect(loop.keepalive != null);
    pfd[0].revents = 0;
    try testing.expectEqual(@as(usize, 1), try posix.poll(&pfd, 500));

    loop.disarmKeepalive();
    try testing.expect(loop.keepalive == null);
    pfd[0].revents = 0;
    try testing.expectEqual(@as(usize, 0), try posix.poll(&pfd, 20));
}

test "event_loop: takeElapsedDtMs consumes elapsed time once per wakeup" {
    var last_ts: i128 = 10_000_000;
    const now: i128 = 12_300_000; // +2.3 ms

    // First frame drained in the wakeup consumes 2 ms, carrying 0.3 ms forward.
    try testing.expectEqual(@as(u32, 2), takeElapsedDtMs(&last_ts, now));
    try testing.expectEqual(@as(i128, 12_000_000), last_ts);

    // Second frame drained in the same wakeup gets 0 ms (no double-counting).
    try testing.expectEqual(@as(u32, 0), takeElapsedDtMs(&last_ts, now));
    try testing.expectEqual(@as(i128, 12_000_000), last_ts);

    // Next wakeup 0.8 ms later reaches +1.1 ms total and consumes 1 ms.
    try testing.expectEqual(@as(u32, 1), takeElapsedDtMs(&last_ts, 13_100_000));
    try testing.expectEqual(@as(i128, 13_000_000), last_ts);
}

test "event_loop: takeElapsedDtMs carries sub-ms remainder across dual-interface wakeups" {
    // Simulate 800 Hz IF1 (every 1.25 ms, non-integer ms) interleaved with 500 Hz
    // IF0 (every 2.0 ms, offset by 0.4 ms) over exactly 1000 ms. Total integrated
    // dt_ms must equal 1000 (dropping sub-ms remainders would under-count).
    var last_ts: i128 = 0;
    var total_ms: u64 = 0;
    var t_if1: i128 = 1_250_000;
    var t_if0: i128 = 400_000;
    const end_ns: i128 = 1_000_000_000;

    while (t_if1 <= end_ns or t_if0 <= end_ns) {
        const now = @min(t_if1, t_if0);
        if (t_if1 == now) {
            total_ms += takeElapsedDtMs(&last_ts, now);
            t_if1 += 1_250_000;
        }
        if (t_if0 == now) {
            total_ms += takeElapsedDtMs(&last_ts, now);
            t_if0 += 2_000_000;
        }
    }
    try testing.expectEqual(@as(u64, 1000), total_ms);
}

test "event_loop: takeElapsedDtMs caps idle gaps at 100ms and guards non-positive elapsed" {
    var last_ts: i128 = 50_000_000;
    try testing.expectEqual(@as(u32, 0), takeElapsedDtMs(&last_ts, 49_000_000));
    try testing.expectEqual(@as(u32, 0), takeElapsedDtMs(&last_ts, 50_000_000));
    try testing.expectEqual(@as(u32, 0), takeElapsedDtMs(&last_ts, 50_999_999));

    // Exact 99.999999 ms boundary: returns 99 and carries 999_999 ns remainder.
    try testing.expectEqual(@as(u32, 99), takeElapsedDtMs(&last_ts, 149_999_999));
    try testing.expectEqual(@as(i128, 149_000_000), last_ts);

    // Exact 100.0 ms boundary caps at 100 and snaps last_ts to now.
    try testing.expectEqual(@as(u32, 100), takeElapsedDtMs(&last_ts, 249_000_000));
    try testing.expectEqual(@as(i128, 249_000_000), last_ts);

    // 250.5 ms idle gap caps at 100 ms and snaps last_ts to now (no backlog carry).
    try testing.expectEqual(@as(u32, 100), takeElapsedDtMs(&last_ts, 499_500_000));
    try testing.expectEqual(@as(i128, 499_500_000), last_ts);
    try testing.expectEqual(@as(u32, 0), takeElapsedDtMs(&last_ts, 499_900_000));
}

test "event_loop: stick mouse displacement matches across single vs dual-interface wakeups" {
    const stick = @import("core/stick.zig");
    const cfg = stick.StickConfig{ .mode = "mouse", .deadzone = 1500, .sensitivity = 40.0 };

    // Single 500 Hz interface over 500 ms (250 frames at 2 ms intervals)
    var sp_single = stick.StickProcessor{};
    var last_single: i128 = 0;
    var rel_single: i32 = 0;
    for (1..251) |i| {
        const dt = takeElapsedDtMs(&last_single, @as(i128, @intCast(i)) * 2_000_000);
        rel_single += sp_single.process(&cfg, 20000, 0, dt).rel_x;
    }

    // Dual-interface: 500 Hz IF1 + asynchronous 500 Hz IF0 (offset 0.6 ms) + same-wakeup bursts
    var sp_dual = stick.StickProcessor{};
    var last_dual: i128 = 0;
    var rel_dual: i32 = 0;
    for (1..251) |i| {
        const base: i128 = @as(i128, @intCast(i)) * 2_000_000;
        // IF0 arrives 0.6 ms before IF1
        rel_dual += sp_dual.process(&cfg, 20000, 0, takeElapsedDtMs(&last_dual, base - 600_000)).rel_x;
        // IF1 arrives at base, plus an extra same-wakeup IF0 burst
        rel_dual += sp_dual.process(&cfg, 20000, 0, takeElapsedDtMs(&last_dual, base)).rel_x;
        rel_dual += sp_dual.process(&cfg, 20000, 0, takeElapsedDtMs(&last_dual, base)).rel_x;
    }

    try testing.expect(rel_single > 0);
    try testing.expectEqual(rel_single, rel_dual);
}

test "event_loop: unchanged non-IMU IF0 reports are skipped while IF1 IMU and IF0 button edges emit" {
    const allocator = testing.allocator;
    const parsed = try device_mod.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    var primary_out = MockOutput.init(allocator);
    defer primary_out.deinit();
    var imu_out = MockOutput.init(allocator);
    defer imu_out.deinit();

    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    var devs = [_]DeviceIO{};
    const ctx = EventLoopContext{
        .devices = &devs,
        .interpreter = &interp,
        .output = primary_out.outputDevice(),
        .imu_output = imu_out.outputDevice(),
    };

    var if1 = [_]u8{0} ** 32;
    if1[0] = 0x5a;
    if1[1] = 0xa5;
    if1[2] = 0xef;
    std.mem.writeInt(i16, if1[17..19], 1200, .little); // gyro_x
    std.mem.writeInt(i16, if1[23..25], 8192, .little); // accel_x

    var if0_idle = [_]u8{0} ** 20;
    if0_idle[1] = 0x14;

    var if0_a = if0_idle;
    std.mem.writeInt(u16, if0_a[2..4], 1 << 12, .little); // A

    const ms = std.time.ns_per_ms;
    const d_if1 = (try interp.processReport(1, &if1)).?;
    const d_if0_idle = (try interp.processReport(0, &if0_idle)).?;
    const d_if0_a = (try interp.processReport(0, &if0_a)).?;

    // 1. First IF1 IMU frame emits to both primary and IMU outputs.
    loop.dispatchInputDelta(ctx, d_if1, 1, &if1, 1, 1 * ms);
    try testing.expectEqual(@as(usize, 1), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 1), imu_out.emitted.items.len);

    // 2. Ten idle IF0 reports (no IMU, no button change) emit nothing to primary or IMU.
    for (0..10) |k| {
        loop.dispatchInputDelta(ctx, d_if0_idle, 0, &if0_idle, 0, @as(i128, @intCast(k + 2)) * ms);
    }
    try testing.expectEqual(@as(usize, 1), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 1), imu_out.emitted.items.len);

    // 3. IF0 button-A press emits immediately to primary, but never to IMU.
    loop.dispatchInputDelta(ctx, d_if0_a, 0, &if0_a, 1, 12 * ms);
    try testing.expectEqual(@as(usize, 2), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 1), imu_out.emitted.items.len);
    const a_bit: u64 = @as(u64, 1) << @intFromEnum(state.ButtonId.A);
    try testing.expectEqual(a_bit, primary_out.emitted.items[1].buttons & a_bit);

    // 4. Repeated identical IF0 with A still held emits nothing.
    loop.dispatchInputDelta(ctx, d_if0_a, 0, &if0_a, 1, 13 * ms);
    try testing.expectEqual(@as(usize, 2), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 1), imu_out.emitted.items.len);

    // 5. Stationary identical IF1 IMU frame ALWAYS emits to both primary and IMU.
    loop.dispatchInputDelta(ctx, d_if1, 1, &if1, 1, 14 * ms);
    try testing.expectEqual(@as(usize, 3), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 2), imu_out.emitted.items.len);
    try testing.expectEqual(a_bit, primary_out.emitted.items[2].buttons & a_bit);
}

test "event_loop: mapper path skips unchanged non-IMU IF0 reports and gates imu_output" {
    const allocator = testing.allocator;
    const parsed = try device_mod.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    const mapping_parsed = try mapping_mod.parseString(allocator,
        \\[remap]
        \\A = "B"
    );
    defer mapping_parsed.deinit();

    var primary_out = MockOutput.init(allocator);
    defer primary_out.deinit();
    var imu_out = MockOutput.init(allocator);
    defer imu_out.deinit();

    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    var m = try mapper_mod.Mapper.init(&mapping_parsed.value, loop.macro_timer_fd, allocator);
    defer m.deinit();

    var devs = [_]DeviceIO{};
    const ctx = EventLoopContext{
        .devices = &devs,
        .interpreter = &interp,
        .output = primary_out.outputDevice(),
        .imu_output = imu_out.outputDevice(),
        .mapper = &m,
    };

    var if1 = [_]u8{0} ** 32;
    if1[0] = 0x5a;
    if1[1] = 0xa5;
    if1[2] = 0xef;
    std.mem.writeInt(i16, if1[17..19], 500, .little);

    var if0_idle = [_]u8{0} ** 20;
    if0_idle[1] = 0x14;
    var if0_a = if0_idle;
    std.mem.writeInt(u16, if0_a[2..4], 1 << 12, .little);

    const d_if1 = (try interp.processReport(1, &if1)).?;
    const d_if0_idle = (try interp.processReport(0, &if0_idle)).?;
    const d_if0_a = (try interp.processReport(0, &if0_a)).?;

    const ms = std.time.ns_per_ms;
    loop.dispatchInputDelta(ctx, d_if1, 1, &if1, 1, 1 * ms);
    try testing.expectEqual(@as(usize, 1), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 1), imu_out.emitted.items.len);

    // Idle IF0 reports skipped.
    for (0..5) |k| {
        loop.dispatchInputDelta(ctx, d_if0_idle, 0, &if0_idle, 0, @as(i128, @intCast(k + 2)) * ms);
    }
    try testing.expectEqual(@as(usize, 1), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 1), imu_out.emitted.items.len);

    // A pressed on IF0 remaps to B and emits immediately to primary, not IMU.
    loop.dispatchInputDelta(ctx, d_if0_a, 0, &if0_a, 1, 7 * ms);
    try testing.expectEqual(@as(usize, 2), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 1), imu_out.emitted.items.len);
    const b_bit: u64 = @as(u64, 1) << @intFromEnum(state.ButtonId.B);
    try testing.expectEqual(b_bit, primary_out.emitted.items[1].buttons & b_bit);

    // Rebind clears the emit baseline so the next non-IMU frame emits fresh.
    loop.device_count = 0;
    try loop.rebindDevices(&devs);
    loop.dispatchInputDelta(ctx, d_if0_a, 0, &if0_a, 1, 8 * ms);
    try testing.expectEqual(@as(usize, 3), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 1), imu_out.emitted.items.len);

    // Sequence-gate neutralDelta carries zeroed IMU fields -> emits to both outputs.
    loop.dispatchInputDelta(ctx, sequence_gate.neutralDelta(), 0, &.{}, 1, 9 * ms);
    try testing.expectEqual(@as(usize, 4), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 2), imu_out.emitted.items.len);

    // quiesceTimersAndRumble clears the emit baseline so the next non-IMU frame emits.
    loop.quiesceTimersAndRumble(&devs, allocator, null, "test");
    loop.dispatchInputDelta(ctx, d_if0_a, 0, &if0_a, 1, 10 * ms);
    try testing.expectEqual(@as(usize, 5), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 2), imu_out.emitted.items.len);
}

test "event_loop: single-report non-IMU device preserves continuous emits for UHID/hidraw" {
    const allocator = testing.allocator;
    const parsed = try device_mod.parseString(allocator, minimal_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    try testing.expect(!interp.hasImuReport());

    var primary_out = MockOutput.init(allocator);
    defer primary_out.deinit();
    var imu_out = MockOutput.init(allocator);
    defer imu_out.deinit();

    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    var devs = [_]DeviceIO{};
    const ctx = EventLoopContext{
        .devices = &devs,
        .interpreter = &interp,
        .output = primary_out.outputDevice(),
        .imu_output = imu_out.outputDevice(),
    };

    const raw = [_]u8{ 0x01, 0x00, 0x00 };
    const delta = (try interp.processReport(0, &raw)).?;
    const ms = std.time.ns_per_ms;

    // Identical frames must continue emitting when no IMU stream exists.
    for (0..5) |k| {
        loop.dispatchInputDelta(ctx, delta, 0, &raw, 2, @as(i128, @intCast(k + 1)) * ms);
    }
    try testing.expectEqual(@as(usize, 5), primary_out.emitted.items.len);
    try testing.expectEqual(@as(usize, 0), imu_out.emitted.items.len);
}

test "event_loop: emit failure leaves baseline unchanged and aux still fires when primary skipped" {
    const allocator = testing.allocator;
    const parsed = try device_mod.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    try testing.expect(interp.hasImuReport());

    const mapping_parsed = try mapping_mod.parseString(allocator,
        \\[remap]
        \\A = "KEY_SPACE"
    );
    defer mapping_parsed.deinit();

    const FlakyOutput = struct {
        fail_next: bool = false,
        count: usize = 0,
        fn emit(ptr: *anyopaque, _: state.GamepadState) OutputEmitError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.fail_next) {
                self.fail_next = false;
                return error.WriteFailed;
            }
            self.count += 1;
        }
        fn pollFf(_: *anyopaque) uinput.PollFfError!?uinput.FfEvent {
            return null;
        }
        fn close(_: *anyopaque) void {}
        const vtable = OutputDevice.VTable{ .emit = emit, .poll_ff = pollFf, .close = close };
        fn device(self: *@This()) OutputDevice {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };
    const CaptureAux = struct {
        events: usize = 0,
        fn emitAux(ptr: *anyopaque, evs: []const uinput.AuxEvent) OutputEmitError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.events += evs.len;
        }
        fn close(_: *anyopaque) void {}
        const vtable = AuxOutputDevice.VTable{ .emit_aux = emitAux, .close = close };
        fn device(self: *@This()) AuxOutputDevice {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var out = FlakyOutput{};
    var aux = CaptureAux{};
    var loop = try EventLoop.initManaged();
    defer loop.deinit();
    var m = try mapper_mod.Mapper.init(&mapping_parsed.value, loop.macro_timer_fd, allocator);
    defer m.deinit();

    var devs = [_]DeviceIO{};
    const ctx = EventLoopContext{
        .devices = &devs,
        .interpreter = &interp,
        .output = out.device(),
        .aux_output = aux.device(),
        .mapper = &m,
    };

    var if0_idle = [_]u8{0} ** 20;
    if0_idle[1] = 0x14;
    var if0_a = if0_idle;
    std.mem.writeInt(u16, if0_a[2..4], 1 << 12, .little);
    const d_idle = (try interp.processReport(0, &if0_idle)).?;
    const d_a = (try interp.processReport(0, &if0_a)).?;
    const ms = std.time.ns_per_ms;

    // First emit fails: last_emitted_gamepad stays null so the next idle frame retries.
    out.fail_next = true;
    try testing.expectError(error.WriteFailed, loop.emitGamepadOutput(ctx, state.GamepadState{}, 1 * ms, "input"));
    try testing.expectEqual(@as(usize, 0), out.count);
    try testing.expect(loop.last_emitted_gamepad == null);

    loop.dispatchInputDelta(ctx, d_idle, 0, &if0_idle, 1, 2 * ms);
    try testing.expectEqual(@as(usize, 1), out.count);
    try testing.expect(loop.last_emitted_gamepad != null);

    // Pressing A is suppressed from gamepad output (remapped to KEY_SPACE), so
    // primary gamepad state is unchanged and skipped — but aux_output still fires.
    loop.dispatchInputDelta(ctx, d_a, 0, &if0_a, 1, 3 * ms);
    try testing.expectEqual(@as(usize, 1), out.count);
    try testing.expectEqual(@as(usize, 1), aux.events);

    // Gyro-only and accel-only deltas both count as IMU.
    try testing.expect(EventLoop.deltaHasImu(.{ .gyro_z = 0 }));
    try testing.expect(EventLoop.deltaHasImu(.{ .accel_y = 0 }));
    try testing.expect(!EventLoop.deltaHasImu(.{ .buttons = 1 }));
}
