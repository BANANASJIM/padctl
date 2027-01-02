//! Layer 1 routing coverage for the native DualSense Edge personality.
//! A Unix SEQPACKET pair stands in for `/dev/uhid`, preserving kernel event
//! boundaries while allowing exact CREATE2/control/input assertions.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const posix = std.posix;
const testing = std.testing;

const device_config = @import("../config/device.zig");
const DeviceInstance = @import("../device_instance.zig").DeviceInstance;
const DeviceIO = @import("../io/device_io.zig").DeviceIO;
const edge_codec = @import("../io/dualsense_edge_usb.zig");
const edge_identity = @import("../io/edge_identity.zig");
const uhid = @import("../io/uhid.zig");
const MockDeviceIO = @import("mock_device_io.zig").MockDeviceIO;

const NATIVE_TOML =
    \\[device]
    \\name = "Protocol-name-independent physical pad"
    \\vid = 0x1234
    \\pid = 0x5678
    \\[[device.interface]]
    \\id = 0
    \\class = "hid"
    \\[[report]]
    \\name = "input"
    \\interface = 0
    \\size = 8
    \\[report.fields]
    \\left_x = { offset = 1, type = "i8" }
    \\[output]
    \\emulate = "dualsense-edge"
    \\backend = "uhid"
    \\protocol = "dualsense-edge-usb"
    \\[output.axes]
    \\left_x = { code = "ABS_X", min = 0, max = 255 }
    \\left_y = { code = "ABS_Y", min = 0, max = 255 }
    \\right_x = { code = "ABS_RX", min = 0, max = 255 }
    \\right_y = { code = "ABS_RY", min = 0, max = 255 }
    \\lt = { code = "ABS_Z", min = 0, max = 255 }
    \\rt = { code = "ABS_RZ", min = 0, max = 255 }
    \\[output.force_feedback]
    \\type = "rumble"
    \\[output.touch_synthesis]
    \\left_button = "C"
    \\right_button = "Z"
    \\left_x = 480
    \\right_x = 1440
    \\y = 540
    \\click = true
;

fn socketPair() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    const rc = linux.socketpair(
        linux.AF.UNIX,
        linux.SOCK.SEQPACKET | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC,
        0,
        &fds,
    );
    if (linux.E.init(rc) != .SUCCESS) return error.SocketPairFailed;
    return fds;
}

fn waitReadable(fd: posix.fd_t) !void {
    var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = try posix.poll(&pfd, 1000);
    try testing.expectEqual(@as(usize, 1), ready);
    try testing.expect(pfd[0].revents & (posix.POLL.IN | posix.POLL.HUP) != 0);
}

fn readEvent(fd: posix.fd_t, buf: *[uhid.UHID_EVENT_SIZE]u8) ![]const u8 {
    try waitReadable(fd);
    const n = try posix.read(fd, buf);
    try testing.expect(n >= 4);
    return buf[0..n];
}

fn sendGet(fd: posix.fd_t, request_id: u32, report_number: u8) !void {
    var event = [_]u8{0} ** 10;
    std.mem.writeInt(u32, event[0..4], uhid.UHID_GET_REPORT, .little);
    std.mem.writeInt(u32, event[4..8], request_id, .little);
    event[8] = report_number;
    event[9] = @intFromEnum(uhid.ReportType.feature);
    try testing.expectEqual(event.len, try posix.write(fd, &event));
}

fn sendStop(fd: posix.fd_t) !void {
    var event: [4]u8 = undefined;
    std.mem.writeInt(u32, &event, uhid.UHID_STOP, .little);
    try testing.expectEqual(event.len, try posix.write(fd, &event));
}

fn sendSet(fd: posix.fd_t, request_id: u32, report_number: u8) !void {
    var event = [_]u8{0} ** 12;
    std.mem.writeInt(u32, event[0..4], uhid.UHID_SET_REPORT, .little);
    std.mem.writeInt(u32, event[4..8], request_id, .little);
    event[8] = report_number;
    event[9] = @intFromEnum(uhid.ReportType.feature);
    std.mem.writeInt(u16, event[10..12], 0, .little);
    try testing.expectEqual(event.len, try posix.write(fd, &event));
}

