"""MGPU host library and command-line tool for the DE10-Lite board (JTAG UART link).

The protocol is the same as in simulation (docs/SPEC.md section 6). Every kernel run appends a
row to results/v<N>/board.csv with the source label "board".

Setup (Windows, board on USB):
  pip install intel-jtag-uart pyelftools numpy
  set PATH=C:\\altera_lite\\25.1std\\quartus\\bin64;%PATH%      (for jtag_atlantic.dll)
  set MGPU_BUILD=\\\\wsl.localhost\\Ubuntu-24.04\\home\\nicholas\\mgpu-build
  set MGPU_NO_BUILD=1
Usage:
  python sw/host/mgpu.py id
  python sw/host/mgpu.py memtest [--words N]
  python sw/host/mgpu.py run <kernel | all> [--version V]
  python sw/host/mgpu.py demo [--frames N] [--seconds S] [--clk-mhz F]
  python sw/host/mgpu.py snap [--out frame.png]   (the frame on the VGA port, as a PNG)
  python sw/host/mgpu.py live [--half] [--frames N]   (live view in a window, no monitor)
"""
from __future__ import annotations

import argparse
import csv
import datetime
import os
import random
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tools"), str(ROOT / "isa-sim")]

CTRL = 0xF000_0000
REG = {"id": 0x000, "version": 0x004, "ctrl": 0x008, "status": 0x00C, "entry": 0x010,
       "argp": 0x014, "bdim": 0x018, "gdim": 0x01C, "fault_cause": 0x020, "fault_pc": 0x024,
       "fault_slot": 0x028, "fault_bid": 0x02C, "vga_ctrl": 0x030, "fb": 0x034,
       "frames": 0x038, "qaddr": 0x040, "qctrl": 0x044, "shown": 0x048}
COUNTERS = ["cycles", "issued", "lanes", "mem_wait", "dram_rd_bytes", "dram_wr_bytes",
            "blocks", "stall_mem", "stall_dep", "stall_wb", "idle", "replays",
            "l1_hit", "l1_miss", "txn", "bank_conf", "stall_bar", "fpu_busy"]
MAX_WORDS = 256      # words per write command: the JTAG UART library takes no larger writes
MAX_READ = 4096      # words per read command: 145 KB/s (256 words: 8 KB/s, latency-bound)


class JtagLink:
    """Byte stream over the Intel JTAG UART (alt_jtag_atlantic)."""

    def __init__(self):
        import intel_jtag_uart
        self.ju = intel_jtag_uart.intel_jtag_uart()

    def sync(self) -> None:
        """Bring the replies in step with the requests. A host program that stopped in the
        middle of a reply leaves bytes in the link, and they can arrive late: ask for the ID
        register until its value ("MGPU") arrives, dropping everything before it, then drop
        what follows until the link is quiet."""
        ident = (0x4D475055).to_bytes(4, "little")
        for _ in range(5):
            self.send(b"R" + CTRL.to_bytes(4, "little") + (1).to_bytes(2, "little"))
            seen, end = bytearray(), time.time() + 3.0
            while time.time() < end and not seen.endswith(ident):
                seen += self.ju.read()
            if seen.endswith(ident):
                quiet = time.time() + 0.3
                while time.time() < quiet:
                    if self.ju.read():
                        quiet = time.time() + 0.3
                return
        raise TimeoutError("JTAG UART: no ID reply from MGPU")

    def send(self, data: bytes) -> None:
        self.ju.write(data)

    def recv(self, n: int, timeout: float = 10.0) -> bytes:
        out = bytearray()
        end = time.time() + timeout
        while len(out) < n:
            chunk = self.ju.read()
            if chunk:
                out += chunk
            elif time.time() > end:
                raise TimeoutError(f"JTAG UART: got {len(out)} of {n} bytes")
        return bytes(out)


