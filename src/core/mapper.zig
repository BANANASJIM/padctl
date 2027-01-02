const std = @import("std");
const toml = @import("toml");
const mapping = @import("../config/mapping.zig");
const state = @import("state.zig");
const layer = @import("layer.zig");
const gyro = @import("gyro.zig");
const stick = @import("stick.zig");
const macro_player_mod = @import("macro_player.zig");
const timer_queue_mod = @import("timer_queue.zig");
const aux_event_mod = @import("aux_event.zig");
const c = @cImport(@cInclude("linux/input-event-codes.h"));

const posix = std.posix;

const REL_X: u16 = c.REL_X;
const REL_Y: u16 = c.REL_Y;
const REL_WHEEL: u16 = c.REL_WHEEL;
const REL_HWHEEL: u16 = c.REL_HWHEEL;

const remap_mod = @import("remap.zig");
const gesture_mod = @import("gesture.zig");
const chord_detector_mod = @import("chord_detector.zig");
const input_trace = @import("../diagnostics/input_trace.zig");
pub const RemapTargetResolved = remap_mod.RemapTargetResolved;
pub const resolveTarget = remap_mod.resolveTarget;
pub const AuxEvent = aux_event_mod.AuxEvent;
pub const AuxEventList = aux_event_mod.AuxEventList;
pub const TimerRequest = @import("timer_request.zig").TimerRequest;
pub const ChordDetector = chord_detector_mod.Detector;
pub const ChordDetectorConfig = chord_detector_mod.Config;

const MacroPlayer = macro_player_mod.MacroPlayer;
const TimerQueue = timer_queue_mod.TimerQueue;

const GamepadState = state.GamepadState;
const GamepadStateDelta = state.GamepadStateDelta;
const ButtonId = state.ButtonId;
const LayerState = layer.LayerState;
const MappingConfig = mapping.MappingConfig;
const LayerConfig = mapping.LayerConfig;

pub const OutputEvents = struct {
    gamepad: GamepadState,
    prev: GamepadState,
    aux: AuxEventList,
    timer_request: ?TimerRequest = null,
    chord_switch_request: ?u8 = null,
};

pub const LayerTimerEvents = struct {
    gamepad: ?GamepadState = null,
    aux: AuxEventList = .{},
};

pub const MacroTimerEvents = struct {
    gamepad: ?GamepadState = null,
    aux: AuxEventList = .{},
};

const BUTTON_COUNT = @typeInfo(ButtonId).@"enum".fields.len;

const ResolvedRemap = struct {
    inject: [BUTTON_COUNT]?RemapTargetResolved,
    suppress: u64,
};

const AuxDownTarget = union(enum) {
    key: u16,
    mouse_button: u16,
};

const AUX_TAP_RELEASE_DELAY_NS: i128 = 30 * std.time.ns_per_ms;
const GAMEPAD_TAP_RELEASE_DELAY_NS: i128 = 120 * std.time.ns_per_ms;
const MACRO_GAMEPAD_TAP_RELEASE_DELAY_NS: i128 = 30 * std.time.ns_per_ms;
const AUX_TAP_RELEASE_TOKEN_SLOTS = BUTTON_COUNT;
const MACRO_GAMEPAD_TAP_TOKEN_SLOTS = 32;
const GESTURE_TOKEN_SLOTS = gesture_mod.GESTURE_SLOTS * 2;

const AuxTapReleaseTokenEntry = struct {
    token: u32,
    target: AuxDownTarget,
};

const AuxTapReleaseTokenTable = struct {
    entries: [AUX_TAP_RELEASE_TOKEN_SLOTS]?AuxTapReleaseTokenEntry = [_]?AuxTapReleaseTokenEntry{null} ** AUX_TAP_RELEASE_TOKEN_SLOTS,

    fn put(self: *AuxTapReleaseTokenTable, token: u32, target: AuxDownTarget) bool {
        for (&self.entries) |*e| {
            if (e.* == null) {
                e.* = .{ .token = token, .target = target };
                return true;
            }
        }
        return false;
    }

    fn take(self: *AuxTapReleaseTokenTable, token: u32) ?AuxDownTarget {
        for (&self.entries) |*e| {
            if (e.*) |v| {
                if (v.token == token) {
                    e.* = null;
                    return v.target;
                }
            }
        }
        return null;
    }

    fn takeTarget(self: *AuxTapReleaseTokenTable, target: AuxDownTarget) ?AuxTapReleaseTokenEntry {
        for (&self.entries) |*e| {
            if (e.*) |v| {
                if (auxDownTargetEql(v.target, target)) {
                    e.* = null;
                    return v;
                }
            }
        }
        return null;
    }
};

const SourceGamepadTapReleaseTokenEntry = struct {
    token: u32,
    mask: u64,
};

const SourceGamepadTapReleaseTokenTable = struct {
    // One live tap per physical source (gesture or hold-layer trigger).
    // Indexing by source preserves overlapping taps that target the same
    // virtual button while allowing re-pressing the source to cancel its
    // prior pulse immediately.
    entries: [BUTTON_COUNT]?SourceGamepadTapReleaseTokenEntry =
        [_]?SourceGamepadTapReleaseTokenEntry{null} ** BUTTON_COUNT,

    fn replaceSource(
        self: *SourceGamepadTapReleaseTokenTable,
        src_idx: u6,
        entry: SourceGamepadTapReleaseTokenEntry,
    ) ?SourceGamepadTapReleaseTokenEntry {
        const prior = self.entries[src_idx];
        self.entries[src_idx] = entry;
        return prior;
    }

    fn take(self: *SourceGamepadTapReleaseTokenTable, token: u32) ?SourceGamepadTapReleaseTokenEntry {
        for (&self.entries) |*e| {
            if (e.*) |v| {
                if (v.token == token) {
                    e.* = null;
                    return v;
                }
            }
        }
        return null;
    }

    fn takeSource(self: *SourceGamepadTapReleaseTokenTable, src_idx: u6) ?SourceGamepadTapReleaseTokenEntry {
        const prior = self.entries[src_idx];
        self.entries[src_idx] = null;
        return prior;
    }

    fn activeMask(self: *const SourceGamepadTapReleaseTokenTable) u64 {
        var mask: u64 = 0;
        for (self.entries) |entry| {
            if (entry) |e| mask |= e.mask;
        }
        return mask;
    }

    fn clear(self: *SourceGamepadTapReleaseTokenTable) void {
        self.entries = [_]?SourceGamepadTapReleaseTokenEntry{null} ** BUTTON_COUNT;
    }
};

const MacroGamepadTapReleaseTokenEntry = struct {
    token: u32,
    mask: u64,
    // Timer token of the still-active MacroPlayer that emitted this tap, or
    // null once that macro has completed so layer transitions cancel only
    // in-flight macros' taps.
    owner_macro_token: ?u32,
};

const MacroGamepadTapReleaseTokenTable = struct {
    entries: [MACRO_GAMEPAD_TAP_TOKEN_SLOTS]?MacroGamepadTapReleaseTokenEntry =
        [_]?MacroGamepadTapReleaseTokenEntry{null} ** MACRO_GAMEPAD_TAP_TOKEN_SLOTS,

    const PutResult = union(enum) {
        inserted,
        replaced: u32,
        full,
    };

    fn canPutOrReplaceSame(
        self: *const MacroGamepadTapReleaseTokenTable,
        owner_macro_token: ?u32,
        mask: u64,
    ) bool {
        for (self.entries) |entry| {
            const v = entry orelse return true;
            if (v.owner_macro_token == owner_macro_token and v.mask == mask) return true;
        }
        return false;
    }

    fn putOrReplaceSame(
        self: *MacroGamepadTapReleaseTokenTable,
        entry: MacroGamepadTapReleaseTokenEntry,
    ) PutResult {
        for (&self.entries) |*e| {
            if (e.*) |v| {
                if (v.owner_macro_token == entry.owner_macro_token and v.mask == entry.mask) {
                    const prior_token = v.token;
                    e.* = entry;
                    return .{ .replaced = prior_token };
                }
            }
        }
        for (&self.entries) |*e| {
            if (e.* == null) {
                e.* = entry;
                return .inserted;
            }
        }
        return .full;
    }

    fn take(self: *MacroGamepadTapReleaseTokenTable, token: u32) ?MacroGamepadTapReleaseTokenEntry {
        for (&self.entries) |*e| {
            if (e.*) |v| {
                if (v.token == token) {
                    e.* = null;
                    return v;
                }
            }
        }
        return null;
    }

    fn detachOwner(self: *MacroGamepadTapReleaseTokenTable, owner_macro_token: u32) void {
        for (&self.entries) |*e| {
            if (e.*) |*v| {
                if (v.owner_macro_token == owner_macro_token) v.owner_macro_token = null;
            }
        }
    }

    fn cancelOwner(
        self: *MacroGamepadTapReleaseTokenTable,
        owner_macro_token: u32,
        timer_queue: *TimerQueue,
        now_ns: i128,
    ) void {
        for (&self.entries) |*e| {
            if (e.*) |v| {
                if (v.owner_macro_token == owner_macro_token) {
                    timer_queue.cancel(v.token, now_ns);
                    e.* = null;
                }
            }
        }
    }

    fn activeMask(self: *const MacroGamepadTapReleaseTokenTable) u64 {
        var mask: u64 = 0;
        for (self.entries) |entry| {
            if (entry) |e| mask |= e.mask;
        }
        return mask;
    }

    fn clear(self: *MacroGamepadTapReleaseTokenTable) void {
        self.entries = [_]?MacroGamepadTapReleaseTokenEntry{null} ** MACRO_GAMEPAD_TAP_TOKEN_SLOTS;
    }
};

const GestureTokenEntry = struct {
    token: u32,
    src_idx: u6,
    leg: gesture_mod.GestureLeg,
};

// Gyro joystick processing is stateful and runs only on physical input
// frames. Timer-origin output frames reuse the last axes it produced instead
// of recomputing motion or briefly exposing the underlying physical sticks.
const GyroJoystickAxes = struct {
    ax: ?i16 = null,
    ay: ?i16 = null,
    rx: ?i16 = null,
    ry: ?i16 = null,
};

// Raw pre-blend gyro joystick output from the latest IMU sample, reused on
// interleaved non-IMU reports so physical stick changes still blend cleanly
// without advancing GyroProcessor on stale samples.
const GyroJoystickOutput = struct {
    x: ?i16 = null,
    y: ?i16 = null,
};

// Maps live timer tokens armed by the gesture engine back to (slot, leg) so
// onMacroTimerExpired can route expiry. Bounded by concurrent gesture timers.
const GestureTokenTable = struct {
    entries: [GESTURE_TOKEN_SLOTS]?GestureTokenEntry = [_]?GestureTokenEntry{null} ** GESTURE_TOKEN_SLOTS,

    fn put(self: *GestureTokenTable, token: u32, src_idx: u6, leg: gesture_mod.GestureLeg) void {
        for (&self.entries) |*e| {
            if (e.* == null) {
                e.* = .{ .token = token, .src_idx = src_idx, .leg = leg };
                return;
            }
        }
    }

    fn take(self: *GestureTokenTable, token: u32) ?GestureTokenEntry {
        for (&self.entries) |*e| {
            if (e.*) |v| {
                if (v.token == token) {
                    e.* = null;
                    return v;
                }
            }
        }
        return null;
    }

    fn clear(self: *GestureTokenTable) void {
        self.entries = [_]?GestureTokenEntry{null} ** GESTURE_TOKEN_SLOTS;
    }
};

