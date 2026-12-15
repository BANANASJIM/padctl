# Device Config Reference

Device configs are TOML files in `devices/<vendor>/<model>.toml`.

## `[device]`

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | yes | Human-readable device name |
| `vid` | integer | yes | USB vendor ID (hex literal ok: `0x054c`) |
| `pid` | integer | yes | USB product ID |
| `mode` | string | no | Device mode identifier |
| `block_kernel_drivers` | string[] | no | Kernel driver names to unbind via udev, e.g. `block_kernel_drivers = ["xpad"]`. The generated rule only detaches the kernel driver while a padctl daemon is running (its control socket exists), so a stopped daemon leaves the device to the kernel driver. When `padctl install` runs as root, it also walks `/sys/bus/usb/drivers/<driver>/unbind` for matching VID:PID pairs immediately. |

### `[[device.variant]]`

One config can answer to several VID:PIDs, for example a pad's wired and dongle
modes that differ only in USB identity. Each variant behaves as the same config
with that identity; nothing else can be overridden.

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `pid` | integer | yes | Product ID of the variant |
| `vid` | integer | no | Vendor ID; defaults to `[device].vid` |
| `name` | string | no | Name; defaults to `[device].name` |

```toml
[device]
name = "GameSir Cyclone 2 (wired)"
vid = 0x3537
pid = 0x1053

[[device.variant]]
pid = 0x100b
name = "GameSir Cyclone 2 (2.4G dongle)"
```

A duplicate VID:PID (including the `[device]` one) or a zero VID/PID is
rejected. `[output]` is shared, so configs whose `[output]` mirrors their own
PID stay separate files. Configs that differ in anything but identity are
separate files too.

### `[[device.interface]]`

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `id` | integer | yes | USB interface number |
| `class` | string | yes | `"hid"`, `"vendor"` or `"suppress"` |
| `ep_in` | integer | no | IN endpoint number |
| `ep_out` | integer | no | OUT endpoint number |

A `vendor` interface is claimed through libusb, which detaches the kernel driver
and removes its hidraw/evdev nodes. It may declare only `ep_in` (read-only:
reports, no commands or init) or only `ep_out` (write-only: commands, no
reports). A `suppress` interface is claimed only to hide its nodes.

Some firmware streams one interface only while another is being read (the
Flydigi Vader 3 in DInput mode sends nothing on IF0 unless IF2 is read too).
Declare the gating interface as well: padctl keeps reading every `hid`
interface and every `vendor` interface with `ep_in`.

#### Several configs for one VID/PID

When firmware revisions move endpoints between interfaces, add one config per
layout with the same `vid`, `pid` and `name`. padctl reads the device's USB
descriptors and binds the first config whose interfaces exist, whose `hid`
interfaces are HID class, and whose `vendor` endpoints sit on the declared
interface. Configs in `~/.config/padctl/devices` are tried before
`/etc/padctl/devices`, then the builtin ones. A user config that does not
match is skipped with a warning. `padctl doctor`
shows which file was selected and why the others were skipped.

#### Telling apart pads behind one receiver: `[device.probe]`

