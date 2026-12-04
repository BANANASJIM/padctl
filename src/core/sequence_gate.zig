const std = @import("std");
const MAX_REPORTS = @import("interpreter.zig").MAX_REPORTS;
const GamepadStateDelta = @import("state.zig").GamepadStateDelta;

/// How long stale reports may continue before the input is treated as lost.
/// Matches SDL's BLUETOOTH_DISCONNECT_TIMEOUT_MS (SDL_hidapi_ps5.c).
pub const release_after_ms: i128 = 500;

pub const Verdict = enum {
    /// Counter changed: process the report normally.
    fresh,
    /// First report (baseline) or a repeated counter: discard.
    drop,
    /// Stale for `release_after_ns` since the last fresh report: emit one
    /// neutral state, then keep dropping.
    release,
};

const Slot = struct {
    baseline: [8]u8 = undefined,
    len: u8 = 0,
    has_baseline: bool = false,
    last_fresh_ns: i128 = 0,
    released: bool = false,
};

/// Drops reports a dongle replays after the pad has gone away. One slot per
/// compiled `[[report]]`, indexed by its position in the interpreter.
pub const SequenceGate = struct {
    slots: [MAX_REPORTS]Slot = [_]Slot{.{}} ** MAX_REPORTS,
    release_after_ns: i128 = release_after_ms * std.time.ns_per_ms,

    pub fn observe(self: *SequenceGate, index: usize, seq: []const u8, now_ns: i128) Verdict {
        const s = &self.slots[index];
        const same = s.has_baseline and std.mem.eql(u8, s.baseline[0..s.len], seq);
        if (!same) {
            const was_baseline = !s.has_baseline;
            s.len = @intCast(seq.len);
            @memcpy(s.baseline[0..seq.len], seq);
            s.has_baseline = true;
            s.last_fresh_ns = now_ns;
            s.released = false;
            return if (was_baseline) .drop else .fresh;
        }
        if (s.released or now_ns - s.last_fresh_ns < self.release_after_ns) return .drop;
        s.released = true;
        return .release;
    }

    pub const Expiry = struct {
        /// At least one report went quiet for the full delay and was released.
        release: bool = false,
        /// Time until the next still-live report would expire.
        next_ns: ?i128 = null,
    };

    /// Timer path: nothing arrived at all. Releases every report that has been
    /// silent for the full delay since its last fresh frame.
    pub fn expire(self: *SequenceGate, now_ns: i128) Expiry {
        var ex = Expiry{};
        for (&self.slots) |*s| {
            if (!s.has_baseline or s.released) continue;
            const left = self.release_after_ns - (now_ns - s.last_fresh_ns);
            if (left <= 0) {
                s.released = true;
                ex.release = true;
            } else if (ex.next_ns == null or left < ex.next_ns.?) {
                ex.next_ns = left;
            }
        }
        return ex;
    }

    /// True while some report could still expire.
    pub fn anyLive(self: *const SequenceGate) bool {
        for (self.slots) |s| if (s.has_baseline and !s.released) return true;
        return false;
    }

    pub fn isLive(self: *const SequenceGate, index: usize) bool {
        return self.slots[index].has_baseline and !self.slots[index].released;
    }

    pub fn reset(self: *SequenceGate) void {
        const after = self.release_after_ns;
        self.* = .{ .release_after_ns = after };
    }
};

/// Everything released or centred; battery is not input and is left alone.
pub fn neutralDelta() GamepadStateDelta {
    return .{
        .ax = 0,
        .ay = 0,
        .rx = 0,
        .ry = 0,
        .lt = 0,
        .rt = 0,
        .buttons = 0,
        .gyro_x = 0,
        .gyro_y = 0,
        .gyro_z = 0,
        .accel_x = 0,
        .accel_y = 0,
        .accel_z = 0,
        .touch0_x = 0,
        .touch0_y = 0,
        .touch1_x = 0,
        .touch1_y = 0,
        .touch0_active = false,
        .touch1_active = false,
    };
}

const testing = std.testing;
const ms = std.time.ns_per_ms;

test "sequence_gate: first report is the baseline and is dropped" {
    var g = SequenceGate{};
    try testing.expectEqual(Verdict.drop, g.observe(0, &.{0x10}, 0));
}

test "sequence_gate: changed bytes are fresh, equal bytes are stale" {
    var g = SequenceGate{};
    _ = g.observe(0, &.{0x10}, 0);
    try testing.expectEqual(Verdict.fresh, g.observe(0, &.{0x11}, 1 * ms));
    try testing.expectEqual(Verdict.drop, g.observe(0, &.{0x11}, 2 * ms));
    try testing.expectEqual(Verdict.fresh, g.observe(0, &.{0x12}, 3 * ms));
}

