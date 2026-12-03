const std = @import("std");
const device = @import("../config/device.zig");
const mapping = @import("../config/mapping.zig");
const DeviceConfig = device.DeviceConfig;

pub const ValidationError = struct {
    file: []const u8,
    message: []const u8,

    pub fn deinit(self: ValidationError, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        allocator.free(self.message);
    }
};

pub const FileKind = enum { device, mapping };

// Heuristic: a device config has a `[device]` section header. Mapping configs
// never declare `[device]` (their schema starts with top-level `name`/`remap`/
// `[[layer]]`/etc.), so the presence of a `[device]` line is a reliable
// discriminator that does not require fully parsing the file first.
pub fn detectFileKind(content: []const u8) FileKind {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.eql(u8, line, "[device]") or
            std.mem.startsWith(u8, line, "[device.") or
            std.mem.startsWith(u8, line, "[[device."))
            return .device;
    }
    return .mapping;
}

const valid_checksum_algos = [_][]const u8{ "crc32", "xor", "sum8" };

fn isValidChecksumAlgo(algo: []const u8) bool {
    for (valid_checksum_algos) |a| {
        if (std.mem.eql(u8, algo, a)) return true;
    }
    return false;
}

fn sameMatches(a: []const device.MatchConfig, b: []const device.MatchConfig) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.offset != y.offset or !std.mem.eql(i64, x.expect, y.expect)) return false;
    }
    return true;
}

fn addError(
    errors: *std.ArrayList(ValidationError),
    allocator: std.mem.Allocator,
    file: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const msg = try std.fmt.allocPrint(allocator, fmt, args);
    const file_copy = try allocator.dupe(u8, file);
    try errors.append(allocator, .{ .file = file_copy, .message = msg });
}

// Passes 5–7 on an already-parsed config (passes 1–4 are handled by device.parseFile).
fn validateExtended(
    cfg: *const DeviceConfig,
    file: []const u8,
    errors: *std.ArrayList(ValidationError),
    allocator: std.mem.Allocator,
) !void {
    const libusb = device.usesLibusb(cfg);
    for (cfg.report) |report| {
        // report.size must fit a read buffer or every report is silently dropped.
        if (report.size < 0 or report.size > device.MAX_REPORT_SIZE) {
            try addError(errors, allocator, file, "report '{s}': size {d} exceeds max readable report size {d} bytes — reports this large are never delivered", .{ report.name, report.size, device.MAX_REPORT_SIZE });
        } else if (libusb and report.size > device.LIBUSB_SLOT_SIZE) {
            try addError(errors, allocator, file, "report '{s}': size {d} exceeds the {d}-byte libusb read slot — vendor/suppress transports truncate reads to {d} bytes", .{ report.name, report.size, device.LIBUSB_SLOT_SIZE, device.LIBUSB_SLOT_SIZE });
        }
    }

    for (cfg.report) |report| {
        // Pass 5: button_group bit_index < 8 * group_size
        if (report.button_group) |bg| {
            const max_bits = @as(i64, bg.source.size) * 8;
            var it = bg.map.map.iterator();
            while (it.next()) |entry| {
                const bit_idx = entry.value_ptr.*;
                if (bit_idx < 0 or bit_idx >= max_bits) {
                    try addError(errors, allocator, file, "report '{s}': button '{s}' bit_index {d} out of range (group size {d} bytes = {d} bits)", .{ report.name, entry.key_ptr.*, bit_idx, bg.source.size, max_bits });
                }
            }
        }
    }

    // Pass 6: match overlap — reports sharing the same interface and same match.offset + expect
    for (cfg.report, 0..) |r1, i| {
        const m1 = r1.match orelse continue;
        for (cfg.report[i + 1 ..]) |r2| {
            const m2 = r2.match orelse continue;
            if (r1.interface != r2.interface) continue;
            if (!sameMatches(m1, m2)) continue;
            try addError(errors, allocator, file, "reports '{s}' and '{s}' have identical match conditions (interface {d}, offset {d})", .{ r1.name, r2.name, r1.interface, m1[0].offset });
        }
    }

    // Pass 7: checksum algo must be in known set
    for (cfg.report) |report| {
        const cs = report.checksum orelse continue;
        if (!isValidChecksumAlgo(cs.algo)) {
            try addError(errors, allocator, file, "report '{s}': unknown checksum algo '{s}' (valid: crc32, xor, sum8)", .{ report.name, cs.algo });
        }
    }

    // Pass 8: report.interface and commands.*.interface must reference a declared device.interface id
    for (cfg.report) |report| {
        var found = false;
        for (cfg.device.interface) |iface| {
            if (iface.id == report.interface) {
                found = true;
                break;
            }
        }
        if (!found) {
            try addError(errors, allocator, file, "report '{s}': interface {d} not declared in device.interface", .{ report.name, report.interface });
        }
    }
    if (cfg.commands) |cmds| {
        var it = cmds.map.iterator();
        while (it.next()) |entry| {
            const cmd = entry.value_ptr.*;
            var found = false;
            for (cfg.device.interface) |iface| {
                if (iface.id == cmd.interface) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                try addError(errors, allocator, file, "command '{s}': interface {d} not declared in device.interface", .{ entry.key_ptr.*, cmd.interface });
            }
        }
    }
}

