// Macro end-to-end integration tests (L0/L1).
// Covers: multi-device parallel, macro playback, pause_for_release, hot-reload, layer macro cleanup.

const std = @import("std");
const testing = std.testing;
const posix = std.posix;

const h = @import("helpers.zig");
const mapping = @import("../config/mapping.zig");
const mapper_mod = @import("../core/mapper.zig");
const state_mod = @import("../core/state.zig");
const macro_mod = @import("../core/macro.zig");
const macro_player_mod = @import("../core/macro_player.zig");
const timer_queue_mod = @import("../core/timer_queue.zig");
const aux_drt = @import("aux_drt.zig");
const device_mod = @import("../config/device.zig");
const EventLoop = @import("../event_loop.zig").EventLoop;
const DeviceInstance = @import("../device_instance.zig").DeviceInstance;
const MockDeviceIO = @import("mock_device_io.zig").MockDeviceIO;
const uinput = @import("../io/uinput.zig");

const Mapper = mapper_mod.Mapper;
const AuxEventList = mapper_mod.AuxEventList;
const ButtonId = state_mod.ButtonId;
const MacroStep = macro_mod.MacroStep;
const Macro = macro_mod.Macro;
const MacroPlayer = macro_player_mod.MacroPlayer;
const AxisInjection = macro_player_mod.AxisInjection;
const TimerQueue = timer_queue_mod.TimerQueue;

const KEY_B = h.KEY_B;
const KEY_F13 = h.KEY_F13;
const KEY_LEFT = h.KEY_LEFT;
const KEY_LEFTSHIFT = h.KEY_LEFTSHIFT;

const btnMask = h.btnMask;
const makeMapper = h.makeMapper;

const minimal_device_toml =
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
    \\[report.match]
    \\offset = 0
    \\expect = [0x01]
;

/// Minimal DeviceInstance wired to a MockDeviceIO, null output.
fn testInstance(
    allocator: std.mem.Allocator,
    mock: *MockDeviceIO,
    cfg: *const device_mod.DeviceConfig,
) !DeviceInstance {
    const devices = try allocator.alloc(@import("../io/device_io.zig").DeviceIO, 1);
    errdefer allocator.free(devices);
    devices[0] = mock.deviceIO();

    var loop = try EventLoop.initManaged();
    errdefer loop.deinit();
    try loop.addDevice(devices[0]);

    return DeviceInstance{
        .allocator = allocator,
        .devices = devices,
        .loop = loop,
        .interp = @import("../core/interpreter.zig").Interpreter.init(cfg),
        .mapper = null,
        .owner = .none,
        .primary_output = null,
        .imu_output = null,
        .aux_dev = null,
        .touchpad_dev = null,
        .generic_state = null,
        .generic_uinput = null,
        .device_cfg = cfg,
        .pending_mapping = null,
        .stopped = false,
        .poll_timeout_ms = 100,
    };
}

// --- Multi-device parallel (L1) ---

test "macro: multi-device — stop(A) does not affect B" {
    const allocator = testing.allocator;

    const parsed = try device_mod.parseString(allocator, minimal_device_toml);
    defer parsed.deinit();

    var mock_a = try MockDeviceIO.init(allocator, &.{});
    defer mock_a.deinit();
    var mock_b = try MockDeviceIO.init(allocator, &.{});
    defer mock_b.deinit();

    var inst_a = try testInstance(allocator, &mock_a, &parsed.value);
    defer {
        inst_a.loop.deinit();
        allocator.free(inst_a.devices);
    }
    var inst_b = try testInstance(allocator, &mock_b, &parsed.value);
    defer {
        inst_b.loop.deinit();
        allocator.free(inst_b.devices);
    }

    const RunFn = struct {
        fn run(i: *DeviceInstance) !void {
            try i.run();
        }
    };

    const ta = try std.Thread.spawn(.{}, RunFn.run, .{&inst_a});
    const tb = try std.Thread.spawn(.{}, RunFn.run, .{&inst_b});

    try h.waitRunning(&inst_a.loop);
    try h.waitRunning(&inst_b.loop);

    // Stop A; B should keep running.
    inst_a.stop();
    ta.join();

    try testing.expect(inst_a.stopped);
    try testing.expect(!inst_b.stopped);

    inst_b.stop();
    tb.join();
    try testing.expect(inst_b.stopped);
}

test "macro: multi-device — independent write sinks" {
    // Two instances share no output — writes to mock_a are not visible in mock_b.
    const allocator = testing.allocator;

    var mock_a = try MockDeviceIO.init(allocator, &.{});
    defer mock_a.deinit();
    var mock_b = try MockDeviceIO.init(allocator, &.{});
    defer mock_b.deinit();

    try mock_a.deviceIO().write(&[_]u8{ 0xAA, 0xBB });

    try testing.expectEqualSlices(u8, &[_]u8{ 0xAA, 0xBB }, mock_a.write_log.items);
    try testing.expectEqual(@as(usize, 0), mock_b.write_log.items.len);
}

// --- Macro playback (L0) ---

test "macro: macro playback — tap B, delay 50, tap LEFT sequence" {
    const allocator = testing.allocator;

    const steps = [_]MacroStep{
        .{ .tap = "KEY_B" },
        .{ .delay = 50 },
        .{ .tap = "KEY_LEFT" },
    };
    const m = Macro{ .name = "dodge_roll", .steps = &steps };
    var player = MacroPlayer.init(&m, 1, 0);
    var q = TimerQueue.init(allocator, -1);
    defer q.deinit();

    // First step: tap B (press+release), then hits delay → not done.
    var aux1 = AuxEventList{};
    var injected1: u64 = 0;
    var tap_rel1: u64 = 0;
    var axes1 = AxisInjection{};
    const done1 = try player.step(&aux1, &q, &injected1, &tap_rel1, &axes1, 0);
    try testing.expect(!done1);
    // Two events: KEY_B press + release.
    try testing.expectEqual(@as(usize, 2), aux1.len);
    switch (aux1.get(0)) {
        .key => |k| {
            try testing.expectEqual(KEY_B, k.code);
            try testing.expect(k.pressed);
        },
        else => return error.WrongType,
    }
    switch (aux1.get(1)) {
        .key => |k| {
            try testing.expectEqual(KEY_B, k.code);
            try testing.expect(!k.pressed);
        },
        else => return error.WrongType,
    }
    // Delay armed in queue.
    try testing.expectEqual(@as(usize, 1), q.heap.count());

    // Second step (after timer expiry): tap LEFT → done.
    var aux2 = AuxEventList{};
    var injected2: u64 = 0;
    var tap_rel2: u64 = 0;
    var axes2 = AxisInjection{};
    // Advance now_ns past the 50ms delay deadline so the step can proceed.
    const after_delay: i128 = 50 * std.time.ns_per_ms + 1;
    const done2 = try player.step(&aux2, &q, &injected2, &tap_rel2, &axes2, after_delay);
    try testing.expect(done2);
    try testing.expectEqual(@as(usize, 2), aux2.len);
    switch (aux2.get(0)) {
        .key => |k| {
            try testing.expectEqual(KEY_LEFT, k.code);
            try testing.expect(k.pressed);
        },
        else => return error.WrongType,
    }
    switch (aux2.get(1)) {
        .key => |k| {
            try testing.expectEqual(KEY_LEFT, k.code);
            try testing.expect(!k.pressed);
        },
        else => return error.WrongType,
    }
}

