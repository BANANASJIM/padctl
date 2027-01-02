// Gyro-stick end-to-end integration tests (L0/L1).
// All tests drive Mapper directly; no real fds or devices needed.

const std = @import("std");
const testing = std.testing;

const h = @import("helpers.zig");
const mapper_mod = @import("../core/mapper.zig");
const state_mod = @import("../core/state.zig");
const uinput = @import("../io/uinput.zig");
const command = @import("../core/command.zig");
const device_mod = @import("../config/device.zig");
const EventLoop = @import("../event_loop.zig").EventLoop;
const MockDeviceIO = @import("mock_device_io.zig").MockDeviceIO;

const Mapper = mapper_mod.Mapper;
const AuxEvent = mapper_mod.AuxEvent;
const ButtonId = state_mod.ButtonId;
const FfEvent = uinput.FfEvent;

const REL_X = h.REL_X;
const REL_Y = h.REL_Y;

const btnMask = h.btnMask;
const makeMapper = h.makeMapper;

// --- FF rumble pipeline (L1 via fillTemplate + UinputDevice mock) ---

test "gyro_stick: FF rumble — fillTemplate produces correct bytes for strong/weak" {
    const allocator = testing.allocator;
    const tmpl = "00 08 00 {strong:u8} {weak:u8} 00 00 00";
    const result = try command.fillTemplate(allocator, tmpl, &.{
        .{ .name = "strong", .value = 0x8000 },
        .{ .name = "weak", .value = 0x4000 },
    });
    defer allocator.free(result);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08, 0x00, 0x80, 0x40, 0x00, 0x00, 0x00 }, result);
}

test "gyro_stick: FF rumble — erase (strong=0, weak=0) produces all-zero payload" {
    const allocator = testing.allocator;
    const tmpl = "00 08 00 {strong:u8} {weak:u8} 00 00 00";
    const result = try command.fillTemplate(allocator, tmpl, &.{
        .{ .name = "strong", .value = 0 },
        .{ .name = "weak", .value = 0 },
    });
    defer allocator.free(result);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, result);
}

// MockDeviceIO write log captures what FF routing would send.
test "gyro_stick: FF rumble — UinputDevice ff_effects play → correct FfEvent → DeviceIO write bytes" {
    const allocator = testing.allocator;

    // Simulate: ff_effects[3] populated, EV_FF play code=3 value=1 → FfEvent
    const pfds = try std.posix.pipe2(.{ .NONBLOCK = true });
    defer std.posix.close(pfds[0]);
    defer std.posix.close(pfds[1]);

    const BUTTON_COUNT = @typeInfo(ButtonId).@"enum".fields.len;
    var dev = uinput.UinputDevice{
        .fd = pfds[0],
        .button_codes = [_]u16{0} ** BUTTON_COUNT,
    };
    dev.ff_effects[3] = .{ .strong = 0xff00, .weak = 0x8000 };

    // Inject EV_FF play event
    const c = @cImport({
        @cInclude("linux/input.h");
        @cInclude("linux/input-event-codes.h");
    });
    const ev = c.input_event{ .type = c.EV_FF, .code = 3, .value = 1, .time = std.mem.zeroes(c.timeval) };
    _ = try std.posix.write(pfds[1], std.mem.asBytes(&ev));

    const ff = (try dev.pollFf()) orelse return error.NoFfEvent;
    try testing.expectEqual(@as(u16, 0xff00), ff.strong);
    try testing.expectEqual(@as(u16, 0x8000), ff.weak);

    // Now verify fillTemplate with those values
    const tmpl = "00 08 00 {strong:u8} {weak:u8} 00 00 00";
    const bytes = try command.fillTemplate(allocator, tmpl, &.{
        .{ .name = "strong", .value = ff.strong },
        .{ .name = "weak", .value = ff.weak },
    });
    defer allocator.free(bytes);
    // strong=0xff00 >> 8 = 0xff, weak=0x8000 >> 8 = 0x80
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08, 0x00, 0xff, 0x80, 0x00, 0x00, 0x00 }, bytes);

    // MockDeviceIO write captures the bytes
    var mock_io = try MockDeviceIO.init(allocator, &.{});
    defer mock_io.deinit();
    const dio = mock_io.deviceIO();
    try dio.write(bytes);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08, 0x00, 0xff, 0x80, 0x00, 0x00, 0x00 }, mock_io.write_log.items);
}