// Pass 9: unknown keys in known device tables — typo'd keys parse cleanly but
// are silently dropped, so surface them as diagnostics.
fn lintDeviceFields(
    content: []const u8,
    file: []const u8,
    errors: *std.ArrayList(ValidationError),
    allocator: std.mem.Allocator,
) !void {
    var findings = device.lintUnknownFields(allocator, content) catch return;
    defer findings.deinit(allocator);
    for (findings.items) |f| {
        if (f.table.len == 0) {
            try addError(errors, allocator, file, "unknown key '{s}' at top-level (line {d}) — typo or misplaced field?", .{ f.unknown_key, f.line });
        } else {
            try addError(errors, allocator, file, "unknown key '{s}' inside [{s}] (line {d}) — typo or misplaced field?", .{ f.unknown_key, f.table, f.line });
        }
    }
}

/// Validate a single TOML file. Auto-detects device vs mapping schema by
/// scanning for a `[device]` header. Returns a slice of errors (caller owns,
/// call freeErrors). Exit semantics: 0 errors = valid, >0 = invalid.
pub fn validateFile(
    path: []const u8,
    allocator: std.mem.Allocator,
) ![]ValidationError {
    var errors = std.ArrayList(ValidationError){};
    errdefer {
        for (errors.items) |e| e.deinit(allocator);
        errors.deinit(allocator);
    }

    const content = std.fs.cwd().readFileAlloc(allocator, path, 1024 * 1024) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "parse/schema error: {}", .{err});
        const file_copy = try allocator.dupe(u8, path);
        try errors.append(allocator, .{ .file = file_copy, .message = msg });
        return errors.toOwnedSlice(allocator);
    };
    defer allocator.free(content);

    switch (detectFileKind(content)) {
        .device => {
            // Parse without validate() so validateExtended can emit detailed
            // diagnostics (e.g. "interface 99 not declared") that validate()'s
            // fail-closed error.InvalidConfig would otherwise mask. Then run
            // validate() to surface any remaining fail-closed checks.
            const parsed = device.parseStringRawSource(allocator, content, path) catch |err| {
                const msg = try std.fmt.allocPrint(allocator, "parse/schema error: {}", .{err});
                const file_copy = try allocator.dupe(u8, path);
                try errors.append(allocator, .{ .file = file_copy, .message = msg });
                return errors.toOwnedSlice(allocator);
            };
            defer parsed.deinit();
            try validateExtended(&parsed.value, path, &errors, allocator);
            try lintDeviceFields(content, path, &errors, allocator);
            if (errors.items.len == 0) {
                device.validate(&parsed.value) catch |err| {
                    const msg = try std.fmt.allocPrint(allocator, "schema error: {}", .{err});
                    const file_copy = try allocator.dupe(u8, path);
                    try errors.append(allocator, .{ .file = file_copy, .message = msg });
                };
            }
        },
        .mapping => {
            const parsed = mapping.parseString(allocator, content) catch |err| {
                const msg = try std.fmt.allocPrint(allocator, "parse/schema error: {}", .{err});
                const file_copy = try allocator.dupe(u8, path);
                try errors.append(allocator, .{ .file = file_copy, .message = msg });
                return errors.toOwnedSlice(allocator);
            };
            defer parsed.deinit();
            mapping.clampNumericRanges(@constCast(&parsed.value));
            mapping.validate(&parsed.value) catch |err| {
                const msg = try std.fmt.allocPrint(allocator, "mapping validation error: {}", .{err});
                const file_copy = try allocator.dupe(u8, path);
                try errors.append(allocator, .{ .file = file_copy, .message = msg });
            };
            var remap_findings = try mapping.collectRemapFindings(allocator, &parsed.value);
            defer remap_findings.deinit(allocator);
            for (remap_findings.items) |f| {
                const msg = try mapping.remapFindingMessage(allocator, f);
                defer allocator.free(msg);
                try addError(&errors, allocator, path, "{s}", .{msg});
            }
        },
    }
    return errors.toOwnedSlice(allocator);
}