class MGPU:
    def __init__(self, link=None):
        self.link = link or JtagLink()
        if hasattr(self.link, "sync"):
            self.link.sync()

    def write(self, addr: int, words: list[int]) -> None:
        for i in range(0, max(len(words), 1), MAX_WORDS):
            part = words[i:i + MAX_WORDS]
            a = addr + 4 * i
            self.link.send(b"W" + a.to_bytes(4, "little") + len(part).to_bytes(2, "little") +
                           b"".join((w & 0xFFFFFFFF).to_bytes(4, "little") for w in part))
            # Host-to-FPGA bytes are slow on the JTAG link: allow time for the whole payload.
            ack = self.link.recv(1, timeout=10.0 + 0.01 * len(part) * 4)
            if ack != b"\x06":
                raise IOError(f"bad write ack {ack!r}")

    def read(self, addr: int, count: int) -> list[int]:
        out: list[int] = []
        for i in range(0, count, MAX_READ):
            n = min(MAX_READ, count - i)
            self.link.send(b"R" + (addr + 4 * i).to_bytes(4, "little") + n.to_bytes(2, "little"))
            data = self.link.recv(4 * n, timeout=10.0 + 0.001 * n * 4)
            out += [int.from_bytes(data[j:j + 4], "little") for j in range(0, len(data), 4)]
        return out

    def read_many(self, reqs: list[tuple[int, int]]) -> list[list[int]]:
        """Several reads in one round trip: send every request, then take the answers in
        order (the link answers in about 100 ms per round trip, live view). One read command
        per request (up to 65,535 words). Measured on the board: a command that waits behind a
        reply of more than about 4,096 words stalls the link, so only the last request may be
        long, and at most 2 requests go together."""
        assert len(reqs) <= 2 and all(n < 65536 for _, n in reqs)
        assert all(n <= 4096 for _, n in reqs[:-1]), "only the last request may be long"
        parts = reqs
        self.link.send(b"".join(b"R" + p.to_bytes(4, "little") + n.to_bytes(2, "little")
                                for p, n in parts))
        data = self.link.recv(4 * sum(n for _, n in parts), timeout=10.0)
        words = [int.from_bytes(data[j:j + 4], "little") for j in range(0, len(data), 4)]
        out, k = [], 0
        for _, count in reqs:
            out.append(words[k:k + count])
            k += count
        return out

    def write_bytes(self, addr: int, data: bytes) -> None:
        data = data + bytes(-len(data) % 4)
        self.write(addr, [int.from_bytes(data[i:i + 4], "little") for i in range(0, len(data), 4)])

    def read_bytes(self, addr: int, nbytes: int) -> bytes:
        words = self.read(addr, (nbytes + 3) // 4)
        return b"".join(w.to_bytes(4, "little") for w in words)[:nbytes]

    def reg(self, name: str) -> int:
        return self.read(CTRL + REG[name], 1)[0]

    def set_reg(self, name: str, value: int) -> None:
        self.write(CTRL + REG[name], [value])

    def counters(self) -> dict[str, int]:
        w = self.read(CTRL + 0x100, 2 * len(COUNTERS))
        return {n: w[2 * i] | (w[2 * i + 1] << 32) for i, n in enumerate(COUNTERS)}

    def launch(self, entry: int, argp: int, bdim: int, gdim: int, timeout: float = 60) -> int:
        for k, v in (("entry", entry), ("argp", argp), ("bdim", bdim), ("gdim", gdim)):
            self.set_reg(k, v)
        self.set_reg("ctrl", 1)
        end = time.time() + timeout
        while True:
            st = self.reg("status")
            if st & 0b110:
                return st
            if time.time() > end:
                raise TimeoutError("kernel did not finish")

    def run(self, launch, version: int) -> dict:
        """Load, run and check one mgpulib.Launch (all its launch steps)."""
        import mgpulib as M
        img = M.load_elf(launch.elf)
        nwords = (img.text_bytes + 3) // 4
        self.write(0, img.imem[:nwords])
        for addr, data in img.segments + launch.inputs:
            self.write_bytes(addr, data)
        total: dict[str, int] = {}
        for args, bdim, gdim in launch.launches():
            if args is not None:
                self.write_bytes(launch.argp, args)
            st = self.launch(launch.entry, launch.argp, bdim, gdim)
            for k, v in self.counters().items():
                total[k] = total.get(k, 0) + v
            if st & 0b100:
                break
        res = {"status": st, "counters": total}
        if st & 0b100:
            res["fault"] = {k: self.reg("fault_" + k) for k in ("cause", "pc", "slot", "bid")}
            return res
        outs = {k: self.read_bytes(a, n) for k, (a, n) in launch.outputs.items()}
        launch.check(outs)
        return res


def log_board(version: int, kernel: str, res: dict, clk_mhz: float, seed: int,
              extra: dict | None = None) -> None:
    out = ROOT / "results" / f"v{version}" / "board.csv"
    out.parent.mkdir(parents=True, exist_ok=True)
    git = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"],
                         capture_output=True, text=True).stdout.strip()
    dirty = subprocess.run(["git", "-C", str(ROOT), "status", "--porcelain", "--untracked-files=no",
                            "--", ".", ":!results"], capture_output=True, text=True).stdout.strip()
    git += "-dirty" if dirty else ""
    c = res["counters"]
    row = {"date": datetime.datetime.now().isoformat(timespec="seconds"), "git": git,
           "version": f"v{version}", "seed": seed, "config": f"clk={clk_mhz}MHz",
           "kernel": kernel, "status": res["status"], **c,
           "time_us": round(c["cycles"] / clk_mhz, 1), **(extra or {}), "source": "board"}
    fields = ["date", "git", "version", "seed", "config", "kernel", "status", *COUNTERS,
              "time_us", "shown_fps", "source"]
    new = not out.exists()
    with open(out, "a", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields, restval="", lineterminator="\n")
        if new:
            w.writeheader()
        w.writerow(row)


