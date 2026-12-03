// Wire fixtures derived from SDL's HandleStatePacketV1, independent of the TOML layout.
const std = @import("std");
const testing = std.testing;
const device = @import("../config/device.zig");
const Interpreter = @import("../core/interpreter.zig").Interpreter;
const state = @import("../core/state.zig");

const config_path = "devices/flydigi/vader3-pro-dinput.toml";

fn button(id: state.ButtonId) u64 {
    return @as(u64, 1) << @intFromEnum(id);
}

fn packet() [32]u8 {
    var raw = [_]u8{0} ** 32;
    raw[0] = 0x04;
    raw[1] = 0xfe;
    raw[17] = 0x7f;
    raw[19] = 0x7f;
    raw[21] = 0x7f;
    raw[22] = 0x7f;
    return raw;
}

fn decode(raw: *const [32]u8) !state.GamepadStateDelta {
    const parsed = try device.parseFile(testing.allocator, config_path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    return (try interp.processReport(2, raw)) orelse error.NoMatch;
}

test "Vader 3 Pro: C/Z/M1-M4 come from byte 7 bits 0-5" {
    var raw = packet();
    raw[7] = 0x01;
    try testing.expectEqual(@as(?u64, button(.C)), (try decode(&raw)).buttons);
    raw[7] = 0x02;
    try testing.expectEqual(@as(?u64, button(.Z)), (try decode(&raw)).buttons);
    raw[7] = 0x04;
    try testing.expectEqual(@as(?u64, button(.M1)), (try decode(&raw)).buttons);
    raw[7] = 0x20;
    try testing.expectEqual(@as(?u64, button(.M4)), (try decode(&raw)).buttons);
}

test "Vader 3 Pro: face buttons, sticks and triggers" {
    var raw = packet();
    raw[9] = 0x10;
    raw[10] = 0x01;
    raw[17] = 0xff;
    raw[23] = 200;
    const d = try decode(&raw);
    try testing.expectEqual(@as(?u64, button(.A) | button(.Y)), d.buttons);
    try testing.expectEqual(@as(?i16, 32767), d.ax);
    try testing.expectEqual(@as(?u8, 200), d.lt);
}