test "gyro_stick: FF erase — after ff_effects cleared, play returns zeros" {
    const pfds = try std.posix.pipe2(.{ .NONBLOCK = true });
    defer std.posix.close(pfds[0]);
    defer std.posix.close(pfds[1]);

    const BUTTON_COUNT = @typeInfo(ButtonId).@"enum".fields.len;
    var dev = uinput.UinputDevice{
        .fd = pfds[0],
        .button_codes = [_]u16{0} ** BUTTON_COUNT,
    };
    dev.ff_effects[1] = .{ .strong = 0xffff, .weak = 0xffff };
    // erase slot
    dev.ff_effects[1] = .{};

    const c = @cImport({
        @cInclude("linux/input.h");
        @cInclude("linux/input-event-codes.h");
    });
    const ev = c.input_event{ .type = c.EV_FF, .code = 1, .value = 1, .time = std.mem.zeroes(c.timeval) };
    _ = try std.posix.write(pfds[1], std.mem.asBytes(&ev));

    const ff = (try dev.pollFf()) orelse return error.NoFfEvent;
    try testing.expectEqual(@as(u16, 0), ff.strong);
    try testing.expectEqual(@as(u16, 0), ff.weak);
}

// --- Gyro activate hold_RB (L0) ---

test "e2e: gyro activate hold_RB — RB held produces REL, released produces none" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity = 1000.0
        \\smoothing = 0.0
        \\activate = "hold_RB"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const rb = btnMask(.RB);

    // RB held + gyro input → REL events expected
    const ev_active = try m.apply(.{ .buttons = rb, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    var has_rel = false;
    for (ev_active.aux.slice()) |e| switch (e) {
        .rel => {
            has_rel = true;
        },
        else => {},
    };
    try testing.expect(has_rel);

    // RB released → no REL events
    const ev_inactive = try m.apply(.{ .buttons = 0, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    try testing.expectEqual(@as(usize, 0), ev_inactive.aux.len);
    // EMA zeroed by reset
    try testing.expectApproxEqAbs(@as(f32, 0.0), m.gyro_proc.ema_x, 1e-5);
}

// --- Gyro joystick mode (L0) ---

test "e2e: gyro joystick — gyro overrides emit_state.rx/ry, no REL events" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity_x = 1000.0
        \\sensitivity_y = 1000.0
        \\smoothing = 0.0
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    // Large gyro with original rx/ry set to known value
    const ev = try m.apply(.{ .gyro_x = 10000, .gyro_y = 10000, .rx = 5000, .ry = 5000 }, 16, 0);

    // rx/ry overridden by gyro output (not the raw 5000)
    try testing.expect(ev.gamepad.rx != 5000);
    try testing.expect(ev.gamepad.ry != 5000);

    // No REL events — joystick mode does not produce mouse motion
    for (ev.aux.slice()) |e| switch (e) {
        .rel => return error.UnexpectedRelEvent,
        else => {},
    };
}

test "e2e: gyro joystick — zero gyro leaves rx/ry at zero (deadzone)" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity_x = 1.0
        \\sensitivity_y = 1.0
        \\smoothing = 0.0
        \\deadzone = 200
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    // gyro within deadzone → joy_x/y = 0
    const ev = try m.apply(.{ .gyro_x = 100, .gyro_y = 100, .rx = 0, .ry = 0 }, 16, 0);
    try testing.expectEqual(@as(i16, 0), ev.gamepad.rx);
    try testing.expectEqual(@as(i16, 0), ev.gamepad.ry);
}

test "e2e: gyro joystick target=left_stick — gyro overrides ax/ay, not rx/ry" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\target = "left_stick"
        \\sensitivity_x = 1000.0
        \\sensitivity_y = 1000.0
        \\smoothing = 0.0
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const ev = try m.apply(.{ .gyro_x = 10000, .gyro_y = 10000, .ax = 5000, .ay = 5000, .rx = 1234, .ry = 4321 }, 16, 0);

    // ax/ay overridden by gyro (not original 5000)
    try testing.expect(ev.gamepad.ax != 5000);
    try testing.expect(ev.gamepad.ay != 5000);

    // rx/ry untouched by gyro
    try testing.expectEqual(@as(i16, 1234), ev.gamepad.rx);
    try testing.expectEqual(@as(i16, 4321), ev.gamepad.ry);

    // no REL events
    for (ev.aux.slice()) |e| switch (e) {
        .rel => return error.UnexpectedRelEvent,
        else => {},
    };
}

