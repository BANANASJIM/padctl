const std = @import("std");
const state = @import("state.zig");
const device = @import("../config/device.zig");

pub const GamepadStateDelta = state.GamepadStateDelta;
pub const ButtonId = state.ButtonId;
pub const DeviceConfig = device.DeviceConfig;
pub const ReportConfig = device.ReportConfig;

pub const ProcessError = error{ ChecksumMismatch, MalformedConfig };

// --- compile-time type catalogue ---

pub const FieldType = enum { u8, i8, u16le, i16le, u16be, i16be, u32le, i32le, u32be, i32be };

pub fn parseFieldType(s: []const u8) ?FieldType {
    return std.meta.stringToEnum(FieldType, s);
}

pub fn typeMaxByTag(t: FieldType) i64 {
    return switch (t) {
        .u8 => 255,
        .i8 => 127,
        .u16le, .u16be => 65535,
        .i16le, .i16be => 32767,
        .u32le, .u32be => 4294967295,
        .i32le, .i32be => 2147483647,
    };
}

pub fn readFieldByTag(raw: []const u8, off: usize, t: FieldType) i64 {
    return switch (t) {
        .u8 => raw[off],
        .i8 => @as(i8, @bitCast(raw[off])),
        .u16le => std.mem.readInt(u16, raw[off..][0..2], .little),
        .i16le => std.mem.readInt(i16, raw[off..][0..2], .little),
        .u16be => std.mem.readInt(u16, raw[off..][0..2], .big),
        .i16be => std.mem.readInt(i16, raw[off..][0..2], .big),
        .u32le => std.mem.readInt(u32, raw[off..][0..4], .little),
        .i32le => std.mem.readInt(i32, raw[off..][0..4], .little),
        .u32be => std.mem.readInt(u32, raw[off..][0..4], .big),
        .i32be => std.mem.readInt(i32, raw[off..][0..4], .big),
    };
}

// --- bits DSL: sub-byte / cross-byte field extraction ---

pub fn extractBits(raw: []const u8, byte_offset: u16, start_bit: u3, bit_count: u6) u32 {
    const needed: u8 = (@as(u8, start_bit) + @as(u8, bit_count) + 7) / 8;
    var val: u32 = 0;
    for (0..needed) |i| {
        val |= @as(u32, raw[byte_offset + i]) << @intCast(i * 8);
    }
    val >>= start_bit;
    if (bit_count == 0) return 0;
    if (bit_count >= 32) return val;
    const shift: u5 = @intCast(bit_count);
    return val & ((@as(u32, 1) << shift) - 1);
}

pub fn signExtend(val: u32, bit_count: u6) i32 {
    if (bit_count == 0 or bit_count >= 32) return @bitCast(val);
    const shift: u5 = @intCast(32 - @as(u8, bit_count));
    return @as(i32, @bitCast(val << shift)) >> shift;
}

// Full scale of a bit field: the largest value it can carry.  Unsigned fields
// span 0..2^len-1, signed fields -2^(len-1)..2^(len-1)-1, so the positive
// maximum is 2^len-1 and 2^(len-1)-1 respectively.
pub fn bitsFullScale(bit_count: u6, is_signed: bool) i64 {
    const width: u32 = @min(@as(u32, bit_count), 32);
    const effective = if (is_signed) (if (width == 0) 0 else width - 1) else width;
    if (effective == 0) return 0;
    return (@as(i64, 1) << @intCast(effective)) - 1;
}

// --- compile-time field name catalogue ---

pub const FieldTag = enum {
    ax,
    ay,
    rx,
    ry,
    lt,
    rt,
    gyro_x,
    gyro_y,
    gyro_z,
    accel_x,
    accel_y,
    accel_z,
    touch0_x,
    touch0_y,
    touch1_x,
    touch1_y,
    touch0_active,
    touch1_active,
    battery_level,
    dpad,
    unknown,
};

pub fn parseFieldTag(name: []const u8) FieldTag {
    if (std.mem.eql(u8, name, "left_x") or std.mem.eql(u8, name, "ax")) return .ax;
    if (std.mem.eql(u8, name, "left_y") or std.mem.eql(u8, name, "ay")) return .ay;
    if (std.mem.eql(u8, name, "right_x") or std.mem.eql(u8, name, "rx")) return .rx;
    if (std.mem.eql(u8, name, "right_y") or std.mem.eql(u8, name, "ry")) return .ry;
    if (std.mem.eql(u8, name, "lt")) return .lt;
    if (std.mem.eql(u8, name, "rt")) return .rt;
    if (std.mem.eql(u8, name, "gyro_x")) return .gyro_x;
    if (std.mem.eql(u8, name, "gyro_y")) return .gyro_y;
    if (std.mem.eql(u8, name, "gyro_z")) return .gyro_z;
    if (std.mem.eql(u8, name, "accel_x")) return .accel_x;
    if (std.mem.eql(u8, name, "accel_y")) return .accel_y;
    if (std.mem.eql(u8, name, "accel_z")) return .accel_z;
    if (std.mem.eql(u8, name, "touch0_x")) return .touch0_x;
    if (std.mem.eql(u8, name, "touch0_y")) return .touch0_y;
    if (std.mem.eql(u8, name, "touch1_x")) return .touch1_x;
    if (std.mem.eql(u8, name, "touch1_y")) return .touch1_y;
    if (std.mem.eql(u8, name, "touch0_active")) return .touch0_active;
    if (std.mem.eql(u8, name, "touch1_active")) return .touch1_active;
    if (std.mem.eql(u8, name, "battery_level")) return .battery_level;
    if (std.mem.eql(u8, name, "dpad")) return .dpad;
    return .unknown;
}

fn saturateCast(comptime T: type, val: i64) T {
    if (val > std.math.maxInt(T)) return std.math.maxInt(T);
    if (val < std.math.minInt(T)) return std.math.minInt(T);
    return @intCast(val);
}

fn applyFieldTag(delta: *GamepadStateDelta, tag: FieldTag, val: i64) void {
    switch (tag) {
        .ax => delta.ax = saturateCast(i16, val),
        .ay => delta.ay = saturateCast(i16, val),
        .rx => delta.rx = saturateCast(i16, val),
        .ry => delta.ry = saturateCast(i16, val),
        .lt => delta.lt = saturateCast(u8, val),
        .rt => delta.rt = saturateCast(u8, val),
        .gyro_x => delta.gyro_x = saturateCast(i16, val),
        .gyro_y => delta.gyro_y = saturateCast(i16, val),
        .gyro_z => delta.gyro_z = saturateCast(i16, val),
        .accel_x => delta.accel_x = saturateCast(i16, val),
        .accel_y => delta.accel_y = saturateCast(i16, val),
        .accel_z => delta.accel_z = saturateCast(i16, val),
        .touch0_x => delta.touch0_x = saturateCast(i16, val),
        .touch0_y => delta.touch0_y = saturateCast(i16, val),
        .touch1_x => delta.touch1_x = saturateCast(i16, val),
        .touch1_y => delta.touch1_y = saturateCast(i16, val),
        .touch0_active => delta.touch0_active = val != 0,
        .touch1_active => delta.touch1_active = val != 0,
        .battery_level => delta.battery_level = saturateCast(u8, val),
        .dpad => {
            const bits = delta.buttons orelse 0;
            delta.buttons = (bits & ~DPAD_BUTTON_MASK) | decodeDpadHat(val);
        },
        .unknown => {},
    }
}

fn btnBit(id: state.ButtonId) u64 {
    return @as(u64, 1) << @as(u6, @intCast(@intFromEnum(id)));
}

pub const DPAD_BUTTON_MASK: u64 = btnBit(.DPadUp) | btnBit(.DPadDown) |
    btnBit(.DPadLeft) | btnBit(.DPadRight);

pub fn decodeDpadHat(val: i64) u64 {
    // HID hat switch: 0=N, 1=NE, 2=E, 3=SE, 4=S, 5=SW, 6=W, 7=NW, 8+=neutral.
    const HAT_BITS = [8]u64{
        btnBit(.DPadUp),
        btnBit(.DPadUp) | btnBit(.DPadRight),
        btnBit(.DPadRight),
        btnBit(.DPadDown) | btnBit(.DPadRight),
        btnBit(.DPadDown),
        btnBit(.DPadDown) | btnBit(.DPadLeft),
        btnBit(.DPadLeft),
        btnBit(.DPadUp) | btnBit(.DPadLeft),
    };
    if (val >= 0 and val < 8) return HAT_BITS[@intCast(val)];
    return 0;
}

// --- pre-compiled transform chain ---

pub const TransformOp = enum { negate, abs, scale, clamp, deadzone };

pub const CompiledTransform = struct {
    op: TransformOp,
    a: i64 = 0,
    b: i64 = 0,
};

pub const MAX_TRANSFORMS = state.MAX_TRANSFORMS;

pub const CompiledTransformChain = struct {
    items: [MAX_TRANSFORMS]CompiledTransform = undefined,
    len: u8 = 0,
    // Full scale of the source field: the `scale` denominator and the point at
    // which `negate`/`abs` saturate.  Standard fields take it from their type,
    // bit fields from their declared width (see `bitsFullScale`).
    t_max: i64,
};

pub fn compileTransformChain(chain: []const u8, t_max: i64) CompiledTransformChain {
    var result = CompiledTransformChain{ .t_max = t_max };
    var pos: usize = 0;
    var depth: usize = 0;
    var seg_start: usize = 0;
    while (pos < chain.len) : (pos += 1) {
        switch (chain[pos]) {
            '(' => depth += 1,
            ')' => if (depth > 0) {
                depth -= 1;
            },
            ',' => if (depth == 0) {
                if (result.len < MAX_TRANSFORMS) {
                    result.items[result.len] = compileTransformSeg(std.mem.trim(u8, chain[seg_start..pos], " \t"));
                    result.len += 1;
                } else {
                    std.log.warn("transform chain exceeds max {d}, ignoring segment", .{MAX_TRANSFORMS});
                }
                seg_start = pos + 1;
            },
            else => {},
        }
    }
    if (result.len < MAX_TRANSFORMS) {
        result.items[result.len] = compileTransformSeg(std.mem.trim(u8, chain[seg_start..], " \t"));
        result.len += 1;
    } else {
        std.log.warn("transform chain exceeds max {d}, ignoring segment", .{MAX_TRANSFORMS});
    }
    return result;
}