pub fn freeErrors(errors: []ValidationError, allocator: std.mem.Allocator) void {
    for (errors) |e| e.deinit(allocator);
    allocator.free(errors);
}

// --- tests ---

const testing = std.testing;

const valid_toml =
    \\[device]
    \\name = "T"
    \\vid = 1
    \\pid = 2
    \\[[device.interface]]
    \\id = 0
    \\class = "hid"
    \\[[report]]
    \\name = "r"
    \\interface = 0
    \\size = 8
    \\[report.match]
    \\offset = 0
    \\expect = [0x01]
    \\[report.button_group]
    \\source = { offset = 1, size = 1 }
    \\map = { A = 0, B = 1 }
    \\[report.checksum]
    \\algo = "sum8"
    \\range = [0, 6]
    \\expect = { offset = 7, type = "u8" }
    \\[output]
    \\name = "T"
;

fn validateString(allocator: std.mem.Allocator, content: []const u8) ![]ValidationError {
    // Write to a temp file, then validate
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(.{ .sub_path = "test.toml", .data = content });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp_dir.dir.realpath("test.toml", &buf);
    return validateFile(path, allocator);
}

test "validate: valid config: 0 errors" {
    const allocator = testing.allocator;
    const errors = try validateString(allocator, valid_toml);
    defer freeErrors(errors, allocator);
    try testing.expectEqual(@as(usize, 0), errors.len);
}

test "validate: bit_index out of range: error reported" {
    const allocator = testing.allocator;
    const bad =
        \\[device]
        \\name = "T"
        \\vid = 1
        \\pid = 2
        \\[[device.interface]]
        \\id = 0
        \\class = "hid"
        \\[[report]]
        \\name = "r"
        \\interface = 0
        \\size = 8
        \\[report.button_group]
        \\source = { offset = 0, size = 1 }
        \\map = { A = 8 }
        \\[output]
        \\name = "T"
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expect(errors.len > 0);
}

test "validate: match overlap: error reported" {
    const allocator = testing.allocator;
    const bad =
        \\[device]
        \\name = "T"
        \\vid = 1
        \\pid = 2
        \\[[device.interface]]
        \\id = 0
        \\class = "hid"
        \\[[report]]
        \\name = "r1"
        \\interface = 0
        \\size = 8
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[[report]]
        \\name = "r2"
        \\interface = 0
        \\size = 8
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[output]
        \\name = "T"
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expect(errors.len > 0);
}