test "e2e: gyro joystick target=right_stick (explicit) — same as default" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\target = "right_stick"
        \\sensitivity_x = 1000.0
        \\sensitivity_y = 1000.0
        \\smoothing = 0.0
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const ev = try m.apply(.{ .gyro_x = 10000, .gyro_y = 10000, .rx = 5000, .ry = 5000, .ax = 1234, .ay = 4321 }, 16, 0);

    // rx/ry overridden by gyro
    try testing.expect(ev.gamepad.rx != 5000);
    try testing.expect(ev.gamepad.ry != 5000);

    // ax/ay untouched
    try testing.expectEqual(@as(i16, 1234), ev.gamepad.ax);
    try testing.expectEqual(@as(i16, 4321), ev.gamepad.ay);
}

test "e2e: gyro joystick tilt — roll can drive left stick X by degrees" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\response = "tilt"
        \\target = "left_stick"
        \\axis_x = "roll"
        \\axis_y = "none"
        \\degrees_full = 35.0
        \\sensitivity_x = 1.0
        \\smoothing = 0.0
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const pitch_only = try m.apply(.{ .accel_y = 5735, .accel_z = 8192, .ax = 111, .ay = -222 }, 16, 0);
    try testing.expectEqual(@as(i16, 0), pitch_only.gamepad.ax);
    try testing.expectEqual(@as(i16, -222), pitch_only.gamepad.ay);

    const ev = try m.apply(.{ .accel_x = -5735, .accel_y = 0, .accel_z = 8192, .ax = 111, .ay = -222 }, 16, 16_000_000);

    try testing.expect(ev.gamepad.ax > 32000);
    try testing.expectEqual(@as(i16, -222), ev.gamepad.ay);
    try testing.expectEqual(@as(i16, 0), ev.gamepad.rx);
    try testing.expectEqual(@as(i16, 0), ev.gamepad.ry);
}

test "e2e: gyro joystick tilt — default X axis is roll" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\response = "tilt"
        \\target = "left_stick"
        \\axis_y = "none"
        \\degrees_full = 35.0
        \\sensitivity_x = 1.0
        \\smoothing = 0.0
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const ev = try m.apply(.{ .accel_x = -5735, .accel_z = 8192 }, 16, 0);
    try testing.expect(ev.gamepad.ax > 32000);
}

test "e2e: gyro joystick tilt — pitch can drive X from forward/back tilt" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\response = "tilt"
        \\target = "left_stick"
        \\axis_x = "pitch"
        \\axis_y = "none"
        \\degrees_full = 35.0
        \\sensitivity_x = 1.0
        \\smoothing = 0.0
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const roll_only = try m.apply(.{ .accel_x = -5735, .accel_y = 0, .accel_z = 8192 }, 16, 0);
    try testing.expectEqual(@as(i16, 0), roll_only.gamepad.ax);

    const pitch = try m.apply(.{ .accel_x = 0, .accel_y = 5735, .accel_z = 8192 }, 16, 16_000_000);
    try testing.expect(pitch.gamepad.ax > 32000);
    try testing.expectEqual(@as(i16, 0), pitch.gamepad.ay);
}

test "e2e: gyro joystick tilt — missing accel does not suppress physical stick" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\response = "tilt"
        \\target = "left_stick"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const ev = try m.apply(.{ .ax = 1234, .ay = -4321, .accel_x = 0, .accel_y = 0, .accel_z = 0 }, 16, 0);
    try testing.expectEqual(@as(i16, 1234), ev.gamepad.ax);
    try testing.expectEqual(@as(i16, -4321), ev.gamepad.ay);
}

test "e2e: gyro joystick rate — roll axis can drive right stick X" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\axis_x = "roll"
        \\axis_y = "none"
        \\sensitivity_x = 1.0
        \\smoothing = 0.0
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const ev = try m.apply(.{ .gyro_z = 10000, .rx = 1234, .ry = -4321 }, 16, 0);

    try testing.expect(ev.gamepad.rx > 0);
    try testing.expectEqual(@as(i16, -4321), ev.gamepad.ry);
}

// --- Layer switch reset (L0) ---