fn expectFeatureReply(
    fd: posix.fd_t,
    scratch: *[uhid.UHID_EVENT_SIZE]u8,
    request_id: u32,
    report_number: u8,
    identity: edge_identity.EdgeIdentity,
) !void {
    try sendGet(fd, request_id, report_number);
    const reply = try readEvent(fd, scratch);
    try testing.expectEqual(uhid.UHID_GET_REPORT_REPLY, std.mem.readInt(u32, reply[0..4], .little));
    try testing.expectEqual(request_id, std.mem.readInt(u32, reply[4..8], .little));
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, reply[8..10], .little));
    const size: usize = std.mem.readInt(u16, reply[10..12], .little);
    var expected_buf: [uhid.UHID_DATA_MAX]u8 = undefined;
    const expected = try edge_codec.featureReport(report_number, identity, &expected_buf);
    try testing.expectEqual(expected.len, size);
    try testing.expectEqualSlices(u8, expected, reply[12 .. 12 + size]);
}

const DestroyResponder = struct {
    fd: posix.fd_t,
    saw_destroy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *DestroyResponder) void {
        var scratch: [uhid.UHID_EVENT_SIZE]u8 = undefined;
        const bytes = readEvent(self.fd, &scratch) catch {
            self.failed.store(true, .release);
            return;
        };
        if (std.mem.readInt(u32, bytes[0..4], .little) != uhid.UHID_DESTROY) {
            self.failed.store(true, .release);
            return;
        }
        self.saw_destroy.store(true, .release);
        sendStop(self.fd) catch self.failed.store(true, .release);
    }
};

const CreateDestroyResponder = struct {
    fd: posix.fd_t,
    saw_create: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    saw_destroy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    sent_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *CreateDestroyResponder) void {
        var scratch: [uhid.UHID_EVENT_SIZE]u8 = undefined;
        const create = readEvent(self.fd, &scratch) catch {
            self.failed.store(true, .release);
            return;
        };
        if (std.mem.readInt(u32, create[0..4], .little) != uhid.UHID_CREATE2) {
            self.failed.store(true, .release);
            return;
        }
        self.saw_create.store(true, .release);

        const destroy = readEvent(self.fd, &scratch) catch {
            self.failed.store(true, .release);
            return;
        };
        if (std.mem.readInt(u32, destroy[0..4], .little) != uhid.UHID_DESTROY) {
            self.failed.store(true, .release);
            return;
        }
        self.saw_destroy.store(true, .release);
        sendStop(self.fd) catch {
            self.failed.store(true, .release);
            return;
        };
        self.sent_stop.store(true, .release);
    }
};

