# Razer Raiju V3 Pro (PS5 mode)

| VID:PID | Name |
|---------|------|
| `0x1532:0x1024` | Razer Raiju V3 Pro (PS5 mode) |
| `0x1532:0x1026` | Razer Raiju V3 Pro (PS5 mode, dongle) |

**Vendor** razer

## Interfaces

| ID | Class | EP IN | EP OUT |
|----|-------|-------|--------|
| 3 | hid | — | — |

## Report: `usb` (64 bytes, interface 3)

Match: byte[0] = `0x01`

### Fields

| Name | Offset | Type | Transform |
|------|--------|------|-----------|
| `dpad` | bits[8,0,4] | `unsigned` | — |
| `right_y` | 4 | `u8` | scale(-32768, 32767), negate |
| `lt` | 5 | `u8` | — |
| `touch1_contact` | 36 | `u8` | — |
| `battery_level` | bits[30,0,4] | `unsigned` | — |
| `left_x` | 1 | `u8` | scale(-32768, 32767) |
| `rt` | 6 | `u8` | — |
| `touch0_contact` | 32 | `u8` | — |
| `right_x` | 3 | `u8` | scale(-32768, 32767) |
| `left_y` | 2 | `u8` | scale(-32768, 32767), negate |

### Button Map

Source: offset 8, size 3 byte(s)

| Button | Bit Index |
|--------|-----------|
| `M2` | 21 |
| `Paddle2` | 23 |
| `M1` | 20 |
| `LT` | 10 |
| `Mic` | 18 |
| `RT` | 11 |
| `Paddle1` | 22 |
| `B` | 6 |
| `LS` | 14 |
| `RS` | 15 |
| `X` | 4 |
| `LB` | 8 |
| `RB` | 9 |
| `A` | 5 |
| `Select` | 12 |
| `Home` | 16 |
| `Start` | 13 |
| `Y` | 7 |
| `TouchPad` | 17 |

## Output Capabilities

uinput device name: **Sony DualSense** | VID `0x054c` | PID `0x0ce6`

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
| `M2` | `BTN_TRIGGER_HAPPY2` |
| `Paddle2` | `BTN_TRIGGER_HAPPY4` |
| `M1` | `BTN_TRIGGER_HAPPY1` |
| `LT` | `BTN_TL2` |
| `Mic` | `BTN_MISC` |
| `RT` | `BTN_TR2` |
| `Paddle1` | `BTN_TRIGGER_HAPPY3` |
| `B` | `BTN_EAST` |
| `LS` | `BTN_THUMBL` |
| `RS` | `BTN_THUMBR` |
| `X` | `BTN_WEST` |
| `LB` | `BTN_TL` |
| `RB` | `BTN_TR` |
| `A` | `BTN_SOUTH` |
| `Select` | `BTN_SELECT` |
| `Home` | `BTN_MODE` |
| `Start` | `BTN_START` |
| `Y` | `BTN_NORTH` |
| `TouchPad` | `BTN_TOUCH` |

