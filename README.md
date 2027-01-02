# padctl

**Make every button on your controller work on Linux: paddles, gyro and all. One TOML file per device.**

[![CI](https://github.com/BANANASJIM/padctl/actions/workflows/ci.yml/badge.svg)](https://github.com/BANANASJIM/padctl/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-LGPL--2.1--or--later-blue)](LICENSE)
[![Release](https://img.shields.io/github/v/release/BANANASJIM/padctl)](https://github.com/BANANASJIM/padctl/releases/latest)
[![AUR](https://img.shields.io/aur/version/padctl-bin)](https://aur.archlinux.org/packages/padctl-bin)

> Work in progress. Bug reports and feature requests are welcome: [open an issue](https://github.com/BANANASJIM/padctl/issues).

padctl is a small userspace daemon. It reads your controller's raw reports and
presents a standard virtual gamepad to Steam and games. No kernel patches, no
custom drivers.

```mermaid
flowchart LR
    pad["Your controller<br/>paddles, gyro, vendor mode"] --> padctl
    subgraph padctl
        dev["Device TOML<br/>the protocol"]
        map["Mapping TOML<br/>your preferences"]
    end
    padctl --> vpad["Virtual gamepad<br/>Xbox, DualSense, DualSense Edge<br/>or the pad's own ID"]
    padctl -.-> aux["Virtual mouse / keyboard<br/>optional"]
    vpad --> games["Steam and games"]
    aux --> games
```

<p align="center"><img src="docs/src/images/steam-elite2-paddles.png" width="640" alt="Steam controller test page showing a Flydigi Vader 5 Pro as an Xbox Elite 2 controller with paddles P1 to P4"></p>
<p align="center"><sub>A Flydigi Vader 5 Pro through padctl: Steam sees an Xbox Elite 2, back paddles included.</sub></p>

## Supported controllers

| Controller | Extra buttons | Gyro | Rumble | Touchpad | Default output |
|------------|---------------|:----:|:------:|:--------:|----------------|
| 8BitDo Ultimate | — | — | — | — | Same as controller |
| Flydigi Apex 4 (DInput / 2.4G) | M1–M4, O | — | ✓ | — | Xbox Elite Series 2 |
| Flydigi Vader 3 (DInput) | M1–M4, C, Z, O | — | — | — | Same as controller |
| Flydigi Vader 4 Pro | M1–M4 | ✓ | — | — | Same as controller |
| Flydigi Vader 5 Pro | M1–M4, LM, RM, C, Z, O | ✓ | ✓ | — | Xbox Elite Series 2; DualSense Edge profiles |
| HORI Horipad Steam | M1–M4 | ✓ | — | — | Same as controller |
| Lenovo Legion Go | M1–M3 | — | — | — | Same as controller |
| Lenovo Legion Go S | M1–M3 | — | ✓ | — | Xbox Elite Series 2 |
| Microsoft Xbox Elite Series 2 | M1–M4 | — | ✓ | — | Same as controller |
| Nintendo Switch Pro | — | — | — | — | Same as controller |
| SCUF Envision Pro V2 | M1–M4, LM, RM, C, Z, O | — | — | — | Xbox Elite Series 2 VID:PID |
| Sony DualSense | — | ✓ | ✓ | Click | Same as controller |
| Sony DualShock 4 (v1, v2) | — | ✓ | ✓ | Click | Same as controller |
| Valve Steam Deck | M1–M4 | ✓ | ✓ | ✓ | Same as controller |

Extra buttons use the names you write in a mapping file. Gyro means padctl reads
the motion sensor, so gyro mouse and gyro joystick work. Details per device:
[device reference](https://bananasjim.github.io/padctl/devices/).

### Help wanted

Contributions for any controller are welcome. Most devices need only one TOML file, no code.

<details>
<summary><b>Flydigi — 5 devices</b></summary>

| Device | Status | What helps |
|--------|--------|------------|
| Flydigi Vader 5 Pro, new firmware (IF2) | Keepalive added in v0.1.31 | Confirm input lasts past 60 s and no phantom RT ([#526](https://github.com/BANANASJIM/padctl/issues/526)) |
| Flydigi Vader 3 DInput (04b4:2412) | Config added, model ID from SDL, untested | Confirm auto-selection and paddles ([#528](https://github.com/BANANASJIM/padctl/issues/528)) |
| Flydigi Vader 3 Pro (04b4:2412) | Experimental config from SDL (model IDs 80, 81, 88), untested on hardware | Reports welcome: confirm auto-selection, buttons and paddles [#482](https://github.com/BANANASJIM/padctl/issues/482) |
| Flydigi Apex 5 (37d7:2501) | Experimental config added from SDL, untested | Needs "allow third-party" enabled in Flydigi Space Station (if acquire is refused, input stays dead with xpad blocked). Confirm the acquire init, input offsets, paddles and rumble. [Evidence](https://github.com/ValveSoftware/steam-for-linux/issues/12534) |
| Flydigi Direwolf 4 (37d7:2414) | Likely TOML only | Raw reports with M1/M2 |

</details>

<details>
<summary><b>GameSir — 5 experimental configs</b></summary>

| Device | Status | What helps |
|--------|--------|------------|
| GameSir G7 Pro Amazon (wired, 3537:10ba) | Config added, hardware-untested; needs libusb and `--config devices/gamesir/g7-pro-amazon-wired.toml` | Hardware test: heartbeat, stick direction, buttons incl. `m` ([#519](https://github.com/BANANASJIM/padctl/issues/519), [#523](https://github.com/BANANASJIM/padctl/issues/523)) |
| GameSir G7 Pro 8K (native mode, 3537:10b8) | Config added, experimental, untested on hardware — reports welcome; use `--config devices/gamesir/g7-pro-8k-native.toml` | Hardware test: mode switch, hat, stick direction, L4/R4/L5/R5. [Evidence](https://github.com/libsdl-org/SDL/blob/b0ccb9ef0fb3ee86aee690535ed232b81af776f0/src/joystick/hidapi/SDL_hidapi_gamesir.c) |
| GameSir Tarantula Pro 8K (non-PC mode, 3537:103c) | Config added, experimental, untested on hardware — reports welcome; use `--config devices/gamesir/tarantula-pro-8k-non-pc.toml` | Older firmware (bcdDevice ≤ 553, i.e. 0x0229) needs an update first, per SDL. Hardware test: does the `a2 01 00` write start the `0x43` stream, hat, stick direction, L4-L8. [Evidence](https://github.com/libsdl-org/SDL/blob/b0ccb9ef0fb3ee86aee690535ed232b81af776f0/src/joystick/hidapi/SDL_hidapi_gamesir.c) |
| GameSir Cyclone 2 (wired 3537:1053, 2.4G dongle 3537:100b, XInput mode) | Configs added, experimental, untested on hardware — reports welcome; use `--config devices/gamesir/cyclone-2-wired.toml` (covers both PIDs) | Hardware test: `lsusb -v` confirming the `0x12` stream is on interface 1, heartbeat necessity, stick direction, L4/R4/M. [Layout evidence](https://github.com/MiguelSanzBr/gamesir-cyclone2-linux/blob/24da19371d931d4b74ee6144524e7b442b63c12a/docs/PROTOCOL.md) |
| GameSir Tarantula Pro 8K (PC mode, 3537:103d) | Config added, experimental, untested on hardware — reports welcome; use `--config devices/gamesir/tarantula-pro-8k.toml` | Hardware test: heartbeat necessity, stick direction, C1-C4/T1-T3. [Evidence](https://github.com/broroeror/gamesir-linux-tools) |

</details>

<details>
<summary><b>8BitDo — 2 entries</b></summary>

| Device | Status | What helps |
|--------|--------|------------|
| 8BitDo Ultimate 2 Wireless, Ultimate 2C, Ultimate 3 | Configs added from SDL's driver, untested | Confirm buttons, paddles and report IDs; gyro is parsed but not output yet. [Evidence](https://github.com/ValveSoftware/steam-devices/issues/64) |
| 8BitDo Pro 2 / Pro 3 | Existing config for 2dc8:6003 (Pro 2 per SDL) covers basic input; extended mode (paddles, gyro) needs reading a feature report, which padctl cannot do yet | Raw reports with paddles and gyro: [#559](https://github.com/BANANASJIM/padctl/issues/559) |

</details>

<details>
<summary><b>Sony-protocol pads (Nacon, Razer) — 2 configs</b></summary>

| Device | Status | What helps |
|--------|--------|------------|
| Nacon Revolution 5 Pro (PS5 mode, 3285:0d19, 3285:0d18, 1532:0d18) | Config added (one file covers all three IDs) from SDL's PS5 driver, untested | Confirm buttons, rumble, touchpad and back buttons; HID interface 3 is inferred for all three IDs (not confirmed by a descriptor). [Evidence](https://github.com/ValveSoftware/steam-devices/issues/76) (0d19/0d17 report; no interface number) |
| Razer Raiju V3 Pro (1532:1024 / 1026), Kitsune (1532:1012), Wolverine V2 Pro PS5 (1532:100b / 100c) | Configs added (one file per model; Raiju and Wolverine cover wired and dongle) from SDL's PS5 driver, untested | Confirm buttons, back buttons and touchpad; HID interface confirmed for 100c (interface 3, [evidence](https://github.com/openrazer/openrazer/issues/2555)) and 1012 (interface 0, [evidence](https://github.com/openrazer/openrazer/issues/2978)); interface 3 is inferred for 1024, 1026 and 100b |

</details>

<details>
<summary><b>SInput gamepads — 1 experimental config</b></summary>

| Device | Status | What helps |
|--------|--------|------------|
| SInput gamepads (experimental): Handheld Legend ProGCC (2e8a:10df), GC Ultimate (2e8a:10dd), generic (2e8a:10c6); Bonziri FireBird (2e8a:10e0); Void Gaming PS4 FireBird (2e8a:10e5); Void Gaming Genesis (38d2:1014) | Configs added, experimental, untested on hardware — reports welcome; use `--config devices/handheld-legend/sinput.toml` (one file covers all six PIDs). IMU ranges need a feature-report read padctl cannot do, so gyro is parsed but not output | Hardware test: buttons, triggers, rumble, sticks. [Evidence](https://github.com/libsdl-org/SDL/blob/main/src/joystick/hidapi/SDL_hidapi_sinput.c) |

</details>

<details>
<summary><b>Other, needs protocol data — 2 entries</b></summary>

| Device | Status | What helps |
|--------|--------|------------|
| Razer Wolverine V3 Pro (PC Tournament) | Draft, needs code | Descriptors and raw reports ([#520](https://github.com/BANANASJIM/padctl/issues/520), [#522](https://github.com/BANANASJIM/padctl/issues/522)) |
| Turtle Beach Rematch, Machenike | Protocol unknown | `lsusb -v`, descriptors, raw reports |

</details>

| Device | Status | What helps |
|--------|--------|------------|
| Your controller | n/a | Open an issue with `lsusb -v`, the report descriptor and a capture |

Devices that need stateful handshakes, rolling counters or encryption need a WASM plugin or code. Handhelds are better served by hhd or InputPlumber.

### Using an AI agent

If you use an AI agent, point it at the agent guide:

```
Read https://bananasjim.github.io/padctl/contributing/agent-guide.html and help me add my controller to padctl.
```

## Install

<details>
<summary><b>Arch Linux (AUR)</b></summary>

```sh
yay -S padctl-bin   # prebuilt binary
yay -S padctl-git   # build from source
```

Switching from a source install? Run `sudo padctl uninstall --prefix /usr --no-immutable` first so pacman can own the files.

</details>

<details>
<summary><b>Debian / Ubuntu</b></summary>

```sh
curl -fLO https://github.com/BANANASJIM/padctl/releases/latest/download/padctl_amd64.deb   # or padctl_arm64.deb
sudo dpkg -i padctl_amd64.deb
systemctl --user daemon-reload
systemctl --user enable --now padctl.service
sudo udevadm control --reload-rules
```

For the Vader 5 Pro (its config unbinds the kernel driver), unplug and replug the controller after the service starts.

</details>

<details>
<summary><b>Bazzite / immutable distros</b></summary>

```sh
curl -fsSL https://raw.githubusercontent.com/BANANASJIM/padctl/main/scripts/bazzite-setup.sh \
  | bash -s -- --mapping vader5
```

Replace `vader5` with your mapping, or drop `--mapping`. See the [Bazzite install guide](https://bananasjim.github.io/padctl/immutable-install.html).

</details>

<details>
<summary><b>SteamOS / Steam Deck</b></summary>

```sh
curl -fsSL https://raw.githubusercontent.com/BANANASJIM/padctl/main/scripts/steamos-setup.sh \
  | bash -s -- --mapping vader5
```

This downloads the latest prebuilt release. See the [SteamOS install guide](https://bananasjim.github.io/padctl/steamos-install.html).

</details>

<details>
<summary><b>From source</b></summary>

Needs Zig 0.15+ and libusb-1.0.

```sh
git clone https://github.com/BANANASJIM/padctl && cd padctl
zig build -Doptimize=ReleaseSafe      # or: ./scripts/padctl-docker build
sudo ./zig-out/bin/padctl install     # binary, udev rules, user service
```

Build issues and options: [getting started](https://bananasjim.github.io/padctl/getting-started.html).

</details>

Then check that it works:

```sh
padctl status    # daemon state and active devices
padctl doctor    # if something is off: checks service, devices, drivers
```

## What you can do

Mapping files live in `~/.config/padctl/mappings/`. Create one with
`padctl config init`, then apply it with `padctl switch <name>`. Every file is
checked before it is used, and a typo tells you what you probably meant:

<p align="center"><img src="docs/src/images/validate-demo.gif" width="720" alt="Terminal: padctl --validate accepts a mapping file and suggests KEY_R for the typo KEY_RR"></p>

**Paddles to keyboard keys.** Back buttons send keys or mouse buttons.

```toml
[remap]
M1 = "KEY_R"
M2 = "KEY_F"
M3 = "mouse_side"
M4 = "disabled"
```

<details>
<summary><b>Gyro mouse while a button is held</b></summary>

Aim with the controller while you hold RB.

```toml
[gyro]
mode = "mouse"
activate = "hold_RB"
sensitivity = 2.0
smoothing = 0.4
invert_y = true
```

</details>

<details>
<summary><b>A layer</b></summary>

Press Select to switch the face buttons to F1–F4; press it again to switch back.

```toml
[[layer]]
name = "fn"
trigger = "Select"
activation = "toggle"

[layer.remap]
A = "KEY_F1"
B = "KEY_F2"
X = "KEY_F3"
Y = "KEY_F4"
```

</details>

<details>
<summary><b>Sticks as mouse and scroll wheel</b></summary>

Use the desktop from the couch.

```toml
[stick.left]
mode = "scroll"
suppress_gamepad = true

[stick.right]
mode = "mouse"
sensitivity = 2.5
suppress_gamepad = true

[remap]
A = "mouse_left"
B = "mouse_right"
```

</details>

<details>
<summary><b>Switch profiles</b></summary>

Change the active mapping without restarting.

```sh
padctl list-mappings
padctl switch fps              # remembered for your user
padctl switch fps --persist    # also survives reboot (uses sudo)
```

</details>

<details>
<summary><b>Change what games see</b></summary>

Some devices offer other output profiles. On a wired Vader 5 Pro, `dualsense-edge-native` gives Steam a DualSense Edge with gyro and back paddles.

```sh
padctl output-profile list --device "Flydigi Vader 5 Pro"
padctl output-profile select dualsense-edge-native --device "Flydigi Vader 5 Pro"
```

</details>

More: [mapping guide](https://bananasjim.github.io/padctl/mapping-guide.html) (tap/hold, macros, gyro joystick, adaptive triggers).

## How it works

Each controller has a **device TOML** that describes its USB/HID protocol: report
layout, buttons, gyro, rumble commands and the virtual device to create. Your
**mapping TOML** holds personal choices: remaps, layers, gyro and stick modes,
macros. padctl grabs the physical device so games see only the virtual one, and
handles hotplug and config reloads while running. Adding a controller usually
means writing one device TOML, with no code.

## Troubleshooting

Start with `padctl doctor` and include its output in bug reports. For harder
bugs, record a log:

```sh
padctl dump enable                          # turn logging on
# reproduce the problem
padctl dump export --period 30m -o bug.log  # attach bug.log to the issue
```

- **`padctl status` cannot connect.** Run `systemctl --user enable --now padctl.service`. For boot before login, run `sudo loginctl enable-linger $USER`.
- **Permission denied on `hidraw`, `uinput` or `uhid`.** Run `sudo udevadm control --reload-rules && sudo udevadm trigger`, restart the service, replug.
- **Controller seen but no config matched.** `padctl doctor` lists the device configs it found. If yours is missing, see [Help wanted](#help-wanted).
- **Games still see the original controller.** Replug after the service starts. For source installs, re-run `sudo padctl install`.

More: [troubleshooting guide](https://bananasjim.github.io/padctl/troubleshooting.html).

## Documentation

- [Getting started](https://bananasjim.github.io/padctl/getting-started.html) (install details, CLI reference, services)
- [Mapping guide](https://bananasjim.github.io/padctl/mapping-guide.html) and [mapping config reference](https://bananasjim.github.io/padctl/mapping-config.html)
- [Device config reference](https://bananasjim.github.io/padctl/device-config.html)
- [Supported devices](https://bananasjim.github.io/padctl/devices/)
- [Full documentation](https://bananasjim.github.io/padctl/)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) and the [contributing docs](https://bananasjim.github.io/padctl/contributing/), including the [agent guide](https://bananasjim.github.io/padctl/contributing/agent-guide.html) and [architecture](https://bananasjim.github.io/padctl/contributing/architecture.html).

## License

LGPL-2.1-or-later. See [LICENSE](LICENSE).
