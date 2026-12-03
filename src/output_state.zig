const std = @import("std");
const DeviceIO = @import("io/device_io.zig").DeviceIO;
const device_cfg = @import("config/device.zig");
const DeviceConfig = device_cfg.DeviceConfig;
const mapping = @import("config/mapping.zig");
const MappingConfig = mapping.MappingConfig;
const LayerConfig = mapping.LayerConfig;
const LedConfig = mapping.LedConfig;
const AdaptiveTriggerConfig = mapping.AdaptiveTriggerConfig;
const AdaptiveTriggerParamConfig = mapping.AdaptiveTriggerParamConfig;
const command = @import("core/command.zig");
const Param = command.Param;
const fillTemplate = command.fillTemplate;

fn i64ToParamValue(v: ?i64) u16 {
    const raw = v orelse 0;
    const clamped: u8 = @intCast(std.math.clamp(raw, 0, 255));
    return @as(u16, clamped) << 8;
}

const empty_at_params = AdaptiveTriggerParamConfig{};

pub fn buildAdaptiveTriggerParams(buf: *[12]Param, at: *const AdaptiveTriggerConfig) []const Param {
    const r = at.right orelse empty_at_params;
    const l = at.left orelse empty_at_params;
    buf[0] = .{ .name = "r_position", .value = i64ToParamValue(r.position) };
    buf[1] = .{ .name = "r_strength", .value = i64ToParamValue(r.strength) };
    buf[2] = .{ .name = "r_start", .value = i64ToParamValue(r.start) };
    buf[3] = .{ .name = "r_end", .value = i64ToParamValue(r.end) };
    buf[4] = .{ .name = "r_amplitude", .value = i64ToParamValue(r.amplitude) };
    buf[5] = .{ .name = "r_frequency", .value = i64ToParamValue(r.frequency) };
    buf[6] = .{ .name = "l_position", .value = i64ToParamValue(l.position) };
    buf[7] = .{ .name = "l_strength", .value = i64ToParamValue(l.strength) };
    buf[8] = .{ .name = "l_start", .value = i64ToParamValue(l.start) };
    buf[9] = .{ .name = "l_end", .value = i64ToParamValue(l.end) };
    buf[10] = .{ .name = "l_amplitude", .value = i64ToParamValue(l.amplitude) };
    buf[11] = .{ .name = "l_frequency", .value = i64ToParamValue(l.frequency) };
    return buf[0..12];
}

fn sendCommand(
    devices: []DeviceIO,
    alloc: std.mem.Allocator,
    dcfg: *const DeviceConfig,
    cmd_name: []const u8,
    params: []const Param,
) void {
    const cmds = dcfg.commands orelse return;
    const cmd = cmds.map.get(cmd_name) orelse return;
    const bytes = fillTemplate(alloc, cmd.template, params) catch return;
    defer alloc.free(bytes);
    if (cmd.checksum) |*cs| command.applyChecksum(bytes, cs);
    const idx = device_cfg.deviceIndexForInterface(dcfg, cmd.interface) orelse return;
    if (idx < devices.len) devices[idx].write(bytes) catch {};
}

pub fn applyAdaptiveTrigger(
    devices: []DeviceIO,
    alloc: std.mem.Allocator,
    dcfg: *const DeviceConfig,
    at_cfg: *const AdaptiveTriggerConfig,
) void {
    var name_buf: [64]u8 = undefined;
    const prefix = at_cfg.command_prefix;
    if (prefix.len + at_cfg.mode.len > name_buf.len) return;
    @memcpy(name_buf[0..prefix.len], prefix);
    @memcpy(name_buf[prefix.len .. prefix.len + at_cfg.mode.len], at_cfg.mode);
    var params_buf: [12]Param = undefined;
    const params = buildAdaptiveTriggerParams(&params_buf, at_cfg);
    sendCommand(devices, alloc, dcfg, name_buf[0 .. prefix.len + at_cfg.mode.len], params);
}

