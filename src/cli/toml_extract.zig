const std = @import("std");

pub const DeviceInfo = struct {
    vid: u16,
    pid: u16,
    block_kernel_drivers: []const []const u8,
};

pub fn freeDeviceInfo(allocator: std.mem.Allocator, info: DeviceInfo) void {
    for (info.block_kernel_drivers) |d| allocator.free(d);
    if (info.block_kernel_drivers.len > 0) allocator.free(info.block_kernel_drivers);
}

fn isFieldKey(line: []const u8, key: []const u8) bool {
    if (!std.mem.startsWith(u8, line, key)) return false;
    if (line.len == key.len) return true;
    const next = line[key.len];
    return next == '=' or next == ' ' or next == '\t';
}

fn parseHexOrDec(comptime T: type, s: []const u8) !T {
    const t = std.mem.trim(u8, s, " \t\r");
    if (std.mem.startsWith(u8, t, "0x") or std.mem.startsWith(u8, t, "0X"))
        return std.fmt.parseInt(T, t[2..], 16);
    return std.fmt.parseInt(T, t, 10);
}

// Strip a TOML inline comment from a bare scalar value (vid/pid/bool/identifier,
// which never contain a literal '#'). NOT quote-aware — not for free-form strings.
pub fn beforeHash(s: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, s, '#')) |h| s[0..h] else s;
}

pub fn parseStringArray(allocator: std.mem.Allocator, value: []const u8) ![]const []const u8 {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return &.{};
    const inner = trimmed[1 .. trimmed.len - 1];
    if (std.mem.trim(u8, inner, " \t").len == 0) return &.{};

    var count: usize = 0;
    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |elem| {
        if (std.mem.trim(u8, elem, " \t\"'").len > 0) count += 1;
    }

    const result = try allocator.alloc([]const u8, count);
    var idx: usize = 0;
    it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |elem| {
        const clean = std.mem.trim(u8, elem, " \t\"'");
        if (clean.len == 0) continue; // tolerate a trailing/extra comma
        if (!isValidIdentifier(clean)) {
            for (result[0..idx]) |prev| allocator.free(prev);
            allocator.free(result);
            return &.{};
        }
        result[idx] = try allocator.dupe(u8, clean);
        idx += 1;
    }
    return result;
}

fn isValidIdentifier(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

/// Parse VID, PID, and block_kernel_drivers from raw TOML text.
/// Only fields inside the [device] section are considered.
/// Returns null if no [device] section with both vid and pid exists.
pub fn extractDeviceVidPid(allocator: std.mem.Allocator, content: []const u8) !?DeviceInfo {
    var vid: ?u16 = null;
    var pid: ?u16 = null;
    var block_drivers: []const []const u8 = &.{};
    var in_device_section = false;

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0 and trimmed[0] == '[') {
            in_device_section = std.mem.startsWith(u8, trimmed, "[device]");
            continue;
        }
        if (!in_device_section) continue;

        if (isFieldKey(trimmed, "vid")) {
            if (std.mem.indexOf(u8, trimmed, "=")) |eq| {
                const val = std.mem.trim(u8, beforeHash(trimmed[eq + 1 ..]), " \t");
                vid = parseHexOrDec(u16, val) catch continue;
            }
        } else if (isFieldKey(trimmed, "pid")) {
            if (std.mem.indexOf(u8, trimmed, "=")) |eq| {
                const val = std.mem.trim(u8, beforeHash(trimmed[eq + 1 ..]), " \t");
                pid = parseHexOrDec(u16, val) catch continue;
            }
        } else if (isFieldKey(trimmed, "block_kernel_drivers")) {
            if (std.mem.indexOf(u8, trimmed, "=")) |eq| {
                // First occurrence wins — ignore duplicates to avoid leak
                if (block_drivers.len == 0) {
                    block_drivers = parseStringArray(allocator, beforeHash(trimmed[eq + 1 ..])) catch &.{};
                }
            }
        }
    }

    if (vid == null or pid == null) {
        freeDeviceInfo(allocator, .{ .vid = 0, .pid = 0, .block_kernel_drivers = block_drivers });
        return null;
    }
    return DeviceInfo{ .vid = vid.?, .pid = pid.?, .block_kernel_drivers = block_drivers };
}

pub const Identity = struct {
    vid: u16,
    pid: u16,
    /// Variant name, slicing into the scanned content; null for `[device]` and unnamed variants.
    variant_name: ?[]const u8 = null,
    is_variant: bool = false,
};