test "DeviceInstance native Edge routes by final discriminators with stable identity and one UHID" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    var parsed = try device_config.parseString(allocator, NATIVE_TOML);
    defer parsed.deinit();

    var physical = try MockDeviceIO.init(allocator, &.{});
    defer physical.deinit();
    const devices = try allocator.alloc(DeviceIO, 1);
    devices[0] = physical.deviceIO();

    const pair = try socketPair();
    defer posix.close(pair[1]);
    var counter: u16 = 0x2468;
    var primary_fd_consumed = false;
    var instance = try DeviceInstance.init(
        allocator,
        &parsed.value,
        null,
        "phys-abc",
        &counter,
        .{
            .test_primary_uhid_fd = pair[0],
            .test_primary_uhid_fd_consumed = &primary_fd_consumed,
            .test_devices_override = devices,
        },
    );
    var live = true;
    defer if (live) {
        sendStop(pair[1]) catch {};
        instance.deinit();
    };

    try testing.expectEqual(@as(u16, 0x2468), counter);
    try testing.expect(primary_fd_consumed);
    try testing.expect(instance.owner == .uhid);
    try testing.expect(instance.owner.uhid.hasNativePump());
    try testing.expect(instance.owner.uhid.control_handler.get_report != null);
    try testing.expect(instance.owner.uhid.native_output_handler.decode != null);
    try testing.expect(instance.edge_runtime != null);
    try testing.expect(instance.primary_output != null);
    try testing.expect(instance.imu_dev == null);
    try testing.expect(instance.imu_output == null);

    var scratch: [uhid.UHID_EVENT_SIZE]u8 = undefined;
    const create_bytes = try readEvent(pair[1], &scratch);
    try testing.expectEqual(@as(usize, uhid.UHID_EVENT_SIZE), create_bytes.len);
    var create: uhid.UhidCreate2Event = undefined;
    @memcpy(std.mem.asBytes(&create), create_bytes[0..@sizeOf(uhid.UhidCreate2Event)]);
    try testing.expectEqual(uhid.UHID_CREATE2, create.type);
    try testing.expectEqual(@as(u32, 0x054c), create.payload.vendor);
    try testing.expectEqual(@as(u32, 0x0df2), create.payload.product);
    try testing.expectEqual(@as(u16, 389), create.payload.rd_size);
    try testing.expectEqualSlices(u8, edge_codec.descriptor(), create.payload.rd_data[0..create.payload.rd_size]);
    try testing.expectEqualStrings("52:71:5d:56:94:56", std.mem.sliceTo(&create.payload.uniq, 0));

    const stable = try edge_identity.deriveStableIdentity("phys-abc");
    try expectFeatureReply(pair[1], &scratch, 0x05050505, 0x05, stable.edge);
    try expectFeatureReply(pair[1], &scratch, 0x09090909, 0x09, stable.edge);
    try expectFeatureReply(pair[1], &scratch, 0x20202020, 0x20, stable.edge);

    try sendSet(pair[1], 0x5e7e5e7e, 0x20);
    const set_reply = try readEvent(pair[1], &scratch);
    try testing.expectEqual(uhid.UHID_SET_REPORT_REPLY, std.mem.readInt(u32, set_reply[0..4], .little));
    try testing.expectEqual(@as(u32, 0x5e7e5e7e), std.mem.readInt(u32, set_reply[4..8], .little));
    try testing.expect(std.mem.readInt(u16, set_reply[8..10], .little) != 0);
    try testing.expectEqual(
        @import("../io/dualsense_edge_runtime.zig").EdgeRuntime.ControlSnapshot{
            .get_report = 3,
            .set_report = 1,
        },
        instance.edge_runtime.?.controlSnapshot(),
    );

    const gamepad = edge_codec.GamepadState{
        .ax = -32768,
        .ay = 32767,
        .gyro_x = 0x1234,
        .gyro_y = -0x1234,
        .accel_z = 0x4567,
    };
    try instance.primary_output.?.emit(gamepad);
    const input_bytes = try readEvent(pair[1], &scratch);
    try testing.expectEqual(uhid.UHID_INPUT2, std.mem.readInt(u32, input_bytes[0..4], .little));
    try testing.expectEqual(@as(u16, edge_codec.INPUT_REPORT_SIZE), std.mem.readInt(u16, input_bytes[4..6], .little));
    var expected_encoder = edge_codec.InputEncoder.init(.{
        .left_button = .C,
        .right_button = .Z,
        .left_x = 480,
        .right_x = 1440,
        .y = 540,
        .click = true,
    });
    const expected_input = expected_encoder.encode(gamepad);
    try testing.expectEqualSlices(u8, &expected_input, input_bytes[6 .. 6 + edge_codec.INPUT_REPORT_SIZE]);

    // Model the kernel teardown ordering: userspace writes DESTROY first;
    // only then does the peer deliver STOP to the still-owning pump.
    var responder = DestroyResponder{ .fd = pair[1] };
    const responder_thread = try std.Thread.spawn(.{}, DestroyResponder.run, .{&responder});
    instance.deinit();
    live = false;
    responder_thread.join();
    try testing.expect(responder.saw_destroy.load(.acquire));
    try testing.expect(!responder.failed.load(.acquire));
}

