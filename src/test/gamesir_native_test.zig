const std = @import("std");
const testing = std.testing;
const device = @import("../config/device.zig");
const Interpreter = @import("../core/interpreter.zig").Interpreter;
const state = @import("../core/state.zig");

const g7_path = "devices/gamesir/g7-pro-8k-native.toml";
const tarantula_path = "devices/gamesir/tarantula-pro-8k-non-pc.toml";
const iface = 0;

fn btn(id: state.ButtonId) u64 {
    return @as(u64, 1) << @intFromEnum(id);
}

// Reference hat decode from SDL's HandleStatePacket: 1-based, anything else centred.
fn sdlHat(v: u8) u64 {
    return switch (v) {
        1 => btn(.DPadUp),
        2 => btn(.DPadUp) | btn(.DPadRight),
        3 => btn(.DPadRight),
        4 => btn(.DPadRight) | btn(.DPadDown),
        5 => btn(.DPadDown),
        6 => btn(.DPadDown) | btn(.DPadLeft),
        7 => btn(.DPadLeft),
        8 => btn(.DPadLeft) | btn(.DPadUp),
        else => 0,
    };
}

fn neutralPacket() [37]u8 {
    var raw = [_]u8{0} ** 37;
    raw[0] = 0x43;
    raw[1] = 0xa1;
    raw[2] = 0xc8;
    return raw;
}

fn putBe(raw: []u8, offset: usize, v: i16) void {
    const u: u16 = @bitCast(v);
    raw[offset] = @intCast(u >> 8);
    raw[offset + 1] = @intCast(u & 0xff);
}

const paths = [_][]const u8{ g7_path, tarantula_path };

test "GameSir native: mode switch write and identity" {
    const pids = [_]i64{ 0x10b8, 0x103c };
    for (paths, pids) |path, pid| {
        const parsed = try device.parseFile(testing.allocator, path);
        defer parsed.deinit();
        const init = parsed.value.device.init.?;
        try testing.expectEqual(@as(usize, 1), init.commands.?.len);
        try testing.expectEqualStrings("a20100", init.commands.?[0]);
        try testing.expectEqual(@as(?i64, 37), init.report_size);
        try testing.expect(init.response_prefix == null);
        try testing.expect(init.keepalive == null);
        try testing.expectEqual(@as(?i64, iface), init.interface);
        try testing.expectEqual(pid, parsed.value.device.pid);
    }
}

test "GameSir native: only 43 a1 c8 reports on interface 0 match" {
    for (paths) |path| {
        const parsed = try device.parseFile(testing.allocator, path);
        defer parsed.deinit();
        const interp = Interpreter.init(&parsed.value);
        var raw = neutralPacket();
        try testing.expect((try interp.processReport(iface, &raw)) != null);
        raw[0] = 0x01;
        try testing.expect((try interp.processReport(iface, &raw)) == null);
        raw = neutralPacket();
        raw[1] = 0xa2;
        try testing.expect((try interp.processReport(iface, &raw)) == null);
        raw = neutralPacket();
        raw[2] = 0x00;
        try testing.expect((try interp.processReport(iface, &raw)) == null);
        raw = neutralPacket();
        try testing.expect((try interp.processReport(1, &raw)) == null);
        try testing.expect((try interp.processReport(iface, raw[0..36])) == null);
    }
}

test "GameSir native: 1-based hat matches the SDL decode for every nibble" {
    for (paths) |path| {
        const parsed = try device.parseFile(testing.allocator, path);
        defer parsed.deinit();
        const interp = Interpreter.init(&parsed.value);
        var hat: u8 = 0;
        while (hat <= 15) : (hat += 1) {
            var raw = neutralPacket();
            raw[5] = hat;
            try testing.expectEqual(@as(?u64, sdlHat(hat)), (try interp.processReport(iface, &raw)).?.buttons);
            // The high nibble of byte 5 (M, Mute, L4, R4) never leaks into the hat.
            raw[5] = hat | 0x30;
            try testing.expectEqual(@as(?u64, sdlHat(hat)), (try interp.processReport(iface, &raw)).?.buttons);
        }
    }
}

