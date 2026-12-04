#!/usr/bin/env python3
"""Generate the bundled WinLift icon with only Python's standard library."""
from pathlib import Path
import struct
import zlib

ROOT = Path(__file__).resolve().parent.parent


def inside_polygon(x, y, points):
    hit = False
    for i, (ax, ay) in enumerate(points):
        bx, by = points[i - 1]
        if (ay > y) != (by > y) and x < (bx - ax) * (y - ay) / (by - ay) + ax:
            hit = not hit
    return hit


def pixel(x, y):
    # The rounded-square boundary leaves a transparent macOS icon margin.
    dx, dy = max(abs(x - 0.5) - 0.30, 0), max(abs(y - 0.5) - 0.30, 0)
    if dx * dx + dy * dy > 0.15 * 0.15:
        return (0, 0, 0, 0)
    base = (int(30 - 12 * y), int(36 - 13 * y), int(47 - 14 * y), 255)
    # Compact lifting bars; no external logo, font, or image dependency.
    bars = [(0.25, 0.59, 0.12, 0.16), (0.44, 0.44, 0.12, 0.31), (0.63, 0.28, 0.12, 0.47)]
    for bx, by, bw, bh in bars:
        if bx <= x <= bx + bw and by <= y <= by + bh:
            return (255, int(148 - 35 * y), 70, 255)
    return base


def png(size):
    data = bytearray()
    for row in range(size):
        data.append(0)
        for col in range(size):
            samples = [pixel((col + sx) / size, (row + sy) / size)
                       for sx, sy in ((0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75))]
            # Alpha-aware averaging avoids dark edges in the Finder icon.
            alpha = sum(p[3] for p in samples)
            rgb = [round(sum(p[c] * p[3] for p in samples) / alpha) if alpha else 0 for c in range(3)]
            data.extend((*rgb, round(alpha / 4)))

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(data), 9)) + chunk(b"IEND", b""))


parts = []
for size, kind in [(16, b"icp4"), (32, b"icp5"), (64, b"icp6"), (128, b"ic07"),
                   (256, b"ic08"), (512, b"ic09"), (1024, b"ic10")]:
    body = png(size)
    parts.append(kind + struct.pack(">I", len(body) + 8) + body)
    if size == 256:
        (ROOT / "Resources" / "AppIcon.png").write_bytes(body)
payload = b"".join(parts)
(ROOT / "Resources" / "AppIcon.icns").write_bytes(b"icns" + struct.pack(">I", len(payload) + 8) + payload)