test "e2e: layer switch resets gyro EMA — no jump after activation" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.gyro]
        \\mode = "mouse"
        \\sensitivity = 100.0
        \\smoothing = 0.5
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    // Dirty EMA state
    m.gyro_proc.ema_x = 800.0;
    m.gyro_proc.ema_y = -400.0;
    m.stick_left.mouse_accum_x = 1.2;
    m.stick_right.scroll_accum = 0.7;

    // LT press → PENDING
    const lt = btnMask(.LT);
    _ = try m.apply(.{ .buttons = lt }, 16, 0);
    // Timer → ACTIVE (active_changed fires inside onLayerTimerExpired → reset)
    _ = m.onLayerTimerExpired();

    // LT release → IDLE (active_changed again → reset)
    _ = try m.apply(.{ .buttons = 0 }, 16, 0);

    try testing.expectEqual(@as(f32, 0), m.gyro_proc.ema_x);
    try testing.expectEqual(@as(f32, 0), m.gyro_proc.ema_y);
    try testing.expectEqual(@as(f32, 0), m.stick_left.mouse_accum_x);
    try testing.expectEqual(@as(f32, 0), m.stick_right.scroll_accum);
}

test "e2e: no layer switch — EMA preserved across frames" {
    const allocator = testing.allocator;
    var ctx = try makeMapper("", allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    m.gyro_proc.ema_x = 55.0;
    m.stick_right.mouse_accum_x = 0.3;

    _ = try m.apply(.{}, 16, 0);

    try testing.expectEqual(@as(f32, 55.0), m.gyro_proc.ema_x);
    try testing.expectEqual(@as(f32, 0.3), m.stick_right.mouse_accum_x);
}

// --- dt_ms propagation (L0) ---

test "e2e: dt_ms scaling — 4 frames@4ms == 1 frame@16ms (right stick mouse)" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[stick.right]
        \\mode = "mouse"
        \\deadzone = 0
        \\sensitivity = 100.0
    , allocator);
    defer ctx.deinit();

    const tfd4 = try std.posix.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    defer std.posix.close(tfd4);
    var m4 = try Mapper.init(&ctx.parsed.value, tfd4, allocator);
    defer m4.deinit();
    const tfd16 = try std.posix.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    defer std.posix.close(tfd16);
    var m16 = try Mapper.init(&ctx.parsed.value, tfd16, allocator);
    defer m16.deinit();

    var total4: i32 = 0;
    for (0..4) |_| {
        const ev = try m4.apply(.{ .rx = 10000 }, 4, 0);
        for (ev.aux.slice()) |e| switch (e) {
            .rel => |r| if (r.code == REL_X) {
                total4 += r.value;
            },
            else => {},
        };
    }

    var total16: i32 = 0;
    const ev16 = try m16.apply(.{ .rx = 10000 }, 16, 0);
    for (ev16.aux.slice()) |e| switch (e) {
        .rel => |r| if (r.code == REL_X) {
            total16 += r.value;
        },
        else => {},
    };

    // 4×4ms total == 1×16ms — allow ±1 rounding error
    try testing.expect(@abs(total4 - total16) <= 1);
}

test "e2e: dt_ms=1 clamp — stick still produces output (no divide-by-zero)" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[stick.right]
        \\mode = "mouse"
        \\deadzone = 0
        \\sensitivity = 200.0
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    // dt=1 is minimum; should not crash or return zero unexpectedly for large input
    _ = try m.apply(.{ .rx = 32767 }, 1, 0);
    // Just verify no panic; accumulator may or may not cross integer threshold at dt=1
}

// --- FF routing via EventLoop (L1 thread test) ---

const ff_device_toml =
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