fn compileTransformSeg(seg: []const u8) CompiledTransform {
    if (std.mem.eql(u8, seg, "negate")) return .{ .op = .negate };
    if (std.mem.eql(u8, seg, "abs")) return .{ .op = .abs };
    if (std.mem.startsWith(u8, seg, "scale(")) {
        const args = parseArgs2(seg);
        return .{ .op = .scale, .a = args.a, .b = args.b };
    }
    if (std.mem.startsWith(u8, seg, "clamp(")) {
        const args = parseArgs2(seg);
        return .{ .op = .clamp, .a = args.a, .b = args.b };
    }
    if (std.mem.startsWith(u8, seg, "deadzone(")) {
        return .{ .op = .deadzone, .a = parseArgs1(seg) };
    }
    std.log.warn("unrecognized transform segment '{s}', treating as deadzone(0)", .{seg});
    return .{ .op = .deadzone, .a = 0 };
}

pub fn runTransformChain(initial: i64, chain: *const CompiledTransformChain) i64 {
    var val = initial;
    const t_max = chain.t_max;
    for (chain.items[0..chain.len]) |tr| {
        // Lean oracle (formal/lean/Padctl/Transform.lean): negate/abs saturate
        // at the single type-min point `val == Int.negSucc tMax` (= -(t_max+1))
        // to t_max, otherwise raw -val / natAbs. This is a SINGLE-POINT guard,
        // not a range clamp — broadening it would clamp scale→negate stick
        // values to ±t_max (severe real-device regression).
        const type_min: i64 = -(t_max + 1);
        val = switch (tr.op) {
            .negate => if (val == type_min) t_max else if (val == std.math.minInt(i64)) std.math.maxInt(i64) else -val,
            .abs => blk: {
                if (val == type_min) break :blk t_max;
                const clamped = if (val == std.math.minInt(i64)) std.math.maxInt(i64) else val;
                break :blk @intCast(@abs(clamped));
            },
            .scale => blk: {
                if (t_max == 0) break :blk val;
                // Denominator is t_max (positive half of the source range).
                // For unsigned sources this is exact: input range [0, t_max].
                // For signed sources input range is [-t_max-1, t_max]; values
                // below -t_max produce out-of-range output that saturateCast
                // clamps.  In practice, signed types are rarely scaled; the
                // common case is u8 → i16 via scale(-32768, 32767).
                const v: i128 = val;
                break :blk @intCast(@divTrunc(v * (tr.b - tr.a), t_max) + tr.a);
            },
            .clamp => std.math.clamp(val, tr.a, tr.b),
            .deadzone => blk: {
                const t: u64 = if (tr.a < 0) 0 else @intCast(tr.a);
                break :blk if (@abs(val) < t) 0 else val;
            },
        };
    }
    return val;
}

// --- pre-compiled checksum algo ---

pub const ChecksumAlgo = enum { sum8, xor, crc32 };

pub const CompiledChecksum = struct {
    algo: ChecksumAlgo,
    range_start: usize,
    range_end: usize,
    expect_off: usize,
    seed: ?i64,
};

// --- pre-compiled report ---

pub const MAX_FIELDS = 32;
const MAX_BUTTONS = 32;
pub const MAX_REPORTS = 8;

pub const CompiledField = struct {
    tag: FieldTag,
    mode: enum { standard, bits },
    // standard mode
    type_tag: FieldType,
    offset: usize,
    // bits mode
    byte_offset: u16,
    start_bit: u3,
    bit_count: u6,
    is_signed: bool,
    // common
    transforms: CompiledTransformChain,
    has_transform: bool,
};

pub const CompiledButtonEntry = struct {
    btn_id: ButtonId,
    // u6 covers bit indices 0..63 — the full range addressable by a u64
    // `button_group.source` (max 8 bytes). Previously `u5`, which silently
    // panicked in `@intCast` when a device TOML mapped buttons to bits >= 32
    // (e.g. Steam Deck L4/R4 at bits 41/42).
    bit_idx: u6,
};

pub const CompiledButtonGroup = struct {
    src_off: usize,
    src_size: usize,
    entries: [MAX_BUTTONS]CompiledButtonEntry,
    count: u8,
    /// `[report.button_group] partial`: the report owns only `mask` bits.
    partial: bool = false,
    /// Bits of the button word named in `entries`.
    mask: u64 = 0,
};

pub const NoMatch = union(enum) {
    /// No report's match bytes fit; carries the interface's first report.
    no_bytes_match: *const ReportConfig,
    too_short: *const ReportConfig,
    bad_checksum: *const ReportConfig,
};

pub const CompiledSequence = struct {
    offset: usize,
    size: usize,
};

pub const CompiledReport = struct {
    src: *const ReportConfig,
    sequence: ?CompiledSequence = null,
    checksum: ?CompiledChecksum,
    fields: [MAX_FIELDS]CompiledField,
    field_count: u8,
    button_group: ?CompiledButtonGroup,
};

fn compileReport(report: *const ReportConfig) CompiledReport {
    var cr = CompiledReport{
        .src = report,
        .checksum = null,
        .fields = undefined,
        .field_count = 0,
        .button_group = null,
    };

    if (report.sequence) |sq| {
        cr.sequence = .{ .offset = @intCast(sq.offset), .size = @intCast(sq.size) };
    }

    if (report.checksum) |cs| {
        if (std.meta.stringToEnum(ChecksumAlgo, cs.algo)) |algo| {
            cr.checksum = .{
                .algo = algo,
                .range_start = @intCast(cs.range[0]),
                .range_end = @intCast(cs.range[1]),
                .expect_off = @intCast(cs.expect.offset),
                .seed = cs.seed,
            };
        }
    }

    if (report.fields) |fields| {
        var it = fields.map.iterator();
        while (it.next()) |entry| {
            if (cr.field_count >= MAX_FIELDS) break;
            const name = entry.key_ptr.*;
            const fc = entry.value_ptr.*;

            if (fc.bits) |bits| {
                // bits mode
                if (bits.len != 3) continue;
                const is_signed = if (fc.type) |t| std.mem.eql(u8, t, "signed") else false;
                var cf = CompiledField{
                    .tag = parseFieldTag(name),
                    .mode = .bits,
                    .type_tag = .u8,
                    .offset = 0,
                    .byte_offset = @intCast(bits[0]),
                    .start_bit = @intCast(bits[1]),
                    .bit_count = @intCast(bits[2]),
                    .is_signed = is_signed,
                    .transforms = undefined,
                    .has_transform = false,
                };
                if (fc.transform) |tr| {
                    cf.transforms = compileTransformChain(tr, bitsFullScale(cf.bit_count, is_signed));
                    cf.has_transform = true;
                }
                cr.fields[cr.field_count] = cf;
                cr.field_count += 1;
            } else {
                // standard mode
                const type_str = fc.type orelse continue;
                const type_tag = parseFieldType(type_str) orelse continue;
                const offset = fc.offset orelse continue;
                var cf = CompiledField{
                    .tag = parseFieldTag(name),
                    .mode = .standard,
                    .type_tag = type_tag,
                    .offset = @intCast(offset),
                    .byte_offset = 0,
                    .start_bit = 0,
                    .bit_count = 0,
                    .is_signed = false,
                    .transforms = undefined,
                    .has_transform = false,
                };
                if (fc.transform) |tr| {
                    cf.transforms = compileTransformChain(tr, typeMaxByTag(type_tag));
                    cf.has_transform = true;
                }
                cr.fields[cr.field_count] = cf;
                cr.field_count += 1;
            }
        }
    }

    if (report.button_group) |bg| {
        if (bg.source.size > 8) {
            std.log.warn("button_group source.size={d} exceeds u64 (max 8); skipping", .{bg.source.size});
            return cr;
        }
        var cbg = CompiledButtonGroup{
            .src_off = @intCast(bg.source.offset),
            .src_size = @intCast(bg.source.size),
            .entries = undefined,
            .count = 0,
        };
        var it = bg.map.map.iterator();
        while (it.next()) |entry| {
            if (cbg.count >= MAX_BUTTONS) break;
            const btn_name = entry.key_ptr.*;
            const bit_idx = entry.value_ptr.*;
            // Skip out-of-range TOML values rather than panic. A u64
            // `button_group.source` spans bits 0..63; anything outside is
            // unmappable, so the entry is silently dropped (warn-and-skip
            // semantics; device still starts).
            const bit_idx_u6 = std.math.cast(u6, bit_idx) orelse continue;
            if (std.meta.stringToEnum(ButtonId, btn_name)) |btn_id| {
                cbg.entries[cbg.count] = .{
                    .btn_id = btn_id,
                    .bit_idx = bit_idx_u6,
                };
                cbg.count += 1;
                cbg.mask |= btnBit(btn_id);
            }
        }
        cbg.partial = bg.partial;
        cr.button_group = cbg;
    }

    return cr;
}

// --- Interpreter ---

pub const Interpreter = struct {
    compiled: [MAX_REPORTS]CompiledReport,
    report_count: u8,
    has_imu_report: bool = false,

    pub fn init(config: *const DeviceConfig) Interpreter {
        var self = Interpreter{ .compiled = undefined, .report_count = 0, .has_imu_report = false };
        for (config.report) |*report| {
            if (self.report_count >= MAX_REPORTS) break;
            const cr = compileReport(report);
            for (cr.fields[0..cr.field_count]) |cf| {
                switch (cf.tag) {
                    .gyro_x, .gyro_y, .gyro_z, .accel_x, .accel_y, .accel_z => {
                        self.has_imu_report = true;
                        break;
                    },
                    else => {},
                }
            }
            self.compiled[self.report_count] = cr;
            self.report_count += 1;
        }
        return self;
    }

    /// True if any declared [[report]] carries gyro or accelerometer fields.
    pub fn hasImuReport(self: *const Interpreter) bool {
        return self.has_imu_report;
    }

    /// Pure: no I/O and no state between calls. Stale-report filtering is done
    /// by the caller through `core/sequence_gate.zig`.
    pub fn processReport(
        self: *const Interpreter,
        interface_id: u8,
        raw: []const u8,
    ) ProcessError!?GamepadStateDelta {
        const cr = self.matchReport(interface_id, raw) orelse return null;
        if (raw.len < @as(usize, @intCast(cr.src.size))) return null;
        try verifyChecksumCompiled(cr, raw);
        var delta = GamepadStateDelta{};
        extractAndFillCompiled(cr, raw, &delta);
        return delta;
    }

    pub fn firstReportFor(self: *const Interpreter, interface_id: u8) ?*const ReportConfig {
        for (self.compiled[0..self.report_count]) |*cr| {
            if (cr.src.interface == @as(i64, interface_id)) return cr.src;
        }
        return null;
    }

    /// Too short or bad checksum is named over "nothing matched"; it's the real cause.
    pub fn explainNoMatch(self: *const Interpreter, interface_id: u8, raw: []const u8) ?NoMatch {
        var first: ?*const ReportConfig = null;
        for (self.compiled[0..self.report_count]) |*cr| {
            if (cr.src.interface != @as(i64, interface_id)) continue;
            if (first == null) first = cr.src;
            if (cr.src.match) |ms| {
                if (!checkMatches(ms, raw)) continue;
            }
            if (raw.len < @as(usize, @intCast(cr.src.size))) return .{ .too_short = cr.src };
            verifyChecksumCompiled(cr, raw) catch return .{ .bad_checksum = cr.src };
        }
        return if (first) |f| .{ .no_bytes_match = f } else null;
    }

    /// Position of `cr` (a pointer returned by `matchReport`) in compile order.
    pub fn reportIndex(self: *const Interpreter, cr: *const CompiledReport) usize {
        return (@intFromPtr(cr) - @intFromPtr(&self.compiled[0])) / @sizeOf(CompiledReport);
    }

    pub fn matchReport(self: *const Interpreter, interface_id: u8, raw: []const u8) ?*const CompiledReport {
        for (self.compiled[0..self.report_count]) |*cr| {
            if (cr.src.interface != @as(i64, interface_id)) continue;
            if (cr.src.match) |ms| {
                if (!checkMatches(ms, raw)) continue;
            }
            return cr;
        }
        return null;
    }
};

