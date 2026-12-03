# Flydigi Vader 3 Pro (DInput/2.4G)

**VID:PID** `0x04b4:0x2412`

**Vendor** flydigi

## Interfaces

| ID | Class | EP IN | EP OUT |
|----|-------|-------|--------|
| 2 | hid | — | — |

## Report: `extended` (32 bytes, interface 2)

Match: byte[0] = `0x04`, `0xfe`

### Fields

| Name | Offset | Type | Transform |
|------|--------|------|-----------|
| `lt` | 23 | `u8` | — |
| `left_x` | 17 | `u8` | scale(-32768, 32767) |
| `rt` | 24 | `u8` | — |
| `right_x` | 21 | `u8` | scale(-32768, 32767) |
| `left_y` | 19 | `u8` | scale(-32768, 32767) |
| `right_y` | 22 | `u8` | scale(-32768, 32767) |

### Button Map

Source: offset 7, size 4 byte(s)

| Button | Bit Index |
|--------|-----------|
| `M2` | 3 |
| `Y` | 24 |
| `M1` | 2 |
| `DPadUp` | 16 |
| `DPadRight` | 17 |
| `B` | 21 |
| `DPadDown` | 18 |
| `DPadLeft` | 19 |
| `X` | 23 |
| `LS` | 30 |
| `Z` | 1 |
| `LB` | 26 |
| `Home` | 11 |
| `A` | 20 |
| `Select` | 22 |
| `C` | 0 |
| `RB` | 27 |
| `RS` | 31 |
| `Start` | 25 |
| `M4` | 5 |
| `M3` | 4 |
| `O` | 8 |

## Commands

| Name | Interface | Template |
|------|-----------|----------|
| `rumble` | 2 | `05 0f {strong:u8} {weak:u8} 00 00 00 00 00 00 00 00` |

## Output Capabilities

uinput device name: **Xbox Elite Series 2** | VID `0x045e` | PID `0x0b00`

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
| `M2` | `BTN_TRIGGER_HAPPY7` |
| `M4` | `BTN_TRIGGER_HAPPY8` |
| `M1` | `BTN_TRIGGER_HAPPY5` |
| `B` | `BTN_EAST` |
| `LS` | `BTN_THUMBL` |
| `RS` | `BTN_THUMBR` |
| `X` | `BTN_NORTH` |
| `Z` | `BTN_TRIGGER_HAPPY10` |
| `LB` | `BTN_TL` |
| `RB` | `BTN_TR` |
| `A` | `BTN_SOUTH` |
| `Select` | `BTN_SELECT` |
| `Home` | `BTN_MODE` |
| `C` | `BTN_TRIGGER_HAPPY9` |
| `Start` | `BTN_START` |
| `O` | `BTN_TRIGGER_HAPPY13` |
| `Y` | `BTN_WEST` |
| `M3` | `BTN_TRIGGER_HAPPY6` |

**Force feedback**: type=`rumble`

### Output Profiles

| Profile | Backend | Protocol | Device Name | VID | PID | Stick Range | Buttons |
|---------|---------|----------|-------------|-----|-----|-------------|---------|
| `xbox-elite2` (default) | `uinput` | `generic` | **Xbox Elite Series 2** | `0x045e` | `0x0b00` | `-32768..32767` | 18 |