/// Text between the first pair of quotes, so a trailing `# comment` is dropped.
fn unquote(val: []const u8) []const u8 {
    const t = std.mem.trim(u8, val, " \t");
    if (t.len == 0 or (t[0] != '"' and t[0] != '\'')) return t;
    const end = std.mem.indexOfScalarPos(u8, t, 1, t[0]) orelse return t[1..];
    return t[1..end];
}

/// Every VID:PID a device TOML answers to: `[device]` first, then each
/// `[[device.variant]]` (a missing vid defaults to `[device]`'s). Empty when
/// `[device]` has no vid/pid. Caller frees the slice; names borrow `content`.
pub fn extractIdentities(allocator: std.mem.Allocator, content: []const u8) ![]Identity {
    var out: std.ArrayList(Identity) = .{};
    errdefer out.deinit(allocator);

    const Section = enum { other, device, variant };
    var section: Section = .other;
    var base_vid: ?u16 = null;
    var base_pid: ?u16 = null;
    var cur_vid: ?u16 = null;
    var cur_pid: ?u16 = null;
    var cur_name: ?[]const u8 = null;
    var variants: std.ArrayList(Identity) = .{};
    defer variants.deinit(allocator);
    var vid_set: std.ArrayList(bool) = .{};
    defer vid_set.deinit(allocator);

    var lines = std.mem.splitScalar(u8, content, '\n');
    var pending = false;
    var cur_has_vid = false;
    while (true) {
        const maybe = lines.next();
        const trimmed = if (maybe) |line| std.mem.trim(u8, line, " \t\r") else "[";
        if (trimmed.len > 0 and trimmed[0] == '[') {
            if (pending) {
                if (cur_pid) |pid| {
                    try variants.append(allocator, .{ .vid = cur_vid orelse 0, .pid = pid, .variant_name = cur_name, .is_variant = true });
                    try vid_set.append(allocator, cur_has_vid);
                }
            }
            pending = false;
            if (maybe == null) break;
            if (std.mem.startsWith(u8, trimmed, "[device]")) {
                section = .device;
            } else if (std.mem.startsWith(u8, trimmed, "[[device.variant]]")) {
                section = .variant;
                pending = true;
                cur_vid = null;
                cur_pid = null;
                cur_name = null;
                cur_has_vid = false;
            } else {
                section = .other;
            }
            continue;
        }
        if (section == .other) continue;
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const val = std.mem.trim(u8, beforeHash(trimmed[eq + 1 ..]), " \t");
        if (isFieldKey(trimmed, "vid")) {
            const v = parseHexOrDec(u16, val) catch continue;
            if (section == .device) base_vid = v else {
                cur_vid = v;
                cur_has_vid = true;
            }
        } else if (isFieldKey(trimmed, "pid")) {
            const v = parseHexOrDec(u16, val) catch continue;
            if (section == .device) base_pid = v else cur_pid = v;
        } else if (section == .variant and isFieldKey(trimmed, "name")) {
            // Names may contain '#', so strip quotes without cutting at a comment.
            cur_name = unquote(trimmed[eq + 1 ..]);
        }
    }

    const bv = base_vid orelse return out.toOwnedSlice(allocator);
    const bp = base_pid orelse return out.toOwnedSlice(allocator);
    try out.append(allocator, .{ .vid = bv, .pid = bp });
    for (variants.items, vid_set.items) |v, has_vid| {
        var id = v;
        if (!has_vid) id.vid = bv;
        try out.append(allocator, id);
    }
    return out.toOwnedSlice(allocator);
}

// --- tests ---

test "extractDeviceVidPid: basic [device] section" {
    const toml =
        "[device]\n" ++
        "vid = 0x1234\n" ++
        "pid = 0x5678\n";
    const result = try extractDeviceVidPid(std.testing.allocator, toml);
    defer if (result) |r| freeDeviceInfo(std.testing.allocator, r);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(u16, 0x1234), result.?.vid);
    try std.testing.expectEqual(@as(u16, 0x5678), result.?.pid);
}

