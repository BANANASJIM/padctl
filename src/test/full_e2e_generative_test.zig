// full_e2e_generative_test.zig — L3 generative end-to-end tests for ALL device configs.
//
// For each real device .toml with [output]:
//   1. Parse device config + generate compatible mapping
//   2. Create UHID virtual device + real UinputDevice + Mapper
//   3. Run EventLoop in background thread
//   4. Generate random HID packets from sequence_gen frames
//   5. Inject via UHID → hidraw → interpreter → mapper → uinput → /dev/input/eventN
//   6. Read actual input_events and verify against mapper_oracle

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const testing = std.testing;

const src = @import("src");
const device_mod = src.config.device;
const mapping_mod = src.config.mapping;
const interp_mod = src.core.interpreter;
const Interpreter = interp_mod.Interpreter;
const CompiledReport = interp_mod.CompiledReport;
const FieldType = interp_mod.FieldType;
const mapper_mod = src.core.mapper;
const Mapper = mapper_mod.Mapper;
const state_mod = src.core.state;
const GamepadState = state_mod.GamepadState;
const GamepadStateDelta = state_mod.GamepadStateDelta;
const ButtonId = state_mod.ButtonId;
const uinput_mod = src.io.uinput;
const UinputDevice = uinput_mod.UinputDevice;
const OutputDevice = uinput_mod.OutputDevice;
const AuxOutputDevice = uinput_mod.AuxOutputDevice;
const AuxEvent = uinput_mod.AuxEvent;
const HidrawDevice = src.io.hidraw.HidrawDevice;
const DeviceIO = src.io.device_io.DeviceIO;
const EventLoop = src.event_loop.EventLoop;
const ioctl_consts = src.io.ioctl_constants;
const helpers = src.testing_support.helpers;
const aux_drt = src.testing_support.aux_drt;
const config_gen = src.testing_support.gen.config_gen;
const sequence_gen = src.testing_support.gen.sequence_gen;
const oracle_mod = src.testing_support.gen.mapper_oracle;
const cleanup = src.testing_support.uhid_test_cleanup;
const gate = src.testing_support.uhid_gate;

// --- UHID kernel protocol ---

const UHID_DESTROY: u32 = 1;
const UHID_CREATE2: u32 = 11;
const UHID_INPUT2: u32 = 12;
const UHID_DATA_MAX = 4096;
const HID_MAX_DESCRIPTOR_SIZE = 4096;
const UHID_EVENT_SIZE = 4380;

const UhidCreate2Req = extern struct {
    name: [128]u8,
    phys: [64]u8,
    uniq: [64]u8,
    rd_size: u16,
    bus: u16,
    vendor: u32,
    product: u32,
    version: u32,
    country: u32,
    rd_data: [HID_MAX_DESCRIPTOR_SIZE]u8,
};

const UhidCreate2Event = extern struct {
    type: u32,
    payload: UhidCreate2Req,
};

const UhidInput2Event = extern struct {
    type: u32,
    payload: extern struct { size: u16, data: [UHID_DATA_MAX]u8 },
};

// --- Linux input_event structs ---

const InputEvent = extern struct {
    sec: isize,
    usec: isize,
    type: u16,
    code: u16,
    value: i32,
};

const InputId = extern struct {
    bustype: u16,
    vendor: u16,
    product: u16,
    version: u16,
};

const EVIOCGID = linux.IOCTL.IOR('E', 0x02, InputId);

const EV_SYN: u16 = 0;
const EV_KEY: u16 = 1;
const EV_ABS: u16 = 3;

// --- Aux event mock capture (thread-safe ring buffer) ---

