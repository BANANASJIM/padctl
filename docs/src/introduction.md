# padctl

**padctl** maps gamepad HID reports to Linux uinput events using a declarative TOML device config.

## Overview

- **TOML device config** — describe report layout, field offsets, button groups, and output capabilities without writing code.
- **User mapping config** (`~/.config/padctl/`) — personal button remaps, gyro mouse, layers, and macros; separate from device configs.
- **XDG auto-discovery** — daemon finds device and mapping configs across user, system, and builtin directories automatically.
- **Runtime mapping switch** — `padctl switch <name>` swaps the active mapping without restarting the daemon.
- **Exclusive device grab** — grabs the hidraw/evdev node so the original device is hidden from other processes (games, Steam, etc.) while padctl is running.
- **Layers** — hold, toggle, and hold-toggle layers with their own remaps, gyro, stick, and d-pad modes.
- **Gyro and stick modes** — gyro mouse or gyro joystick with sensitivity, deadzone, smoothing, and curve; either stick as mouse or scroll wheel.
- **Gestures and macros** — tap / hold / double-press on one button; named key sequences bound to any button.
- **Output profiles** — devices can offer several virtual identities (for example Xbox Elite Series 2 or DualSense Edge), chosen with `padctl output-profile`.
- **Force feedback** — FF_RUMBLE passthrough from the virtual device to the physical one, with a userspace auto-stop timer (uinput does not use the kernel's ff-memless driver).
- **Multi-device and hotplug** — automatic detection with one thread per device; `SIGHUP` (`padctl reload`) re-reads configs without a restart, diffed per physical device.
- **Persistent defaults** — `~/.config/padctl/config.toml` (fallback `/etc/padctl/config.toml`) sets per-device default mappings; `padctl install --mapping <name>` writes a boot-time binding.
- **Opt-in diagnostic logging** — `padctl dump enable` turns on a rotated, size-bounded file logger covering the rumble/HID path, button input edges, gesture decisions, and virtual button output. It has no hot-path cost when disabled (the default). See [Diagnostic Logging](diagnostic-logging.md).
- **padctl doctor** — one-pass check of the daemon, service, kernel drivers, and devices, with next-step hints.
- **padctl-capture** — record HID traffic and generate a TOML skeleton automatically.
- **padctl --validate** — static config checker for CI and community contributions.
- **padctl --doc-gen** — generate device reference pages from TOML.

## Source

[https://github.com/BANANASJIM/padctl](https://github.com/BANANASJIM/padctl)
