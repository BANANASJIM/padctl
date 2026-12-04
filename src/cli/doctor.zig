const std = @import("std");
const posix = std.posix;
const socket_client = @import("socket_client.zig");
const exec = @import("exec.zig");
const udev = @import("install/udev.zig");
const scan = @import("scan.zig");
const toml_extract = @import("toml_extract.zig");
const perm_hint = @import("perm_hint.zig");
const paths = @import("../config/paths.zig");
const config_device = @import("../config/device.zig");
const usb_layout = @import("../io/usb_layout.zig");

pub const StatusDevice = socket_client.StatusDevice;
pub const parseStatusLine = socket_client.parseStatusLine;
pub const freeStatusDevices = socket_client.freeStatusDevices;

pub const UsbInterface = struct {
    iface: []const u8,
    driver: ?[]const u8,

    pub fn deinit(self: UsbInterface, allocator: std.mem.Allocator) void {
        allocator.free(self.iface);
        if (self.driver) |d| allocator.free(d);
    }
};

pub const UsbPresence = struct {
    present: bool,
    bus_id: []const u8,
    interfaces: []UsbInterface,

    pub fn deinit(self: UsbPresence, allocator: std.mem.Allocator) void {
        allocator.free(self.bus_id);
        for (self.interfaces) |iface| iface.deinit(allocator);
        allocator.free(self.interfaces);
    }
};

/// Walk <sys_root>/sys/bus/usb/devices/ read-only, find a device matching vid:pid,
/// and enumerate its interface children with their bound drivers (if any).
/// sys_root is "" in production; tests inject a tmpDir path.
pub fn probeUsbPresence(allocator: std.mem.Allocator, vid: u16, pid: u16, sys_root: []const u8) !UsbPresence {
    const devices_path = try std.fmt.allocPrint(allocator, "{s}/sys/bus/usb/devices", .{sys_root});
    defer allocator.free(devices_path);

    var devices_dir = std.fs.openDirAbsolute(devices_path, .{ .iterate = true }) catch {
        return UsbPresence{ .present = false, .bus_id = try allocator.dupe(u8, ""), .interfaces = &.{} };
    };
    defer devices_dir.close();

    var it = devices_dir.iterate();
    while (it.next() catch null) |de| {
        if (de.kind != .sym_link and de.kind != .directory) continue;
        if (de.name.len == 0 or de.name[0] < '0' or de.name[0] > '9') continue;
        if (std.mem.indexOfScalar(u8, de.name, ':') != null) continue;

        const vendor_path = try std.fmt.allocPrint(allocator, "{s}/sys/bus/usb/devices/{s}/idVendor", .{ sys_root, de.name });
        defer allocator.free(vendor_path);
        const product_path = try std.fmt.allocPrint(allocator, "{s}/sys/bus/usb/devices/{s}/idProduct", .{ sys_root, de.name });
        defer allocator.free(product_path);

        const dv = udev.readSysHex(vendor_path) catch continue;
        const dp = udev.readSysHex(product_path) catch continue;
        if (dv != vid or dp != pid) continue;

        const bus_id = try allocator.dupe(u8, de.name);
        errdefer allocator.free(bus_id);

        const dev_dir_path = try std.fmt.allocPrint(allocator, "{s}/sys/bus/usb/devices/{s}", .{ sys_root, de.name });
        defer allocator.free(dev_dir_path);

        var dev_dir = std.fs.openDirAbsolute(dev_dir_path, .{ .iterate = true }) catch {
            return UsbPresence{ .present = true, .bus_id = bus_id, .interfaces = &.{} };
        };
        defer dev_dir.close();

        var ifaces: std.ArrayList(UsbInterface) = .{};
        errdefer {
            for (ifaces.items) |iface| iface.deinit(allocator);
            ifaces.deinit(allocator);
        }

        var dev_it = dev_dir.iterate();
        while (dev_it.next() catch null) |child| {
            if (child.kind != .directory and child.kind != .sym_link) continue;
            if (!std.mem.startsWith(u8, child.name, de.name)) continue;
            if (child.name.len <= de.name.len or child.name[de.name.len] != ':') continue;

            const iface_name = try allocator.dupe(u8, child.name);
            errdefer allocator.free(iface_name);

            const driver_link = try std.fmt.allocPrint(allocator, "{s}/sys/bus/usb/devices/{s}/{s}/driver", .{ sys_root, de.name, child.name });
            defer allocator.free(driver_link);

            const driver: ?[]const u8 = blk: {
                var link_buf: [std.fs.max_path_bytes]u8 = undefined;
                const target = std.fs.readLinkAbsolute(driver_link, &link_buf) catch break :blk null;
                break :blk try allocator.dupe(u8, std.fs.path.basename(target));
            };
            errdefer if (driver) |d| allocator.free(d);

            try ifaces.append(allocator, .{ .iface = iface_name, .driver = driver });
        }

        return UsbPresence{
            .present = true,
            .bus_id = bus_id,
            .interfaces = try ifaces.toOwnedSlice(allocator),
        };
    }

    return UsbPresence{ .present = false, .bus_id = try allocator.dupe(u8, ""), .interfaces = &.{} };
}

pub fn run(allocator: std.mem.Allocator, socket_path: []const u8, writer: anytype, _: anytype) u8 {
    runInner(allocator, socket_path, writer) catch |err| {
        writer.print("doctor: fatal error: {}\n", .{err}) catch {};
        return 1;
    };
    return 0;
}