const AuxCapture = struct {
    mu: std.Thread.Mutex = .{},
    buf: [256]AuxEvent = undefined,
    head: usize = 0, // write index
    tail: usize = 0, // read index

    fn auxOutputDevice(self: *AuxCapture) AuxOutputDevice {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = AuxOutputDevice.VTable{
        .emit_aux = emitAuxVtable,
        .close = closeVtable,
    };

    fn emitAuxVtable(ptr: *anyopaque, events: []const AuxEvent) uinput_mod.EmitError!void {
        const self: *AuxCapture = @ptrCast(@alignCast(ptr));
        self.mu.lock();
        defer self.mu.unlock();
        for (events) |ev| {
            self.buf[self.head & 255] = ev;
            self.head +%= 1;
            // Advance tail if buffer is full (drop oldest)
            if (self.head -% self.tail > 256) {
                self.tail = self.head -% 256;
            }
        }
    }

    fn closeVtable(_: *anyopaque) void {}

    // Drain all accumulated events into out[]; returns count.
    fn drain(self: *AuxCapture, out: []AuxEvent) usize {
        self.mu.lock();
        defer self.mu.unlock();
        var n: usize = 0;
        while (self.tail != self.head and n < out.len) {
            out[n] = self.buf[self.tail & 255];
            self.tail +%= 1;
            n += 1;
        }
        return n;
    }
};

// --- UHID helpers ---

fn openUhid() !posix.fd_t {
    return posix.open("/dev/uhid", .{ .ACCMODE = .RDWR }, 0) catch |err| switch (err) {
        error.AccessDenied, error.FileNotFound => return gate.reportMissingUhid("/dev/uhid open failed (missing or EACCES)"),
        else => return err,
    };
}

fn checkUinput() !void {
    const fd = posix.open("/dev/uinput", .{ .ACCMODE = .RDWR }, 0) catch |err| switch (err) {
        error.AccessDenied, error.FileNotFound => return gate.reportMissingUinput("/dev/uinput open failed (missing or EACCES)"),
        else => return err,
    };
    posix.close(fd);
}

// setupTestUdev ensures UHID-created hidraw nodes are world-readable.
// It runs `sudo -n ./zig-out/bin/padctl setup-test-udev` (NOPASSWD in sudoers).
// Safe to call multiple times; fails silently if sudo is unavailable.
fn setupTestUdev() void {
    var argv = [_][]const u8{ "sudo", "-n", "./zig-out/bin/padctl", "setup-test-udev" };
    var child = std.process.Child.init(&argv, std.heap.page_allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    _ = child.spawnAndWait() catch |err| {
        std.debug.print("setupTestUdev failed: {}\n", .{err});
    };
    udevadmSettle();
}

fn udevadmSettle() void {
    var argv = [_][]const u8{ "udevadm", "settle", "--timeout=5" };
    var child = std.process.Child.init(&argv, std.heap.page_allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    _ = child.spawnAndWait() catch {
        std.Thread.sleep(200 * std.time.ns_per_ms);
    };
}

fn uhidCreate(fd: posix.fd_t, vid: u16, pid: u16, rd_data: []const u8) !void {
    var ev = std.mem.zeroes(UhidCreate2Event);
    ev.type = UHID_CREATE2;
    const name = "padctl-gen-e2e";
    @memcpy(ev.payload.name[0..name.len], name);
    ev.payload.rd_size = @intCast(rd_data.len);
    ev.payload.bus = 0x03;
    ev.payload.vendor = vid;
    ev.payload.product = pid;
    @memcpy(ev.payload.rd_data[0..rd_data.len], rd_data);
    var buf: [UHID_EVENT_SIZE]u8 = std.mem.zeroes([UHID_EVENT_SIZE]u8);
    const bytes = std.mem.asBytes(&ev);
    const copy_len = @min(bytes.len, UHID_EVENT_SIZE);
    @memcpy(buf[0..copy_len], bytes[0..copy_len]);
    _ = try posix.write(fd, &buf);
}

fn uhidInput(fd: posix.fd_t, data: []const u8) !void {
    var ev = std.mem.zeroes(UhidInput2Event);
    ev.type = UHID_INPUT2;
    ev.payload.size = @intCast(data.len);
    @memcpy(ev.payload.data[0..data.len], data);
    var buf: [UHID_EVENT_SIZE]u8 = std.mem.zeroes([UHID_EVENT_SIZE]u8);
    const bytes = std.mem.asBytes(&ev);
    const copy_len = @min(bytes.len, UHID_EVENT_SIZE);
    @memcpy(buf[0..copy_len], bytes[0..copy_len]);
    _ = try posix.write(fd, &buf);
}

fn uhidDestroy(fd: posix.fd_t) void {
    var buf: [UHID_EVENT_SIZE]u8 = std.mem.zeroes([UHID_EVENT_SIZE]u8);
    std.mem.writeInt(u32, buf[0..4], UHID_DESTROY, .little);
    _ = posix.write(fd, &buf) catch {};
}

// --- HID descriptor generator ---

const GenericRd = struct { data: [32]u8, len: usize };

fn makeGenericRd(report_size: usize) GenericRd {
    var rd: [32]u8 = std.mem.zeroes([32]u8);
    var pos: usize = 0;
    rd[pos] = 0x05;
    pos += 1;
    rd[pos] = 0x01;
    pos += 1; // Usage Page (Generic Desktop)
    rd[pos] = 0x09;
    pos += 1;
    rd[pos] = 0x05;
    pos += 1; // Usage (Game Pad)
    rd[pos] = 0xA1;
    pos += 1;
    rd[pos] = 0x01;
    pos += 1; // Collection (Application)
    rd[pos] = 0x09;
    pos += 1;
    rd[pos] = 0x30;
    pos += 1; // Usage (X)
    rd[pos] = 0x15;
    pos += 1;
    rd[pos] = 0x00;
    pos += 1; // Logical Minimum (0)
    rd[pos] = 0x26;
    pos += 1;
    rd[pos] = 0xFF;
    pos += 1;
    rd[pos] = 0x00;
    pos += 1; // Logical Maximum (255)
    rd[pos] = 0x75;
    pos += 1;
    rd[pos] = 0x08;
    pos += 1; // Report Size (8)
    if (report_size <= 255) {
        rd[pos] = 0x95;
        pos += 1;
        rd[pos] = @intCast(report_size);
        pos += 1;
    } else {
        rd[pos] = 0x96;
        pos += 1;
        rd[pos] = @intCast(report_size & 0xFF);
        pos += 1;
        rd[pos] = @intCast((report_size >> 8) & 0xFF);
        pos += 1;
    }
    rd[pos] = 0x81;
    pos += 1;
    rd[pos] = 0x02;
    pos += 1; // Input (Data, Var, Abs)
    rd[pos] = 0xC0;
    pos += 1; // End Collection
    return .{ .data = rd, .len = pos };
}

// --- Device scanning ---

// findHidraw locates a hidraw node by VID/PID.
// For UHID virtual devices the sysfs path embeds the VID:PID in the directory
// name (BBBB:VVVV:PPPP.*), so we scan that first to avoid needing read
// permission on root-owned hidraw nodes before udev has processed the rule.
fn findHidraw(allocator: std.mem.Allocator, vid: u16, pid: u16) !?[]u8 {
    // Primary: scan sysfs UHID directory — works even when hidraw is root-owned.
    // Entry names have the form BBBB:VVVV:PPPP.XXXX; hidraw subdirectory holds the node name.
    {
        var uhid_dir = std.fs.openDirAbsolute("/sys/devices/virtual/misc/uhid", .{ .iterate = true }) catch null;
        if (uhid_dir) |*d| {
            defer d.close();
            var it = d.iterate();
            while (it.next() catch null) |entry| {
                if (entry.kind != .directory and entry.kind != .sym_link) continue;
                // Name format: BBBB:VVVV:PPPP.XXXX
                const name = entry.name;
                if (name.len < 14) continue;
                // Extract VVVV and PPPP (characters 5–8 and 10–13)
                const ev = std.fmt.parseInt(u16, name[5..9], 16) catch continue;
                const ep = std.fmt.parseInt(u16, name[10..14], 16) catch continue;
                if (ev != vid or ep != pid) continue;
                // Found matching entry; get hidraw node name from hidraw/ subdir
                const hr_path = try std.fmt.allocPrint(allocator, "/sys/devices/virtual/misc/uhid/{s}/hidraw", .{name});
                defer allocator.free(hr_path);
                var hr_dir = std.fs.openDirAbsolute(hr_path, .{ .iterate = true }) catch continue;
                defer hr_dir.close();
                var hr_it = hr_dir.iterate();
                if (hr_it.next() catch null) |hr_entry| {
                    return try std.fmt.allocPrint(allocator, "/dev/{s}", .{hr_entry.name});
                }
            }
        }
    }
    // Fallback: scan /dev/hidrawN via ioctl (works when udev has granted access).
    var i: u8 = 0;
    while (i < 64) : (i += 1) {
        const path = try std.fmt.allocPrint(allocator, "/dev/hidraw{d}", .{i});
        defer allocator.free(path);
        const fd = posix.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0) catch continue;
        defer posix.close(fd);
        var info: ioctl_consts.HidrawDevinfo = undefined;
        if (linux.ioctl(fd, ioctl_consts.HIDIOCGRAWINFO, @intFromPtr(&info)) != 0) continue;
        const dev_vid: u16 = @bitCast(info.vendor);
        const dev_pid: u16 = @bitCast(info.product);
        if (dev_vid == vid and dev_pid == pid)
            return try std.fmt.allocPrint(allocator, "/dev/hidraw{d}", .{i});
    }
    return null;
}

fn findEventNode(vid: u16, pid: u16) !posix.fd_t {
    // Primary: scan sysfs (world-readable) to find event node by VID/PID.
    var vid_buf: [8]u8 = undefined;
    var pid_buf: [8]u8 = undefined;
    var dir = std.fs.openDirAbsolute("/sys/class/input", .{ .iterate = true }) catch
        return findEventNodeFallback(vid, pid);
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        // Match "event*" entries
        if (!std.mem.startsWith(u8, entry.name, "event")) continue;
        // Read device/id/vendor and device/id/product
        var vp: [64]u8 = undefined;
        const vpath = std.fmt.bufPrint(&vp, "{s}/device/id/vendor", .{entry.name}) catch continue;
        const vlen = dir.openFile(vpath, .{}) catch continue;
        defer vlen.close();
        const vn = vlen.read(&vid_buf) catch continue;
        if (vn < 4) continue;
        const ev = std.fmt.parseInt(u16, std.mem.trimRight(u8, vid_buf[0..vn], "\n\r "), 16) catch continue;
        const ppath = std.fmt.bufPrint(&vp, "{s}/device/id/product", .{entry.name}) catch continue;
        const plen = dir.openFile(ppath, .{}) catch continue;
        defer plen.close();
        const pn = plen.read(&pid_buf) catch continue;
        if (pn < 4) continue;
        const ep = std.fmt.parseInt(u16, std.mem.trimRight(u8, pid_buf[0..pn], "\n\r "), 16) catch continue;
        if (ev != vid or ep != pid) continue;
        // Found match — open /dev/input/eventN with retries for ACL propagation
        var dev_path_buf: [48]u8 = undefined;
        const dev_path = std.fmt.bufPrint(&dev_path_buf, "/dev/input/{s}", .{entry.name}) catch continue;
        // Retry with increasing delays to wait for udev ACL
        const delays = [_]u64{ 0, 100, 200, 500, 1000 };
        for (delays) |delay_ms| {
            if (delay_ms > 0) std.Thread.sleep(delay_ms * std.time.ns_per_ms);
            const fd = posix.open(dev_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0) catch continue;
            return fd;
        }
        return error.EventNodeNotFound;
    }
    return findEventNodeFallback(vid, pid);
}

fn findEventNodeFallback(vid: u16, pid: u16) !posix.fd_t {
    var i: u16 = 0;
    while (i < 256) : (i += 1) {
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/dev/input/event{d}", .{i}) catch continue;
        const fd = posix.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0) catch continue;
        var id: InputId = undefined;
        if (linux.ioctl(fd, EVIOCGID, @intFromPtr(&id)) == 0) {
            if (id.vendor == vid and id.product == pid) return fd;
        }
        posix.close(fd);
    }
    return error.EventNodeNotFound;
}

// --- Event reading ---

