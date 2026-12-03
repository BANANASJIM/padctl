const std = @import("std");
const testing = std.testing;
const device = @import("../config/device.zig");
const Interpreter = @import("../core/interpreter.zig").Interpreter;
const state = @import("../core/state.zig");

const path = "devices/gamesir/g7-pro-amazon-wired.toml";

fn btn(id: state.ButtonId) u64 {
    return @as(u64, 1) << @intFromEnum(id);
}

// Byte 9 deliberately carries post-remap A; the config reads the pre-remap group at 55..58.
fn neutralPacket() [64]u8 {
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x10;
    raw[1] = 0x91;
    raw[2] = 0x37;
    raw[3] = 0x3c;
    raw[4] = 0xe0;
    @memcpy(raw[5..9], &[_]u8{ 128, 128, 128, 128 });
    raw[9] = 0x20;
    raw[55] = 8;
    return raw;
}

test "G7 Pro: keepalive config" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const init = parsed.value.device.init.?;
    try testing.expectEqualStrings("0f000002f200", init.keepalive.?);
    try testing.expectEqual(@as(?i64, 450), init.keepalive_interval_ms);
    try testing.expectEqual(@as(i64, 2), init.keepalive_counter.?.offset);
    try testing.expectEqual(@as(i64, 1), init.keepalive_counter.?.min);
    try testing.expectEqual(@as(i64, 255), init.keepalive_counter.?.max);
    try testing.expectEqual(@as(i64, 3), init.keepalive_burst.?.count);
    try testing.expectEqual(@as(i64, 50), init.keepalive_burst.?.interval_ms);
}

test "G7 Pro: telemetry match needs header 0x10 and markers 0x3c 0xe0" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = neutralPacket();
    try testing.expect((try interp.processReport(0, &raw)) != null);
    raw[1] = 0x00; // bytes 1 and 2 are not part of the match
    raw[2] = 0xff;
    try testing.expect((try interp.processReport(0, &raw)) != null);

    inline for (.{ .{ 0, 0x11 }, .{ 3, 0x3d }, .{ 4, 0x05 } }) |c| {
        raw = neutralPacket();
        raw[c[0]] = c[1];
        try testing.expect((try interp.processReport(0, &raw)) == null);
    }
    raw = neutralPacket();
    try testing.expect((try interp.processReport(1, &raw)) == null);
    try testing.expect((try interp.processReport(0, raw[0..63])) == null);
}

test "G7 Pro: pre-remap buttons, m, extras, hat and axes" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = neutralPacket();
    const center = (try interp.processReport(0, &raw)).?;
    try testing.expectEqual(@as(?i16, 128), center.ax);
    try testing.expectEqual(@as(?u64, 0), center.buttons);

    const buttons = [_]state.ButtonId{ .X, .A, .B, .Y, .LB, .RB, .Select, .Start, .LS, .RS, .Home, .Capture, .M1, .M2, .Paddle1, .M3, .M4 };
    const positions = [_][2]u8{ .{ 55, 0x10 }, .{ 55, 0x20 }, .{ 55, 0x40 }, .{ 55, 0x80 }, .{ 56, 1 }, .{ 56, 2 }, .{ 56, 0x10 }, .{ 56, 0x20 }, .{ 56, 0x40 }, .{ 56, 0x80 }, .{ 57, 1 }, .{ 57, 2 }, .{ 57, 8 }, .{ 57, 0x10 }, .{ 57, 0x20 }, .{ 58, 1 }, .{ 58, 2 } };
    for (buttons, positions) |id, pos| {
        raw = neutralPacket();
        raw[pos[0]] |= pos[1];
        raw[60] = 0xff; // analog RT must never turn into extra buttons
        const delta = (try interp.processReport(0, &raw)).?;
        try testing.expectEqual(@as(?u64, btn(id)), delta.buttons);
    }

    const hats = [_]u64{ btn(.DPadUp), btn(.DPadUp) | btn(.DPadRight), btn(.DPadRight), btn(.DPadRight) | btn(.DPadDown), btn(.DPadDown), btn(.DPadDown) | btn(.DPadLeft), btn(.DPadLeft), btn(.DPadLeft) | btn(.DPadUp), 0 };
    for (hats, 0..) |expected, hat| {
        raw = neutralPacket();
        raw[55] = @intCast(hat);
        try testing.expectEqual(@as(?u64, expected), (try interp.processReport(0, &raw)).?.buttons);
    }

    raw = neutralPacket();
    @memcpy(raw[5..9], &[_]u8{ 0, 255, 1, 254 });
    raw[12] = 23;
    raw[13] = 231;
    const edges = (try interp.processReport(0, &raw)).?;
    try testing.expectEqual(@as(?i16, -32768), edges.ax);
    try testing.expectEqual(@as(?i16, 32767), edges.ay);
    try testing.expectEqual(@as(?u8, 23), edges.lt);
    try testing.expectEqual(@as(?u8, 231), edges.rt);
}
