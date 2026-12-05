#!/usr/bin/env python3
"""Render the 1024x1024 app icon: a terminal prompt `›_` on VISION-Ping blue.

Pure standard library. Draws at 2x and downsamples for antialiasing.
Usage:  python3 scripts/make_icon.py
"""

import math
import struct
import zlib
from pathlib import Path

out = Path(__file__).resolve().parent.parent / "App" / "Resources" / "Assets.xcassets" / "AppIcon.appiconset" / "icon-1024.png"
SIZE, SS = 1024, 2
W = SIZE * SS
PAGE, DEEP, INK, YELLOW = (0x1B, 0x3B, 0x8F), (0x14, 0x30, 0x7A), (0xF4, 0xF7, 0xFF), (0xFF, 0xE2, 0x7A)
px = bytearray(PAGE * (W * W))


def put(x, y, c, a=1.0):
    if 0 <= x < W and 0 <= y < W:
        i = (y * W + x) * 3
        for k in range(3):
            px[i + k] = int(px[i + k] * (1 - a) + c[k] * a + 0.5)


def capsule(x0, y0, x1, y1, r, c, a=1.0):
    """Thick line with round ends."""
    minx, maxx = int(min(x0, x1) - r), int(max(x0, x1) + r)
    miny, maxy = int(min(y0, y1) - r), int(max(y0, y1) + r)
    dx, dy = x1 - x0, y1 - y0
    ll = dx * dx + dy * dy or 1
    for y in range(miny, maxy + 1):
        for x in range(minx, maxx + 1):
            t = max(0, min(1, ((x - x0) * dx + (y - y0) * dy) / ll))
            if (x - x0 - t * dx) ** 2 + (y - y0 - t * dy) ** 2 <= r * r:
                put(x, y, c, a)


def ring(cx, cy, r, width, c, a):
    for y in range(int(cy - r - width), int(cy + r + width) + 1):
        for x in range(int(cx - r - width), int(cx + r + width) + 1):
            if abs(math.hypot(x - cx, y - cy) - r) <= width / 2:
                put(x, y, c, a)


def main():
    c = W / 2
    # Faint globe rings behind, a nod to VISION-Ping and Vpin.
    for k, r in enumerate((0.40, 0.30, 0.20)):
        ring(c, c, W * r, 6, INK, 0.10 + 0.04 * k)
    for y in range(W):
        for x in range(W):
            if (x - c) ** 2 + (y - c) ** 2 <= (W * 0.40) ** 2:
                i = (y * W + x) * 3
                px[i], px[i + 1], px[i + 2] = (px[i] * 3 + DEEP[0]) // 4, (px[i + 1] * 3 + DEEP[1]) // 4, (px[i + 2] * 3 + DEEP[2]) // 4
    stroke = W * 0.05
    # ›
    capsule(W * 0.30, W * 0.33, W * 0.47, W * 0.50, stroke, INK)
    capsule(W * 0.47, W * 0.50, W * 0.30, W * 0.67, stroke, INK)
    # _ cursor
    capsule(W * 0.55, W * 0.67, W * 0.72, W * 0.67, stroke, YELLOW)

    rows = []
    for y in range(SIZE):
        row = bytearray([0])
        for x in range(SIZE):
            acc = [0, 0, 0]
            for dy in range(SS):
                base = ((y * SS + dy) * W + x * SS) * 3
                for dx in range(SS):
                    i = base + dx * 3
                    acc[0] += px[i]; acc[1] += px[i + 1]; acc[2] += px[i + 2]
            row += bytes(v // (SS * SS) for v in acc)
        rows.append(bytes(row))

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(b"".join(rows), 9)) + chunk(b"IEND", b"")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_bytes(png)
    print(f"wrote {out} ({len(png)} bytes)")


if __name__ == "__main__":
    main()