fn checkMatches(ms: []const device.MatchConfig, raw: []const u8) bool {
    for (ms) |m| if (!checkMatch(m, raw)) return false;
    return true;
}

fn checkMatch(m: device.MatchConfig, raw: []const u8) bool {
    const off: usize = @intCast(m.offset);
    if (raw.len < off + m.expect.len) return false;
    for (m.expect, 0..) |byte, i| {
        if (raw[off + i] != @as(u8, @intCast(byte))) return false;
    }
    return true;
}

pub fn verifyChecksumCompiled(cr: *const CompiledReport, raw: []const u8) ProcessError!void {
    const cs = cr.checksum orelse return;
    const data = raw[cs.range_start..cs.range_end];
    switch (cs.algo) {
        .sum8 => {
            var sum: u8 = 0;
            for (data) |b| sum +%= b;
            if (sum != raw[cs.expect_off]) return ProcessError.ChecksumMismatch;
        },
        .xor => {
            var xv: u8 = 0;
            for (data) |b| xv ^= b;
            if (xv != raw[cs.expect_off]) return ProcessError.ChecksumMismatch;
        },
        .crc32 => {
            var crc = std.hash.crc.Crc32IsoHdlc.init();
            if (cs.seed) |seed| {
                const seed_byte: u8 = @intCast(seed & 0xff);
                crc.update(&[_]u8{seed_byte});
            }
            crc.update(data);
            const computed = crc.final();
            const stored = std.mem.readInt(u32, raw[cs.expect_off..][0..4], .little);
            if (computed != stored) return ProcessError.ChecksumMismatch;
        },
    }
}

fn extractAndFillCompiled(cr: *const CompiledReport, raw: []const u8, delta: *GamepadStateDelta) void {
    for (cr.fields[0..cr.field_count]) |*cf| {
        var val: i64 = switch (cf.mode) {
            .standard => readFieldByTag(raw, cf.offset, cf.type_tag),
            .bits => blk: {
                const raw_val = extractBits(raw, cf.byte_offset, cf.start_bit, cf.bit_count);
                break :blk if (cf.is_signed)
                    @as(i64, signExtend(raw_val, cf.bit_count))
                else
                    @as(i64, raw_val);
            },
        };
        if (cf.has_transform) val = runTransformChain(val, &cf.transforms);
        applyFieldTag(delta, cf.tag, val);
    }

    if (cr.button_group) |*cbg| {
        if (cbg.src_off + cbg.src_size > raw.len) return;
        const src_val = readUintBytes(raw, cbg.src_off, cbg.src_size);
        var bits: u64 = delta.buttons orelse 0;
        for (cbg.entries[0..cbg.count]) |entry| {
            const pressed = (src_val >> @intCast(entry.bit_idx)) & 1 == 1;
            const btn_bit: u6 = @intCast(@intFromEnum(entry.btn_id));
            if (pressed) {
                bits |= @as(u64, 1) << btn_bit;
            } else {
                bits &= ~(@as(u64, 1) << btn_bit);
            }
        }
        delta.buttons = bits;
        if (cbg.partial) {
            // A hat dpad field writes the DPad* bits too, so the report owns them.
            var owned = cbg.mask;
            for (cr.fields[0..cr.field_count]) |*cf| {
                if (cf.tag == .dpad) owned |= DPAD_BUTTON_MASK;
            }
            delta.buttons_mask = owned;
        }
    }
}

fn readUintBytes(raw: []const u8, off: usize, size: usize) u64 {
    const n = @min(size, 8);
    var val: u64 = 0;
    for (0..n) |i| {
        val |= @as(u64, raw[off + i]) << @intCast(i * 8);
    }
    return val;
}

fn parseArgs2(seg: []const u8) struct { a: i64, b: i64 } {
    const inner_start = std.mem.indexOfScalar(u8, seg, '(') orelse return .{ .a = 0, .b = 0 };
    const inner_end = std.mem.lastIndexOfScalar(u8, seg, ')') orelse return .{ .a = 0, .b = 0 };
    const args_str = seg[inner_start + 1 .. inner_end];
    var it = std.mem.splitScalar(u8, args_str, ',');
    const a_str = std.mem.trim(u8, it.next() orelse "0", " \t");
    const b_str = std.mem.trim(u8, it.next() orelse "0", " \t");
    const a = std.fmt.parseInt(i64, a_str, 10) catch 0;
    const b = std.fmt.parseInt(i64, b_str, 10) catch 0;
    return .{ .a = a, .b = b };
}

fn parseArgs1(seg: []const u8) i64 {
    const inner_start = std.mem.indexOfScalar(u8, seg, '(') orelse return 0;
    const inner_end = std.mem.lastIndexOfScalar(u8, seg, ')') orelse return 0;
    const arg_str = std.mem.trim(u8, seg[inner_start + 1 .. inner_end], " \t");
    return std.fmt.parseInt(i64, arg_str, 10) catch 0;
}

// --- tests ---

const testing = std.testing;

// Vader 5 IF1 extended report: 32 bytes
// [0..2] = magic 0x5a 0xa5 0xef
// [3..4] = left_x i16le
// [5..6] = left_y i16le (negated by transform)
// [7..8] = right_x i16le
// [9..10] = right_y i16le (negated)
// [11..12] = button_group source (2 bytes)
// [13..14] = ext button_group source (2 bytes)
// [15] = lt u8
// [16] = rt u8
// [17..18] = gyro_x i16le
// [19..20] = gyro_z i16le
// [21..22] = gyro_y i16le (canonical: negate)
// [23..24] = accel_x i16le
// [25..26] = accel_y i16le
// [27..28] = accel_z i16le
// [29..31] = padding

// intentionally minimal; not a vader5 fixture — exercises multi-interface routing
// with a synthetic IF0 vendor report absent from the canonical device file.
const synthetic_dual_if_toml =
    \\[device]
    \\name = "Test Vader 5"
    \\vid = 0x37d7
    \\pid = 0x2401
    \\
    \\[[device.interface]]
    \\id = 0
    \\class = "vendor"
    \\
    \\[[device.interface]]
    \\id = 1
    \\class = "hid"
    \\
    \\[device.init]
    \\commands = ["5aa5 0102 03"]
    \\response_prefix = [0x5a, 0xa5]
    \\
    \\[[report]]
    \\name = "extended"
    \\interface = 1
    \\size = 32
    \\
    \\[report.match]
    \\offset = 0
    \\expect = [0x5a, 0xa5, 0xef]
    \\
    \\[report.fields]
    \\left_x = { offset = 3, type = "i16le" }
    \\
    \\[[report]]
    \\name = "standard"
    \\interface = 0
    \\size = 20
    \\
    \\[report.match]
    \\offset = 0
    \\expect = [0x00]
    \\
    \\[report.fields]
    \\right_x = { offset = 7, type = "i16le" }
;

fn makeIf1Sample() [32]u8 {
    var raw = [_]u8{0} ** 32;
    raw[0] = 0x5a;
    raw[1] = 0xa5;
    raw[2] = 0xef;
    // left_x = 1000
    std.mem.writeInt(i16, raw[3..5], 1000, .little);
    // left_y = -500 → after negate → 500
    std.mem.writeInt(i16, raw[5..7], -500, .little);
    // right_x = 200
    std.mem.writeInt(i16, raw[7..9], 200, .little);
    // right_y = -300 → after negate → 300
    std.mem.writeInt(i16, raw[9..11], -300, .little);
    // A=bit4, B=bit5 are set too, but the standard report owns those buttons
    raw[11] = 0x30;
    // C = bit 16, M1 = bit 18 → byte[13] = 0x05
    raw[13] = 0x05;
    raw[15] = 128; // lt
    raw[16] = 64; // rt
    std.mem.writeInt(i16, raw[17..19], 100, .little); // gyro_x (offset 17)
    std.mem.writeInt(i16, raw[19..21], 300, .little); // gyro_z (offset 19, canonical)
    std.mem.writeInt(i16, raw[21..23], -200, .little); // gyro_y (offset 21, canonical negate → 200)
    std.mem.writeInt(i16, raw[23..25], -100, .little); // accel_x
    std.mem.writeInt(i16, raw[25..27], -200, .little); // accel_y
    std.mem.writeInt(i16, raw[27..29], -300, .little); // accel_z
    return raw;
}

test "interpreter: IF1 sample: axes, buttons, IMU" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const raw = makeIf1Sample();
    const delta = (try interp.processReport(1, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 1000), delta.ax);
    try testing.expectEqual(@as(?i16, 500), delta.ay); // negated
    try testing.expectEqual(@as(?i16, 200), delta.rx);
    try testing.expectEqual(@as(?i16, 300), delta.ry); // negated
    try testing.expectEqual(@as(?u8, 128), delta.lt);
    try testing.expectEqual(@as(?u8, 64), delta.rt);
    try testing.expectEqual(@as(?i16, 100), delta.gyro_x);
    try testing.expectEqual(@as(?i16, 200), delta.gyro_y);
    try testing.expectEqual(@as(?i16, 300), delta.gyro_z);
    try testing.expectEqual(@as(?i16, -100), delta.accel_x);
    try testing.expectEqual(@as(?i16, -200), delta.accel_y);
    try testing.expectEqual(@as(?i16, -300), delta.accel_z);
    // The extended report owns only the extra buttons: C and M1 are pressed,
    // A and B (raw bits set, but owned by the standard report) are not read.
    const btns = delta.buttons orelse return error.NoBtns;
    try testing.expect(btns & btnBit(.C) != 0);
    try testing.expect(btns & btnBit(.M1) != 0);
    try testing.expectEqual(@as(u64, 0), btns & (btnBit(.A) | btnBit(.B)));
    const mask = delta.buttons_mask orelse return error.NoMask;
    try testing.expectEqual(@as(u64, 0), mask & (btnBit(.A) | btnBit(.B)));
}