test "macro: pause_for_release — down LSHIFT, pause, no output until released" {
    const allocator = testing.allocator;

    const steps = [_]MacroStep{
        .{ .down = "KEY_LEFTSHIFT" },
        .pause_for_release,
        .{ .up = "KEY_LEFTSHIFT" },
    };
    const m = Macro{ .name = "shift_hold", .steps = &steps };
    var player = MacroPlayer.init(&m, 1, 0);
    var q = TimerQueue.init(allocator, -1);
    defer q.deinit();

    // First step: down LSHIFT → press emitted, then pause_for_release → halts.
    var aux1 = AuxEventList{};
    var injected1: u64 = 0;
    var tap_rel1: u64 = 0;
    var axes1 = AxisInjection{};
    const done1 = try player.step(&aux1, &q, &injected1, &tap_rel1, &axes1, 0);
    try testing.expect(!done1);
    try testing.expectEqual(@as(usize, 1), aux1.len);
    switch (aux1.get(0)) {
        .key => |k| {
            try testing.expectEqual(KEY_LEFTSHIFT, k.code);
            try testing.expect(k.pressed);
        },
        else => return error.WrongType,
    }
    try testing.expect(player.waiting_for_release);

    // Trigger held — no further output.
    var aux2 = AuxEventList{};
    var injected2: u64 = 0;
    var tap_rel2: u64 = 0;
    var axes2 = AxisInjection{};
    const done2 = try player.step(&aux2, &q, &injected2, &tap_rel2, &axes2, 0);
    try testing.expect(!done2);
    try testing.expectEqual(@as(usize, 0), aux2.len);

    // Release trigger → resume → up LSHIFT → done.
    player.notifyTriggerReleased();
    var aux3 = AuxEventList{};
    var injected3: u64 = 0;
    var tap_rel3: u64 = 0;
    var axes3 = AxisInjection{};
    const done3 = try player.step(&aux3, &q, &injected3, &tap_rel3, &axes3, 0);
    try testing.expect(done3);
    try testing.expectEqual(@as(usize, 1), aux3.len);
    switch (aux3.get(0)) {
        .key => |k| {
            try testing.expectEqual(KEY_LEFTSHIFT, k.code);
            try testing.expect(!k.pressed);
        },
        else => return error.WrongType,
    }
}

// --- Layer switch clears active macros (L0) ---

test "macro: layer switch while macro active — held keys released, macros cleared" {
    const allocator = testing.allocator;

    var ctx = try makeMapper(
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[[macro]]
        \\name = "shift_hold"
        \\steps = [
        \\  { down = "KEY_LEFTSHIFT" },
        \\  { delay = 5000 },
        \\  { up = "KEY_LEFTSHIFT" },
        \\]
        \\
        \\[remap]
        \\M1 = "macro:shift_hold"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    // Press M1 to start macro — down LSHIFT emitted, delay armed.
    const m1_mask = btnMask(.M1);
    _ = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    // Press LT — PENDING entry alone must not clear macros.
    const lt_mask = btnMask(.LT);
    _ = try m.apply(.{ .buttons = m1_mask | lt_mask }, 16, 0);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    // Advance to ACTIVE then release LT → real layer transition → active_changed
    // fires through processLayerTriggers → active_macros cleared, releases emitted.
    _ = m.layer.onTimerExpired();
    const ev = try m.apply(.{ .buttons = m1_mask }, 16, 0);

    // active_macros must be empty after the layer truly deactivates.
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);

    // At least one release event for KEY_LEFTSHIFT should be in aux.
    var found_shift_release = false;
    for (ev.aux.slice()) |e| {
        switch (e) {
            .key => |k| if (k.code == KEY_LEFTSHIFT and !k.pressed) {
                found_shift_release = true;
            },
            else => {},
        }
    }
    try testing.expect(found_shift_release);
}

// --- Hot-reload — mapping replaced, new mapping effective (L0) ---

