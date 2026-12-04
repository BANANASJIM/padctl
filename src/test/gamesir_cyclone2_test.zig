const std = @import("std");
const testing = std.testing;
const device = @import("../config/device.zig");
const Interpreter = @import("../core/interpreter.zig").Interpreter;
const state = @import("../core/state.zig");

const paths = [_][]const u8{"devices/gamesir/cyclone-2-wired.toml"};
const pids = [_]i64{ 0x1053, 0x100b };
const iface = 1;

fn btn(id: state.ButtonId) u64 {
    return @as(u64, 1) << @intFromEnum(id);
}

// Bytes 5/6 deliberately carry post-remap A; the config reads the pre-binding block at 58..60.
fn neutralPacket() [64]u8 {
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x12;
    @memcpy(raw[1..5], &[_]u8{ 128, 128, 128, 128 });
    raw[5] = 0x28;
    raw[58] = 8;
    return raw;
}

test "Cyclone 2: keepalive, identity and interface" {
    const parsed = try device.parseFile(testing.allocator, paths[0]);
    defer parsed.deinit();
    const init = parsed.value.device.init.?;
    try testing.expectEqualStrings("0ff2", init.keepalive.?);
    try testing.expectEqual(@as(?i64, 500), init.keepalive_interval_ms);
    try testing.expectEqual(@as(?i64, iface), init.interface);
    try testing.expect(init.commands == null);
    try testing.expectEqual(pids.len, device.identityCount(&parsed.value));
    for (pids, 0..) |pid, i| {
        const id = device.identityAt(&parsed.value, i);
        try testing.expectEqual(pid, id.device.pid);
        try testing.expectEqual(@as(i64, 0x3537), id.device.vid);
        try testing.expectEqual(@as(?usize, i), device.findIdentity(&parsed.value, 0x3537, pid));
    }
}

test "Cyclone 2: only 0x12 reports on interface 1 match" {
    for (paths) |path| {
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
}

test "Cyclone 2: pre-binding buttons, Share, L4/R4/M" {
    const ids = [_]state.ButtonId{ .X, .A, .B, .Y, .LB, .RB, .Select, .Start, .LS, .RS, .Home, .Capture, .M1, .M2, .Paddle1 };
    const pos = [_][2]u8{ .{ 58, 0x10 }, .{ 58, 0x20 }, .{ 58, 0x40 }, .{ 58, 0x80 }, .{ 59, 1 }, .{ 59, 2 }, .{ 59, 0x10 }, .{ 59, 0x20 }, .{ 59, 0x40 }, .{ 59, 0x80 }, .{ 60, 1 }, .{ 60, 2 }, .{ 60, 8 }, .{ 60, 0x10 }, .{ 60, 0x20 } };
    for (paths) |path| {
        const parsed = try device.parseFile(testing.allocator, path);
        defer parsed.deinit();
        const interp = Interpreter.init(&parsed.value);
        var raw = neutralPacket();
        try testing.expectEqual(@as(?u64, 0), (try interp.processReport(iface, &raw)).?.buttons);
        for (ids, pos) |id, p| {
            raw = neutralPacket();
            raw[p[0]] |= p[1];
            raw[9] = 0xff; // analog RT must never turn into extra buttons
            try testing.expectEqual(@as(?u64, btn(id)), (try interp.processReport(iface, &raw)).?.buttons);
        }

        raw = neutralPacket();
        raw[59] = 0x0c; // digital LT/RT bits are ignored
        raw[61] = 0xff; // Cyclone 2 byte 61 is analog, not a button byte
        try testing.expectEqual(@as(?u64, 0), (try interp.processReport(iface, &raw)).?.buttons);
    }
}

test "Cyclone 2: hat, axes and triggers" {
    for (paths) |path| {
        const parsed = try device.parseFile(testing.allocator, path);
        defer parsed.deinit();
        const interp = Interpreter.init(&parsed.value);
        const hats = [_]u64{ btn(.DPadUp), btn(.DPadUp) | btn(.DPadRight), btn(.DPadRight), btn(.DPadRight) | btn(.DPadDown), btn(.DPadDown), btn(.DPadDown) | btn(.DPadLeft), btn(.DPadLeft), btn(.DPadLeft) | btn(.DPadUp), 0 };
        for (hats, 0..) |expected, hat| {
            var raw = neutralPacket();
            raw[58] = @intCast(hat);
            try testing.expectEqual(@as(?u64, expected), (try interp.processReport(iface, &raw)).?.buttons);
        }
        var raw = neutralPacket();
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
}