fn makeStandardSample() [20]u8 {
    var raw = [_]u8{0} ** 20;
    raw[1] = 0x14;
    // LS = bit 6 (byte 2), A = bit 12 (byte 3 bit 4)
    raw[2] = 0x40;
    raw[3] = 0x10;
    return raw;
}

test "interpreter: standard report: basic buttons from IF0" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const raw = makeStandardSample();
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    const btns = delta.buttons orelse return error.NoBtns;
    try testing.expectEqual(btnBit(.A) | btnBit(.LS), btns);
    // It owns the basic buttons and the dpad, not the extras.
    const mask = delta.buttons_mask orelse return error.NoMask;
    try testing.expect(mask & btnBit(.A) != 0);
    try testing.expect(mask & btnBit(.DPadUp) != 0);
    try testing.expectEqual(@as(u64, 0), mask & (btnBit(.C) | btnBit(.M1) | btnBit(.Home)));
    // Non-button fields stay null so interleaved IF0 reports do not replay IMU/stick data.
    try testing.expectEqual(@as(?i16, null), delta.ax);
    try testing.expectEqual(@as(?i16, null), delta.ay);
    try testing.expectEqual(@as(?i16, null), delta.rx);
    try testing.expectEqual(@as(?i16, null), delta.ry);
    try testing.expectEqual(@as(?u8, null), delta.lt);
    try testing.expectEqual(@as(?u8, null), delta.rt);
    try testing.expectEqual(@as(?i16, null), delta.gyro_x);
    try testing.expectEqual(@as(?i16, null), delta.gyro_y);
    try testing.expectEqual(@as(?i16, null), delta.gyro_z);
    try testing.expectEqual(@as(?i16, null), delta.accel_x);
    try testing.expectEqual(@as(?i16, null), delta.accel_y);
    try testing.expectEqual(@as(?i16, null), delta.accel_z);
}

test "interpreter: standard and extended reports merge their buttons in one state" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    var gs = state.GamepadState{};
    const standard = makeStandardSample(); // A, LS
    const extended = makeIf1Sample(); // C, M1
    gs.applyDelta((try interp.processReport(0, &standard)).?);
    gs.applyDelta((try interp.processReport(1, &extended)).?);
    // The extended report must not clear A and LS.
    try testing.expectEqual(btnBit(.A) | btnBit(.LS) | btnBit(.C) | btnBit(.M1), gs.buttons);

    // Releasing everything in the standard report must not clear C and M1.
    const released = [_]u8{ 0x00, 0x14 } ++ [_]u8{0} ** 18;
    gs.applyDelta((try interp.processReport(0, &released)).?);
    try testing.expectEqual(btnBit(.C) | btnBit(.M1), gs.buttons);
}

test "interpreter: match miss: wrong magic returns null" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = makeIf1Sample();
    raw[0] = 0x00; // break magic
    const result = try interp.processReport(1, &raw);
    try testing.expectEqual(@as(?GamepadStateDelta, null), result);
}

test "interpreter: short raw returns null" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const raw = [_]u8{ 0x5a, 0xa5, 0xef, 0x01 }; // only 4 bytes, report.size=32
    const result = try interp.processReport(1, &raw);
    try testing.expectEqual(@as(?GamepadStateDelta, null), result);
}

test "interpreter: wrong interface_id returns null" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const raw = makeIf1Sample();
    const result = try interp.processReport(0, &raw); // IF0, no match
    try testing.expectEqual(@as(?GamepadStateDelta, null), result);
}

test "interpreter: array match requires every element" {
    const ms = [_]device.MatchConfig{
        .{ .offset = 0, .expect = &.{0x10} },
        .{ .offset = 3, .expect = &.{ 0x3c, 0xe0 } },
    };
    try testing.expect(checkMatches(&ms, &.{ 0x10, 0x91, 0x37, 0x3c, 0xe0 }));
    try testing.expect(!checkMatches(&ms, &.{ 0x11, 0x91, 0x37, 0x3c, 0xe0 }));
    try testing.expect(!checkMatches(&ms, &.{ 0x10, 0x91, 0x37, 0x3d, 0xe0 }));
    try testing.expect(!checkMatches(&ms, &.{ 0x10, 0x91, 0x37, 0x3c }));
}

test "interpreter: different interface_id matches different report" {
    const allocator = testing.allocator;
    const parsed = try device.parseString(allocator, synthetic_dual_if_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    // IF1 sample
    const if1_raw = makeIf1Sample();
    const d1 = (try interp.processReport(1, &if1_raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 1000), d1.ax);

    // IF0 sample: 20 bytes, byte[0]=0x00
    var if0_raw = [_]u8{0} ** 20;
    if0_raw[0] = 0x00;
    std.mem.writeInt(i16, if0_raw[7..9], 500, .little); // right_x
    const d2 = (try interp.processReport(0, &if0_raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 500), d2.rx);
    try testing.expectEqual(@as(?i16, null), d2.ax); // not in IF0 report
}

test "interpreter: checksum sum8 mismatch returns error" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 6
        \\[report.match]
        \\offset = 0
        \\expect = [0xAA]
        \\[report.checksum]
        \\algo = "sum8"
        \\range = [0, 4]
        \\expect = { offset = 4, type = "u8" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // sum of bytes[0..4] = 0xAA + 0x01 + 0x02 + 0x03 = 0xB0; put wrong value 0x00
    const raw = [_]u8{ 0xAA, 0x01, 0x02, 0x03, 0x00, 0x00 };
    try testing.expectError(ProcessError.ChecksumMismatch, interp.processReport(0, &raw));
}

test "interpreter: checksum sum8 correct passes" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 6
        \\[report.match]
        \\offset = 0
        \\expect = [0xAA]
        \\[report.checksum]
        \\algo = "sum8"
        \\range = [0, 4]
        \\expect = { offset = 4, type = "u8" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // sum = 0xAA + 0x01 + 0x02 + 0x03 = 0xB0
    const raw = [_]u8{ 0xAA, 0x01, 0x02, 0x03, 0xB0, 0x00 };
    // Assertion density: verify processReport succeeds (returns non-null delta)
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    // No fields declared — all fields must remain null
    try testing.expectEqual(@as(?i16, null), delta.ax);
    try testing.expectEqual(@as(?u8, null), delta.lt);
}

test "interpreter: checksum xor" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 6
        \\[report.match]
        \\offset = 0
        \\expect = [0xAA]
        \\[report.checksum]
        \\algo = "xor"
        \\range = [0, 4]
        \\expect = { offset = 4, type = "u8" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // xor = 0xAA ^ 0x01 ^ 0x02 ^ 0x03 = 0xAA
    const raw = [_]u8{ 0xAA, 0x01, 0x02, 0x03, 0xAA, 0x00 };
    // Assertion density: checksum passes and returns a non-null delta
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u64, null), delta.buttons);
}

test "interpreter: checksum xor mismatch returns error" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 6
        \\[report.match]
        \\offset = 0
        \\expect = [0xAA]
        \\[report.checksum]
        \\algo = "xor"
        \\range = [0, 4]
        \\expect = { offset = 4, type = "u8" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // xor = 0xAA ^ 0x01 ^ 0x02 ^ 0x03 = 0xAA; put wrong value 0x00
    const raw = [_]u8{ 0xAA, 0x01, 0x02, 0x03, 0x00, 0x00 };
    try testing.expectError(ProcessError.ChecksumMismatch, interp.processReport(0, &raw));
}

test "interpreter: checksum range out of bounds returns null" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 20
        \\[report.match]
        \\offset = 0
        \\expect = [0xAA]
        \\[report.checksum]
        \\algo = "sum8"
        \\range = [0, 20]
        \\expect = { offset = 18, type = "u8" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // Report smaller than declared size — should return null (size check), not panic
    const raw = [_]u8{ 0xAA, 0x01, 0x02, 0x03 };
    const result = try interp.processReport(0, &raw);
    try testing.expectEqual(@as(?GamepadStateDelta, null), result);
}

test "interpreter: transform negate" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.fields]
        \\left_x = { offset = 2, type = "i16le", transform = "negate" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 4;
    raw[0] = 0x01;
    std.mem.writeInt(i16, raw[2..4], 300, .little);
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, -300), delta.ax);
}

test "interpreter: transform scale" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.fields]
        \\left_x = { offset = 2, type = "i16le", transform = "scale(-32768, 32767)" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 4;
    raw[0] = 0x01;
    // val = 32767 (max i16le), scale(-32768, 32767) of i16le type_max=32767 → 32767
    std.mem.writeInt(i16, raw[2..4], 32767, .little);
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 32767), delta.ax);
}

test "interpreter: transform clamp" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.fields]
        \\lt = { offset = 2, type = "u8", transform = "clamp(0, 200)" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 4;
    raw[0] = 0x01;
    raw[2] = 255; // exceeds 200
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u8, 200), delta.lt);
}

test "interpreter: transform chain scale+negate" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.fields]
        \\left_x = { offset = 2, type = "i16le", transform = "scale(-32768, 32767), negate" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 4;
    raw[0] = 0x01;
    std.mem.writeInt(i16, raw[2..4], 32767, .little);
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    // scale(32767) = 32767, negate → -32767
    try testing.expectEqual(@as(?i16, -32767), delta.ax);
}

fn makeDualSenseSample() [64]u8 {
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x01; // Report ID
    raw[1] = 0x00; // left_x = 0 → scale → -32768
    raw[2] = 0xFF; // left_y = 255 → scale → 32767 → negate → -32767
    raw[3] = 0xFF; // right_x = 255 → scale → 32767
    raw[4] = 0x00; // right_y = 0 → scale → -32768 → negate → 32768 → saturates to 32767
    raw[5] = 0xC0; // lt = 192
    raw[6] = 0x80; // rt = 128
    // byte 8: bit4=Square(X), bit5=Cross(A)
    raw[8] = 0x30;
    // gyro at offset 16-21
    std.mem.writeInt(i16, raw[16..18], 512, .little); // gyro_x
    std.mem.writeInt(i16, raw[18..20], -512, .little); // gyro_y
    std.mem.writeInt(i16, raw[20..22], 256, .little); // gyro_z
    // accel at offset 22-27
    std.mem.writeInt(i16, raw[22..24], 8192, .little); // accel_x (~1g)
    std.mem.writeInt(i16, raw[24..26], 0, .little); // accel_y
    std.mem.writeInt(i16, raw[26..28], -8192, .little); // accel_z
    return raw;
}