fn runInner(allocator: std.mem.Allocator, socket_path: []const u8, writer: anytype) !void {
    try writer.writeAll("[service]\n");

    const exec_start = queryServiceExecStart(allocator);
    defer if (exec_start) |es| allocator.free(es);

    const fallback_owned: ?[][]const u8 = defaultFallbackDirs(allocator) catch null;
    defer if (fallback_owned) |f| paths.freeConfigDirs(allocator, f);
    const fallback_dirs: []const []const u8 = fallback_owned orelse &.{};

    var sock_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = socket_client.resolveSocketPath(&sock_buf);
    try writer.print("socket: {s}\n", .{resolved});

    const scope = if (std.mem.indexOf(u8, resolved, "/run/user/") != null)
        "user scope"
    else if (std.mem.indexOf(u8, resolved, "/run/padctl/") != null)
        "system scope"
    else
        "unknown scope";
    try writer.print("scope: {s}\n", .{scope});

    var status_devices: []StatusDevice = &.{};
    defer freeStatusDevices(allocator, status_devices);

    const connect_fd = socket_client.connectToSocket(socket_path) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => {
            try writer.writeAll("daemon: DOWN (no socket / not running)\n");
            try printServiceHints(allocator, writer);
            try printDriverBlock(writer);
            try writer.writeByte('\n');
            try printSupportedDevices(allocator, status_devices, exec_start, fallback_dirs, writer);
            return;
        },
        else => {
            try writer.print("daemon: DOWN (connect error: {})\n", .{err});
            try printServiceHints(allocator, writer);
            try printDriverBlock(writer);
            try writer.writeByte('\n');
            try printSupportedDevices(allocator, status_devices, exec_start, fallback_dirs, writer);
            return;
        },
    };
    defer posix.close(connect_fd);

    const resp = socket_client.sendCommandAlloc(allocator, connect_fd, "STATUS\n", 3000) catch {
        try writer.writeAll("daemon: UP (no status response)\n");
        try printDriverBlock(writer);
        try writer.writeByte('\n');
        try printSupportedDevices(allocator, status_devices, exec_start, fallback_dirs, writer);
        return;
    };
    defer allocator.free(resp);

    status_devices = parseStatusLine(resp, allocator) catch &.{};
    try writer.print("daemon: up, {d} managed device(s)\n", .{status_devices.len});
    for (status_devices) |d| {
        try writer.print("  device={s} state={s} vid=0x{x:0>4} pid=0x{x:0>4} output_kind={s} output_fd_alive={}\n", .{
            d.name, d.state, d.vid, d.pid, d.output_kind, d.output_fd_alive,
        });
    }

    try printDriverBlock(writer);
    try writer.writeByte('\n');
    try printSupportedDevices(allocator, status_devices, exec_start, fallback_dirs, writer);
}

pub const ServiceState = struct {
    load_state: []const u8 = "",
    active_state: []const u8 = "",
    sub_state: []const u8 = "",
    exec_main_status: []const u8 = "",
};

/// Parse `systemctl show <unit> -p LoadState,ActiveState,SubState,ExecMainStatus`
/// key=value output. Returned slices alias `output`.
pub fn parseServiceShow(output: []const u8) ServiceState {
    var st: ServiceState = .{};
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "LoadState=")) {
            st.load_state = line["LoadState=".len..];
        } else if (std.mem.startsWith(u8, line, "ActiveState=")) {
            st.active_state = line["ActiveState=".len..];
        } else if (std.mem.startsWith(u8, line, "SubState=")) {
            st.sub_state = line["SubState=".len..];
        } else if (std.mem.startsWith(u8, line, "ExecMainStatus=")) {
            st.exec_main_status = line["ExecMainStatus=".len..];
        }
    }
    return st;
}

/// Print the service line plus a next-step hint tailored to the unit state.
pub fn printServiceDiagnosis(writer: anytype, st: ServiceState, user_scope: bool) !void {
    const scope: []const u8 = if (user_scope) "user" else "system";
    if (std.mem.eql(u8, st.load_state, "not-found")) {
        try writer.writeAll("service: padctl.service not installed\n");
        try writer.writeAll("hint: run: sudo padctl install\n");
    } else if (std.mem.eql(u8, st.active_state, "failed")) {
        try writer.print("service: {s} scope failed (sub={s} exec_status={s})\n", .{ scope, st.sub_state, st.exec_main_status });
        if (user_scope) {
            try writer.writeAll("hint: inspect: journalctl --user -u padctl.service -n 80 — see the troubleshooting guide\n");
        } else {
            try writer.writeAll("hint: inspect: journalctl -u padctl.service -n 80 — see the troubleshooting guide\n");
        }
    } else if (std.mem.eql(u8, st.active_state, "inactive")) {
        try writer.print("service: {s} scope inactive\n", .{scope});
        if (user_scope) {
            try writer.writeAll("hint: start it: systemctl --user enable --now padctl.service\n");
        } else {
            try writer.writeAll("hint: start it: sudo systemctl enable --now padctl.service\n");
        }
    } else {
        try writer.print("service: {s} scope {s}/{s}\n", .{ scope, st.active_state, st.sub_state });
    }
}

const ScopedServiceState = struct {
    raw: []u8,
    state: ServiceState,
    user_scope: bool,
};

fn runSystemctlShow(allocator: std.mem.Allocator, user_scope: bool) ?[]u8 {
    const argv_user = [_][]const u8{ "systemctl", "--user", "show", "padctl.service", "-p", "LoadState,ActiveState,SubState,ExecMainStatus" };
    const argv_system = [_][]const u8{ "systemctl", "show", "padctl.service", "-p", "LoadState,ActiveState,SubState,ExecMainStatus" };
    const argv: []const []const u8 = if (user_scope) &argv_user else &argv_system;
    const result = exec.run(allocator, argv, .{ .capture = true }) catch return null;
    defer allocator.free(result.stderr);
    if (!result.exitedZero()) {
        allocator.free(result.stdout);
        return null;
    }
    return result.stdout;
}