pub const Mapper = struct {
    config: *const MappingConfig,
    layer: LayerState,
    /// Bumped whenever the active layer may have changed.
    layer_gen: u32 = 0,
    state: GamepadState,
    prev: GamepadState,
    gyro_proc: gyro.GyroProcessor,
    last_gyro_joy: GyroJoystickOutput,
    last_gyro_joystick_axes: GyroJoystickAxes,
    stick_left: stick.StickProcessor,
    stick_right: stick.StickProcessor,
    suppressed_buttons: u64,
    injected_buttons: u64,
    // Buttons already held when this mapper was seeded; ignore their edges until release.
    seeded_buttons: u64,
    aux_down_targets: [BUTTON_COUNT]?AuxDownTarget,
    gesture_aux_down_targets: [BUTTON_COUNT]?AuxDownTarget,
    aux_tap_release_tokens: AuxTapReleaseTokenTable,
    source_gamepad_tap_release_tokens: SourceGamepadTapReleaseTokenTable,
    macro_gamepad_tap_release_tokens: MacroGamepadTapReleaseTokenTable,
    gesture_engine: gesture_mod.GestureEngine,
    gesture_tokens: GestureTokenTable,
    // Gamepad bits held by an active gesture hold leg; re-asserted each frame
    // until the hold leg emits its release.
    gesture_held_gamepad: u64,
    // Gamepad bits held by the active layer's `hold` passthrough output;
    // re-asserted each frame while the layer is ACTIVE.
    layer_held_gamepad: u64,
    // Active key/mouse `hold` output: emitted as a .press edge when the layer
    // goes ACTIVE, matched by a .release on every deactivation path.
    layer_hold_aux_down: ?AuxDownTarget,
    timer_fd: std.posix.fd_t,
    allocator: std.mem.Allocator,
    active_macros: std.ArrayList(MacroPlayer),
    timer_queue: TimerQueue,
    next_token: u32,
    resolved_base: ResolvedRemap,
    resolved_layers: []ResolvedRemap,
    // Pre-resolved `hold` passthrough target per layer (null = no hold output),
    // parallel to resolved_layers.
    resolved_layer_holds: []?RemapTargetResolved,
    // In-controller mapping switch via chord detection. null disables the feature.
    chord_detector: ?ChordDetector = null,

    pub fn init(config: *const MappingConfig, timer_fd: std.posix.fd_t, allocator: std.mem.Allocator) !Mapper {
        const base = if (config.remap) |m| try precomputeRemap(allocator, m) else ResolvedRemap{
            .inject = [_]?RemapTargetResolved{null} ** BUTTON_COUNT,
            .suppress = 0,
        };
        errdefer freeResolvedRemap(allocator, base);

        const layers = config.layer orelse &.{};
        const resolved_layers = try allocator.alloc(ResolvedRemap, layers.len);
        errdefer allocator.free(resolved_layers);

        var initialized: usize = 0;
        errdefer for (resolved_layers[0..initialized]) |r| freeResolvedRemap(allocator, r);

        for (layers, 0..) |*lc, i| {
            resolved_layers[i] = if (lc.remap) |m| try precomputeRemap(allocator, m) else ResolvedRemap{
                .inject = [_]?RemapTargetResolved{null} ** BUTTON_COUNT,
                .suppress = 0,
            };
            initialized = i + 1;
        }

        const resolved_layer_holds = try allocator.alloc(?RemapTargetResolved, layers.len);
        errdefer allocator.free(resolved_layer_holds);
        for (layers, 0..) |*lc, i| {
            resolved_layer_holds[i] = if (lc.hold) |h| try resolveLayerHold(h) else null;
        }

        return .{
            .config = config,
            .layer = LayerState.init(allocator),
            .state = .{},
            .prev = .{},
            .gyro_proc = .{},
            .last_gyro_joy = .{},
            .last_gyro_joystick_axes = .{},
            .stick_left = .{},
            .stick_right = .{},
            .suppressed_buttons = 0,
            .injected_buttons = 0,
            .seeded_buttons = 0,
            .aux_down_targets = [_]?AuxDownTarget{null} ** BUTTON_COUNT,
            .gesture_aux_down_targets = [_]?AuxDownTarget{null} ** BUTTON_COUNT,
            .aux_tap_release_tokens = .{},
            .source_gamepad_tap_release_tokens = .{},
            .macro_gamepad_tap_release_tokens = .{},
            .gesture_engine = .{},
            .gesture_tokens = .{},
            .gesture_held_gamepad = 0,
            .layer_held_gamepad = 0,
            .layer_hold_aux_down = null,
            .timer_fd = timer_fd,
            .allocator = allocator,
            .active_macros = .{},
            .timer_queue = TimerQueue.init(allocator, timer_fd),
            .next_token = 1,
            .resolved_base = base,
            .resolved_layers = resolved_layers,
            .resolved_layer_holds = resolved_layer_holds,
        };
    }

    pub fn deinit(self: *Mapper) void {
        self.layer.deinit();
        self.active_macros.deinit(self.allocator);
        self.gesture_engine.reset();
        self.gesture_tokens.clear();
        self.timer_queue.deinit();
        freeResolvedRemap(self.allocator, self.resolved_base);
        for (self.resolved_layers) |r| freeResolvedRemap(self.allocator, r);
        self.allocator.free(self.resolved_layers);
        self.allocator.free(self.resolved_layer_holds);
    }

    pub fn setChordDetector(self: *Mapper, cfg: ChordDetectorConfig) void {
        self.chord_detector = ChordDetector.init(cfg);
    }

    pub fn seedInputState(self: *Mapper, current: GamepadState) void {
        var seeded = current;
        self.applyTriggerThreshold(&seeded);
        // The carried-over axes may be stale; the DPad* bits are the source.
        seeded.synthesizeDpadAxes();
        self.state = seeded;
        self.prev = seeded;
        self.seeded_buttons = seeded.buttons;
        self.last_gyro_joy = .{};
        self.last_gyro_joystick_axes = .{};
    }

    pub fn resetRuntimeState(self: *Mapper) void {
        self.layer.tap_hold = null;
        self.layer.toggled.clearRetainingCapacity();
        self.layer_gen +%= 1;
        self.state = .{};
        self.prev = .{};
        self.gyro_proc.reset();
        self.last_gyro_joy = .{};
        self.last_gyro_joystick_axes = .{};
        self.stick_left.reset();
        self.stick_right.reset();
        self.suppressed_buttons = 0;
        self.injected_buttons = 0;
        self.seeded_buttons = 0;
        self.aux_down_targets = [_]?AuxDownTarget{null} ** BUTTON_COUNT;
        self.gesture_aux_down_targets = [_]?AuxDownTarget{null} ** BUTTON_COUNT;
        self.aux_tap_release_tokens = .{};
        self.source_gamepad_tap_release_tokens = .{};
        self.macro_gamepad_tap_release_tokens = .{};
        self.gesture_engine.reset();
        self.gesture_tokens.clear();
        self.gesture_held_gamepad = 0;
        // callers must releaseMapperAux first; this only clears state, no release edge.
        self.layer_held_gamepad = 0;
        self.layer_hold_aux_down = null;
        self.active_macros.clearRetainingCapacity();
        self.timer_queue.clear();
        self.next_token = 1;
        if (self.chord_detector) |cd| {
            self.chord_detector = ChordDetector.init(cd.cfg);
        }
    }

    fn applyTriggerThreshold(self: *const Mapper, gs: *GamepadState) void {
        if (self.config.trigger_threshold) |threshold| {
            const lt_bit = @as(u64, 1) << @intCast(@intFromEnum(ButtonId.LT));
            const rt_bit = @as(u64, 1) << @intCast(@intFromEnum(ButtonId.RT));
            if (gs.lt > threshold) {
                gs.buttons |= lt_bit;
            } else {
                gs.buttons &= ~lt_bit;
            }
            if (gs.rt > threshold) {
                gs.buttons |= rt_bit;
            } else {
                gs.buttons &= ~rt_bit;
            }
        }
    }

    pub fn releaseHeldAux(self: *Mapper) AuxEventList {
        var aux = AuxEventList{};
        for (&self.aux_down_targets) |*target| {
            if (target.*) |down| {
                emitAuxDownRelease(down, &aux);
                target.* = null;
            }
        }
        if (self.layer_hold_aux_down) |down| {
            emitAuxDownRelease(down, &aux);
            self.layer_hold_aux_down = null;
        }
        self.layer_held_gamepad = 0;

        var injected: u64 = 0;
        for (self.active_macros.items) |*player| {
            player.emitPendingReleases(&aux, &injected);
        }
        self.active_macros.clearRetainingCapacity();

        for (&self.gesture_aux_down_targets) |*target| {
            if (target.*) |down| {
                emitAuxDownRelease(down, &aux);
                target.* = null;
            }
        }
        releasePendingAuxTapReleases(self, &aux, null);
        self.source_gamepad_tap_release_tokens.clear();
        self.macro_gamepad_tap_release_tokens.clear();
        return aux;
    }

    fn suppressSeededEdges(self: *Mapper) void {
        if (self.seeded_buttons == 0) return;

        const still_held = self.seeded_buttons & self.state.buttons;
        const released = self.seeded_buttons & ~self.state.buttons;
        var suppress_release = released;
        for (self.aux_down_targets, 0..) |target, i| {
            if (target != null) {
                suppress_release &= ~(@as(u64, 1) << @as(u6, @intCast(i)));
            }
        }
        self.prev.buttons = (self.prev.buttons | still_held) & ~suppress_release;
        self.seeded_buttons = still_held;
    }

    // `now_ns` is the ppoll-wakeup CLOCK_MONOTONIC snapshot from the caller;
    // must match the value passed to onMacroTimerExpired() in the same wakeup so
    // tap/hold boundary decisions see a single timeline.
    pub fn apply(self: *Mapper, delta: GamepadStateDelta, dt_ms: u32, now_ns: i128) !OutputEvents {
        var aux = AuxEventList{};

        self.state.applyDelta(delta);
        // Arrow-mode edge detection reads self.state/self.prev dpad axes, so
        // they must track the DPad* bits the same way the emitted frame does.
        self.state.synthesizeDpadAxes();
        self.applyTriggerThreshold(&self.state);
        self.suppressSeededEdges();

        const configs = self.config.layer orelse &.{};
        const action = self.layer.processLayerTriggers(configs, self.state.buttons, self.prev.buttons, now_ns);
        var timer_request: ?TimerRequest = null;
        if (action.arm_timer_ms) |ms| {
            timer_request = .{ .arm = @intCast(ms) };
        } else if (action.disarm_timer) {
            timer_request = .{ .disarm = {} };
        }
        if (action.active_changed) {
            self.handleLayerActiveChanged(&aux, now_ns);
        }

        self.suppressed_buttons = 0;
        self.injected_buttons = 0;

        // Suppress layer trigger buttons so they don't leak to uinput output.
        // Trigger buttons are consumed by the layer system regardless of
        // whether the layer is currently active.
        for (configs) |*cfg| {
            const trigger_id = std.meta.stringToEnum(ButtonId, cfg.trigger) orelse continue;
            self.suppressed_buttons |= @as(u64, 1) << @as(u6, @intCast(@intFromEnum(trigger_id)));
        }

        // Chord switch detection. Selector buttons must not leak to uinput output
        // while the modifier is held; the supervisor performs the actual mapping
        // switch in response to chord_switch_request.
        var chord_switch_request: ?u8 = null;
        if (self.chord_detector) |*cd| {
            const cd_now: u64 = @intCast(@max(now_ns, 0));
            const cr = cd.step(self.state.buttons, self.prev.buttons, cd_now);
            self.suppressed_buttons |= cr.suppress_mask;
            chord_switch_request = cr.chord_index;
        }

        // per-source inject map: null = not mapped, Some = last-write target
        var per_src_inject: [BUTTON_COUNT]?RemapTargetResolved = [_]?RemapTargetResolved{null} ** BUTTON_COUNT;

        var suppress_dpad_hat: bool = false;
        var suppress_right_stick_gyro: bool = false;
        var suppress_left_stick_gyro: bool = false;
        var gyro_joy_x: ?i16 = null;
        var gyro_joy_y: ?i16 = null;
        var gyro_blend_stick: bool = false;
        const left_cfg = self.effectiveStickConfig(.left);
        const right_cfg = self.effectiveStickConfig(.right);
        {
            const gcfg = self.effectiveGyroConfig();
            const activate_spec = blk: {
                if (self.layer.getActive(self.config.layer orelse &.{})) |active| {
                    if (active.gyro) |g| break :blk g.activate;
                }
                break :blk if (self.config.gyro) |g| g.activate else null;
            };
            if (checkGyroActivate(activate_spec, self.state.buttons)) {
                const is_mouse = std.mem.eql(u8, gcfg.mode, "mouse");
                const is_joystick = std.mem.eql(u8, gcfg.mode, "joystick");
                if (!is_mouse and !is_joystick) {
                    self.last_gyro_joy = .{};
                } else {
                    const has_motion = if (is_joystick and gcfg.response == .tilt)
                        deltaHasAccel(delta)
                    else
                        deltaHasGyro(delta);

                    if (has_motion) {
                        const gout = self.gyro_proc.processMotion(
                            &gcfg,
                            self.state.gyro_x,
                            self.state.gyro_y,
                            self.state.gyro_z,
                            self.state.accel_x,
                            self.state.accel_y,
                            self.state.accel_z,
                        );
                        if (is_mouse) {
                            self.last_gyro_joy = .{};
                            if (gout.rel_x != 0) aux.append(.{ .rel = .{ .code = REL_X, .value = gout.rel_x } }) catch {};
                            if (gout.rel_y != 0) aux.append(.{ .rel = .{ .code = REL_Y, .value = gout.rel_y } }) catch {};
                        } else {
                            self.last_gyro_joy = .{ .x = gout.joy_x, .y = gout.joy_y };
                        }
                    } else if (is_mouse) {
                        self.last_gyro_joy = .{};
                    }

                    if (is_joystick) {
                        gyro_blend_stick = gcfg.blend_stick;
                        if (self.last_gyro_joy.x) |jx| {
                            gyro_joy_x = jx;
                            switch (gcfg.target) {
                                .right_stick => suppress_right_stick_gyro = true,
                                .left_stick => suppress_left_stick_gyro = true,
                            }
                        }
                        if (self.last_gyro_joy.y) |jy| {
                            gyro_joy_y = jy;
                            switch (gcfg.target) {
                                .right_stick => suppress_right_stick_gyro = true,
                                .left_stick => suppress_left_stick_gyro = true,
                            }
                        }
                    }
                }
            } else {
                self.gyro_proc.reset();
                self.last_gyro_joy = .{};
            }

            const left_out = self.stick_left.process(&left_cfg, self.state.ax, self.state.ay, dt_ms);
            if (std.mem.eql(u8, left_cfg.mode, "mouse")) {
                if (left_out.rel_x != 0) aux.append(.{ .rel = .{ .code = REL_X, .value = left_out.rel_x } }) catch {};
                if (left_out.rel_y != 0) aux.append(.{ .rel = .{ .code = REL_Y, .value = left_out.rel_y } }) catch {};
            } else if (std.mem.eql(u8, left_cfg.mode, "scroll")) {
                if (left_out.wheel != 0) aux.append(.{ .rel = .{ .code = REL_WHEEL, .value = left_out.wheel } }) catch {};
                if (left_out.hwheel != 0) aux.append(.{ .rel = .{ .code = REL_HWHEEL, .value = left_out.hwheel } }) catch {};
            }

            const right_out = self.stick_right.process(&right_cfg, self.state.rx, self.state.ry, dt_ms);
            if (std.mem.eql(u8, right_cfg.mode, "mouse")) {
                if (right_out.rel_x != 0) aux.append(.{ .rel = .{ .code = REL_X, .value = right_out.rel_x } }) catch {};
                if (right_out.rel_y != 0) aux.append(.{ .rel = .{ .code = REL_Y, .value = right_out.rel_y } }) catch {};
            } else if (std.mem.eql(u8, right_cfg.mode, "scroll")) {
                if (right_out.wheel != 0) aux.append(.{ .rel = .{ .code = REL_WHEEL, .value = right_out.wheel } }) catch {};
                if (right_out.hwheel != 0) aux.append(.{ .rel = .{ .code = REL_HWHEEL, .value = right_out.hwheel } }) catch {};
            }

            const dpad_cfg = self.effectiveDpadConfig();
            @import("dpad.zig").processDpad(
                self.state.dpad_x,
                self.state.dpad_y,
                self.prev.dpad_x,
                self.prev.dpad_y,
                &dpad_cfg,
                &aux,
                &self.suppressed_buttons,
                &suppress_dpad_hat,
            );
        }

        // Base remap: copy precomputed suppress mask + inject targets.
        self.suppressed_buttons |= self.resolved_base.suppress;
        for (self.resolved_base.inject, 0..) |t, i| {
            if (t) |target| per_src_inject[i] = target;
        }

        // Layer remap: OR-accumulate suppress, last-write-wins for inject.
        if (self.layer.getActiveIndex(configs)) |idx| {
            const lr = &self.resolved_layers[idx];
            self.suppressed_buttons |= lr.suppress;
            for (lr.inject, 0..) |t, i| {
                if (t) |target| per_src_inject[i] = target;
            }
        }

        var inject_axes: remap_mod.AxisFloor = .{};

        for (0..BUTTON_COUNT) |i| {
            const src_mask: u64 = @as(u64, 1) << @as(u6, @intCast(i));
            const pressed = (self.state.buttons & src_mask) != 0;
            const prev_pressed = (self.prev.buttons & src_mask) != 0;
            if (!pressed and prev_pressed) {
                if (self.aux_down_targets[i]) |down| {
                    emitAuxDownRelease(down, &aux);
                    self.aux_down_targets[i] = null;
                }
            }

            // A new press ends any timer-owned tap from this physical source
            // before dispatching the source's current target. This must live at
            // the common mapping entry because a layer may have changed the
            // source from a gesture to another target kind, or to no mapping,
            // since the tap.
            if (pressed and !prev_pressed) {
                if (self.source_gamepad_tap_release_tokens.takeSource(@intCast(i))) |prior| {
                    self.timer_queue.cancel(prior.token, now_ns);
                }
            }
            const target = per_src_inject[i] orelse continue;
            switch (target) {
                .macro => |name| {
                    if (pressed and !prev_pressed) {
                        if (self.findMacro(name)) |m| {
                            const token = self.next_token;
                            self.next_token +%= 1;
                            const player = MacroPlayer.init(m, token, @intCast(i));
                            self.active_macros.append(self.allocator, player) catch |err| {
                                std.log.warn("macro queue failed: {}", .{err});
                            };
                        }
                    } else if (!pressed and prev_pressed) {
                        for (self.active_macros.items) |*p| {
                            if (p.trigger_src_idx == @as(u6, @intCast(i)) and p.waiting_for_release)
                                p.notifyTriggerReleased();
                        }
                    }
                },
                .gamepad_button => {
                    // Level-triggered: OR bit each frame while held;
                    // `injected_buttons` is reset at frame start so release is implicit.
                    if (pressed) {
                        remap_mod.applyTarget(target, .press, &aux, &self.injected_buttons, null, null);
                        if (remap_mod.axisFloorOf(target)) |f| {
                            if (f.lt > inject_axes.lt) inject_axes.lt = f.lt;
                            if (f.rt > inject_axes.rt) inject_axes.rt = f.rt;
                        }
                    }
                },
                .key, .mouse_button => {
                    if (pressed and !prev_pressed) {
                        remap_mod.applyTarget(target, .press, &aux, &self.injected_buttons, null, null);
                        self.aux_down_targets[i] = auxDownTarget(target);
                    }
                },
                .disabled => {},
                // Chord source button is suppressed via precomputeRemap; chord
                // events are emitted by the chord output pipeline, not here.
                .chord => {},
                .gesture => |node| {
                    if (pressed != prev_pressed) {
                        const src_idx: u6 = @intCast(i);
                        const trace_enabled = input_trace.enabled();
                        const press_started_ns = if (trace_enabled and !pressed) self.gesture_engine.pressStartedAt(src_idx) else null;
                        const out = self.gesture_engine.onButtonEdge(src_idx, node, pressed, now_ns);
                        if (trace_enabled) {
                            const arm_leg = if (out.arm) |a| @tagName(a.leg) else "none";
                            const arm_deadline_ns = if (out.arm) |a| a.deadline_ns else @as(i128, 0);
                            input_trace.logGestureEdge(
                                buttonNameFromIndex(@intCast(i)),
                                pressed,
                                now_ns,
                                if (press_started_ns) |start| @max(now_ns - start, 0) else 0,
                                out.emit_len,
                                arm_leg,
                                arm_deadline_ns,
                                out.cancel_hold,
                                out.cancel_double,
                            );
                        }
                        _ = self.applyGestureOutcome(src_idx, out, &aux, false, now_ns);
                    }
                },
            }
        }

        if (action.tap_event) |tap| {
            emitTapEvent(self, tap, action.tap_src_idx, &aux, now_ns);
        }

        var macro_axes: macro_player_mod.AxisInjection = .{};
        var i: usize = 0;
        while (i < self.active_macros.items.len) {
            // Re-assert macro-held gamepad bits each frame; injected_buttons is reset
            // above, but held_gamepad_buttons (set by past `down=`) must persist
            // across the delay window and outlive same-frame step advancement.
            self.injected_buttons |= self.active_macros.items[i].held_gamepad_buttons;
            // Refresh trigger-held flag so repeat-mode macros stop scheduling
            // restarts once the source button is released.
            const src_bit: u64 = @as(u64, 1) << self.active_macros.items[i].trigger_src_idx;
            self.active_macros.items[i].setTriggerHeld((self.state.buttons & src_bit) != 0);
            const player_token = self.active_macros.items[i].timer_token;
            var step_tap: u64 = 0;
            const done = self.active_macros.items[i].step(
                &aux,
                &self.timer_queue,
                &self.injected_buttons,
                &step_tap,
                &macro_axes,
                now_ns,
            ) catch |err| blk: {
                std.log.warn("macro step failed: {}", .{err});
                break :blk false;
            };
            if (done) {
                self.macro_gamepad_tap_release_tokens.detachOwner(player_token);
                _ = self.active_macros.swapRemove(i);
                if (step_tap != 0) {
                    // MacroPlayer.step() already ORed step_tap into injected_buttons
                    // for one-frame edge-origin fallback if timer arming fails.
                    _ = emitDelayedMacroGamepadTap(self, null, step_tap, MACRO_GAMEPAD_TAP_RELEASE_DELAY_NS, now_ns);
                }
            } else {
                if (step_tap != 0) {
                    const hold_ns = macroTapHoldDurationNs(&self.active_macros.items[i], step_tap, now_ns);
                    _ = emitDelayedMacroGamepadTap(self, player_token, step_tap, hold_ns, now_ns);
                }
                i += 1;
            }
        }

        // Re-assert gamepad bits held by active gesture holds, layer holds, and
        // timer-owned gamepad taps (gesture, hold-layer, and macro). Running
        // after emitTapEvent and macro stepping guarantees newly armed taps and
        // their LT/RT analog floor appear on this frame and persist until expiry.
        const active_tap_mask = self.activeGamepadTapMask();
        self.injected_buttons |= self.gesture_held_gamepad;
        self.injected_buttons |= active_tap_mask;
        self.injected_buttons |= self.layer_held_gamepad;

        // Ensure every injected LT/RT bit (holds, timed taps, and OOM fallbacks)
        // drives the analog axis floor as well as the digital button bit.
        if (self.injected_buttons & buttonBit("LT") != 0) inject_axes.lt = 255;
        if (self.injected_buttons & buttonBit("RT") != 0) inject_axes.rt = 255;

        // assemble emit state
        var emit_state = self.state;
        emit_state.buttons = (self.state.buttons & ~self.suppressed_buttons) | self.injected_buttons;
        // macros and remaps driving LT/RT raise the analog axis floor; physical
        // input still wins when the user presses harder.
        if (macro_axes.lt > emit_state.lt) emit_state.lt = macro_axes.lt;
        if (macro_axes.rt > emit_state.rt) emit_state.rt = macro_axes.rt;
        if (inject_axes.lt > emit_state.lt) emit_state.lt = inject_axes.lt;
        if (inject_axes.rt > emit_state.rt) emit_state.rt = inject_axes.rt;
        emit_state.synthesizeDpadAxes();
        if (suppress_dpad_hat) {
            emit_state.dpad_x = 0;
            emit_state.dpad_y = 0;
        }

        applyGamepadStickDeadzones(&emit_state, &left_cfg, &right_cfg);

        // gyro joystick mode: override or blend stick axes, suppress originals
        if (suppress_right_stick_gyro) {
            if (gyro_joy_x) |jx| emit_state.rx = if (gyro_blend_stick)
                @as(i16, @intCast(std.math.clamp(@as(i32, emit_state.rx) + @as(i32, jx), -32767, 32767)))
            else
                jx;
            if (gyro_joy_y) |jy| emit_state.ry = if (gyro_blend_stick)
                @as(i16, @intCast(std.math.clamp(@as(i32, emit_state.ry) + @as(i32, jy), -32767, 32767)))
            else
                jy;
        }
        if (suppress_left_stick_gyro) {
            if (gyro_joy_x) |jx| emit_state.ax = if (gyro_blend_stick)
                @as(i16, @intCast(std.math.clamp(@as(i32, emit_state.ax) + @as(i32, jx), -32767, 32767)))
            else
                jx;
            if (gyro_joy_y) |jy| emit_state.ay = if (gyro_blend_stick)
                @as(i16, @intCast(std.math.clamp(@as(i32, emit_state.ay) + @as(i32, jy), -32767, 32767)))
            else
                jy;
        }

        // Cache only axes actually controlled by gyro joystick mode. Physical
        // input frames replace this snapshot atomically; timer frames can then
        // reuse it without advancing the stateful gyro processor.
        self.last_gyro_joystick_axes = .{
            .ax = if (suppress_left_stick_gyro and gyro_joy_x != null) emit_state.ax else null,
            .ay = if (suppress_left_stick_gyro and gyro_joy_y != null) emit_state.ay else null,
            .rx = if (suppress_right_stick_gyro and gyro_joy_x != null) emit_state.rx else null,
            .ry = if (suppress_right_stick_gyro and gyro_joy_y != null) emit_state.ry else null,
        };

        // suppress stick axes when mode != gamepad
        if (!suppress_left_stick_gyro and (left_cfg.suppress_gamepad or !std.mem.eql(u8, left_cfg.mode, "gamepad"))) {
            emit_state.ax = 0;
            emit_state.ay = 0;
        }
        if (!suppress_right_stick_gyro and (right_cfg.suppress_gamepad or !std.mem.eql(u8, right_cfg.mode, "gamepad"))) {
            emit_state.rx = 0;
            emit_state.ry = 0;
        }

        // Apply same masks to prev before diff.
        var masked_prev = self.prev;
        masked_prev.buttons = (self.prev.buttons & ~self.suppressed_buttons) | self.injected_buttons;
        masked_prev.synthesizeDpadAxes();
        if (suppress_dpad_hat) {
            masked_prev.dpad_x = 0;
            masked_prev.dpad_y = 0;
        }
        applyGamepadStickDeadzones(&masked_prev, &left_cfg, &right_cfg);

        self.prev = self.state;

        return .{
            .gamepad = emit_state,
            .prev = masked_prev,
            .aux = aux,
            .timer_request = timer_request,
            .chord_switch_request = chord_switch_request,
        };
    }

    // Layer-hold timerfd (slot 2) expiry only — macro timerfd (slot 4) is a separate fd.
    pub fn onLayerTimerExpired(self: *Mapper) AuxEventList {
        return self.onLayerTimerExpiredAt(0).aux;
    }

    pub fn onLayerTimerExpiredAt(self: *Mapper, now_ns: i128) LayerTimerEvents {
        var events = LayerTimerEvents{};
        const th_res = self.layer.onTimerExpired();
        if (th_res.sticky_toggled) {
            self.handleLayerActiveChanged(&events.aux, now_ns);
            events.gamepad = self.currentMappedGamepadFrame();
        } else if (th_res.layer_activated) {
            // Plain hold activation has no active_changed apply() chokepoint, so
            // perform the gesture/layer-hold cleanup here without touching the
            // macro queue; layer-timer expiry is not the macro timerfd.
            self.gyro_proc.reset();
            self.last_gyro_joy = .{};
            self.last_gyro_joystick_axes = .{};
            self.prev.dpad_x = 0;
            self.prev.dpad_y = 0;
            self.cancelGestureStateForLayerChange(&events.aux, now_ns);
            self.updateLayerHold(&events.aux);
            events.gamepad = self.currentMappedGamepadFrame();
        }
        return events;
    }

    pub fn activeLayer(self: *const Mapper) ?*const LayerConfig {
        return self.layer.getActive(self.config.layer orelse &.{});
    }

    fn handleLayerActiveChanged(self: *Mapper, aux: *AuxEventList, now_ns: i128) void {
        self.layer_gen +%= 1;
        self.gyro_proc.reset();
        self.last_gyro_joy = .{};
        self.last_gyro_joystick_axes = .{};
        self.stick_left.reset();
        self.stick_right.reset();
        // Reset dpad prev so edge detection fires on the next frame.
        self.prev.dpad_x = 0;
        self.prev.dpad_y = 0;
        // On deactivation (no layer active after the change): macros that reached
        // pause_for_release get one drain pass to execute their up= cleanup steps.
        // On activation or layer switch: cancel everything as before.
        const configs = self.config.layer orelse &.{};
        const is_deactivation = self.layer.getActive(configs) == null;
        if (is_deactivation) {
            while (self.active_macros.items.len > 0) {
                const p = &self.active_macros.items[0];
                const player_token = p.timer_token;
                if (p.waiting_for_release) {
                    p.notifyTriggerReleased();
                    var post_tap: u64 = 0;
                    var dummy_axes = macro_player_mod.AxisInjection{};
                    const done = p.step(aux, &self.timer_queue, &self.injected_buttons, &post_tap, &dummy_axes, now_ns) catch false;
                    if (done) {
                        self.macro_gamepad_tap_release_tokens.detachOwner(player_token);
                        _ = self.active_macros.swapRemove(0);
                        if (post_tap != 0) {
                            _ = emitDelayedMacroGamepadTap(self, null, post_tap, MACRO_GAMEPAD_TAP_RELEASE_DELAY_NS, now_ns);
                        }
                        continue;
                    }
                    // step() didn't finish (delay after pause_for_release, etc.) — cancel.
                    self.timer_queue.cancel(player_token, now_ns);
                    p.emitPendingReleases(aux, &self.injected_buttons);
                    self.macro_gamepad_tap_release_tokens.cancelOwner(player_token, &self.timer_queue, now_ns);
                    _ = self.active_macros.swapRemove(0);
                } else {
                    self.timer_queue.cancel(player_token, now_ns);
                    p.emitPendingReleases(aux, &self.injected_buttons);
                    self.macro_gamepad_tap_release_tokens.cancelOwner(player_token, &self.timer_queue, now_ns);
                    _ = self.active_macros.swapRemove(0);
                }
            }
        } else {
            for (self.active_macros.items) |*p| {
                self.timer_queue.cancel(p.timer_token, now_ns);
                p.emitPendingReleases(aux, &self.injected_buttons);
                self.macro_gamepad_tap_release_tokens.cancelOwner(p.timer_token, &self.timer_queue, now_ns);
            }
            self.active_macros.clearRetainingCapacity();
        }
        releasePendingAuxTapReleases(self, aux, now_ns);
        self.cancelGestureStateForLayerChange(aux, now_ns);
        self.updateLayerHold(aux);
    }

    fn cancelGestureStateForLayerChange(self: *Mapper, aux: *AuxEventList, now_ns: i128) void {
        // Cancel in-flight gestures and release any key/mouse hold whose release
        // edge would otherwise be lost when the layer changes source routing.
        for (self.gesture_tokens.entries) |maybe| {
            if (maybe) |e| self.timer_queue.cancel(e.token, now_ns);
        }
        self.gesture_tokens.clear();
        self.gesture_engine.reset();
        self.gesture_held_gamepad = 0;
        for (&self.gesture_aux_down_targets) |*target| {
            if (target.*) |down| {
                emitAuxDownRelease(down, aux);
                target.* = null;
            }
        }
    }

    // Single chokepoint for the layer `hold` passthrough output. Releases the
    // previously-held key/mouse output, then re-asserts the now-active layer's
    // hold target. Gamepad hold bits live in layer_held_gamepad (re-asserted
    // every frame); key/mouse holds emit explicit press/release edges here.
    fn updateLayerHold(self: *Mapper, aux: *AuxEventList) void {
        const configs = self.config.layer orelse &.{};
        const next_target: ?RemapTargetResolved = blk: {
            const idx = self.layer.getActiveIndex(configs) orelse break :blk null;
            break :blk self.resolved_layer_holds[idx];
        };
        const next_aux = if (next_target) |target| auxDownTarget(target) else null;

        if (self.layer_hold_aux_down) |down| {
            if (next_aux) |wanted| {
                if (auxDownTargetEql(down, wanted)) {
                    // Same held aux across the switch — leave it pressed, no flicker.
                    self.layer_held_gamepad = 0;
                    return;
                }
            }
            emitAuxDownRelease(down, aux);
            self.layer_hold_aux_down = null;
        }
        self.layer_held_gamepad = 0;

        const target = next_target orelse return;
        switch (target) {
            .gamepad_button => |dst| {
                self.layer_held_gamepad = @as(u64, 1) << @as(u6, @intCast(@intFromEnum(dst)));
            },
            .key, .mouse_button => {
                remap_mod.applyTarget(target, .press, aux, &self.injected_buttons, null, null);
                self.layer_hold_aux_down = auxDownTarget(target);
            },
            else => {},
        }
    }

    fn activeGamepadTapMask(self: *const Mapper) u64 {
        return self.source_gamepad_tap_release_tokens.activeMask() |
            self.macro_gamepad_tap_release_tokens.activeMask();
    }

    fn currentMappedGamepadFrame(self: *Mapper) GamepadState {
        const configs = self.config.layer orelse &.{};
        var suppressed: u64 = 0;
        const active_tap_mask = self.activeGamepadTapMask();
        var injected: u64 = self.gesture_held_gamepad | self.layer_held_gamepad | active_tap_mask;
        var per_src_inject: [BUTTON_COUNT]?RemapTargetResolved = [_]?RemapTargetResolved{null} ** BUTTON_COUNT;
        var inject_axes: remap_mod.AxisFloor = .{};

        // Mirror apply(): hold masks, active timed taps, and macro holds driving
        // LT/RT raise the analog axis floor so timer-emitted frames match regular frames.
        const held_gamepad = self.gesture_held_gamepad | self.layer_held_gamepad | active_tap_mask;
        if (held_gamepad & buttonBit("LT") != 0) inject_axes.lt = 255;
        if (held_gamepad & buttonBit("RT") != 0) inject_axes.rt = 255;

        for (self.active_macros.items) |player| {
            injected |= player.held_gamepad_buttons;
            if (player.held_axis_lt > inject_axes.lt) inject_axes.lt = player.held_axis_lt;
            if (player.held_axis_rt > inject_axes.rt) inject_axes.rt = player.held_axis_rt;
        }

        for (configs) |*cfg| {
            const trigger_id = std.meta.stringToEnum(ButtonId, cfg.trigger) orelse continue;
            suppressed |= @as(u64, 1) << @as(u6, @intCast(@intFromEnum(trigger_id)));
        }
        suppressed |= self.currentChordSwitchSuppressMask();

        suppressed |= self.resolved_base.suppress;
        for (self.resolved_base.inject, 0..) |t, i| {
            if (t) |target| per_src_inject[i] = target;
        }
        if (self.layer.getActiveIndex(configs)) |idx| {
            const lr = &self.resolved_layers[idx];
            suppressed |= lr.suppress;
            for (lr.inject, 0..) |t, i| {
                if (t) |target| per_src_inject[i] = target;
            }
        }

        for (0..BUTTON_COUNT) |i| {
            const src_mask: u64 = @as(u64, 1) << @as(u6, @intCast(i));
            if ((self.state.buttons & src_mask) == 0) continue;
            const target = per_src_inject[i] orelse continue;
            switch (target) {
                .gamepad_button => |dst| {
                    injected |= @as(u64, 1) << @as(u6, @intCast(@intFromEnum(dst)));
                    if (remap_mod.axisFloorOf(target)) |f| {
                        if (f.lt > inject_axes.lt) inject_axes.lt = f.lt;
                        if (f.rt > inject_axes.rt) inject_axes.rt = f.rt;
                    }
                },
                else => {},
            }
        }

        const dpad_cfg = self.effectiveDpadConfig();
        var suppress_dpad_hat = false;
        if (std.mem.eql(u8, dpad_cfg.mode, "arrows") and (dpad_cfg.suppress_gamepad orelse false)) {
            suppressed |= (@as(u64, 1) << @as(u6, @intCast(@intFromEnum(ButtonId.DPadUp)))) |
                (@as(u64, 1) << @as(u6, @intCast(@intFromEnum(ButtonId.DPadDown)))) |
                (@as(u64, 1) << @as(u6, @intCast(@intFromEnum(ButtonId.DPadLeft)))) |
                (@as(u64, 1) << @as(u6, @intCast(@intFromEnum(ButtonId.DPadRight))));
            suppress_dpad_hat = true;
        }

        var emit_state = self.state;
        emit_state.buttons = (self.state.buttons & ~suppressed) | injected;
        if (inject_axes.lt > emit_state.lt) emit_state.lt = inject_axes.lt;
        if (inject_axes.rt > emit_state.rt) emit_state.rt = inject_axes.rt;
        emit_state.synthesizeDpadAxes();
        if (suppress_dpad_hat) {
            emit_state.dpad_x = 0;
            emit_state.dpad_y = 0;
        }

        const left_cfg = self.effectiveStickConfig(.left);
        const right_cfg = self.effectiveStickConfig(.right);
        applyGamepadStickDeadzones(&emit_state, &left_cfg, &right_cfg);
        if (left_cfg.suppress_gamepad or !std.mem.eql(u8, left_cfg.mode, "gamepad")) {
            emit_state.ax = 0;
            emit_state.ay = 0;
        }
        if (right_cfg.suppress_gamepad or !std.mem.eql(u8, right_cfg.mode, "gamepad")) {
            emit_state.rx = 0;
            emit_state.ry = 0;
        }
        if (self.last_gyro_joystick_axes.ax) |v| emit_state.ax = v;
        if (self.last_gyro_joystick_axes.ay) |v| emit_state.ay = v;
        if (self.last_gyro_joystick_axes.rx) |v| emit_state.rx = v;
        if (self.last_gyro_joystick_axes.ry) |v| emit_state.ry = v;
        return emit_state;
    }

    fn currentChordSwitchSuppressMask(self: *const Mapper) u64 {
        const cd = self.chord_detector orelse return 0;
        if (cd.cfg.selector_count == 0 or cd.cfg.modifier_mask == 0) return 0;
        if ((self.state.buttons & cd.cfg.modifier_mask) != cd.cfg.modifier_mask) return 0;

        var suppress: u64 = 0;
        var i: u8 = 0;
        while (i < cd.cfg.selector_count) : (i += 1) {
            suppress |= cd.cfg.selectors[i];
        }
        return suppress;
    }

    // Translate one gesture-engine Outcome into output. Returns whether it
    // changed gamepad state so timer-origin outcomes can emit a frame without
    // waiting for another physical input report.
    fn applyGestureOutcome(
        self: *Mapper,
        src_idx: u6,
        out: gesture_mod.Outcome,
        aux: *AuxEventList,
        from_timer: bool,
        now_ns: i128,
    ) bool {
        var gamepad_changed = false;
        if (out.cancel_hold or out.cancel_double) {
            // Tokens are matched by value at expiry; cancel both the queue
            // entry and the routing record so a stale expiry is inert.
            var ti: usize = 0;
            while (ti < self.gesture_tokens.entries.len) : (ti += 1) {
                const e = self.gesture_tokens.entries[ti] orelse continue;
                if (e.src_idx != src_idx) continue;
                if ((out.cancel_hold and e.leg == .hold) or
                    (out.cancel_double and e.leg == .double))
                {
                    self.timer_queue.cancel(e.token, now_ns);
                    self.gesture_tokens.entries[ti] = null;
                }
            }
        }
        for (out.slice()) |em| {
            if (input_trace.enabled()) {
                var target_buf: [64]u8 = undefined;
                input_trace.logGestureEmit(
                    buttonNameFromIndex(src_idx),
                    @tagName(em.action),
                    gestureTargetTraceLabel(em.target, &target_buf),
                    from_timer,
                    now_ns,
                );
            }
            switch (em.target) {
                .gamepad_button => |dst| {
                    const mask = @as(u64, 1) << @as(u6, @intCast(@intFromEnum(dst)));
                    switch (em.action) {
                        .press => {
                            self.injected_buttons |= mask;
                            self.gesture_held_gamepad |= mask;
                            gamepad_changed = true;
                        },
                        .release => {
                            self.injected_buttons &= ~mask;
                            self.gesture_held_gamepad &= ~mask;
                            gamepad_changed = true;
                        },
                        .tap => {
                            if (emitDelayedSourceGamepadTap(self, src_idx, mask, now_ns)) {
                                gamepad_changed = true;
                            } else if (!from_timer) {
                                // Preserve one-frame fallback for edge-origin taps
                                // if the release timer cannot be armed. Timer-origin
                                // taps cannot safely use that fallback because no
                                // later report is guaranteed to emit their release.
                                self.injected_buttons |= mask;
                                gamepad_changed = true;
                            }
                        },
                    }
                },
                else => {
                    const act: remap_mod.TargetAction = switch (em.action) {
                        .press => .press,
                        .release => .release,
                        .tap => .tap,
                    };
                    if (auxDownTarget(em.target)) |down| {
                        switch (em.action) {
                            .press => self.gesture_aux_down_targets[src_idx] = down,
                            .release => self.gesture_aux_down_targets[src_idx] = null,
                            .tap => {},
                        }
                    }
                    if (em.action == .tap and emitDelayedAuxTap(self, em.target, aux, now_ns)) continue;
                    remap_mod.applyTarget(em.target, act, aux, &self.injected_buttons, null, null);
                },
            }
        }
        if (out.arm) |a| {
            const token = self.next_token;
            self.next_token +%= 1;
            self.timer_queue.arm(a.deadline_ns, token, now_ns) catch return gamepad_changed;
            self.gesture_tokens.put(token, src_idx, a.leg);
            self.gesture_engine.setArmToken(src_idx, a.leg, token);
        }
        return gamepad_changed;
    }

    // Macro timerfd (slot 4) expiry only — must NOT call onLayerTimerExpired().
    pub fn onMacroTimerExpired(self: *Mapper, now_ns: i128) AuxEventList {
        return self.onMacroTimerExpiredEvents(now_ns).aux;
    }

    pub fn onMacroTimerExpiredEvents(self: *Mapper, now_ns: i128) MacroTimerEvents {
        var events = MacroTimerEvents{};
        var gamepad_changed = false;
        // Passed to step() for signature compatibility; currentMappedGamepadFrame()
        // computes LT/RT analog floors directly from activeGamepadTapMask() and
        // each active player's held_axis_*.
        var macro_axes: macro_player_mod.AxisInjection = .{};
        var buf: [32]timer_queue_mod.Deadline = undefined;
        const expired = self.timer_queue.drainExpired(now_ns, &buf);
        for (expired) |d| {
            if (self.aux_tap_release_tokens.take(d.token)) |target| {
                emitAuxDownRelease(target, &events.aux);
                continue;
            }
            if (self.source_gamepad_tap_release_tokens.take(d.token) != null) {
                gamepad_changed = true;
                continue;
            }
            if (self.macro_gamepad_tap_release_tokens.take(d.token) != null) {
                gamepad_changed = true;
                continue;
            }
            if (self.gesture_tokens.take(d.token)) |ge| {
                const src_bit = @as(u64, 1) << ge.src_idx;
                const held = (self.state.buttons & src_bit) != 0;
                const out = self.gesture_engine.onTimerExpired(ge.src_idx, ge.leg, held, now_ns);
                input_trace.logGestureTimer(
                    buttonNameFromIndex(ge.src_idx),
                    @tagName(ge.leg),
                    held,
                    out.emit_len,
                    now_ns,
                );
                if (self.applyGestureOutcome(ge.src_idx, out, &events.aux, true, now_ns)) {
                    gamepad_changed = true;
                }
                continue;
            }
            var idx: usize = 0;
            while (idx < self.active_macros.items.len) {
                if (self.active_macros.items[idx].timer_token == d.token) {
                    const player_token = self.active_macros.items[idx].timer_token;
                    const prev_held = self.active_macros.items[idx].held_gamepad_buttons;
                    const prev_lt = self.active_macros.items[idx].held_axis_lt;
                    const prev_rt = self.active_macros.items[idx].held_axis_rt;
                    var step_tap: u64 = 0;
                    const done = self.active_macros.items[idx].step(
                        &events.aux,
                        &self.timer_queue,
                        &self.injected_buttons,
                        &step_tap,
                        &macro_axes,
                        now_ns,
                    ) catch |err| blk: {
                        std.log.warn("macro step failed: {}", .{err});
                        break :blk false;
                    };
                    if (done) {
                        self.macro_gamepad_tap_release_tokens.detachOwner(player_token);
                        _ = self.active_macros.swapRemove(idx);
                        if (step_tap != 0) {
                            if (emitDelayedMacroGamepadTap(self, null, step_tap, MACRO_GAMEPAD_TAP_RELEASE_DELAY_NS, now_ns)) {
                                gamepad_changed = true;
                            }
                        }
                        if (prev_held != 0 or prev_lt != 0 or prev_rt != 0) {
                            gamepad_changed = true;
                        }
                    } else {
                        if (step_tap != 0) {
                            const hold_ns = macroTapHoldDurationNs(&self.active_macros.items[idx], step_tap, now_ns);
                            if (emitDelayedMacroGamepadTap(self, player_token, step_tap, hold_ns, now_ns)) {
                                gamepad_changed = true;
                            }
                        }
                        const p = &self.active_macros.items[idx];
                        if (p.held_gamepad_buttons != prev_held or
                            p.held_axis_lt != prev_lt or
                            p.held_axis_rt != prev_rt)
                        {
                            gamepad_changed = true;
                        }
                        idx += 1;
                    }
                    break;
                }
                idx += 1;
            }
        }
        if (gamepad_changed) {
            events.gamepad = self.currentMappedGamepadFrame();
        }
        return events;
    }

    fn findMacro(self: *const Mapper, name: []const u8) ?*const mapping.Macro {
        const macros = self.config.macro orelse return null;
        for (macros) |*m| {
            if (std.mem.eql(u8, m.name, name)) return m;
        }
        return null;
    }

    fn effectiveGyroConfig(self: *const Mapper) gyro.GyroConfig {
        const configs = self.config.layer orelse &.{};
        if (self.layer.getActive(configs)) |active| {
            if (active.gyro) |g| return resolveGyroConfig2(&g);
        }
        return resolveGyroConfig(self.config);
    }

    fn effectiveDpadConfig(self: *const Mapper) mapping.DpadConfig {
        const configs = self.config.layer orelse &.{};
        if (self.layer.getActive(configs)) |active| {
            if (active.dpad) |d| return d;
        }
        return self.config.dpad orelse mapping.DpadConfig{};
    }

    const StickSide = enum { left, right };

    fn effectiveStickConfig(self: *const Mapper, side: StickSide) stick.StickConfig {
        const configs = self.config.layer orelse &.{};
        if (self.layer.getActive(configs)) |active| {
            const layer_sc = switch (side) {
                .left => active.stick_left,
                .right => active.stick_right,
            };
            if (layer_sc) |sc| return resolveStickConfig(&sc);
        }
        const base_pair = self.config.stick orelse return stick.StickConfig{};
        const base_sc = switch (side) {
            .left => base_pair.left,
            .right => base_pair.right,
        };
        return if (base_sc) |sc| resolveStickConfig(&sc) else stick.StickConfig{};
    }
};

