# Shared helpers for the TC358743 HDMI-to-CSI bridge.
# Sourced by hdmi-csi-setup and hdmi-csi-watch. Not executable on its own.

# ---------------------------------------------------------------- board model
# Sets PI_MODEL (raw string) and PI_CLASS, one of:
#   pi5      - BCM2712 + RP1, rp1-cfe capture, two CSI connectors (cam0/cam1)
#   pi4      - BCM2711, unicam capture, one CSI connector
#   pi3      - BCM2837/2710, unicam, one CSI connector (incl. Zero 2 / Zero 2 W)
#   pi1      - BCM2835, unicam, one CSI connector (Zero / Zero W). Very slow.
#   unknown
detect_pi() {
    PI_MODEL=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null)
    case "$PI_MODEL" in
        *"Raspberry Pi 5"*|*"Compute Module 5"*)  PI_CLASS=pi5 ;;
        *"Raspberry Pi 4"*|*"Compute Module 4"*)  PI_CLASS=pi4 ;;
        *"Raspberry Pi 400"*)                     PI_CLASS=pi4 ;;
        *"Raspberry Pi Zero 2"*)                  PI_CLASS=pi3 ;;
        *"Raspberry Pi 3"*|*"Compute Module 3"*)  PI_CLASS=pi3 ;;
        *"Raspberry Pi 2"*)                       PI_CLASS=pi3 ;;
        *"Raspberry Pi Zero"*)                    PI_CLASS=pi1 ;;
        *"Raspberry Pi Model"*)                   PI_CLASS=pi1 ;;
        *)                                        PI_CLASS=unknown ;;
    esac
}

# Where this OS keeps config.txt. Bookworm+ moved it under /boot/firmware.
boot_config() {
    if [ -f /boot/firmware/config.txt ]; then echo /boot/firmware/config.txt
    elif [ -f /boot/config.txt ];        then echo /boot/config.txt
    else return 1; fi
}

# ------------------------------------------------------------------ discovery
# Locate the bridge. Sets SUBDEV, and on media-controller pipelines also
# MEDIA_DEV and ENTITY. Sets CAPTURE_KIND to "cfe" or "unicam".
# Returns 1 if the bridge is not present.
#
# Discovery goes through sysfs because it works on every pipeline; media-ctl is
# only consulted for the rp1-cfe graph, which needs explicit link setup.
# Device and media node numbering shifts across reboots - never hardcode it.
find_bridge() {
    SUBDEV=""; MEDIA_DEV=""; ENTITY=""; CAPTURE_KIND=""
    local s n
    for s in /sys/class/video4linux/v4l-subdev*; do
        [ -e "$s/name" ] || continue
        case "$(cat "$s/name" 2>/dev/null)" in
            tc358743*) SUBDEV="/dev/$(basename "$s")"; break ;;
        esac
    done
    [ -n "$SUBDEV" ] || return 1

    # Which capture back end is this?
    for n in /sys/class/video4linux/video*; do
        [ -e "$n/name" ] || continue
        case "$(cat "$n/name" 2>/dev/null)" in
            rp1-cfe-csi2_ch0) CAPTURE_NODE="/dev/$(basename "$n")"; CAPTURE_KIND=cfe ;;
            unicam-image)     CAPTURE_NODE="/dev/$(basename "$n")"; CAPTURE_KIND=unicam ;;
        esac
    done
    if [ -z "$CAPTURE_KIND" ]; then
        # Older unicam builds name the node differently; fall back to video0.
        CAPTURE_NODE=/dev/video0
        CAPTURE_KIND=unicam
    fi

    if [ "$CAPTURE_KIND" = cfe ]; then
        local m line
        for m in /dev/media*; do
            [ -e "$m" ] || continue
            line=$(media-ctl -d "$m" -p 2>/dev/null \
                   | grep -o 'entity [0-9]*: tc358743 [0-9a-f-]*' | head -1)
            [ -n "$line" ] || continue
            MEDIA_DEV="$m"; ENTITY=${line#*: }
            break
        done
        [ -n "$MEDIA_DEV" ] || return 1
    fi
    return 0
}

# ------------------------------------------------------------------- HDMI state
# Read the incoming signal. Sets SIG_W, SIG_H, SIG_FPS. Returns 1 if no signal.
#
# This - not power_present - is the authority on whether a source is connected.
# See bridge_powered() below.
bridge_signal() {
    [ -n "${SUBDEV:-}" ] || return 1
    local t
    t=$(v4l2-ctl -d "$SUBDEV" --query-dv-timings 2>/dev/null) || return 1
    SIG_W=$(echo "$t"  | awk '/Active width/{print $3}')
    SIG_H=$(echo "$t"  | awk '/Active height/{print $3}')
    SIG_FPS=$(echo "$t" | grep -o '([0-9.]* frames per second)' | awk '{print substr($1,2)}')
    case "${SIG_W:-0}" in ''|0) return 1 ;; esac
    return 0
}

# Whether the source is asserting +5V on the hotplug-detect pin.
#
# DO NOT use this to detect an unplug. On the Waveshare board it latches at 1
# and never drops when the cable is pulled. Kept for diagnostics only.
bridge_powered() {
    [ -n "${SUBDEV:-}" ] || return 1
    v4l2-ctl -d "$SUBDEV" --get-ctrl power_present 2>/dev/null | grep -q ': *1$'
}

# ---------------------------------------------------------------- safety guard
# Every CSI connector involved here is 2-lane (~1.94 Gbit/s at 486MHz).
# 1080p60 needs ~2.99 Gbit/s in RGB888 or ~1.99 in UYVY - both over budget.
# Exceeding it makes the tc358743 driver request 4 lanes; on rp1-cfe (kernel
# 6.18) that oopses the kernel and wedges the device until reboot. Refuse
# instead of touching STREAMON.
mode_is_safe() {
    local w=${1:-0} fps=${2:-0}
    fps=${fps%%.*}
    [ "$w" -ge 1920 ] && [ "${fps:-0}" -gt 30 ] && return 1
    return 0
}
