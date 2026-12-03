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
  python sw/host/mgpu.py run <kernel> [--version V]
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
       "frames": 0x038}
COUNTERS = ["cycles", "issued", "lanes", "mem_wait", "dram_rd_bytes", "dram_wr_bytes",
            "blocks", "stall_mem", "stall_dep", "stall_wb", "idle", "replays",
            "l1_hit", "l1_miss", "txn", "bank_conf", "stall_bar", "fpu_busy"]
MAX_WORDS = 256      # words per command: keeps each command short on the JTAG link


class JtagLink:
    """Byte stream over the Intel JTAG UART (alt_jtag_atlantic)."""

    def __init__(self):
        import intel_jtag_uart
        self.ju = intel_jtag_uart.intel_jtag_uart()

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
        for i in range(0, count, MAX_WORDS):
            n = min(MAX_WORDS, count - i)
            self.link.send(b"R" + (addr + 4 * i).to_bytes(4, "little") + n.to_bytes(2, "little"))
            data = self.link.recv(4 * n, timeout=10.0 + 0.001 * n * 4)
            out += [int.from_bytes(data[j:j + 4], "little") for j in range(0, len(data), 4)]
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

    def run(self, launch, version: int, reconv: str = "minsp") -> dict:
        """Load, run and check one mgpulib.Launch (all its launch steps).

        reconv must match the bitstream (mgpu.sof: minsp, mgpu_ipdom.sof: ipdom). For ipdom the
        host writes the reconvergence table at 0x0100_0000.
        """
        import mgpulib as M
        img = M.load_elf(launch.elf)
        nwords = (img.text_bytes + 3) // 4
        self.write(0, img.imem[:nwords])
        if reconv == "ipdom":
            import ipdom
            tab = [0] * nwords
            for pc, rpc in ipdom.build(launch.elf, version).items():
                if rpc is not None and pc // 4 < nwords:
                    tab[pc // 4] = (1 << 11) | (rpc // 4)
            self.write(0x0100_0000, tab)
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


def log_board(version: int, kernel: str, res: dict, clk_mhz: float, seed: int) -> None:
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
           "time_us": round(c["cycles"] / clk_mhz, 1), "source": "board"}
    new = not out.exists()
    with open(out, "a", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(row), lineterminator="\n")
        if new:
            w.writeheader()
        w.writerow(row)


def demo(g: "MGPU", a) -> None:
    """v5 3D demo: render --frames frames of the rotating torus (mgpulib.gfx3d) into two
    framebuffers in turn and show each with the scan-out. Prints and logs the kernel time per
    frame (cycle counters) and the wall-clock rate (includes the JTAG host link)."""
    import mgpulib as M
    import numpy as np
    first = M.gfx3d(a.version, 0.0)
    img = M.load_elf(first.elf)
    g.write(0, img.imem[:(img.text_bytes + 3) // 4])
    for addr, data in img.segments + first.inputs:
        g.write_bytes(addr, data)
    fb = [first.meta["fb"], first.meta["fb"] + 2 * M.GFX_W * M.GFX_H]
    g.set_reg("vga_ctrl", 1)
    cycles, t0, f0 = [], time.time(), g.reg("frames")
    for n in range(a.frames):
        launch = M.gfx3d(a.version, 0.05 * n)
        total = 0
        for args, bdim, gdim in launch.launches():
            args = bytearray(args)
            args[4 * 8:4 * 9] = (fb[n & 1]).to_bytes(4, "little")    # gfx_args_t.fb
            g.write_bytes(launch.argp, bytes(args))
            st = g.launch(launch.entry, launch.argp, bdim, gdim)
            if st & 0b100:
                raise RuntimeError(f"frame {n}: fault {g.reg('fault_cause')}")
            total += g.counters()["cycles"]
        g.set_reg("fb", fb[n & 1])
        cycles.append(total)
    wall = time.time() - t0
    shown = g.reg("frames") - f0
    med = float(np.median(cycles))
    print(f"demo: {a.frames} frames, kernel {med:.0f} cycles/frame median "
          f"({a.clk_mhz * 1e6 / med:.1f} frames/s at {a.clk_mhz} MHz), wall {a.frames / wall:.2f} "
          f"frames/s, {shown} VGA frames shown")
    log_board(a.version, "gfx3d_demo", {"status": 2, "counters": {"cycles": int(med)}},
              a.clk_mhz, a.seed)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    ap.add_argument("cmd", choices=["id", "memtest", "run", "demo"])
    ap.add_argument("--frames", type=int, default=60, help="demo: frames to render")
    ap.add_argument("kernel", nargs="?")
    ap.add_argument("--version", type=int, default=int(os.environ.get("MGPU_VERSION", "0")))
    ap.add_argument("--words", type=int, default=4096)
    ap.add_argument("--clk-mhz", type=float, default=50.0)
    ap.add_argument("--seed", type=int, default=random.randrange(1, 2**31))
    ap.add_argument("--reconv", choices=["minsp", "ipdom"], default="minsp",
                    help="v2+: scheme of the bitstream on the board")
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
    else:
        import mgpulib as M
        table = {**M.BENCHMARKS, **M.DIVERGENT, **M.MEMSYS, **M.FPK}
        launch = table[a.kernel](a.version)
        res = g.run(launch, a.version, a.reconv)
        # Every IPDOM run carries the scheme in its name, so it never replaces a MinSP-PC row.
        name = f"{a.kernel}[{a.reconv}]" if a.kernel in M.DIVERGENT or a.reconv != "minsp" \
            else a.kernel
        log_board(a.version, name, res, a.clk_mhz, a.seed)
        print(res)


if __name__ == "__main__":
    main()
