#!/usr/bin/env python3
"""Generate the tiny decoder-probe clips in app/src/main/assets/probe/.

Content is desktop-like (wallpaper, windows, lots of small text) at 1920x1200, 31 frames:
one keyframe then 30 P-frames in which one window's text scrolls, like reading a document.
No B-frames. Each clip is stored in a trivial container read by DecoderProbe.java:

    magic "SDPC", u16 width, u16 height, u16 frameCount   (little-endian)
    frameCount x { u32 size, u8 flags (bit0 keyframe), size bytes }

AV1 frames are temporal units (low-overhead OBUs); HEVC/H.264 frames are Annex-B access units
with 4-byte start codes and the parameter sets in-band before the keyframe — the same formats
the Mac host streams (PROTOCOL.md).

Needs ffmpeg with libsvtav1, libx265, libx264 and Python Pillow.
"""
import os
import random
import struct
import subprocess
import sys
import tempfile

from PIL import Image, ImageDraw, ImageFont

W, H, FRAMES, FPS = 1920, 1200, 31, 60
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "app", "src", "main", "assets", "probe")
FONT = "/System/Library/Fonts/Supplemental/Verdana.ttf"


def font(size):
    try:
        return ImageFont.truetype(FONT, size)
    except OSError:
        return ImageFont.load_default()


