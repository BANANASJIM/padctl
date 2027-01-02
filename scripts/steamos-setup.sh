#!/usr/bin/env bash
# steamos-setup.sh — Install the latest padctl release on SteamOS / Steam Deck
#
# Downloads the prebuilt musl release. No Zig, Homebrew, compiler, or source
# checkout is required.

set -euo pipefail

MAPPING="${MAPPING:-}"
VERSION="${PADCTL_VERSION:-}"
PREFIX="${PADCTL_PREFIX:-/usr/local}"
PREFIX_EXPLICIT=false
REPO="BANANASJIM/padctl"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info() { echo -e "${BLUE}[INFO]${NC} $*"; }
ok() { echo -e "${GREEN}[OK]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mapping)
            [[ -n "${2:-}" ]] || { err "--mapping requires a name"; exit 1; }
            MAPPING="$2"; shift 2 ;;
        --version)
            [[ -n "${2:-}" ]] || { err "--version requires a tag"; exit 1; }
            VERSION="$2"; shift 2 ;;
        --prefix)
            [[ -n "${2:-}" ]] || { err "--prefix requires a path"; exit 1; }
            PREFIX="$2"; PREFIX_EXPLICIT=true; shift 2 ;;
        --help|-h)
            cat <<'USAGE'
Usage: bash steamos-setup.sh [options]

Options:
  --mapping NAME    Install and apply a mapping
  --version TAG     Install a specific release tag (default: latest)
  --prefix PATH     Install prefix (default: /usr/local, fallback: /var/usrlocal)
USAGE
            exit 0 ;;
        *)
            err "Unknown option: $1"
            exit 1 ;;
    esac
done

if [[ ! -f /usr/lib/rauc/atomic-update-keep.conf ]] &&
   ! grep -Eq "^ID=[\"']?steamos[\"']?$" /etc/os-release 2>/dev/null; then
    err "This script requires SteamOS"
    exit 1
fi

run_user_systemctl() {
    local output status
    if output="$(systemctl --user "$@" 2>&1 >/dev/null)"; then
        return 0
    else
        status=$?
    fi
    [[ "$output" == *"Failed to connect to bus"* || "$output" == *"No medium found"* ]] || return "$status"
    local uid user runtime bus
    uid="$(id -u)"; user="$(id -un)"; runtime="/run/user/$uid"; bus="$runtime/bus"
    [[ -S "$bus" ]] || return 1
    sudo -u "$user" env XDG_RUNTIME_DIR="$runtime" DBUS_SESSION_BUS_ADDRESS="unix:path=$bus" \
        systemctl --user "$@" >/dev/null 2>&1
}

stop_existing_services() {
    if run_user_systemctl is-active padctl.service; then
        run_user_systemctl stop padctl.service || warn "Could not stop existing user service"
    fi
    if [[ -e "$HOME/.config/systemd/user/padctl.service" || -L "$HOME/.config/systemd/user/padctl.service" ]]; then
        run_user_systemctl disable padctl.service >/dev/null 2>&1 || true
        rm -f "$HOME/.config/systemd/user/padctl.service" \
            "$HOME/.config/systemd/user/default.target.wants/padctl.service"
    fi
    if systemctl is-active --quiet padctl.service 2>/dev/null || systemctl is-enabled --quiet padctl.service 2>/dev/null; then
        sudo systemctl disable --now padctl.service >/dev/null 2>&1 || warn "Could not stop legacy system service"
    fi
}

ensure_user_service() {
    if sudo loginctl enable-linger "$(id -un)" >/dev/null 2>&1; then
        ok "User linger enabled"
    else
        warn "Could not enable user linger; run: sudo loginctl enable-linger $USER"
    fi
    run_user_systemctl daemon-reload || true
    run_user_systemctl enable padctl.service || warn "Could not enable user service"
    if run_user_systemctl restart padctl.service || run_user_systemctl start padctl.service; then
        return 0
    fi
    warn "Could not start padctl.service"
    return 1
}