test "validate: unknown checksum algo: error reported" {
    const allocator = testing.allocator;
    const bad =
        \\[device]
        \\name = "T"
        \\vid = 1
        \\pid = 2
        \\[[device.interface]]
        \\id = 0
        \\class = "hid"
        \\[[report]]
        \\name = "r"
        \\interface = 0
        \\size = 8
        \\[report.checksum]
        \\algo = "md5"
        \\range = [0, 6]
        \\expect = { offset = 6, type = "u16le" }
        \\[output]
        \\name = "T"
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expect(errors.len > 0);
    var found = false;
    for (errors) |e| {
        if (std.mem.indexOf(u8, e.message, "md5") != null) found = true;
    }
    try testing.expect(found);
}

test "validate: offset boundary exact: 60 + u32le in 64-byte report is valid" {
    const allocator = testing.allocator;
    const good =
        \\[device]
        \\name = "T"
        \\vid = 1
        \\pid = 2
        \\[[device.interface]]
        \\id = 0
        \\class = "hid"
        \\[[report]]
        \\name = "r"
        \\interface = 0
        \\size = 64
        \\[report.fields]
        \\x = { offset = 60, type = "u32le" }
        \\[output]
        \\name = "T"
    ;
    const errors = try validateString(allocator, good);
    defer freeErrors(errors, allocator);
    try testing.expectEqual(@as(usize, 0), errors.len);
}

test "validate: offset out of bounds: 61 + u32le in 64-byte report is error" {
    const allocator = testing.allocator;
    const bad =
        \\[device]
        \\name = "T"
        \\vid = 1
        \\pid = 2
        \\[[device.interface]]
        \\id = 0
        \\class = "hid"
        \\[[report]]
        \\name = "r"
        \\interface = 0
        \\size = 64
        \\[report.fields]
        \\x = { offset = 61, type = "u32le" }
        \\[output]
        \\name = "T"
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expect(errors.len > 0);
}

test "validate: validate devices/sony/dualsense.toml: 0 errors" {
    const allocator = testing.allocator;
    const errors = try validateFile("devices/sony/dualsense.toml", allocator);
    defer freeErrors(errors, allocator);
    if (errors.len > 0) {
        for (errors) |e| std.debug.print("  error: {s}\n", .{e.message});
    }
    try testing.expectEqual(@as(usize, 0), errors.len);
}

test "validate: validate devices/nintendo/switch-pro.toml: 0 errors" {
    const allocator = testing.allocator;
    const errors = try validateFile("devices/nintendo/switch-pro.toml", allocator);
    defer freeErrors(errors, allocator);
    if (errors.len > 0) {
        for (errors) |e| std.debug.print("  error: {s}\n", .{e.message});
    }
    try testing.expectEqual(@as(usize, 0), errors.len);
}

test "validate: validate devices/8bitdo/ultimate.toml: 0 errors" {
    const allocator = testing.allocator;
    const errors = try validateFile("devices/8bitdo/ultimate.toml", allocator);
    defer freeErrors(errors, allocator);
    if (errors.len > 0) {
        for (errors) |e| std.debug.print("  error: {s}\n", .{e.message});
    }
    try testing.expectEqual(@as(usize, 0), errors.len);
}

test "validate: validate devices/microsoft/xbox-elite.toml: 0 errors" {
    const allocator = testing.allocator;
    const errors = try validateFile("devices/microsoft/xbox-elite.toml", allocator);
    defer freeErrors(errors, allocator);
    if (errors.len > 0) {
        for (errors) |e| std.debug.print("  error: {s}\n", .{e.message});
    }
    try testing.expectEqual(@as(usize, 0), errors.len);
}

test "validate: undeclared interface in report: error reported" {
    const allocator = testing.allocator;
    const bad =
        \\[device]
        \\name = "T"
        \\vid = 1
        \\pid = 2
        \\[[device.interface]]
        \\id = 0
        \\class = "hid"
        \\[[report]]
        \\name = "r"
        \\interface = 99
        \\size = 8
        \\[output]
        \\name = "T"
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expect(errors.len > 0);
    var found = false;
    for (errors) |e| {
        if (std.mem.indexOf(u8, e.message, "interface 99") != null) found = true;
    }
    try testing.expect(found);
}