test "interpreter: DualSense USB report: axes, triggers, IMU, buttons" {
    const allocator = testing.allocator;
    const parsed = try @import("../config/device.zig").parseFile(allocator, "devices/sony/dualsense.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const raw = makeDualSenseSample();
    const delta = (try interp.processReport(3, &raw)) orelse return error.NoMatch;

    // left_x=0x00 → scale(-32768,32767) on u8: 0*65535/255 - 32768 = -32768
    try testing.expectEqual(@as(?i16, -32768), delta.ax);
    // left_y=0xFF → scale → 32767, negate → -32767
    try testing.expectEqual(@as(?i16, -32767), delta.ay);
    // right_x=0xFF → scale → 32767
    try testing.expectEqual(@as(?i16, 32767), delta.rx);
    // triggers
    try testing.expectEqual(@as(?u8, 0xC0), delta.lt);
    try testing.expectEqual(@as(?u8, 0x80), delta.rt);
    // IMU
    try testing.expectEqual(@as(?i16, 512), delta.gyro_x);
    try testing.expectEqual(@as(?i16, -512), delta.gyro_y);
    try testing.expectEqual(@as(?i16, 256), delta.gyro_z);
    try testing.expectEqual(@as(?i16, 8192), delta.accel_x);
    try testing.expectEqual(@as(?i16, 0), delta.accel_y);
    try testing.expectEqual(@as(?i16, -8192), delta.accel_z);
    // buttons: byte8 = 0x30 → bit4=Square(X), bit5=Cross(A)
    const btns = delta.buttons orelse return error.NoBtns;
    const x_bit: u6 = @intCast(@intFromEnum(ButtonId.X));
    const a_bit: u6 = @intCast(@intFromEnum(ButtonId.A));
    try testing.expect(btns & (@as(u64, 1) << x_bit) != 0); // Square pressed
    try testing.expect(btns & (@as(u64, 1) << a_bit) != 0); // Cross pressed
    try testing.expect(btns & (@as(u64, 1) << @as(u6, @intCast(@intFromEnum(ButtonId.B)))) == 0); // Circle not pressed
}

test "interpreter: DualSense right_y=0x00 saturates to 32767" {
    const allocator = testing.allocator;
    const parsed = try @import("../config/device.zig").parseFile(allocator, "devices/sony/dualsense.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x01;
    raw[4] = 0x00; // right_y=0 → scale(-32768,32767) → -32768 → negate → 32768 → saturates to 32767
    const delta = (try interp.processReport(3, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 32767), delta.ry);
}

test "interpreter: DualSense joystick boundary values" {
    const allocator = testing.allocator;
    const parsed = try @import("../config/device.zig").parseFile(allocator, "devices/sony/dualsense.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    // 0x80 center: scale(128, u8_max=255) = 128*65535/255 - 32768 ≈ 128*257 - 32768 = 32896 - 32768 = 128
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x01;
    raw[1] = 0x80; // left_x = 0x80
    const d1 = (try interp.processReport(3, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 128), d1.ax);

    // 0xFF max: scale(255, u8_max=255) = 255*65535/255 - 32768 = 65535 - 32768 = 32767
    raw[1] = 0xFF;
    const d2 = (try interp.processReport(3, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 32767), d2.ax);

    // 0x00 min: scale(0, u8_max=255) = 0 - 32768 = -32768
    raw[1] = 0x00;
    const d3 = (try interp.processReport(3, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, -32768), d3.ax);
}

test "interpreter: DualSense L1+R1 simultaneously pressed" {
    const allocator = testing.allocator;
    const parsed = try @import("../config/device.zig").parseFile(allocator, "devices/sony/dualsense.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x01;
    // byte 9: L1=bit0, R1=bit1 → 0x03
    raw[9] = 0x03;
    const delta = (try interp.processReport(3, &raw)) orelse return error.NoMatch;
    const btns = delta.buttons orelse return error.NoBtns;
    const lb_bit: u6 = @intCast(@intFromEnum(ButtonId.LB));
    const rb_bit: u6 = @intCast(@intFromEnum(ButtonId.RB));
    try testing.expect(btns & (@as(u64, 1) << lb_bit) != 0);
    try testing.expect(btns & (@as(u64, 1) << rb_bit) != 0);
}

test "interpreter: DualSense all buttons released" {
    const allocator = testing.allocator;
    const parsed = try @import("../config/device.zig").parseFile(allocator, "devices/sony/dualsense.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x01;
    // dpad nibble 8 = neutral hat; bytes 9-10 = 0x00 → no buttons pressed
    raw[8] = 0x08;
    const delta = (try interp.processReport(3, &raw)) orelse return error.NoMatch;
    const btns = delta.buttons orelse 0;
    try testing.expectEqual(@as(u32, 0), btns);
}

test "interpreter: DualSense battery_level: bits DSL extracts 4-bit nibble" {
    const allocator = testing.allocator;
    const parsed = try @import("../config/device.zig").parseFile(allocator, "devices/sony/dualsense.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 64;
    raw[0] = 0x01;
    // byte 53: bits[3:0]=level(8), bits[7:4]=charging(1) → 0x18
    raw[53] = 0x18;
    raw[33] = 0x05;
    raw[37] = 0x80;
    const delta = (try interp.processReport(3, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u8, 8), delta.battery_level);
}

test "interpreter: battery_level FieldTag: parseFieldTag and applyFieldTag" {
    try testing.expectEqual(FieldTag.battery_level, parseFieldTag("battery_level"));
    try testing.expectEqual(FieldTag.unknown, parseFieldTag("battery_raw"));

    var delta = GamepadStateDelta{};
    applyFieldTag(&delta, .battery_level, 10);
    try testing.expectEqual(@as(?u8, 10), delta.battery_level);

    // large value is masked to u8 range
    var delta2 = GamepadStateDelta{};
    applyFieldTag(&delta2, .battery_level, 0x1ff);
    try testing.expectEqual(@as(?u8, 0xff), delta2.battery_level);
}

fn makeDualSenseBtSample() [78]u8 {
    var raw = [_]u8{0} ** 78;
    raw[0] = 0x31; // Report ID
    raw[2] = 0x00; // left_x = 0 → scale → -32768
    raw[3] = 0xFF; // left_y = 255 → scale → 32767 → negate → -32767
    raw[4] = 0xFF; // right_x = 255 → scale → 32767
    raw[5] = 0x00; // right_y = 0 → scale → wraps to -32768
    raw[6] = 0xC0; // lt = 192
    raw[7] = 0x80; // rt = 128
    // byte 9: bit4=Square(X), bit5=Cross(A)
    raw[9] = 0x30;
    // gyro at BT offset 17-22
    std.mem.writeInt(i16, raw[17..19], 512, .little);
    std.mem.writeInt(i16, raw[19..21], -512, .little);
    std.mem.writeInt(i16, raw[21..23], 256, .little);
    // accel at BT offset 23-28
    std.mem.writeInt(i16, raw[23..25], 8192, .little);
    std.mem.writeInt(i16, raw[25..27], 0, .little);
    std.mem.writeInt(i16, raw[27..29], -8192, .little);
    // CRC32(seed=0xa1, raw[0..74]) = 0x02662fd2
    raw[74] = 0xd2;
    raw[75] = 0x2f;
    raw[76] = 0x66;
    raw[77] = 0x02;
    return raw;
}

test "interpreter: DualSense BT report: axes, triggers, IMU, buttons, CRC32" {
    const allocator = testing.allocator;
    const parsed = try @import("../config/device.zig").parseFile(allocator, "devices/sony/dualsense.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const raw = makeDualSenseBtSample();
    const delta = (try interp.processReport(3, &raw)) orelse return error.NoMatch;

    try testing.expectEqual(@as(?i16, -32768), delta.ax);
    try testing.expectEqual(@as(?i16, -32767), delta.ay);
    try testing.expectEqual(@as(?i16, 32767), delta.rx);
    try testing.expectEqual(@as(?u8, 0xC0), delta.lt);
    try testing.expectEqual(@as(?u8, 0x80), delta.rt);
    try testing.expectEqual(@as(?i16, 512), delta.gyro_x);
    try testing.expectEqual(@as(?i16, -512), delta.gyro_y);
    try testing.expectEqual(@as(?i16, 256), delta.gyro_z);
    try testing.expectEqual(@as(?i16, 8192), delta.accel_x);
    try testing.expectEqual(@as(?i16, 0), delta.accel_y);
    try testing.expectEqual(@as(?i16, -8192), delta.accel_z);

    const btns = delta.buttons orelse return error.NoBtns;
    const x_bit: u6 = @intCast(@intFromEnum(ButtonId.X));
    const a_bit: u6 = @intCast(@intFromEnum(ButtonId.A));
    try testing.expect(btns & (@as(u64, 1) << x_bit) != 0);
    try testing.expect(btns & (@as(u64, 1) << a_bit) != 0);
}

test "interpreter: DualSense BT report: CRC32 mismatch returns error" {
    const allocator = testing.allocator;
    const parsed = try @import("../config/device.zig").parseFile(allocator, "devices/sony/dualsense.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = makeDualSenseBtSample();
    // Corrupt CRC
    raw[74] = 0x00;
    try testing.expectError(ProcessError.ChecksumMismatch, interp.processReport(3, &raw));
}

test "interpreter: button_group batch extraction" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.button_group]
        \\source = { offset = 1, size = 2 }
        \\map = { A = 0, B = 1, X = 3, Y = 4 }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // bits: A=0, X=3 set → byte 1 = 0b00001001 = 0x09
    const raw = [_]u8{ 0x01, 0x09, 0x00, 0x00 };
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    const btns = delta.buttons orelse return error.NoBtns;
    const a_bit: u6 = @intCast(@intFromEnum(ButtonId.A));
    const b_bit: u6 = @intCast(@intFromEnum(ButtonId.B));
    const x_bit: u6 = @intCast(@intFromEnum(ButtonId.X));
    const y_bit: u6 = @intCast(@intFromEnum(ButtonId.Y));
    try testing.expect(btns & (@as(u64, 1) << a_bit) != 0); // A pressed
    try testing.expect(btns & (@as(u64, 1) << b_bit) == 0); // B not pressed
    try testing.expect(btns & (@as(u64, 1) << x_bit) != 0); // X pressed
    try testing.expect(btns & (@as(u64, 1) << y_bit) == 0); // Y not pressed
}

const partial_two_reports_toml =
    \\[device]
    \\name = "T"
    \\vid = 1
    \\pid = 2
    \\[[device.interface]]
    \\id = 0
    \\class = "hid"
    \\[[report]]
    \\name = "base"
    \\interface = 0
    \\size = 4
    \\[report.match]
    \\offset = 0
    \\expect = [0x01]
    \\[report.button_group]
    \\source = { offset = 1, size = 1 }
    \\partial = true
    \\map = { A = 0, B = 1 }
    \\[[report]]
    \\name = "extra"
    \\interface = 0
    \\size = 4
    \\[report.match]
    \\offset = 0
    \\expect = [0x02]
    \\[report.button_group]
    \\source = { offset = 1, size = 1 }
    \\partial = true
    \\map = { M1 = 0, M2 = 1 }
;

test "interpreter: partial button_group sets buttons_mask to the mapped bits" {
    const allocator = testing.allocator;
    const parsed = try device.parseString(allocator, partial_two_reports_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    const raw = [_]u8{ 0x01, 0x01, 0x00, 0x00 };
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    const want = btnBit(.A) | btnBit(.B);
    try testing.expectEqual(@as(?u64, want), delta.buttons_mask);
}

test "interpreter: two partial reports merge their buttons in one state" {
    const allocator = testing.allocator;
    const parsed = try device.parseString(allocator, partial_two_reports_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    var gs = state.GamepadState{};
    const base_a = [_]u8{ 0x01, 0x01, 0x00, 0x00 }; // A pressed
    const extra_m1 = [_]u8{ 0x02, 0x01, 0x00, 0x00 }; // M1 pressed
    const base_none = [_]u8{ 0x01, 0x00, 0x00, 0x00 }; // A released

    gs.applyDelta((try interp.processReport(0, &base_a)).?);
    gs.applyDelta((try interp.processReport(0, &extra_m1)).?);
    // The extra report must not clear A.
    try testing.expectEqual(btnBit(.A) | btnBit(.M1), gs.buttons);

    gs.applyDelta((try interp.processReport(0, &base_none)).?);
    // The base report releasing A must not clear M1.
    try testing.expectEqual(btnBit(.M1), gs.buttons);
}

test "interpreter: button_group without partial leaves buttons_mask unset" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.button_group]
        \\source = { offset = 1, size = 1 }
        \\map = { A = 0 }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    const raw = [_]u8{ 0x01, 0x01, 0x00, 0x00 };
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u64, null), delta.buttons_mask);
}

test "interpreter: partial button_group beside a dpad hat also owns the DPad bits" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.fields]
        \\dpad = { offset = 2, type = "u8" }
        \\[report.button_group]
        \\source = { offset = 1, size = 1 }
        \\partial = true
        \\map = { A = 0 }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    const raw = [_]u8{ 0x01, 0x00, 0x00, 0x00 };
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    const mask = delta.buttons_mask orelse return error.NoMask;
    try testing.expectEqual(btnBit(.A) | DPAD_BUTTON_MASK, mask);
}

test "interpreter: button_group accepts bit_idx >= 32 (Steam Deck L4/R4)" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 10
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.button_group]
        \\source = { offset = 1, size = 8 }
        \\map = { A = 0, M3 = 41, M4 = 42 }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    // Before the fix: this call panics inside compileReport at the
    // @intCast of bit_idx=41 into u5. After the fix: init returns cleanly
    // and we can exercise the compiled report against raw data with bit 41 set.
    const interp = Interpreter.init(&parsed.value);
    // raw[1..9] is the 8-byte button source. Set bit 41 (byte 5 bit 1).
    var raw = [_]u8{ 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 };
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    const btns = delta.buttons orelse return error.NoBtns;
    const m3_bit: u6 = @intCast(@intFromEnum(ButtonId.M3));
    try testing.expect(btns & (@as(u64, 1) << m3_bit) != 0); // M3 pressed
}

