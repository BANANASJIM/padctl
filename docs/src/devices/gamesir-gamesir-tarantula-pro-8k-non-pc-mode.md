# GameSir Tarantula Pro 8K (non-PC mode)

**VID:PID** `0x3537:0x103c`

**Vendor** gamesir

## Interfaces

| ID | Class | EP IN | EP OUT |
|----|-------|-------|--------|
| 0 | hid | — | — |

## Report: `state` (37 bytes, interface 0)

Match: byte[0] = `0x43`, `0xa1`, `0xc8`

### Fields

| Name | Offset | Type | Transform |
|------|--------|------|-----------|
| `dpad` | bits[5,0,4] | `unsigned` | scale(-1, 14) |
| `accel_x` | 17 | `i16be` | — |
| `left_x` | 7 | `i16be` | — |
| `lt` | 15 | `u8` | — |
| `accel_y` | 19 | `i16be` | — |
| `accel_z` | 21 | `i16be` | — |
| `gyro_x` | 23 | `i16be` | — |
| `gyro_y` | 25 | `i16be` | — |
| `gyro_z` | 27 | `i16be` | — |
| `right_x` | 11 | `i16be` | — |
| `rt` | 16 | `u8` | — |
| `left_y` | 9 | `i16be` | negate |
| `right_y` | 13 | `i16be` | negate |

### Button Map

Source: offset 3, size 4 byte(s)

| Button | Bit Index |
|--------|-----------|
| `Capture` | 15 |
| `M2` | 23 |
| `Paddle2` | 27 |
| `M1` | 22 |
| `LM` | 30 |
| `Paddle1` | 26 |
| `B` | 1 |
| `LS` | 13 |
| `RS` | 14 |
| `X` | 3 |
| `Paddle4` | 29 |
| `LB` | 6 |
| `RB` | 7 |
| `A` | 0 |
| `Select` | 10 |
| `Home` | 12 |
| `Paddle3` | 28 |
| `Start` | 11 |
| `Y` | 4 |
| `M3` | 24 |
| `M4` | 25 |

## Output Capabilities

uinput device name: **Xbox Elite Series 2 GameSir** | VID `0x045e` | PID `0x0b00`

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
| `M2` | `BTN_TRIGGER_HAPPY2` |
| `Paddle2` | `BTN_TRIGGER_HAPPY6` |
| `M1` | `BTN_TRIGGER_HAPPY1` |
| `LM` | `BTN_TRIGGER_HAPPY9` |
| `Paddle1` | `BTN_TRIGGER_HAPPY5` |
| `B` | `BTN_EAST` |
| `LS` | `BTN_THUMBL` |
| `RS` | `BTN_THUMBR` |
| `X` | `BTN_NORTH` |
| `Paddle4` | `BTN_TRIGGER_HAPPY8` |
| `LB` | `BTN_TL` |
| `RB` | `BTN_TR` |
| `A` | `BTN_SOUTH` |
| `Select` | `BTN_SELECT` |
| `Home` | `BTN_MODE` |
| `Paddle3` | `BTN_TRIGGER_HAPPY7` |
| `Start` | `BTN_START` |
| `Y` | `BTN_WEST` |
| `M3` | `BTN_TRIGGER_HAPPY3` |
| `M4` | `BTN_TRIGGER_HAPPY4` |