const MockFfOutput = struct {
    ff_event: ?FfEvent,
    call_count: usize = 0,

    fn outputDevice(self: *MockFfOutput) uinput.OutputDevice {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = uinput.OutputDevice.VTable{
        .emit = mockEmit,
        .poll_ff = mockPollFf,
        .close = mockClose,
    };

    fn mockEmit(_: *anyopaque, _: state_mod.GamepadState) uinput.EmitError!void {}

    fn mockPollFf(ptr: *anyopaque) uinput.PollFfError!?FfEvent {
        const self: *MockFfOutput = @ptrCast(@alignCast(ptr));
        if (self.call_count == 0) {
            self.call_count += 1;
            return self.ff_event;
        }
        return null;
    }

    fn mockClose(_: *anyopaque) void {}
};

test "e2e: FF rumble pipeline — EventLoop routes FfEvent → DeviceIO.write correct bytes" {
    const allocator = testing.allocator;

    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    var mock_dev = try MockDeviceIO.init(allocator, &.{});
    defer mock_dev.deinit();
    const dev = mock_dev.deviceIO();
    try loop.addDevice(dev);

    const ff_pipe = try std.posix.pipe2(.{ .NONBLOCK = true });
    defer std.posix.close(ff_pipe[0]);
    defer std.posix.close(ff_pipe[1]);
    try loop.addUinputFf(ff_pipe[0]);

    const parsed = try device_mod.parseString(allocator, ff_device_toml);
    defer parsed.deinit();
    const interp = @import("../core/interpreter.zig").Interpreter.init(&parsed.value);

    var ff_out = MockFfOutput{ .ff_event = .{ .effect_type = 0x50, .strong = 0x8000, .weak = 0x4000 } };

    const RunCtx = struct {
        loop: *EventLoop,
        devs: []@import("../io/device_io.zig").DeviceIO,
        interp: *const @import("../core/interpreter.zig").Interpreter,
        ff_out: *MockFfOutput,
        cfg: *const device_mod.DeviceConfig,
        alloc: std.mem.Allocator,
    };
    var devs = [_]@import("../io/device_io.zig").DeviceIO{dev};
    var ctx = RunCtx{
        .loop = &loop,
        .devs = &devs,
        .interp = &interp,
        .ff_out = &ff_out,
        .cfg = &parsed.value,
        .alloc = allocator,
    };

    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(.{ .devices = c.devs, .interpreter = c.interp, .output = c.ff_out.outputDevice(), .allocator = c.alloc, .device_config = c.cfg, .poll_timeout_ms = 100 });
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});

    _ = try std.posix.write(ff_pipe[1], &[_]u8{1});
    std.Thread.sleep(20 * std.time.ns_per_ms);
    loop.stop();
    thread.join();

    // strong=0x8000 >> 8 = 0x80, weak=0x4000 >> 8 = 0x40
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x00, 0x08, 0x00, 0x80, 0x40, 0x00, 0x00, 0x00 },
        mock_dev.write_log.items,
    );
}

test "e2e: FF stop (value=0) — EventLoop routes zero FfEvent → all-zero bytes written" {
    const allocator = testing.allocator;

    var loop = try EventLoop.initManaged();
    defer loop.deinit();

    var mock_dev = try MockDeviceIO.init(allocator, &.{});
    defer mock_dev.deinit();
    const dev = mock_dev.deviceIO();
    try loop.addDevice(dev);

    const ff_pipe = try std.posix.pipe2(.{ .NONBLOCK = true });
    defer std.posix.close(ff_pipe[0]);
    defer std.posix.close(ff_pipe[1]);
    try loop.addUinputFf(ff_pipe[0]);

    const parsed = try device_mod.parseString(allocator, ff_device_toml);
    defer parsed.deinit();
    const interp = @import("../core/interpreter.zig").Interpreter.init(&parsed.value);

    var ff_out = MockFfOutput{ .ff_event = .{ .effect_type = 0x50, .strong = 0, .weak = 0 } };

    var devs = [_]@import("../io/device_io.zig").DeviceIO{dev};

    const RunCtx = struct {
        loop: *EventLoop,
        devs: []@import("../io/device_io.zig").DeviceIO,
        interp: *const @import("../core/interpreter.zig").Interpreter,
        ff_out: *MockFfOutput,
        cfg: *const device_mod.DeviceConfig,
        alloc: std.mem.Allocator,
    };
    var ctx = RunCtx{
        .loop = &loop,
        .devs = &devs,
        .interp = &interp,
        .ff_out = &ff_out,
        .cfg = &parsed.value,
        .alloc = allocator,
    };

    const T = struct {
        fn run(c: *RunCtx) !void {
            try c.loop.run(.{ .devices = c.devs, .interpreter = c.interp, .output = c.ff_out.outputDevice(), .allocator = c.alloc, .device_config = c.cfg, .poll_timeout_ms = 100 });
        }
    };
    const thread = try std.Thread.spawn(.{}, T.run, .{&ctx});

    _ = try std.posix.write(ff_pipe[1], &[_]u8{1});
    std.Thread.sleep(20 * std.time.ns_per_ms);
    loop.stop();
    thread.join();

    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
        mock_dev.write_log.items,
    );
}

// --- Multi-report non-IMU gyro regressions ---

