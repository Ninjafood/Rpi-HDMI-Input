# hdmi-csi-viewer

Auto-open a live window whenever HDMI is plugged into a Waveshare (or similar)
**TC358743** HDMI-to-CSI bridge on a Raspberry Pi.

```bash
sudo ./install.sh
sudo reboot          # only needed the first time, to load the overlay
```

Plug in HDMI and a window opens. Unplug and it closes. Close the window
yourself and it stays closed until you replug.

## Why an installer is needed at all

The TC358743 is **not** covered by `camera_auto_detect` — it has no EEPROM for
the firmware to identify, so without an explicit `dtoverlay` line it is
completely invisible. That is the single most common reason "the board doesn't
work".

## What it does

1. Detects the Pi model and picks the right overlay and capture mode.
2. Installs the overlay into `config.txt` (backing it up first).
3. Generates an EDID that pins the source to a mode the board can carry.
4. Installs the pipeline setup script and the hotplug watcher.
5. Enables a `systemd --user` service so it starts at boot.

## Board support

| Board | Class | Capture driver | Overlay | Default mode |
|---|---|---|---|---|
| Pi 5, CM5 | `pi5` | `rp1-cfe` | `tc358743,cam0` + `,cam1` | 1080p30 |
| Pi 4, Pi 400, CM4 | `pi4` | `unicam` | `tc358743` | 1080p30 |
| Pi 3, Zero 2, Zero 2 W | `pi3` | `unicam` | `tc358743` | 720p30 |
| Zero, Zero W | `pi1` | `unicam` | `tc358743` | 480p60 |

The Pi 5 has two CSI connectors, so the overlay is loaded on both and whichever
one you used is found automatically. Everything else has a single connector.

Override with `--mode`:

```bash
sudo ./install.sh --mode 720p60
```

Valid modes: `1080p30`, `720p60`, `720p30`, `480p60`.

**Only the Pi 5 path has been tested on real hardware.** The `unicam` path for
Pi 4 and older is written from the documented driver differences and should be
treated as untested.

## The 1080p60 problem

Every CSI connector involved is **2-lane**, giving about **1.94 Gbit/s**.

| Mode | Bandwidth | Fits? |
|---|---|---|
| 1080p60 RGB888 | 2.99 Gbit/s | no |
| 1080p60 UYVY | 1.99 Gbit/s | no (just over) |
| 1080p30 UYVY | 0.99 Gbit/s | yes |
| 720p60 UYVY | 0.88 Gbit/s | yes |

Exceeding it makes the tc358743 driver request 4 lanes. On `rp1-cfe`
(kernel 6.18) that **oopses the kernel** and leaves an unkillable process —
only a reboot clears it. So:

- The generated EDID never advertises 1080p60.
- `hdmi-csi-setup` refuses any mode over budget rather than touching `STREAMON`.

**Never run `v4l2-ctl --set-edid type=hdmi`** — that built-in preset advertises
1080p60 and will trigger the oops.

## Things that will waste your time

- **VLC needs an explicit `--vout`.** Its auto-selected output does a broken
  YUV→RGB conversion on labwc and renders everything green and magenta. The
  watcher always names one (`gles2` on Wayland, `xcb_xv` on X11).
- **Feed VLC UYVY, never RGB.** VLC 3.x has no distinct BGR24 fourcc, and the
  hardware always emits B,G,R, so any 24-bit RGB format comes out with red and
  blue swapped.
- **`power_present` is useless for unplug detection.** It latches at 1 and never
  drops. Use `--query-dv-timings`, which reports `Link has been severed`.
- **Only frame 0 after `STREAMON` is partially filled.** Don't judge a capture
  format from a single frame.
- **`v4l2-ctl --set-subdev-fmt` is documented test-only** and silently no-ops.
  Use `media-ctl -V`.
- **`rpicam-hello` always says "No cameras available"** — expected. The chip
  outputs YUV/RGB, not Bayer, so libcamera ignores it. Not a fault.
- Media and video node numbering **shifts across reboots**; everything here
  discovers them at runtime.

## Latency

Roughly 80–100 ms at 1080p30. The floor is about 25–35 ms and is structural:
whole-frame DMA (33 ms at 30fps), display refresh (8–16 ms), and the source's
own frame rate. `--mode 720p60` roughly halves it. Single-digit milliseconds is
not achievable through any capture pipeline — use an HDMI splitter if you need
a genuinely lag-free view alongside capture.

## Commands

```bash
systemctl --user status hdmi-csi-view    # state and recent log
systemctl --user restart hdmi-csi-view   # force a reopen (clears the close latch)
systemctl --user stop hdmi-csi-view      # turn it off for now
hdmi-csi-setup                           # configure the pipeline by hand
hdmi-csi-setup -q                        # print just the capture node path
```

The user journal is not persistent on Raspberry Pi OS, so `journalctl --user`
finds nothing — read the log through `systemctl --user status`.

Capture without the viewer:

```bash
ffmpeg -f v4l2 -input_format uyvy422 -video_size 1920x1080 -framerate 30 \
       -i "$(hdmi-csi-setup -q)" -c:v libx264 out.mp4
```

## Uninstall

```bash
sudo ./uninstall.sh              # remove files and service
sudo ./uninstall.sh --overlay    # also strip the dtoverlay lines
```
