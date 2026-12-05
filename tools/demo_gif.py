"""Render N frames of one torus turn on the board, read each framebuffer, check it against
the reference model, and write an animated GIF (2x pixels) plus the first frame as PNG.
Frame 0 loads everything (MGPU.run); later frames write only the 4 argument blocks.
Run from the repository root, with the board set up as in fpga/de10lite/README.md
(also needs Pillow: pip install pillow):
    python tools/demo_gif.py 72 docs/images/demo.gif
"""
import math, sys, time
sys.path[:0] = ["sw/host", "tools"]
import numpy as np
from PIL import Image
import mgpu, mgpulib as M
n, out = int(sys.argv[1]), sys.argv[2]
g = mgpu.MGPU()
rgb = np.array([[((c >> 8) & 15) * 17, ((c >> 4) & 15) * 17, (c & 15) * 17] for c in range(4096)], np.uint8)
frames, t0 = [], time.time()
for i in range(n):
    launch = M.gfx3d(6, 2 * math.pi * i / n)
    if i == 0:
        assert g.run(launch, 6)["status"] == 2
    else:
        for args, bdim, gdim in launch.steps:
            g.write_bytes(launch.argp, args)
            assert g.launch(launch.entry, launch.argp, bdim, gdim) == 2
    a, nb = launch.outputs["fb"]
    raw = g.read_bytes(a, nb)
    launch.check({"fb": raw})                    # same check as MGPU.run
    fb = np.frombuffer(raw, np.uint16).reshape(M.GFX_H, M.GFX_W)
    frames.append(Image.fromarray(rgb[fb & 0xFFF].repeat(2, 0).repeat(2, 1)))
    print(f"frame {i}: {time.time() - t0:.0f} s", flush=True)
frames[0].save(out, save_all=True, append_images=frames[1:], duration=40, loop=0, optimize=True)
frames[0].save(out.replace(".gif", ".png"), optimize=True)
print("wrote", out)