test "e2e: gyro mouse — interleaved non-IMU button reports do not double-count REL" {
    const allocator = testing.allocator;
    const toml =
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LM"
        \\activation = "hold"
        \\
        \\[layer.gyro]
        \\mode = "mouse"
        \\sensitivity = 60.0
        \\deadzone = 40
        \\smoothing = 0.4
        \\invert_y = true
    ;

    var ctx_imu_only = try makeMapper(toml, allocator);
    defer ctx_imu_only.deinit();
    var m_imu = &ctx_imu_only.mapper;

    var ctx_interleaved = try makeMapper(toml, allocator);
    defer ctx_interleaved.deinit();
    var m_int = &ctx_interleaved.mapper;

    const lm = btnMask(.LM);
    const a_btn = btnMask(.A);

    // Activate hold layer on both mappers.
    _ = try m_imu.apply(.{ .buttons = lm }, 4, 0);
    _ = m_imu.onLayerTimerExpired();
    _ = try m_int.apply(.{ .buttons = lm }, 4, 0);
    _ = m_int.onLayerTimerExpired();

    var sum_imu_x: i32 = 0;
    var sum_imu_y: i32 = 0;
    var sum_int_x: i32 = 0;
    var sum_int_y: i32 = 0;

    for (0..10) |i| {
        const ts: i128 = @as(i128, @intCast(i + 1)) * 8_000_000;
        const imu_delta = state_mod.GamepadStateDelta{
            .buttons = lm,
            .buttons_mask = lm,
            .gyro_x = 1000,
            .gyro_y = 2000,
            .gyro_z = 0,
        };

        const ev_imu = try m_imu.apply(imu_delta, 4, ts);
        for (ev_imu.aux.slice()) |e| switch (e) {
            .rel => |r| {
                if (r.code == REL_X) sum_imu_x += r.value;
                if (r.code == REL_Y) sum_imu_y += r.value;
            },
            else => {},
        };

        const ev_int = try m_int.apply(imu_delta, 4, ts);
        for (ev_int.aux.slice()) |e| switch (e) {
            .rel => |r| {
                if (r.code == REL_X) sum_int_x += r.value;
                if (r.code == REL_Y) sum_int_y += r.value;
            },
            else => {},
        };

        // Interleaved button-only standard report (no gyro/accel fields).
        const ev_btn = try m_int.apply(.{
            .buttons = if (i % 2 == 0) a_btn else 0,
            .buttons_mask = a_btn,
        }, 4, ts + 2_000_000);
        for (ev_btn.aux.slice()) |e| switch (e) {
            .rel => return error.UnexpectedRelOnNonImuReport,
            else => {},
        };
    }

    try testing.expect(sum_imu_x != 0);
    try testing.expect(sum_imu_y != 0);
    try testing.expectEqual(sum_imu_x, sum_int_x);
    try testing.expectEqual(sum_imu_y, sum_int_y);
    try testing.expectEqual(m_imu.gyro_proc.ema_x, m_int.gyro_proc.ema_x);
    try testing.expectEqual(m_imu.gyro_proc.ema_y, m_int.gyro_proc.ema_y);
    try testing.expectEqual(m_imu.gyro_proc.accum_x, m_int.gyro_proc.accum_x);
    try testing.expectEqual(m_imu.gyro_proc.accum_y, m_int.gyro_proc.accum_y);
}

test "e2e: gyro mouse — accel-only non-IMU report does not re-process stale gyro" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity = 60.0
        \\deadzone = 40
        \\smoothing = 0.4
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    _ = try m.apply(.{ .gyro_y = 10000 }, 4, 0);
    const ema_after_gyro = m.gyro_proc.ema_x;
    try testing.expect(ema_after_gyro != 0);

    const ev_accel = try m.apply(.{ .accel_x = 100, .accel_z = 8192 }, 4, 4_000_000);
    for (ev_accel.aux.slice()) |e| switch (e) {
        .rel => return error.UnexpectedRelOnAccelOnlyReport,
        else => {},
    };
    try testing.expectEqual(ema_after_gyro, m.gyro_proc.ema_x);
}

test "e2e: gyro mouse — button-only activate skips stale gyro and release still resets" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "mouse"
        \\activate = "hold_RB"
        \\sensitivity = 60.0
        \\deadzone = 40
        \\smoothing = 0.4
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const rb = btnMask(.RB);

    // Inactive IMU frame seeds state.gyro_y while RB is not held.
    _ = try m.apply(.{ .buttons = 0, .gyro_y = 10000 }, 4, 0);
    try testing.expectEqual(@as(f32, 0), m.gyro_proc.ema_x);

    // Button-only RB press must not jump using stale pre-activation gyro_y.
    const ev_press = try m.apply(.{ .buttons = rb }, 4, 4_000_000);
    for (ev_press.aux.slice()) |e| switch (e) {
        .rel => return error.UnexpectedRelOnStaleActivate,
        else => {},
    };
    try testing.expectEqual(@as(f32, 0), m.gyro_proc.ema_x);

    // Fresh IMU frame while RB is held produces motion and populates EMA.
    const ev_imu = try m.apply(.{ .buttons = rb, .gyro_y = 10000 }, 4, 8_000_000);
    var saw_rel = false;
    for (ev_imu.aux.slice()) |e| switch (e) {
        .rel => saw_rel = true,
        else => {},
    };
    try testing.expect(saw_rel);
    try testing.expect(m.gyro_proc.ema_x != 0);

    // Button-only RB release must still reset gyro_proc.
    _ = try m.apply(.{ .buttons = 0 }, 4, 12_000_000);
    try testing.expectEqual(@as(f32, 0), m.gyro_proc.ema_x);
    try testing.expectEqual(@as(f32, 0), m.gyro_proc.ema_y);
    try testing.expectEqual(@as(f32, 0), m.gyro_proc.accum_x);
    try testing.expectEqual(@as(f32, 0), m.gyro_proc.accum_y);
}