/// Query padctl.service state in user scope first, falling back to system
/// scope when the user unit does not exist. Null when systemctl is unusable.
fn queryServiceState(allocator: std.mem.Allocator) ?ScopedServiceState {
    const user_raw = runSystemctlShow(allocator, true) orelse {
        const sys_raw = runSystemctlShow(allocator, false) orelse return null;
        return .{ .raw = sys_raw, .state = parseServiceShow(sys_raw), .user_scope = false };
    };
    const user_state = parseServiceShow(user_raw);
    if (!std.mem.eql(u8, user_state.load_state, "not-found")) {
        return .{ .raw = user_raw, .state = user_state, .user_scope = true };
    }
    if (runSystemctlShow(allocator, false)) |sys_raw| {
        const sys_state = parseServiceShow(sys_raw);
        if (!std.mem.eql(u8, sys_state.load_state, "not-found")) {
            allocator.free(user_raw);
            return .{ .raw = sys_raw, .state = sys_state, .user_scope = false };
        }
        allocator.free(sys_raw);
    }
    return .{ .raw = user_raw, .state = user_state, .user_scope = true };
}

fn printServiceHints(allocator: std.mem.Allocator, writer: anytype) !void {
    const q = queryServiceState(allocator) orelse return;
    defer allocator.free(q.raw);
    try printServiceDiagnosis(writer, q.state, q.user_scope);
}

// Mirrors the daemon_socket_guard glob in the generated driver-block rules.
fn daemonSocketPresent() bool {
    if (std.fs.accessAbsolute("/run/padctl/padctl.sock", .{})) |_| return true else |_| {}
    var dir = std.fs.openDirAbsolute("/run/user", .{ .iterate = true }) catch return false;
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "/run/user/{s}/padctl.sock", .{entry.name}) catch continue;
        if (std.fs.accessAbsolute(path, .{})) |_| return true else |_| {}
    }
    return false;
}

fn printDriverBlock(writer: anytype) !void {
    if (daemonSocketPresent()) {
        try writer.writeAll("driver-block: armed (daemon socket present)\n");
    } else {
        try writer.writeAll("driver-block: idle (no daemon socket — kernel drivers keep devices)\n");
    }
}

/// Extract the `--config-dir <path>` argument from a unit ExecStart line.
/// Returns null when the daemon runs with its default config dir (no flag).
pub fn configDirFromExecStart(exec_start: []const u8) ?[]const u8 {
    const flag = "--config-dir";
    const pos = std.mem.indexOf(u8, exec_start, flag) orelse return null;
    var rest = exec_start[pos + flag.len ..];
    rest = std.mem.trimLeft(u8, rest, " \t=");
    if (rest.len == 0) return null;
    var end: usize = 0;
    while (end < rest.len and rest[end] != ' ' and rest[end] != '\t' and rest[end] != '\n' and rest[end] != '\r') end += 1;
    if (end == 0) return null;
    return rest[0..end];
}

/// Resolve the directories doctor scans for supported-device TOMLs, in priority
/// order. The daemon's live `--config-dir` (parsed from its ExecStart, when the
/// install used a non-/usr prefix) is the source of truth, followed by the
/// common install prefixes and the user/system config dirs. `exec_start` is the
/// raw `systemctl show -p ExecStart` value (or null when unavailable).
/// Caller owns the returned slice and each element.
pub fn resolveDoctorDeviceDirs(allocator: std.mem.Allocator, exec_start: ?[]const u8) ![][]const u8 {
    const fallback = try defaultFallbackDirs(allocator);
    defer paths.freeConfigDirs(allocator, fallback);
    return resolveDoctorDeviceDirsWith(allocator, exec_start, fallback);
}

/// Install-prefix and user/system config dirs scanned after the daemon's own
/// `--config-dir`. Caller owns the returned slice and each element.
fn defaultFallbackDirs(allocator: std.mem.Allocator) ![][]const u8 {
    var dirs: std.ArrayList([]const u8) = .{};
    errdefer {
        for (dirs.items) |d| allocator.free(d);
        dirs.deinit(allocator);
    }
    for ([_][]const u8{ "/usr/local/share/padctl/devices", "/usr/share/padctl/devices" }) |d| {
        try dirs.append(allocator, try allocator.dupe(u8, d));
    }
    const config_dirs = paths.resolveDeviceConfigDirs(allocator) catch null;
    defer if (config_dirs) |cd| paths.freeConfigDirs(allocator, cd);
    if (config_dirs) |cd| {
        for (cd) |d| try dirs.append(allocator, try allocator.dupe(u8, d));
    }
    return dirs.toOwnedSlice(allocator);
}

fn resolveDoctorDeviceDirsWith(allocator: std.mem.Allocator, exec_start: ?[]const u8, fallback: []const []const u8) ![][]const u8 {
    var dirs: std.ArrayList([]const u8) = .{};
    errdefer {
        for (dirs.items) |d| allocator.free(d);
        dirs.deinit(allocator);
    }

    const append = struct {
        fn add(a: std.mem.Allocator, list: *std.ArrayList([]const u8), dir: []const u8) !void {
            for (list.items) |existing| {
                if (std.mem.eql(u8, existing, dir)) return;
            }
            const owned = try a.dupe(u8, dir);
            errdefer a.free(owned);
            try list.append(a, owned);
        }
    }.add;

    if (exec_start) |es| {
        if (configDirFromExecStart(es)) |cfg| try append(allocator, &dirs, cfg);
    }
    for (fallback) |d| try append(allocator, &dirs, d);

    return dirs.toOwnedSlice(allocator);
}