Some receivers report one VID/PID and USB layout whatever pad is paired
(Flydigi's V1 dongle, `04b4:2412`). When several configs match the same layout
and one declares `[device.probe]`, padctl sends that query on the interface's
hidraw node before choosing, reads the model ID from the reply, and picks the
config whose `ids` list it.

| Field | Type | Description |
|-------|------|-------------|
| `interface` | integer | Interface whose hidraw node receives the query; must be declared |
| `command` | hex string | Query bytes, report ID first |
| `reply` | `{ offset, expect }` | How to recognise the reply, like `[report.match]` |
| `reply_size` | integer, optional | Exact reply length, when other frames could match `reply` |
| `reply_exclude` | `{ offset, expect }`, optional | Frames matching this are never the reply (e.g. the input report header) |
| `id_offset` | integer | Reply byte holding the model ID |
| `ids` | integer array | Model IDs this config is for |

The query of the first matching config that declares one is used; the others
only need their `ids`. An ID is trusted once two replies agree (across retries); if the pad answered only once when retries run out, that ID is used with a warning. A user or
system config without `ids` that matches the layout keeps its priority. If the pad does not answer within about 6 s (for example
it is off) or reports an ID no config lists, padctl guesses (the first
matching config that claims nothing through libusb, else the first match) and
logs a warning saying it guessed. To pin a config for your pad regardless, copy
it to `~/.config/padctl/devices/` and remove its `ids` (with the default config
directories; a daemon started with `--config-dir` reads only that directory).

### `[device.init]`

Optional initialization sequence sent after device open.

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `commands` | string[] | no | Hex byte strings sent in order |
| `response_prefix` | integer[] | no | Expected response prefix bytes. It may be omitted when command-prefix correlation alone identifies replies. |
| `response_command_prefix_len` | integer | no | Also require the response to match the first N bytes of the command just sent. Before each correlated command, a bounded best-effort drain reduces stale-response risk; this is not a transport transaction barrier. Use this when unsolicited input reports share `response_prefix` with command replies. |
| `enable` | string | no | Hex byte string sent to activate extended mode (e.g. BT mode switch) |
| `disable` | string | no | Reserved shutdown hex command. It is parsed but the current runtime does not send it yet. |
| `interface` | integer | no | Interface to send init commands on |
| `report_size` | integer | no | Expected report size after init |
| `require_response` | bool | no | When `true`, `commands` or `enable` and at least one ACK criterion are required; failure to receive a response matching every configured criterion fails init/re-init instead of continuing. Use for devices whose input reports are valid only after an acknowledged mode switch. |
| `feature_report` | integer[] | no | HID feature report sent via `HIDIOCSFEATURE` immediately after `commands`. Encoded as a list of byte values (0–255); `byte[0]` is the report ID. |
| `keepalive` | hex string | no | Command re-sent on the init interface every `keepalive_interval_ms` after init, padded to `report_size` like other init commands. For devices that stop streaming without a heartbeat. Requires `keepalive_interval_ms`. A write failure is logged once and does not stop the device. Without `init.interface`, exactly one vendor interface with both endpoints must exist; `report_size` must be at most 64. |
| `keepalive_interval_ms` | integer | no | Keepalive period, 100–600000. Requires `keepalive`. |
| `keepalive_counter` | table `{ offset, min, max }` | no | Overwrites byte `offset` of every keepalive packet with a rolling counter: starts at `min` on the first send, increments per send, wraps `max` to `min`. `offset` must be inside the command; `0 <= min <= max <= 255` (defaults 0 and 255). Requires `keepalive`. |
| `keepalive_burst` | table `{ count, interval_ms }` | no | Sends `count` (1–16) keepalives `interval_ms` (10–1000) apart immediately after init, then continues at `keepalive_interval_ms`. Burst sends advance the counter. Requires `keepalive`. |

## `[[report]]`

Describes one incoming HID report.

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | yes | Report name (unique within device) |
| `interface` | integer | yes | Which interface this report arrives on |
| `size` | integer | yes | Report byte length |

### `[report.match]`

Disambiguates reports when multiple share an interface.

| Field | Type | Description |
|-------|------|-------------|
| `offset` | integer | Byte position to inspect |
| `expect` | integer[] | Expected bytes at that offset |

`match` is either one table or an array of them. With an array, every element must match (AND); separate `[[report]]` entries remain alternatives (OR). The array may be written inline or as `[[report.match]]` (array of tables), which is the same AND form.

```toml
# single condition
[report.match]
offset = 0
expect = [0x01]

# several conditions, all required
match = [{ offset = 0, expect = [0x10] }, { offset = 3, expect = [0x3c, 0xe0] }]
```

The array form is a `match = [...]` key written directly under `[[report]]`, before any sub-table such as `[report.fields]`. An empty array is rejected.

### `[report.fields]`

Inline table mapping field names to their layout:

```toml
[report.fields]
left_x = { offset = 1, type = "u8", transform = "scale(-32768, 32767)" }
gyro_x = { offset = 16, type = "i16le" }
battery_level = { bits = [53, 0, 4] }
```

| Field | Type | Description |
|-------|------|-------------|
| `offset` | integer | Byte offset in report |
| `type` | string | Data type (see below) |
| `bits` | integer[3] | Sub-byte extraction: `[byte_offset, bit_offset, bit_count]` |
| `transform` | string | Comma-separated transform chain |

Use `offset` + `type` for whole-byte fields. Use `bits` for sub-byte and cross-byte bit extraction.

#### Bit Fields

`bits = [byte_offset, bit_offset, bit_count]` reads `bit_count` bits starting at
`bit_offset` of the byte at `byte_offset`. Bits are numbered from the least
significant bit of each byte, and the extraction assembles up to 4 consecutive
bytes little-endian, so a field may cross byte boundaries:

```toml
[report.fields]
# 4-bit battery level packed in the low nibble of byte 53
battery_level = { bits = [53, 0, 4] }
# 10-bit trigger spanning bytes 4-5: bits 6..15 of the little-endian pair
rt = { bits = [4, 6, 10], transform = "scale(0, 255)" }
# 12-bit signed axis, sign-extended from bit 11
left_x = { bits = [2, 0, 12], type = "signed" }
```

Rules:

- `bits` and `offset` are mutually exclusive — `bits[0]` already is the byte offset.
- `bit_offset` is 0–7, `bit_count` is 1–32, and the field must span at most 4 bytes.
  The two bounds interact: `bit_offset + bit_count` must fit in those 4 bytes
  (that is, be at most 32), so `bits = [b, 7, 32]` is rejected even though each
  bound alone is satisfied.
- `type` must be omitted, `"unsigned"` (default), or `"signed"` — standard type
  strings like `"u8"` or `"i16le"` are not valid here. `"signed"` sign-extends
  the value from its top bit.

#### Field names

Field names are fixed: `left_x` `left_y` `right_x` `right_y` (also accepted as
`ax` `ay` `rx` `ry`), `lt` `rt`, `gyro_x` `gyro_y` `gyro_z`, `accel_x` `accel_y`
`accel_z`, `touch0_x` `touch0_y` `touch1_x` `touch1_y`, `touch0_active`
`touch1_active`, `battery_level`, and `dpad`. Unrecognised names are ignored.

#### `dpad` — HID hat switch

`dpad` reads a HID hat switch: a single enum value, not a bitfield. It is
decoded into the `DPadUp` / `DPadDown` / `DPadLeft` / `DPadRight` buttons, so
remapping, layers, `[dpad] mode = "arrows"` and both `[output.dpad]` types
behave exactly as they do for a device whose d-pad arrives as four bits.

| Value | Direction |
|-------|-----------|
| `0` | up |
| `1` | up + right |
| `2` | right |
| `3` | down + right |
| `4` | down |
| `5` | down + left |
| `6` | left |
| `7` | up + left |
| `8` or above | neutral (all four released) |

```toml
[report.fields]
dpad = { offset = 9, type = "u8" }
```

When the hat occupies part of a byte, declare it with `bits` instead — a hat in
the high nibble of byte 9 is `dpad = { bits = [9, 4, 4] }`.

Some firmware numbers its hat from 1 (0 neutral, 1 up, 2 up + right, ... 8 up + left).
A `scale` transform runs before the hat is decoded and computes `v * (b - a) / full_scale + a`,
so `scale(-1, 254)` on a `u8` field (or `scale(-1, 14)` on a 4-bit `bits` field) subtracts exactly 1:
neutral becomes negative, which decodes as neutral, and 1..8 become 0..7.

```toml
dpad = { bits = [5, 0, 4], transform = "scale(-1, 14)" }
```

> **Exclusive with DPad\* buttons:** a device declares its d-pad *either* as a
> `dpad` hat field *or* as `DPadUp` / `DPadDown` / `DPadLeft` / `DPadRight`
> entries in a `[report.button_group]` map — never both. A config that does both
> is rejected at load time, because two writers for the same four button bits
> have no defined merge order.

> **Same report as the buttons:** on a multi-report device, put the `dpad` field
> in the same `[[report]]` as the `[report.button_group]` it ships with. Each
> report replaces the whole button mask, so a report carrying only the hat's
> d-pad bits clears the buttons another report set, and vice versa. `padctl`
> warns at load time when it sees that layout.

#### Data Types

`u8` `i8` `u16le` `i16le` `u16be` `i16be` `u32le` `i32le` `u32be` `i32be`

#### Transform DSL

Transforms are applied left-to-right as a comma-separated chain:

| Transform | Description |
|-----------|-------------|
| `scale(min, max)` | Linearly scale the raw value to the target range |
| `negate` | Negate the value (multiply by -1) |
| `abs` | Take the absolute value |
| `clamp` | Clamp to the output axis range |
| `deadzone` | Apply deadzone filtering |

Example: `transform = "scale(-32768, 32767), negate"` — scales a u8 (0–255) to -32768..32767, then negates the result.

`scale` maps the source field's full scale onto the target range. For `negate`
and `abs`, an input equal to the source minimum saturates to the positive full
scale. The full scale comes from the declared field:

| Declaration | Full scale |
|-------------|------------|
| `type = "u8"` | 255 |
| `type = "i16le"` | 32767 |
| `bits = [b, o, n]` (unsigned) | `2^n - 1` |
| `bits = [b, o, n]`, `type = "signed"` | `2^(n-1) - 1` |

A `bits` field may carry a `transform`; the bits are extracted first (with sign
extension when `type = "signed"`), then the chain runs on the extracted integer.
So `rt = { bits = [4, 6, 10], transform = "scale(0, 255)" }` maps the raw 0–1023
range onto the full 0–255 trigger range.

> **Note:** `lt` and `rt` are 8-bit. A bit field wider than 8 bits with no
> `scale` saturates at 255, so a 10-bit trigger reaches full travel after only a
> quarter of its range — add `scale(0, 255)` to use the whole travel.

### `[report.button_group]`

Maps a contiguous byte range to named buttons via bit index.

```toml
[report.button_group]
source = { offset = 8, size = 3 }
map = { A = 5, B = 6, X = 4, Y = 7, LB = 8, RB = 9 }
```

| Field | Type | Description |
|-------|------|-------------|
| `source.offset` | integer | Starting byte offset within the report |
| `source.size` | integer | Group width in bytes; must be `1..=8` (the interpreter packs the group into a u64; values above 8 are skipped at parse time with a warning logged to stderr and the report group falls back to all buttons unmapped) |
| `map` | table | `Button = bit_index`. Bit indexes must satisfy `0 <= bit_index < size * 8`. |
| `partial` | bool | Default `false`. When `true`, this report owns only the buttons listed in `map`: every other button keeps the value an earlier report set. See below. |

Button names must be valid `ButtonId` values:

`A` `B` `X` `Y` `LB` `RB` `LT` `RT` `Start` `Select` `Home` `Capture` `LS` `RS` `DPadUp` `DPadDown` `DPadLeft` `DPadRight` `M1` `M2` `M3` `M4` `Paddle1` `Paddle2` `Paddle3` `Paddle4` `TouchPad` `Mic` `C` `Z` `LM` `RM` `O`

#### Buttons split across several reports (`partial`)

By default every report's `button_group` produces the whole button word, so a
report that does not list a button clears it. That is right when a device has
one report, or when several reports are alternative layouts of the same data
(for example USB and Bluetooth), but it makes it impossible to read some buttons
from one report and the rest from another.

Setting `partial = true` makes the report own **only** the buttons in its `map`;
the others keep the value the last report that owns them set. Any number of
reports can be partial, as long as each button is mapped in only one of them.

```toml
# Standard report: the basic buttons, as the firmware's turbo/macro engine reports them.
[[report]]
name = "standard"
interface = 0
size = 20
[report.match]
offset = 0
expect = [0x00, 0x14]
[report.button_group]
source = { offset = 2, size = 2 }
partial = true
map = { DPadUp = 0, DPadDown = 1, DPadLeft = 2, DPadRight = 3, Start = 4, Select = 5, LS = 6, RS = 7, LB = 8, RB = 9, A = 12, B = 13, X = 14, Y = 15 }

# Extended report: the extra buttons only.
[[report]]
name = "extended"
interface = 1
size = 32
[report.match]
offset = 0
expect = [0x5a, 0xa5, 0xef]
[report.button_group]
source = { offset = 11, size = 4 }
partial = true
map = { C = 16, Z = 17, M1 = 18, M2 = 19, M3 = 20, M4 = 21, LM = 22, RM = 23, O = 24 }
```

A `dpad` hat field in a `partial` report is owned by that report as well (its
four `DPad*` bits).

The validator warns when two partial reports map the same button (the two
would overwrite each other), and when a report that is **not** partial shares a
device with partial ones (it replaces the whole button word and undoes what they
set). Configs without any `partial` report are not affected.

Two partial reports that both declare a `dpad` field are warned about too, since
each owns the four `DPad*` bits.

Known limitation: when a report with a [`sequence`](#sequence) key goes stale
and is released, padctl emits one neutral state for the whole device (all
buttons, sticks, triggers and the IMU), including what other, still-live
reports set. This is meant for the whole pad disconnecting, where every report
stops together.

### `[report.checksum]`

Optional integrity check on the report.

| Field | Type | Description |
|-------|------|-------------|
| `algo` | string | `crc32` `sum8` `xor` |
| `range` | integer[2] | `[start, end]` byte range to checksum |
| `seed` | integer | Initial seed value prepended to CRC calculation (e.g. `0xa1` for DualSense BT) |
| `expect.offset` | integer | Where the checksum is stored in the report |
| `expect.type` | string | Storage type of the checksum field |

### `sequence`

Optional. Names the counter bytes of a report that change on every fresh frame. Some wireless dongles keep replaying the last frame after the pad drops out; with `sequence` set, padctl discards those repeats instead of holding the last pressed buttons.

```toml
[[report]]
name = "main"
interface = 0
size = 64
sequence = { offset = 12, size = 4 }
```

| Field | Type | Description |
|-------|------|-------------|
| `offset` | integer | First byte of the counter |
| `size` | integer | Counter length in bytes, 1 to 8; `offset + size` must fit in `size` of the report |

How it works, per report:

- The first matching report only records the counter and is dropped.
- A report whose counter bytes differ from the previous one is fresh and is processed normally.
- A report with the same counter bytes is stale and is dropped.
- If no fresh report arrives for 500 ms, whether stale repeats keep coming or the dongle goes completely silent, padctl emits one neutral state (buttons, sticks, triggers and motion zeroed, touch released, battery untouched) so nothing stays held. Fresh reports then resume normally. The 500 ms is fixed, taken from SDL's disconnect timeout; a one-shot timer covers the silent case and is only armed for devices that have a `sequence` report.

Stale reports still count as matched, so they do not trigger the "no report matched" warning. `sequence` is not applied when a WASM plugin overrides report parsing.

## `[commands.<name>]`

Output command templates (rumble, LED, adaptive triggers, etc.). Template placeholders use `{name:type}` syntax.

```toml
[commands.rumble]
interface = 3
template = "02 01 00 {weak:u8} {strong:u8} 00 ..."
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `interface` | integer | required | Physical interface used for the command |
| `template` | string | required | Output bytes with typed placeholders |
| `min_interval_ms` | integer | `10` | Minimum interval between physical PLAY writes (`1`–`1000` ms); newer queued states replace older ones |

STOP commands remain immediate so a throttled PLAY cannot leave a motor
running. Once the last successful physical state is already identical,
including zero, padctl suppresses the redundant write.

### LED Command

A device supports mapping-driven LED colour when it declares `[commands.led]` with `{r:u8}`, `{g:u8}` and `{b:u8}` placeholders. Devices without it ignore `[led]` in a mapping (one warning at load).

```toml
[commands.led]
interface = 3
template = "02 00 04 ... {r:u8} {g:u8} {b:u8} ..."
```

### Adaptive Trigger Commands

DualSense-style adaptive triggers use a naming convention of `adaptive_trigger_<mode>`:

```toml
[commands.adaptive_trigger_off]
interface = 3
template = "02 0c 00 ..."

[commands.adaptive_trigger_feedback]
interface = 3
template = "02 0c 00 ... 01 {r_position:u8} {r_strength:u8} ... 01 {l_position:u8} {l_strength:u8} ..."

[commands.adaptive_trigger_weapon]
interface = 3
template = "02 0c 00 ... 02 {r_start:u8} {r_end:u8} {r_strength:u8} ... 02 {l_start:u8} {l_end:u8} {l_strength:u8} ..."

[commands.adaptive_trigger_vibration]
interface = 3
template = "02 0c 00 ... 06 {r_position:u8} {r_amplitude:u8} {r_frequency:u8} ... 06 {l_position:u8} {l_amplitude:u8} {l_frequency:u8} ..."
```

## `[output]`

Declares the uinput device emitted by padctl.

| Field | Type | Description |
|-------|------|-------------|
| `emulate` | string | Preset emulation profile |
| `default_profile` | string | Optional name for the default `[output]` profile |
| `name` | string | uinput device name |
| `vid` | integer | Emulated vendor ID |
| `pid` | integer | Emulated product ID |

Built-in `emulate` profiles:

| Profile | VID:PID | Notes |
|---------|---------|-------|
| `xbox-360` | `045e:028e` | Standard Xbox 360 layout |
| `xbox-elite2` | `045e:0b00` | Xbox Elite Series 2 identity |
| `dualsense` | `054c:0ce6` | DualSense identity with touchpad and mic buttons |
| `dualsense-edge` | `054c:0df2` | DualSense Edge identity, high-resolution stick ranges, and `M1`-`M4` mapped to `BTN_TRIGGER_HAPPY1`-`BTN_TRIGGER_HAPPY4` |
| `switch-pro` | `057e:2009` | Nintendo Switch Pro layout |

`emulate` fills only missing `[output]` fields. Explicit `vid`, `pid`, `name`,
`[output.axes]`, or `[output.buttons]` entries remain authoritative, so a device
can use a preset identity without losing device-specific stick ranges or extra
button layout.

These profiles define the virtual gamepad identity and generic evdev/HID button
layout. They do not synthesize vendor-specific HIDAPI reports such as native
DualSense gyro, adaptive trigger, or touchpad packet formats.

For `dualsense-edge`, the preset is an output identity and layout preset. It is
useful when a client keys behavior from VID/PID and generic button layout, but
it is not a complete DualSense Edge firmware clone. If a physical controller has
higher-resolution sticks than the preset defaults, keep explicit
`[output.axes]` entries in the device TOML; explicit axis ranges override the
preset and prevent accidental precision loss.

### Output profiles

Device configs may declare named output profiles under `[output.profiles.<name>]`.
The default `[output]` remains active unless the user selects a profile in
`config.toml`:

```toml
# ~/.config/padctl/config.toml
version = 1

[[device]]
name = "Flydigi Vader 5 Pro"
default_mapping = "vader5"
output_profile = "dualsense-edge"
```

Profiles overlay the default `[output]`: fields declared by the profile replace
the default, and fields omitted by the profile inherit the default. When a
profile sets `emulate`, the preset first fills that profile's missing
VID/PID/name/buttons/axes, then the result overlays `[output]`. Unknown profile
names are ignored with a warning and the default output stays active.

Vader 5 exposes two opt-in DualSense Edge choices. List or select them without
hand-editing `config.toml`:

```sh
padctl output-profile list --device "Flydigi Vader 5 Pro"
padctl output-profile select dualsense-edge-native --device "Flydigi Vader 5 Pro"
```

| Profile | Output path | Stick range | Native features |
|---------|-------------|-------------|-----------------|
| `dualsense-edge` | generic uinput identity/layout | `-32768..32767` | no native HID protocol; preserves 16-bit stick resolution |
| `dualsense-edge-native` | wired USB DualSense Edge UHID | `0..255` | SDL HIDAPI buttons, touch, accelerometer/gyro, and compatible rumble |

The native profile uses one Edge UHID for gamepad input, two synthesized C/Z
touch contacts and click, and motion sensors; it does not create a separate IMU
companion. Vader's inherited auxiliary mouse may still coexist. The 8-bit axes
are an intentional property of the native USB report. Use `dualsense-edge` when
16-bit stick resolution matters more than native HIDAPI recognition.

The native scope is deliberately narrow: USB only. Bluetooth, private
configuration reports, audio/speaker endpoints, and adaptive triggers are not
implemented.

#### Use the Vader 5 Pro as a DualSense Edge

```sh
padctl output-profile list --device "Flydigi Vader 5 Pro"
padctl output-profile select dualsense-edge-native --device "Flydigi Vader 5 Pro"   # Steam gyro, touch, back buttons
padctl output-profile select dualsense-edge --device "Flydigi Vader 5 Pro"          # 16-bit sticks, no native features
padctl output-profile reset --device "Flydigi Vader 5 Pro"                          # back to Xbox Elite 2
```

Restart the padctl service after selecting. Set `output_profile` in
`config.toml` (or use the command above); `emulate` belongs in the device TOML
profile, not in a mapping file or the `[output]` section of a copied config.

| Profile | Transport | Gyro/accel | Paddles / extra buttons | Touchpad |
|---------|-----------|------------|-------------------------|----------|
| `dualsense-edge` | uinput (generic evdev) | no | `M1`-`M4`, `C`, `Z`, `LM`, `RM`, `O` as `BTN_TRIGGER_HAPPY*`; Steam sees a plain DualSense layout without Edge back buttons | no |
| `dualsense-edge-native` | UHID, wired USB Edge report | yes (SDL HIDAPI) | `M1`/`M2` = Fn1/Fn2, `M3`/`M4` = left/right paddle | synthesized: `C` = left touch + click, `Z` = right touch + click |

Known gaps: the Vader has no physical touchpad, so touch contacts are fixed
positions triggered by `C`/`Z`; `LM`, `RM` and `O` have no Edge equivalent in the
native report; no adaptive triggers, Bluetooth, or audio. Native sticks are
8-bit.

### `[output.axes]`

```toml
[output.axes]
left_x = { code = "ABS_X", min = -32768, max = 32767, fuzz = 16, flat = 128 }
```

### `[output.buttons]`

```toml
[output.buttons]
A = "BTN_SOUTH"
B = "BTN_EAST"
```

### `[output.dpad]`

```toml
[output.dpad]
type = "hat"   # or "buttons"
```

`hat` emits `ABS_HAT0X` / `ABS_HAT0Y`; `buttons` emits key events, which
requires `DPadUp` / `DPadDown` / `DPadLeft` / `DPadRight` entries in
`[output.buttons]`. Both forms are driven by the same DPad\* button state, so
the input side may declare its d-pad in either form (see
[`dpad` — HID hat switch](#dpad--hid-hat-switch)).

### `[output.force_feedback]`

Two backends are supported: legacy rumble via uinput (default), and HID PID
passthrough via UHID for devices whose firmware speaks the
[USB HID PID class spec](https://www.usb.org/document-library/device-class-definition-pid-10)
directly (most racing wheels).

#### Rumble (uinput, default)

```toml
[output.force_feedback]
type = "rumble"
max_effects = 16
auto_stop = true     # default; set false to disable userspace auto-stop
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `type` | string | `"rumble"` | Force-feedback type. `"rumble"` is the only legacy value. |
| `max_effects` | int | 16 | Maximum number of concurrent FF effect slots |
| `auto_stop` | bool | `true` | Enable userspace rumble auto-stop. When `true`, padctl emits a stop frame to the HID device after each effect's `replay.length` elapses — compensating for the fact that uinput does not use the kernel's `ff-memless` auto-stop timer. Set to `false` only for devices whose firmware handles auto-stop internally. |
| `backend` | string | `"uinput"` | `"uinput"` (rumble) or `"uhid"` (PID passthrough — see below). |
| `kind` | string | `"rumble"` | `"rumble"` or `"pid"`. |

For `protocol = "dualsense-edge-usb"`, `type = "rumble"` also names the
physical command used by the native compatible-rumble path. SDL HIDAPI report
`0x02` output is decoded by the UHID pump and forwarded through the same
`[commands.rumble]` formatter; it does not use uinput FF or HID PID effects.

#### HID PID passthrough (UHID, racing wheels)

For devices that already implement HID PID effects in firmware (constant
force, spring, damper, friction, sine periodic, etc.), padctl can publish a
UHID node with the device's own PID descriptor and forward `UHID_OUTPUT`
events back to the physical wheel. The kernel's `hid-pidff` driver then
exposes the standard evdev FF interface to games and SDL — no userspace
effect synthesis.

Phase 13 Wave 6 introduced this path; closes issue #82 (Moza, Logitech G-series,
Thrustmaster T-series, Fanatec ClubSport).

```toml
[output.force_feedback]
backend       = "uhid"
kind          = "pid"
clone_vid_pid = true   # publish the UHID node with the wheel's real VID/PID
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `backend` | string | `"uinput"` | Set to `"uhid"` for PID passthrough. |
| `kind` | string | `"rumble"` | Set to `"pid"` for PID passthrough. |
| `clone_vid_pid` | bool | `false` | When `true`, the emitted UHID node uses `[device].vid` / `[device].pid` so games and `hid-pidff` recognize the wheel by its real identifiers. Requires non-zero VID and PID in `[device]`. |

**Validation matrix** — the parser rejects illegal combinations at config load:

| `backend` | `kind` | Result |
|-----------|--------|--------|
| `"uinput"` | `"rumble"` | OK (default; legacy uinput rumble) |
| `"uinput"` | `"pid"` | rejected |
| `"uhid"`   | `"rumble"` | rejected |
| `"uhid"`   | `"pid"` | OK — also requires `[output.imu]` to be declared (UHID routing gate) |

`clone_vid_pid = true` requires `[device].vid` and `[device].pid` to be non-zero.

> **Kernel requirement:** the `hid-pidff` driver must be loaded, and the
> `hid-universal-pidff` quirk module is recommended for non-Logitech wheels.
> See the [Bazzite / Immutable Distros guide](immutable-install.md) for
> distro-specific notes.

### `[output.aux]`

Auxiliary output device (mouse or keyboard).

| Field | Type | Description |
|-------|------|-------------|
| `type` | string | `"mouse"` or `"keyboard"` |
| `name` | string | uinput device name |
| `keyboard` | bool | Create keyboard capability |
| `buttons` | table | Button-to-event mapping |

### `[output.touchpad]`

Touchpad output device.

| Field | Type | Description |
|-------|------|-------------|
| `name` | string | uinput device name |
| `x_min` / `x_max` | integer | X axis range |
| `y_min` / `y_max` | integer | Y axis range |
| `max_slots` | integer | Maximum multitouch slots |

### `[output.imu]`

IMU (accelerometer + gyroscope) output via a separate UHID node for generic
output protocols. When declared, padctl creates a second UHID device that
shares the same `uniq` as the primary gamepad output, enabling SDL3 to pair the
IMU sensor with the controller automatically (see PR #159). Native
`dualsense-edge-usb` is different: its single gamepad report
already carries motion sensors, and the validator rejects a companion
`[output.imu]`.

> **Validation rule:** when `[output.imu]` is present, `backend` must be `"uhid"`. The validator rejects `"uinput"` — UHID is the only supported backend for IMU output. Omitting `[output.imu]` entirely keeps the legacy uinput-primary path.

> **Distinction from `[output.aux]`:** `[output.imu]` is the gamepad's accelerometer/gyroscope UHID node; `[output.aux]` is a secondary uinput device for mouse/keyboard remapping. They serve different purposes and can coexist.

This section enables SDL3-visible sensor pairing on Steam games.

> **Force feedback limitation:** enabling `[output.imu] backend="uhid"` places the primary gamepad on the UHID backend. On current kernels, evdev force feedback is unavailable for UHID devices unless the kernel's `hid-universal-pidff` module recognises the device VID/PID — generic UHID nodes get `capabilities/ff=0`. Wine/Lutris evdev rumble will not work in this mode. Rumble via SDL or Steam (HIDAPI path) is unaffected.

| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| `backend` | string | no | `"uhid"` | Must be `"uhid"`; only legal value (validator rejects `"uinput"`) |
| `name` | string | no | — | UHID device name shown to userspace |
| `vid` | integer | no | inherits from `[device].vid` | Emulated vendor ID |
| `pid` | integer | no | inherits from `[device].pid` | Emulated product ID |
| `accel_range` | int[2] | no | `[-32768, 32767]` | Accelerometer output range `[min, max]` |
| `gyro_range` | int[2] | no | `[-32768, 32767]` | Gyroscope output range `[min, max]` |

Example:

```toml
[output.imu]
backend = "uhid"
name = "vader5_imu"
vid = 0x11ff
pid = 0x1211
accel_range = [-16384, 16384]
gyro_range = [-32768, 32767]
```

## `[wasm]`

WASM plugin for stateful/custom protocols (Phase 4+).

| Field | Type | Description |
|-------|------|-------------|
| `plugin` | string | Path to `.wasm` plugin file |

### `[wasm.overrides]`

| Field | Type | Description |
|-------|------|-------------|
| `process_report` | bool | Plugin handles report processing |
