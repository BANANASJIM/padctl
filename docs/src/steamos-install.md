# Installing padctl on SteamOS / Steam Deck

Steam Deck installation uses the latest prebuilt release. It does not install Homebrew, Zig, libusb development packages, or rebuild padctl locally.

## Quick Install

```sh
curl -fsSL https://raw.githubusercontent.com/BANANASJIM/padctl/main/scripts/steamos-setup.sh \
  | bash -s -- --mapping vader5
```

Replace `vader5` with your mapping, or omit `--mapping`. The script detects the Deck architecture, downloads the matching latest musl release, installs immutable-system files, enables Gaming Mode startup, and verifies the service.

Install a specific release:

```sh
curl -fsSL https://raw.githubusercontent.com/BANANASJIM/padctl/main/scripts/steamos-setup.sh \
  | bash -s -- --version v0.1.35 --mapping vader5
```

## What It Installs

- Prebuilt `padctl` release under `/usr/local` or `/var/usrlocal` when `/usr/local` is read-only.
- User command link at `~/.local/bin/padctl`, pointing to the installed binary.
- User systemd service under `/etc/systemd/user/`.
- udev rules under `/etc/udev/rules.d/`.
- `uhid` and `uinput` module loading under `/etc/modules-load.d/`.
- SteamOS A/B update preservation under `/etc/atomic-update.conf.d/padctl.conf`.
- User lingering via `loginctl enable-linger` for Gaming Mode startup.

## Verify

```sh
loginctl show-user "$USER" -p Linger
padctl status
padctl doctor
```

Expected results: `padctl.service` is enabled and active, `Linger=yes`, and the controller appears as managed by padctl.

If `/usr/local` was read-only and the installer used `/var/usrlocal`, use the full binary path:

```sh
loginctl show-user "$USER" -p Linger
padctl status
padctl doctor
```

The installer creates `~/.local/bin/padctl`. If `padctl` is not found in an
already-open shell, run `hash -r` or open a new terminal. The full path remains
available as a fallback.

Device configs are searched with user priority:

```text
~/.config/padctl/devices/
/etc/padctl/devices/
/var/usrlocal/share/padctl/devices/
```

The daemon service uses this same search order, so files under
`~/.config/padctl/devices/` override packaged device configs after a reload.

## Uninstall

```sh
sudo /usr/local/bin/padctl uninstall --immutable --prefix /usr/local
```

If installation selected `/var/usrlocal`, use that prefix instead:

```sh
sudo /var/usrlocal/bin/padctl uninstall --immutable --prefix /var/usrlocal
```

Add `--mapping <name>` to either uninstall command when removing that system mapping.
The installer-managed `~/.local/bin/padctl` symlink is removed when it points to
the uninstalled prefix. Other user files under `~/.local` remain untouched.
User mappings under `~/.config/padctl/` remain untouched.
