#!/usr/bin/env bash
# Installer for the TC358743 HDMI-to-CSI auto-viewer.
#
# Detects the Raspberry Pi model, writes the right device tree overlay, picks a
# capture mode the board can actually keep up with, and installs a user service
# that opens a window whenever HDMI is plugged in.
#
#   sudo ./install.sh              # detect and install
#   sudo ./install.sh --mode 720p60
#   sudo ./install.sh --no-service # files and overlay only, no auto-viewer
#   sudo ./install.sh --dry-run

set -euo pipefail
SRC=$(cd "$(dirname "$0")" && pwd)

MODE=""; DRY=0; WANT_SERVICE=1
while [ $# -gt 0 ]; do
    case "$1" in
        --mode) MODE="${2:-}"; shift 2 ;;
        --no-service) WANT_SERVICE=0; shift ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 1 ;;
    esac
done

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
run()  { if [ "$DRY" -eq 1 ]; then echo "  [dry-run] $*"; else "$@"; fi; }

[ "$(id -u)" -eq 0 ] || die "run with sudo"

# The user who will actually run the desktop session. sudo preserves this.
TARGET_USER="${SUDO_USER:-}"
[ -n "$TARGET_USER" ] || TARGET_USER=$(logname 2>/dev/null || true)
TARGET_HOME=$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)

# ------------------------------------------------------------------ detection
. "$SRC/lib/hdmi-csi-common.sh"
detect_pi
say "Board:  ${PI_MODEL:-unknown}  (class: $PI_CLASS)"
[ "$PI_CLASS" = unknown ] && warn "unrecognised board - assuming a single CSI connector"

CONFIG=$(boot_config) || die "no config.txt found in /boot/firmware or /boot"
say "Config: $CONFIG"

# Overlay lines. The Pi 5 has two CSI connectors and needs the port named;
# everything else has a single connector driven by unicam.
case "$PI_CLASS" in
    pi5) OVERLAYS=("dtoverlay=tc358743,cam0" "dtoverlay=tc358743,cam1") ;;
    *)   OVERLAYS=("dtoverlay=tc358743") ;;
esac

# Default capture mode by how much the board can realistically push. Every
# board here is limited to 1080p30 by the 2-lane CSI budget; the weaker ones
# are limited further by how fast they can display the frames.
if [ -z "$MODE" ]; then
    case "$PI_CLASS" in
        pi5|pi4) MODE=1080p30 ;;
        pi3)     MODE=720p30  ;;   # Zero 2 / Zero 2 W / Pi 3
        pi1)     MODE=480p60  ;;   # Zero / Zero W - very limited
        *)       MODE=720p30  ;;
    esac
fi
grep -q "\"$MODE\"" "$SRC/share/gen_edid.py" || die "unknown mode: $MODE"
say "Mode:   $MODE"
case "$PI_CLASS" in
    pi1) warn "Zero / Zero W is a single-core ARM11. Live 1080p display is not realistic; even $MODE may stutter." ;;
    pi3) warn "Zero 2 / Pi 3 class: $MODE chosen for headroom. Try --mode 720p60 if it keeps up." ;;
esac

# ---------------------------------------------------------------- dependencies
MISSING=()
for c in v4l2-ctl media-ctl vlc python3; do
    command -v "$c" >/dev/null 2>&1 || MISSING+=("$c")
done
if [ ${#MISSING[@]} -gt 0 ]; then
    say "Installing dependencies: ${MISSING[*]}"
    PKGS=()
    for c in "${MISSING[@]}"; do
        case "$c" in
            v4l2-ctl|media-ctl) PKGS+=(v4l-utils) ;;
            vlc)                PKGS+=(vlc) ;;
            python3)            PKGS+=(python3) ;;
        esac
    done
    # IPv6 to the Debian mirrors fails on some networks; force IPv4.
    run apt-get -o Acquire::ForceIPv4=true update -qq || warn "apt update failed; continuing"
    run apt-get -o Acquire::ForceIPv4=true install -y "${PKGS[@]}" \
        || die "failed to install: ${PKGS[*]}"
