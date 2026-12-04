const std = @import("std");
const testing = std.testing;
const device = @import("../config/device.zig");
const Interpreter = @import("../core/interpreter.zig").Interpreter;
const state = @import("../core/state.zig");

const path = "devices/handheld-legend/sinput.toml";

const ids = [_]struct { vid: i64, pid: i64 }{
    .{ .vid = 0x2e8a, .pid = 0x10c6 },
    .{ .vid = 0x2e8a, .pid = 0x10df },
    .{ .vid = 0x2e8a, .pid = 0x10dd },
    .{ .vid = 0x2e8a, .pid = 0x10e0 },
    .{ .vid = 0x2e8a, .pid = 0x10e5 },
    .{ .vid = 0x38d2, .pid = 0x1014 },
};

fn btn(id: state.ButtonId) u64 {
    return @as(u64, 1) << @intFromEnum(id);
}

// sinput_reportinput_s from SINPUT-LIB-HID: ID at 0, buttons 3..6, axes from 7, triggers rest at -32768.
fn neutral() [64]u8 {
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x01;
    std.mem.writeInt(i16, raw[15..17], -32768, .little);
    std.mem.writeInt(i16, raw[17..19], -32768, .little);
    return raw;
}

test "SInput: identities and report match" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    try testing.expectEqual(ids.len, device.identityCount(&parsed.value));
    for (ids, 0..) |id, i| {
        const cfg = device.identityAt(&parsed.value, i);
        try testing.expectEqual(id.vid, cfg.device.vid);
        try testing.expectEqual(id.pid, cfg.device.pid);
    }
    const interp = Interpreter.init(&parsed.value);
    var raw = neutral();
    try testing.expect((try interp.processReport(0, &raw)) != null);
    raw[0] = 0x02;
    try testing.expect((try interp.processReport(0, &raw)) == null);
    raw = neutral();
    try testing.expect((try interp.processReport(0, raw[0..63])) == null);
}

// Wire bit numbers in the button bytes (report bytes 3..6, LSB first), from the
// sinput_reportinput_s bitfields in SINPUT-LIB-HID sinput_lib_protocol.c. SDL's
// SINPUT_BUTTON_IDX_* d-pad indexes (4..7) match. Face buttons follow the firmware
// struct: South=A, East=B, West=X, North=Y.
const firmware_bits = [_]struct { bit: u8, id: state.ButtonId }{
    .{ .bit = 0, .id = .A },
    .{ .bit = 1, .id = .B },
    .{ .bit = 2, .id = .X },
    .{ .bit = 3, .id = .Y },
    .{ .bit = 4, .id = .DPadUp },
    .{ .bit = 5, .id = .DPadDown },
    .{ .bit = 6, .id = .DPadLeft },
    .{ .bit = 7, .id = .DPadRight },
    .{ .bit = 8, .id = .LS },
    .{ .bit = 9, .id = .RS },
    .{ .bit = 10, .id = .LB },
    .{ .bit = 11, .id = .RB },
    .{ .bit = 12, .id = .LT },
    .{ .bit = 13, .id = .RT },
    .{ .bit = 14, .id = .Paddle1 },
    .{ .bit = 15, .id = .Paddle2 },
    .{ .bit = 16, .id = .Start },
    .{ .bit = 17, .id = .Select },
    .{ .bit = 18, .id = .Home },
    .{ .bit = 19, .id = .Capture },
    .{ .bit = 20, .id = .Paddle3 },
    .{ .bit = 21, .id = .Paddle4 },
    .{ .bit = 22, .id = .TouchPad },
};

test "SInput: firmware button bits decode to ButtonId" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    for (firmware_bits) |e| {
        var raw = neutral();
        raw[3 + e.bit / 8] |= @as(u8, 1) << @intCast(e.bit % 8);
        const d = (try interp.processReport(0, &raw)).?;
        try testing.expectEqual(@as(?u64, btn(e.id)), d.buttons);
    }
}

test "SInput: buttons, sticks and triggers" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = neutral();
    const rest = (try interp.processReport(0, &raw)).?;
    try testing.expectEqual(@as(?u64, 0), rest.buttons);
    try testing.expectEqual(@as(?u8, 0), rest.lt);
    try testing.expectEqual(@as(?u8, 0), rest.rt);

    raw = neutral();
    std.mem.writeInt(i16, raw[7..9], -32768, .little);
    std.mem.writeInt(i16, raw[9..11], 32767, .little);
    std.mem.writeInt(i16, raw[11..13], 1234, .little);
    std.mem.writeInt(i16, raw[13..15], -4321, .little);
    std.mem.writeInt(i16, raw[15..17], 32767, .little);
    std.mem.writeInt(i16, raw[17..19], 0, .little);
    const d = (try interp.processReport(0, &raw)).?;
    try testing.expectEqual(@as(?i16, -32768), d.ax);
    try testing.expectEqual(@as(?i16, 32767), d.ay);
    try testing.expectEqual(@as(?i16, 1234), d.rx);
    try testing.expectEqual(@as(?i16, -4321), d.ry);
    try testing.expectEqual(@as(?u8, 255), d.lt);
    try testing.expectEqual(@as(?u8, 128), d.rt);
}

test "SInput: IMU fields" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = neutral();
    inline for (.{ 23, 25, 27, 29, 31, 33 }, .{ 1, 2, 3, -4, -5, -6 }) |off, v| {
        std.mem.writeInt(i16, raw[off..][0..2], v, .little);
    }
    const d = (try interp.processReport(0, &raw)).?;
    try testing.expectEqual(@as(?i16, 1), d.accel_x);
    try testing.expectEqual(@as(?i16, 2), d.accel_y);
    try testing.expectEqual(@as(?i16, 3), d.accel_z);
    try testing.expectEqual(@as(?i16, -4), d.gyro_x);
    try testing.expectEqual(@as(?i16, -5), d.gyro_y);
    try testing.expectEqual(@as(?i16, -6), d.gyro_z);
}