test "macro: hot-reload — updateMapping swaps config; next apply uses new mapping" {
    const allocator = testing.allocator;

    const parsed_dev = try device_mod.parseString(allocator, minimal_device_toml);
    defer parsed_dev.deinit();

    // Initial mapping: M1 = "macro:dodge_roll".
    const initial_toml =
        \\[[macro]]
        \\name = "dodge_roll"
        \\steps = [{ tap = "KEY_B" }]
        \\
        \\[remap]
        \\M1 = "macro:dodge_roll"
    ;
    const parsed_initial = try mapping.parseString(allocator, initial_toml);
    defer parsed_initial.deinit();

    // New mapping: M1 = "KEY_A" (no macro).
    const new_toml =
        \\[remap]
        \\M1 = "KEY_A"
    ;
    var parsed_new = try mapping.parseString(allocator, new_toml);
    defer parsed_new.deinit();

    var mock = try MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();

    const devices = try allocator.alloc(@import("../io/device_io.zig").DeviceIO, 1);
    devices[0] = mock.deviceIO();

    var loop = try EventLoop.initManaged();
    errdefer loop.deinit();
    try loop.addDevice(devices[0]);

    var inst = DeviceInstance{
        .allocator = allocator,
        .devices = devices,
        .loop = loop,
        .interp = @import("../core/interpreter.zig").Interpreter.init(&parsed_dev.value),
        .mapper = try Mapper.init(&parsed_initial.value, loop.timer_fd, allocator),
        .owner = .none,
        .primary_output = null,
        .imu_output = null,
        .aux_dev = null,
        .touchpad_dev = null,
        .generic_state = null,
        .generic_uinput = null,
        .device_cfg = &parsed_dev.value,
        .pending_mapping = null,
        .stopped = false,
        .poll_timeout_ms = 100,
    };
    defer {
        inst.mapper.?.deinit();
        inst.loop.deinit();
        allocator.free(inst.devices);
    }

    const RunFn = struct {
        fn run(i: *DeviceInstance) !void {
            try i.run();
        }
    };
    const thread = try std.Thread.spawn(.{}, RunFn.run, .{&inst});

    try h.waitRunning(&inst.loop);

    // Hot-swap: replace mapping with new_toml config.
    inst.updateMapping(&parsed_new.value);
    // poll until pending_mapping is consumed (applied on the next loop iteration)
    var w: usize = 0;
    while (w < 1000) : (w += 1) {
        if (@atomicLoad(?*mapping.MappingConfig, &inst.pending_mapping, .acquire) == null) break;
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }

    inst.stop();
    thread.join();

    // After hot-reload, inst.mapper.config must point to the new mapping.
    try testing.expectEqual(&parsed_new.value, inst.mapper.?.config);
    // pending_mapping consumed.
    try testing.expectEqual(@as(?*mapping.MappingConfig, null), inst.pending_mapping);

    // Verify new mapping: M1 press produces KEY_A, not macro.
    var m = &inst.mapper.?;
    const m1_mask = btnMask(.M1);
    const ev = try m.apply(.{ .buttons = m1_mask }, 16, 0);

    // With new mapping M1 = "KEY_A", active_macros must be empty.
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
    // M1 suppressed in gamepad output.
    try testing.expectEqual(@as(u64, 0), ev.gamepad.buttons & m1_mask);
    // KEY_A in aux.
    const KEY_A: u16 = 30;
    var found_key_a = false;
    for (ev.aux.slice()) |e| {
        switch (e) {
            .key => |k| if (k.code == KEY_A and k.pressed) {
                found_key_a = true;
            },
            else => {},
        }
    }
    try testing.expect(found_key_a);
}

test "macro: hot-reload — held remap source does not synthesize a new aux edge" {
    const allocator = testing.allocator;

    const parsed_dev = try device_mod.parseString(allocator, minimal_device_toml);
    defer parsed_dev.deinit();

    const parsed_initial = try mapping.parseString(allocator, "");
    defer parsed_initial.deinit();

    const new_toml =
        \\[remap]
        \\M1 = "KEY_F13"
    ;
    var parsed_new = try mapping.parseString(allocator, new_toml);
    defer parsed_new.deinit();

    var mock = try MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();

    const devices = try allocator.alloc(@import("../io/device_io.zig").DeviceIO, 1);
    devices[0] = mock.deviceIO();

    var loop = try EventLoop.initManaged();
    try loop.addDevice(devices[0]);

    var inst = DeviceInstance{
        .allocator = allocator,
        .devices = devices,
        .loop = loop,
        .interp = @import("../core/interpreter.zig").Interpreter.init(&parsed_dev.value),
        .mapper = try Mapper.init(&parsed_initial.value, loop.macro_timer_fd, allocator),
        .owner = .none,
        .primary_output = null,
        .imu_output = null,
        .aux_dev = null,
        .touchpad_dev = null,
        .generic_state = null,
        .generic_uinput = null,
        .device_cfg = &parsed_dev.value,
        .pending_mapping = null,
        .stopped = false,
        .poll_timeout_ms = 100,
    };
    defer {
        inst.mapper.?.deinit();
        inst.loop.deinit();
        allocator.free(inst.devices);
    }

    const m1_mask = btnMask(.M1);
    _ = try inst.mapper.?.apply(.{ .buttons = m1_mask }, 16, 0);
    inst.loop.gamepad_state.buttons = m1_mask;

    const RunFn = struct {
        fn run(i: *DeviceInstance) !void {
            try i.run();
        }
    };
    const thread = try std.Thread.spawn(.{}, RunFn.run, .{&inst});

    try h.waitRunning(&inst.loop);
    inst.updateMapping(&parsed_new.value);
    var w: usize = 0;
    while (w < 1000) : (w += 1) {
        if (@atomicLoad(?*mapping.MappingConfig, &inst.pending_mapping, .acquire) == null) break;
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }

    inst.stop();
    thread.join();

    var m = &inst.mapper.?;
    const held_after_swap = try m.apply(.{ .buttons = m1_mask }, 16, 1);
    try aux_drt.compareDeterministicAux(&.{}, held_after_swap.aux.slice());

    const release_after_swap = try m.apply(.{ .buttons = 0 }, 16, 2);
    try aux_drt.compareDeterministicAux(&.{}, release_after_swap.aux.slice());

    const real_press = try m.apply(.{ .buttons = m1_mask }, 16, 3);
    const expected_press = [_]aux_drt.AuxEvent{.{ .key = .{ .code = KEY_F13, .pressed = true } }};
    try aux_drt.compareDeterministicAux(&expected_press, real_press.aux.slice());
}

test "macro: releaseHeldAux releases held remap target before reset" {
    const allocator = testing.allocator;

    var ctx = try makeMapper(
        \\[remap]
        \\M1 = "KEY_F13"
    , allocator);
    defer ctx.deinit();

    const m1_mask = btnMask(.M1);
    const expected_press = [_]aux_drt.AuxEvent{.{ .key = .{ .code = KEY_F13, .pressed = true } }};
    const old_press = try ctx.mapper.apply(.{ .buttons = m1_mask }, 16, 0);
    try aux_drt.compareDeterministicAux(&expected_press, old_press.aux.slice());

    const release = ctx.mapper.releaseHeldAux();
    const expected_release = [_]aux_drt.AuxEvent{.{ .key = .{ .code = KEY_F13, .pressed = false } }};
    try aux_drt.compareDeterministicAux(&expected_release, release.slice());
}

test "macro: releaseHeldAux releases macro-held aux before reset" {
    const allocator = testing.allocator;

    var old_ctx = try makeMapper(
        \\[[macro]]
        \\name = "hold_shift"
        \\steps = [{ down = "KEY_LEFTSHIFT" }, { delay = 1000 }]
        \\
        \\[remap]
        \\M1 = "macro:hold_shift"
    , allocator);
    defer old_ctx.deinit();

    const m1_mask = btnMask(.M1);
    const old_press = try old_ctx.mapper.apply(.{ .buttons = m1_mask }, 16, 0);
    const expected_press = [_]aux_drt.AuxEvent{.{ .key = .{ .code = KEY_LEFTSHIFT, .pressed = true } }};
    try aux_drt.compareDeterministicAux(&expected_press, old_press.aux.slice());

    const release = old_ctx.mapper.releaseHeldAux();
    const expected_release = [_]aux_drt.AuxEvent{.{ .key = .{ .code = KEY_LEFTSHIFT, .pressed = false } }};
    try aux_drt.compareDeterministicAux(&expected_release, release.slice());
}

