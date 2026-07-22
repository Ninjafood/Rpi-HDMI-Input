#!/usr/bin/env python3
"""
Generate an EDID for the TC358743 that pins the HDMI source to a chosen mode.

Every CSI connector this targets is 2-lane (~1.94 Gbit/s). 1080p60 needs about
2.99 Gbit/s in RGB888 or 1.99 in UYVY - both over budget - and attempting it
makes the tc358743 driver request 4 lanes, which oopses rp1-cfe. So no mode
above 1080p30 is ever advertised.

Usage: gen_edid.py <mode> [outfile]
       mode = 1080p30 | 720p60 | 720p30 | 480p60
"""
import sys

# name -> (pixel clock kHz, hact, hblank, vact, vblank, hfp, hsync, vfp, vsync, CEA VIC)
MODES = {
    "1080p30": (74250, 1920, 280, 1080, 45, 88, 44, 4, 5, 34),
    "720p60":  (74250, 1280, 370,  720, 30, 110, 40, 5, 5,  4),
    "720p30":  (37125, 1280, 370,  720, 30, 110, 40, 5, 5, 62),
    "480p60":  (27000,  720, 138,  480, 45, 16, 62, 9, 6,  3),
}
# Extra modes offered alongside the preferred one, as CEA VICs. Never 1080p60.
FALLBACK_VICS = {
    "1080p30": [4, 19, 33, 32, 17, 2],
    "720p60":  [19, 3, 18],
    "720p30":  [4, 19, 3, 18],
    "480p60":  [17, 2],
}


def dtd(pixclk_khz, hact, hbl, vact, vbl, hfp, hsync, vfp, vsync,
        hmm=1600, vmm=900, hpol=1, vpol=1):
    pc = pixclk_khz // 10  # units of 10 kHz
    return [
        pc & 0xFF, (pc >> 8) & 0xFF,
        hact & 0xFF, hbl & 0xFF, ((hact >> 8) << 4) | (hbl >> 8),
        vact & 0xFF, vbl & 0xFF, ((vact >> 8) << 4) | (vbl >> 8),
        hfp & 0xFF, hsync & 0xFF,
        ((vfp & 0x0F) << 4) | (vsync & 0x0F),
        ((hfp >> 8) << 6) | ((hsync >> 8) << 4) | ((vfp >> 4) << 2) | (vsync >> 4),
        hmm & 0xFF, vmm & 0xFF, ((hmm >> 8) << 4) | (vmm >> 8),
        0, 0,
        0x18 | (vpol << 2) | (hpol << 1),  # digital, separate sync
    ]


def string_desc(tag, text):
    body = text.encode("ascii")[:13]
    if len(body) < 13:
        body += b"\x0a"
        body += b"\x20" * (13 - len(body))
    return [0, 0, 0, tag, 0] + list(body)


def checksum(block):
    return (256 - (sum(block) % 256)) % 256


def build(mode):
    clk, hact, hbl, vact, vbl, hfp, hs, vfp, vs, vic = MODES[mode]
    preferred = dtd(clk, hact, hbl, vact, vbl, hfp, hs, vfp, vs)
    # A second DTD is optional; repeat the preferred one to keep it simple and
    # avoid advertising anything the 2-lane link cannot carry.
    second = preferred

    base = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
    base += [0x52, 0x62, 0x88, 0x88, 0x00, 0x88, 0x88, 0x88]
    base += [0x1C, 0x15, 0x01, 0x03]
    base += [0x80, 0x50, 0x2D, 0x78, 0x0A]
    base += [0x0D, 0xC9, 0xA0, 0x57, 0x47, 0x98, 0x27, 0x12, 0x48, 0x4C]
    base += [0x20, 0x00, 0x00]                 # established: 640x480p60
    base += [0x01, 0x01] * 8                   # standard timings unused
    base += preferred
    base += second
    base += string_desc(0xFC, "TC358743-HDMI")
    # Range limits sized so the preferred mode fits and 1080p60 (148.5 MHz) does not.
    hz_min, hz_max = 24, 75
    khz_min, khz_max = 15, 50
    max_clk_10mhz = 8                          # 80 MHz
    base += [0, 0, 0, 0xFD, 0, hz_min, hz_max, khz_min, khz_max,
             max_clk_10mhz, 0, 0, 0, 0, 0, 0, 0, 0]
    base += [0x01]                             # one extension block
    base += [checksum(base)]
    assert len(base) == 128, len(base)

    vics = [0x80 | vic] + FALLBACK_VICS[mode]
    vdb = [(0x02 << 5) | len(vics)] + vics
    adb = [(0x01 << 5) | 3] + [0x01, 0x07, 0x01]        # LPCM 2ch
    sadb = [(0x04 << 5) | 3] + [0x01, 0x00, 0x00]       # front L/R
    vsdb_payload = [0x03, 0x0C, 0x00, 0x10, 0x00]       # HDMI OUI, phys addr 1.0.0.0
    vsdb = [(0x03 << 5) | len(vsdb_payload)] + vsdb_payload
    data_blocks = vdb + adb + sadb + vsdb

    ext = [0x02, 0x03, 4 + len(data_blocks), 0x01 | 0x40 | 0x20 | 0x10]
    ext += data_blocks
    ext += preferred
    ext += second
    ext += [0] * (127 - len(ext))
    ext += [checksum(ext)]
    assert len(ext) == 128, len(ext)
    return base + ext


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in MODES:
        print(f"usage: {sys.argv[0]} <{'|'.join(MODES)}> [outfile]", file=sys.stderr)
        return 1
    mode = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) > 2 else f"edid-{mode}.txt"
    edid = build(mode)
    with open(out, "w") as f:
        for i in range(0, len(edid), 16):
            f.write(" ".join(f"{b:02x}" for b in edid[i:i + 16]) + "\n")
    print(f"wrote {out} ({mode}, {len(edid)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