def make_frames(tmp):
    rnd = random.Random(7)
    words = ("display stream frame codec decoder latency tablet window screen pixel buffer "
             "surface render input touch cursor scroll keyframe network packet").split()
    small, title = font(15), font(17)

    # Static desktop.
    base = Image.new("RGB", (W, H))
    d = ImageDraw.Draw(base)
    for y in range(H):  # wallpaper gradient
        d.line([(0, y), (W, y)], fill=(30 + y // 20, 60 + y // 30, 110 + y // 25))
    d.rectangle([0, 0, W, 28], fill=(236, 236, 236))  # menu bar
    for i, m in enumerate(["Finder", "File", "Edit", "View", "Go", "Window", "Help"]):
        d.text((20 + i * 80, 5), m, font=title, fill=(20, 20, 20))
    for wx, wy, ww, wh in [(60, 80, 760, 520), (900, 140, 900, 980), (120, 660, 700, 480)]:
        d.rectangle([wx, wy, wx + ww, wy + wh], fill=(250, 250, 250), outline=(160, 160, 160))
        d.rectangle([wx, wy, wx + ww, wy + 30], fill=(225, 225, 228))
        for k, c in enumerate([(255, 95, 87), (254, 188, 46), (40, 200, 64)]):
            d.ellipse([wx + 10 + k * 20, wy + 9, wx + 22 + k * 20, wy + 21], fill=c)
    for wx, wy, ww, wh in [(60, 80, 760, 520), (120, 660, 700, 480)]:
        for ly in range(wy + 45, wy + wh - 20, 20):
            line = " ".join(rnd.choice(words) for _ in range(rnd.randint(4, 11)))
            d.text((wx + 16, ly), line, font=small, fill=(40, 40, 40))

    # Tall document that scrolls inside the big window.
    doc = Image.new("RGB", (880, 3000), (255, 255, 255))
    dd = ImageDraw.Draw(doc)
    y = 10
    while y < 2980:
        if rnd.random() < 0.08:
            dd.text((10, y), "Section " + str(y // 100), font=title, fill=(10, 60, 160))
            y += 30
            continue
        line = " ".join(rnd.choice(words) for _ in range(rnd.randint(6, 13)))
        dd.text((10, y), line, font=small, fill=(30, 30, 30))
        y += 20

    for i in range(FRAMES):
        f = base.copy()
        f.paste(doc.crop((0, i * 6, 880, i * 6 + 940)), (910, 175))
        f.save(os.path.join(tmp, f"f{i:03d}.png"))


def ffmpeg(tmp, args, out):
    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-framerate", str(FPS),
           "-i", os.path.join(tmp, "f%03d.png"), "-pix_fmt", "yuv420p"] + args + [out]
    subprocess.run(cmd, check=True)
    return open(out, "rb").read()


def split_ivf(data):
    pos, frames = 32, []
    while pos + 12 <= len(data):
        size = struct.unpack_from("<I", data, pos)[0]
        frames.append(data[pos + 12:pos + 12 + size])
        pos += 12 + size
    return [(f, i == 0) for i, f in enumerate(frames)]


def split_annexb(data, h264):
    starts, i = [], data.find(b"\x00\x00\x01")
    while i != -1:
        starts.append(i)
        i = data.find(b"\x00\x00\x01", i + 3)
    starts.append(len(data))
    nals = [data[a + 3:b].rstrip(b"\x00") for a, b in zip(starts, starts[1:])]
    nal_type = (lambda n: n[0] & 0x1F) if h264 else (lambda n: (n[0] >> 1) & 0x3F)
    aud = 9 if h264 else 35
    aus, cur = [], []
    for n in nals:
        if not n:
            continue
        if nal_type(n) == aud:
            if cur:
                aus.append(cur)
            cur = []
        else:
            cur.append(n)
    if cur:
        aus.append(cur)
    is_key = (lambda t: t == 5) if h264 else (lambda t: 16 <= t <= 21)
    return [(b"".join(b"\x00\x00\x00\x01" + n for n in au), any(is_key(nal_type(n)) for n in au))
            for au in aus]


def write(name, frames):
    os.makedirs(OUT, exist_ok=True)
    path = os.path.join(OUT, name)
    with open(path, "wb") as f:
        f.write(b"SDPC" + struct.pack("<HHH", W, H, len(frames)))
        for data, key in frames:
            f.write(struct.pack("<IB", len(data), 1 if key else 0) + data)
    keys = [i for i, (_, k) in enumerate(frames) if k]
    print(f"{name}: {len(frames)} frames, keyframes {keys}, {os.path.getsize(path) // 1024} KiB")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        make_frames(tmp)
        # Same SVT-AV1 settings as the Mac host (AV1Encoder.swift): preset 10, CRF 12, low-delay
        # prediction, no hierarchy, 4x2 tiles, fast-decode 1, screen-content tools, BT.709 —
        # so the decode-speed estimate made from this clip matches real streams.
        av1 = ffmpeg(tmp, ["-c:v", "libsvtav1", "-preset", "10", "-crf", "12",
                           "-svtav1-params", "tile-columns=2:tile-rows=1:fast-decode=1:scm=1:"
                                             "hierarchical-levels=0:pred-struct=1",
                           "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
                           "-g", "600", "-f", "ivf"], os.path.join(tmp, "a.ivf"))
        write("av1.sdpc", split_ivf(av1))
        hevc = ffmpeg(tmp, ["-c:v", "libx265", "-preset", "fast", "-crf", "30", "-g", "600",
                            "-x265-params", "bframes=0:aud=1:repeat-headers=1:log-level=error",
                            "-f", "hevc"], os.path.join(tmp, "h.hevc"))
        write("hevc.sdpc", split_annexb(hevc, h264=False))
        avc = ffmpeg(tmp, ["-c:v", "libx264", "-preset", "fast", "-crf", "28", "-g", "600",
                           "-bf", "0", "-x264-params", "aud=1", "-f", "h264"], os.path.join(tmp, "a.h264"))
        write("h264.sdpc", split_annexb(avc, h264=True))
    total = sum(os.path.getsize(os.path.join(OUT, f)) for f in os.listdir(OUT))
    print(f"total {total // 1024} KiB")
    # The AV1 clip uses the Mac's CRF 12 so its decode cost is realistic; its keyframe alone is
    # ~470 KiB, which sets the budget (the APK grows by about this much).
    if total > 1400 * 1024:
        sys.exit("clips exceed the 1400 KiB budget")


if __name__ == "__main__":
    main()