// --- L0: macro trigger via Mapper.apply (regression guard) ---

test "macro: mapper macro trigger — M1=macro:dodge_roll press starts player" {
    const allocator = testing.allocator;

    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "dodge_roll"
        \\steps = [{ tap = "KEY_B" }, { tap = "KEY_LEFT" }]
        \\
        \\[remap]
        \\M1 = "macro:dodge_roll"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    // Rising edge: M1 press → macro player added.
    const m1_mask = btnMask(.M1);
    const ev = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    _ = ev;

    // Macro player started and immediately ran synchronous steps (tap B + tap LEFT = 4 events).
    // Player is done (removed) since both taps are synchronous.
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
}

test "macro: mapper macro trigger — no second player on held button (no re-trigger)" {
    const allocator = testing.allocator;

    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "dodge_roll"
        \\steps = [{ tap = "KEY_B" }]
        \\
        \\[remap]
        \\M1 = "macro:dodge_roll"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const m1_mask = btnMask(.M1);
    // Frame 1: rising edge → macro starts and finishes.
    _ = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);

    // Frame 2: still held → no new player (no rising edge).
    _ = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
}

// --- delay must yield frame ---
//
// Reporter @xl666: with steps [down=Home, delay=100, tap=A, delay=100, up=Home]
// every poll-frame `Mapper.apply` resumes the player, so subsequent steps fire
// in the same frame as the delay-arming step. This produces a same-frame race
// where Home-down and A-down emit together and only one is observed downstream.
test "macro #72: delay must gate subsequent steps until timer expiry" {
    const allocator = testing.allocator;

    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "menu"
        \\steps = [
        \\  { down = "Home" },
        \\  { delay = 100 },
        \\  { tap = "A" },
        \\  { delay = 100 },
        \\  { up = "Home" },
        \\]
        \\
        \\[remap]
        \\C = "macro:menu"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const c_mask = btnMask(.C);
    const home_bit = btnMask(.Home);
    const a_bit = btnMask(.A);

    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    // Frame 0 (rising edge): only Home should be held.
    const ev0 = try m.apply(.{ .buttons = c_mask }, 16, t0);
    try testing.expectEqual(home_bit, ev0.gamepad.buttons & home_bit);
    try testing.expectEqual(@as(u64, 0), ev0.gamepad.buttons & a_bit);

    // Mid-delay frames (USB poll cadence ~4ms): macro must not advance, so
    // Home stays held and A stays clear. Reporter's bug: A fires here.
    var t: i128 = t0 + 4 * ns_per_ms;
    while (t < t0 + 100 * ns_per_ms) : (t += 4 * ns_per_ms) {
        const evN = try m.apply(.{ .buttons = c_mask }, 4, t);
        try testing.expectEqual(home_bit, evN.gamepad.buttons & home_bit);
        try testing.expectEqual(@as(u64, 0), evN.gamepad.buttons & a_bit);
    }

    // Timer expiry: tap=A arms a timed 30 ms pulse and emits immediately.
    const t_expire1: i128 = t0 + 100 * ns_per_ms;
    const ev_press = m.onMacroTimerExpiredEvents(t_expire1);
    try testing.expect(ev_press.gamepad != null);
    try testing.expectEqual(home_bit, ev_press.gamepad.?.buttons & home_bit);
    try testing.expectEqual(a_bit, ev_press.gamepad.?.buttons & a_bit);

    // Interleaved reports during the 30 ms tap window keep both Home and A asserted.
    const ev_mid = try m.apply(.{ .buttons = c_mask }, 4, t_expire1 + 10 * ns_per_ms);
    try testing.expectEqual(home_bit, ev_mid.gamepad.buttons & home_bit);
    try testing.expectEqual(a_bit, ev_mid.gamepad.buttons & a_bit);

    // Tap release timer fires at +30 ms: A clears while Home stays held.
    const ev_release = m.onMacroTimerExpiredEvents(t_expire1 + 30 * ns_per_ms);
    try testing.expect(ev_release.gamepad != null);
    try testing.expectEqual(home_bit, ev_release.gamepad.?.buttons & home_bit);
    try testing.expectEqual(@as(u64, 0), ev_release.gamepad.?.buttons & a_bit);

    // Mid second-delay: still no premature up=Home.
    var t2: i128 = t_expire1 + 34 * ns_per_ms;
    while (t2 < t_expire1 + 100 * ns_per_ms) : (t2 += 4 * ns_per_ms) {
        const evN = try m.apply(.{ .buttons = c_mask }, 4, t2);
        try testing.expectEqual(home_bit, evN.gamepad.buttons & home_bit);
        try testing.expectEqual(@as(u64, 0), evN.gamepad.buttons & a_bit);
    }

    // Second timer expiry: Home released immediately.
    const t_expire2: i128 = t_expire1 + 100 * ns_per_ms;
    const ev_after2 = m.onMacroTimerExpiredEvents(t_expire2);
    try testing.expect(ev_after2.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev_after2.gamepad.?.buttons & home_bit);
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
}