fn resolveGyroConfig(config: *const MappingConfig) gyro.GyroConfig {
    const mc = config.gyro orelse return .{};
    return resolveGyroConfig2(&mc);
}

fn resolveGyroConfig2(mc: *const mapping.GyroConfig) gyro.GyroConfig {
    const response = resolveGyroResponse(mc.response);
    return .{
        .mode = mc.mode,
        .response = response,
        .axis_x = resolveGyroAxis(mc.axis_x, if (response == .tilt) .roll else .yaw),
        .axis_y = resolveGyroAxis(mc.axis_y, .pitch),
        .degrees_full = if (mc.degrees_full) |v| @floatCast(v) else 35.0,
        .sensitivity_x = if (mc.sensitivity_x) |v| @floatCast(v) else if (mc.sensitivity) |v| @floatCast(v) else 1.5,
        .sensitivity_y = if (mc.sensitivity_y) |v| @floatCast(v) else if (mc.sensitivity) |v| @floatCast(v) else 1.5,
        .deadzone = if (mc.deadzone) |v| @intCast(v) else 0,
        .smoothing = if (mc.smoothing) |v| @floatCast(v) else 0.3,
        .curve = if (mc.curve) |v| @floatCast(v) else 1.0,
        .max_val = if (mc.max_val) |v| @floatCast(v) else 32767.0,
        .invert_x = mc.invert_x orelse false,
        .invert_y = mc.invert_y orelse false,
        .target = if (mc.target) |t| (if (std.mem.eql(u8, t, "left_stick")) .left_stick else .right_stick) else .right_stick,
        .blend_stick = mc.blend_stick orelse false,
        .minimum_output = if (mc.minimum_output) |v| @as(f32, @floatCast(std.math.clamp(v, 0.0, 1.0))) else 0.0,
    };
}

fn resolveGyroResponse(response: ?[]const u8) gyro.GyroResponse {
    const r = response orelse return .rate;
    if (std.mem.eql(u8, r, "tilt")) return .tilt;
    return .rate;
}

fn resolveGyroAxis(axis: ?[]const u8, default: gyro.GyroAxis) gyro.GyroAxis {
    const a = axis orelse return default;
    if (std.mem.eql(u8, a, "none")) return .none;
    if (std.mem.eql(u8, a, "pitch")) return .pitch;
    if (std.mem.eql(u8, a, "roll")) return .roll;
    if (std.mem.eql(u8, a, "yaw")) return .yaw;
    return default;
}

fn resolveStickConfig(mc: *const mapping.StickConfig) stick.StickConfig {
    const mode = mc.mode;
    return .{
        .mode = mode,
        .deadzone = if (mc.deadzone) |v| @intCast(v) else if (std.mem.eql(u8, mode, "gamepad")) 0 else 128,
        .sensitivity = if (mc.sensitivity) |v| @floatCast(v) else 1.0,
        .suppress_gamepad = mc.suppress_gamepad orelse false,
    };
}

fn buttonNameFromIndex(idx: u6) []const u8 {
    const button: ButtonId = @enumFromInt(idx);
    return @tagName(button);
}

fn gestureTargetTraceLabel(target: RemapTargetResolved, buf: *[64]u8) []const u8 {
    return switch (target) {
        .gamepad_button => |button| std.fmt.bufPrint(buf, "gamepad:{s}", .{@tagName(button)}) catch "gamepad:?",
        .key => |code| std.fmt.bufPrint(buf, "key:{d}", .{code}) catch "key:?",
        .mouse_button => |code| std.fmt.bufPrint(buf, "mouse:{d}", .{code}) catch "mouse:?",
        .disabled => "disabled",
        .macro => |name| std.fmt.bufPrint(buf, "macro:{s}", .{name}) catch "macro:?",
        .chord => "chord",
        .gesture => "gesture",
    };
}

fn applyGamepadStickDeadzones(gs: *GamepadState, left_cfg: *const stick.StickConfig, right_cfg: *const stick.StickConfig) void {
    if (std.mem.eql(u8, left_cfg.mode, "gamepad")) {
        gs.ax = stick.applyAxisDeadzone(gs.ax, left_cfg.deadzone);
        gs.ay = stick.applyAxisDeadzone(gs.ay, left_cfg.deadzone);
    }
    if (std.mem.eql(u8, right_cfg.mode, "gamepad")) {
        gs.rx = stick.applyAxisDeadzone(gs.rx, right_cfg.deadzone);
        gs.ry = stick.applyAxisDeadzone(gs.ry, right_cfg.deadzone);
    }
}

fn freeResolvedRemap(allocator: std.mem.Allocator, r: ResolvedRemap) void {
    for (r.inject) |maybe_target| {
        const t = maybe_target orelse continue;
        switch (t) {
            .chord => |codes| allocator.free(codes),
            .gesture => |node| allocator.destroy(node),
            else => {},
        }
    }
}

fn auxDownTarget(target: RemapTargetResolved) ?AuxDownTarget {
    return switch (target) {
        .key => |code| .{ .key = code },
        .mouse_button => |code| .{ .mouse_button = code },
        else => null,
    };
}