/// Directories in the order the daemon actually resolves device configs: the
/// unit's --config-dir alone when set (the daemon ignores all other dirs),
/// otherwise the default user-first search path the bare daemon walks.
/// Caller owns the returned slice and each element.
pub fn resolveDaemonConfigDirs(allocator: std.mem.Allocator, exec_start: ?[]const u8) ![][]const u8 {
    if (exec_start) |es| {
        if (configDirFromExecStart(es)) |cfg| {
            const dirs = try allocator.alloc([]const u8, 1);
            errdefer allocator.free(dirs);
            dirs[0] = try allocator.dupe(u8, cfg);
            return dirs;
        }
    }
    return paths.resolveDeviceConfigDirs(allocator);
}

/// Query the live padctl.service ExecStart so doctor scans the same device dir
/// the daemon was launched with. Best-effort: returns null on any failure.
fn queryServiceExecStart(allocator: std.mem.Allocator) ?[]u8 {
    const argv = [_][]const u8{ "systemctl", "--user", "show", "-p", "ExecStart", "--value", "padctl.service" };
    const result = exec.run(allocator, &argv, .{ .capture = true }) catch return null;
    defer allocator.free(result.stderr);
    if (!result.exitedZero()) {
        allocator.free(result.stdout);
        return null;
    }
    return result.stdout;
}

/// Pick the first directory in `dirs` that exists. A non-existent scan dir makes
/// scan.scan abort the whole scan with FileNotFound, blanking every hidraw node.
fn firstExistingDir(dirs: []const []const u8) []const u8 {
    for (dirs) |d| {
        std.fs.accessAbsolute(d, .{}) catch continue;
        return d;
    }
    return dirs[0];
}

pub const ConfigMatch = struct {
    path: []const u8,
    iface_mask: ?u64,
    /// Set when the file matched through a named `[[device.variant]]`.
    variant: ?[]const u8 = null,
};

fn freeConfigMatch(allocator: std.mem.Allocator, m: ConfigMatch) void {
    allocator.free(m.path);
    if (m.variant) |v| allocator.free(v);
}

/// Every device TOML matching vid:pid across `dirs`, in resolution order; the
/// first element is the file that wins. Caller owns the slice and the paths.
pub fn collectConfigMatches(allocator: std.mem.Allocator, dirs: []const []const u8, vid: u16, pid: u16) ![]ConfigMatch {
    var matches: std.ArrayList(ConfigMatch) = .{};
    errdefer {
        for (matches.items) |m| freeConfigMatch(allocator, m);
        matches.deinit(allocator);
    }
    for (dirs) |devices_dir| {
        var dir = std.fs.openDirAbsolute(devices_dir, .{ .iterate = true }) catch continue;
        defer dir.close();
        var walker = dir.walk(allocator) catch continue;
        defer walker.deinit();
        while (walker.next() catch null) |we| {
            if (we.kind != .file or !std.mem.endsWith(u8, we.basename, ".toml")) continue;
            if (std.mem.startsWith(u8, we.path, "example/")) continue;
            const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ devices_dir, we.path });
            errdefer allocator.free(full);
            const content = std.fs.cwd().readFileAlloc(allocator, full, 1 << 20) catch {
                allocator.free(full);
                continue;
            };
            defer allocator.free(content);
            const ids = toml_extract.extractIdentities(allocator, content) catch {
                allocator.free(full);
                continue;
            };
            defer allocator.free(ids);
            var hit: ?toml_extract.Identity = null;
            for (ids) |id| {
                if (id.vid == vid and id.pid == pid) {
                    hit = id;
                    break;
                }
            }
            const id = hit orelse {
                allocator.free(full);
                continue;
            };
            const variant = if (id.variant_name) |n| try allocator.dupe(u8, n) else null;
            errdefer if (variant) |v| allocator.free(v);
            try matches.append(allocator, .{ .path = full, .iface_mask = scan.interfaceIdMask(content), .variant = variant });
        }
    }
    return matches.toOwnedSlice(allocator);
}

pub fn freeConfigMatches(allocator: std.mem.Allocator, matches: []ConfigMatch) void {
    for (matches) |m| freeConfigMatch(allocator, m);
    allocator.free(matches);
}

fn ifaceOverlap(a: ?u64, b: ?u64) bool {
    const am = a orelse return true;
    const bm = b orelse return true;
    return (am & bm) != 0;
}

fn firstOverlapping(matches: []const ConfigMatch, idx: usize) ?usize {
    for (matches[0..idx], 0..) |prev, k| {
        if (ifaceOverlap(prev.iface_mask, matches[idx].iface_mask)) return k;
    }
    return null;
}

pub fn printLayoutSelection(allocator: std.mem.Allocator, writer: anytype, matches: []const ConfigMatch, layout: *const usb_layout.UsbLayout) !void {
    var selected = false;
    for (matches) |m| {
        var parsed = config_device.parseFile(allocator, m.path) catch {
            try writer.print("  skipped: {s}: does not parse\n", .{m.path});
            continue;
        };
        defer parsed.deinit();
        if (usb_layout.check(parsed.value.device.interface, layout)) |mismatch| {
            try writer.print("  skipped: {s}: {f}\n", .{ m.path, mismatch });
        } else if (selected) {
            try writer.print("  shadowed: {s}\n", .{m.path});
        } else {
            try writer.print("  config: {s}", .{m.path});
            if (m.variant) |v| try writer.print(" [variant: {s}]", .{v});
            try writer.writeAll(" (matches USB layout)\n");
            selected = true;
        }
    }
    if (!selected) try writer.writeAll("  config: none matches the USB layout; padctl will not bind this device\n");
}