test "e2e: gyro joystick — interleaved non-IMU reports hold output without stepping EMA" {
    const allocator = testing.allocator;
    const toml =
        \\[gyro]
        \\mode = "joystick"
        \\target = "right_stick"
        \\sensitivity = 1.0
        \\deadzone = 0
        \\smoothing = 0.5
    ;

    var ctx_imu = try makeMapper(toml, allocator);
    defer ctx_imu.deinit();
    var m_imu = &ctx_imu.mapper;

    var ctx_int = try makeMapper(toml, allocator);
    defer ctx_int.deinit();
    var m_int = &ctx_int.mapper;

    const ev1_imu = try m_imu.apply(.{ .gyro_y = 10000, .gyro_x = 4000, .rx = -5000, .ry = 5000 }, 4, 0);
    const ev1_int = try m_int.apply(.{ .gyro_y = 10000, .gyro_x = 4000, .rx = -5000, .ry = 5000 }, 4, 0);
    try testing.expectEqual(ev1_imu.gamepad.rx, ev1_int.gamepad.rx);
    try testing.expectEqual(ev1_imu.gamepad.ry, ev1_int.gamepad.ry);
    try testing.expect(ev1_int.gamepad.rx != -5000);

    // Interleaved button-only and stick-only reports must not step EMA or flicker to physical stick.
    const ev_btn = try m_int.apply(.{ .buttons = btnMask(.A) }, 4, 2_000_000);
    try testing.expectEqual(ev1_int.gamepad.rx, ev_btn.gamepad.rx);
    try testing.expectEqual(ev1_int.gamepad.ry, ev_btn.gamepad.ry);
    try testing.expectEqual(m_imu.gyro_proc.ema_x, m_int.gyro_proc.ema_x);

    const ev_stick = try m_int.apply(.{ .rx = 12345, .ry = -12345 }, 4, 4_000_000);
    try testing.expectEqual(ev1_int.gamepad.rx, ev_stick.gamepad.rx);
    try testing.expectEqual(ev1_int.gamepad.ry, ev_stick.gamepad.ry);
    try testing.expectEqual(m_imu.gyro_proc.ema_x, m_int.gyro_proc.ema_x);
}

test "e2e: gyro joystick blend_stick — non-IMU stick report blends fresh stick with held gyro" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\target = "right_stick"
        \\blend_stick = true
        \\sensitivity = 1.0
        \\deadzone = 0
        \\smoothing = 0.5
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const ev1 = try m.apply(.{ .gyro_y = 6000, .rx = 1000 }, 4, 0);
    const raw_gyro_x = ev1.gamepad.rx - 1000;
    try testing.expect(raw_gyro_x != 0);
    const ema_after_1 = m.gyro_proc.ema_x;

    // Non-IMU report updates physical rx: output must blend new rx with held raw gyro, without stepping EMA.
    const ev2 = try m.apply(.{ .rx = 20000 }, 4, 4_000_000);
    try testing.expectEqual(ema_after_1, m.gyro_proc.ema_x);
    try testing.expectEqual(@as(i16, @intCast(std.math.clamp(@as(i32, 20000) + @as(i32, raw_gyro_x), -32767, 32767))), ev2.gamepad.rx);
}