test "validate: report.size over 512-byte cap: actionable error reported" {
    const allocator = testing.allocator;
    const bad =
        \\[device]
        \\name = "T"
        \\vid = 1
        \\pid = 2
        \\[[device.interface]]
        \\id = 0
        \\class = "hid"
        \\[[report]]
        \\name = "r"
        \\interface = 0
        \\size = 600
        \\[output]
        \\name = "T"
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expect(errors.len > 0);
    var found = false;
    for (errors) |e| {
        if (std.mem.indexOf(u8, e.message, "exceeds max readable report size 512") != null) found = true;
    }
    try testing.expect(found);
}

test "validate: report.size over libusb 64-byte slot on vendor transport: note reported" {
    const allocator = testing.allocator;
    const bad =
        \\[device]
        \\name = "T"
        \\vid = 1
        \\pid = 2
        \\[[device.interface]]
        \\id = 0
        \\class = "vendor"
        \\[[report]]
        \\name = "r"
        \\interface = 0
        \\size = 128
        \\[output]
        \\name = "T"
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    var found = false;
    for (errors) |e| {
        if (std.mem.indexOf(u8, e.message, "libusb read slot") != null) found = true;
    }
    try testing.expect(found);
}

test "validate: device config with unknown key reports actionable error" {
    const allocator = testing.allocator;
    const bad =
        \\[device]
        \\name = "T"
        \\vid = 1
        \\pid = 2
        \\siz = 8
        \\[[device.interface]]
        \\id = 0
        \\class = "hid"
        \\[[report]]
        \\name = "r"
        \\interface = 0
        \\size = 8
        \\[output]
        \\name = "T"
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expect(errors.len > 0);
    var found = false;
    for (errors) |e| {
        if (std.mem.indexOf(u8, e.message, "unknown key 'siz'") != null and
            std.mem.indexOf(u8, e.message, "[device]") != null) found = true;
    }
    try testing.expect(found);
}

test "validate: validate devices/flydigi/vader5.toml: 0 errors" {
    const allocator = testing.allocator;
    const errors = try validateFile("devices/flydigi/vader5.toml", allocator);
    defer freeErrors(errors, allocator);
    if (errors.len > 0) {
        for (errors) |e| std.debug.print("  error: {s}\n", .{e.message});
    }
    try testing.expectEqual(@as(usize, 0), errors.len);
}

// --- file-kind detection ---

test "validate: detectFileKind: explicit [device] header is device" {
    try testing.expectEqual(FileKind.device, detectFileKind("[device]\nname = \"T\"\n"));
}

test "validate: detectFileKind: dotted [device.interface] header is device" {
    try testing.expectEqual(FileKind.device, detectFileKind("[[device.interface]]\nid = 0\n"));
}

test "validate: detectFileKind: comment-only header is mapping" {
    try testing.expectEqual(FileKind.mapping, detectFileKind("# [device] in a comment\nname = \"x\"\n"));
}

test "validate: detectFileKind: mapping with [[layer]] is mapping" {
    try testing.expectEqual(
        FileKind.mapping,
        detectFileKind("[[layer]]\nname = \"aim\"\ntrigger = \"RB\"\n"),
    );
}

test "validate: detectFileKind: empty content defaults to mapping" {
    try testing.expectEqual(FileKind.mapping, detectFileKind(""));
}

// --- mapping config validation ---

test "validate: mapping config with [[layer]] passes" {
    const allocator = testing.allocator;
    const fps_template =
        \\# Generated by padctl config init
        \\# Device: Flydigi Vader 5 Pro
        \\
        \\[[layer]]
        \\name = "aim"
        \\trigger = "RB"
        \\activation = "hold"
        \\
        \\[layer.stick_right]
        \\mode = "mouse"
        \\sensitivity = 1.5
        \\
    ;
    const errors = try validateString(allocator, fps_template);
    defer freeErrors(errors, allocator);
    if (errors.len > 0) {
        for (errors) |e| std.debug.print("  error: {s}\n", .{e.message});
    }
    try testing.expectEqual(@as(usize, 0), errors.len);
}