/// Print which device TOML wins, flagging files it shadows. Files constrained
/// to disjoint interfaces are co-active and each get their own line.
pub fn printProvenance(writer: anytype, matches: []const ConfigMatch) !void {
    for (matches, 0..) |m, i| {
        if (firstOverlapping(matches, i) != null) continue;
        try writer.print("  config: {s}", .{m.path});
        if (m.variant) |v| try writer.print(" [variant: {s}]", .{v});
        var open = false;
        for (matches[i + 1 ..], i + 1..) |later, j| {
            const winner = firstOverlapping(matches, j) orelse continue;
            if (winner != i) continue;
            try writer.writeAll(if (open) " " else " (OVERRIDES ");
            try writer.print("{s}", .{later.path});
            open = true;
        }
        if (open) try writer.writeByte(')');
        try writer.writeByte('\n');
    }
}

pub fn printHidrawDiagnosis(writer: anytype, path: ?[]const u8, access_denied: bool) !void {
    const p = path orelse {
        try writer.writeAll("  hidraw: none\n");
        return;
    };
    if (access_denied) {
        try writer.print("  hidraw: {s} exists but permission denied (mode/owner; you are not in the input group)\n", .{p});
        try writer.writeAll("  ");
        perm_hint.writeInputGroupHint(writer);
    } else {
        try writer.print("  hidraw: {s}\n", .{p});
    }
}

/// First interface bound to a known gamepad driver (xpad or the device's
/// block_kernel_drivers list). usbhid is never flagged: hidraw-backed devices
/// legitimately keep it bound.
pub fn findFlaggedShadow(interfaces: []const UsbInterface, block_drivers: []const []const u8) ?UsbInterface {
    for (interfaces) |iface| {
        const d = iface.driver orelse continue;
        if (std.mem.eql(u8, d, "usbhid")) continue;
        if (std.mem.eql(u8, d, "xpad")) return iface;
        for (block_drivers) |b| {
            if (std.mem.eql(u8, d, b)) return iface;
        }
    }
    return null;
}

pub const HidrawState = enum { missing, ok, denied };

pub const VerdictInput = struct {
    usb_present: bool,
    claimed: bool,
    hidraw: HidrawState,
    kernel_driver: bool,
    flagged_driver: bool,
    shadow_grabs: usize,
};

pub const Verdict = enum {
    not_detected,
    ok_managed,
    managed_unguarded_shadow,
    permission_denied,
    shadowed_no_hidraw,
    no_hidraw,
    present_not_claimed,
};

pub fn decideVerdict(in: VerdictInput) Verdict {
    if (!in.usb_present) return .not_detected;
    if (in.claimed) {
        if (in.flagged_driver and in.shadow_grabs == 0) return .managed_unguarded_shadow;
        return .ok_managed;
    }
    if (in.hidraw == .denied) return .permission_denied;
    if (in.hidraw == .missing) {
        return if (in.kernel_driver) .shadowed_no_hidraw else .no_hidraw;
    }
    return .present_not_claimed;
}

/// Entry for vid:pid, preferring a readable node over an access-denied one
/// when the device exposes several hidraw nodes with mixed permissions.
pub fn pickScanEntry(entries: []const scan.ScanEntry, vid: u16, pid: u16) ?scan.ScanEntry {
    var denied: ?scan.ScanEntry = null;
    for (entries) |e| {
        if (e.vid != vid or e.pid != pid) continue;
        if (!e.access_denied) return e;
        if (denied == null) denied = e;
    }
    return denied;
}