// --- repeat_delay_ms — turbo / combo while-held ---
//
// Reporter @VaisVaisov: bind a macro to RM, enable repeat. While the trigger is
// held the macro restarts after repeat_delay_ms; releasing the trigger lets the
// in-flight iteration finish naturally and stops further restarts.
test "macro #119: repeat_delay_ms emits gamepad-button taps repeatedly while held" {
    const allocator = testing.allocator;

    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "spam_a"
        \\repeat_delay_ms = 50
        \\steps = [
        \\  { tap = "A" },
        \\]
        \\
        \\[remap]
        \\C = "macro:spam_a"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const c_mask = btnMask(.C);
    const a_bit = btnMask(.A);
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    // Frame 0 (rising edge of C): macro spawns; first tap asserts A for 30 ms.
    const ev0 = try m.apply(.{ .buttons = c_mask }, 16, t0);
    try testing.expectEqual(a_bit, ev0.gamepad.buttons & a_bit);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    // Frame 1 (+4 ms): A remains held during its 30 ms tap window.
    const ev1 = try m.apply(.{ .buttons = c_mask }, 4, t0 + 4 * ns_per_ms);
    try testing.expectEqual(a_bit, ev1.gamepad.buttons & a_bit);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    // At +30 ms: tap release timer clears A before the 50 ms restart deadline.
    const ev_rel1 = m.onMacroTimerExpiredEvents(t0 + 30 * ns_per_ms);
    try testing.expect(ev_rel1.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev_rel1.gamepad.?.buttons & a_bit);

    // Off-gap between release (+30 ms) and restart (+50 ms): A stays clear.
    var t: i128 = t0 + 34 * ns_per_ms;
    while (t < t0 + 50 * ns_per_ms) : (t += 4 * ns_per_ms) {
        const evN = try m.apply(.{ .buttons = c_mask }, 4, t);
        try testing.expectEqual(@as(u64, 0), evN.gamepad.buttons & a_bit);
    }

    // Restart timer fires at +50 ms: second tap emits immediately.
    const t_restart1: i128 = t0 + 50 * ns_per_ms;
    const ev_press = m.onMacroTimerExpiredEvents(t_restart1);
    try testing.expect(ev_press.gamepad != null);
    try testing.expectEqual(a_bit, ev_press.gamepad.?.buttons & a_bit);

    // Release trigger between iterations: in-flight tap finishes its 30 ms pulse.
    const ev_held = try m.apply(.{ .buttons = 0 }, 4, t_restart1 + 2 * ns_per_ms);
    try testing.expectEqual(a_bit, ev_held.gamepad.buttons & a_bit);
    const ev_release = m.onMacroTimerExpiredEvents(t_restart1 + 30 * ns_per_ms);
    try testing.expect(ev_release.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev_release.gamepad.?.buttons & a_bit);

    // Second restart timer expires after release: player completes, no tap emitted.
    const t_restart2: i128 = t_restart1 + 50 * ns_per_ms;
    const ev_done_timer = m.onMacroTimerExpiredEvents(t_restart2);
    try testing.expect(ev_done_timer.gamepad == null);
    const ev_done = try m.apply(.{ .buttons = 0 }, 4, t_restart2 + ns_per_ms);
    try testing.expectEqual(@as(u64, 0), ev_done.gamepad.buttons & a_bit);
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
}

test "macro #119: non-repeat macro unaffected (single-shot completion)" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "once"
        \\steps = [
        \\  { tap = "A" },
        \\]
        \\
        \\[remap]
        \\C = "macro:once"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const c_mask = btnMask(.C);
    const a_bit = btnMask(.A);
    const t0: i128 = 1_000_000_000;
    const ns_per_ms: i128 = std.time.ns_per_ms;

    const ev0 = try m.apply(.{ .buttons = c_mask }, 16, t0);
    try testing.expectEqual(a_bit, ev0.gamepad.buttons & a_bit);

    // Single-shot macro removes its player immediately; timed tap outlives it.
    _ = try m.apply(.{ .buttons = c_mask }, 4, t0 + 4 * ns_per_ms);
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
}

// --- F-2: completed macro / resolved gesture timer-owned taps survive a
// same-frame layer transition while active-macro taps are cancelled with their
// owning player.

test "macro F-2: completed macro timer-staged tap survives same-frame layer toggle" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[remap]
        \\X = "macro:delayed_a"
        \\
        \\[[macro]]
        \\name = "delayed_a"
        \\steps = [
        \\  { delay = 50 },
        \\  { tap = "A" },
        \\]
        \\
        \\[[layer]]
        \\name = "fn"
        \\trigger = "LB"
        \\activation = "toggle"
        \\
        \\[layer.remap]
        \\Y = "KEY_F1"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const x_mask = btnMask(.X);
    const lb_mask = btnMask(.LB);
    const a_bit = btnMask(.A);
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    // Frame 1: X rising edge spawns the macro (delay step arms the timer); LB
    // press only arms the toggle (toggle flips on release).
    _ = try m.apply(.{ .buttons = x_mask | lb_mask }, 16, t0);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    // Frame 2: X released, LB still held. Macro remains in-flight on its delay.
    _ = try m.apply(.{ .buttons = lb_mask }, 4, t0 + 4 * ns_per_ms);

    // Timer expiry: delay elapses, tap "A" runs, macro completes and is removed.
    // The tap token is detached (completed macro) and emits immediately.
    const tap_ev = m.onMacroTimerExpiredEvents(t0 + 60 * ns_per_ms);
    try testing.expect(tap_ev.gamepad != null);
    try testing.expectEqual(a_bit, tap_ev.gamepad.?.buttons & a_bit);
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);

    // Frame 3: LB released -> toggle flips -> layer active_changed. The detached
    // tap from the already-completed macro must survive the layer switch and
    // release on its own timer expiry.
    const ev = try m.apply(.{ .buttons = 0 }, 4, t0 + 61 * ns_per_ms);
    try testing.expectEqual(a_bit, ev.gamepad.buttons & a_bit);

    const rel_ev = m.onMacroTimerExpiredEvents(t0 + 90 * ns_per_ms);
    try testing.expect(rel_ev.gamepad != null);
    try testing.expectEqual(@as(u64, 0), rel_ev.gamepad.?.buttons & a_bit);
}

// Guard (green before and after): a still-active repeat macro's staged tap is
// discarded when the layer transition cancels that macro. This pins the
// cancelled-macro semantics the fix must preserve.
test "macro F-2 guard: still-active repeat macro's staged tap discarded on layer cancel" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[remap]
        \\C = "macro:spam_a"
        \\
        \\[[macro]]
        \\name = "spam_a"
        \\repeat_delay_ms = 50
        \\steps = [
        \\  { tap = "A" },
        \\]
        \\
        \\[[layer]]
        \\name = "fn"
        \\trigger = "LB"
        \\activation = "toggle"
        \\
        \\[layer.remap]
        \\Y = "KEY_F1"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const c_mask = btnMask(.C);
    const lb_mask = btnMask(.LB);
    const a_bit = btnMask(.A);
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    // Frame 1: C spawns the repeat macro (first tap emitted immediately); LB arms toggle.
    _ = try m.apply(.{ .buttons = c_mask | lb_mask }, 16, t0);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    // Frame 2: first tap finishes at +30 ms; macro still active awaiting restart.
    _ = m.onMacroTimerExpiredEvents(t0 + 30 * ns_per_ms);
    _ = try m.apply(.{ .buttons = c_mask | lb_mask }, 4, t0 + 34 * ns_per_ms);

    // Restart timer fires: macro restarts, arms a new tap while still active.
    const restart_ev = m.onMacroTimerExpiredEvents(t0 + 50 * ns_per_ms);
    try testing.expect(restart_ev.gamepad != null);
    try testing.expectEqual(a_bit, restart_ev.gamepad.?.buttons & a_bit);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    // Frame 3: LB released -> toggle flips -> layer cancels the active macro.
    // Its timed tap belongs to a cancelled macro and must clear immediately,
    // and its cancelled release deadline must not fire later.
    const ev = try m.apply(.{ .buttons = 0 }, 4, t0 + 51 * ns_per_ms);
    try testing.expectEqual(@as(u64, 0), ev.gamepad.buttons & a_bit);
    const stale = m.onMacroTimerExpiredEvents(t0 + 80 * ns_per_ms);
    try testing.expect(stale.gamepad == null);
}