test "e2e: gyro joystick — button-only deactivation and layer change clear held output" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\target = "right_stick"
        \\activate = "hold_RB"
        \\sensitivity = 1.0
        \\deadzone = 0
        \\smoothing = 0.0
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const rb = btnMask(.RB);

    const ev_on = try m.apply(.{ .buttons = rb, .gyro_y = 10000, .rx = 1234 }, 4, 0);
    try testing.expect(ev_on.gamepad.rx != 1234);

    // Button-only RB release restores physical stick immediately and clears cached output.
    const ev_off = try m.apply(.{ .buttons = 0 }, 4, 4_000_000);
    try testing.expectEqual(@as(i16, 1234), ev_off.gamepad.rx);

    // Button-only RB re-press before any new IMU report must not replay old gyro output.
    const ev_repress = try m.apply(.{ .buttons = rb }, 4, 8_000_000);
    try testing.expectEqual(@as(i16, 1234), ev_repress.gamepad.rx);

    // Hold-layer timer activation clears cached base-layer gyro joystick output and
    // resets gyro EMA so a following button-only report on the new layer does not
    // replay the prior layer's output.
    var ctx_layer = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\target = "right_stick"
        \\sensitivity = 1.0
        \\deadzone = 0
        \\smoothing = 0.5
        \\
        \\[[layer]]
        \\name = "alt"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.gyro]
        \\mode = "joystick"
        \\target = "right_stick"
        \\sensitivity = 1.0
        \\deadzone = 0
        \\smoothing = 0.5
    , allocator);
    defer ctx_layer.deinit();
    var ml = &ctx_layer.mapper;

    const ev_base = try ml.apply(.{ .gyro_y = 10000, .rx = 2222 }, 4, 0);
    try testing.expect(ev_base.gamepad.rx != 2222);
    try testing.expect(ml.gyro_proc.ema_x != 0);

    _ = try ml.apply(.{ .buttons = btnMask(.LT) }, 4, 4_000_000);
    _ = ml.onLayerTimerExpired();
    try testing.expectEqual(@as(f32, 0), ml.gyro_proc.ema_x);
    const ev_alt_btn = try ml.apply(.{ .buttons = btnMask(.LT) | btnMask(.A) }, 4, 8_000_000);
    try testing.expectEqual(@as(i16, 2222), ev_alt_btn.gamepad.rx);
}

test "e2e: gyro joystick tilt — interleaved button-only and gyro-only reports hold tilt without stepping EMA" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "joystick"
        \\response = "tilt"
        \\target = "left_stick"
        \\axis_x = "roll"
        \\axis_y = "none"
        \\degrees_full = 35.0
        \\sensitivity_x = 1.0
        \\smoothing = 0.5
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const ev1 = try m.apply(.{ .accel_x = -5735, .accel_y = 0, .accel_z = 8192, .ax = 111, .ay = -222 }, 4, 0);
    try testing.expect(ev1.gamepad.ax > 0);
    try testing.expectEqual(@as(i16, -222), ev1.gamepad.ay);
    const ema_after_1 = m.gyro_proc.ema_x;

    // Button-only report holds tilt ax, preserves physical ay, does not step EMA.
    const ev_btn = try m.apply(.{ .buttons = btnMask(.A) }, 4, 4_000_000);
    try testing.expectEqual(ev1.gamepad.ax, ev_btn.gamepad.ax);
    try testing.expectEqual(@as(i16, -222), ev_btn.gamepad.ay);
    try testing.expectEqual(ema_after_1, m.gyro_proc.ema_x);

    // Gyro-only report (no accel) also does not step tilt EMA.
    const ev_gyro = try m.apply(.{ .gyro_x = 5000, .gyro_y = 5000, .gyro_z = 5000 }, 4, 8_000_000);
    try testing.expectEqual(ev1.gamepad.ax, ev_gyro.gamepad.ax);
    try testing.expectEqual(@as(i16, -222), ev_gyro.gamepad.ay);
    try testing.expectEqual(ema_after_1, m.gyro_proc.ema_x);

    // Explicit zero accel delta (such as sequence_gate neutralDelta) clears held tilt output.
    const ev_zero_accel = try m.apply(.{ .accel_x = 0, .accel_y = 0, .accel_z = 0, .ax = 111, .ay = -222 }, 4, 12_000_000);
    try testing.expectEqual(@as(i16, 111), ev_zero_accel.gamepad.ax);
    try testing.expectEqual(@as(i16, -222), ev_zero_accel.gamepad.ay);
}

test "e2e: gyro mouse — explicit zero IMU delta still decays EMA" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity = 60.0
        \\deadzone = 0
        \\smoothing = 0.5
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    _ = try m.apply(.{ .gyro_y = 10000 }, 4, 0);
    const ema1 = m.gyro_proc.ema_x;
    try testing.expect(ema1 > 0);

    _ = try m.apply(.{ .gyro_x = 0, .gyro_y = 0, .gyro_z = 0 }, 4, 4_000_000);
    try testing.expect(@abs(m.gyro_proc.ema_x - ema1 * 0.5) < 0.01);
}
