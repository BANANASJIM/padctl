# SInput Generic Gamepad

| VID:PID | Name |
|---------|------|
| `0x2e8a:0x10c6` | SInput Generic Gamepad |
| `0x2e8a:0x10df` | Handheld Legend ProGCC (SInput) |
| `0x2e8a:0x10dd` | Handheld Legend GC Ultimate (SInput) |
| `0x2e8a:0x10e0` | Bonziri FireBird (SInput) |
| `0x2e8a:0x10e5` | Void Gaming PS4 FireBird (SInput) |
| `0x38d2:0x1014` | Void Gaming Genesis (SInput) |

**Vendor** handheld-legend

## Interfaces

| ID | Class | EP IN | EP OUT |
|----|-------|-------|--------|
| 0 | hid | — | — |

## Report: `input` (64 bytes, interface 0)

Match: byte[0] = `0x01`

### Fields

| Name | Offset | Type | Transform |
|------|--------|------|-----------|
| `left_y` | 9 | `i16le` | — |
| `right_y` | 13 | `i16le` | — |
| `accel_x` | 23 | `i16le` | — |
| `accel_y` | 25 | `i16le` | — |
| `accel_z` | 27 | `i16le` | — |
| `gyro_x` | 29 | `i16le` | — |
| `gyro_z` | 33 | `i16le` | — |
| `gyro_y` | 31 | `i16le` | — |
| `left_x` | 7 | `i16le` | — |
| `rt` | 17 | `i16le` | scale(128, 256), clamp(0, 255) |
| `lt` | 15 | `i16le` | scale(128, 256), clamp(0, 255) |
| `right_x` | 11 | `i16le` | — |

### Button Map

Source: offset 3, size 3 byte(s)

| Button | Bit Index |
|--------|-----------|
| `Capture` | 19 |
| `Paddle2` | 15 |
| `LT` | 12 |
| `DPadUp` | 4 |
| `DPadRight` | 7 |
| `RT` | 13 |
| `Paddle1` | 14 |
| `B` | 1 |
| `DPadDown` | 5 |
| `DPadLeft` | 6 |
| `X` | 2 |
| `LS` | 8 |
| `RS` | 9 |
| `LB` | 10 |
| `A` | 0 |
| `RB` | 11 |
| `Select` | 17 |
| `Home` | 18 |
| `Paddle3` | 20 |
| `Paddle4` | 21 |
| `Start` | 16 |
| `Y` | 3 |
| `TouchPad` | 22 |

## Commands

| Name | Interface | Template |
|------|-----------|----------|
| `rumble` | 0 | `03 01 02 {strong:u8} 00 {weak:u8} 00 00 00 00 00 00 00 00 00...` |

## Output Capabilities

uinput device name: **SInput Generic Gamepad** | VID `0x2e8a` | PID `0x10c6`

### Axes

| Field | Code | Min | Max | Fuzz | Flat |
|-------|------|-----|-----|------|------|
| `lt` | `ABS_Z` | 0 | 255 | 0 | 0 |
| `left_x` | `ABS_X` | -32768 | 32767 | 16 | 128 |
| `rt` | `ABS_RZ` | 0 | 255 | 0 | 0 |
| `right_x` | `ABS_RX` | -32768 | 32767 | 16 | 128 |
| `left_y` | `ABS_Y` | -32768 | 32767 | 16 | 128 |
| `right_y` | `ABS_RY` | -32768 | 32767 | 16 | 128 |

### Buttons

| Button | Event Code |
|--------|------------|
| `Capture` | `BTN_MISC` |
| `Paddle2` | `BTN_TRIGGER_HAPPY2` |
| `LT` | `BTN_TL2` |
| `RT` | `BTN_TR2` |
| `Paddle1` | `BTN_TRIGGER_HAPPY1` |
| `B` | `BTN_EAST` |
| `LS` | `BTN_THUMBL` |
| `RS` | `BTN_THUMBR` |
| `X` | `BTN_NORTH` |
| `Paddle4` | `BTN_TRIGGER_HAPPY4` |
| `LB` | `BTN_TL` |
| `RB` | `BTN_TR` |
| `A` | `BTN_SOUTH` |
| `Select` | `BTN_SELECT` |
| `Home` | `BTN_MODE` |
| `Paddle3` | `BTN_TRIGGER_HAPPY3` |
| `Start` | `BTN_START` |
| `Y` | `BTN_WEST` |
| `TouchPad` | `BTN_TOUCH` |

**Force feedback**: type=`rumble`, max_effects=16

