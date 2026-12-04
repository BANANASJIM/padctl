// Fixtures follow SDL's PS5StatePacketAlt_t (SDL_hidapi_ps5.c), independent of the TOML layout.
const std = @import("std");
const testing = std.testing;
const device = @import("../config/device.zig");
const Interpreter = @import("../core/interpreter.zig").Interpreter;
const state = @import("../core/state.zig");

fn button(id: state.ButtonId) u64 {
    return @as(u64, 1) << @intFromEnum(id);
}

// Report 0x01, 64 bytes: sticks 1-4, triggers 5-6, buttons 8-10, gyro_x 16,
// 16-bit sensor timestamp 28, battery 30, touch counter 32.
fn packet() [64]u8 {
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x01;
    raw[1] = 0xFF;
    raw[2] = 0x00;
    raw[5] = 0x80;
    raw[8] = 0x28 | 0x08; // Cross + hat released
    raw[10] = 0x01 | 0x10 | 0x80; // PS + left Fn + right paddle
    raw[16] = 0x34;
    raw[17] = 0x12;
    raw[28] = 0xCD;
    raw[29] = 0xAB;
    raw[30] = 0x17; // charging, level 7
    raw[32] = 0x80;
    return raw;
}

fn checkDpad(interp: *const Interpreter, iface: u8, hat: u8, expect: u64) !void {
    var raw = packet();
    raw[8] = (raw[8] & 0xF0) | hat;
    const d = (try interp.processReport(iface, &raw)) orelse return error.NoMatch;
    const mask = button(.DPadUp) | button(.DPadDown) | button(.DPadLeft) | button(.DPadRight);
    try testing.expectEqual(expect, (d.buttons orelse 0) & mask);
}

fn check(path: []const u8, has_imu: bool) !void {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const iface: u8 = @intCast(parsed.value.report[0].interface);
    const raw = packet();
    const d = (try interp.processReport(iface, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 32767), d.ax);
    try testing.expectEqual(@as(?i16, 32767), d.ay);
    try testing.expectEqual(@as(?u8, 0x80), d.lt);
    const b = d.buttons orelse return error.NoButtons;
    try testing.expect(b & button(.A) != 0);
    try testing.expect(b & button(.Home) != 0);
    try testing.expect(b & button(.M1) != 0);
    try testing.expect(b & button(.Paddle2) != 0);
    try testing.expect(b & button(.M2) == 0);
    try checkDpad(&interp, iface, 0, button(.DPadUp));
    try checkDpad(&interp, iface, 2, button(.DPadRight));
    try checkDpad(&interp, iface, 4, button(.DPadDown));
    try checkDpad(&interp, iface, 6, button(.DPadLeft));
    try checkDpad(&interp, iface, 1, button(.DPadUp) | button(.DPadRight));
    try checkDpad(&interp, iface, 8, 0);
    if (has_imu) try testing.expectEqual(@as(?i16, 0x1234), d.gyro_x);
}

test "ps5 variants: Nacon Revolution 5 Pro alternate report" {
    try check("devices/nacon/revolution5-pro-ps5.toml", true);
}

test "ps5 variants: Razer Wolverine V2 Pro alternate report" {
    try check("devices/razer/wolverine-v2-pro-ps5.toml", true);
}

test "ps5 variants: Razer Raiju V3 Pro and Kitsune alternate report without IMU" {
    try check("devices/razer/raiju-v3-pro-ps5.toml", false);
    try check("devices/razer/kitsune.toml", false);
}

test "ps5 variants: alternate layout battery and touch offsets" {
    const parsed = try device.parseFile(testing.allocator, "devices/nacon/revolution5-pro-ps5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const raw = packet();
    const d = (try interp.processReport(3, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u8, 7), d.battery_level);
    const fields = parsed.value.report[0].fields.?;
    try testing.expectEqual(@as(?i64, 32), fields.map.get("touch0_contact").?.offset);
    try testing.expectEqual(@as(?i64, 36), fields.map.get("touch1_contact").?.offset);
    try testing.expectEqual(@as(?i64, 28), fields.map.get("sensor_timestamp").?.offset);
}

fn expectIdentities(path: []const u8, vid: i64, pids: []const i64) !void {
    const parsed = try device.parseFile(testing.allocator, path);
    defer parsed.deinit();
    try testing.expectEqual(pids.len, device.identityCount(&parsed.value));
    for (pids, 0..) |pid, i| {
        const id = device.identityAt(&parsed.value, i);
        try testing.expectEqual(vid, id.device.vid);
        try testing.expectEqual(pid, id.device.pid);
    }
}

test "ps5 variants: wired and dongle PIDs are declared as device variants" {
    const nacon = try device.parseFile(testing.allocator, "devices/nacon/revolution5-pro-ps5.toml");
    defer nacon.deinit();
    try testing.expectEqual(@as(usize, 3), device.identityCount(&nacon.value));
    try testing.expectEqual(@as(i64, 0x0d19), device.identityAt(&nacon.value, 0).device.pid);
    try testing.expectEqual(@as(i64, 0x3285), device.identityAt(&nacon.value, 1).device.vid);
    try testing.expectEqual(@as(i64, 0x0d18), device.identityAt(&nacon.value, 1).device.pid);
    const razer_id = device.identityAt(&nacon.value, 2);
    try testing.expectEqual(@as(i64, 0x1532), razer_id.device.vid);
    try testing.expectEqual(@as(i64, 0x0d18), razer_id.device.pid);
    try expectIdentities("devices/razer/raiju-v3-pro-ps5.toml", 0x1532, &.{ 0x1024, 0x1026 });
    try expectIdentities("devices/razer/wolverine-v2-pro-ps5.toml", 0x1532, &.{ 0x100b, 0x100c });
}

test "ps5 variants: packet sequence counter is declared at report offset 12" {
    const paths = [_][]const u8{
        "devices/nacon/revolution5-pro-ps5.toml",
        "devices/razer/raiju-v3-pro-ps5.toml",
        "devices/razer/wolverine-v2-pro-ps5.toml",
    };
    for (paths) |path| {
        const parsed = try device.parseFile(testing.allocator, path);
        defer parsed.deinit();
        const sq = parsed.value.report[0].sequence orelse return error.NoSequence;
        try testing.expectEqual(@as(i64, 12), sq.offset);
        try testing.expectEqual(@as(i64, 4), sq.size);
    }
}