// Guard (green before and after): when a HOLD layer DEACTIVATES, both
// deactivation cancel paths must subtract the cancelled player's staged taps —
// the waiting_for_release drain-then-cancel path (delay after
// pause_for_release) and the plain not-waiting cancel path. Two macros with
// distinct staged bits pin both sites.
test "macro F-2 guard: layer deactivation subtracts staged taps of cancelled waiting and repeat macros" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[remap]
        \\X = "macro:waiter"
        \\C = "macro:spam_b"
        \\
        \\[[macro]]
        \\name = "waiter"
        \\steps = [
        \\  { delay = 50 },
        \\  { tap = "A" },
        \\  "pause_for_release",
        \\  { delay = 60000 },
        \\]
        \\
        \\[[macro]]
        \\name = "spam_b"
        \\repeat_delay_ms = 50
        \\steps = [
        \\  { tap = "B" },
        \\]
        \\
        \\[[layer]]
        \\name = "combo"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold_timeout = 50
        \\
        \\[layer.remap]
        \\Y = "KEY_F1"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const lb_mask = btnMask(.LB);
    const x_mask = btnMask(.X);
    const c_mask = btnMask(.C);
    const a_bit = btnMask(.A);
    const b_bit = btnMask(.B);
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    // LB pressed -> layer PENDING; mock timer expiry -> ACTIVE.
    _ = try m.apply(.{ .buttons = lb_mask }, 16, t0);
    _ = m.layer.onTimerExpired();
    // Absorb the activation active_changed before spawning macros.
    _ = try m.apply(.{ .buttons = lb_mask }, 4, t0 + ns_per_ms);

    // Spawn both macros while the layer is active. waiter parks on its delay;
    // spam_b taps B immediately and schedules a restart.
    _ = try m.apply(.{ .buttons = lb_mask | x_mask | c_mask }, 4, t0 + 2 * ns_per_ms);
    try testing.expectEqual(@as(usize, 2), m.active_macros.items.len);
    _ = m.onMacroTimerExpiredEvents(t0 + 32 * ns_per_ms);

    // Timer expiry: waiter runs tap "A" then parks at pause_for_release
    // (still active, waiting); spam_b restarts and taps "B" (still active,
    // not waiting). Both timed tap tokens are owned by their active macros.
    const both_ev = m.onMacroTimerExpiredEvents(t0 + 60 * ns_per_ms);
    try testing.expect(both_ev.gamepad != null);
    try testing.expectEqual(a_bit | b_bit, both_ev.gamepad.?.buttons & (a_bit | b_bit));
    try testing.expectEqual(@as(usize, 2), m.active_macros.items.len);

    // LB released -> hold layer DEACTIVATES, cancelling both macros. waiter's
    // drain yields on the post-pause delay (waiting cancel path); spam_b takes
    // the plain cancel path. Both owned tap tokens must be cancelled immediately.
    const ev = try m.apply(.{ .buttons = 0 }, 4, t0 + 61 * ns_per_ms);
    try testing.expectEqual(@as(u64, 0), ev.gamepad.buttons & (a_bit | b_bit));
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
    const stale = m.onMacroTimerExpiredEvents(t0 + 90 * ns_per_ms);
    try testing.expect(stale.gamepad == null);
}

test "macro timed gamepad tap survives multi-interface dt_ms=0 burst and releases on idle timer" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "boost"
        \\steps = [
        \\  { tap = "LT" },
        \\]
        \\
        \\[remap]
        \\M1 = "macro:boost"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const m1_mask = btnMask(.M1);
    const lt_bit = btnMask(.LT);
    const a_bit = btnMask(.A);
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    // Trigger on IF1.
    const ev0 = try m.apply(.{ .buttons = m1_mask, .buttons_mask = m1_mask }, 2, t0);
    try testing.expectEqual(lt_bit, ev0.gamepad.buttons & lt_bit);
    try testing.expectEqual(@as(u8, 255), ev0.gamepad.lt);

    // Same-wakeup IF0 standard report (dt_ms = 0) and interleaved reports up to +25 ms must keep LT asserted.
    const ev_same = try m.apply(.{ .buttons = 0, .buttons_mask = a_bit }, 0, t0);
    try testing.expectEqual(lt_bit, ev_same.gamepad.buttons & lt_bit);
    try testing.expectEqual(@as(u8, 255), ev_same.gamepad.lt);

    const ev_mid = try m.apply(.{ .buttons = 0, .buttons_mask = a_bit }, 2, t0 + 20 * ns_per_ms);
    try testing.expectEqual(lt_bit, ev_mid.gamepad.buttons & lt_bit);
    try testing.expectEqual(@as(u8, 255), ev_mid.gamepad.lt);

    // Idle release on timer expiry at +30 ms emits clean release without any further input report.
    const expired = m.onMacroTimerExpiredEvents(t0 + 30 * ns_per_ms);
    try testing.expect(expired.gamepad != null);
    try testing.expectEqual(@as(u64, 0), expired.gamepad.?.buttons & lt_bit);
    try testing.expectEqual(@as(u8, 0), expired.gamepad.?.lt);
}