fn auxDownTargetEql(a: AuxDownTarget, b: AuxDownTarget) bool {
    return switch (a) {
        .key => |a_code| switch (b) {
            .key => |b_code| a_code == b_code,
            else => false,
        },
        .mouse_button => |a_code| switch (b) {
            .mouse_button => |b_code| a_code == b_code,
            else => false,
        },
    };
}

fn emitAuxDownPress(target: AuxDownTarget, aux: *AuxEventList) bool {
    switch (target) {
        .key => |code| aux.append(.{ .key = .{ .code = code, .pressed = true } }) catch return false,
        .mouse_button => |code| aux.append(.{ .mouse_button = .{ .code = code, .pressed = true } }) catch return false,
    }
    return true;
}

fn emitAuxDownRelease(target: AuxDownTarget, aux: *AuxEventList) void {
    switch (target) {
        .key => |code| aux.append(.{ .key = .{ .code = code, .pressed = false } }) catch {},
        .mouse_button => |code| aux.append(.{ .mouse_button = .{ .code = code, .pressed = false } }) catch {},
    }
}

fn releasePendingAuxTapReleases(self: *Mapper, aux: *AuxEventList, now_ns: ?i128) void {
    for (&self.aux_tap_release_tokens.entries) |*entry| {
        if (entry.*) |e| {
            if (now_ns) |now| self.timer_queue.cancel(e.token, now);
            emitAuxDownRelease(e.target, aux);
            entry.* = null;
        }
    }
}

fn emitDelayedAuxTap(self: *Mapper, target: RemapTargetResolved, aux: *AuxEventList, now_ns: i128) bool {
    const down = auxDownTarget(target) orelse return false;
    if (self.aux_tap_release_tokens.takeTarget(down)) |prior| {
        self.timer_queue.cancel(prior.token, now_ns);
        emitAuxDownRelease(prior.target, aux);
    }

    const token = self.next_token;
    self.next_token +%= 1;
    if (!self.aux_tap_release_tokens.put(token, down)) {
        remap_mod.applyTarget(target, .tap, aux, &self.injected_buttons, null, null);
        return true;
    }
    if (!emitAuxDownPress(down, aux)) {
        _ = self.aux_tap_release_tokens.take(token);
        return true;
    }
    self.timer_queue.arm(now_ns + AUX_TAP_RELEASE_DELAY_NS, token, now_ns) catch |err| {
        _ = self.aux_tap_release_tokens.take(token);
        std.log.warn("aux tap release timer arm failed: {}", .{err});
        emitAuxDownRelease(down, aux);
    };
    return true;
}

fn emitDelayedSourceGamepadTap(self: *Mapper, src_idx: u6, mask: u64, now_ns: i128) bool {
    const token = self.next_token;
    self.next_token +%= 1;
    self.timer_queue.arm(now_ns + GAMEPAD_TAP_RELEASE_DELAY_NS, token, now_ns) catch |err| {
        std.log.warn("gamepad tap release timer arm failed: {}", .{err});
        return false;
    };
    if (self.source_gamepad_tap_release_tokens.replaceSource(src_idx, .{
        .token = token,
        .mask = mask,
    })) |prior| self.timer_queue.cancel(prior.token, now_ns);
    return true;
}

fn macroStepGamepadBit(name: []const u8) u64 {
    const target = resolveTarget(name) catch return 0;
    return switch (target) {
        .gamepad_button => |dst| @as(u64, 1) << @as(u6, @intCast(@intFromEnum(dst))),
        else => 0,
    };
}

/// Returns the millisecond gap until this still-active macro can re-assert any
/// bit in `tap_mask` (via `.tap` or `.down`) within the default 30 ms pulse
/// width, or null when no same-button overlap occurs within 30 ms.
fn nextSameButtonMacroGapMs(player: *const MacroPlayer, tap_mask: u64, now_ns: i128) ?u32 {
    if (player.waiting_for_release) return null;
    const max_ms: u32 = @intCast(@divTrunc(MACRO_GAMEPAD_TAP_RELEASE_DELAY_NS, std.time.ns_per_ms));
    var accum_ms: u32 = 0;
    var scan_from_start = false;

    if (player.awaiting_restart_at_ns) |deadline| {
        if (deadline > now_ns) {
            accum_ms = @intCast(@min(@divTrunc(deadline - now_ns, std.time.ns_per_ms), max_ms + 1));
        }
        if (accum_ms > max_ms) return null;
        scan_from_start = true;
    } else if (player.next_step_eligible_at_ns > now_ns) {
        accum_ms = @intCast(@min(@divTrunc(player.next_step_eligible_at_ns - now_ns, std.time.ns_per_ms), max_ms + 1));
        if (accum_ms > max_ms) return null;
    }

    const start_idx: usize = if (scan_from_start) 0 else player.step_index;
    for (player.macro.steps[start_idx..]) |s| {
        switch (s) {
            .delay => |ms| {
                accum_ms = accum_ms +| ms;
                if (accum_ms > max_ms) return null;
            },
            .pause_for_release => return null,
            .tap => |name| if ((macroStepGamepadBit(name) & tap_mask) != 0) return accum_ms,
            .down => |name| if ((macroStepGamepadBit(name) & tap_mask) != 0) return accum_ms,
            else => {},
        }
    }

    if (scan_from_start or !player.trigger_held) return null;
    if (player.macro.repeat_delay_ms) |rep_ms| {
        accum_ms = accum_ms +| rep_ms;
        if (accum_ms > max_ms) return null;
        for (player.macro.steps) |s| {
            switch (s) {
                .delay => |ms| {
                    accum_ms = accum_ms +| ms;
                    if (accum_ms > max_ms) return null;
                },
                .pause_for_release => return null,
                .tap => |name| if ((macroStepGamepadBit(name) & tap_mask) != 0) return accum_ms,
                .down => |name| if ((macroStepGamepadBit(name) & tap_mask) != 0) return accum_ms,
                else => {},
            }
        }
    }
    return null;
}

fn macroTapHoldDurationNs(player: *const MacroPlayer, tap_mask: u64, now_ns: i128) i128 {
    const gap_ms = nextSameButtonMacroGapMs(player, tap_mask, now_ns) orelse return MACRO_GAMEPAD_TAP_RELEASE_DELAY_NS;
    if (gap_ms == 0) return MACRO_GAMEPAD_TAP_RELEASE_DELAY_NS;
    // Half the gap (< gap_ms) ensures the release timer expires before the next
    // press of the same button, preserving distinct 1 -> 0 -> 1 transitions even
    // for delay / repeat_delay_ms <= 30 ms (including exact 30 ms boundaries).
    return @as(i128, gap_ms) * (std.time.ns_per_ms / 2);
}

fn emitDelayedMacroGamepadTap(
    self: *Mapper,
    owner_macro_token: ?u32,
    mask: u64,
    hold_ns: i128,
    now_ns: i128,
) bool {
    if (!self.macro_gamepad_tap_release_tokens.canPutOrReplaceSame(owner_macro_token, mask)) {
        std.log.warn("macro gamepad tap release table full", .{});
        return false;
    }
    const token = self.next_token;
    self.next_token +%= 1;
    self.timer_queue.arm(now_ns + hold_ns, token, now_ns) catch |err| {
        std.log.warn("macro gamepad tap release timer arm failed: {}", .{err});
        return false;
    };
    switch (self.macro_gamepad_tap_release_tokens.putOrReplaceSame(.{
        .token = token,
        .mask = mask,
        .owner_macro_token = owner_macro_token,
    })) {
        .inserted => return true,
        .replaced => |prior_token| {
            self.timer_queue.cancel(prior_token, now_ns);
            return true;
        },
        .full => unreachable,
    }
}

fn emitTapEvent(self: *Mapper, target: RemapTargetResolved, src_idx: ?u6, aux: *AuxEventList, now_ns: i128) void {
    if (emitDelayedAuxTap(self, target, aux, now_ns)) return;

    switch (target) {
        .gamepad_button => |dst| {
            const mask = @as(u64, 1) << @as(u6, @intCast(@intFromEnum(dst)));
            if (src_idx) |idx| {
                if (emitDelayedSourceGamepadTap(self, idx, mask, now_ns)) return;
            }
            self.injected_buttons |= mask;
        },
        else => remap_mod.applyTarget(target, .tap, aux, &self.injected_buttons, null, null),
    }
}

fn precomputeRemap(allocator: std.mem.Allocator, remap_map: mapping.RemapMap) !ResolvedRemap {
    var result = ResolvedRemap{
        .inject = [_]?RemapTargetResolved{null} ** BUTTON_COUNT,
        .suppress = 0,
    };
    errdefer freeResolvedRemap(allocator, result);

    var it = remap_map.map.iterator();
    while (it.next()) |entry| {
        const src_id = std.meta.stringToEnum(ButtonId, entry.key_ptr.*) orelse {
            std.log.warn("unknown remap source: {s}", .{entry.key_ptr.*});
            continue;
        };
        const src_idx: u6 = @intCast(@intFromEnum(src_id));
        const target: RemapTargetResolved = switch (entry.value_ptr.*) {
            .string => |s| resolveTarget(s) catch {
                std.log.warn("unknown remap target: {s}", .{s});
                continue;
            },
            .chord_names => |names| remap_mod.resolveChordTarget(allocator, names) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.ChordTooShort, error.ChordTooLong, error.DuplicateChordKey, error.UnknownKeyCode => {
                    std.log.warn("chord remap on {s} rejected: {s}", .{ entry.key_ptr.*, @errorName(e) });
                    continue;
                },
            },
            .gesture => |spec| remap_mod.resolveGestureTarget(allocator, spec) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => {
                    std.log.warn("gesture remap on {s} rejected: {s}", .{ entry.key_ptr.*, @errorName(e) });
                    continue;
                },
            },
        };
        result.suppress |= @as(u64, 1) << src_idx;
        result.inject[@intCast(src_idx)] = target;
    }
    return result;
}

fn buttonBit(name: []const u8) u64 {
    const id = std.meta.stringToEnum(ButtonId, name) orelse return 0;
    return @as(u64, 1) << @as(u6, @intCast(@intFromEnum(id)));
}

fn resolveLayerHold(raw: []const u8) !RemapTargetResolved {
    if (std.mem.startsWith(u8, raw, "macro:")) return error.LayerHoldCannotBeMacro;
    return resolveTarget(raw);
}

fn deltaHasGyro(delta: GamepadStateDelta) bool {
    return delta.gyro_x != null or delta.gyro_y != null or delta.gyro_z != null;
}

fn deltaHasAccel(delta: GamepadStateDelta) bool {
    return delta.accel_x != null or delta.accel_y != null or delta.accel_z != null;
}

fn checkGyroActivate(activate: ?[]const u8, buttons: u64) bool {
    const spec = activate orelse return true;
    if (std.mem.eql(u8, spec, "always")) return true;
    if (std.mem.startsWith(u8, spec, "hold_")) {
        const btn_name = spec["hold_".len..];
        return buttons & buttonBit(btn_name) != 0;
    }
    return buttons & buttonBit(spec) != 0;
}

// --- tests ---

const testing = std.testing;

fn makeMapping(toml_str: []const u8, allocator: std.mem.Allocator) !mapping.ParseResult {
    return mapping.parseString(allocator, toml_str);
}

fn makeMapper(cfg: *const MappingConfig, allocator: std.mem.Allocator) !Mapper {
    // Use -1 as a dummy fd for tests (timer operations are no-ops on invalid fd)
    return Mapper.init(cfg, std.posix.STDIN_FILENO, allocator);
}

test "mapper: seedInputState derives dpad axes so a held dpad raises no arrow edge" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[dpad]
        \\mode = "arrows"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // Takeover: the previous instance hands over raw buttons only.
    m.seedInputState(.{ .buttons = buttonBit("DPadUp") });
    const ev = try m.apply(.{ .buttons = buttonBit("DPadUp") }, 16, 0);

    for (ev.aux.slice()) |e| switch (e) {
        .key => return error.UnexpectedKeyEvent,
        else => {},
    };
}

test "mapper: resetRuntimeState clears transient layer timer and input state" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold_toggle"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    try m.layer.toggled.put("aim", {});
    _ = m.layer.onTriggerPressWithMode("aim", 200, 1_000, .hold_toggle);
    m.state.buttons = buttonBit("A");
    m.prev.buttons = buttonBit("A");
    m.seeded_buttons = buttonBit("A");
    _ = m.source_gamepad_tap_release_tokens.replaceSource(0, .{ .token = 50, .mask = buttonBit("B") });
    _ = m.macro_gamepad_tap_release_tokens.putOrReplaceSame(.{ .token = 51, .mask = buttonBit("X"), .owner_macro_token = null });
    m.gesture_held_gamepad = buttonBit("RB");
    m.last_gyro_joystick_axes = .{ .rx = 1234, .ry = -2345 };
    m.aux_down_targets[@intFromEnum(ButtonId.A)] = .{ .key = 30 };
    try m.timer_queue.arm(2_000, 99, 1_000);

    m.resetRuntimeState();

    try testing.expect(m.layer.tap_hold == null);
    try testing.expectEqual(@as(usize, 0), m.layer.toggled.count());
    try testing.expect(std.meta.eql(GamepadState{}, m.state));
    try testing.expect(std.meta.eql(GamepadState{}, m.prev));
    try testing.expectEqual(@as(u64, 0), m.seeded_buttons);
    try testing.expectEqual(@as(u64, 0), m.source_gamepad_tap_release_tokens.activeMask());
    try testing.expectEqual(@as(u64, 0), m.macro_gamepad_tap_release_tokens.activeMask());
    try testing.expectEqual(@as(u64, 0), m.gesture_held_gamepad);
    try testing.expect(m.last_gyro_joystick_axes.rx == null);
    try testing.expect(m.last_gyro_joystick_axes.ry == null);
    try testing.expect(m.aux_down_targets[@intFromEnum(ButtonId.A)] == null);
    try testing.expectEqual(@as(usize, 0), m.timer_queue.heap.count());

    // releaseHeldAux also clears both timed gamepad tap tables.
    _ = m.source_gamepad_tap_release_tokens.replaceSource(0, .{ .token = 60, .mask = buttonBit("A") });
    _ = m.macro_gamepad_tap_release_tokens.putOrReplaceSame(.{ .token = 61, .mask = buttonBit("Y"), .owner_macro_token = null });
    _ = m.releaseHeldAux();
    try testing.expectEqual(@as(u64, 0), m.source_gamepad_tap_release_tokens.activeMask());
    try testing.expectEqual(@as(u64, 0), m.macro_gamepad_tap_release_tokens.activeMask());
}

test "mapper: no layer no remap: apply passes through unchanged" {
    const allocator = testing.allocator;
    const parsed = try makeMapping("", allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const events = try m.apply(.{ .buttons = @as(u64, 1) << a_idx }, 16, 0);
    try testing.expect((events.gamepad.buttons & (@as(u64, 1) << a_idx)) != 0);
    try testing.expectEqual(@as(usize, 0), events.aux.len);
}

test "mapper: base remap disabled: source button suppressed" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "disabled"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const events = try m.apply(.{ .buttons = @as(u64, 1) << a_idx }, 16, 0);
    try testing.expectEqual(@as(u64, 0), events.gamepad.buttons & (@as(u64, 1) << a_idx));
    try testing.expectEqual(@as(usize, 0), events.aux.len);
}

test "mapper: base remap key: source -> KEY_F13 aux event" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\M1 = "KEY_F13"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const m1_idx: u6 = @intCast(@intFromEnum(ButtonId.M1));
    const events = try m.apply(.{ .buttons = @as(u64, 1) << m1_idx }, 16, 0);

    try testing.expectEqual(@as(u64, 0), events.gamepad.buttons & (@as(u64, 1) << m1_idx));
    try testing.expectEqual(@as(usize, 1), events.aux.len);
    switch (events.aux.get(0)) {
        .key => |k| {
            try testing.expectEqual(@as(u16, 183), k.code); // KEY_F13
            try testing.expect(k.pressed);
        },
        else => return error.WrongEventType,
    }
}

test "mapper: gesture tap remap emits tap key through apply" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = { tap = "KEY_X", hold = "KEY_Y" }
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_mask = buttonBit("A");
    // Press: no emit yet (tap deferred until release decides leg).
    _ = try m.apply(.{ .buttons = a_mask }, 16, 0);
    // Release before hold deadline: tap fires.
    const ev = try m.apply(.{ .buttons = 0 }, 16, 10 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 1), ev.aux.len);
    switch (ev.aux.get(0)) {
        .key => |k| {
            try testing.expectEqual(@as(u16, 45), k.code); // KEY_X
            try testing.expect(k.pressed);
        },
        else => return error.WrongEventType,
    }
}

test "mapper: issue 492 stick-click tap remains observable until release timer" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\LS = { tap = "LS", hold = "KEY_Z" }
        \\RS = { tap = "RS", hold = "KEY_Z" }
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const ls_mask = buttonBit("LS");
    const stick_clicks = ls_mask | buttonBit("RS");
    const t0: i128 = std.time.ns_per_s;

    // The gesture consumes the physical press while it waits to distinguish tap/hold.
    const press = try m.apply(.{ .buttons = stick_clicks }, 16, t0);
    try testing.expectEqual(@as(u64, 0), press.gamepad.buttons & stick_clicks);

    // Releasing before hold_ms chooses the tap leg and emits the virtual stick-click presses.
    const tap = try m.apply(.{ .buttons = 0 }, 16, t0 + 10 * std.time.ns_per_ms);
    try testing.expectEqual(stick_clicks, tap.gamepad.buttons & stick_clicks);

    // A high-poll-rate controller reports again almost immediately. The virtual
    // press must remain visible for the dedicated gamepad tap lifetime; a
    // one-report pulse is too short for consumers to observe reliably.
    const early = try m.apply(.{ .buttons = 0 }, 1, t0 + 11 * std.time.ns_per_ms);
    try testing.expectEqual(stick_clicks, early.gamepad.buttons & stick_clicks);

    // Release comes from the timer itself; it must not depend on another physical
    // controller report after the stick click.
    const release = m.onMacroTimerExpiredEvents(t0 + 130 * std.time.ns_per_ms);
    try testing.expect(release.gamepad != null);
    try testing.expectEqual(@as(u64, 0), release.gamepad.?.buttons & stick_clicks);
}

test "mapper: gesture hold gamepad bit persists then clears on release" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = { tap = "X", hold = "RB", hold_ms = 100 }
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_mask = buttonBit("A");
    const rb_mask = buttonBit("RB");

    // Press arms the hold timer.
    _ = try m.apply(.{ .buttons = a_mask }, 16, 0);

    // Hold deadline fires while button is still held -> gamepad press is
    // returned immediately by the timer wakeup and remains asserted.
    const hold = m.onMacroTimerExpiredEvents(100 * std.time.ns_per_ms + 1);
    try testing.expect(hold.gamepad != null);
    try testing.expect((hold.gamepad.?.buttons & rb_mask) != 0);
    try testing.expect((m.gesture_held_gamepad & rb_mask) != 0);

    // Next frame re-asserts the held bit into output.
    const held_ev = try m.apply(.{ .buttons = a_mask }, 16, 110 * std.time.ns_per_ms);
    try testing.expect((held_ev.gamepad.buttons & rb_mask) != 0);

    // Release clears the held bit; output no longer carries RB.
    const rel_ev = try m.apply(.{ .buttons = 0 }, 16, 120 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u64, 0), m.gesture_held_gamepad & rb_mask);
    try testing.expectEqual(@as(u64, 0), rel_ev.gamepad.buttons & rb_mask);
}

test "mapper: releaseHeldAux releases old trigger-threshold aux down" {
    const allocator = testing.allocator;
    const old_parsed = try makeMapping(
        \\trigger_threshold = 128
        \\
        \\[remap]
        \\LT = "KEY_F13"
    , allocator);
    defer old_parsed.deinit();

    var old = try makeMapper(&old_parsed.value, allocator);
    defer old.deinit();
    const down = try old.apply(.{ .lt = 200 }, 16, 0);
    try testing.expectEqual(@as(usize, 1), down.aux.len);
    try testing.expect(down.aux.get(0).key.pressed);

    const release = old.releaseHeldAux();
    try testing.expectEqual(@as(usize, 1), release.len);
    try testing.expectEqual(@as(u16, 183), release.get(0).key.code);
    try testing.expect(!release.get(0).key.pressed);
}

test "mapper: gesture hold key released on layer activation (no stranded key)" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "fn"
        \\trigger = "Select"
        \\activation = "toggle"
        \\
        \\[remap]
        \\A = { tap = "KEY_X", hold = "KEY_Y", hold_ms = 300 }
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_mask = buttonBit("A");
    const sel_mask = buttonBit("Select");
    const a_idx = @intFromEnum(ButtonId.A);
    const key_y: u16 = 21; // KEY_Y

    // Fire the gesture hold leg while A is held: KEY_Y goes down and is recorded
    // as a held gesture target.
    _ = try m.apply(.{ .buttons = a_mask }, 16, 0);
    _ = m.onMacroTimerExpired(300 * std.time.ns_per_ms + 1);
    try testing.expect(m.gesture_aux_down_targets[a_idx] != null);

    // Toggle a layer on while A's hold key is still down: Select press then
    // release. Toggle activation fires on the release edge, so the second apply
    // is the frame that runs the layer transition — it must release the key the
    // gesture was holding, otherwise KEY_Y stays stranded down.
    _ = try m.apply(.{ .buttons = a_mask | sel_mask }, 16, 310 * std.time.ns_per_ms);
    const ev = try m.apply(.{ .buttons = a_mask }, 16, 320 * std.time.ns_per_ms);

    try testing.expect(m.gesture_aux_down_targets[a_idx] == null);
    var saw_release = false;
    for (ev.aux.slice()) |e| switch (e) {
        .key => |k| {
            if (k.code == key_y and !k.pressed) saw_release = true;
        },
        else => {},
    };
    try testing.expect(saw_release);
}