fn printSupportedDevices(allocator: std.mem.Allocator, status_devices: []const StatusDevice, exec_start: ?[]const u8, fallback: []const []const u8, writer: anytype) !void {
    try writer.writeAll("[supported devices]\n");

    const dirs = resolveDoctorDeviceDirsWith(allocator, exec_start, fallback) catch {
        try writer.writeAll("note: could not resolve device config directories\n");
        return;
    };
    defer paths.freeConfigDirs(allocator, dirs);

    var entries = udev.collectDeviceEntries(allocator, dirs) catch {
        try writer.writeAll("note: could not load device list\n");
        return;
    };
    defer udev.freeDeviceEntries(allocator, &entries);

    try writer.writeAll("scanned:");
    for (dirs) |d| try writer.print(" {s}", .{d});
    try writer.print("\nfound {d} device(s)\n", .{entries.items.len});
    if (entries.items.len == 0) {
        try writer.writeAll("hint: no device TOMLs found in the scanned directories above; on ostree/immutable distros padctl installs under /usr/local — verify the daemon's --config-dir matches\n");
        return;
    }

    const scan_dir = firstExistingDir(dirs);
    const scan_entries = scan.scan(allocator, scan_dir) catch null;
    defer if (scan_entries) |se| scan.freeEntries(allocator, se);

    const daemon_dirs = resolveDaemonConfigDirs(allocator, exec_start) catch null;
    defer if (daemon_dirs) |dd| paths.freeConfigDirs(allocator, dd);

    for (entries.items) |entry| {
        try writer.print("{s} (0x{x:0>4}:0x{x:0>4})\n", .{ entry.name, entry.vid, entry.pid });

        const matches = if (daemon_dirs) |dd|
            collectConfigMatches(allocator, dd, entry.vid, entry.pid) catch null
        else
            null;
        defer if (matches) |ms| freeConfigMatches(allocator, ms);

        const presence = probeUsbPresence(allocator, entry.vid, entry.pid, "") catch null;
        defer if (presence) |p| p.deinit(allocator);

        if (matches) |ms| {
            const layout: ?usb_layout.UsbLayout = blk: {
                const p = presence orelse break :blk null;
                if (!p.present or p.bus_id.len == 0) break :blk null;
                var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
                const usb_dir = std.fmt.bufPrint(&dir_buf, "/sys/bus/usb/devices/{s}", .{p.bus_id}) catch break :blk null;
                break :blk usb_layout.readFromUsbDeviceDir(usb_dir);
            };
            const connected = if (presence) |p| p.present else false;
            if (ms.len == 0) {
                try writer.writeAll("  config: none in the daemon's config dirs; padctl will not bind this device\n");
            } else if (layout) |*l| {
                try printLayoutSelection(allocator, writer, ms, l);
            } else {
                try printProvenance(writer, ms);
                if (ms.len > 1) try writer.writeAll(if (connected)
                    "  note: doctor could not read the USB layout; without one, padctl uses the first config listed\n"
                else
                    "  note: with the device connected, padctl picks among these by USB layout\n");
            }
        }

        if (presence) |p| {
            if (p.present) {
                try writer.print("  usb: present ({s})\n", .{p.bus_id});
                for (p.interfaces) |iface| {
                    if (iface.driver) |d| {
                        try writer.print("    iface {s} -> {s}\n", .{ iface.iface, d });
                    } else {
                        try writer.print("    iface {s} -> (none)\n", .{iface.iface});
                    }
                }
            } else {
                try writer.writeAll("  usb: not present\n");
            }
        } else {
            try writer.writeAll("  usb: (sysfs unavailable)\n");
        }

        const hid_entry: ?scan.ScanEntry = if (scan_entries) |se|
            pickScanEntry(se, entry.vid, entry.pid)
        else
            null;
        const hidraw_state: HidrawState = if (hid_entry) |he|
            (if (he.access_denied) .denied else .ok)
        else
            .missing;
        try printHidrawDiagnosis(writer, if (hid_entry) |he| he.path else null, hidraw_state == .denied);

        const claimed_sd: ?StatusDevice = blk: {
            for (status_devices) |sd| {
                if (sd.vid == entry.vid and sd.pid == entry.pid) break :blk sd;
            }
            break :blk null;
        };
        const claimed = claimed_sd != null;
        try writer.print("  padctl: {s}\n", .{if (claimed) "CLAIMED" else "not claimed"});
        if (claimed_sd) |sd| {
            if (sd.shadow_grabs > 0) {
                if (sd.shadow_nodes.len > 0) {
                    try writer.print("  shadow nodes grabbed: {d} ({s})\n", .{ sd.shadow_grabs, sd.shadow_nodes });
                } else {
                    try writer.print("  shadow nodes grabbed: {d}\n", .{sd.shadow_grabs});
                }
            }
        }

        if (presence) |p| {
            var any_driver: ?[]const u8 = null;
            for (p.interfaces) |iface| {
                if (iface.driver != null) {
                    any_driver = iface.driver;
                    break;
                }
            }
            const flagged = findFlaggedShadow(p.interfaces, entry.block_kernel_drivers);
            const verdict = decideVerdict(.{
                .usb_present = p.present,
                .claimed = claimed,
                .hidraw = hidraw_state,
                .kernel_driver = any_driver != null,
                .flagged_driver = flagged != null,
                .shadow_grabs = if (claimed_sd) |sd| sd.shadow_grabs else 0,
            });
            switch (verdict) {
                .not_detected => try writer.writeAll("  verdict: device not detected on USB\n"),
                .ok_managed => try writer.writeAll("  verdict: OK — managed by padctl\n"),
                .managed_unguarded_shadow => try writer.print("  verdict: WARNING — kernel driver '{s}' bound on {s} but no shadow grab held\n", .{ flagged.?.driver.?, flagged.?.iface }),
                .permission_denied => try writer.writeAll("  verdict: hidraw node exists but permission denied — fix group membership (see hint above)\n"),
                .shadowed_no_hidraw => try writer.print("  verdict: device present but shadowed by '{s}' and no hidraw node\n", .{any_driver.?}),
                .no_hidraw => try writer.writeAll("  verdict: USB present but no hidraw node — check udev rules or group membership\n"),
                .present_not_claimed => try writer.writeAll("  verdict: hidraw present but not claimed — daemon down or device not in active mapping\n"),
            }
        }

        try writer.writeByte('\n');
    }
}

// --- tests ---

const testing = std.testing;

test "doctor: decideVerdict: a held shadow grab clears the unguarded warning" {
    const base: VerdictInput = .{
        .usb_present = true,
        .claimed = true,
        .hidraw = .ok,
        .kernel_driver = true,
        .flagged_driver = true,
        .shadow_grabs = 0,
    };
    // No grab counted (e.g. the old EBUSY-drops-to-skipped path): false warning.
    try testing.expectEqual(Verdict.managed_unguarded_shadow, decideVerdict(base));
    // Counting an EBUSY-held shadow (shadow_grabs > 0) is the healthy state.
    var guarded = base;
    guarded.shadow_grabs = 1;
    try testing.expectEqual(Verdict.ok_managed, decideVerdict(guarded));
}

test "doctor: decideVerdict: normal device stays OK with no flagged driver" {
    try testing.expectEqual(Verdict.ok_managed, decideVerdict(.{
        .usb_present = true,
        .claimed = true,
        .hidraw = .ok,
        .kernel_driver = false,
        .flagged_driver = false,
        .shadow_grabs = 0,
    }));
}