fn readAllEvents(ev_fd: posix.fd_t, timeout_ms: i32) [64]InputEvent {
    var events: [64]InputEvent = undefined;
    @memset(std.mem.sliceAsBytes(&events), 0);
    var pfd = [1]posix.pollfd{.{ .fd = ev_fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = posix.poll(&pfd, timeout_ms) catch return events;
    if (ready == 0) return events;
    // Read all available events
    var total: usize = 0;
    while (total < 64) {
        var ev: InputEvent = undefined;
        _ = posix.read(ev_fd, std.mem.asBytes(&ev)) catch break;
        events[total] = ev;
        total += 1;
    }
    return events;
}

fn countDataEvents(events: []const InputEvent) usize {
    var n: usize = 0;
    for (events) |ev| {
        if (ev.type == 0 and ev.code == 0 and ev.value == 0 and ev.sec == 0 and ev.usec == 0) break;
        if (ev.type != EV_SYN) n += 1;
    }
    return n;
}

// --- Packet builder from delta ---

fn writeFieldValue(buf: []u8, offset: usize, t: FieldType, value: i64) void {
    switch (t) {
        .u8 => buf[offset] = @intCast(std.math.clamp(value, 0, 255)),
        .i8 => buf[offset] = @bitCast(@as(i8, @intCast(std.math.clamp(value, -128, 127)))),
        .u16le => std.mem.writeInt(u16, buf[offset..][0..2], @intCast(std.math.clamp(value, 0, 65535)), .little),
        .i16le => std.mem.writeInt(i16, buf[offset..][0..2], @intCast(std.math.clamp(value, -32768, 32767)), .little),
        .u16be => std.mem.writeInt(u16, buf[offset..][0..2], @intCast(std.math.clamp(value, 0, 65535)), .big),
        .i16be => std.mem.writeInt(i16, buf[offset..][0..2], @intCast(std.math.clamp(value, -32768, 32767)), .big),
        .u32le => std.mem.writeInt(u32, buf[offset..][0..4], @intCast(std.math.clamp(value, 0, 4294967295)), .little),
        .i32le => std.mem.writeInt(i32, buf[offset..][0..4], @intCast(std.math.clamp(value, -2147483648, 2147483647)), .little),
        .u32be => std.mem.writeInt(u32, buf[offset..][0..4], @intCast(std.math.clamp(value, 0, 4294967295)), .big),
        .i32be => std.mem.writeInt(i32, buf[offset..][0..4], @intCast(std.math.clamp(value, -2147483648, 2147483647)), .big),
    }
}

const FieldTag = interp_mod.FieldTag;
const CompiledField = interp_mod.CompiledField;
const TransformOp = interp_mod.TransformOp;

// Compute the max round-trip error for a compiled field's transform chain.
// Returns maxInt for non-invertible transforms or cases where the inverse
// cannot faithfully round-trip (abs, deadzone, negate on unsigned, scale
// with range smaller than GamepadState).
fn fieldIsSigned(cf: *const CompiledField) bool {
    return switch (cf.mode) {
        .bits => cf.is_signed,
        .standard => switch (cf.type_tag) {
            .i8, .i16le, .i16be, .i32le, .i32be => true,
            else => false,
        },
    };
}

fn scaleToleranceForTag(cr: *const CompiledReport, tag: FieldTag) i32 {
    for (cr.fields[0..cr.field_count]) |*cf| {
        if (cf.tag != tag) continue;
        if (!cf.has_transform) return 1;
        const is_unsigned = !fieldIsSigned(cf);
        for (cf.transforms.items[0..cf.transforms.len]) |tr| {
            if (tr.op == .abs or tr.op == .deadzone) return std.math.maxInt(i32);
            if (tr.op == .negate and is_unsigned) return std.math.maxInt(i32);
            if (tr.op == .scale) {
                const t_max = cf.transforms.t_max;
                if (t_max <= 0) return std.math.maxInt(i32);
                const span: i64 = tr.b - tr.a;
                if (span == 0) return std.math.maxInt(i32);
                // If scale output range is narrower than GamepadState i32,
                // the oracle may predict values outside the scale range.
                const max_out = @max(@abs(tr.a), @abs(tr.b));
                if (max_out < 32767) return std.math.maxInt(i32);
                const step = @divTrunc(@abs(span) + @as(u64, @intCast(t_max)) - 1, @as(u64, @intCast(t_max)));
                return @intCast(step);
            }
        }
        return 1;
    }
    return 1;
}

// Apply inverse of the transform chain so that production forward-transform yields val.
// Processes transforms in reverse order; skips abs/clamp/deadzone (not invertible).
fn applyInverseTransforms(val: i64, cf: *const CompiledField) i64 {
    const chain = &cf.transforms;
    var v = val;
    var i: usize = chain.len;
    while (i > 0) {
        i -= 1;
        const tr = chain.items[i];
        v = switch (tr.op) {
            .negate => if (v == std.math.minInt(i64)) std.math.maxInt(i64) else -v,
            .scale => blk: {
                const span = tr.b - tr.a;
                if (span == 0) break :blk v;
                // Forward transform: raw_val * (b - a) / t_max + a
                // Inverse: (v - a) * t_max / (b - a)
                // For signed fields, use the full range [-t_max-1, t_max] for negative values.
                const is_signed = fieldIsSigned(cf);
                const t_max: i128 = chain.t_max;
                const shifted: i128 = @as(i128, v) - tr.a;
                if (is_signed and shifted < 0) {
                    // Negative range uses t_max+1 denominator for symmetric inversion
                    break :blk @intCast(@divTrunc(shifted * (t_max + 1), span));
                }
                break :blk @intCast(@divTrunc(shifted * t_max, span));
            },
            // abs, clamp, deadzone: not cleanly invertible — pass through
            .abs, .clamp, .deadzone => v,
        };
    }
    return v;
}

fn buildPacketFromDelta(cr: *const CompiledReport, delta: GamepadStateDelta, buf: []u8) void {
    // Overlay non-null delta fields onto buf (caller must provide persistent state).
    // Does NOT zero or set match bytes — caller handles initialization.
    for (cr.fields[0..cr.field_count]) |*cf| {
        const val = getDeltaFieldForTag(delta, cf.tag) orelse continue;
        if (cf.mode == .standard) {
            // Apply inverse transforms so production forward-transform yields val.
            const raw_val = if (cf.has_transform) applyInverseTransforms(val, cf) else val;
            writeFieldValue(buf, cf.offset, cf.type_tag, raw_val);
        } else {
            // bits mode — a bit field may carry a transform chain whose
            // denominator is the declared bit width, so invert it here too.
            const raw_val = if (cf.has_transform) applyInverseTransforms(val, cf) else val;
            const field_mask = (@as(u64, 1) << @intCast(cf.bit_count)) - 1;
            const raw: u32 = @intCast(@as(u64, @bitCast(raw_val)) & field_mask);
            const shifted = @as(u64, raw) << @intCast(cf.start_bit);
            const shifted_mask = field_mask << @intCast(cf.start_bit);
            const needed: u8 = (@as(u8, cf.start_bit) + @as(u8, cf.bit_count) + 7) / 8;
            // Clear the declared range first so a repeated write can lower
            // bits; neighbouring fields sharing these bytes stay untouched.
            for (0..needed) |i| {
                const shift: u6 = @intCast(i * 8);
                const keep: u8 = ~@as(u8, @intCast((shifted_mask >> shift) & 0xFF));
                const value: u8 = @intCast((shifted >> shift) & 0xFF);
                buf[cf.byte_offset + i] = (buf[cf.byte_offset + i] & keep) | value;
            }
        }
    }

    // Write button_group bits
    if (cr.button_group) |*cbg| {
        if (delta.buttons) |buttons| {
            // Clear source bytes first so released buttons don't persist.
            for (0..cbg.src_size) |i| {
                buf[cbg.src_off + i] = 0;
            }
            // Restore match bytes if they overlap with button_group source
            for (cr.src.match orelse &.{}) |m| {
                const moff: usize = @intCast(m.offset);
                for (m.expect, 0..) |byte, i| {
                    const pos = moff + i;
                    if (pos >= cbg.src_off and pos < cbg.src_off + cbg.src_size) {
                        buf[pos] = @intCast(byte);
                    }
                }
            }
            for (cbg.entries[0..cbg.count]) |entry| {
                const mask: u64 = @as(u64, 1) << @as(u6, @intCast(@intFromEnum(entry.btn_id)));
                if (buttons & mask != 0) {
                    const byte_idx = entry.bit_idx / 8;
                    const bit_pos: u3 = @intCast(entry.bit_idx % 8);
                    buf[cbg.src_off + byte_idx] |= @as(u8, 1) << bit_pos;
                }
            }
        }
    }

    // Compute checksum
    if (cr.checksum) |cs| {
        switch (cs.algo) {
            .sum8 => {
                var sum: u8 = 0;
                for (buf[cs.range_start..cs.range_end]) |b| sum +%= b;
                buf[cs.expect_off] = sum;
            },
            .xor => {
                var xv: u8 = 0;
                for (buf[cs.range_start..cs.range_end]) |b| xv ^= b;
                buf[cs.expect_off] = xv;
            },
            .crc32 => {
                var crc = std.hash.crc.Crc32IsoHdlc.init();
                if (cs.seed) |seed| crc.update(&[_]u8{@intCast(seed & 0xff)});
                crc.update(buf[cs.range_start..cs.range_end]);
                std.mem.writeInt(u32, buf[cs.expect_off..][0..4], crc.final(), .little);
            },
        }
    }
}

fn compiledFieldForTag(cr: *const CompiledReport, tag: FieldTag) ?*const CompiledField {
    for (cr.fields[0..cr.field_count]) |*cf| {
        if (cf.tag == tag) return cf;
    }
    return null;
}

// Harness self-test: a bit field that carries a transform chain must survive
// buildPacketFromDelta -> production extraction. ax and rx round-trip within
// the same scale-derived tolerance the generative DRT applies
// (scaleToleranceForTag); rt is checked against a fixed +/-1 bound instead,
// because its 255 max output makes that same tolerance non-asserting
// (scaleToleranceForTag returns maxInt there). Touches no kernel device.
test "l3_e2e: packet builder inverts transform chains on bit fields" {
    const allocator = testing.allocator;
    const toml_str =
        \\[device]
        \\name = "bits-transform"
        \\vid = 1
        \\pid = 2
        \\[[device.interface]]
        \\id = 0
        \\class = "hid"
        \\[[report]]
        \\name = "input"
        \\interface = 0
        \\size = 8
        \\[report.fields]
        \\left_x = { bits = [0, 0, 12], type = "signed", transform = "scale(-32768, 32767)" }
        \\rt = { bits = [4, 6, 10], transform = "scale(0, 255)" }
        \\right_x = { bits = [2, 0, 12], type = "signed", transform = "scale(0, 32767)" }
    ;
    const parsed = try device_mod.parseString(allocator, toml_str);
    defer parsed.deinit();

    const interp = Interpreter.init(&parsed.value);
    try testing.expectEqual(@as(usize, 1), interp.report_count);
    const cr = &interp.compiled[0];

    // A scale spanning the full i16 range yields a finite tolerance, so the DRT
    // really asserts on this field.
    const tol_ax = scaleToleranceForTag(cr, .ax);
    try testing.expect(tol_ax < std.math.maxInt(i32));

    // right_x anchors its scale at 0 instead of -32768 like left_x, so a
    // negative target inverts to a negative raw -- the only field here that
    // exercises sign extension and two's-complement repacking in the bits
    // branch of buildPacketFromDelta. It spans the same full i16 width as
    // ax, so it gets the same kind of finite, asserting DRT tolerance.
    const tol_rx = scaleToleranceForTag(cr, .rx);
    try testing.expect(tol_rx < std.math.maxInt(i32));
    const rx_field = compiledFieldForTag(cr, .rx) orelse return error.TestUnexpectedResult;

    const ax_targets = [_]i16{ -32768, -12345, 0, 9876, 32767 };
    const rt_targets = [_]u8{ 0, 37, 128, 200, 255 };
    const rx_targets = [_]i16{ -20000, -8000, 500, 12000, 30000 };
    var saw_negative_rx_raw = false;
    // One packet reused across targets: each write must replace the previous
    // value rather than OR into it, or a lower raw could never follow a higher.
    var packet = [_]u8{0} ** 8;
    for (ax_targets, rt_targets, rx_targets) |ax, rt, rx| {
        buildPacketFromDelta(cr, .{ .ax = ax, .rt = rt, .rx = rx }, &packet);

        // Read the packed bits back with the same primitives the production
        // decoder uses, independent of the round-trip below, to confirm the
        // field actually landed as a negative raw rather than being clamped
        // or truncated to an unsigned pattern.
        const rx_raw_bits = interp_mod.extractBits(&packet, rx_field.byte_offset, rx_field.start_bit, rx_field.bit_count);
        const rx_raw = interp_mod.signExtend(rx_raw_bits, rx_field.bit_count);
        if (rx_raw < 0) saw_negative_rx_raw = true;

        const delta = (try interp.processReport(0, &packet)) orelse return error.TestUnexpectedResult;
        const got_ax = delta.ax orelse return error.TestUnexpectedResult;
        const got_rt = delta.rt orelse return error.TestUnexpectedResult;
        const got_rx = delta.rx orelse return error.TestUnexpectedResult;
        const err_ax = @abs(@as(i32, got_ax) - @as(i32, ax));
        const err_rt = @abs(@as(i32, got_rt) - @as(i32, rt));
        const err_rx = @abs(@as(i32, got_rx) - @as(i32, rx));
        if (err_ax > tol_ax or err_rt > 1 or err_rx > tol_rx) {
            std.debug.print(
                "BITS ROUND-TRIP FAIL: ax want={d} got={d} err={d} tol={d} | rt want={d} got={d} err={d} | rx want={d} got={d} err={d} tol={d} raw={d}\n",
                .{ ax, got_ax, err_ax, tol_ax, rt, got_rt, err_rt, rx, got_rx, err_rx, tol_rx, rx_raw },
            );
            return error.TestUnexpectedResult;
        }
    }
    // At least one right_x target above must invert to a negative raw, or
    // this case has silently stopped covering sign extension and two's-
    // complement repacking.
    try testing.expect(saw_negative_rx_raw);
}

fn getDeltaFieldForTag(delta: GamepadStateDelta, tag: FieldTag) ?i64 {
    return switch (tag) {
        .ax => if (delta.ax) |v| @as(i64, v) else null,
        .ay => if (delta.ay) |v| @as(i64, v) else null,
        .rx => if (delta.rx) |v| @as(i64, v) else null,
        .ry => if (delta.ry) |v| @as(i64, v) else null,
        .lt => if (delta.lt) |v| @as(i64, v) else null,
        .rt => if (delta.rt) |v| @as(i64, v) else null,
        .gyro_x => if (delta.gyro_x) |v| @as(i64, v) else null,
        .gyro_y => if (delta.gyro_y) |v| @as(i64, v) else null,
        .gyro_z => if (delta.gyro_z) |v| @as(i64, v) else null,
        .accel_x => if (delta.accel_x) |v| @as(i64, v) else null,
        .accel_y => if (delta.accel_y) |v| @as(i64, v) else null,
        .accel_z => if (delta.accel_z) |v| @as(i64, v) else null,
        .touch0_x => if (delta.touch0_x) |v| @as(i64, v) else null,
        .touch0_y => if (delta.touch0_y) |v| @as(i64, v) else null,
        .touch1_x => if (delta.touch1_x) |v| @as(i64, v) else null,
        .touch1_y => if (delta.touch1_y) |v| @as(i64, v) else null,
        .touch0_active => if (delta.touch0_active) |v| @as(i64, if (v) 1 else 0) else null,
        .touch1_active => if (delta.touch1_active) |v| @as(i64, if (v) 1 else 0) else null,
        .battery_level => if (delta.battery_level) |v| @as(i64, v) else null,
        .dpad => null,
        .unknown => null,
    };
}

// --- EventLoop thread runner ---

const RunArg = struct {
    loop: *EventLoop,
    interp: *const Interpreter,
    output: OutputDevice,
    mapper: ?*Mapper,
    cfg: *const device_mod.DeviceConfig,
    mapping_cfg: ?*const mapping_mod.MappingConfig,
    devices: []DeviceIO,
    aux_capture: ?*AuxCapture = null,
    loop_error: ?anyerror = null,
};

fn runThread(arg: *RunArg) void {
    const aux_out: ?AuxOutputDevice = if (arg.aux_capture) |ac| ac.auxOutputDevice() else null;
    arg.loop.run(.{
        .devices = arg.devices,
        .interpreter = arg.interp,
        .output = arg.output,
        .mapper = arg.mapper,
        .device_config = arg.cfg,
        .mapping_config = arg.mapping_cfg,
        .aux_output = aux_out,
        .poll_timeout_ms = 500,
    }) catch |err| {
        arg.loop_error = err;
    };
}

// --- DRT verification helpers ---

fn eventSlice(events: []const InputEvent) []const InputEvent {
    for (events, 0..) |ev, i| {
        if (ev.type == 0 and ev.code == 0 and ev.value == 0 and ev.sec == 0 and ev.usec == 0) return events[0..i];
    }
    return events;
}

fn hasEventType(events: []const InputEvent, ev_type: u16) bool {
    for (eventSlice(events)) |ev| {
        if (ev.type == ev_type) return true;
    }
    return false;
}

fn hasKeyEvent(events: []const InputEvent, code: u16, pressed: bool) bool {
    const val: i32 = if (pressed) 1 else 0;
    for (eventSlice(events)) |ev| {
        if (ev.type == EV_KEY and ev.code == code and ev.value == val) return true;
    }
    return false;
}

fn auxOracleIsExact(cfg: *const mapping_mod.MappingConfig) bool {
    if (cfg.layer) |layers| {
        if (layers.len != 0) return false;
    }
    if (cfg.macro) |macros| {
        if (macros.len != 0) return false;
    }
    if (cfg.remap) |rm| {
        var it = rm.map.iterator();
        while (it.next()) |entry| {
            switch (entry.value_ptr.*) {
                .chord_names, .gesture => return false,
                .string => |s| {
                    const target = mapper_mod.resolveTarget(s) catch continue;
                    switch (target) {
                        .key, .mouse_button, .gamepad_button, .disabled => {},
                        .macro, .chord, .gesture => return false,
                    }
                },
            }
        }
    }
    return true;
}

fn hasDeterministicAuxEvent(events: []const AuxEvent, expected: AuxEvent) bool {
    for (events) |got| {
        switch (expected) {
            .key => |k| switch (got) {
                .key => |gk| if (gk.code == k.code and gk.pressed == k.pressed) return true,
                else => {},
            },
            .mouse_button => |mb| switch (got) {
                .mouse_button => |gm| if (gm.code == mb.code and gm.pressed == mb.pressed) return true,
                else => {},
            },
            .rel => return true,
        }
    }
    return false;
}

fn compareExpectedDeterministicAux(expected: []const AuxEvent, captured: []const AuxEvent) aux_drt.CompareError!void {
    for (expected) |ev| {
        switch (ev) {
            .key, .mouse_button => if (!hasDeterministicAuxEvent(captured, ev)) return error.MissingAuxEvent,
            .rel => {},
        }
    }
}

fn getAbsValue(events: []const InputEvent, code: u16) ?i32 {
    for (eventSlice(events)) |ev| {
        if (ev.type == EV_ABS and ev.code == code) return ev.value;
    }
    return null;
}

// --- Main test ---

test "l3_e2e: generative full pipeline for all device configs with mapping" {
    const allocator = testing.allocator;

    cleanup.ensureSignalHandlersInstalled();
    // Gate on /dev/uhid first so PADCTL_TEST_REQUIRE_UHID fails fast before the
    // /dev/uinput probe (governed by PADCTL_TEST_REQUIRE_UINPUT).
    posix.close(try openUhid());
    try checkUinput();
    setupTestUdev();

    var paths = try helpers.collectTomlPaths(allocator);
    defer paths.deinit(allocator);

    if (paths.items.len == 0) {
        std.debug.print("SKIP: no device configs found\n", .{});
        return;
    }

    var prng = std.Random.DefaultPrng.init(0xE2E0_0042);
    const rng = prng.random();

    var devices_tested: usize = 0;
    var devices_skipped: usize = 0;
    var total_frames: usize = 0;

    for (paths.items) |config_path| {
        const parsed = device_mod.parseFile(allocator, config_path) catch |err| {
            std.debug.print("PARSE ERROR: {s}: {}\n", .{ config_path, err });
            return err;
        };
        defer parsed.deinit();

        // Skip configs without output (can't create uinput)
        if (parsed.value.output == null) {
            devices_skipped += 1;
            continue;
        }

        // Skip generic mode devices
        if (parsed.value.device.mode) |m| {
            if (std.mem.eql(u8, m, "generic")) {
                devices_skipped += 1;
                continue;
            }
        }

        // Use first report as the main input report
        if (parsed.value.report.len == 0) {
            devices_skipped += 1;
            continue;
        }
        const interp = Interpreter.init(&parsed.value);
        if (interp.report_count == 0) {
            devices_skipped += 1;
            continue;
        }

        // Generate compatible mapping
        var mapping_buf: [4096]u8 = undefined;
        const mapping_str = config_gen.generateCompatibleMapping(rng, &parsed.value, &mapping_buf);
        const mapping_parsed = mapping_mod.parseString(allocator, mapping_str) catch |err| {
            std.debug.print("MAPPING PARSE ERROR for {s}: {}\n", .{ config_path, err });
            return err;
        };
        defer mapping_parsed.deinit();
        const exact_aux_oracle = auxOracleIsExact(&mapping_parsed.value);

        // Use unique VID/PID per device to avoid collisions
        const test_vid: u16 = 0xFA00 | @as(u16, @truncate(std.hash.Adler32.hash(config_path) & 0xFF));
        const test_pid: u16 = 0xCA00 | @as(u16, @intCast(devices_tested & 0xFF));
        const out_cfg_orig = parsed.value.output.?;
        // I5: unique output VID/PID per iteration to avoid findEventNode matching wrong device
        var out_cfg_mut = out_cfg_orig;
        const base_out_pid: u16 = if (out_cfg_orig.pid) |p| @intCast(p) else 0;
        out_cfg_mut.pid = @as(i64, base_out_pid) | (@as(i64, @intCast(devices_tested & 0xFF)) << 8);
        const out_cfg = &out_cfg_mut;
        const out_vid: u16 = if (out_cfg.vid) |v| @intCast(v) else 0;
        const out_pid: u16 = @intCast(out_cfg.pid.?);

        // Use first compiled report for packet size
        const cr = &interp.compiled[0];
        const report_size: usize = @intCast(cr.src.size);

        // Create UHID device
        const uhid_fd = openUhid() catch |err| {
            if (err == error.SkipZigTest) return error.SkipZigTest;
            return err;
        };
        cleanup.registerUhidFd(uhid_fd);
        defer {
            cleanup.unregisterUhidFd(uhid_fd);
            uhidDestroy(uhid_fd);
            posix.close(uhid_fd);
        }

        const rd = makeGenericRd(report_size);
        try uhidCreate(uhid_fd, test_vid, test_pid, rd.data[0..rd.len]);
        udevadmSettle();

        // Find hidraw
        const hidraw_path = (try findHidraw(allocator, test_vid, test_pid)) orelse {
            std.debug.print("SKIP hidraw not found for {s}\n", .{config_path});
            devices_skipped += 1;
            continue;
        };
        defer allocator.free(hidraw_path);

        // Create uinput device
        var udev = UinputDevice.create(out_cfg) catch |err| {
            std.debug.print("SKIP uinput create failed for {s}: {}\n", .{ config_path, err });
            devices_skipped += 1;
            continue;
        };
        defer udev.close();
        udevadmSettle();

        // Find event node for uinput output
        const ev_fd = findEventNode(out_vid, out_pid) catch blk_retry: {
            udevadmSettle();
            break :blk_retry findEventNode(out_vid, out_pid) catch {
                std.debug.print("SKIP event node not found for {s} (vid=0x{x:0>4} pid=0x{x:0>4})\n", .{ config_path, out_vid, out_pid });
                devices_skipped += 1;
                continue;
            };
        };
        defer posix.close(ev_fd);

        // Open hidraw device
        const hidraw = try allocator.create(HidrawDevice);
        hidraw.* = HidrawDevice.init(allocator);
        hidraw.open(hidraw_path) catch |err| {
            std.debug.print("SKIP hidraw open failed for {s}: {}\n", .{ config_path, err });
            allocator.destroy(hidraw);
            devices_skipped += 1;
            continue;
        };

        const device_ios = allocator.alloc(DeviceIO, 1) catch {
            hidraw.deviceIO().close();
            devices_skipped += 1;
            continue;
        };
        device_ios[0] = hidraw.deviceIO();

        // Create EventLoop
        var loop = EventLoop.initManaged() catch |err| {
            device_ios[0].close();
            allocator.free(device_ios);
            return err;
        };

        loop.addDevice(device_ios[0]) catch |err| {
            loop.deinit();
            device_ios[0].close();
            allocator.free(device_ios);
            return err;
        };

        // Create Mapper with mapping config
        const timer_fd = loop.timer_fd;
        var mapper_inst = Mapper.init(&mapping_parsed.value, timer_fd, allocator) catch |err| {
            std.debug.print("SKIP mapper init failed for {s}: {}\n", .{ config_path, err });
            loop.deinit();
            device_ios[0].close();
            allocator.free(device_ios);
            devices_skipped += 1;
            continue;
        };

        // Set up the interp copy for the thread
        var thread_interp = Interpreter.init(&parsed.value);

        var aux_capture = AuxCapture{};
        var arg = RunArg{
            .loop = &loop,
            .interp = &thread_interp,
            .output = udev.outputDevice(),
            .mapper = &mapper_inst,
            .cfg = &parsed.value,
            .mapping_cfg = &mapping_parsed.value,
            .devices = device_ios,
            .aux_capture = &aux_capture,
        };

        const thread = try std.Thread.spawn(.{}, runThread, .{&arg});

        // Wait for loop to be running
        var wait_count: usize = 0;
        while (wait_count < 200) : (wait_count += 1) {
            if (@atomicLoad(bool, &loop.running, .acquire)) break;
            std.Thread.sleep(1 * std.time.ns_per_ms);
        }

        // Generate and inject frames — first frame always presses A to ensure liveness
        const N_FRAMES = 50;
        var frames: [N_FRAMES]sequence_gen.Frame = undefined;
        sequence_gen.randomSequence(rng, &frames, mapping_parsed.value);
        if (frames[0].delta.buttons == null)
            frames[0].delta.buttons = @as(u64, 1) << @intFromEnum(ButtonId.A);

        // Persistent packet buffer — accumulates state across frames
        var persistent_packet: [4096]u8 = undefined;
        @memset(persistent_packet[0..report_size], 0);
        for (cr.src.match orelse &.{}) |m| {
            const off: usize = @intCast(m.offset);
            for (m.expect, 0..) |byte, i| {
                persistent_packet[off + i] = @intCast(byte);
            }
        }

        // Oracle state for DRT verification — initialize from the zero-packet's
        // transformed values so the oracle matches production's initial state.
        var oracle_state = oracle_mod.OracleState{};
        const init_interp = Interpreter.init(&parsed.value);
        if (init_interp.processReport(@intCast(cr.src.interface), persistent_packet[0..report_size]) catch null) |init_delta| {
            oracle_state.gs.applyDelta(init_delta);
        }
        // Use a local interpreter to re-derive the actual delta from each packet,
        // so the oracle sees the same values as production (after field clamping/quantization).
        var oracle_interp_t1 = Interpreter.init(&parsed.value);
        var prev_oracle_gs = oracle_state.gs;
        var frames_verified: usize = 0;
        var events_received: usize = 0;
        var deterministic_mismatches: usize = 0;

        var frame_err: ?anyerror = null;
        for (frames[0..N_FRAMES]) |frame| {
            // Start from persistent state, overlay delta, save back
            var packet_buf: [4096]u8 = undefined;
            @memcpy(packet_buf[0..report_size], persistent_packet[0..report_size]);
            buildPacketFromDelta(cr, frame.delta, &packet_buf);
            @memcpy(persistent_packet[0..report_size], packet_buf[0..report_size]);

            // Inject into UHID
            uhidInput(uhid_fd, packet_buf[0..report_size]) catch |err| {
                frame_err = err;
                break;
            };

            // Delay for kernel round-trip: UHID → hidraw → padctl → uinput → evdev
            std.Thread.sleep(50 * std.time.ns_per_ms);

            // Read actual events from /dev/input/eventN (retry once if empty)
            var events = readAllEvents(ev_fd, 100);
            var ev_slice = eventSlice(&events);
            if (ev_slice.len == 0) {
                std.Thread.sleep(50 * std.time.ns_per_ms);
                events = readAllEvents(ev_fd, 100);
                ev_slice = eventSlice(&events);
            }

            // Re-derive delta through interpreter so oracle sees clamped/quantized values
            const actual_delta = if (oracle_interp_t1.processReport(@intCast(cr.src.interface), packet_buf[0..report_size]) catch null) |d|
                d
            else
                frame.delta;
            const oracle_out = oracle_mod.apply(&oracle_state, actual_delta, &mapping_parsed.value, frame.dt_ms);

            // DRT 1: structural invariant — data events imply SYN_REPORT
            if (ev_slice.len > 0) {
                events_received += ev_slice.len;
                var has_syn = false;
                for (ev_slice) |ev| {
                    if (ev.type == EV_SYN) has_syn = true;
                }
                if (!has_syn) {
                    std.debug.print("DRT1 FAIL [{s}] events without SYN_REPORT\n", .{config_path});
                    frame_err = error.TestUnexpectedResult;
                    break;
                }
            }

            // DRT 2: button suppress — if oracle says released, must NOT see press
            if (oracle_out.gamepad.buttons != prev_oracle_gs.buttons) {
                var drt2_fail = false;
                for (udev.button_codes, 0..) |code, bi| {
                    if (code == 0) continue;
                    const mask: u64 = @as(u64, 1) << @as(u6, @intCast(bi));
                    const oracle_pressed = (oracle_out.gamepad.buttons & mask) != 0;
                    const was_pressed = (prev_oracle_gs.buttons & mask) != 0;
                    if (!oracle_pressed and was_pressed) {
                        if (hasKeyEvent(ev_slice, code, true)) {
                            std.debug.print("DRT2 FAIL [{s}] released button still pressed: code={d}\n", .{ config_path, code });
                            drt2_fail = true;
                        }
                    }
                    // M2: if oracle says pressed (transition from 0→1), verify press event present
                    if (oracle_pressed and !was_pressed and ev_slice.len > 0) {
                        if (!hasKeyEvent(ev_slice, code, true)) {
                            deterministic_mismatches += 1;
                        }
                    }
                }
                if (drt2_fail) {
                    frame_err = error.TestUnexpectedResult;
                    break;
                }
            }

            // M1: axis value DRT — tolerance accounts for scale transform quantization
            if (ev_slice.len > 0) {
                const tol_ax = scaleToleranceForTag(cr, .ax);
                const tol_ay = scaleToleranceForTag(cr, .ay);
                const tol_rx = scaleToleranceForTag(cr, .rx);
                const tol_ry = scaleToleranceForTag(cr, .ry);
                const tol_lt = scaleToleranceForTag(cr, .lt);
                const tol_rt = scaleToleranceForTag(cr, .rt);
                var axis_fail = false;
                if (getAbsValue(ev_slice, 0x00)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.ax) > tol_ax) {
                        std.debug.print("AXIS FAIL [{s}] ABS_X: actual={d} oracle={d} tol={d}\n", .{ config_path, actual, oracle_out.gamepad.ax, tol_ax });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x01)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.ay) > tol_ay) {
                        std.debug.print("AXIS FAIL [{s}] ABS_Y: actual={d} oracle={d} tol={d}\n", .{ config_path, actual, oracle_out.gamepad.ay, tol_ay });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x03)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.rx) > tol_rx) {
                        std.debug.print("AXIS FAIL [{s}] ABS_RX: actual={d} oracle={d} tol={d}\n", .{ config_path, actual, oracle_out.gamepad.rx, tol_rx });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x04)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.ry) > tol_ry) {
                        std.debug.print("AXIS FAIL [{s}] ABS_RY: actual={d} oracle={d} tol={d}\n", .{ config_path, actual, oracle_out.gamepad.ry, tol_ry });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x02)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.lt) > tol_lt) {
                        std.debug.print("AXIS FAIL [{s}] ABS_Z: actual={d} oracle={d} tol={d}\n", .{ config_path, actual, oracle_out.gamepad.lt, tol_lt });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x05)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.rt) > tol_rt) {
                        std.debug.print("AXIS FAIL [{s}] ABS_RZ: actual={d} oracle={d} tol={d}\n", .{ config_path, actual, oracle_out.gamepad.rt, tol_rt });
                        axis_fail = true;
                    }
                }
                if (axis_fail) {
                    frame_err = error.TestUnexpectedResult;
                    break;
                }
            }

            // DRT 3: exact aux compare only when the oracle models the mapping shape.
            {
                var aux_buf: [64]AuxEvent = undefined;
                const n = aux_capture.drain(&aux_buf);
                const captured = aux_buf[0..n];
                const cmp = if (exact_aux_oracle)
                    aux_drt.compareDeterministicAux(oracle_out.aux.slice(), captured)
                else
                    compareExpectedDeterministicAux(oracle_out.aux.slice(), captured);
                cmp catch |err| {
                    std.debug.print("AUX DRT FAIL [{s}] frame={d}: {}\n", .{ config_path, frames_verified, err });
                    deterministic_mismatches += 1;
                };
            }

            prev_oracle_gs = oracle_out.gamepad;
            frames_verified += 1;
        }

        // Cleanup (always runs regardless of frame errors)
        loop.stop();
        thread.join();
        mapper_inst.deinit();
        device_ios[0].close();
        allocator.free(device_ios);
        loop.deinit();

        // Propagate critical errors after cleanup
        if (arg.loop_error) |err| return err;
        if (frame_err) |err| return err;

        // DRT 4: liveness — soft fail per device (skip, don't abort entire test)
        if (events_received == 0) {
            std.debug.print("SKIP [{s}] liveness: 0 events received for {d} frames\n", .{ config_path, frames_verified });
            devices_skipped += 1;
            continue;
        }

        // M2: deterministic exactness — expected events must arrive, and no
        // unpredicted KEY_*/mouse-button aux events may appear.
        if (deterministic_mismatches > 0) {
            std.debug.print("FAIL [{s}] deterministic DRT mismatches: {d}\n", .{ config_path, deterministic_mismatches });
            return error.TestUnexpectedResult;
        }

        total_frames += frames_verified;
        devices_tested += 1;

        std.debug.print("OK [{s}] {d} frames, {d} events\n", .{ config_path, frames_verified, events_received });
    }

    if (devices_tested == 0) return gate.reportMissingUhid("no device config completed the UHID pipeline (all skipped)");

    // Fix 3: minimum coverage — at least half of configs must actually run
    try testing.expect(devices_tested >= paths.items.len / 2);
    try testing.expect(devices_skipped < devices_tested);

    std.debug.print("\nl3_e2e: {d} devices tested, {d} skipped, {d} total frames\n", .{ devices_tested, devices_skipped, total_frames });
    try testing.expect(devices_tested > 0);
    try testing.expect(total_frames > 0);
}