test "DeviceInstance native Edge rejects missing or absolute phys fallback without consuming counter" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    var parsed = try device_config.parseString(allocator, NATIVE_TOML);
    defer parsed.deinit();

    for ([_]?[]const u8{ null, "/sys/devices/unstable-fallback" }) |phys_key| {
        var physical = try MockDeviceIO.init(allocator, &.{});
        defer physical.deinit();
        const devices = try allocator.alloc(DeviceIO, 1);
        defer allocator.free(devices);
        devices[0] = physical.deviceIO();

        const pair = try socketPair();
        defer posix.close(pair[0]);
        defer posix.close(pair[1]);
        var counter: u16 = 0xbeef;
        var primary_fd_consumed = false;
        try testing.expectError(error.UnstablePhysicalIdentity, DeviceInstance.init(
            allocator,
            &parsed.value,
            null,
            phys_key,
            &counter,
            .{
                .test_primary_uhid_fd = pair[0],
                .test_primary_uhid_fd_consumed = &primary_fd_consumed,
                .test_devices_override = devices,
            },
        ));
        try testing.expectEqual(@as(u16, 0xbeef), counter);
        try testing.expect(!primary_fd_consumed);
    }
}

test "DeviceInstance native Edge frees runtime when CREATE2 fails after pump start" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    var parsed = try device_config.parseString(allocator, NATIVE_TOML);
    defer parsed.deinit();

    var physical = try MockDeviceIO.init(allocator, &.{});
    defer physical.deinit();
    const devices = try allocator.alloc(DeviceIO, 1);
    defer allocator.free(devices);
    devices[0] = physical.deviceIO();

    // The read end is a valid fd, so initWithFd starts the pump. CREATE2 then
    // fails because the same fd is not writable, exercising both UhidDevice
    // and EdgeRuntime errdefers under std.testing.allocator leak detection.
    const pipe = try posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer posix.close(pipe[1]);
    var counter: u16 = 77;
    var primary_fd_consumed = false;
    try testing.expectError(error.UhidCreateFailed, DeviceInstance.init(
        allocator,
        &parsed.value,
        null,
        "phys-create-failure",
        &counter,
        .{
            .test_primary_uhid_fd = pipe[0],
            .test_primary_uhid_fd_consumed = &primary_fd_consumed,
            .test_devices_override = devices,
        },
    ));
    try testing.expectEqual(@as(u16, 77), counter);
    try testing.expect(primary_fd_consumed);
}

test "DeviceInstance native Edge rejects generic source mode at parse and route boundaries" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;

    const with_generic_mode = try std.mem.replaceOwned(
        u8,
        allocator,
        NATIVE_TOML,
        "name = \"Protocol-name-independent physical pad\"",
        "name = \"Protocol-name-independent physical pad\"\nmode = \"generic\"",
    );
    defer allocator.free(with_generic_mode);
    const generic_native_toml = try std.mem.concat(allocator, u8, &.{
        with_generic_mode,
        "\n[output.mapping]\nleft_x = { event = \"ABS_X\", range = [0, 255] }\n",
    });
    defer allocator.free(generic_native_toml);
    try testing.expectError(error.InvalidConfig, device_config.parseString(allocator, generic_native_toml));

    // Defense in depth: a caller could mutate or construct DeviceConfig after
    // validation. The runtime boundary must still reject before GenericUinput.
    var parsed = try device_config.parseString(allocator, NATIVE_TOML);
    defer parsed.deinit();
    parsed.value.device.mode = "generic";

    var physical = try MockDeviceIO.init(allocator, &.{});
    defer physical.deinit();
    const devices = try allocator.alloc(DeviceIO, 1);
    defer allocator.free(devices);
    devices[0] = physical.deviceIO();
    const pair = try socketPair();
    defer posix.close(pair[0]);
    defer posix.close(pair[1]);
    var counter: u16 = 91;
    try testing.expectError(error.InvalidConfig, DeviceInstance.init(
        allocator,
        &parsed.value,
        null,
        "phys-generic-conflict",
        &counter,
        .{
            .test_primary_uhid_fd = pair[0],
            .test_devices_override = devices,
        },
    ));
    try testing.expectEqual(@as(u16, 91), counter);
}