test "doctor: probeUsbPresence: device present with driver" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp_path);

    try tmp.dir.makePath("sys/bus/usb/devices/1-2");
    try tmp.dir.makePath("sys/bus/usb/devices/1-2/1-2:1.0");

    {
        var f = try tmp.dir.createFile("sys/bus/usb/devices/1-2/idVendor", .{});
        defer f.close();
        try f.writeAll("37d7\n");
    }
    {
        var f = try tmp.dir.createFile("sys/bus/usb/devices/1-2/idProduct", .{});
        defer f.close();
        try f.writeAll("2401\n");
    }

    const driver_link = try std.fmt.allocPrint(allocator, "{s}/sys/bus/usb/devices/1-2/1-2:1.0/driver", .{tmp_path});
    defer allocator.free(driver_link);
    try std.posix.symlink("../../../../drivers/xpad", driver_link);

    const result = try probeUsbPresence(allocator, 0x37d7, 0x2401, tmp_path);
    defer result.deinit(allocator);

    try testing.expect(result.present);
    try testing.expectEqualStrings("1-2", result.bus_id);
    try testing.expectEqual(@as(usize, 1), result.interfaces.len);
    try testing.expectEqualStrings("1-2:1.0", result.interfaces[0].iface);
    try testing.expectEqualStrings("xpad", result.interfaces[0].driver.?);
}

test "doctor: probeUsbPresence: driverless interface" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp_path);

    try tmp.dir.makePath("sys/bus/usb/devices/1-2/1-2:1.0");
    {
        var f = try tmp.dir.createFile("sys/bus/usb/devices/1-2/idVendor", .{});
        defer f.close();
        try f.writeAll("37d7\n");
    }
    {
        var f = try tmp.dir.createFile("sys/bus/usb/devices/1-2/idProduct", .{});
        defer f.close();
        try f.writeAll("2401\n");
    }

    const result = try probeUsbPresence(allocator, 0x37d7, 0x2401, tmp_path);
    defer result.deinit(allocator);

    try testing.expect(result.present);
    try testing.expectEqual(@as(usize, 1), result.interfaces.len);
    try testing.expect(result.interfaces[0].driver == null);
}

test "doctor: parseServiceShow: canned systemctl show output" {
    const st = parseServiceShow(
        "LoadState=loaded\nActiveState=failed\nSubState=failed\nExecMainStatus=218\n",
    );
    try testing.expectEqualStrings("loaded", st.load_state);
    try testing.expectEqualStrings("failed", st.active_state);
    try testing.expectEqualStrings("failed", st.sub_state);
    try testing.expectEqualStrings("218", st.exec_main_status);
}

test "doctor: parseServiceShow: missing keys yield empty fields" {
    const st = parseServiceShow("LoadState=not-found\n");
    try testing.expectEqualStrings("not-found", st.load_state);
    try testing.expectEqualStrings("", st.active_state);
    try testing.expectEqualStrings("", st.sub_state);
    try testing.expectEqualStrings("", st.exec_main_status);
}

test "doctor: printServiceDiagnosis: not-found suggests install" {
    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(testing.allocator);
    const st = parseServiceShow("LoadState=not-found\nActiveState=inactive\nSubState=dead\nExecMainStatus=0\n");
    try printServiceDiagnosis(buf.writer(testing.allocator), st, true);
    try testing.expectEqualStrings(
        "service: padctl.service not installed\nhint: run: sudo padctl install\n",
        buf.items,
    );
}

test "doctor: printServiceDiagnosis: failed prints substate and journal pointer" {
    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(testing.allocator);
    const st = parseServiceShow("LoadState=loaded\nActiveState=failed\nSubState=failed\nExecMainStatus=218\n");
    try printServiceDiagnosis(buf.writer(testing.allocator), st, true);
    try testing.expectEqualStrings(
        "service: user scope failed (sub=failed exec_status=218)\n" ++
            "hint: inspect: journalctl --user -u padctl.service -n 80 — see the troubleshooting guide\n",
        buf.items,
    );
}

test "doctor: printServiceDiagnosis: inactive suggests enable --now" {
    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(testing.allocator);
    const st = parseServiceShow("LoadState=loaded\nActiveState=inactive\nSubState=dead\nExecMainStatus=0\n");
    try printServiceDiagnosis(buf.writer(testing.allocator), st, true);
    try testing.expectEqualStrings(
        "service: user scope inactive\nhint: start it: systemctl --user enable --now padctl.service\n",
        buf.items,
    );
}

test "doctor: printServiceDiagnosis: system scope uses sudo systemctl" {
    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(testing.allocator);
    const st = parseServiceShow("LoadState=loaded\nActiveState=inactive\nSubState=dead\nExecMainStatus=0\n");
    try printServiceDiagnosis(buf.writer(testing.allocator), st, false);
    try testing.expectEqualStrings(
        "service: system scope inactive\nhint: start it: sudo systemctl enable --now padctl.service\n",
        buf.items,
    );
}

test "doctor: printServiceDiagnosis: active state prints status without hint" {
    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(testing.allocator);
    const st = parseServiceShow("LoadState=loaded\nActiveState=activating\nSubState=auto-restart\nExecMainStatus=1\n");
    try printServiceDiagnosis(buf.writer(testing.allocator), st, true);
    try testing.expectEqualStrings("service: user scope activating/auto-restart\n", buf.items);
}

test "doctor: configDirFromExecStart: extracts --config-dir arg" {
    try testing.expectEqualStrings(
        "/usr/local/share/padctl/devices",
        configDirFromExecStart("/usr/local/bin/padctl --config-dir /usr/local/share/padctl/devices").?,
    );
}

test "doctor: configDirFromExecStart: null when flag absent" {
    try testing.expect(configDirFromExecStart("/usr/bin/padctl") == null);
}