test "sequence_gate: releases once after the threshold, then keeps dropping" {
    var g = SequenceGate{};
    _ = g.observe(0, &.{0x10}, 0);
    _ = g.observe(0, &.{0x11}, 10 * ms);
    try testing.expectEqual(Verdict.drop, g.observe(0, &.{0x11}, 509 * ms));
    try testing.expectEqual(Verdict.release, g.observe(0, &.{0x11}, 510 * ms));
    try testing.expectEqual(Verdict.drop, g.observe(0, &.{0x11}, 520 * ms));
    try testing.expectEqual(Verdict.drop, g.observe(0, &.{0x11}, 5000 * ms));
}

test "sequence_gate: fresh report after release resumes and re-arms" {
    var g = SequenceGate{};
    _ = g.observe(0, &.{0x10}, 0);
    _ = g.observe(0, &.{0x10}, 600 * ms);
    try testing.expectEqual(Verdict.fresh, g.observe(0, &.{0x20}, 700 * ms));
    try testing.expectEqual(Verdict.drop, g.observe(0, &.{0x20}, 800 * ms));
    try testing.expectEqual(Verdict.release, g.observe(0, &.{0x20}, 1200 * ms));
}

test "sequence_gate: baseline counts as the start of the stale window" {
    var g = SequenceGate{};
    _ = g.observe(0, &.{0x10}, 0);
    try testing.expectEqual(Verdict.release, g.observe(0, &.{0x10}, 500 * ms));
}

test "sequence_gate: report indices are independent" {
    var g = SequenceGate{};
    _ = g.observe(0, &.{0x10}, 0);
    _ = g.observe(1, &.{0x10}, 0);
    try testing.expectEqual(Verdict.fresh, g.observe(1, &.{0x11}, 100 * ms));
    try testing.expectEqual(Verdict.release, g.observe(0, &.{0x10}, 600 * ms));
    try testing.expectEqual(Verdict.drop, g.observe(1, &.{0x11}, 550 * ms));
}

test "sequence_gate: multi-byte counters compare every byte" {
    var g = SequenceGate{};
    _ = g.observe(0, &.{ 1, 2, 3, 4 }, 0);
    try testing.expectEqual(Verdict.drop, g.observe(0, &.{ 1, 2, 3, 4 }, 1 * ms));
    try testing.expectEqual(Verdict.fresh, g.observe(0, &.{ 1, 2, 3, 5 }, 2 * ms));
    try testing.expectEqual(Verdict.fresh, g.observe(0, &.{ 9, 2, 3, 5 }, 3 * ms));
}

test "sequence_gate: size 1 and size 8 counters" {
    var g = SequenceGate{};
    _ = g.observe(0, &.{0xff}, 0);
    try testing.expectEqual(Verdict.fresh, g.observe(0, &.{0x00}, 1 * ms));
    const a = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var b = a;
    b[7] = 9;
    _ = g.observe(1, &a, 0);
    try testing.expectEqual(Verdict.drop, g.observe(1, &a, 1 * ms));
    try testing.expectEqual(Verdict.fresh, g.observe(1, &b, 2 * ms));
}

test "sequence_gate: reset forgets the baseline but keeps the threshold" {
    var g = SequenceGate{ .release_after_ns = 5 * ms };
    _ = g.observe(0, &.{0x10}, 0);
    g.reset();
    try testing.expectEqual(Verdict.drop, g.observe(0, &.{0x10}, 1 * ms));
    try testing.expectEqual(@as(i128, 5 * ms), g.release_after_ns);
}

test "sequence_gate: neutral delta zeroes input and leaves battery untouched" {
    const d = neutralDelta();
    try testing.expectEqual(@as(?u64, 0), d.buttons);
    try testing.expectEqual(@as(?i16, 0), d.ax);
    try testing.expectEqual(@as(?u8, 0), d.rt);
    try testing.expectEqual(@as(?i16, 0), d.gyro_z);
    try testing.expectEqual(@as(?bool, false), d.touch1_active);
    try testing.expectEqual(@as(?u8, null), d.battery_level);
}

test "sequence_gate: expire releases silent reports once and reports the next deadline" {
    var g = SequenceGate{};
    _ = g.observe(0, &.{0x10}, 0);
    _ = g.observe(1, &.{0x10}, 0);
    _ = g.observe(1, &.{0x11}, 200 * ms);
    const first = g.expire(500 * ms);
    try testing.expect(first.release);
    try testing.expectEqual(@as(?i128, 200 * ms), first.next_ns);
    try testing.expect(g.anyLive());
    const second = g.expire(700 * ms);
    try testing.expect(second.release);
    try testing.expectEqual(@as(?i128, null), second.next_ns);
    try testing.expect(!g.anyLive());
    try testing.expect(!g.expire(900 * ms).release);
}

test "sequence_gate: a fresh report after a timer release resumes" {
    var g = SequenceGate{};
    _ = g.observe(0, &.{0x10}, 0);
    try testing.expect(g.expire(600 * ms).release);
    try testing.expectEqual(Verdict.drop, g.observe(0, &.{0x10}, 700 * ms));
    try testing.expectEqual(Verdict.fresh, g.observe(0, &.{0x11}, 800 * ms));
    try testing.expect(g.isLive(0));
}