def load_gfx(g: "MGPU", version: int):
    """Load the 3D demo program and its data (torus) into the board; return the first frame's
    mgpulib Launch (addresses, launch steps)."""
    import mgpulib as M
    first = M.gfx3d(version, 0.0)
    img = M.load_elf(first.elf)
    g.write(0, img.imem[:(img.text_bytes + 3) // 4])
    for addr, data in img.segments + first.inputs:
        g.write_bytes(addr, data)
    return first


def live(g: "MGPU", a) -> None:
    """Live view of the 3D demo on the host screen (v6), for a setup without a VGA monitor.
    The launch queue renders one turn of --frames frames at the display rate, as `demo` does,
    and each frame also packs itself into one of RING buffers (4-bit pixels, gfx_pack.c). The
    host link answers in about 100 ms per round trip, so the host makes one per frame: it asks
    for the newest packed frame (from the SHOWN count of the previous round) and for a new
    SHOWN count together. A buffer is written again only after RING frames (1 s), so the frame
    being read stays whole. --half: 160 x 120 (faster). Close the window to stop."""
    import math
    import matplotlib.pyplot as plt
    import numpy as np
    import mgpulib as M
    ring = 60                                         # divides --frames: frame f uses buffer f % ring
    assert a.frames % ring == 0, f"--frames must be a multiple of {ring}"
    print("live: loading the program and the torus (about 30 s) ...", flush=True)
    first = load_gfx(g, a.version)
    print(f"live: writing {a.frames} frames of launch commands (about 30 s) ...", flush=True)
    steps = first.launches()                          # (args, bdim, gdim) of stages 0-3
    h = 1 if a.half else 0
    pw, ph = M.GFX_W >> h, M.GFX_H >> h
    size = 2 * M.GFX_W * M.GFX_H
    fb = [first.meta["fb"] + i * size for i in range(3)]
    npack = pw * ph // 8
    packs = [(fb[2] + size + 255 & ~255) + i * (4 * npack + 255 & ~255) for i in range(ring)]
    argbase = (packs[-1] + 4 * npack + 255) & ~255
    slot = iter(range(10 ** 6))

    def put(args: bytes) -> int:
        argp = argbase + 256 * next(slot)
        g.write_bytes(argp, args)
        return argp

    def with_fb(args: bytes, f: int) -> bytearray:
        b = bytearray(args)
        b[4 * 8:4 * 9] = f.to_bytes(4, "little")     # gfx_args_t.fb
        return b

    # Stages 1-3 depend only on the framebuffer: one argument block per framebuffer.
    fixed = [[put(bytes(with_fb(steps[s][0], f))) for s in (1, 2, 3)] for f in fb]
    cmds = []
    for n in range(a.frames):
        f = fb[n % 3]
        vert = M.gfx3d(a.version, 2 * math.pi * n / a.frames).launches()[0]
        pk = with_fb(steps[3][0], f)
        pk[0:4] = (4).to_bytes(4, "little")          # stage 4: pack
        cmds.append(("launch", first.entry, put(bytes(with_fb(vert[0], f))), vert[1], vert[2]))
        cmds += [("launch", first.entry, fixed[n % 3][s - 1], steps[s][1], steps[s][2])
                 for s in (1, 2, 3)]
        cmds.append(("launch", first.entry,
                     put(bytes(pk) + packs[n % ring].to_bytes(4, "little") + h.to_bytes(4, "little")),
                     pw // 8, ph))
        cmds.append(("show", f))
    qbase = argbase + 256 * next(slot)
    cmds.append(("jump", qbase))
    g.write(qbase, M.queue_commands(cmds))
    g.set_reg("vga_ctrl", 1)                          # SHOW waits for the vertical sync
    g.set_reg("qaddr", qbase)
    g.set_reg("qctrl", 1)
    print("live: running; close the window to stop", flush=True)

    rgb = np.array([M.GFX_BG] + M.GFX_PALETTE[1:], np.uint32)   # 4-bit pixel -> {R, G, B}
    lut = (np.stack([(rgb >> 8) & 15, (rgb >> 4) & 15, rgb & 15], -1) * 17).astype(np.uint8)
    fig, ax = plt.subplots(figsize=(6.4, 4.8))
    ax.set_axis_off()
    fig.subplots_adjust(0, 0, 1, 1)
    im = ax.imshow(np.zeros((ph, pw, 3), np.uint8), interpolation="nearest")
    shifts = 4 * np.arange(8, dtype=np.uint32)
    shown = g.read(CTRL + REG["shown"], 16)[0]
    n, t0 = 0, time.time()
    while plt.fignum_exists(fig.number):
        if shown == 0:                                # no frame finished yet
            shown = g.read(CTRL + REG["shown"], 16)[0]
            continue
        # The new SHOWN count first, the frame (newest at the previous count) last.
        got = g.read_many([(CTRL + REG["shown"], 16), (packs[(shown - 1) % ring], npack)])
        shown, words = got[0][0], np.array(got[1], dtype=np.uint32)
        im.set_data(lut[((words[:, None] >> shifts) & 15).reshape(ph, pw)])
        n += 1
        fig.canvas.manager.set_window_title(
            f"MGPU live view (DE10-Lite): {n / (time.time() - t0):.1f} frames/s on this screen, "
            f"60 on the board")
        plt.pause(0.001)
    g.set_reg("qctrl", 0)
    if g.reg("status") & 0b100:
        raise RuntimeError(f"live: fault {g.reg('fault_cause')} at pc {g.reg('fault_pc'):#x}")


def demo(g: "MGPU", a) -> None:
    """3D demo from the launch queue (v6): --frames frames of one turn of the torus
    (mgpulib.gfx3d), 4 launches and one SHOW each, three framebuffers in turn, then a JUMP
    back to the first frame. The host only starts the queue, waits --seconds and stops it.
    Prints frames shown per second (SHOWN register: framebuffers on the screen) and frames
    rendered per second (kernel cycle counter)."""
    import math
    import mgpulib as M
    first = load_gfx(g, a.version)
    size = 2 * M.GFX_W * M.GFX_H
    fb = [first.meta["fb"] + i * size for i in range(3)]   # fb[0] is the last heap item
    argbase = (fb[2] + size + 255) & ~255
    qbase = argbase + 256 * 4 * a.frames
    cmds = []
    for n in range(a.frames):
        launch = M.gfx3d(a.version, 2 * math.pi * n / a.frames)
        for s, (args, bdim, gdim) in enumerate(launch.launches()):
            args = bytearray(args)
            args[4 * 8:4 * 9] = fb[n % 3].to_bytes(4, "little")    # gfx_args_t.fb
            argp = argbase + 256 * (4 * n + s)
            g.write_bytes(argp, bytes(args))
            cmds.append(("launch", launch.entry, argp, bdim, gdim))
        cmds.append(("show", fb[n % 3]))
    cmds.append(("jump", qbase))
    g.write(qbase, M.queue_commands(cmds))
    g.set_reg("vga_ctrl", 1)
    g.set_reg("qaddr", qbase)
    g.set_reg("qctrl", 1)
    time.sleep(1.0)                                   # the queue runs; skip the start
    # FRAMES (vertical syncs, 0x038) and SHOWN (0x048) in one read: the ratio is the share of
    # display refreshes that show a new frame, independent of the host link's timing.
    r0, t0 = g.read(CTRL + 0x038, 5), time.time()
    time.sleep(a.seconds)
    r1, wall = g.read(CTRL + 0x038, 5), time.time() - t0
    syncs, shown = r1[0] - r0[0], r1[4] - r0[4]
    cycles = g.counters()["cycles"]
    total_shown = g.reg("shown")
    g.set_reg("qctrl", 0)
    if g.reg("status") & 0b100:
        raise RuntimeError(f"demo: fault {g.reg('fault_cause')} at pc {g.reg('fault_pc'):#x}")
    refresh = a.clk_mhz * 1e6 / (a.clk_mhz / 25.0 * 800 * 520)   # scan-out timing (D-60)
    per_frame = cycles / max(total_shown, 1)
    print(f"demo: {shown} new frames in {syncs} display refreshes ({shown / syncs:.4f} per "
          f"refresh, {refresh:.2f} Hz) = {refresh * shown / syncs:.2f} frames/s on the VGA port "
          f"({wall:.1f} s wall clock); kernels {per_frame:.0f} cycles/frame = "
          f"{a.clk_mhz * 1e6 / per_frame:.1f} frames/s rendered at {a.clk_mhz} MHz")
    shown_fps = refresh * shown / syncs
    log_board(a.version, "gfx3d_demo", {"status": 2, "counters": {"cycles": int(per_frame)}},
              a.clk_mhz, a.seed, extra={"shown_fps": round(shown_fps, 2)})


def snap(g: "MGPU", out: str) -> None:
    """Read the framebuffer that the scan-out shows (FB register) over the host link and save it
    as a PNG (320 x 240; about 20 s: the link moves about 2,000 words/s). Taken while the demo
    runs, the frame can change during the read; after the demo it is the last frame."""
    import numpy as np
    import mgpulib as M
    from gfx_png import write_png
    t = time.time()
    words = g.read(g.reg("fb"), M.GFX_W * M.GFX_H // 2)
    fb = np.array(words, dtype=np.uint32).view(np.uint16).reshape(M.GFX_H, M.GFX_W)
    write_png(out, fb)
    print(f"snap: {out} ({time.time() - t:.0f} s)")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    ap.add_argument("cmd", choices=["id", "memtest", "run", "demo", "snap", "live"])
    ap.add_argument("--frames", type=int, default=120, help="demo: frames per turn")
    ap.add_argument("--seconds", type=float, default=10.0, help="demo: run time")
    ap.add_argument("--out", default="frame.png", help="snap: PNG file of the shown frame")
    ap.add_argument("--half", action="store_true", help="live: 160 x 120 (faster)")
    ap.add_argument("kernel", nargs="?")
    ap.add_argument("--version", type=int, default=int(os.environ.get(
        "MGPU_VERSION", (ROOT / "VERSION").read_text().strip())))
    ap.add_argument("--words", type=int, default=4096)
    ap.add_argument("--clk-mhz", type=float, default=75.0, help="board clock (v6: 75 MHz)")
    ap.add_argument("--seed", type=int, default=random.randrange(1, 2**31))
    a = ap.parse_args()
    g = MGPU()
    if a.cmd == "id":
        print(f"id={g.reg('id'):#010x} version={g.reg('version'):#010x} status={g.reg('status'):#x}")
    elif a.cmd == "memtest":
        rng = random.Random(a.seed)
        base = 0x8010_0000
        words = [rng.getrandbits(32) for _ in range(a.words)]
        t = time.time()
        g.write(base, words)
        back = g.read(base, a.words)
        bad = [i for i, (x, y) in enumerate(zip(words, back)) if x != y]
        print(f"memtest seed={a.seed}: {a.words} words, {len(bad)} errors, "
              f"{time.time() - t:.1f} s" + (f", first bad index {bad[0]}" if bad else ""))
        sys.exit(1 if bad else 0)
    elif a.cmd == "demo":
        demo(g, a)
    elif a.cmd == "snap":
        snap(g, a.out)
    elif a.cmd == "live":
        live(g, a)
    else:
        import mgpulib as M
        table = {**M.BENCHMARKS, **M.DIVERGENT, **M.MEMSYS, **M.FPK}
        g.set_reg("vga_ctrl", 0)   # kernels are measured without the scan-out's SDRAM reads
        for k in (list(table) if a.kernel == "all" else [a.kernel]):
            res = g.run(table[k](a.version), a.version)
            name = f"{k}[minsp]" if k in M.DIVERGENT else k
            log_board(a.version, name, res, a.clk_mhz, a.seed)
            print(f"{k}: status {res['status']}, {res['counters']['cycles']} cycles")


if __name__ == "__main__":
    main()