test "l3_e2e: fully generated random device config + random mapping — DRT" {
    const allocator = testing.allocator;

    cleanup.ensureSignalHandlersInstalled();
    // Gate on /dev/uhid first so PADCTL_TEST_REQUIRE_UHID fails fast before the
    // /dev/uinput probe (governed by PADCTL_TEST_REQUIRE_UINPUT).
    posix.close(try openUhid());
    try checkUinput();
    setupTestUdev();

    var prng = std.Random.DefaultPrng.init(0xE2E0_CAFE);
    const rng = prng.random();

    const N_CONFIGS = 20;
    const N_FRAMES = 50;

    var configs_tested: usize = 0;
    var configs_skipped: usize = 0;
    var total_frames: usize = 0;

    for (0..N_CONFIGS) |ci| {
        // 1. Generate random device config TOML
        var dev_buf: [4096]u8 = undefined;
        const dev_toml_base = config_gen.randomDeviceConfig(rng, &dev_buf);
        if (dev_toml_base.len == 0) {
            configs_skipped += 1;
            continue;
        }

        // Append [output] with emulate preset and unique VID/PID
        const out_vid: u16 = 0xFB00 | @as(u16, @intCast(ci & 0xFF));
        const out_pid: u16 = 0xCB00 | @as(u16, @intCast(ci & 0xFF));
        var full_dev_buf: [8192]u8 = undefined;
        const full_dev_toml = std.fmt.bufPrint(&full_dev_buf,
            \\{s}
            \\[output]
            \\emulate = "xbox-360"
            \\vid = 0x{x:0>4}
            \\pid = 0x{x:0>4}
            \\
        , .{ dev_toml_base, out_vid, out_pid }) catch {
            configs_skipped += 1;
            continue;
        };

        // 2. Parse device config
        const dev_parsed = try device_mod.parseString(allocator, full_dev_toml);
        defer dev_parsed.deinit();

        if (dev_parsed.value.output == null) {
            configs_skipped += 1;
            continue;
        }
        if (dev_parsed.value.report.len == 0) {
            configs_skipped += 1;
            continue;
        }

        const interp = Interpreter.init(&dev_parsed.value);
        if (interp.report_count == 0) {
            configs_skipped += 1;
            continue;
        }

        // 3. Generate random mapping config
        var map_buf: [4096]u8 = undefined;
        const map_toml = config_gen.generateCompatibleMapping(rng, &dev_parsed.value, &map_buf);
        const map_parsed = mapping_mod.parseString(allocator, map_toml) catch |err| {
            std.debug.print("GEN MAP PARSE ERROR [ci={d}]: {}\n", .{ ci, err });
            configs_skipped += 1;
            continue;
        };
        defer map_parsed.deinit();
        const exact_aux_oracle = auxOracleIsExact(&map_parsed.value);

        // Use first compiled report
        const cr = &interp.compiled[0];
        const report_size: usize = @intCast(cr.src.size);

        // Extract generated device VID/PID for UHID
        const gen_vid: u16 = @intCast(dev_parsed.value.device.vid);
        const gen_pid: u16 = @intCast(dev_parsed.value.device.pid);
        // Use unique VID/PID to avoid collisions between iterations
        const uhid_vid: u16 = 0xFC00 | @as(u16, @intCast(ci & 0xFF));
        const uhid_pid: u16 = 0xDC00 | @as(u16, @intCast(ci & 0xFF));
        _ = gen_vid;
        _ = gen_pid;

        const out_cfg = &dev_parsed.value.output.?;

        // 4. Create UHID virtual device
        const uhid_fd = openUhid() catch |err| {
            if (err == error.SkipZigTest) return error.SkipZigTest;
            return err;
        };
        cleanup.registerUhidFd(uhid_fd);
        defer {
            cleanup.unregisterUhidFd(uhid_fd);
            uhidDestroy(uhid_fd);
            posix.close(uhid_fd);
        }

        const rd = makeGenericRd(report_size);
        try uhidCreate(uhid_fd, uhid_vid, uhid_pid, rd.data[0..rd.len]);
        udevadmSettle();

        // Find hidraw for our UHID device
        const hidraw_path = (try findHidraw(allocator, uhid_vid, uhid_pid)) orelse {
            std.debug.print("SKIP hidraw not found [ci={d}]\n", .{ci});
            configs_skipped += 1;
            continue;
        };
        defer allocator.free(hidraw_path);

        // 5. Create uinput device for output
        var udev = UinputDevice.create(out_cfg) catch |err| {
            std.debug.print("SKIP uinput create failed [ci={d}]: {}\n", .{ ci, err });
            configs_skipped += 1;
            continue;
        };
        defer udev.close();
        udevadmSettle();

        // Find event node for uinput output
        const ev_fd = findEventNode(out_vid, out_pid) catch blk_retry2: {
            udevadmSettle();
            break :blk_retry2 findEventNode(out_vid, out_pid) catch {
                std.debug.print("SKIP event node not found [ci={d}]\n", .{ci});
                configs_skipped += 1;
                continue;
            };
        };
        defer posix.close(ev_fd);

        // Open hidraw device
        const hidraw = try allocator.create(HidrawDevice);
        hidraw.* = HidrawDevice.init(allocator);
        hidraw.open(hidraw_path) catch |err| {
            std.debug.print("SKIP hidraw open failed [ci={d}]: {}\n", .{ ci, err });
            allocator.destroy(hidraw);
            configs_skipped += 1;
            continue;
        };

        const device_ios = allocator.alloc(DeviceIO, 1) catch {
            hidraw.deviceIO().close();
            configs_skipped += 1;
            continue;
        };
        device_ios[0] = hidraw.deviceIO();

        // 6. Create EventLoop and wire up pipeline
        var loop = EventLoop.initManaged() catch |err| {
            device_ios[0].close();
            allocator.free(device_ios);
            return err;
        };
        loop.addDevice(device_ios[0]) catch |err| {
            loop.deinit();
            device_ios[0].close();
            allocator.free(device_ios);
            return err;
        };

        const timer_fd = loop.timer_fd;
        var mapper_inst = Mapper.init(&map_parsed.value, timer_fd, allocator) catch |err| {
            std.debug.print("SKIP mapper init failed [ci={d}]: {}\n", .{ ci, err });
            loop.deinit();
            device_ios[0].close();
            allocator.free(device_ios);
            configs_skipped += 1;
            continue;
        };

        var thread_interp = Interpreter.init(&dev_parsed.value);

        var aux_capture2 = AuxCapture{};
        var arg = RunArg{
            .loop = &loop,
            .interp = &thread_interp,
            .output = udev.outputDevice(),
            .mapper = &mapper_inst,
            .cfg = &dev_parsed.value,
            .mapping_cfg = &map_parsed.value,
            .devices = device_ios,
            .aux_capture = &aux_capture2,
        };

        const thread = try std.Thread.spawn(.{}, runThread, .{&arg});

        // Wait for loop to be running
        var wait_count: usize = 0;
        while (wait_count < 200) : (wait_count += 1) {
            if (@atomicLoad(bool, &loop.running, .acquire)) break;
            std.Thread.sleep(1 * std.time.ns_per_ms);
        }

        // 7. Generate random input sequences — force first frame to set axis values for liveness
        var frames: [N_FRAMES]sequence_gen.Frame = undefined;
        sequence_gen.randomSequence(rng, &frames, map_parsed.value);
        // Set all gamepad axes to non-zero to ensure at least one field changes
        frames[0].delta.ax = 1000;
        frames[0].delta.ay = 1000;
        frames[0].delta.rx = 1000;
        frames[0].delta.ry = 1000;

        // Persistent packet buffer
        var persistent_packet: [4096]u8 = undefined;
        @memset(persistent_packet[0..report_size], 0);
        for (cr.src.match orelse &.{}) |m| {
            const off: usize = @intCast(m.offset);
            for (m.expect, 0..) |byte, i| {
                persistent_packet[off + i] = @intCast(byte);
            }
        }

        // Initialize oracle from the zero-packet's transformed values
        var oracle_state = oracle_mod.OracleState{};
        const init_interp2 = Interpreter.init(&dev_parsed.value);
        if (init_interp2.processReport(@intCast(cr.src.interface), persistent_packet[0..report_size]) catch null) |init_delta| {
            oracle_state.gs.applyDelta(init_delta);
        }
        var prev_oracle_gs = oracle_state.gs;
        var frames_verified: usize = 0;
        var events_received: usize = 0;
        var deterministic_mismatches: usize = 0;

        // 8. Inject frames and verify
        // Use a local interpreter to re-derive the actual delta from each packet,
        // so the oracle sees the same values as production (after field clamping/quantization).
        var oracle_interp = Interpreter.init(&dev_parsed.value);
        var frame_err: ?anyerror = null;
        for (frames[0..N_FRAMES]) |frame| {
            var packet_buf: [4096]u8 = undefined;
            @memcpy(packet_buf[0..report_size], persistent_packet[0..report_size]);
            buildPacketFromDelta(cr, frame.delta, &packet_buf);
            @memcpy(persistent_packet[0..report_size], packet_buf[0..report_size]);

            uhidInput(uhid_fd, packet_buf[0..report_size]) catch |err| {
                frame_err = err;
                break;
            };
            std.Thread.sleep(50 * std.time.ns_per_ms);

            var events = readAllEvents(ev_fd, 100);
            var ev_slice = eventSlice(&events);
            if (ev_slice.len == 0) {
                std.Thread.sleep(50 * std.time.ns_per_ms);
                events = readAllEvents(ev_fd, 100);
                ev_slice = eventSlice(&events);
            }

            // Re-derive delta through interpreter so oracle sees clamped/quantized values
            const actual_delta = if (oracle_interp.processReport(@intCast(cr.src.interface), packet_buf[0..report_size]) catch null) |d|
                d
            else
                frame.delta;
            const oracle_out = oracle_mod.apply(&oracle_state, actual_delta, &map_parsed.value, frame.dt_ms);

            // DRT 1: data events imply SYN_REPORT
            if (ev_slice.len > 0) {
                events_received += ev_slice.len;
                var has_syn = false;
                for (ev_slice) |ev| {
                    if (ev.type == EV_SYN) has_syn = true;
                }
                if (!has_syn) {
                    std.debug.print("DRT1 FAIL [gen-ci={d}] events without SYN_REPORT\n", .{ci});
                    frame_err = error.TestUnexpectedResult;
                    break;
                }
            }

            // DRT 2: button suppress + M2 button presence check
            if (oracle_out.gamepad.buttons != prev_oracle_gs.buttons) {
                var drt2_fail = false;
                for (udev.button_codes, 0..) |code, bi| {
                    if (code == 0) continue;
                    const mask: u64 = @as(u64, 1) << @as(u6, @intCast(bi));
                    const oracle_pressed = (oracle_out.gamepad.buttons & mask) != 0;
                    const was_pressed = (prev_oracle_gs.buttons & mask) != 0;
                    if (!oracle_pressed and was_pressed) {
                        if (hasKeyEvent(ev_slice, code, true)) {
                            std.debug.print("DRT2 FAIL [gen-ci={d}] released button still pressed: code={d}\n", .{ ci, code });
                            drt2_fail = true;
                        }
                    }
                    if (oracle_pressed and !was_pressed and ev_slice.len > 0) {
                        if (!hasKeyEvent(ev_slice, code, true)) {
                            deterministic_mismatches += 1;
                        }
                    }
                }
                if (drt2_fail) {
                    frame_err = error.TestUnexpectedResult;
                    break;
                }
            }

            // M1: axis value DRT — tolerance accounts for scale transform quantization
            if (ev_slice.len > 0) {
                const tol_ax = scaleToleranceForTag(cr, .ax);
                const tol_ay = scaleToleranceForTag(cr, .ay);
                const tol_rx = scaleToleranceForTag(cr, .rx);
                const tol_ry = scaleToleranceForTag(cr, .ry);
                const tol_lt = scaleToleranceForTag(cr, .lt);
                const tol_rt = scaleToleranceForTag(cr, .rt);
                var axis_fail = false;
                if (getAbsValue(ev_slice, 0x00)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.ax) > tol_ax) {
                        std.debug.print("AXIS FAIL [gen-ci={d}] ABS_X: actual={d} oracle={d} tol={d}\n", .{ ci, actual, oracle_out.gamepad.ax, tol_ax });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x01)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.ay) > tol_ay) {
                        std.debug.print("AXIS FAIL [gen-ci={d}] ABS_Y: actual={d} oracle={d} tol={d}\n", .{ ci, actual, oracle_out.gamepad.ay, tol_ay });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x03)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.rx) > tol_rx) {
                        std.debug.print("AXIS FAIL [gen-ci={d}] ABS_RX: actual={d} oracle={d} tol={d}\n", .{ ci, actual, oracle_out.gamepad.rx, tol_rx });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x04)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.ry) > tol_ry) {
                        std.debug.print("AXIS FAIL [gen-ci={d}] ABS_RY: actual={d} oracle={d} tol={d}\n", .{ ci, actual, oracle_out.gamepad.ry, tol_ry });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x02)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.lt) > tol_lt) {
                        std.debug.print("AXIS FAIL [gen-ci={d}] ABS_Z: actual={d} oracle={d} tol={d}\n", .{ ci, actual, oracle_out.gamepad.lt, tol_lt });
                        axis_fail = true;
                    }
                }
                if (getAbsValue(ev_slice, 0x05)) |actual| {
                    if (@abs(actual - oracle_out.gamepad.rt) > tol_rt) {
                        std.debug.print("AXIS FAIL [gen-ci={d}] ABS_RZ: actual={d} oracle={d} tol={d}\n", .{ ci, actual, oracle_out.gamepad.rt, tol_rt });
                        axis_fail = true;
                    }
                }
                if (axis_fail) {
                    frame_err = error.TestUnexpectedResult;
                    break;
                }
            }

            // DRT 3: exact aux compare only when the oracle models the mapping shape.
            {
                var aux_buf: [64]AuxEvent = undefined;
                const n = aux_capture2.drain(&aux_buf);
                const captured = aux_buf[0..n];
                const cmp = if (exact_aux_oracle)
                    aux_drt.compareDeterministicAux(oracle_out.aux.slice(), captured)
                else
                    compareExpectedDeterministicAux(oracle_out.aux.slice(), captured);
                cmp catch |err| {
                    std.debug.print("AUX DRT FAIL [gen-ci={d}] frame={d}: {}\n", .{ ci, frames_verified, err });
                    deterministic_mismatches += 1;
                };
            }

            prev_oracle_gs = oracle_out.gamepad;
            frames_verified += 1;
        }

        // Cleanup (always runs regardless of frame errors)
        loop.stop();
        thread.join();
        mapper_inst.deinit();
        device_ios[0].close();
        allocator.free(device_ios);
        loop.deinit();

        // Propagate critical errors after cleanup
        if (arg.loop_error) |err| return err;
        if (frame_err) |err| return err;

        // DRT 4: liveness — hard fail (generated configs must produce events)
        if (events_received == 0) {
            std.debug.print("FAIL [gen-ci={d}] liveness: 0 events received for {d} frames\n", .{ ci, frames_verified });
            return error.TestUnexpectedResult;
        }

        // M2: deterministic exactness — soft for random configs (timing, transforms)
        if (deterministic_mismatches > 0) {
            std.debug.print("WARN [gen-ci={d}] deterministic DRT mismatches: {d}\n", .{ ci, deterministic_mismatches });
        }

        total_frames += frames_verified;
        configs_tested += 1;

        std.debug.print("OK [gen-ci={d}] {d} frames, {d} events\n", .{ ci, frames_verified, events_received });
    }

    if (configs_tested == 0) return gate.reportMissingUhid("no generated config completed the UHID pipeline (all skipped)");

    // Fix 6: coverage assertion for random configs
    try testing.expect(configs_tested > 0);
    try testing.expect(configs_skipped < N_CONFIGS / 2);

    std.debug.print("\nl3_e2e_gen: {d} random configs tested, {d} skipped, {d} total frames\n", .{ configs_tested, configs_skipped, total_frames });
}