test "DeviceInstance native Edge rolls back post-route failure through DESTROY then STOP" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    var parsed = try device_config.parseString(allocator, NATIVE_TOML);
    defer parsed.deinit();

    var physical = try MockDeviceIO.init(allocator, &.{});
    defer physical.deinit();
    const devices = try allocator.alloc(DeviceIO, 1);
    defer allocator.free(devices);
    devices[0] = physical.deviceIO();

    const pair = try socketPair();
    defer posix.close(pair[1]);
    var responder = CreateDestroyResponder{ .fd = pair[1] };
    const responder_thread = try std.Thread.spawn(.{}, CreateDestroyResponder.run, .{&responder});

    var counter: u16 = 123;
    var primary_fd_consumed = false;
    const result = DeviceInstance.init(
        allocator,
        &parsed.value,
        null,
        "phys-post-route-failure",
        &counter,
        .{
            .test_primary_uhid_fd = pair[0],
            .test_primary_uhid_fd_consumed = &primary_fd_consumed,
            .test_devices_override = devices,
            .test_fail_after_output_route = true,
        },
    );
    responder_thread.join();
    try testing.expectError(error.TestPostOutputRouteFailure, result);
    try testing.expectEqual(@as(u16, 123), counter);
    try testing.expect(primary_fd_consumed);
    try testing.expect(responder.saw_create.load(.acquire));
    try testing.expect(responder.saw_destroy.load(.acquire));
    try testing.expect(responder.sent_stop.load(.acquire));
    try testing.expect(!responder.failed.load(.acquire));
}