pub fn supportsLed(dcfg: *const DeviceConfig) bool {
    const cmds = dcfg.commands orelse return false;
    return cmds.map.contains("led");
}

pub fn applyLed(
    devices: []DeviceIO,
    alloc: std.mem.Allocator,
    dcfg: *const DeviceConfig,
    led: *const LedConfig,
) void {
    const rgb = mapping.ledRgb(led);
    const params = [_]Param{
        .{ .name = "r", .value = @as(u16, rgb.r) << 8 },
        .{ .name = "g", .value = @as(u16, rgb.g) << 8 },
        .{ .name = "b", .value = @as(u16, rgb.b) << 8 },
    };
    sendCommand(devices, alloc, dcfg, "led", &params);
}

pub fn warnIfLedUnsupported(dcfg: *const DeviceConfig, mcfg: *const MappingConfig) void {
    if (mapping.hasAnyLed(mcfg) and !supportsLed(dcfg)) {
        std.log.warn("device \"{s}\": mapping sets [led] but the device config has no [commands.led]; LED settings are ignored", .{dcfg.device.name});
    }
}

/// What per-layer output state has been sent to the device so far; lets a
/// layer exit restore the base value, or switch adaptive triggers off when
/// only a layer had configured them.
pub const Applied = struct {
    adaptive_trigger: bool = false,
};

/// Send the effective per-layer output state: the active layer's value when
/// it declares one, else the base mapping's. Called on startup, mapping
/// switch, reconnect and every layer enter/exit.
pub fn syncLayerOutput(
    devices: []DeviceIO,
    alloc: std.mem.Allocator,
    dcfg: *const DeviceConfig,
    mcfg: *const MappingConfig,
    active: ?*const LayerConfig,
    applied: *Applied,
) void {
    const led = if (active) |l| (l.led orelse mcfg.led) else mcfg.led;
    if (led) |*cfg| applyLed(devices, alloc, dcfg, cfg);

    const at = if (active) |l| (l.adaptive_trigger orelse mcfg.adaptive_trigger) else mcfg.adaptive_trigger;
    if (at) |*cfg| {
        applyAdaptiveTrigger(devices, alloc, dcfg, cfg);
        applied.adaptive_trigger = true;
    } else if (applied.adaptive_trigger) {
        applyAdaptiveTrigger(devices, alloc, dcfg, &.{});
        applied.adaptive_trigger = false;
    }
}

// --- tests ---

const testing = std.testing;
const MockDeviceIO = @import("test/mock_device_io.zig").MockDeviceIO;

const test_device_toml =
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
    \\[commands.led]
    \\interface = 0
    \\template = "02 {r:u8} {g:u8} {b:u8}"
    \\[commands.adaptive_trigger_off]
    \\interface = 0
    \\template = "03 00"
    \\[commands.adaptive_trigger_feedback]
    \\interface = 0
    \\template = "03 01 {r_position:u8}"
;

const Rig = struct {
    dev: @import("config/device.zig").ParseResult,
    mock: MockDeviceIO,

    fn init(toml: []const u8) !Rig {
        return .{
            .dev = try device_cfg.parseString(testing.allocator, toml),
            .mock = try MockDeviceIO.init(testing.allocator, &.{}),
        };
    }
    fn deinit(self: *Rig) void {
        self.dev.deinit();
        self.mock.deinit();
    }
    fn sync(self: *Rig, mcfg: *const MappingConfig, active: ?*const LayerConfig, applied: *Applied) void {
        var devs = [_]DeviceIO{self.mock.deviceIO()};
        syncLayerOutput(&devs, testing.allocator, &self.dev.value, mcfg, active, applied);
    }
    fn log(self: *Rig) []const u8 {
        return self.mock.write_log.items;
    }
};

