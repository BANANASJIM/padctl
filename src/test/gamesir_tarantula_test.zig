const std = @import("std");
const testing = std.testing;
const device = @import("../config/device.zig");
const Interpreter = @import("../core/interpreter.zig").Interpreter;
const state = @import("../core/state.zig");

const path = "devices/gamesir/tarantula-pro-8k.toml";
const iface = 1;

fn btn(id: state.ButtonId) u64 {
    return @as(u64, 1) << @intFromEnum(id);
}

// Bytes 5/6 deliberately carry post-remap A; the config reads the pre-binding block at 58..61.
fn neutralPacket() [64]u8 {
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x12;
    @memcpy(raw[1..5], &[_]u8{ 128, 128, 128, 128 });
    raw[5] = 0x28;
    raw[58] = 8;
    return raw;
}

test "Tarantula: keepalive and interface config" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const init = parsed.value.device.init.?;
    try testing.expectEqualStrings("0ff2", init.keepalive.?);
    try testing.expectEqual(@as(?i64, 500), init.keepalive_interval_ms);
    try testing.expectEqual(@as(?i64, iface), init.interface);
    try testing.expectEqual(@as(i64, 0x103d), parsed.value.device.pid);
}

test "Tarantula: only 0x12 reports on interface 1 match" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = neutralPacket();
    try testing.expect((try interp.processReport(iface, &raw)) != null);
    raw[0] = 0x10;
    try testing.expect((try interp.processReport(iface, &raw)) == null);
    raw = neutralPacket();
    try testing.expect((try interp.processReport(0, &raw)) == null);
    try testing.expect((try interp.processReport(iface, raw[0..63])) == null);
}

test "Tarantula: pre-binding buttons, Share, L4/R4/M, C1-C4 and T1-T3" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = neutralPacket();
    const center = (try interp.processReport(iface, &raw)).?;
    try testing.expectEqual(@as(?u64, 0), center.buttons);

    const buttons = [_]state.ButtonId{ .X, .A, .B, .Y, .LB, .RB, .Select, .Start, .LS, .RS, .Home, .Capture, .M1, .M2, .Paddle1, .M3, .M4, .Paddle2, .Paddle3, .Paddle4, .LM, .RM };
    const positions = [_][2]u8{ .{ 58, 0x10 }, .{ 58, 0x20 }, .{ 58, 0x40 }, .{ 58, 0x80 }, .{ 59, 1 }, .{ 59, 2 }, .{ 59, 0x10 }, .{ 59, 0x20 }, .{ 59, 0x40 }, .{ 59, 0x80 }, .{ 60, 1 }, .{ 60, 2 }, .{ 60, 8 }, .{ 60, 0x10 }, .{ 60, 0x20 }, .{ 61, 1 }, .{ 61, 2 }, .{ 61, 4 }, .{ 61, 8 }, .{ 61, 0x10 }, .{ 61, 0x20 }, .{ 61, 0x40 } };
    for (buttons, positions) |id, pos| {
        raw = neutralPacket();
        raw[pos[0]] |= pos[1];
        raw[9] = 0xff; // analog RT must never turn into extra buttons
        const delta = (try interp.processReport(iface, &raw)).?;
        try testing.expectEqual(@as(?u64, btn(id)), delta.buttons);
    }

    raw = neutralPacket();
    raw[59] = 0x0c; // digital LT/RT bits are ignored
    try testing.expectEqual(@as(?u64, 0), (try interp.processReport(iface, &raw)).?.buttons);
}

test "Tarantula: hat, axes and triggers" {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = neutralPacket();
    const center = (try interp.processReport(iface, &raw)).?;
    try testing.expectEqual(@as(?i16, 128), center.ax);

    const hats = [_]u64{ btn(.DPadUp), btn(.DPadUp) | btn(.DPadRight), btn(.DPadRight), btn(.DPadRight) | btn(.DPadDown), btn(.DPadDown), btn(.DPadDown) | btn(.DPadLeft), btn(.DPadLeft), btn(.DPadLeft) | btn(.DPadUp), 0 };
    for (hats, 0..) |expected, hat| {
        raw = neutralPacket();
        raw[58] = @intCast(hat);
        try testing.expectEqual(@as(?u64, expected), (try interp.processReport(iface, &raw)).?.buttons);
    }
    raw = neutralPacket();
    raw[58] = 15;
    try testing.expectEqual(@as(?u64, 0), (try interp.processReport(iface, &raw)).?.buttons);

    raw = neutralPacket();
    @memcpy(raw[1..5], &[_]u8{ 0, 255, 1, 254 });
    raw[8] = 23;
    raw[9] = 231;
    const edges = (try interp.processReport(iface, &raw)).?;
    try testing.expectEqual(@as(?i16, -32768), edges.ax);
    try testing.expectEqual(@as(?i16, 32767), edges.ay);
    try testing.expectEqual(@as(?u8, 23), edges.lt);
    try testing.expectEqual(@as(?u8, 231), edges.rt);
}