test "macro timer-origin delayed tap and up emit gamepad frames while idle" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "combo"
        \\steps = [
        \\  { down = "Home" },
        \\  { delay = 50 },
        \\  { tap = "A" },
        \\  { delay = 50 },
        \\  { up = "Home" },
        \\]
        \\
        \\[remap]
        \\C = "macro:combo"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const c_mask = btnMask(.C);
    const home_bit = btnMask(.Home);
    const a_bit = btnMask(.A);
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    // Initial press starts macro; afterwards zero physical reports arrive (event-driven idle device).
    const ev0 = try m.apply(.{ .buttons = c_mask }, 16, t0);
    try testing.expectEqual(home_bit, ev0.gamepad.buttons & home_bit);
    try testing.expectEqual(@as(u64, 0), ev0.gamepad.buttons & a_bit);

    // +50 ms: timer fires tap "A" and emits gamepad frame immediately.
    const ev_tap = m.onMacroTimerExpiredEvents(t0 + 50 * ns_per_ms);
    try testing.expect(ev_tap.gamepad != null);
    try testing.expectEqual(home_bit | a_bit, ev_tap.gamepad.?.buttons & (home_bit | a_bit));

    // +80 ms (+30 ms after tap): timer releases A while keeping Home held.
    const ev_rel_a = m.onMacroTimerExpiredEvents(t0 + 80 * ns_per_ms);
    try testing.expect(ev_rel_a.gamepad != null);
    try testing.expectEqual(home_bit, ev_rel_a.gamepad.?.buttons & home_bit);
    try testing.expectEqual(@as(u64, 0), ev_rel_a.gamepad.?.buttons & a_bit);

    // +100 ms: timer releases Home and completes macro immediately.
    const ev_rel_home = m.onMacroTimerExpiredEvents(t0 + 100 * ns_per_ms);
    try testing.expect(ev_rel_home.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev_rel_home.gamepad.?.buttons & (home_bit | a_bit));
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
}

test "macro staggered gamepad taps overlap independently without clobbering" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "stagger"
        \\steps = [
        \\  { tap = "A" },
        \\  { delay = 10 },
        \\  { tap = "B" },
        \\]
        \\
        \\[remap]
        \\M1 = "macro:stagger"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const m1_mask = btnMask(.M1);
    const a_bit = btnMask(.A);
    const b_bit = btnMask(.B);
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    // t0: A pressed (holds 0..30 ms).
    const ev0 = try m.apply(.{ .buttons = m1_mask }, 2, t0);
    try testing.expectEqual(a_bit, ev0.gamepad.buttons & (a_bit | b_bit));

    // t0 + 10 ms: B pressed (holds 10..40 ms); A must remain held!
    const ev10 = m.onMacroTimerExpiredEvents(t0 + 10 * ns_per_ms);
    try testing.expect(ev10.gamepad != null);
    try testing.expectEqual(a_bit | b_bit, ev10.gamepad.?.buttons & (a_bit | b_bit));

    // t0 + 30 ms: A releases while B remains held.
    const ev30 = m.onMacroTimerExpiredEvents(t0 + 30 * ns_per_ms);
    try testing.expect(ev30.gamepad != null);
    try testing.expectEqual(b_bit, ev30.gamepad.?.buttons & (a_bit | b_bit));

    // t0 + 40 ms: B releases.
    const ev40 = m.onMacroTimerExpiredEvents(t0 + 40 * ns_per_ms);
    try testing.expect(ev40.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev40.gamepad.?.buttons & (a_bit | b_bit));
}

test "macro fast repeat_delay_ms <= 30 ms produces distinct press-release-press cycles" {
    const allocator = testing.allocator;
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const c_mask = btnMask(.C);
    const a_bit = btnMask(.A);

    for ([_]struct { repeat_ms: u32, half_ms: i128 }{
        .{ .repeat_ms = 20, .half_ms = 10 },
        .{ .repeat_ms = 30, .half_ms = 15 },
    }) |case| {
        const toml = try std.fmt.allocPrint(allocator,
            \\[[macro]]
            \\name = "turbo"
            \\repeat_delay_ms = {d}
            \\steps = [
            \\  {{ tap = "A" }},
            \\]
            \\
            \\[remap]
            \\C = "macro:turbo"
        , .{case.repeat_ms});
        defer allocator.free(toml);

        var ctx = try makeMapper(toml, allocator);
        defer ctx.deinit();
        var m = &ctx.mapper;
        const t0: i128 = 1_000_000_000;

        // First press at t0.
        const ev0 = try m.apply(.{ .buttons = c_mask }, 2, t0);
        try testing.expectEqual(a_bit, ev0.gamepad.buttons & a_bit);

        // Release expires cleanly at half_ms before the next restart.
        const rel1 = m.onMacroTimerExpiredEvents(t0 + case.half_ms * ns_per_ms);
        try testing.expect(rel1.gamepad != null);
        try testing.expectEqual(@as(u64, 0), rel1.gamepad.?.buttons & a_bit);

        // Restart fires at repeat_ms: distinct rising edge 0 -> 1.
        const press2 = m.onMacroTimerExpiredEvents(t0 + @as(i128, case.repeat_ms) * ns_per_ms);
        try testing.expect(press2.gamepad != null);
        try testing.expectEqual(a_bit, press2.gamepad.?.buttons & a_bit);

        // Second release expires cleanly at repeat_ms + half_ms.
        const rel2 = m.onMacroTimerExpiredEvents(t0 + (@as(i128, case.repeat_ms) + case.half_ms) * ns_per_ms);
        try testing.expect(rel2.gamepad != null);
        try testing.expectEqual(@as(u64, 0), rel2.gamepad.?.buttons & a_bit);
    }
}