test "mapper: gesture hold key released on plain hold layer timer activation" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "fn"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold_timeout = 200
        \\
        \\[layer.remap]
        \\A = "disabled"
        \\
        \\[remap]
        \\A = { tap = "KEY_X", hold = "KEY_Y", hold_ms = 300 }
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_mask = buttonBit("A");
    const lb_mask = buttonBit("LB");
    const a_idx = @intFromEnum(ButtonId.A);
    const key_y: u16 = 21; // KEY_Y

    _ = try m.apply(.{ .buttons = a_mask }, 16, 0);
    _ = m.onMacroTimerExpired(300 * std.time.ns_per_ms + 1);
    try testing.expect(m.gesture_aux_down_targets[a_idx] != null);

    _ = try m.apply(.{ .buttons = a_mask | lb_mask }, 16, 310 * std.time.ns_per_ms);
    const timer = m.onLayerTimerExpiredAt(520 * std.time.ns_per_ms);

    try testing.expect(m.gesture_aux_down_targets[a_idx] == null);
    var saw_release = false;
    for (timer.aux.slice()) |e| switch (e) {
        .key => |k| {
            if (k.code == key_y and !k.pressed) saw_release = true;
        },
        else => {},
    };
    try testing.expect(saw_release);
}

test "mapper: base remap gamepad_button: A -> B" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "B"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const b_idx: u6 = @intCast(@intFromEnum(ButtonId.B));
    const events = try m.apply(.{ .buttons = @as(u64, 1) << a_idx }, 16, 0);

    try testing.expectEqual(@as(u64, 0), events.gamepad.buttons & (@as(u64, 1) << a_idx));
    try testing.expect((events.gamepad.buttons & (@as(u64, 1) << b_idx)) != 0);
    try testing.expectEqual(@as(usize, 0), events.aux.len);
}

test "mapper: layer remap overrides base: base A->B, layer A->C" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "B"
        \\
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.remap]
        \\A = "X"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // Activate hold layer by simulating PENDING → ACTIVE manually
    const configs = parsed.value.layer.?;
    _ = m.layer.onTriggerPress(configs[0].name, 200, 0);
    _ = m.layer.onTimerExpired();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const b_idx: u6 = @intCast(@intFromEnum(ButtonId.B));
    const x_idx: u6 = @intCast(@intFromEnum(ButtonId.X));

    const events = try m.apply(.{ .buttons = @as(u64, 1) << a_idx }, 16, 0);

    // A suppressed
    try testing.expectEqual(@as(u64, 0), events.gamepad.buttons & (@as(u64, 1) << a_idx));
    // B not injected (overridden by layer)
    try testing.expectEqual(@as(u64, 0), events.gamepad.buttons & (@as(u64, 1) << b_idx));
    // X injected (layer remap wins)
    try testing.expect((events.gamepad.buttons & (@as(u64, 1) << x_idx)) != 0);
}

test "mapper: suppress accumulates: base suppress A + layer suppress B" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "disabled"
        \\
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.remap]
        \\B = "disabled"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const configs = parsed.value.layer.?;
    _ = m.layer.onTriggerPress(configs[0].name, 200, 0);
    _ = m.layer.onTimerExpired();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const b_idx: u6 = @intCast(@intFromEnum(ButtonId.B));
    const both = (@as(u64, 1) << a_idx) | (@as(u64, 1) << b_idx);
    const events = try m.apply(.{ .buttons = both }, 16, 0);

    try testing.expectEqual(@as(u64, 0), events.gamepad.buttons & (@as(u64, 1) << a_idx));
    try testing.expectEqual(@as(u64, 0), events.gamepad.buttons & (@as(u64, 1) << b_idx));
}

test "mapper: inject last-write wins: layer inject overrides base inject for same button" {
    const allocator = testing.allocator;
    // base: A->X, layer: A->Y — layer's inject for A's target wins
    const parsed = try makeMapping(
        \\[remap]
        \\A = "X"
        \\
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.remap]
        \\A = "Y"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const configs = parsed.value.layer.?;
    _ = m.layer.onTriggerPress(configs[0].name, 200, 0);
    _ = m.layer.onTimerExpired();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const x_idx: u6 = @intCast(@intFromEnum(ButtonId.X));
    const y_idx: u6 = @intCast(@intFromEnum(ButtonId.Y));

    const events = try m.apply(.{ .buttons = @as(u64, 1) << a_idx }, 16, 0);

    try testing.expectEqual(@as(u64, 0), events.gamepad.buttons & (@as(u64, 1) << x_idx));
    try testing.expect((events.gamepad.buttons & (@as(u64, 1) << y_idx)) != 0);
}

test "mapper: remap to RT raises analog axis while held, drops on release" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\M1 = "RT"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const held = try m.apply(.{ .buttons = buttonBit("M1") }, 16, 0);
    try testing.expect((held.gamepad.buttons & buttonBit("RT")) != 0);
    try testing.expectEqual(@as(u8, 255), held.gamepad.rt);

    const released = try m.apply(.{ .buttons = 0 }, 16, 0);
    try testing.expectEqual(@as(u8, 0), released.gamepad.rt);
}

test "mapper: remap to LT raises analog axis while held" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\M2 = "LT"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const held = try m.apply(.{ .buttons = buttonBit("M2") }, 16, 0);
    try testing.expect((held.gamepad.buttons & buttonBit("LT")) != 0);
    try testing.expectEqual(@as(u8, 255), held.gamepad.lt);
    try testing.expectEqual(@as(u8, 0), held.gamepad.rt);
}

test "mapper: remap axis floor max-merges with physical trigger" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "RT"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const events = try m.apply(.{ .buttons = buttonBit("A"), .rt = 200 }, 16, 0);
    try testing.expectEqual(@as(u8, 255), events.gamepad.rt);
}

test "mapper: physical trigger unchanged without remap" {
    const allocator = testing.allocator;
    const parsed = try makeMapping("", allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const events = try m.apply(.{ .rt = 200 }, 16, 0);
    try testing.expectEqual(@as(u8, 200), events.gamepad.rt);
}

test "mapper: layer remap to RT raises analog axis" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LB"
        \\activation = "hold"
        \\
        \\[layer.remap]
        \\A = "RT"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const configs = parsed.value.layer.?;
    _ = m.layer.onTriggerPress(configs[0].name, 200, 0);
    _ = m.layer.onTimerExpired();

    const events = try m.apply(.{ .buttons = buttonBit("A") }, 16, 0);
    try testing.expect((events.gamepad.buttons & buttonBit("RT")) != 0);
    try testing.expectEqual(@as(u8, 255), events.gamepad.rt);
}

test "mapper: gesture hold to RT raises analog axis while held" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = { tap = "X", hold = "RT", hold_ms = 100 }
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_mask = buttonBit("A");
    _ = try m.apply(.{ .buttons = a_mask }, 16, 0);
    _ = m.onMacroTimerExpired(100 * std.time.ns_per_ms + 1);

    const held = try m.apply(.{ .buttons = a_mask }, 16, 110 * std.time.ns_per_ms);
    try testing.expect((held.gamepad.buttons & buttonBit("RT")) != 0);
    try testing.expectEqual(@as(u8, 255), held.gamepad.rt);

    const released = try m.apply(.{ .buttons = 0 }, 16, 120 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u8, 0), released.gamepad.rt);
}

test "mapper: prev frame masking: suppress produces correct diff" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "disabled"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const a_mask: u64 = @as(u64, 1) << a_idx;

    // Frame N-1: A pressed, remap disabled
    const ev1 = try m.apply(.{ .buttons = a_mask }, 16, 0);
    // A is suppressed in output, prev is now raw a_mask
    try testing.expectEqual(@as(u64, 0), ev1.gamepad.buttons & a_mask);

    // Frame N: A still pressed — should produce no change (both masked_prev and gamepad have A=0)
    const ev2 = try m.apply(.{ .buttons = a_mask }, 16, 0);
    try testing.expectEqual(@as(u64, 0), ev2.gamepad.buttons & a_mask);
    // masked_prev should also have A=0 (same suppress applied)
    try testing.expectEqual(@as(u64, 0), ev2.prev.buttons & a_mask);
}

test "mapper: onLayerTimerExpired: PENDING -> ACTIVE activates layer" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.remap]
        \\A = "B"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const configs = parsed.value.layer.?;
    // Press LT — goes PENDING
    _ = m.layer.onTriggerPress(configs[0].name, 200, 0);
    try testing.expect(m.layer.tap_hold != null);
    try testing.expect(!m.layer.tap_hold.?.layer_activated);

    // Timer fires — goes ACTIVE
    _ = m.onLayerTimerExpired();
    try testing.expect(m.layer.tap_hold.?.layer_activated);

    // Now layer remap should be active
    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const b_idx: u6 = @intCast(@intFromEnum(ButtonId.B));
    const events = try m.apply(.{ .buttons = @as(u64, 1) << a_idx }, 16, 0);
    try testing.expect((events.gamepad.buttons & (@as(u64, 1) << b_idx)) != 0);
}

test "mapper: hold_toggle layer short tap emits tap without toggling" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "race"
        \\trigger = "LT"
        \\activation = "hold_toggle"
        \\tap = "B"
        \\hold_timeout = 200
        \\
        \\[layer.remap]
        \\A = "X"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    const b_idx: u6 = @intCast(@intFromEnum(ButtonId.B));
    const b_mask: u64 = @as(u64, 1) << b_idx;

    _ = try m.apply(.{ .buttons = lt_mask }, 16, 0);
    const ev_tap = try m.apply(.{ .buttons = 0 }, 16, 100_000_000);

    try testing.expect((ev_tap.gamepad.buttons & b_mask) != 0);
    try testing.expect(!m.layer.toggled.contains("race"));
    try testing.expect(m.layer.getActive(parsed.value.layer.?) == null);
}

test "mapper: hold_toggle layer hold toggles sticky on and off" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "race"
        \\trigger = "LT"
        \\activation = "hold_toggle"
        \\hold_timeout = 200
        \\
        \\[layer.remap]
        \\A = "X"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const a_mask: u64 = @as(u64, 1) << a_idx;
    const x_idx: u6 = @intCast(@intFromEnum(ButtonId.X));
    const x_mask: u64 = @as(u64, 1) << x_idx;

    _ = try m.apply(.{ .buttons = lt_mask }, 16, 0);
    _ = m.onLayerTimerExpired();
    try testing.expect(m.layer.toggled.contains("race"));
    try testing.expect(m.layer.tap_hold == null);

    _ = try m.apply(.{ .buttons = 0 }, 16, 250_000_000);
    try testing.expect(m.layer.toggled.contains("race"));

    const ev_layer = try m.apply(.{ .buttons = a_mask }, 16, 260_000_000);
    try testing.expectEqual(@as(u64, 0), ev_layer.gamepad.buttons & a_mask);
    try testing.expect((ev_layer.gamepad.buttons & x_mask) != 0);

    _ = try m.apply(.{ .buttons = lt_mask }, 16, 300_000_000);
    _ = m.onLayerTimerExpired();
    try testing.expect(!m.layer.toggled.contains("race"));

    _ = try m.apply(.{ .buttons = 0 }, 16, 550_000_000);
    const ev_base = try m.apply(.{ .buttons = a_mask }, 16, 560_000_000);
    try testing.expect((ev_base.gamepad.buttons & a_mask) != 0);
    try testing.expectEqual(@as(u64, 0), ev_base.gamepad.buttons & x_mask);
}

test "mapper: hold_toggle timer transition resets processors" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "race"
        \\trigger = "LT"
        \\activation = "hold_toggle"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;

    m.gyro_proc.ema_x = 99.0;
    m.stick_left.mouse_accum_x = 1.25;
    m.stick_right.scroll_accum = -0.5;

    _ = try m.apply(.{ .buttons = lt_mask }, 16, 0);
    m.last_gyro_joystick_axes.rx = 1234;
    _ = m.onLayerTimerExpired();

    try testing.expectEqual(@as(f32, 0), m.gyro_proc.ema_x);
    try testing.expect(m.last_gyro_joystick_axes.rx == null);
    try testing.expectEqual(@as(f32, 0), m.stick_left.mouse_accum_x);
    try testing.expectEqual(@as(f32, 0), m.stick_right.scroll_accum);
}

test "mapper: pause_for_release macro drained on layer deactivation" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "fn"
        \\trigger = "Select"
        \\activation = "toggle"
        \\
        \\[remap]
        \\M1 = "macro:shift_hold"
        \\
        \\[[macro]]
        \\name = "shift_hold"
        \\steps = [
        \\  { down = "KEY_LEFTSHIFT" },
        \\  "pause_for_release",
        \\  { up = "KEY_LEFTSHIFT" },
        \\]
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const sel_mask = buttonBit("Select");
    const m1_mask = buttonBit("M1");

    // Toggle the layer on (rising then falling edge on Select).
    _ = try m.apply(.{ .buttons = sel_mask }, 16, 0);
    _ = try m.apply(.{ .buttons = 0 }, 16, 0);
    try testing.expect(m.layer.getActive(m.config.layer.?) != null);

    // Trigger the macro: down LEFTSHIFT fires, pause_for_release halts.
    const ev_press = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);
    try testing.expect(m.active_macros.items[0].waiting_for_release);
    var saw_press = false;
    for (ev_press.aux.slice()) |e| switch (e) {
        .key => |k| if (k.code == 42 and k.pressed) {
            saw_press = true;
        },
        else => {},
    };
    try testing.expect(saw_press);

    // Toggle the layer off: deactivation drains the paused macro to completion,
    // emitting the up=LEFTSHIFT release, and clears active_macros.
    _ = try m.apply(.{ .buttons = m1_mask | sel_mask }, 16, 0);
    const ev_off = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    try testing.expect(m.layer.getActive(m.config.layer.?) == null);
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
    var saw_release = false;
    for (ev_off.aux.slice()) |e| switch (e) {
        .key => |k| if (k.code == 42 and !k.pressed) {
            saw_release = true;
        },
        else => {},
    };
    try testing.expect(saw_release);
}

test "mapper: layer change cancels macro delay timer in timer_queue" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "fn"
        \\trigger = "Select"
        \\activation = "toggle"
        \\
        \\[remap]
        \\M1 = "macro:hold_x"
        \\
        \\[[macro]]
        \\name = "hold_x"
        \\steps = [
        \\  { down = "X" },
        \\  { delay = 100000 },
        \\  { up = "X" },
        \\]
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const sel_mask = buttonBit("Select");
    const m1_mask = buttonBit("M1");

    // Arm the macro: the long delay step schedules the macro's timer_token in
    // timer_queue and the macro stays active across the delay window.
    _ = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);
    try testing.expectEqual(@as(usize, 1), m.timer_queue.heap.count());

    // Toggle the layer on (rising then falling edge on Select) while M1 stays
    // held. The falling edge fires active_changed, which cancels the active
    // macro. The macro's delay timer must be cancelled too — otherwise a stale
    // token fires after the macro is gone.
    _ = try m.apply(.{ .buttons = m1_mask | sel_mask }, 16, 0);
    _ = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
    try testing.expectEqual(@as(usize, 0), m.timer_queue.heap.count());
}

test "mapper: hold_toggle pending preserves macros but sticky transition cancels them" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "race"
        \\trigger = "LT"
        \\activation = "hold_toggle"
        \\hold_timeout = 200
        \\
        \\[remap]
        \\M1 = "macro:hold_x"
        \\
        \\[[macro]]
        \\name = "hold_x"
        \\steps = [
        \\  { down = "X" },
        \\  { delay = 100000 },
        \\  { up = "X" },
        \\]
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    const m1_idx: u6 = @intCast(@intFromEnum(ButtonId.M1));
    const m1_mask: u64 = @as(u64, 1) << m1_idx;
    const x_idx: u6 = @intCast(@intFromEnum(ButtonId.X));
    const x_mask: u64 = @as(u64, 1) << x_idx;

    const ev_macro = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    try testing.expect((ev_macro.gamepad.buttons & x_mask) != 0);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    const ev_pending = try m.apply(.{ .buttons = m1_mask | lt_mask }, 16, 0);
    try testing.expect((ev_pending.gamepad.buttons & x_mask) != 0);
    try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

    _ = m.onLayerTimerExpired();
    try testing.expectEqual(@as(usize, 0), m.active_macros.items.len);
    try testing.expect(m.layer.toggled.contains("race"));
}

test "mapper: hold_toggle sticky transition emits gamepad frame after macro cancel" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "race"
        \\trigger = "LT"
        \\activation = "hold_toggle"
        \\hold_timeout = 200
        \\
        \\[remap]
        \\M1 = "macro:hold_x"
        \\
        \\[[macro]]
        \\name = "hold_x"
        \\steps = [
        \\  { down = "X" },
        \\  { delay = 100000 },
        \\  { up = "X" },
        \\]
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    const m1_idx: u6 = @intCast(@intFromEnum(ButtonId.M1));
    const m1_mask: u64 = @as(u64, 1) << m1_idx;
    const x_idx: u6 = @intCast(@intFromEnum(ButtonId.X));
    const x_mask: u64 = @as(u64, 1) << x_idx;

    _ = try m.apply(.{ .buttons = m1_mask }, 16, 0);
    const ev_pending = try m.apply(.{ .buttons = m1_mask | lt_mask }, 16, 0);
    try testing.expect((ev_pending.gamepad.buttons & x_mask) != 0);

    const timer_events = m.onLayerTimerExpiredAt(200_000_000);
    try testing.expect(timer_events.gamepad != null);
    try testing.expectEqual(@as(u64, 0), timer_events.gamepad.?.buttons & x_mask);
    try testing.expectEqual(@as(u64, 0), timer_events.gamepad.?.buttons & m1_mask);
    try testing.expectEqual(@as(u64, 0), timer_events.gamepad.?.buttons & lt_mask);
}

test "mapper: hold_toggle timer frame recomputes held source remaps" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "X"
        \\
        \\[[layer]]
        \\name = "race"
        \\trigger = "LT"
        \\activation = "hold_toggle"
        \\hold_timeout = 200
        \\
        \\[layer.remap]
        \\A = "Y"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const a_mask: u64 = @as(u64, 1) << a_idx;
    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    const x_idx: u6 = @intCast(@intFromEnum(ButtonId.X));
    const x_mask: u64 = @as(u64, 1) << x_idx;
    const y_idx: u6 = @intCast(@intFromEnum(ButtonId.Y));
    const y_mask: u64 = @as(u64, 1) << y_idx;

    const ev_base = try m.apply(.{ .buttons = a_mask }, 16, 0);
    try testing.expectEqual(@as(u64, 0), ev_base.gamepad.buttons & a_mask);
    try testing.expect((ev_base.gamepad.buttons & x_mask) != 0);
    try testing.expectEqual(@as(u64, 0), ev_base.gamepad.buttons & y_mask);

    _ = try m.apply(.{ .buttons = a_mask | lt_mask }, 16, 10_000_000);
    const timer_on = m.onLayerTimerExpiredAt(210_000_000);
    try testing.expect(timer_on.gamepad != null);
    try testing.expectEqual(@as(u64, 0), timer_on.gamepad.?.buttons & a_mask);
    try testing.expectEqual(@as(u64, 0), timer_on.gamepad.?.buttons & lt_mask);
    try testing.expectEqual(@as(u64, 0), timer_on.gamepad.?.buttons & x_mask);
    try testing.expect((timer_on.gamepad.?.buttons & y_mask) != 0);

    _ = try m.apply(.{ .buttons = a_mask }, 16, 220_000_000);
    _ = try m.apply(.{ .buttons = a_mask | lt_mask }, 16, 300_000_000);
    const timer_off = m.onLayerTimerExpiredAt(500_000_000);
    try testing.expect(timer_off.gamepad != null);
    try testing.expectEqual(@as(u64, 0), timer_off.gamepad.?.buttons & a_mask);
    try testing.expectEqual(@as(u64, 0), timer_off.gamepad.?.buttons & lt_mask);
    try testing.expect((timer_off.gamepad.?.buttons & x_mask) != 0);
    try testing.expectEqual(@as(u64, 0), timer_off.gamepad.?.buttons & y_mask);
}

test "mapper: hold_toggle timer frame raises remapped RT axis floor" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "race"
        \\trigger = "LB"
        \\activation = "hold_toggle"
        \\hold_timeout = 200
        \\
        \\[layer.remap]
        \\A = "RT"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    _ = try m.apply(.{ .buttons = buttonBit("A") | buttonBit("LB") }, 16, 10_000_000);
    const timer_on = m.onLayerTimerExpiredAt(210_000_000);
    try testing.expect(timer_on.gamepad != null);
    try testing.expect((timer_on.gamepad.?.buttons & buttonBit("RT")) != 0);
    try testing.expectEqual(@as(u8, 255), timer_on.gamepad.?.rt);
}

test "mapper: layer hold RT timer frame raises analog axis floor" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "race"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold = "RT"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    _ = try m.apply(.{ .buttons = buttonBit("LB") }, 16, 0);
    const timer = m.onLayerTimerExpiredAt(210_000_000);
    try testing.expect(timer.gamepad != null);
    try testing.expect((timer.gamepad.?.buttons & buttonBit("RT")) != 0);
    try testing.expectEqual(@as(u8, 255), timer.gamepad.?.rt);
}