test "interpreter: button_group full u6 range (bits 32..63) compiles" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 10
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.button_group]
        \\source = { offset = 1, size = 8 }
        \\map = { A = 32, B = 45, X = 63 }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const cr = &interp.compiled[0];
    const cbg = cr.button_group orelse return error.NoButtonGroup;
    try testing.expectEqual(@as(u8, 3), cbg.count);
    // Verify all bit indices stored correctly (u5 would have silently
    // wrapped 32→0, 45→13, 63→31; panic would have aborted earlier).
    var saw_32 = false;
    var saw_45 = false;
    var saw_63 = false;
    for (cbg.entries[0..cbg.count]) |e| {
        if (e.bit_idx == 32) saw_32 = true;
        if (e.bit_idx == 45) saw_45 = true;
        if (e.bit_idx == 63) saw_63 = true;
    }
    try testing.expect(saw_32);
    try testing.expect(saw_45);
    try testing.expect(saw_63);
}

const crc32_base_toml =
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
    \\size = 9
    \\[report.match]
    \\offset = 0
    \\expect = [0xAA]
    \\[report.checksum]
    \\algo = "crc32"
    \\range = [0, 4]
    \\expect = { offset = 4, type = "u32le" }
;

test "interpreter: checksum crc32 correct passes" {
    const allocator = testing.allocator;
    const parsed = try device.parseString(allocator, crc32_base_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // CRC32-IsoHdlc([0xAA,0x01,0x02,0x03]) = 0xa96f7f72
    var raw = [_]u8{ 0xAA, 0x01, 0x02, 0x03, 0x72, 0x7f, 0x6f, 0xa9, 0x00 };
    // Assertion density: verify the call succeeds (non-null delta); no fields declared
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, null), delta.ax);
}

test "interpreter: checksum crc32 mismatch returns error" {
    const allocator = testing.allocator;
    const parsed = try device.parseString(allocator, crc32_base_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // Store wrong crc
    var raw = [_]u8{ 0xAA, 0x01, 0x02, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try testing.expectError(ProcessError.ChecksumMismatch, interp.processReport(0, &raw));
}

test "interpreter: checksum crc32 with seed" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 9
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.checksum]
        \\algo = "crc32"
        \\range = [1, 4]
        \\seed = 66
        \\expect = { offset = 4, type = "u32le" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // seed=66=0x42 → CRC32(seed_byte=0x42, data=[0x01,0x02,0x03]) = 0xbaa416a5
    var raw = [_]u8{ 0x01, 0x01, 0x02, 0x03, 0xa5, 0x16, 0xa4, 0xba, 0x00 };
    // Assertion density: verify the call succeeds (non-null delta); no fields declared
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u64, null), delta.buttons);
}

// --- boundary report tests ---

test "interpreter: empty report (0 bytes) returns null without panic" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const result = try interp.processReport(1, &[_]u8{});
    try testing.expectEqual(@as(?GamepadStateDelta, null), result);
}

test "interpreter: oversized report parsed without bounds error" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // 128 bytes, magic correct — should match and parse normally
    var raw = [_]u8{0} ** 128;
    raw[0] = 0x5a;
    raw[1] = 0xa5;
    raw[2] = 0xef;
    std.mem.writeInt(i16, raw[3..5], 100, .little);
    // Assertion density: verify the specific field value parsed correctly
    const delta = (try interp.processReport(1, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 100), delta.ax);
}

test "interpreter: all-0xFF report does not panic" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0xFF} ** 32;
    // magic won't match (0xFF != 0x5a), so result is null — no crash
    const result = try interp.processReport(1, &raw);
    try testing.expectEqual(@as(?GamepadStateDelta, null), result);
}

test "interpreter: fuzz processReport: no panic on arbitrary input" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    try testing.fuzz(interp, struct {
        fn run(ctx: Interpreter, input: []const u8) !void {
            for (0..4) |iface| {
                _ = ctx.processReport(@intCast(iface), input) catch {};
            }
        }
    }.run, .{});
}

test "interpreter: field at last valid offset (offset = size - 1) reads correctly" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.fields]
        \\lt = { offset = 3, type = "u8" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const raw = [_]u8{ 0x01, 0x00, 0x00, 0xAB };
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u8, 0xAB), delta.lt);
}

// --- extractBits unit tests ---

test "interpreter: extractBits single byte, low nibble" {
    const raw = [_]u8{0xAB}; // 0b10101011
    // byte_offset=0, start_bit=0, bit_count=4 → low nibble = 0xB = 11
    try testing.expectEqual(@as(u32, 0x0B), extractBits(&raw, 0, 0, 4));
}

test "interpreter: extractBits single byte, high nibble" {
    const raw = [_]u8{0xAB}; // 0b10101011
    // byte_offset=0, start_bit=4, bit_count=4 → high nibble = 0xA = 10
    try testing.expectEqual(@as(u32, 0x0A), extractBits(&raw, 0, 4, 4));
}

test "interpreter: extractBits single bit" {
    const raw = [_]u8{ 0x00, 0x08 }; // byte1 = 0b00001000
    // byte_offset=1, start_bit=3, bit_count=1 → bit3 = 1
    try testing.expectEqual(@as(u32, 1), extractBits(&raw, 1, 3, 1));
    // byte_offset=1, start_bit=2, bit_count=1 → bit2 = 0
    try testing.expectEqual(@as(u32, 0), extractBits(&raw, 1, 2, 1));
}

test "interpreter: extractBits cross-byte 12-bit (DualSense touchpad X)" {
    // touch0_x: bits = [34, 0, 12]
    // Simulate: byte[0]=0x34, byte[1]=0x12 → LE u16 = 0x1234
    // start_bit=0, bit_count=12 → 0x1234 & 0xFFF = 0x234
    const raw = [_]u8{ 0x34, 0x12 };
    try testing.expectEqual(@as(u32, 0x234), extractBits(&raw, 0, 0, 12));
}

test "interpreter: extractBits cross-byte 12-bit with start_bit=4 (DualSense touchpad Y)" {
    // touch0_y: bits = [35, 4, 12]
    // byte[0]=0xAB, byte[1]=0xCD → LE = 0xCDAB
    // shift right by 4 → 0x0CDA, mask 12 bits → 0xCDA
    const raw = [_]u8{ 0xAB, 0xCD };
    try testing.expectEqual(@as(u32, 0xCDA), extractBits(&raw, 0, 4, 12));
}