test "macro same-button delay=30 and 30ms multi-step repeat cycle keep distinct release edges" {
    const allocator = testing.allocator;
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const m1_mask = btnMask(.M1);
    const a_bit = btnMask(.A);
    const b_bit = btnMask(.B);
    const t0: i128 = 1_000_000_000;

    // Case 1: two taps of A separated by exactly 30 ms (e.g. macro_step_delay = 30).
    {
        var ctx = try makeMapper(
            \\[[macro]]
            \\name = "double_a"
            \\steps = [
            \\  { tap = "A" },
            \\  { delay = 30 },
            \\  { tap = "A" },
            \\]
            \\
            \\[remap]
            \\M1 = "macro:double_a"
        , allocator);
        defer ctx.deinit();
        var m = &ctx.mapper;

        const ev0 = try m.apply(.{ .buttons = m1_mask }, 2, t0);
        try testing.expectEqual(a_bit, ev0.gamepad.buttons & a_bit);

        // First A releases at +15 ms (before the second A at +30 ms).
        const rel1 = m.onMacroTimerExpiredEvents(t0 + 15 * ns_per_ms);
        try testing.expect(rel1.gamepad != null);
        try testing.expectEqual(@as(u64, 0), rel1.gamepad.?.buttons & a_bit);

        // Second A presses at +30 ms and finishes cleanly after 30 ms (+60 ms).
        const press2 = m.onMacroTimerExpiredEvents(t0 + 30 * ns_per_ms);
        try testing.expect(press2.gamepad != null);
        try testing.expectEqual(a_bit, press2.gamepad.?.buttons & a_bit);

        const rel2 = m.onMacroTimerExpiredEvents(t0 + 60 * ns_per_ms);
        try testing.expect(rel2.gamepad != null);
        try testing.expectEqual(@as(u64, 0), rel2.gamepad.?.buttons & a_bit);
    }

    // Case 2: multi-step repeat loop [tap A, delay 10, tap B] with repeat_delay_ms = 20 (30 ms cycle).
    {
        var ctx = try makeMapper(
            \\[[macro]]
            \\name = "ab_loop"
            \\repeat_delay_ms = 20
            \\steps = [
            \\  { tap = "A" },
            \\  { delay = 10 },
            \\  { tap = "B" },
            \\]
            \\
            \\[remap]
            \\M1 = "macro:ab_loop"
        , allocator);
        defer ctx.deinit();
        var m = &ctx.mapper;

        const ev0 = try m.apply(.{ .buttons = m1_mask }, 2, t0);
        try testing.expectEqual(a_bit, ev0.gamepad.buttons & (a_bit | b_bit));

        // +10 ms: B starts while A is still held (A releases at +15 ms).
        const ev10 = m.onMacroTimerExpiredEvents(t0 + 10 * ns_per_ms);
        try testing.expect(ev10.gamepad != null);
        try testing.expectEqual(a_bit | b_bit, ev10.gamepad.?.buttons & (a_bit | b_bit));

        // +15 ms: A releases cleanly before next A at +30 ms.
        const ev15 = m.onMacroTimerExpiredEvents(t0 + 15 * ns_per_ms);
        try testing.expect(ev15.gamepad != null);
        try testing.expectEqual(b_bit, ev15.gamepad.?.buttons & (a_bit | b_bit));

        // +25 ms: B releases cleanly before next B at +40 ms.
        const ev25 = m.onMacroTimerExpiredEvents(t0 + 25 * ns_per_ms);
        try testing.expect(ev25.gamepad != null);
        try testing.expectEqual(@as(u64, 0), ev25.gamepad.?.buttons & (a_bit | b_bit));

        // +30 ms: A restarts on a clean 0 -> 1 edge.
        const ev30 = m.onMacroTimerExpiredEvents(t0 + 30 * ns_per_ms);
        try testing.expect(ev30.gamepad != null);
        try testing.expectEqual(a_bit, ev30.gamepad.?.buttons & (a_bit | b_bit));
    }
}

test "macro timer-origin delayed down LT emits analog floor while idle" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "delayed_lt"
        \\steps = [
        \\  { delay = 40 },
        \\  { down = "LT" },
        \\  { delay = 40 },
        \\  { up = "LT" },
        \\]
        \\
        \\[remap]
        \\C = "macro:delayed_lt"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const c_mask = btnMask(.C);
    const lt_bit = btnMask(.LT);
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    const ev0 = try m.apply(.{ .buttons = c_mask }, 16, t0);
    try testing.expectEqual(@as(u64, 0), ev0.gamepad.buttons & lt_bit);
    try testing.expectEqual(@as(u8, 0), ev0.gamepad.lt);

    const ev_down = m.onMacroTimerExpiredEvents(t0 + 40 * ns_per_ms);
    try testing.expect(ev_down.gamepad != null);
    try testing.expectEqual(lt_bit, ev_down.gamepad.?.buttons & lt_bit);
    try testing.expectEqual(@as(u8, 255), ev_down.gamepad.?.lt);

    const ev_up = m.onMacroTimerExpiredEvents(t0 + 80 * ns_per_ms);
    try testing.expect(ev_up.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev_up.gamepad.?.buttons & lt_bit);
    try testing.expectEqual(@as(u8, 0), ev_up.gamepad.?.lt);
}

test "macro pause_for_release drain completing on hold-layer deactivation emits post_tap LT and detaches pre-pause tap" {
    const allocator = testing.allocator;
    var ctx = try makeMapper(
        \\[[macro]]
        \\name = "release_tap"
        \\steps = [
        \\  { tap = "A" },
        \\  "pause_for_release",
        \\  { tap = "LT" },
        \\]
        \\
        \\[[layer]]
        \\name = "combo"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold_timeout = 50
        \\
        \\[layer.remap]
        \\X = "macro:release_tap"
    , allocator);
    defer ctx.deinit();
    var m = &ctx.mapper;

    const lb_mask = btnMask(.LB);
    const x_mask = btnMask(.X);
    const a_bit = btnMask(.A);
    const lt_bit = btnMask(.LT);
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const t0: i128 = 1_000_000_000;

    // Activate hold layer.
    _ = try m.apply(.{ .buttons = lb_mask }, 16, t0);
    _ = m.layer.onTimerExpired();
    _ = try m.apply(.{ .buttons = lb_mask }, 4, t0 + ns_per_ms);

    // Spawn macro while holding X: tap A starts, then parks at pause_for_release.
    const ev_start = try m.apply(.{ .buttons = lb_mask | x_mask }, 4, t0 + 10 * ns_per_ms);
    try testing.expectEqual(a_bit, ev_start.gamepad.buttons & a_bit);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    // Deactivate hold layer at +15 ms: waiting_for_release drains, executes tap LT,
    // completes cleanly (done = true), detaches A, and emits both A and LT (+ lt=255).
    const ev_deact = try m.apply(.{ .buttons = x_mask }, 4, t0 + 15 * ns_per_ms);
    try testing.expectEqual(a_bit | lt_bit, ev_deact.gamepad.buttons & (a_bit | lt_bit));
    try testing.expectEqual(@as(u8, 255), ev_deact.gamepad.lt);
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);

    // +40 ms (30 ms after A): A releases while LT stays held.
    const ev_rel_a = m.onMacroTimerExpiredEvents(t0 + 40 * ns_per_ms);
    try testing.expect(ev_rel_a.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev_rel_a.gamepad.?.buttons & a_bit);
    try testing.expectEqual(lt_bit, ev_rel_a.gamepad.?.buttons & lt_bit);
    try testing.expectEqual(@as(u8, 255), ev_rel_a.gamepad.?.lt);

    // +45 ms (30 ms after LT): LT and analog floor release cleanly.
    const ev_rel_lt = m.onMacroTimerExpiredEvents(t0 + 45 * ns_per_ms);
    try testing.expect(ev_rel_lt.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev_rel_lt.gamepad.?.buttons & (a_bit | lt_bit));
    try testing.expectEqual(@as(u8, 0), ev_rel_lt.gamepad.?.lt);
}