test "mapper: hold_toggle timer frame preserves chord selector suppression" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "race"
        \\trigger = "LT"
        \\activation = "hold_toggle"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const a_mask: u64 = @as(u64, 1) << a_idx;
    const lm_idx: u6 = @intCast(@intFromEnum(ButtonId.LM));
    const lm_mask: u64 = @as(u64, 1) << lm_idx;
    const rm_idx: u6 = @intCast(@intFromEnum(ButtonId.RM));
    const rm_mask: u64 = @as(u64, 1) << rm_idx;
    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;

    var selectors: [chord_detector_mod.MAX_SELECTORS]u64 = [_]u64{0} ** chord_detector_mod.MAX_SELECTORS;
    selectors[0] = a_mask;
    m.setChordDetector(.{
        .modifier_mask = lm_mask | rm_mask,
        .selectors = selectors,
        .selector_count = 1,
        .hold_ns = 80 * std.time.ns_per_ms,
    });

    _ = try m.apply(.{ .buttons = lm_mask | rm_mask | a_mask }, 16, 0);
    _ = try m.apply(.{ .buttons = lm_mask | rm_mask | a_mask | lt_mask }, 16, 10_000_000);
    const timer_events = m.onLayerTimerExpiredAt(210_000_000);

    try testing.expect(timer_events.gamepad != null);
    try testing.expectEqual(@as(u64, 0), timer_events.gamepad.?.buttons & a_mask);
    try testing.expectEqual(@as(u64, 0), timer_events.gamepad.?.buttons & lt_mask);
    try testing.expect((timer_events.gamepad.?.buttons & lm_mask) != 0);
    try testing.expect((timer_events.gamepad.?.buttons & rm_mask) != 0);
}

// --- layer `hold` passthrough output ---

fn auxHasKey(aux: *const AuxEventList, code: u16, pressed: bool) bool {
    for (aux.slice()) |ev| {
        switch (ev) {
            .key => |k| if (k.code == code and k.pressed == pressed) return true,
            else => {},
        }
    }
    return false;
}

fn auxCountKey(aux: *const AuxEventList, code: u16, pressed: bool) usize {
    var n: usize = 0;
    for (aux.slice()) |ev| {
        switch (ev) {
            .key => |k| if (k.code == code and k.pressed == pressed) {
                n += 1;
            },
            else => {},
        }
    }
    return n;
}

test "mapper: layer hold gamepad: bit present every frame while ACTIVE, gone on release" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "sense"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold = "RB"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lb_mask = buttonBit("LB");
    const rb_mask = buttonBit("RB");

    // Press trigger -> PENDING: no hold output yet.
    const ev_pending = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    try testing.expectEqual(@as(u64, 0), ev_pending.gamepad.buttons & rb_mask);

    // Timer fires -> ACTIVE: hold gamepad frame asserts the bit.
    const timer = m.onLayerTimerExpiredAt(210_000_000);
    try testing.expect(timer.gamepad != null);
    try testing.expect((timer.gamepad.?.buttons & rb_mask) != 0);

    // Bit re-asserted on every subsequent frame while held.
    const ev1 = try m.apply(.{ .buttons = lb_mask }, 16, 220_000_000);
    try testing.expect((ev1.gamepad.buttons & rb_mask) != 0);
    const ev2 = try m.apply(.{ .buttons = lb_mask }, 16, 230_000_000);
    try testing.expect((ev2.gamepad.buttons & rb_mask) != 0);

    // Release -> bit gone.
    const ev_release = try m.apply(.{ .buttons = 0 }, 16, 500_000_000);
    try testing.expectEqual(@as(u64, 0), ev_release.gamepad.buttons & rb_mask);
}

test "mapper: layer hold key: exactly one press on activation, one release on deactivation, no dup mid-hold" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "sense"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold = "KEY_LEFTSHIFT"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const shift = try @import("../config/input_codes.zig").resolveKeyCode("KEY_LEFTSHIFT");
    const lb_mask = buttonBit("LB");

    // PENDING: no hold key press.
    const ev_pending = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    try testing.expect(!auxHasKey(&ev_pending.aux, shift, true));

    // ACTIVE: exactly one press edge.
    const timer = m.onLayerTimerExpiredAt(210_000_000);
    try testing.expectEqual(@as(usize, 1), auxCountKey(&timer.aux, shift, true));
    try testing.expectEqual(@as(usize, 0), auxCountKey(&timer.aux, shift, false));

    // No duplicate press across held frames.
    const ev1 = try m.apply(.{ .buttons = lb_mask }, 16, 220_000_000);
    try testing.expectEqual(@as(usize, 0), auxCountKey(&ev1.aux, shift, true));
    const ev2 = try m.apply(.{ .buttons = lb_mask }, 16, 230_000_000);
    try testing.expectEqual(@as(usize, 0), auxCountKey(&ev2.aux, shift, true));

    // Release: exactly one release edge.
    const ev_release = try m.apply(.{ .buttons = 0 }, 16, 500_000_000);
    try testing.expectEqual(@as(usize, 1), auxCountKey(&ev_release.aux, shift, false));
    try testing.expect(m.layer_hold_aux_down == null);
}

test "mapper: layer hold: short tap emits no hold output" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "sense"
        \\trigger = "LB"
        \\activation = "hold"
        \\tap = "KEY_F13"
        \\hold = "KEY_LEFTSHIFT"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const shift = try @import("../config/input_codes.zig").resolveKeyCode("KEY_LEFTSHIFT");
    const f13 = try @import("../config/input_codes.zig").resolveKeyCode("KEY_F13");
    const lb_mask = buttonBit("LB");

    // Press then release before the timer fires -> tap, no hold.
    _ = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    const ev_tap = try m.apply(.{ .buttons = 0 }, 16, 100_000_000);

    try testing.expect(auxHasKey(&ev_tap.aux, f13, true));
    try testing.expectEqual(@as(usize, 0), auxCountKey(&ev_tap.aux, shift, true));
    try testing.expect(m.layer_hold_aux_down == null);
    try testing.expectEqual(@as(u64, 0), m.layer_held_gamepad);
}

test "mapper: layer hold_toggle gamepad: present while sticky-on, released on sticky-off" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "race"
        \\trigger = "LB"
        \\activation = "hold_toggle"
        \\hold = "RB"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lb_mask = buttonBit("LB");
    const rb_mask = buttonBit("RB");

    // Hold past timeout toggles sticky ON.
    _ = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    const on = m.onLayerTimerExpiredAt(210_000_000);
    try testing.expect(on.gamepad != null);
    try testing.expect((on.gamepad.?.buttons & rb_mask) != 0);
    try testing.expect(m.layer.toggled.contains("race"));

    // Release trigger, layer stays on -> hold bit still re-asserted.
    const ev_after = try m.apply(.{ .buttons = 0 }, 16, 250_000_000);
    try testing.expect((ev_after.gamepad.buttons & rb_mask) != 0);

    // Hold again toggles sticky OFF -> bit gone.
    _ = try m.apply(.{ .buttons = lb_mask }, 16, 300_000_000);
    const off = m.onLayerTimerExpiredAt(520_000_000);
    try testing.expect(off.gamepad != null);
    try testing.expectEqual(@as(u64, 0), off.gamepad.?.buttons & rb_mask);
    try testing.expectEqual(@as(u64, 0), m.layer_held_gamepad);
}

test "mapper: layer toggle gamepad hold: present while latched-on, released on toggle-off" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "fn"
        \\trigger = "Select"
        \\activation = "toggle"
        \\hold = "RB"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const sel_mask = buttonBit("Select");
    const rb_mask = buttonBit("RB");

    // Toggle on (press+release of Select).
    _ = try m.apply(.{ .buttons = sel_mask }, 16, 0);
    const ev_on = try m.apply(.{ .buttons = 0 }, 16, 16_000_000);
    try testing.expect(m.layer.toggled.contains("fn"));
    try testing.expect((ev_on.gamepad.buttons & rb_mask) != 0);

    // Still latched -> bit re-asserted.
    const ev_held = try m.apply(.{ .buttons = 0 }, 16, 32_000_000);
    try testing.expect((ev_held.gamepad.buttons & rb_mask) != 0);

    // Toggle off.
    _ = try m.apply(.{ .buttons = sel_mask }, 16, 48_000_000);
    const ev_off = try m.apply(.{ .buttons = 0 }, 16, 64_000_000);
    try testing.expect(!m.layer.toggled.contains("fn"));
    try testing.expectEqual(@as(u64, 0), ev_off.gamepad.buttons & rb_mask);
}

test "mapper: layer hold key: same-target A->B switch keeps key held with no flicker" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "a"
        \\trigger = "LB"
        \\activation = "toggle"
        \\hold = "KEY_LEFTSHIFT"
        \\[[layer]]
        \\name = "b"
        \\trigger = "RB"
        \\activation = "toggle"
        \\hold = "KEY_LEFTSHIFT"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const shift = try @import("../config/input_codes.zig").resolveKeyCode("KEY_LEFTSHIFT");
    const lb_mask = buttonBit("LB");
    const rb_mask = buttonBit("RB");

    // Toggle A on: exactly one SHIFT press, no release.
    _ = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    const ev_on = try m.apply(.{ .buttons = 0 }, 16, 16_000_000);
    try testing.expect(m.layer.toggled.contains("a"));
    try testing.expectEqual(@as(usize, 1), auxCountKey(&ev_on.aux, shift, true));
    try testing.expectEqual(@as(usize, 0), auxCountKey(&ev_on.aux, shift, false));

    // Atomic A->B handoff: both triggers release in one frame. A toggles off,
    // B toggles on. Both layers hold SHIFT, so the key must stay held: no
    // release edge and no duplicate press across the switch.
    _ = try m.apply(.{ .buttons = lb_mask | rb_mask }, 16, 32_000_000);
    const ev_switch = try m.apply(.{ .buttons = 0 }, 16, 48_000_000);
    try testing.expect(!m.layer.toggled.contains("a"));
    try testing.expect(m.layer.toggled.contains("b"));
    try testing.expectEqual(@as(usize, 0), auxCountKey(&ev_switch.aux, shift, false));
    try testing.expectEqual(@as(usize, 0), auxCountKey(&ev_switch.aux, shift, true));
    try testing.expect(m.layer_hold_aux_down != null);

    // Deactivate B: exactly one SHIFT release.
    _ = try m.apply(.{ .buttons = rb_mask }, 16, 64_000_000);
    const ev_off = try m.apply(.{ .buttons = 0 }, 16, 80_000_000);
    try testing.expect(!m.layer.toggled.contains("b"));
    try testing.expectEqual(@as(usize, 1), auxCountKey(&ev_off.aux, shift, false));
    try testing.expect(m.layer_hold_aux_down == null);
}

test "mapper: layer hold key: different-target A->B switch releases old key and presses new" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "a"
        \\trigger = "LB"
        \\activation = "toggle"
        \\hold = "KEY_LEFTSHIFT"
        \\[[layer]]
        \\name = "b"
        \\trigger = "RB"
        \\activation = "toggle"
        \\hold = "KEY_LEFTCTRL"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const shift = try @import("../config/input_codes.zig").resolveKeyCode("KEY_LEFTSHIFT");
    const ctrl = try @import("../config/input_codes.zig").resolveKeyCode("KEY_LEFTCTRL");
    const lb_mask = buttonBit("LB");
    const rb_mask = buttonBit("RB");

    // Toggle A on: one SHIFT press.
    _ = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    const ev_on = try m.apply(.{ .buttons = 0 }, 16, 16_000_000);
    try testing.expect(m.layer.toggled.contains("a"));
    try testing.expectEqual(@as(usize, 1), auxCountKey(&ev_on.aux, shift, true));

    // Atomic A->B handoff with different targets: exactly one SHIFT release and
    // one CTRL press on the same frame.
    _ = try m.apply(.{ .buttons = lb_mask | rb_mask }, 16, 32_000_000);
    const ev_switch = try m.apply(.{ .buttons = 0 }, 16, 48_000_000);
    try testing.expect(!m.layer.toggled.contains("a"));
    try testing.expect(m.layer.toggled.contains("b"));
    try testing.expectEqual(@as(usize, 1), auxCountKey(&ev_switch.aux, shift, false));
    try testing.expectEqual(@as(usize, 1), auxCountKey(&ev_switch.aux, ctrl, true));
    try testing.expectEqual(@as(usize, 0), auxCountKey(&ev_switch.aux, shift, true));
    try testing.expectEqual(@as(usize, 0), auxCountKey(&ev_switch.aux, ctrl, false));
}

test "mapper: layer hold key released on mapping switch (releaseHeldAux)" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "sense"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold = "KEY_LEFTSHIFT"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const shift = try @import("../config/input_codes.zig").resolveKeyCode("KEY_LEFTSHIFT");
    const lb_mask = buttonBit("LB");

    _ = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    _ = m.onLayerTimerExpiredAt(210_000_000);
    try testing.expect(m.layer_hold_aux_down != null);

    // Mapping/profile switch releases everything held.
    const release = m.releaseHeldAux();
    try testing.expectEqual(@as(usize, 1), auxCountKey(&release, shift, false));
    try testing.expect(m.layer_hold_aux_down == null);
    try testing.expectEqual(@as(u64, 0), m.layer_held_gamepad);
}

test "mapper: layer hold state cleared by resetRuntimeState" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "sense"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold = "KEY_LEFTSHIFT"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lb_mask = buttonBit("LB");
    _ = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    _ = m.onLayerTimerExpiredAt(210_000_000);
    m.layer_held_gamepad = buttonBit("RB");
    try testing.expect(m.layer_hold_aux_down != null);

    m.resetRuntimeState();
    try testing.expect(m.layer_hold_aux_down == null);
    try testing.expectEqual(@as(u64, 0), m.layer_held_gamepad);
}

test "mapper: layer hold == trigger name nets single clean press" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "sense"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold = "LB"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lb_mask = buttonBit("LB");

    _ = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    _ = m.onLayerTimerExpiredAt(210_000_000);

    // LB is force-suppressed as a trigger, but the hold inject re-emits it.
    // `(state & ~suppressed) | injected` must net the bit set (not cancelled).
    const ev = try m.apply(.{ .buttons = lb_mask }, 16, 220_000_000);
    try testing.expect((ev.gamepad.buttons & lb_mask) != 0);
    // Clean: a gamepad hold produces NO aux key/mouse traffic on this frame.
    try testing.expectEqual(@as(usize, 0), ev.aux.len);

    // Still held next frame -> bit stays set, no spurious release.
    const ev_next = try m.apply(.{ .buttons = lb_mask }, 16, 230_000_000);
    try testing.expect((ev_next.gamepad.buttons & lb_mask) != 0);
    try testing.expectEqual(@as(usize, 0), ev_next.aux.len);
}

test "mutation guard: layer hold gamepad re-assert must be killable" {
    // Mutation audit: deleting `self.injected_buttons |= self.layer_held_gamepad;`
    // in apply() makes the every-frame assertion below fail.
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "sense"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold = "RB"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lb_mask = buttonBit("LB");
    const rb_mask = buttonBit("RB");

    _ = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    _ = m.onLayerTimerExpiredAt(210_000_000);

    const ev = try m.apply(.{ .buttons = lb_mask }, 16, 220_000_000);
    try testing.expect((ev.gamepad.buttons & rb_mask) != 0);
}

test "mapper: switching to a hold layer without a hold releases the prior layer's gamepad hold" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "toggle_hold"
        \\trigger = "Select"
        \\activation = "toggle"
        \\hold = "RB"
        \\
        \\[[layer]]
        \\name = "plain"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const sel_mask = buttonBit("Select");
    const lb_mask = buttonBit("LB");
    const rb_mask = buttonBit("RB");

    // Toggle layer A on -> RB asserted.
    _ = try m.apply(.{ .buttons = sel_mask }, 16, 0);
    const ev_on = try m.apply(.{ .buttons = 0 }, 16, 16_000_000);
    try testing.expect((ev_on.gamepad.buttons & rb_mask) != 0);

    // Activate plain-hold layer B on top (A->B flip). B has no hold target,
    // so A's RB must be released, not left re-asserted forever.
    _ = try m.apply(.{ .buttons = lb_mask }, 16, 32_000_000);
    const on_b = m.onLayerTimerExpiredAt(242_000_000);
    try testing.expect(on_b.gamepad != null);
    try testing.expectEqual(@as(u64, 0), on_b.gamepad.?.buttons & rb_mask);
    try testing.expectEqual(@as(u64, 0), m.layer_held_gamepad);

    // While B is active, apply() must not re-assert RB.
    const held_b = try m.apply(.{ .buttons = lb_mask }, 16, 258_000_000);
    try testing.expectEqual(@as(u64, 0), held_b.gamepad.buttons & rb_mask);

    // Release LB -> B deactivates, A is active again -> RB returns.
    const off_b = try m.apply(.{ .buttons = 0 }, 16, 274_000_000);
    try testing.expect((off_b.gamepad.buttons & rb_mask) != 0);
    try testing.expect((m.layer_held_gamepad & rb_mask) != 0);
}

test "mapper: switching to a hold layer without a hold releases the prior layer's key hold" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "toggle_hold"
        \\trigger = "Select"
        \\activation = "toggle"
        \\hold = "KEY_LEFTSHIFT"
        \\
        \\[[layer]]
        \\name = "plain"
        \\trigger = "LB"
        \\activation = "hold"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const shift = try @import("../config/input_codes.zig").resolveKeyCode("KEY_LEFTSHIFT");
    const sel_mask = buttonBit("Select");
    const lb_mask = buttonBit("LB");

    // Toggle layer A on -> SHIFT pressed.
    _ = try m.apply(.{ .buttons = sel_mask }, 16, 0);
    const ev_on = try m.apply(.{ .buttons = 0 }, 16, 16_000_000);
    try testing.expectEqual(@as(usize, 1), auxCountKey(&ev_on.aux, shift, true));
    try testing.expect(m.layer_hold_aux_down != null);

    // Activate plain-hold layer B (A->B flip) -> SHIFT must be released.
    _ = try m.apply(.{ .buttons = lb_mask }, 16, 32_000_000);
    const on_b = m.onLayerTimerExpiredAt(242_000_000);
    try testing.expectEqual(@as(usize, 1), auxCountKey(&on_b.aux, shift, false));
    try testing.expect(m.layer_hold_aux_down == null);

    // Release LB -> A active again -> SHIFT pressed again.
    const off_b = try m.apply(.{ .buttons = 0 }, 16, 258_000_000);
    try testing.expectEqual(@as(usize, 1), auxCountKey(&off_b.aux, shift, true));
    try testing.expect(m.layer_hold_aux_down != null);
}

test "mapper: hold == trigger via timer-expiry frame nets the bit set" {
    // currentMappedGamepadFrame() must apply suppression before injection so the
    // hold re-emit survives: (state & ~suppressed) | injected. A flipped order
    // (state | injected) & ~suppressed would mask the LB hold away here.
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "sense"
        \\trigger = "LB"
        \\activation = "hold_toggle"
        \\hold = "LB"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lb_mask = buttonBit("LB");

    // Hold past timeout -> sticky activation drives currentMappedGamepadFrame().
    _ = try m.apply(.{ .buttons = lb_mask }, 16, 0);
    const on = m.onLayerTimerExpiredAt(210_000_000);
    try testing.expect(on.gamepad != null);
    try testing.expect((on.gamepad.?.buttons & lb_mask) != 0);
}

test "mapper: layer gyro override: active layer gyro config used" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "off"
        \\
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.gyro]
        \\mode = "mouse"
        \\sensitivity = 100.0
        \\smoothing = 0.0
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const configs = parsed.value.layer.?;
    _ = m.layer.onTriggerPress(configs[0].name, 200, 0);
    _ = m.layer.onTimerExpired();

    // With layer active, gyro should be in mouse mode with the configured sensitivity
    const gcfg = m.effectiveGyroConfig();
    try testing.expectEqualStrings("mouse", gcfg.mode);
    try testing.expectApproxEqAbs(@as(f32, 100.0), gcfg.sensitivity_x, 1e-4);
}

test "mapper: layer dpad override: active layer dpad config used" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[dpad]
        \\mode = "gamepad"
        \\
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.dpad]
        \\mode = "arrows"
        \\suppress_gamepad = true
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const configs = parsed.value.layer.?;
    _ = m.layer.onTriggerPress(configs[0].name, 200, 0);
    _ = m.layer.onTimerExpired();

    const dcfg = m.effectiveDpadConfig();
    try testing.expectEqualStrings("arrows", dcfg.mode);
    try testing.expectEqual(@as(?bool, true), dcfg.suppress_gamepad);
}

test "mapper: dpad arrows layer: key events fire after hold-timer activation" {
    // When a hold-layer activates via timer (PENDING→ACTIVE), prev.dpad_x/y must be reset
    // so processDpad sees a new edge.
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "nav"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.dpad]
        \\mode = "arrows"
        \\suppress_gamepad = true
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    const up_idx: u6 = @intCast(@intFromEnum(ButtonId.DPadUp));
    const up_mask: u64 = @as(u64, 1) << up_idx;

    // Frame 1: LT + dpad-up pressed simultaneously → layer PENDING, dpad recorded in prev
    _ = try m.apply(.{ .buttons = lt_mask | up_mask }, 16, 0);

    // Timer fires: PENDING → ACTIVE
    _ = m.onLayerTimerExpired();

    // Frame 2: still holding LT + dpad-up, but now layer is ACTIVE (active_changed=true)
    // prev.dpad_y should be reset to 0 so edge triggers KEY_UP press
    const configs = parsed.value.layer.?;
    _ = configs; // suppress unused warning
    const ev = try m.apply(.{ .buttons = lt_mask | up_mask }, 16, 0);

    var got_key_up = false;
    for (ev.aux.slice()) |e| switch (e) {
        .key => |k| if (k.code == c.KEY_UP and k.pressed) {
            got_key_up = true;
        },
        else => {},
    };
    try testing.expect(got_key_up);
}