test "validate: minimal mapping (header comments only) passes" {
    const allocator = testing.allocator;
    const minimal =
        \\# Generated by padctl config init
        \\# Device: Test
        \\
    ;
    const errors = try validateString(allocator, minimal);
    defer freeErrors(errors, allocator);
    try testing.expectEqual(@as(usize, 0), errors.len);
}

test "validate: mapping with [dpad] arrows passes (fighting template)" {
    const allocator = testing.allocator;
    const fighting =
        \\[dpad]
        \\mode = "arrows"
        \\
    ;
    const errors = try validateString(allocator, fighting);
    defer freeErrors(errors, allocator);
    try testing.expectEqual(@as(usize, 0), errors.len);
}

test "validate: mapping with macro reference but no macro defined fails" {
    const allocator = testing.allocator;
    const bad =
        \\[remap]
        \\M1 = "macro:undefined_macro"
        \\
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expect(errors.len > 0);
}

test "validate: mapping with bad layer activation fails" {
    const allocator = testing.allocator;
    const bad =
        \\[[layer]]
        \\name = "aim"
        \\trigger = "RB"
        \\activation = "bogus"
        \\
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expect(errors.len > 0);
}

test "validate: mapping with unknown remap key reports error with suggestion" {
    const allocator = testing.allocator;
    const bad =
        \\[remap]
        \\M11 = "KEY_F13"
        \\
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings(
        "[remap] key 'M11' is not a button name (did you mean 'M1'?)",
        errors[0].message,
    );
}

test "validate: mapping with unknown remap string target reports error with suggestion" {
    const allocator = testing.allocator;
    const bad =
        \\[remap]
        \\M1 = "KEY_F13X"
        \\
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings(
        "[remap] target 'KEY_F13X' for key 'M1' is not a valid target (did you mean 'KEY_F13'?)",
        errors[0].message,
    );
}

test "validate: mapping with unknown key in [layer.remap] reports layer.remap location" {
    const allocator = testing.allocator;
    const bad =
        \\[[layer]]
        \\name = "fn"
        \\trigger = "Select"
        \\
        \\[layer.remap]
        \\M11 = "KEY_F1"
        \\
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings(
        "[layer.remap] key 'M11' is not a button name (did you mean 'M1'?)",
        errors[0].message,
    );
}

test "validate: mapping with unknown remap key/target without close match has no suggestion" {
    const allocator = testing.allocator;
    const bad =
        \\[remap]
        \\Bogus99 = "totally_unknown"
        \\
    ;
    const errors = try validateString(allocator, bad);
    defer freeErrors(errors, allocator);
    try testing.expectEqual(@as(usize, 2), errors.len);
    for (errors) |e| {
        try testing.expect(std.mem.indexOf(u8, e.message, "did you mean") == null);
    }
}

test "validate: all shipped examples/mappings/*.toml validate clean" {
    const allocator = testing.allocator;
    var dir = try std.fs.cwd().openDir("examples/mappings", .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    var checked: usize = 0;
    while (try it.next()) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".toml")) continue;
        const path = try std.fmt.allocPrint(allocator, "examples/mappings/{s}", .{entry.name});
        defer allocator.free(path);
        const errors = try validateFile(path, allocator);
        defer freeErrors(errors, allocator);
        if (errors.len > 0) {
            for (errors) |e| std.debug.print("  {s}: {s}\n", .{ e.file, e.message });
        }
        try testing.expectEqual(@as(usize, 0), errors.len);
        checked += 1;
    }
    try testing.expect(checked >= 3);
}

test "validate: mapping with overflow gyro sensitivity passes (clamped before validate)" {
    const allocator = testing.allocator;
    const toml_content =
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity = 1.0e40
        \\
    ;
    const errors = try validateString(allocator, toml_content);
    defer freeErrors(errors, allocator);
    try testing.expectEqual(@as(usize, 0), errors.len);
}
