#!/usr/bin/env bash
# Remove the TC358743 HDMI-to-CSI auto-viewer.
# Leaves config.txt alone unless --overlay is given; a backup is made either way.
#
#   sudo ./uninstall.sh [--overlay]

set -euo pipefail
REMOVE_OVERLAY=0
[ "${1:-}" = "--overlay" ] && REMOVE_OVERLAY=1
[ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }

TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || true)}"
TARGET_HOME=$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)

if [ -n "$TARGET_USER" ] && [ -n "$TARGET_HOME" ]; then
    say "Removing user service"
    sudo -u "$TARGET_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$TARGET_USER")" \
        systemctl --user disable --now hdmi-csi-view.service 2>/dev/null || true
    rm -f "$TARGET_HOME/.config/systemd/user/hdmi-csi-view.service"
fi

say "Removing installed files"
rm -f /usr/local/bin/hdmi-csi-setup /usr/local/bin/hdmi-csi-watch
rm -f /usr/local/lib/hdmi-csi-common.sh
rm -f /usr/local/share/tc358743-edid.txt
rm -rf /usr/local/share/hdmi-csi

if [ "$REMOVE_OVERLAY" -eq 1 ]; then
    for CONFIG in /boot/firmware/config.txt /boot/config.txt; do
        [ -f "$CONFIG" ] || continue
        if grep -q '^dtoverlay=tc358743' "$CONFIG"; then
            BACKUP="$CONFIG.bak.$(date +%Y%m%d-%H%M%S)"
            say "Backing up $CONFIG -> $BACKUP"
            cp -a "$CONFIG" "$BACKUP"
            sed -i '/^dtoverlay=tc358743/d' "$CONFIG"
            sed -i '/TC358743 HDMI-to-CSI bridge (added by hdmi-csi-viewer installer)/d' "$CONFIG"
            sed -i '/Not covered by camera_auto_detect/d' "$CONFIG"
            say "Removed the overlay from $CONFIG (reboot to take effect)"
        fi
    done
else
    say "Left config.txt untouched (pass --overlay to remove the dtoverlay lines)"
fi

say "Done."