test "mapper: gamepad_button tap: injected and held until release timer expires" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\tap = "A"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const a_mask: u64 = @as(u64, 1) << a_idx;

    // Press LT -> PENDING
    _ = try m.apply(.{ .buttons = lt_mask }, 16, 0);
    // Release LT -> tap fires (PENDING->IDLE with tap)
    const ev_tap = try m.apply(.{ .buttons = 0 }, 16, 0);
    // A should be injected and backed by a timed source tap token
    try testing.expect((ev_tap.gamepad.buttons & a_mask) != 0);
    try testing.expectEqual(a_mask, m.source_gamepad_tap_release_tokens.activeMask());

    // Immediate next frame keeps A held so fast/multi-interface reports cannot swallow the pulse.
    const ev_mid = try m.apply(.{}, 16, 16 * std.time.ns_per_ms);
    try testing.expectEqual(a_mask, ev_mid.gamepad.buttons & a_mask);

    // Timer expiry at +120 ms clears A and emits the release frame.
    const ev_release = m.onMacroTimerExpiredEvents(GAMEPAD_TAP_RELEASE_DELAY_NS);
    try testing.expect(ev_release.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev_release.gamepad.?.buttons & a_mask);
    try testing.expectEqual(@as(u64, 0), m.source_gamepad_tap_release_tokens.activeMask());
}

test "mapper: dt_ms propagation: stick mouse output scales with dt" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[stick.right]
        \\mode = "mouse"
        \\deadzone = 0
        \\sensitivity = 100.0
    , allocator);
    defer parsed.deinit();

    // m4: 4 frames at dt=4ms (total elapsed = 16ms)
    // m16: 1 frame at dt=16ms (total elapsed = 16ms)
    // Both should produce the same total REL displacement.
    var m4 = try makeMapper(&parsed.value, allocator);
    defer m4.deinit();
    var m16 = try makeMapper(&parsed.value, allocator);
    defer m16.deinit();

    var total4: i32 = 0;
    for (0..4) |_| {
        const ev = try m4.apply(.{ .rx = 10000 }, 4, 0);
        for (ev.aux.slice()) |e| switch (e) {
            .rel => |r| if (r.code == 0) {
                total4 += r.value;
            },
            else => {},
        };
    }

    var total16: i32 = 0;
    const ev16 = try m16.apply(.{ .rx = 10000 }, 16, 0);
    for (ev16.aux.slice()) |e| switch (e) {
        .rel => |r| if (r.code == 0) {
            total16 += r.value;
        },
        else => {},
    };

    // 4 frames × dt=4 ≡ 1 frame × dt=16 in total motion budget
    const diff = @abs(total4 - total16);
    try testing.expect(diff <= 2);
}

test "mapper: issue 491 gamepad stick deadzone suppresses in-zone axes" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[stick.left]
        \\mode = "gamepad"
        \\deadzone = 32767
        \\sensitivity = 1.0
        \\
        \\[stick.right]
        \\mode = "gamepad"
        \\deadzone = 32767
        \\sensitivity = 1.0
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    _ = try m.apply(.{ .ax = 100, .ay = -100, .rx = 100, .ry = -100 }, 16, 0);
    const in_zone = try m.apply(.{ .ax = 200, .ay = -200, .rx = 200, .ry = -200 }, 16, 0);
    try testing.expectEqual(@as(i16, 0), in_zone.gamepad.ax);
    try testing.expectEqual(@as(i16, 0), in_zone.gamepad.ay);
    try testing.expectEqual(@as(i16, 0), in_zone.gamepad.rx);
    try testing.expectEqual(@as(i16, 0), in_zone.gamepad.ry);
    try testing.expectEqual(@as(i16, 0), in_zone.prev.ax);
    try testing.expectEqual(@as(i16, 0), in_zone.prev.ay);
    try testing.expectEqual(@as(i16, 0), in_zone.prev.rx);
    try testing.expectEqual(@as(i16, 0), in_zone.prev.ry);

    const boundary = try m.apply(.{ .ax = 32767, .ay = -32768, .rx = 32767, .ry = -32768 }, 16, 0);
    try testing.expectEqual(@as(i16, 32767), boundary.gamepad.ax);
    try testing.expectEqual(@as(i16, -32768), boundary.gamepad.ay);
    try testing.expectEqual(@as(i16, 32767), boundary.gamepad.rx);
    try testing.expectEqual(@as(i16, -32768), boundary.gamepad.ry);
}

test "mapper: issue 491 omitted gamepad deadzone preserves passthrough" {
    const allocator = testing.allocator;
    const parsed = try makeMapping("", allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const ev = try m.apply(.{ .ax = 100, .ay = -100, .rx = 100, .ry = -100 }, 16, 0);
    try testing.expectEqual(@as(i16, 100), ev.gamepad.ax);
    try testing.expectEqual(@as(i16, -100), ev.gamepad.ay);
    try testing.expectEqual(@as(i16, 100), ev.gamepad.rx);
    try testing.expectEqual(@as(i16, -100), ev.gamepad.ry);
}

test "mapper: dpad prev mask: suppress_dpad_hat applied to masked_prev" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[dpad]
        \\mode = "arrows"
        \\suppress_gamepad = true
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const up_idx: u6 = @intCast(@intFromEnum(ButtonId.DPadUp));
    const up_mask: u64 = @as(u64, 1) << up_idx;

    // Frame 1: dpad up
    const ev1 = try m.apply(.{ .buttons = up_mask }, 16, 0);
    try testing.expectEqual(@as(i8, 0), ev1.gamepad.dpad_y);

    // Frame 2: same dpad — masked_prev should also have dpad_y = 0
    const ev2 = try m.apply(.{ .buttons = up_mask }, 16, 0);
    try testing.expectEqual(@as(i8, 0), ev2.prev.dpad_y);
}

test "mapper: checkGyroActivate: null always true" {
    try testing.expect(checkGyroActivate(null, 0));
    try testing.expect(checkGyroActivate(null, 0xFFFFFFFF));
}

test "mapper: checkGyroActivate: always always true" {
    try testing.expect(checkGyroActivate("always", 0));
}

test "mapper: checkGyroActivate: hold_RB pressed" {
    const rb_idx: u6 = @intCast(@intFromEnum(ButtonId.RB));
    const rb_mask: u64 = @as(u64, 1) << rb_idx;
    try testing.expect(checkGyroActivate("hold_RB", rb_mask));
}

test "mapper: checkGyroActivate: hold_RB not pressed" {
    try testing.expect(!checkGyroActivate("hold_RB", 0));
}

test "mapper: checkGyroActivate: unknown button name returns false" {
    try testing.expect(!checkGyroActivate("hold_UNKNOWN", 0xFFFFFFFF));
}

test "mapper: checkGyroActivate: bare LS gates correctly" {
    const ls_idx: u6 = @intCast(@intFromEnum(ButtonId.LS));
    const ls_mask: u64 = @as(u64, 1) << ls_idx;
    // LS bit set → active
    try testing.expect(checkGyroActivate("LS", ls_mask));
    // LS bit clear → inactive
    try testing.expect(!checkGyroActivate("LS", 0));
    // Other button set, LS clear → inactive
    const rb_idx: u6 = @intCast(@intFromEnum(ButtonId.RB));
    try testing.expect(!checkGyroActivate("LS", @as(u64, 1) << rb_idx));
}

test "mapper: checkGyroActivate: bare LT gates correctly" {
    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    try testing.expect(checkGyroActivate("LT", lt_mask));
    try testing.expect(!checkGyroActivate("LT", 0));
}

test "mapper: checkGyroActivate: bogus bare name returns false (not true)" {
    try testing.expect(!checkGyroActivate("BOGUS_NOT_A_BUTTON", 0xFFFFFFFF));
}

test "e2e: gyro activate bare LS — no output when LS not pressed, output when pressed" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity = 1000.0
        \\smoothing = 0.0
        \\activate = "LS"
    , allocator);
    defer parsed.deinit();
    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const ls_idx: u6 = @intCast(@intFromEnum(ButtonId.LS));
    const ls_mask: u64 = @as(u64, 1) << ls_idx;

    // LS not pressed → no gyro output
    const ev_off = try m.apply(.{ .buttons = 0, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    for (ev_off.aux.slice()) |e| switch (e) {
        .rel => return error.UnexpectedRelEvent,
        else => {},
    };

    // LS pressed → gyro output
    const ev_on = try m.apply(.{ .buttons = ls_mask, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    var has_rel = false;
    for (ev_on.aux.slice()) |e| switch (e) {
        .rel => {
            has_rel = true;
        },
        else => {},
    };
    try testing.expect(has_rel);

    // LS released → gyro output stops
    const ev_off2 = try m.apply(.{ .buttons = 0, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    for (ev_off2.aux.slice()) |e| switch (e) {
        .rel => return error.UnexpectedRelEvent,
        else => {},
    };
}

test "e2e: gyro activate bare LT — gated through trigger_threshold LT synthesis" {
    // End-to-end: the analog LT axis crossing trigger_threshold synthesizes the
    // LT button bit, which the bare-name activate gate then consumes.
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\trigger_threshold = 128
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity = 1000.0
        \\smoothing = 0.0
        \\activate = "LT"
    , allocator);
    defer parsed.deinit();
    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // LT below threshold → no LT bit synthesized → gyro gated off
    const ev_off = try m.apply(.{ .lt = 0, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    for (ev_off.aux.slice()) |e| switch (e) {
        .rel => return error.UnexpectedRelEvent,
        else => {},
    };

    // LT above threshold → LT bit synthesized → gyro fires
    const ev_on = try m.apply(.{ .lt = 200, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    var has_rel = false;
    for (ev_on.aux.slice()) |e| switch (e) {
        .rel => {
            has_rel = true;
        },
        else => {},
    };
    try testing.expect(has_rel);
}

test "e2e: gyro activate bogus name — gyro always disabled" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity = 1000.0
        \\smoothing = 0.0
        \\activate = "BOGUS_NOT_A_BUTTON"
    , allocator);
    defer parsed.deinit();
    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // Even with all bits set, unknown name resolves to 0 via buttonBit → gyro off
    const ev = try m.apply(.{ .buttons = 0xFFFFFFFFFFFFFFFF, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    for (ev.aux.slice()) |e| switch (e) {
        .rel => return error.UnexpectedRelEvent,
        else => {},
    };
}

test "e2e: gyro activate hold_LT no trigger_threshold — LT bit never synthesized, gyro stays off" {
    // Documents the analog-trigger trap: without trigger_threshold the LT bit is
    // never set in buttons, so hold_LT (and bare LT) never fires.
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity = 1000.0
        \\smoothing = 0.0
        \\activate = "hold_LT"
    , allocator);
    defer parsed.deinit();
    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // Simulate LT axis fully pressed (lt=255) but no trigger_threshold → bit never set
    const ev = try m.apply(.{ .lt = 255, .buttons = 0, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    for (ev.aux.slice()) |e| switch (e) {
        .rel => return error.UnexpectedRelEvent,
        else => {},
    };
}

// --- OOM path tests ---

test "mapper: Mapper.apply toggle OOM is silently swallowed" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "fn"
        \\trigger = "Select"
        \\activation = "toggle"
    , allocator);
    defer parsed.deinit();
    // Failing allocator: Mapper.init needs 2 allocs (resolved_layers +
    // resolved_layer_holds); third alloc fails on toggled.put.
    var fa = testing.FailingAllocator.init(allocator, .{ .fail_index = 2 });
    var m = try Mapper.init(&parsed.value, std.posix.STDIN_FILENO, fa.allocator());
    defer m.deinit();
    const sel_idx: u6 = @intCast(@intFromEnum(ButtonId.Select));
    const sel_mask: u64 = @as(u64, 1) << sel_idx;
    // Rising edge then release — toggle fires, toggled.put OOMs silently.
    _ = try m.apply(.{ .buttons = sel_mask }, 16, 0);
    _ = try m.apply(.{}, 16, 0);
    // Mapper must stay usable: third frame must produce no-crash and empty aux events.
    const ev = try m.apply(.{}, 16, 0);
    try testing.expectEqual(@as(usize, 0), ev.aux.len);
}

test "mapper: TimerQueue.arm OOM returns error" {
    var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var q = TimerQueue.init(fa.allocator(), -1);
    defer q.deinit();
    try testing.expectError(error.OutOfMemory, q.arm(1000, 1, 0));
}

test "mapper: active_macros append OOM is silently ignored" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[macro]]
        \\name = "boom"
        \\steps = [{ tap = "KEY_A" }]
        \\[remap]
        \\A = "macro:boom"
    , allocator);
    defer parsed.deinit();
    // Use failing allocator starting at index 2 to let Mapper.init succeed,
    // then fail on the first active_macros.append during apply.
    var fa = testing.FailingAllocator.init(allocator, .{ .fail_index = 2 });
    var m = try Mapper.init(&parsed.value, std.posix.STDIN_FILENO, fa.allocator());
    defer m.deinit();
    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    // Rising edge triggers macro dispatch; append failure must not crash.
    const ev = try m.apply(.{ .buttons = @as(u64, 1) << a_idx }, 16, 0);
    // OOM swallowed: no aux events emitted (macro not started), A suppressed by remap.
    const a_mask: u64 = @as(u64, 1) << a_idx;
    try testing.expectEqual(@as(u64, 0), ev.gamepad.buttons & a_mask);
}

// --- AuxEventList overflow tests ---

test "mapper: AuxEventList 64-item fill succeeds, 65th returns Overflow" {
    var list = AuxEventList{};
    for (0..64) |_| {
        try list.append(.{ .rel = .{ .code = 0, .value = 1 } });
    }
    try testing.expectEqual(@as(usize, 64), list.len);
    try testing.expectError(error.Overflow, list.append(.{ .rel = .{ .code = 0, .value = 1 } }));
}

test "mapper: AuxEventList empty slice returns zero length" {
    const list = AuxEventList{};
    try testing.expectEqual(@as(usize, 0), list.slice().len);
}

test "mapper: gyro activate: inactive frame no REL events and processor reset" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity = 1000.0
        \\smoothing = 0.0
        \\activate = "hold_RB"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // Seed EMA with large gyro input while RB is held
    const rb_idx: u6 = @intCast(@intFromEnum(ButtonId.RB));
    const rb_mask: u64 = @as(u64, 1) << rb_idx;
    _ = try m.apply(.{ .buttons = rb_mask, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);

    // Release RB — gyro should be deactivated, processor reset, no REL events
    const ev = try m.apply(.{ .buttons = 0, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    try testing.expectEqual(@as(usize, 0), ev.aux.len);
    // After reset, EMA should be zero
    try testing.expectApproxEqAbs(@as(f32, 0.0), m.gyro_proc.ema_x, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), m.gyro_proc.ema_y, 1e-5);
}

test "mapper: gyro activate: active when RB held, inactive when released" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity = 1000.0
        \\smoothing = 0.0
        \\activate = "hold_RB"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const rb_idx: u6 = @intCast(@intFromEnum(ButtonId.RB));
    const rb_mask: u64 = @as(u64, 1) << rb_idx;

    // RB held, large gyro — should produce REL events
    const ev_active = try m.apply(.{ .buttons = rb_mask, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    try testing.expect(ev_active.aux.len > 0);
    // At least one REL event must be present (not just any aux event)
    var found_rel = false;
    for (ev_active.aux.slice()) |e| {
        if (e == .rel) found_rel = true;
    }
    try testing.expect(found_rel);

    // RB released — no REL events
    const ev_inactive = try m.apply(.{ .buttons = 0, .gyro_x = 10000, .gyro_y = 10000 }, 16, 0);
    try testing.expectEqual(@as(usize, 0), ev_inactive.aux.len);
}

test "mapper: gyro joystick mode: overrides emit_state.rx/ry, suppresses original axes" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity_x = 1000.0
        \\sensitivity_y = 1000.0
        \\smoothing = 0.0
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // Feed large gyro input so joy_x/joy_y are non-zero
    const ev = try m.apply(.{ .gyro_x = 10000, .gyro_y = 10000, .rx = 5000, .ry = 5000 }, 16, 0);

    // rx/ry must be gyro-derived (not the raw 5000)
    try testing.expect(ev.gamepad.rx != 5000);
    try testing.expect(ev.gamepad.ry != 5000);
    // With gyro_x=+10000 (positive), joystick rx should be non-negative (same direction)
    try testing.expect(ev.gamepad.rx >= 0);
    // No aux REL events from gyro (joystick mode emits no mouse events)
    for (ev.aux.slice()) |e| {
        switch (e) {
            .rel => return error.UnexpectedRelEvent,
            else => {},
        }
    }
}

test "mapper: gyro joystick mode: null joy_x does not touch rx" {
    const allocator = testing.allocator;
    // mode=off → process() returns joy_x=null, joy_y=null
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "off"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const ev = try m.apply(.{ .rx = 1234, .ry = -1234 }, 16, 0);
    // mode=off: no override, axes pass through unchanged
    try testing.expectEqual(@as(i16, 1234), ev.gamepad.rx);
    try testing.expectEqual(@as(i16, -1234), ev.gamepad.ry);
}

test "mapper: gyro mouse mode: joy_x/y do not affect emit_state axes" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity_x = 1000.0
        \\sensitivity_y = 1000.0
        \\smoothing = 0.0
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const ev = try m.apply(.{ .gyro_x = 10000, .gyro_y = 10000, .rx = 999, .ry = 888 }, 16, 0);
    // mouse mode: rx/ry must be untouched (suppress_right_stick_gyro stays false)
    try testing.expectEqual(@as(i16, 999), ev.gamepad.rx);
    try testing.expectEqual(@as(i16, 888), ev.gamepad.ry);
}

test "mapper: gyro blend_stick=false: output equals pure gyro value (zero-regression)" {
    // Falsifiable: would FAIL if the default (override) path were replaced with additive logic.
    // Non-saturating constants (sensitivity 1.0, gyro 10000) so pure-gyro and physical+gyro
    // are numerically distinct (neither clamped to 32767), mirroring the fixed blend_stick=true test.
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity_x = 1.0
        \\sensitivity_y = 1.0
        \\smoothing = 0.0
        \\blend_stick = false
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const physical_rx: i16 = 5000;
    const physical_ry: i16 = -3000;
    const ev = try m.apply(.{ .gyro_x = 10000, .gyro_y = 10000, .rx = physical_rx, .ry = physical_ry }, 16, 0);

    // Derive the pure gyro_joy value from a second mapper fed ZERO physical rx/ry but the
    // same gyro input: with no physical contribution its output IS the pure gyro joystick value.
    var m_pure = try makeMapper(&parsed.value, allocator);
    defer m_pure.deinit();
    const ev_pure = try m_pure.apply(.{ .gyro_x = 10000, .gyro_y = 10000, .rx = 0, .ry = 0 }, 16, 0);
    const gyro_joy_x = ev_pure.gamepad.rx;
    const gyro_joy_y = ev_pure.gamepad.ry;

    // Pure-gyro must be non-saturating and non-zero, else the override/additive distinction
    // would be vacuous (both would clamp to the same value).
    try testing.expect(gyro_joy_x != 0 and gyro_joy_x != 32767 and gyro_joy_x != -32767);
    try testing.expect(gyro_joy_y != 0 and gyro_joy_y != 32767 and gyro_joy_y != -32767);

    // blend_stick=false must override: output == pure gyro_joy exactly, discarding physical.
    try testing.expectEqual(gyro_joy_x, ev.gamepad.rx);
    try testing.expectEqual(gyro_joy_y, ev.gamepad.ry);

    // And it must NOT be the additive (blend) result clamp(physical + gyro_joy).
    const additive_rx = @as(i16, @intCast(std.math.clamp(
        @as(i32, physical_rx) + @as(i32, gyro_joy_x),
        -32767,
        32767,
    )));
    const additive_ry = @as(i16, @intCast(std.math.clamp(
        @as(i32, physical_ry) + @as(i32, gyro_joy_y),
        -32767,
        32767,
    )));
    try testing.expect(additive_rx != gyro_joy_x);
    try testing.expect(additive_ry != gyro_joy_y);
    try testing.expect(ev.gamepad.rx != additive_rx);
    try testing.expect(ev.gamepad.ry != additive_ry);
    // Override discards physical entirely, so output must also differ from physical.
    try testing.expect(ev.gamepad.rx != physical_rx);
    try testing.expect(ev.gamepad.ry != physical_ry);
}

test "mapper: gyro blend_stick omitted(null) == explicit false" {
    // Pins the `mc.blend_stick orelse false` default contract: a [gyro] config with NO
    // blend_stick line (TOML omits it -> null) must behave byte-identically to explicit
    // blend_stick = false. Falsifiable: would FAIL if the default were `orelse true`
    // (omitted path would then blend physical+gyro and diverge from explicit-false override).
    const allocator = testing.allocator;
    const parsed_false = try makeMapping(
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity_x = 1.0
        \\sensitivity_y = 1.0
        \\smoothing = 0.0
        \\blend_stick = false
    , allocator);
    defer parsed_false.deinit();

    // Identical [gyro] config but with the blend_stick line entirely OMITTED -> null.
    const parsed_omitted = try makeMapping(
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity_x = 1.0
        \\sensitivity_y = 1.0
        \\smoothing = 0.0
    , allocator);
    defer parsed_omitted.deinit();

    var m_false = try makeMapper(&parsed_false.value, allocator);
    defer m_false.deinit();
    var m_omitted = try makeMapper(&parsed_omitted.value, allocator);
    defer m_omitted.deinit();

    // Non-saturating gyro + non-zero physical so blend (if wrongly defaulted true) would
    // produce clamp(physical + gyro) != pure-gyro override, making the paths distinguishable.
    const physical_rx: i16 = 5000;
    const physical_ry: i16 = -3000;
    const delta: GamepadStateDelta = .{ .gyro_x = 10000, .gyro_y = 10000, .rx = physical_rx, .ry = physical_ry };

    const ev_false = try m_false.apply(delta, 16, 0);
    const ev_omitted = try m_omitted.apply(delta, 16, 0);

    // Sanity: explicit-false is the pure-gyro override (discards physical, non-saturating).
    try testing.expect(ev_false.gamepad.rx != 0 and ev_false.gamepad.rx != 32767 and ev_false.gamepad.rx != -32767);
    try testing.expect(ev_false.gamepad.rx != physical_rx and ev_false.gamepad.ry != physical_ry);

    // The null-default contract: omitted blend_stick == explicit false, byte-identical.
    try testing.expectEqual(ev_false.gamepad.rx, ev_omitted.gamepad.rx);
    try testing.expectEqual(ev_false.gamepad.ry, ev_omitted.gamepad.ry);
}

test "mapper: gyro blend_stick=true: output equals clamp(physical + gyro, -32767, 32767)" {
    // Falsifiable: would FAIL if blend_stick were not applied (pure override gives a different value).
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity_x = 1.0
        \\sensitivity_y = 1.0
        \\smoothing = 0.0
        \\blend_stick = true
    , allocator);
    defer parsed.deinit();

    // Also get the override (blend=false) result so we can assert blend != override.
    const parsed_no_blend = try makeMapping(
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity_x = 1.0
        \\sensitivity_y = 1.0
        \\smoothing = 0.0
        \\blend_stick = false
    , allocator);
    defer parsed_no_blend.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();
    var m_no = try makeMapper(&parsed_no_blend.value, allocator);
    defer m_no.deinit();

    // sensitivity 1.0 * gyro 10000 -> gyro_joy ~= 6103 (non-saturated), so
    // physical +/-1000 + gyro_joy stays in range and differs from gyro_joy alone.
    const physical_rx: i16 = 1000;
    const physical_ry: i16 = -1000;
    const delta: GamepadStateDelta = .{ .gyro_x = 10000, .gyro_y = 10000, .rx = physical_rx, .ry = physical_ry };

    const ev_blend = try m.apply(delta, 16, 0);
    const ev_override = try m_no.apply(delta, 16, 0);

    // Blend output must differ from pure override (gyro value alone).
    try testing.expect(ev_blend.gamepad.rx != ev_override.gamepad.rx);
    // Blend output = clamp(physical + gyro_joy).  gyro_joy == ev_override result.
    const expected_rx = @as(i16, @intCast(std.math.clamp(
        @as(i32, physical_rx) + @as(i32, ev_override.gamepad.rx),
        -32767,
        32767,
    )));
    const expected_ry = @as(i16, @intCast(std.math.clamp(
        @as(i32, physical_ry) + @as(i32, ev_override.gamepad.ry),
        -32767,
        32767,
    )));
    try testing.expectEqual(expected_rx, ev_blend.gamepad.rx);
    try testing.expectEqual(expected_ry, ev_blend.gamepad.ry);
}

test "mapper: gyro blend_stick=true: full-deflection clamp boundary" {
    // Falsifiable: would FAIL if saturation clamp were absent (overflow or wrong value).
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "joystick"
        \\sensitivity_x = 1000.0
        \\sensitivity_y = 1000.0
        \\smoothing = 0.0
        \\blend_stick = true
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // physical = +32767 (full deflection), positive gyro → sum exceeds i16 max → must clamp to 32767.
    const ev = try m.apply(.{ .gyro_x = 10000, .gyro_y = 10000, .rx = 32767, .ry = 32767 }, 16, 0);
    try testing.expectEqual(@as(i16, 32767), ev.gamepad.rx);
    try testing.expectEqual(@as(i16, 32767), ev.gamepad.ry);
}

test "mapper: layer switch resets gyro EMA and accumulators" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.gyro]
        \\mode = "mouse"
        \\sensitivity = 100.0
        \\smoothing = 0.5
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // Accumulate EMA state via gyro input frames (base layer, mode=off → no output but EMA still runs if mode matched)
    // Directly set dirty processor state to simulate residual EMA
    m.gyro_proc.ema_x = 500.0;
    m.gyro_proc.ema_y = -300.0;
    m.gyro_proc.accum_x = 0.7;
    m.gyro_proc.accum_y = -0.4;

    // Trigger layer activation: LT press → PENDING
    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    _ = try m.apply(.{ .buttons = lt_mask }, 16, 0);

    // Timer fires → ACTIVE (active_changed = true inside onLayerTimerExpired, but processLayerTriggers
    // sets active_changed on press too — here we drive it through the full path)
    _ = m.onLayerTimerExpired();
    // Manually trigger a frame that will see active_changed via release
    // Instead: drive through processLayerTriggers which sets active_changed on ACTIVE→IDLE release
    // For simplicity: re-dirty the processor and then release LT to deactivate
    m.gyro_proc.ema_x = 500.0;
    m.gyro_proc.accum_x = 0.7;
    m.stick_left.mouse_accum_x = 1.5;
    m.stick_right.scroll_accum = 0.9;

    // LT release → layer deactivates → active_changed = true → reset fires
    _ = try m.apply(.{ .buttons = 0 }, 16, 0);

    try testing.expectEqual(@as(f32, 0), m.gyro_proc.ema_x);
    try testing.expectEqual(@as(f32, 0), m.gyro_proc.accum_x);
    try testing.expectEqual(@as(f32, 0), m.stick_left.mouse_accum_x);
    try testing.expectEqual(@as(f32, 0), m.stick_right.scroll_accum);
}

test "mapper: no layer switch — processor state preserved" {
    const allocator = testing.allocator;
    const parsed = try makeMapping("", allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    m.gyro_proc.ema_x = 42.0;
    m.stick_left.mouse_accum_x = 0.6;

    _ = try m.apply(.{}, 16, 0);

    // No layer change: state must not be reset
    try testing.expectEqual(@as(f32, 42.0), m.gyro_proc.ema_x);
    try testing.expectEqual(@as(f32, 0.6), m.stick_left.mouse_accum_x);
}

test "mapper: toggle layer switch resets processors" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "fn"
        \\trigger = "Select"
        \\activation = "toggle"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const sel_idx: u6 = @intCast(@intFromEnum(ButtonId.Select));
    const sel_mask: u64 = @as(u64, 1) << sel_idx;

    // Frame 1: Select pressed (rising edge only, toggle fires on release)
    _ = try m.apply(.{ .buttons = sel_mask }, 16, 0);

    // Dirty processor state to simulate residual accumulation
    m.gyro_proc.ema_y = -200.0;
    m.last_gyro_joystick_axes.ry = -2345;
    m.stick_right.mouse_accum_y = 0.8;

    // Frame 2: Select released → toggle fires → active_changed = true → reset
    _ = try m.apply(.{ .buttons = 0 }, 16, 0);

    try testing.expectEqual(@as(f32, 0), m.gyro_proc.ema_y);
    try testing.expect(m.last_gyro_joystick_axes.ry == null);
    try testing.expectEqual(@as(f32, 0), m.stick_right.mouse_accum_y);
}

// --- REL event code and sign verification ---

test "mapper: gyro mouse REL events carry REL_X/REL_Y codes" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity_x = 1000.0
        \\sensitivity_y = 1000.0
        \\smoothing = 0.0
    , allocator);
    defer parsed.deinit();
    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // Positive gyro input → REL_X and REL_Y events with matching codes and positive values.
    const ev = try m.apply(.{ .gyro_x = 20000, .gyro_y = 20000 }, 16, 0);

    var rel_x_value: ?i32 = null;
    var rel_y_value: ?i32 = null;
    for (ev.aux.slice()) |e| switch (e) {
        .rel => |r| {
            if (r.code == REL_X) rel_x_value = r.value;
            if (r.code == REL_Y) rel_y_value = r.value;
        },
        else => {},
    };

    try testing.expect(rel_x_value != null);
    try testing.expect(rel_y_value != null);
    try testing.expect(rel_x_value.? > 0);
    try testing.expect(rel_y_value.? > 0);
}