test "doctor: resolveDoctorDeviceDirs: ExecStart config-dir is primary candidate" {
    const allocator = testing.allocator;
    const dirs = try resolveDoctorDeviceDirs(
        allocator,
        "/usr/local/bin/padctl --config-dir /usr/local/share/padctl/devices",
    );
    defer paths.freeConfigDirs(allocator, dirs);
    try testing.expectEqualStrings("/usr/local/share/padctl/devices", dirs[0]);
    // The hardcoded /usr/share must not be the only/primary search dir.
    try testing.expect(!std.mem.eql(u8, dirs[0], "/usr/share/padctl/devices"));
}

test "doctor: resolveDoctorDeviceDirs: ostree devices found outside /usr/share" {
    // Regression for #355: device TOMLs live ONLY under /usr/local (ostree
    // prefix). The old code scanned a hardcoded /usr/share and found nothing,
    // blanking the [supported devices] section. resolveDoctorDeviceDirs must
    // surface the ExecStart --config-dir so collectDeviceEntries finds them.
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp_path);

    try tmp.dir.makePath("usr/local/share/padctl/devices");
    {
        var f = try tmp.dir.createFile("usr/local/share/padctl/devices/foo.toml", .{});
        defer f.close();
        try f.writeAll("[device]\nname = \"foo\"\nvid = 0x1234\npid = 0x5678\n");
    }

    const cfg_dir = try std.fmt.allocPrint(allocator, "{s}/usr/local/share/padctl/devices", .{tmp_path});
    defer allocator.free(cfg_dir);
    const exec_start = try std.fmt.allocPrint(allocator, "{s}/usr/local/bin/padctl --config-dir {s}", .{ tmp_path, cfg_dir });
    defer allocator.free(exec_start);

    const dirs = try resolveDoctorDeviceDirsWith(allocator, exec_start, &.{});
    defer paths.freeConfigDirs(allocator, dirs);
    try testing.expectEqualStrings(cfg_dir, dirs[0]);

    var entries = try udev.collectDeviceEntries(allocator, dirs);
    defer udev.freeDeviceEntries(allocator, &entries);
    try testing.expectEqual(@as(usize, 1), entries.items.len);
    try testing.expectEqual(@as(u16, 0x1234), entries.items[0].vid);
    try testing.expectEqual(@as(u16, 0x5678), entries.items[0].pid);

    // Falsifiability anchor: a parallel-prefix dir WITHOUT the fixture TOML
    // (mirroring the old hardcoded /usr/share) yields zero entries, i.e. the
    // section would have been blank under the old behavior.
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    const tmp2_path = try tmp2.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp2_path);
    try tmp2.dir.makePath("share/padctl/devices");
    const empty_dir = try std.fmt.allocPrint(allocator, "{s}/share/padctl/devices", .{tmp2_path});
    defer allocator.free(empty_dir);

    var old = try udev.collectDeviceEntries(allocator, &.{empty_dir});
    defer udev.freeDeviceEntries(allocator, &old);
    try testing.expectEqual(@as(usize, 0), old.items.len);
}

test "doctor: printSupportedDevices prints scanned paths and count when zero" {
    const allocator = testing.allocator;
    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(allocator);

    try printSupportedDevices(allocator, &.{}, null, &.{}, buf.writer(allocator));
    const out = buf.items;

    // Must not be a blank section: header + observability lines are present.
    try testing.expect(std.mem.indexOf(u8, out, "[supported devices]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "scanned:") != null);
    try testing.expect(std.mem.indexOf(u8, out, "device(s)") != null);
}

test "doctor: printSupportedDevices finds device via ExecStart config-dir" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp_path);

    try tmp.dir.makePath("devices");
    {
        var f = try tmp.dir.createFile("devices/foo.toml", .{});
        defer f.close();
        try f.writeAll("[device]\nname = \"foo\"\nvid = 0x1234\npid = 0x5678\n");
    }

    const dev_dir = try std.fmt.allocPrint(allocator, "{s}/devices", .{tmp_path});
    defer allocator.free(dev_dir);
    const exec_start = try std.fmt.allocPrint(allocator, "{s}/bin/padctl --config-dir {s}", .{ tmp_path, dev_dir });
    defer allocator.free(exec_start);

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(allocator);
    try printSupportedDevices(allocator, &.{}, exec_start, &.{}, buf.writer(allocator));
    const out = buf.items;

    try testing.expect(std.mem.indexOf(u8, out, "found 1 device(s)") != null);
    try testing.expect(std.mem.indexOf(u8, out, dev_dir) != null);
    try testing.expect(std.mem.indexOf(u8, out, "0x1234:0x5678") != null);
}

test "doctor: firstExistingDir: skips leading non-existent dir" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp_path);

    try tmp.dir.makePath("exists");
    const exists = try std.fmt.allocPrint(allocator, "{s}/exists", .{tmp_path});
    defer allocator.free(exists);

    const got = firstExistingDir(&.{ "/nonexistent/padctl/zzz", exists, "/another/missing" });
    try testing.expectEqualStrings(exists, got);
}

test "doctor: firstExistingDir: falls back to dirs[0] when none exist" {
    const got = firstExistingDir(&.{ "/nonexistent/a", "/nonexistent/b" });
    try testing.expectEqualStrings("/nonexistent/a", got);
}

test "doctor: probeUsbPresence: not present (different vid)" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp_path);

    try tmp.dir.makePath("sys/bus/usb/devices/1-2");
    {
        var f = try tmp.dir.createFile("sys/bus/usb/devices/1-2/idVendor", .{});
        defer f.close();
        try f.writeAll("0000\n");
    }
    {
        var f = try tmp.dir.createFile("sys/bus/usb/devices/1-2/idProduct", .{});
        defer f.close();
        try f.writeAll("0000\n");
    }

    const result = try probeUsbPresence(allocator, 0x37d7, 0x2401, tmp_path);
    defer result.deinit(allocator);

    try testing.expect(!result.present);
}