test "led: DualSense template gets scaled colour bytes" {
    const allocator = testing.allocator;
    const dev = try device_cfg.parseFile(allocator, "devices/sony/dualsense.toml");
    defer dev.deinit();
    var mock = try MockDeviceIO.init(allocator, &.{});
    defer mock.deinit();
    var devs = [_]DeviceIO{ mock.deviceIO(), mock.deviceIO(), mock.deviceIO(), mock.deviceIO() };
    applyLed(&devs, allocator, &dev.value, &.{ .color = "#ff8000", .brightness = 50 });
    const out = mock.write_log.items;
    try testing.expectEqual(@as(usize, 63), out.len);
    try testing.expectEqual(@as(u8, 0x02), out[0]);
    try testing.expectEqual(@as(u8, 0x04), out[2]);
    try testing.expectEqual(@as(u8, 128), out[45]);
    try testing.expectEqual(@as(u8, 64), out[46]);
    try testing.expectEqual(@as(u8, 0), out[47]);
}

test "output_state: led applies base then layer then restores base" {
    var rig = try Rig.init(test_device_toml);
    defer rig.deinit();
    const layer = LayerConfig{ .name = "aim", .trigger = "LT", .led = .{ .color = "#0000ff" } };
    const m = MappingConfig{ .led = .{ .color = "#ff0000" } };
    var applied = Applied{};
    rig.sync(&m, null, &applied);
    rig.sync(&m, &layer, &applied);
    rig.sync(&m, null, &applied);
    try testing.expectEqualSlices(u8, &.{ 2, 255, 0, 0, 2, 0, 0, 255, 2, 255, 0, 0 }, rig.log());
}

test "output_state: layer without led keeps base colour on enter" {
    var rig = try Rig.init(test_device_toml);
    defer rig.deinit();
    const layer = LayerConfig{ .name = "fn", .trigger = "LB" };
    const m = MappingConfig{ .led = .{ .color = "#010203" } };
    var applied = Applied{};
    rig.sync(&m, &layer, &applied);
    try testing.expectEqualSlices(u8, &.{ 2, 1, 2, 3 }, rig.log());
}

test "output_state: adaptive_trigger layer override applies and restores" {
    var rig = try Rig.init(test_device_toml);
    defer rig.deinit();
    const layer = LayerConfig{ .name = "aim", .trigger = "LT", .adaptive_trigger = .{
        .mode = "feedback",
        .right = .{ .position = 7 },
    } };
    const m = MappingConfig{};
    var applied = Applied{};
    rig.sync(&m, null, &applied); // nothing configured: no write
    try testing.expectEqual(@as(usize, 0), rig.log().len);
    rig.sync(&m, &layer, &applied);
    rig.sync(&m, null, &applied); // layer-only trigger switched off on exit
    try testing.expectEqualSlices(u8, &.{ 3, 1, 7, 3, 0 }, rig.log());
}

test "output_state: led and adaptive_trigger order within one sync" {
    var rig = try Rig.init(test_device_toml);
    defer rig.deinit();
    const m = MappingConfig{
        .led = .{ .color = "#ff0000" },
        .adaptive_trigger = .{ .mode = "feedback", .right = .{ .position = 9 } },
    };
    var applied = Applied{};
    rig.sync(&m, null, &applied);
    rig.sync(&m, null, &applied); // reconnect: same state resent
    try testing.expectEqualSlices(u8, &.{ 2, 255, 0, 0, 3, 1, 9, 2, 255, 0, 0, 3, 1, 9 }, rig.log());
}

test "output_state: led warning only when device lacks commands.led" {
    const allocator = testing.allocator;
    const no_led = try device_cfg.parseString(allocator,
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
    );
    defer no_led.deinit();
    var rig = try Rig.init(test_device_toml);
    defer rig.deinit();
    try testing.expect(!supportsLed(&no_led.value));
    try testing.expect(supportsLed(&rig.dev.value));
    const m = MappingConfig{ .led = .{ .color = "#ff0000" } };
    warnIfLedUnsupported(&no_led.value, &m);
    var devs = [_]DeviceIO{rig.mock.deviceIO()};
    var applied = Applied{};
    syncLayerOutput(&devs, allocator, &no_led.value, &m, null, &applied);
    try testing.expectEqual(@as(usize, 0), rig.log().len);
}