test "mapper: gyro mouse REL sign follows gyro input sign" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[gyro]
        \\mode = "mouse"
        \\sensitivity_x = 1000.0
        \\sensitivity_y = 1000.0
        \\smoothing = 0.0
    , allocator);
    defer parsed.deinit();
    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const ev = try m.apply(.{ .gyro_x = -20000, .gyro_y = -20000 }, 16, 0);

    var rel_x_value: ?i32 = null;
    var rel_y_value: ?i32 = null;
    for (ev.aux.slice()) |e| switch (e) {
        .rel => |r| {
            if (r.code == REL_X) rel_x_value = r.value;
            if (r.code == REL_Y) rel_y_value = r.value;
        },
        else => {},
    };

    try testing.expect(rel_x_value != null);
    try testing.expect(rel_y_value != null);
    try testing.expect(rel_x_value.? < 0);
    try testing.expect(rel_y_value.? < 0);
}

test "mapper: stick scroll REL_WHEEL and REL_HWHEEL codes verified" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[stick.right]
        \\mode = "scroll"
        \\deadzone = 0
        \\sensitivity = 100.0
    , allocator);
    defer parsed.deinit();
    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // ry < 0 = stick up → REL_WHEEL > 0 (scroll up); rx > 0 → REL_HWHEEL > 0
    var wheel_value: i32 = 0;
    var hwheel_value: i32 = 0;
    for (0..30) |_| {
        const ev = try m.apply(.{ .rx = 32000, .ry = -32000 }, 16, 0);
        for (ev.aux.slice()) |e| switch (e) {
            .rel => |r| {
                if (r.code == REL_WHEEL) wheel_value += r.value;
                if (r.code == REL_HWHEEL) hwheel_value += r.value;
            },
            else => {},
        };
    }

    try testing.expect(wheel_value > 0);
    try testing.expect(hwheel_value > 0);
}

test "mapper: stick scroll positive ry gives negative REL_WHEEL values" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[stick.right]
        \\mode = "scroll"
        \\deadzone = 0
        \\sensitivity = 100.0
    , allocator);
    defer parsed.deinit();
    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    // ry > 0 = stick down → REL_WHEEL < 0 (scroll down)
    var wheel_value: i32 = 0;
    for (0..30) |_| {
        const ev = try m.apply(.{ .rx = 0, .ry = 32000 }, 16, 0);
        for (ev.aux.slice()) |e| switch (e) {
            .rel => |r| if (r.code == REL_WHEEL) {
                wheel_value += r.value;
            },
            else => {},
        };
    }

    try testing.expect(wheel_value < 0);
}

test "mapper: invalid remap target does not suppress source button" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "INVALID_TARGET_XYZ"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const events = try m.apply(.{ .buttons = @as(u64, 1) << a_idx }, 16, 0);
    // A must still pass through — bad target must not suppress the source
    try testing.expect((events.gamepad.buttons & (@as(u64, 1) << a_idx)) != 0);
}

test "mapper: trigger_threshold: lt above threshold sets LT button" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\trigger_threshold = 128
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_bit = @as(u64, 1) << @intCast(@intFromEnum(ButtonId.LT));
    const rt_bit = @as(u64, 1) << @intCast(@intFromEnum(ButtonId.RT));

    const events = try m.apply(.{ .lt = 200, .rt = 50 }, 16, 0);
    try testing.expect((events.gamepad.buttons & lt_bit) != 0);
    try testing.expect((events.gamepad.buttons & rt_bit) == 0);
}

test "mapper: trigger_threshold: null threshold does not synthesize buttons" {
    const allocator = testing.allocator;
    const parsed = try makeMapping("", allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_bit = @as(u64, 1) << @intCast(@intFromEnum(ButtonId.LT));

    const events = try m.apply(.{ .lt = 200 }, 16, 0);
    try testing.expect((events.gamepad.buttons & lt_bit) == 0);
}

test "mapper: trigger_threshold: boundary — equal to threshold does not trigger" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\trigger_threshold = 128
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_bit = @as(u64, 1) << @intCast(@intFromEnum(ButtonId.LT));

    // lt == threshold: should NOT trigger (strictly greater required)
    const e1 = try m.apply(.{ .lt = 128 }, 16, 0);
    try testing.expect((e1.gamepad.buttons & lt_bit) == 0);

    // lt == threshold + 1: should trigger
    const e2 = try m.apply(.{ .lt = 129 }, 16, 0);
    try testing.expect((e2.gamepad.buttons & lt_bit) != 0);
}

test "mapper: trigger_threshold: release clears button bit" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\trigger_threshold = 128
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_bit = @as(u64, 1) << @intCast(@intFromEnum(ButtonId.LT));

    const e1 = try m.apply(.{ .lt = 200 }, 16, 0);
    try testing.expect((e1.gamepad.buttons & lt_bit) != 0);

    const e2 = try m.apply(.{ .lt = 50 }, 16, 0);
    try testing.expect((e2.gamepad.buttons & lt_bit) == 0);
}

test "mapper: precomputed remap table has correct values after init" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "B"
        \\M1 = "KEY_F13"
        \\
        \\[[layer]]
        \\name = "aim"
        \\trigger = "LT"
        \\activation = "hold"
        \\
        \\[layer.remap]
        \\X = "disabled"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_idx: usize = @intFromEnum(ButtonId.A);
    const m1_idx: usize = @intFromEnum(ButtonId.M1);
    const x_idx: usize = @intFromEnum(ButtonId.X);

    // base remap: A -> B (gamepad_button), M1 -> KEY_F13 (key)
    const a_mask: u64 = @as(u64, 1) << @as(u6, @intCast(a_idx));
    try testing.expect(m.resolved_base.suppress & a_mask != 0);
    try testing.expect(m.resolved_base.inject[a_idx] != null);
    switch (m.resolved_base.inject[a_idx].?) {
        .gamepad_button => |dst| try testing.expectEqual(ButtonId.B, dst),
        else => return error.WrongTargetType,
    }
    const m1_mask: u64 = @as(u64, 1) << @as(u6, @intCast(m1_idx));
    try testing.expect(m.resolved_base.suppress & m1_mask != 0);
    switch (m.resolved_base.inject[m1_idx].?) {
        .key => |code| try testing.expectEqual(@as(u16, 183), code), // KEY_F13
        else => return error.WrongTargetType,
    }

    // layer remap: X -> disabled
    try testing.expectEqual(@as(usize, 1), m.resolved_layers.len);
    const x_mask: u64 = @as(u64, 1) << @as(u6, @intCast(x_idx));
    try testing.expect(m.resolved_layers[0].suppress & x_mask != 0);
    switch (m.resolved_layers[0].inject[x_idx].?) {
        .disabled => {},
        else => return error.WrongTargetType,
    }
}

test "mapper: 1000 apply frames with remap produce stable output (no per-frame string work)" {
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[remap]
        \\A = "B"
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const b_idx: u6 = @intCast(@intFromEnum(ButtonId.B));
    const a_mask: u64 = @as(u64, 1) << a_idx;
    const b_mask: u64 = @as(u64, 1) << b_idx;

    // Run 1000 frames; each must produce A suppressed and B injected.
    for (0..1000) |frame| {
        const ev = try m.apply(.{ .buttons = a_mask }, 16, @intCast(frame));
        try testing.expectEqual(@as(u64, 0), ev.gamepad.buttons & a_mask);
        try testing.expect(ev.gamepad.buttons & b_mask != 0);
    }
}

test "mapper: dual-ready ppoll — apply uses caller now_ns, tap fires at press+195ms" {
    // On a single ppoll wakeup the timerfd (promote PENDING → ACTIVE) and
    // the device fd (release) can both be ready. If apply() re-read
    // CLOCK_MONOTONIC internally after the timer handler ran, the drift would
    // push a 195ms physical tap past the 200ms hold_timeout. The caller
    // snapshots `now` once and threads it through both onTimerExpired and apply.
    const allocator = testing.allocator;
    const parsed = try makeMapping(
        \\[[layer]]
        \\name = "fps"
        \\trigger = "LT"
        \\activation = "hold"
        \\tap = "A"
        \\hold_timeout = 200
    , allocator);
    defer parsed.deinit();

    var m = try makeMapper(&parsed.value, allocator);
    defer m.deinit();

    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const a_mask: u64 = @as(u64, 1) << a_idx;

    // Frame 1: press at t=0 → PENDING
    const press_ns: i128 = 1_000_000_000;
    _ = try m.apply(.{ .buttons = lt_mask }, 16, press_ns);

    // Timer fires at t=200ms → ACTIVE
    _ = m.onLayerTimerExpired();
    try testing.expect(m.layer.tap_hold.?.layer_activated);

    // Frame 2: release observed on the same ppoll wakeup as the timer,
    // but the caller-supplied snapshot is the physical release instant
    // (t=195ms — below hold_timeout). The race-case branch must still
    // emit the tap.
    const release_ns: i128 = press_ns + 195_000_000;
    const ev_tap = try m.apply(.{ .buttons = 0 }, 16, release_ns);
    try testing.expect((ev_tap.gamepad.buttons & a_mask) != 0);
    try testing.expectEqual(a_mask, m.source_gamepad_tap_release_tokens.activeMask());

    // Immediate next frame keeps the timed tap pulse alive until timer expiry.
    const ev_mid = try m.apply(.{}, 16, release_ns + 1_000_000);
    try testing.expectEqual(a_mask, ev_mid.gamepad.buttons & a_mask);

    const ev_clear = m.onMacroTimerExpiredEvents(release_ns + GAMEPAD_TAP_RELEASE_DELAY_NS);
    try testing.expect(ev_clear.gamepad != null);
    try testing.expectEqual(@as(u64, 0), ev_clear.gamepad.?.buttons & a_mask);
}

test "mapper: timing boundary sweep — tap fires via .pending branch iff release_ns < hold_timeout_ns" {
    // 7 release_delta × 3 press bases = 21 cases.
    // Tap-fires cases (delta < 200): release while hold timer is PENDING, takes `.pending` branch.
    // Held-past-hold_timeout cases (delta >= 200): timer expires first → `.active` branch → no tap.
    const allocator = testing.allocator;

    const lt_idx: u6 = @intCast(@intFromEnum(ButtonId.LT));
    const lt_mask: u64 = @as(u64, 1) << lt_idx;
    const m1_idx: u6 = @intCast(@intFromEnum(ButtonId.M1));
    const m1_mask: u64 = @as(u64, 1) << m1_idx;
    const a_idx: u6 = @intCast(@intFromEnum(ButtonId.A));
    const a_mask: u64 = @as(u64, 1) << a_idx;
    const x_idx: u6 = @intCast(@intFromEnum(ButtonId.X));
    const x_mask: u64 = @as(u64, 1) << x_idx;

    const release_deltas_ms = [_]u64{ 1, 50, 100, 195, 199, 200, 201 };
    const press_bases: [3]i128 = .{ 0xA000_0000, 0xB000_0000, 0xC000_0000 };

    for (press_bases) |press_ns| {
        for (release_deltas_ms) |delta_ms| {
            const parsed = try makeMapping(
                \\[[layer]]
                \\name = "fps"
                \\trigger = "LT"
                \\activation = "hold"
                \\tap = "A"
                \\hold_timeout = 200
                \\
                \\[remap]
                \\M1 = "macro:hold_x"
                \\
                \\[[macro]]
                \\name = "hold_x"
                \\steps = [
                \\  { down = "X" },
                \\  { delay = 100000 },
                \\  { up = "X" },
                \\]
            , allocator);
            defer parsed.deinit();

            var m = try makeMapper(&parsed.value, allocator);
            defer m.deinit();

            // Frame A: press M1 → macro arms, X held across the long delay.
            const ev_macro = try m.apply(.{ .buttons = m1_mask }, 16, press_ns);
            try testing.expect((ev_macro.gamepad.buttons & x_mask) != 0);
            try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

            // Frame B: press LT while M1 still held → Hold PENDING entry.
            // The macro must survive (no spurious active_changed reset); with
            // the mutation re-added the reset cancels the macro and drops the X bit.
            const ev_pending = try m.apply(.{ .buttons = m1_mask | lt_mask }, 16, press_ns);
            try testing.expect((ev_pending.gamepad.buttons & x_mask) != 0);
            try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);

            const release_ns: i128 = press_ns + @as(i128, delta_ms) * 1_000_000;

            if (delta_ms < 200) {
                // Race-case: release LT while the hold timer is STILL PENDING
                // (timer never expired) → `.pending` branch must emit the tap.
                const ev_tap = try m.apply(.{ .buttons = m1_mask }, 16, release_ns);
                try testing.expect((ev_tap.gamepad.buttons & a_mask) != 0);
                // Macro state must have survived the whole race window.
                try testing.expect((ev_tap.gamepad.buttons & x_mask) != 0);
                try testing.expectEqual(@as(usize, 1), m.active_macros.items.len);
            } else {
                // Held past hold_timeout: expire the timer first → ACTIVE,
                // release takes the `.active` branch → no tap.
                _ = m.onLayerTimerExpired();
                const ev_hold = try m.apply(.{ .buttons = m1_mask }, 16, release_ns);
                try testing.expectEqual(@as(u64, 0), ev_hold.gamepad.buttons & a_mask);
            }
        }
    }
}