test "GameSir native: face, system and back buttons" {
    const common_ids = [_]state.ButtonId{ .A, .B, .X, .Y, .LB, .RB, .Select, .Start, .Home, .LS, .RS, .Capture, .M1, .M2, .M3, .M4 };
    const common_pos = [_][2]u8{ .{ 3, 0x01 }, .{ 3, 0x02 }, .{ 3, 0x08 }, .{ 3, 0x10 }, .{ 3, 0x40 }, .{ 3, 0x80 }, .{ 4, 0x04 }, .{ 4, 0x08 }, .{ 4, 0x10 }, .{ 4, 0x20 }, .{ 4, 0x40 }, .{ 4, 0x80 }, .{ 5, 0x40 }, .{ 5, 0x80 }, .{ 6, 0x01 }, .{ 6, 0x02 } };
    const extra_ids = [_]state.ButtonId{ .Paddle1, .Paddle2, .Paddle3, .Paddle4, .LM };
    const extra_pos = [_][2]u8{ .{ 6, 0x04 }, .{ 6, 0x08 }, .{ 6, 0x10 }, .{ 6, 0x20 }, .{ 6, 0x40 } };

    for (paths, 0..) |path, n| {
        const parsed = try device.parseFile(testing.allocator, path);
        defer parsed.deinit();
        const interp = Interpreter.init(&parsed.value);
        var raw = neutralPacket();
        try testing.expectEqual(@as(?u64, 0), (try interp.processReport(iface, &raw)).?.buttons);

        for (common_ids, common_pos) |id, pos| {
            raw = neutralPacket();
            raw[pos[0]] |= pos[1];
            try testing.expectEqual(@as(?u64, btn(id)), (try interp.processReport(iface, &raw)).?.buttons);
        }
        for (extra_ids, extra_pos) |id, pos| {
            raw = neutralPacket();
            raw[pos[0]] |= pos[1];
            const expected: u64 = if (n == 1) btn(id) else 0;
            try testing.expectEqual(@as(?u64, expected), (try interp.processReport(iface, &raw)).?.buttons);
        }

        // Digital L2/R2, C, Z, M, Mute and R8 are unmapped.
        const ignored = [_][2]u8{ .{ 3, 0x04 }, .{ 3, 0x20 }, .{ 4, 0x01 }, .{ 4, 0x02 }, .{ 5, 0x10 }, .{ 5, 0x20 }, .{ 6, 0x80 } };
        for (ignored) |pos| {
            raw = neutralPacket();
            raw[pos[0]] |= pos[1];
            try testing.expectEqual(@as(?u64, 0), (try interp.processReport(iface, &raw)).?.buttons);
        }
    }
}

test "GameSir native: sticks, triggers and IMU" {
    for (paths) |path| {
        const parsed = try device.parseFile(testing.allocator, path);
        defer parsed.deinit();
        const interp = Interpreter.init(&parsed.value);

        var raw = neutralPacket();
        const rest = (try interp.processReport(iface, &raw)).?;
        try testing.expectEqual(@as(?i16, 0), rest.ax);
        try testing.expectEqual(@as(?i16, 0), rest.ay);

        // Native Y is positive up, so full up reads as the evdev minimum.
        putBe(&raw, 7, 1000);
        putBe(&raw, 9, 32767);
        putBe(&raw, 11, -32768);
        putBe(&raw, 13, -32768);
        raw[15] = 23;
        raw[16] = 231;
        const sticks = (try interp.processReport(iface, &raw)).?;
        try testing.expectEqual(@as(?i16, 1000), sticks.ax);
        try testing.expectEqual(@as(?i16, -32767), sticks.ay);
        try testing.expectEqual(@as(?i16, -32768), sticks.rx);
        try testing.expectEqual(@as(?i16, 32767), sticks.ry);
        try testing.expectEqual(@as(?u8, 23), sticks.lt);
        try testing.expectEqual(@as(?u8, 231), sticks.rt);

        raw = neutralPacket();
        putBe(&raw, 17, 101);
        putBe(&raw, 19, -202);
        putBe(&raw, 21, 303);
        putBe(&raw, 23, -404);
        putBe(&raw, 25, 505);
        putBe(&raw, 27, -606);
        const imu = (try interp.processReport(iface, &raw)).?;
        try testing.expectEqual(@as(?i16, 101), imu.accel_x);
        try testing.expectEqual(@as(?i16, -202), imu.accel_y);
        try testing.expectEqual(@as(?i16, 303), imu.accel_z);
        try testing.expectEqual(@as(?i16, -404), imu.gyro_x);
        try testing.expectEqual(@as(?i16, 505), imu.gyro_y);
        try testing.expectEqual(@as(?i16, -606), imu.gyro_z);
    }
}
