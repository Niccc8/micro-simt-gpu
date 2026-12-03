"""Render frames of the 3D demo on the ISA simulator and save them as PNG files.

Usage: python3 tools/gfx_png.py OUT.png [angle]
The image is the 320 x 240 framebuffer ({R, G, B} 4 bits each), scaled to 8 bits.
"""
from __future__ import annotations

import struct
import sys
import zlib

import numpy as np

import mgpulib as M


def write_png(path: str, fb: np.ndarray) -> None:
    r = ((fb >> 8) & 15) * 17
    g = ((fb >> 4) & 15) * 17
    b = (fb & 15) * 17
    rgb = np.stack([r, g, b], -1).astype(np.uint8)
    raw = b"".join(b"\0" + row.tobytes() for row in rgb)
    h, w = fb.shape

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    open(path, "wb").write(png)


if __name__ == "__main__":
    angle = float(sys.argv[2]) if len(sys.argv) > 2 else 0.7
    launch = M.gfx3d(5, angle)
    outs, stats = M.run_isa(launch, 5)
    fb = np.frombuffer(outs["fb"], np.uint16).reshape(M.GFX_H, M.GFX_W)
    write_png(sys.argv[1], fb)
    print(f"{sys.argv[1]}: {stats.issued} warp instructions")