install_user_path_link() {
    local link="$HOME/.local/bin/padctl"
    local target="$PREFIX/bin/padctl"
    local existing

    mkdir -p "$(dirname "$link")"
    if [[ -L "$link" ]]; then
        existing="$(readlink "$link")"
        if [[ "$existing" != "$target" ]]; then
            rm -f "$link"
            ln -s "$target" "$link"
        fi
    elif [[ -e "$link" ]]; then
        warn "Could not create $link: a non-symlink already exists"
        return 0
    else
        ln -s "$target" "$link"
    fi
    hash -r 2>/dev/null || true
    ok "Command link installed: $link -> $target"
}

if $PREFIX_EXPLICIT; then
    [[ "$PREFIX" != *[[:space:]]* ]] || { err "Explicit prefix cannot contain whitespace: $PREFIX"; exit 1; }
    sudo mkdir -p "$PREFIX" || { err "Could not create explicit prefix: $PREFIX"; exit 1; }
    sudo test -w "$PREFIX" || { err "Explicit prefix is not writable: $PREFIX"; exit 1; }
elif ! sudo test -w "$PREFIX"; then
    PREFIX=/var/usrlocal
    sudo mkdir -p "$PREFIX"
    sudo test -w "$PREFIX" || { err "No writable SteamOS install prefix"; exit 1; }
fi

case "$(uname -m)" in
    x86_64) ARCH=x86_64-linux-musl ;;
    aarch64|arm64) ARCH=aarch64-linux-musl ;;
    *) err "Unsupported architecture: $(uname -m)"; exit 1 ;;
esac

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

if [[ -z "$VERSION" ]]; then
    info "Resolving latest padctl release..."
    VERSION="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" |
        sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
    [[ -n "$VERSION" ]] || { err "Could not determine latest release"; exit 1; }
fi

asset="padctl-${VERSION}-${ARCH}.tar.gz"
url="https://github.com/$REPO/releases/download/$VERSION/$asset"
info "Downloading padctl $VERSION ($ARCH)..."
curl -fL --retry 3 -o "$tmpdir/$asset" "$url"
tar -xzf "$tmpdir/$asset" -C "$tmpdir"
binary="$(find "$tmpdir" -type f -path '*/bin/padctl' -print -quit)"
[[ -n "$binary" ]] || { err "Release archive contains no padctl binary"; exit 1; }

if [[ -n "$MAPPING" ]]; then
    bundle_root="$(dirname "$(dirname "$binary")")"
    mkdir -p "$bundle_root/mappings"
    info "Downloading mapping $MAPPING..."
    curl -fL --retry 3 \
        -o "$bundle_root/mappings/$MAPPING.toml" \
        "https://raw.githubusercontent.com/$REPO/$VERSION/mappings/$MAPPING.toml"
fi

stop_existing_services
install_args=(install --prefix "$PREFIX" --immutable)
[[ -n "$MAPPING" ]] && install_args+=(--mapping "$MAPPING" --force-mapping --force-binding)
info "Installing padctl to $PREFIX..."
sudo "$binary" "${install_args[@]}"
install_user_path_link
ensure_user_service || { err "padctl.service failed to start"; exit 1; }

if [[ -n "$MAPPING" ]]; then
    "$PREFIX/bin/padctl" switch "$MAPPING" >/dev/null 2>&1 || \
        warn "Could not apply $MAPPING to the current session"
fi

[[ -x "$PREFIX/bin/padctl" ]] || { err "Binary not installed"; exit 1; }
run_user_systemctl is-enabled padctl.service && ok "Service enabled"
run_user_systemctl is-active padctl.service && ok "Service running"
[[ -f /etc/udev/rules.d/60-padctl.rules ]] && ok "Udev rules installed"
[[ -f /etc/atomic-update.conf.d/padctl.conf ]] && ok "SteamOS update persistence installed"
ok "SteamOS setup complete: $PREFIX/bin/padctl"