test "interpreter: extractBits full 32-bit" {
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u32, &raw, 0xDEADBEEF, .little);
    try testing.expectEqual(@as(u32, 0xDEADBEEF), extractBits(&raw, 0, 0, 32));
}

test "interpreter: extractBits full 8-bit" {
    const raw = [_]u8{0xFF};
    try testing.expectEqual(@as(u32, 0xFF), extractBits(&raw, 0, 0, 8));
}

test "interpreter: extractBits with byte_offset" {
    const raw = [_]u8{ 0x00, 0x00, 0xAB, 0xCD };
    // byte_offset=2, start_bit=0, bit_count=16 → LE u16 from bytes[2..4] = 0xCDAB
    try testing.expectEqual(@as(u32, 0xCDAB), extractBits(&raw, 2, 0, 16));
}

test "interpreter: signExtend positive value" {
    // 12-bit value 0x7FF (2047), sign bit (bit11) = 0 → positive
    try testing.expectEqual(@as(i32, 2047), signExtend(0x7FF, 12));
}

test "interpreter: signExtend negative value" {
    // 12-bit value 0x800 (bit11 = 1) → sign extend to -2048
    try testing.expectEqual(@as(i32, -2048), signExtend(0x800, 12));
}

test "interpreter: signExtend 1-bit" {
    try testing.expectEqual(@as(i32, 0), signExtend(0, 1));
    try testing.expectEqual(@as(i32, -1), signExtend(1, 1));
}

// --- interpreter round-trip with bits DSL ---

const bits_toml =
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
    \\[report.fields]
    \\lt = { bits = [1, 0, 8] }
    \\left_x = { bits = [2, 0, 12], type = "signed" }
;

test "interpreter: bits field round-trip through interpreter" {
    const allocator = testing.allocator;
    const parsed = try device.parseString(allocator, bits_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 8;
    raw[0] = 0x01; // match
    raw[1] = 200; // lt = 200 (unsigned 8-bit)
    // left_x: 12-bit signed = -100 → two's complement 12-bit: 0xF9C
    // byte[2] = 0x9C, byte[3] low nibble = 0x0F
    std.mem.writeInt(u16, raw[2..4], @as(u16, @bitCast(@as(i16, -100))), .little);
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u8, 200), delta.lt);
    try testing.expectEqual(@as(?i16, -100), delta.ax);
}

test "interpreter: bits field unsigned default" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.fields]
        \\lt = { bits = [1, 0, 8] }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 4;
    raw[0] = 0x01;
    raw[1] = 0xFF; // 255 unsigned
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u8, 255), delta.lt);
}

// --- bits + transform composition ---

const ten_bit_trigger_toml =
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
    \\[report.fields]
    \\rt = { bits = [4, 6, 10], transform = "scale(0, 255)" }
;

const ten_bit_trigger_raw_toml =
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
    \\[report.fields]
    \\rt = { bits = [4, 6, 10] }
;

// Packs `value` into the 10 bits starting at bit 6 of bytes [4..6] and returns rt.
fn processTenBitTrigger(toml_str: []const u8, value: u16) !?u8 {
    const allocator = testing.allocator;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 8;
    raw[0] = 0x01;
    std.mem.writeInt(u16, raw[4..6], value << 6, .little);
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    return delta.rt;
}

test "interpreter: 10-bit trigger with scale covers the full u8 range" {
    try testing.expectEqual(@as(?u8, 0), try processTenBitTrigger(ten_bit_trigger_toml, 0));
    try testing.expectEqual(@as(?u8, 127), try processTenBitTrigger(ten_bit_trigger_toml, 511));
    try testing.expectEqual(@as(?u8, 127), try processTenBitTrigger(ten_bit_trigger_toml, 512));
    try testing.expectEqual(@as(?u8, 255), try processTenBitTrigger(ten_bit_trigger_toml, 1023));
}

// 255/1023 is ~25% of travel. A u8 denominator would map it to full 255 and
// saturate everything above it; the declared 10-bit full scale gives 63.
test "interpreter: 10-bit trigger scale uses the declared bit width as full scale" {
    try testing.expectEqual(@as(?u8, 63), try processTenBitTrigger(ten_bit_trigger_toml, 255));
    try testing.expectEqual(@as(?u8, 191), try processTenBitTrigger(ten_bit_trigger_toml, 767));
}

// Without a transform a wide bits field keeps saturating at the u8 field range.
test "interpreter: 10-bit trigger without transform saturates at 255" {
    try testing.expectEqual(@as(?u8, 255), try processTenBitTrigger(ten_bit_trigger_raw_toml, 1023));
    try testing.expectEqual(@as(?u8, 200), try processTenBitTrigger(ten_bit_trigger_raw_toml, 200));
}

test "interpreter: 4-bit unsigned bits field scales from its own full scale" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.fields]
        \\battery_level = { bits = [2, 0, 4], transform = "scale(0, 100)" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    var raw = [_]u8{0} ** 4;
    raw[0] = 0x01;
    raw[2] = 0x0A; // 10 of 15 → 10 * 100 / 15 = 66
    const delta = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u8, 66), delta.battery_level);
    raw[2] = 0x0F; // full scale → 100
    const full = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?u8, 100), full.battery_level);
}

const signed_bits_transform_toml =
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
    \\[report.fields]
    \\left_x = { bits = [1, 0, 10], type = "signed", transform = "negate" }
    \\right_x = { bits = [3, 0, 10], type = "signed", transform = "abs" }
;

// negate/abs saturate at the single minimum of the declared width: a 10-bit
// signed field spans -512..511, so -512 maps to 511 instead of overflowing.
test "interpreter: signed bits negate and abs guard at the declared width minimum" {
    const allocator = testing.allocator;
    const parsed = try device.parseString(allocator, signed_bits_transform_toml);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    var raw = [_]u8{0} ** 8;
    raw[0] = 0x01;
    std.mem.writeInt(u16, raw[1..3], 0x0200, .little); // -512
    std.mem.writeInt(u16, raw[3..5], 0x0200, .little); // -512
    const guarded = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 511), guarded.ax);
    try testing.expectEqual(@as(?i16, 511), guarded.rx);

    // The guard is a single point, not a range clamp.
    std.mem.writeInt(u16, raw[1..3], 0x039C, .little); // -100
    std.mem.writeInt(u16, raw[3..5], 0x039C, .little); // -100
    const ordinary = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?i16, 100), ordinary.ax);
    try testing.expectEqual(@as(?i16, 100), ordinary.rx);
}

test "interpreter: extractBits: start_bit=7 single bit" {
    try testing.expectEqual(@as(u32, 1), extractBits(&[_]u8{0x80}, 0, 7, 1));
    try testing.expectEqual(@as(u32, 0), extractBits(&[_]u8{0x7F}, 0, 7, 1));
}

test "interpreter: touch0_active bits round-trip" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\[report.fields]
        \\touch0_active = { bits = [4, 3, 1] }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    // bit 3 set → touch0_active = true
    var raw = [_]u8{0} ** 8;
    raw[0] = 0x01;
    raw[4] = 0x08;
    const d1 = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?bool, true), d1.touch0_active);

    // bit 3 clear → touch0_active = false
    raw[4] = 0x00;
    const d2 = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    try testing.expectEqual(@as(?bool, false), d2.touch0_active);
}

test "interpreter: FieldTag.dpad: hat switch values 0-7 set DPad button bits" {
    // HID hat: 0=N, 1=NE, 2=E, 3=SE, 4=S, 5=SW, 6=W, 7=NW
    const expected = [8]u64{
        btnBit(.DPadUp),
        btnBit(.DPadUp) | btnBit(.DPadRight),
        btnBit(.DPadRight),
        btnBit(.DPadDown) | btnBit(.DPadRight),
        btnBit(.DPadDown),
        btnBit(.DPadDown) | btnBit(.DPadLeft),
        btnBit(.DPadLeft),
        btnBit(.DPadUp) | btnBit(.DPadLeft),
    };
    for (0..8) |i| {
        var delta = GamepadStateDelta{};
        applyFieldTag(&delta, .dpad, @intCast(i));
        try std.testing.expectEqual(expected[i], delta.buttons.?);
    }
}

test "interpreter: FieldTag.dpad: hat bits merge with button_group bits" {
    var delta = GamepadStateDelta{ .buttons = btnBit(.A) | btnBit(.DPadDown) };
    applyFieldTag(&delta, .dpad, 6);
    try std.testing.expectEqual(btnBit(.A) | btnBit(.DPadLeft), delta.buttons.?);
}

// --- mutation audit: each test proves the suite can catch a specific mutation ---

// Mutation 1: readFieldByTag offset off-by-one (raw[off+1] instead of raw[off])
// If the offset were incremented by 1, a field declared at offset=3 would read
// raw[4..6] instead of raw[3..5], producing a different i16le value.
test "mutation audit: readFieldByTag offset boundary" {
    // raw bytes arranged so that [3..5]=0x01,0x00 (=1) but [4..6]=0x00,0x02 (=512)
    const raw = [_]u8{ 0x00, 0x00, 0x00, 0x01, 0x00, 0x02, 0x00 };
    const val = readFieldByTag(&raw, 3, .i16le);
    // Off-by-one mutation would produce 2 (low byte 0x00, high byte 0x02 → 0x0200=512)
    try testing.expectEqual(@as(i64, 1), val);
    // Also verify adjacent byte gives a different result (proving specificity)
    const mutated = readFieldByTag(&raw, 4, .i16le);
    try testing.expect(val != mutated);
}

// Mutation 2a: negate(-32768) — without the minInt guard, -(-32768) overflows i64
// The guard returns maxInt(i64) instead of crashing/wrapping.
test "mutation audit: negate minInt guard" {
    // the full scale only moves the guard point; use i16le's 32767
    var chain = compileTransformChain("negate", typeMaxByTag(.i16le));
    const result = runTransformChain(std.math.minInt(i64), &chain);
    // A naive -val without guard would overflow or wrap to minInt(i64) again
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), result);
}

// Mutation 2b: scale boundary correctness — verify scale math at boundary values.
// Note: the t_max==0 guard in runTransformChain only fires for a 1-bit signed
// field, whose full scale is 0; every FieldType yields a positive denominator.
test "mutation audit: scale boundary correctness" {
    // scale(0, 100) on u8 type_max=255: scaled(v) = v * 100 / 255
    var chain = compileTransformChain("scale(0, 100)", typeMaxByTag(.u8));
    // val = type_max (255): 255 * 100 / 255 = 100 (upper boundary maps to b)
    const result = runTransformChain(255, &chain);
    try testing.expectEqual(@as(i64, 100), result);
    // val = 0: 0 * 100 / 255 = 0 (lower boundary maps to a)
    const result_zero = runTransformChain(0, &chain);
    try testing.expectEqual(@as(i64, 0), result_zero);
}

