# GameSir Tarantula Pro 8K (PC mode)

**VID:PID** `0x3537:0x103d`

**Vendor** gamesir

## Interfaces

| ID | Class | EP IN | EP OUT |
|----|-------|-------|--------|
| 1 | hid | — | — |

## Report: `state` (64 bytes, interface 1)

Match: byte[0] = `0x12`

### Fields

| Name | Offset | Type | Transform |
|------|--------|------|-----------|
| `dpad` | bits[58,0,4] | `unsigned` | — |
| `right_y` | 4 | `u8` | scale(-32768, 32767) |
| `left_x` | 1 | `u8` | scale(-32768, 32767) |
| `rt` | 9 | `u8` | — |
| `right_x` | 3 | `u8` | scale(-32768, 32767) |
| `lt` | 8 | `u8` | — |
| `left_y` | 2 | `u8` | scale(-32768, 32767) |

### Button Map

Source: offset 58, size 4 byte(s)

| Button | Bit Index |
|--------|-----------|
| `Capture` | 17 |
| `M2` | 20 |
| `Paddle2` | 26 |
| `M1` | 19 |
| `RM` | 30 |
| `LM` | 29 |
| `Paddle1` | 21 |
| `B` | 6 |
| `LS` | 14 |
| `RS` | 15 |
| `X` | 4 |
| `Paddle4` | 28 |
| `LB` | 8 |
| `RB` | 9 |
| `A` | 5 |
| `Select` | 12 |
| `Home` | 16 |
| `Paddle3` | 27 |
| `Start` | 13 |
| `Y` | 7 |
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
| `RM` | `BTN_TRIGGER_HAPPY10` |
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