test "extractDeviceVidPid: ignores [output] vid/pid when [output] precedes [device]" {
    const toml =
        "[output]\n" ++
        "vid = 0x045E\n" ++
        "pid = 0x028E\n" ++
        "[device]\n" ++
        "vid = 0x1234\n" ++
        "pid = 0x5678\n";
    const result = try extractDeviceVidPid(std.testing.allocator, toml);
    defer if (result) |r| freeDeviceInfo(std.testing.allocator, r);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(u16, 0x1234), result.?.vid);
    try std.testing.expectEqual(@as(u16, 0x5678), result.?.pid);
}

test "extractDeviceVidPid: handles [device] before any other section" {
    const toml =
        "[device]\n" ++
        "vid = 0xABCD\n" ++
        "pid = 0xEF01\n" ++
        "[output]\n" ++
        "vid = 0x0001\n" ++
        "pid = 0x0002\n";
    const result = try extractDeviceVidPid(std.testing.allocator, toml);
    defer if (result) |r| freeDeviceInfo(std.testing.allocator, r);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(u16, 0xABCD), result.?.vid);
    try std.testing.expectEqual(@as(u16, 0xEF01), result.?.pid);
}

test "extractDeviceVidPid: duplicate block_kernel_drivers does not leak" {
    const toml =
        "[device]\n" ++
        "vid = 0x1234\n" ++
        "pid = 0x5678\n" ++
        "block_kernel_drivers = [\"xpad\"]\n" ++
        "block_kernel_drivers = [\"xboxdrv\"]\n";
    const result = try extractDeviceVidPid(std.testing.allocator, toml);
    defer if (result) |r| freeDeviceInfo(std.testing.allocator, r);
    try std.testing.expect(result != null);
    // First occurrence wins
    try std.testing.expectEqual(@as(usize, 1), result.?.block_kernel_drivers.len);
    try std.testing.expectEqualStrings("xpad", result.?.block_kernel_drivers[0]);
}

test "extractDeviceVidPid: no [device] section returns null" {
    const toml =
        "[output]\n" ++
        "vid = 0x045E\n" ++
        "pid = 0x028E\n";
    const result = try extractDeviceVidPid(std.testing.allocator, toml);
    try std.testing.expect(result == null);
}

test "extractDeviceVidPid: missing pid returns null" {
    const toml =
        "[device]\n" ++
        "vid = 0x1234\n";
    const result = try extractDeviceVidPid(std.testing.allocator, toml);
    try std.testing.expect(result == null);
}

test "extractDeviceVidPid: tolerates inline comments" {
    const toml =
        "[device]\n" ++
        "vid = 0x1234  # vendor\n" ++
        "pid = 0x5678  # product\n" ++
        "block_kernel_drivers = [\"xpad\"]  # block xbox\n";
    const result = try extractDeviceVidPid(std.testing.allocator, toml);
    defer if (result) |r| freeDeviceInfo(std.testing.allocator, r);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(u16, 0x1234), result.?.vid);
    try std.testing.expectEqual(@as(u16, 0x5678), result.?.pid);
    try std.testing.expectEqual(@as(usize, 1), result.?.block_kernel_drivers.len);
    try std.testing.expectEqualStrings("xpad", result.?.block_kernel_drivers[0]);
}

test "extractIdentities: variants default vid and carry names" {
    const toml =
        "[device]\nname = \"Base\"\nvid = 0x1000\npid = 0x0001\n\n" ++
        "[[device.variant]]\npid = 0x0002\nname = \"Dongle\" # 2.4G\n\n" ++
        "[[device.variant]]\nvid = 0x2000\npid = 0x0003\n\n" ++
        "[[device.interface]]\nid = 0\n";
    const ids = try extractIdentities(std.testing.allocator, toml);
    defer std.testing.allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 3), ids.len);
    try std.testing.expectEqual(@as(u16, 0x1000), ids[0].vid);
    try std.testing.expect(!ids[0].is_variant);
    try std.testing.expectEqual(@as(u16, 0x1000), ids[1].vid);
    try std.testing.expectEqual(@as(u16, 2), ids[1].pid);
    try std.testing.expectEqualStrings("Dongle", ids[1].variant_name.?);
    try std.testing.expectEqual(@as(u16, 0x2000), ids[2].vid);
    try std.testing.expect(ids[2].variant_name == null);
}

test "extractIdentities: no [device] vid/pid yields nothing" {
    const ids = try extractIdentities(std.testing.allocator, "[device]\nname = \"x\"\n[[device.variant]]\npid = 5\n");
    defer std.testing.allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 0), ids.len);
}
