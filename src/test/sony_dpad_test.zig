// Fixtures follow the kernel's dualsense_input_report / dualshock4_input_report_common
// (hid-playstation.c): buttons[0] low nibble is the hat, 8 is released.
const std = @import("std");
const testing = std.testing;
const device = @import("../config/device.zig");
const Interpreter = @import("../core/interpreter.zig").Interpreter;
const state = @import("../core/state.zig");

fn bit(id: state.ButtonId) u64 {
    return @as(u64, 1) << @intFromEnum(id);
}

const Layout = struct {
    path: []const u8,
    iface: u8,
    // report id, body offset (after id and BT header), offset of buttons[0] within the body
    usb: [3]u8,
    bt: [3]u8,
};

const ds = Layout{ .path = "devices/sony/dualsense.toml", .iface = 3, .usb = .{ 0x01, 1, 7 }, .bt = .{ 0x31, 2, 7 } };
const ds4 = Layout{ .path = "devices/sony/dualshock4.toml", .iface = 0, .usb = .{ 0x01, 1, 4 }, .bt = .{ 0x11, 3, 4 } };
const ds4v2 = Layout{ .path = "devices/sony/dualshock4-v2.toml", .iface = 0, .usb = .{ 0x01, 1, 4 }, .bt = .{ 0x11, 3, 4 } };

fn buildReport(spec: [3]u8, size: usize, bt: bool, hat: u8) [78]u8 {
    var raw = [_]u8{0} ** 78;
    raw[0] = spec[0];
    raw[spec[1] + spec[2]] = 0x20 | hat; // Cross + hat
    if (bt) {
        var crc = std.hash.crc.Crc32IsoHdlc.init();
        crc.update(&[_]u8{0xa1});
        crc.update(raw[0 .. size - 4]);
        std.mem.writeInt(u32, raw[size - 4 ..][0..4], crc.final(), .little);
    }
    return raw;
}

fn check(layout: Layout) !void {
    const parsed = try device.parseFile(testing.allocator, layout.path);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const mask = bit(.DPadUp) | bit(.DPadDown) | bit(.DPadLeft) | bit(.DPadRight);
    const cases = [_]struct { hat: u8, want: u64 }{
        .{ .hat = 0, .want = bit(.DPadUp) },
        .{ .hat = 2, .want = bit(.DPadRight) },
        .{ .hat = 4, .want = bit(.DPadDown) },
        .{ .hat = 6, .want = bit(.DPadLeft) },
        .{ .hat = 8, .want = 0 },
    };
    for ([_]bool{ false, true }) |bt| {
        const spec = if (bt) layout.bt else layout.usb;
        const size: usize = if (bt) 78 else 64;
        for (cases) |c| {
            const raw = buildReport(spec, size, bt, c.hat);
            const d = (try interp.processReport(layout.iface, raw[0..size])) orelse return error.NoMatch;
            const b = d.buttons orelse return error.NoButtons;
            try testing.expectEqual(c.want, b & mask);
            try testing.expect(b & bit(.A) != 0);
        }
    }
}

test "sony dpad: DualSense usb and bt hat" {
    try check(ds);
}

test "sony dpad: DualShock 4 usb and bt hat" {
    try check(ds4);
}

test "sony dpad: DualShock 4 v2 usb and bt hat" {
    try check(ds4v2);
}