// Scale asymmetry: for signed types, val = minInt (e.g. -32768 for i16le) produces an
// out-of-range intermediate that saturateCast clamps to minInt.  Document current behavior.
test "interpreter: scale signed type minInt edge case" {
    // scale(-32768, 32767) on i16le type_max=32767
    var chain = compileTransformChain("scale(-32768, 32767)", typeMaxByTag(.i16le));
    // val = -32768: (-32768 * 65535) / 32767 + (-32768) = out-of-range, saturated by caller
    // runTransformChain itself returns the raw i64 before saturation; document that value.
    const result = runTransformChain(-32768, &chain);
    // -32768 * 65535 = -2147450880; divTrunc by 32767 = -65537; -65537 + (-32768) = -98305
    try testing.expectEqual(@as(i64, -98305), result);
    // val = 32767: upper boundary maps exactly to b
    const result_max = runTransformChain(32767, &chain);
    try testing.expectEqual(@as(i64, 32767), result_max);
}

// Mutation 3: button group bit shift direction reversed (>> instead of <<, or vice-versa)
// If (src_val >> bit_idx) became (src_val << bit_idx), a button at bit 1 would
// only appear pressed when bit 30 is set (shift wraps), not bit 1.
test "mutation audit: button group bit shift direction" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 4
        \\[report.match]
        \\offset = 0
        \\expect = [0x01]
        \\[report.button_group]
        \\source = { offset = 1, size = 1 }
        \\map = { A = 0, B = 1, X = 7 }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // Only bit 1 set (B button): raw[1] = 0b00000010 = 0x02
    const raw_b = [_]u8{ 0x01, 0x02, 0x00, 0x00 };
    const delta_b = (try interp.processReport(0, &raw_b)) orelse return error.NoMatch;
    const btns_b = delta_b.buttons orelse return error.NoBtns;
    const a_bit: u6 = @intCast(@intFromEnum(ButtonId.A));
    const b_bit: u6 = @intCast(@intFromEnum(ButtonId.B));
    const x_bit: u6 = @intCast(@intFromEnum(ButtonId.X));
    // B must be pressed, A and X must not be
    try testing.expect(btns_b & (@as(u64, 1) << b_bit) != 0);
    try testing.expectEqual(@as(u64, 0), btns_b & (@as(u64, 1) << a_bit));
    try testing.expectEqual(@as(u64, 0), btns_b & (@as(u64, 1) << x_bit));
    // Only bit 7 set (X): raw[1] = 0x80
    const raw_x = [_]u8{ 0x01, 0x80, 0x00, 0x00 };
    const delta_x = (try interp.processReport(0, &raw_x)) orelse return error.NoMatch;
    const btns_x = delta_x.buttons orelse return error.NoBtns;
    try testing.expect(btns_x & (@as(u64, 1) << x_bit) != 0);
    try testing.expectEqual(@as(u64, 0), btns_x & (@as(u64, 1) << b_bit));
    try testing.expectEqual(@as(u64, 0), btns_x & (@as(u64, 1) << a_bit));
}

// Mutation 4: CRC32 wrong initial value
// The implementation uses Crc32IsoHdlc (initial=0xFFFFFFFF, poly=0xEDB88320).
// A mutation that used initial=0x00000000 would produce a different CRC for the
// same data, causing a valid packet to be rejected (or an invalid one accepted).
test "mutation audit: crc32 initial value sensitivity" {
    // This test asserts the exact CRC32 value of a known payload so that if
    // the initial register were changed from 0xFFFFFFFF to 0x00000000 the
    // stored checksum would not match and ChecksumMismatch would be returned.
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 9
        \\[report.match]
        \\offset = 0
        \\expect = [0xBB]
        \\[report.checksum]
        \\algo = "crc32"
        \\range = [0, 4]
        \\expect = { offset = 4, type = "u32le" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // CRC32-IsoHdlc([0xBB,0x11,0x22,0x33]) — computed with initial=0xFFFFFFFF
    // Must NOT equal CRC32 computed with initial=0x00000000 (would be 0x59c9027e)
    var crc_correct = std.hash.crc.Crc32IsoHdlc.init();
    crc_correct.update(&[_]u8{ 0xBB, 0x11, 0x22, 0x33 });
    const correct_val = crc_correct.final();
    var raw = [_]u8{ 0xBB, 0x11, 0x22, 0x33, 0x00, 0x00, 0x00, 0x00, 0x00 };
    std.mem.writeInt(u32, raw[4..8], correct_val, .little);
    // Must pass with correct CRC
    _ = (try interp.processReport(0, &raw)) orelse return error.NoMatch;
    // Wrong initial-value CRC must fail
    raw[4] = 0x7e;
    raw[5] = 0x02;
    raw[6] = 0xc9;
    raw[7] = 0x59; // CRC32 with initial=0 for same data
    try testing.expectError(ProcessError.ChecksumMismatch, interp.processReport(0, &raw));
}

// Mutation 5: processReport match comparison inverted (== vs !=)
// If checkMatch returned true when bytes do NOT match, any report with the
// wrong magic would be processed; if inverted the other way, correct magic
// would be rejected. We verify both polarities.
test "mutation audit: processReport match polarity" {
    const allocator = testing.allocator;
    const parsed = try device.parseFile(allocator, "devices/flydigi/vader5.toml");
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    // Correct magic → must match and return non-null
    const raw_ok = makeIf1Sample();
    const d = try interp.processReport(1, &raw_ok);
    try testing.expect(d != null);
    // Single byte difference → must not match (returns null)
    var raw_bad = makeIf1Sample();
    raw_bad[2] ^= 0x01; // flip one bit in magic byte
    const d_bad = try interp.processReport(1, &raw_bad);
    try testing.expectEqual(@as(?GamepadStateDelta, null), d_bad);
    // All-zero magic → must not match
    var raw_zero = makeIf1Sample();
    raw_zero[0] = 0;
    raw_zero[1] = 0;
    raw_zero[2] = 0;
    const d_zero = try interp.processReport(1, &raw_zero);
    try testing.expectEqual(@as(?GamepadStateDelta, null), d_zero);
}

test "interpreter: FieldTag.dpad: value 8 (released), >8 and negative clear DPad bits" {
    for ([_]i64{ 8, 15, 255, -1 }) |val| {
        var delta = GamepadStateDelta{ .buttons = btnBit(.A) | DPAD_BUTTON_MASK };
        applyFieldTag(&delta, .dpad, val);
        try std.testing.expectEqual(btnBit(.A), delta.buttons.?);
    }
}

test "compileReport: rejects button_group source.size > 8" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 16
        \\[report.match]
        \\offset = 0
        \\expect = [0xAA]
        \\[report.button_group]
        \\source = { offset = 0, size = 12 }
        \\map = { A = 0, B = 1 }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const cr = &interp.compiled[0];
    try testing.expect(cr.button_group == null);
}

test "readUintBytes: clamps size to 8" {
    const buf = [_]u8{0x01} ** 16;
    const result = readUintBytes(&buf, 0, 12);
    try testing.expectEqual(@as(u64, 0x0101010101010101), result);
}

test "interpreter: readUintBytes rejects src_off+src_size > raw.len" {
    // Directly construct a CompiledReport with button_group { src_off=6, src_size=4 }
    // and call extractAndFillCompiled with an 8-byte buffer.
    // cbg.src_off(6) + cbg.src_size(4) = 10 > 8 = raw.len.
    // Without the bounds check, readUintBytes panics in ReleaseSafe (OOB slice).
    // With the check, the button_group is skipped gracefully and delta.buttons stays null.
    const dummy_report = device.ReportConfig{
        .name = "dummy",
        .interface = 0,
        .size = 8,
    };
    var cr = CompiledReport{
        .src = &dummy_report,
        .checksum = null,
        .fields = undefined,
        .field_count = 0,
        .button_group = CompiledButtonGroup{
            .src_off = 6,
            .src_size = 4,
            .entries = undefined,
            .count = 0,
        },
    };
    const raw = [_]u8{0} ** 8;
    var delta = GamepadStateDelta{};
    extractAndFillCompiled(&cr, &raw, &delta);
    try testing.expectEqual(@as(?u64, null), delta.buttons);
}

test "interpreter: explainNoMatch names the real cause" {
    const allocator = testing.allocator;
    const toml_str =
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
        \\size = 6
        \\[report.match]
        \\offset = 0
        \\expect = [0xAA]
        \\[report.checksum]
        \\algo = "sum8"
        \\range = [0, 4]
        \\expect = { offset = 4, type = "u8" }
    ;
    const parsed = try device.parseString(allocator, toml_str);
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);

    const other = [_]u8{ 0xBB, 0, 0, 0, 0, 0 };
    try testing.expectEqualStrings("r", interp.explainNoMatch(0, &other).?.no_bytes_match.name);
    const short = [_]u8{ 0xAA, 1, 2 };
    try testing.expectEqualStrings("r", interp.explainNoMatch(0, &short).?.too_short.name);
    const bad_sum = [_]u8{ 0xAA, 0x01, 0x02, 0x03, 0x00, 0x00 };
    try testing.expectEqualStrings("r", interp.explainNoMatch(0, &bad_sum).?.bad_checksum.name);
    try testing.expect(interp.explainNoMatch(1, &other) == null);
}

test "interpreter: processReport is pure; repeated identical reports give identical deltas" {
    const allocator = testing.allocator;
    const parsed = try device.parseString(allocator,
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
        \\size = 4
        \\sequence = { offset = 3, size = 1 }
        \\[report.fields]
        \\left_x = { offset = 1, type = "u8" }
    );
    defer parsed.deinit();
    const interp = Interpreter.init(&parsed.value);
    const cr = interp.matchReport(0, &[_]u8{ 0, 0, 0, 0 }).?;
    try testing.expectEqual(@as(usize, 3), cr.sequence.?.offset);
    try testing.expectEqual(@as(usize, 0), interp.reportIndex(cr));
    const raw = [_]u8{ 0, 7, 0, 5 };
    const a = (try interp.processReport(0, &raw)).?;
    const b = (try interp.processReport(0, &raw)).?;
    try testing.expectEqual(a.ax, b.ax);
    try testing.expectEqual(@as(?i16, a.ax), (try interp.processReport(0, &raw)).?.ax);
}