test "DeviceInstance native Edge Vader 5 skips idle IF0 reports while emitting IMU and button edges" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;

    var parsed = try device_config.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    try testing.expect(device_config.selectOutputProfile(&parsed.value, "dualsense-edge-native"));
    // Skip vendor init ACK handshake and /dev/uinput aux creation so this Layer 1
    // test runs unprivileged while exercising the real vader5 IF1+IF0 reports and EdgeRuntime.
    parsed.value.device.init = null;
    parsed.value.output.?.aux = null;

    var if1 = [_]u8{0} ** 32;
    if1[0] = 0x5a;
    if1[1] = 0xa5;
    if1[2] = 0xef;
    std.mem.writeInt(i16, if1[17..19], 900, .little); // gyro_x
    std.mem.writeInt(i16, if1[23..25], 8192, .little); // accel_x

    var if0_idle = [_]u8{0} ** 20;
    if0_idle[1] = 0x14;
    var if0_a = if0_idle;
    std.mem.writeInt(u16, if0_a[2..4], 1 << 12, .little); // A

    // EventLoop drains devices[0] (2 IF1 IMU frames) before devices[1]
    // (8 identical idle IF0 frames followed by 1 IF0 A-press).
    const if1_frames = [_][]const u8{ &if1, &if1 };
    const if0_frames = [_][]const u8{
        &if0_idle, &if0_idle, &if0_idle, &if0_idle,
        &if0_idle, &if0_idle, &if0_idle, &if0_idle,
        &if0_a,
    };
    var mock_if1 = try MockDeviceIO.init(allocator, &if1_frames);
    defer mock_if1.deinit();
    var mock_if0 = try MockDeviceIO.init(allocator, &if0_frames);
    defer mock_if0.deinit();

    const devices = try allocator.alloc(DeviceIO, 2);
    var devices_transferred = false;
    errdefer if (!devices_transferred) allocator.free(devices);
    devices[0] = mock_if1.deviceIO();
    devices[1] = mock_if0.deviceIO();

    const pair = try socketPair();
    var primary_fd_consumed = false;
    errdefer if (!primary_fd_consumed) posix.close(pair[0]);
    defer posix.close(pair[1]);
    var counter: u16 = 0;
    var instance = try DeviceInstance.init(
        allocator,
        &parsed.value,
        null,
        "vader5-multi-if",
        &counter,
        .{
            .test_primary_uhid_fd = pair[0],
            .test_primary_uhid_fd_consumed = &primary_fd_consumed,
            .test_devices_override = devices,
        },
    );
    devices_transferred = true;
    var live = true;
    defer if (live) {
        sendStop(pair[1]) catch {};
        instance.deinit();
    };

    // Consume CREATE2 from init.
    var scratch: [uhid.UHID_EVENT_SIZE]u8 = undefined;
    const create_ev = try readEvent(pair[1], &scratch);
    try testing.expectEqual(uhid.UHID_CREATE2, std.mem.readInt(u32, create_ev[0..4], .little));

    // Signal both mocks BEFORE spawning the EventLoop thread so write(pipe_w)
    // happens-before MockDeviceIO.read() closes pipe_w when exhausted.
    try mock_if1.signal();
    try mock_if0.signal();

    const Runner = struct {
        inst: *DeviceInstance,
        fn run(self: *@This()) void {
            self.inst.run() catch {};
        }
    };
    var runner = Runner{ .inst = &instance };
    const runner_thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    var runner_joined = false;
    defer if (!runner_joined) {
        instance.stop();
        runner_thread.join();
    };

    // Wait for the 3 expected UHID_INPUT2 packets (2 IF1 IMU + 1 IF0 A-press)
    // using CLOCK_MONOTONIC, then stop EventLoop and drain before DESTROY.
    var packets: [16][64]u8 = undefined;
    var input_count: usize = 0;
    const start_ts = try posix.clock_gettime(.MONOTONIC);
    const start_ns: i128 = @as(i128, start_ts.sec) * std.time.ns_per_s + start_ts.nsec;
    const deadline_ns: i128 = start_ns + 2 * std.time.ns_per_s;
    while (true) {
        const now_ts = try posix.clock_gettime(.MONOTONIC);
        const now_ns: i128 = @as(i128, now_ts.sec) * std.time.ns_per_s + now_ts.nsec;
        if (now_ns >= deadline_ns) break;
        var pfd = [_]posix.pollfd{.{ .fd = pair[1], .events = posix.POLL.IN, .revents = 0 }};
        const ready = try posix.poll(&pfd, 25);
        if (ready == 0) {
            if (input_count >= 3) break;
            continue;
        }
        const n = posix.read(pair[1], &scratch) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) break;
        if (n < 4) continue;
        if (std.mem.readInt(u32, scratch[0..4], .little) != uhid.UHID_INPUT2) continue;
        const size: usize = std.mem.readInt(u16, scratch[4..6], .little);
        try testing.expectEqual(@as(usize, 64), size);
        if (input_count < packets.len) @memcpy(&packets[input_count], scratch[6 .. 6 + size]);
        input_count += 1;
    }

    instance.stop();
    runner_thread.join();
    runner_joined = true;

    while (true) {
        const n = posix.read(pair[1], &scratch) catch |err| switch (err) {
            error.WouldBlock => break,
            else => return err,
        };
        if (n < 4) break;
        if (std.mem.readInt(u32, scratch[0..4], .little) != uhid.UHID_INPUT2) continue;
        const size: usize = std.mem.readInt(u16, scratch[4..6], .little);
        try testing.expectEqual(@as(usize, 64), size);
        if (input_count < packets.len) @memcpy(&packets[input_count], scratch[6 .. 6 + size]);
        input_count += 1;
    }

    var responder = DestroyResponder{ .fd = pair[1] };
    const responder_thread = try std.Thread.spawn(.{}, DestroyResponder.run, .{&responder});
    instance.deinit();
    live = false;
    responder_thread.join();
    try testing.expect(responder.saw_destroy.load(.acquire));
    try testing.expect(!responder.failed.load(.acquire));

    // Exactly 3 UHID_INPUT2 reports: 2 IF1 IMU frames (A=0) + 1 IF0 A-press (all 8 idle IF0 skipped).
    try testing.expectEqual(@as(usize, 3), input_count);
    for (packets[0..2]) |pkt| {
        try testing.expectEqual(@as(i16, 900), std.mem.readInt(i16, pkt[16..18], .little));
        try testing.expectEqual(@as(u8, 0), pkt[8] & 0x20);
    }
    try testing.expectEqual(@as(i16, 900), std.mem.readInt(i16, packets[2][16..18], .little));
    try testing.expectEqual(@as(u8, 0x20), packets[2][8] & 0x20);
}
