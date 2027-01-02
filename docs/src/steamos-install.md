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
- User systemd service under `/etc/systemd/user/`.
- udev rules under `/etc/udev/rules.d/`.
- `uhid` and `uinput` module loading under `/etc/modules-load.d/`.
- SteamOS A/B update preservation under `/etc/atomic-update.conf.d/padctl.conf`.
- User lingering via `loginctl enable-linger` for Gaming Mode startup.

## Verify

```sh
systemctl --user status padctl.service
loginctl show-user "$USER" -p Linger
padctl status
padctl doctor
```

Expected results: `padctl.service` is enabled and active, `Linger=yes`, and the controller appears as managed by padctl.

## Uninstall

```sh
sudo padctl uninstall --immutable --prefix /usr/local --mapping vader5
```

If installation selected `/var/usrlocal`, use that prefix instead:

```sh
sudo padctl uninstall --immutable --prefix /var/usrlocal --mapping vader5
```

User mappings under `~/.config/padctl/` remain untouched.