fi

# --------------------------------------------------------------------- overlay
BACKUP="$CONFIG.bak.$(date +%Y%m%d-%H%M%S)"
NEED_REBOOT=0
for line in "${OVERLAYS[@]}"; do
    if grep -qxF "$line" "$CONFIG"; then
        say "Overlay already present: $line"
    else
        if [ "$NEED_REBOOT" -eq 0 ]; then
            say "Backing up $CONFIG -> $BACKUP"
            run cp -a "$CONFIG" "$BACKUP"
            if [ "$DRY" -eq 0 ]; then
                {
                    echo ""
                    echo "# TC358743 HDMI-to-CSI bridge (added by hdmi-csi-viewer installer)."
                    echo "# Not covered by camera_auto_detect - the chip has no EEPROM to identify."
                } >> "$CONFIG"
            fi
        fi
        say "Adding overlay: $line"
        [ "$DRY" -eq 0 ] && echo "$line" >> "$CONFIG"
        NEED_REBOOT=1
    fi
done

# ----------------------------------------------------------------------- files
say "Installing files"
run install -D -m 0644 "$SRC/lib/hdmi-csi-common.sh" /usr/local/lib/hdmi-csi-common.sh
run install -D -m 0755 "$SRC/bin/hdmi-csi-setup"     /usr/local/bin/hdmi-csi-setup
run install -D -m 0755 "$SRC/bin/hdmi-csi-watch"     /usr/local/bin/hdmi-csi-watch
run install -D -m 0755 "$SRC/share/gen_edid.py"      /usr/local/share/hdmi-csi/gen_edid.py

say "Generating EDID for $MODE"
if [ "$DRY" -eq 0 ]; then
    tmp=$(mktemp -d)
    python3 "$SRC/share/gen_edid.py" "$MODE" "$tmp/edid.txt" >/dev/null \
        || die "EDID generation failed"
    install -D -m 0644 "$tmp/edid.txt" /usr/local/share/tc358743-edid.txt
    rm -rf "$tmp"
else
    echo "  [dry-run] python3 gen_edid.py $MODE -> /usr/local/share/tc358743-edid.txt"
fi

# --------------------------------------------------------------------- service
if [ "$WANT_SERVICE" -eq 1 ]; then
    if [ -z "$TARGET_USER" ] || [ -z "$TARGET_HOME" ]; then
        warn "could not determine the desktop user; skipping the auto-viewer service"
    else
        UNIT_DIR="$TARGET_HOME/.config/systemd/user"
        say "Installing user service for $TARGET_USER"
        run install -d -o "$TARGET_USER" -g "$TARGET_USER" "$UNIT_DIR"
        run install -o "$TARGET_USER" -g "$TARGET_USER" -m 0644 \
            "$SRC/systemd/hdmi-csi-view.service" "$UNIT_DIR/hdmi-csi-view.service"
        # Let the user manager start at boot rather than at first login.
        run loginctl enable-linger "$TARGET_USER"
        if [ "$DRY" -eq 0 ]; then
            sudo -u "$TARGET_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$TARGET_USER")" \
                systemctl --user daemon-reload 2>/dev/null || true
            sudo -u "$TARGET_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$TARGET_USER")" \
                systemctl --user enable hdmi-csi-view.service 2>/dev/null \
                || warn "could not enable the service now; it will start at next login"
        fi
    fi
fi

echo
say "Done."
if [ "$NEED_REBOOT" -eq 1 ]; then
    echo "  A reboot is required to load the device tree overlay."
    echo "  After rebooting, plug in HDMI and a window should open."
else
    echo "  Overlay was already configured. Plug in HDMI and a window should open."
    echo "  If the service was just installed, start it with:"
    echo "    systemctl --user start hdmi-csi-view"
fi
echo "  Check state:  systemctl --user status hdmi-csi-view"
echo "  Manual setup: hdmi-csi-setup"
echo "  Change mode:  sudo $0 --mode 720p60"
