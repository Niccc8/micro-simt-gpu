"""Draw the architecture diagrams of docs/ARCHITECTURE.md into docs/images/ (SVG).

Usage: python tools/diagrams.py [--png DIR]   (--png: also write PNG previews to DIR)
Every block, size and connection follows the v6 RTL (rtl/, docs/ARCHITECTURE.md). One colour
key is used in all diagrams: control, compute, on-chip memory, global-memory access, off-chip
memory, and host or board parts. Diagram units: 1 unit = 0.1 inch; y grows downwards.
"""
from __future__ import annotations

import argparse
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
from matplotlib.patches import FancyBboxPatch, Rectangle  # noqa: E402

plt.rcParams["svg.fonttype"] = "path"     # text as outlines: the same look in every browser
plt.rcParams["svg.hashsalt"] = "mgpu"     # stable ids, so a redraw changes only what changed
ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "docs" / "images"
SANS, MONO = "DejaVu Sans", "DejaVu Sans Mono"

KIND = {   # fill, edge
    "control": ("#FFE6CC", "#D79B00"),
    "compute": ("#FFF2CC", "#D6B656"),
    "local":   ("#D5E8D4", "#82B366"),
    "access":  ("#DAE8FC", "#6C8EBF"),
    "global":  ("#F8CECC", "#B85450"),
    "host":    ("#EEEEEE", "#777777"),
    "plain":   ("#FFFFFF", "#444444"),
}
KEY_TEXT = {"control": "Control", "compute": "Compute", "local": "On-chip memory",
            "access": "Global-memory access", "global": "Off-chip memory (SDRAM)",
            "host": "Host and board"}
ALL_KINDS = ["control", "compute", "local", "access", "global", "host"]
INK, WIRE = "#222222", "#333333"
SCALE = 1.5      # every font size below is multiplied by this (readable when GitHub shrinks the image)
PT = 10 / 72     # diagram units per point


class Diagram:
    def __init__(self, w: float, h: float, title: str):
        self.fig = plt.figure(figsize=(w / 10, h / 10))
        self.ax = self.fig.add_axes((0, 0, 1, 1))
        self.ax.set_xlim(0, w)
        self.ax.set_ylim(h, 0)
        self.ax.axis("off")
        self.fits = []   # (text, box): each label must stay inside its box (checked in save)
        self.text(2.5, 3.5, title, size=12.5, weight="bold", ha="left")

    def text(self, x, y, s, size=9, mono=False, ha="center", va="center", color=INK, **kw):
        return self.ax.text(x, y, s, fontsize=size * SCALE, family=MONO if mono else SANS, ha=ha,
                            va=va, color=color, linespacing=1.3, zorder=6, **kw)

    def box(self, x, y, w, h, label, kind="plain", size=9.5, mono=False, sub=None, r=0.6, lw=1.2):
        """A block: a bold name and, below it, smaller detail lines."""
        fill, edge = KIND[kind]
        self.ax.add_patch(FancyBboxPatch((x, y), w, h, boxstyle=f"round,pad=0,rounding_size={r}",
                                         fc=fill, ec=edge, lw=lw, zorder=3))
        cx, ts = x + w / 2, []
        if sub:   # centre the label and the detail lines together, from their font sizes
            lab_h = size * SCALE * 1.2 * PT
            sub_h = (sub.count("\n") + 1) * (size - 1.4) * SCALE * 1.3 * PT
            top = y + (h - lab_h - 0.8 - sub_h) / 2
            ts.append(self.text(cx, top + lab_h / 2, label, size=size, mono=mono, weight="bold"))
            ts.append(self.text(cx, top + lab_h + 0.8 + sub_h / 2, sub, size=size - 1.4))
        else:
            ts.append(self.text(cx, y + h / 2, label, size=size, mono=mono, weight="bold"))
        self.fits += [(t, (x, y, w, h)) for t in ts]

    def group(self, x, y, w, h, title, kind="plain", size=9.5, band=4.0):
        """A container with a title band, as in the tiny-gpu and Vortex block diagrams."""
        fill, edge = KIND[kind]
        for yy, hh, fc, z in ((y, h, "#FFFFFF", 1), (y, band, fill, 2)):
            self.ax.add_patch(FancyBboxPatch((x, yy), w, hh, boxstyle="round,pad=0,rounding_size=0.8",
                                             fc=fc, ec=edge, lw=1.5, zorder=z))
        t = self.text(x + w / 2, y + band / 2, title, size=size, weight="bold", va="center_baseline")
        self.fits.append((t, (x, y, w, band)))

    def region(self, x, y, w, h, title, size=8):
        """A dashed pipeline-stage region, as in the Vortex core figure."""
        self.ax.add_patch(FancyBboxPatch((x, y), w, h, boxstyle="round,pad=0,rounding_size=0.8",
                                         fc="#FAFAF7", ec="#888888", lw=1.1, ls=(0, (4, 3)), zorder=1))
        t = self.text(x + w / 2, y + 2.3, title, size=size, weight="bold", va="center_baseline")
        self.fits.append((t, (x, y, w, 4.6)))

    def dot(self, x, y):
        self.ax.plot([x], [y], "o", color=WIRE, ms=4, zorder=5)

    def wire(self, pts, label=None, at=None, head="end", size=8, dash=False, rot=0, color=WIRE):
        """An orthogonal connection through pts; head: end, start, both or none."""
        xs, ys = zip(*pts)
        self.ax.plot(xs, ys, color=color, lw=1.3, zorder=4, ls=(0, (4, 2)) if dash else "-")
        style = dict(arrowstyle="-|>,head_length=0.6,head_width=0.3", color=color, lw=1.3,
                     shrinkA=0, shrinkB=0)
        if head in ("end", "both"):
            self.ax.annotate("", xy=pts[-1], xytext=pts[-2], arrowprops=style, zorder=5)
        if head in ("start", "both"):
            self.ax.annotate("", xy=pts[0], xytext=pts[1], arrowprops=style, zorder=5)
        if label and at is not None:
            self.text(at[0], at[1], label, size=size, rotation=rot,
                      bbox=dict(fc="white", ec="none", pad=0.5, alpha=0.95))

    def cell(self, x, y, w, h, kind, text=None, size=7, lw=0.8):
        fill, edge = KIND[kind]
        self.ax.add_patch(Rectangle((x, y), w, h, fc=fill, ec=edge, lw=lw, zorder=3))
        if text is not None:
            self.fits.append((self.text(x + w / 2, y + h / 2, text, size=size, va="center_baseline"), (x, y, w, h)))

    def key(self, x, y, kinds=ALL_KINDS, cols=3, dx=37):
        for i, k in enumerate(kinds):
            cx, cy = x + (i % cols) * dx, y + (i // cols) * 3.6
            fill, edge = KIND[k]
            self.ax.add_patch(FancyBboxPatch((cx, cy - 1.1), 2.8, 2.2, boxstyle="round,pad=0,rounding_size=0.3",
                                             fc=fill, ec=edge, lw=1.1, zorder=3))
            self.text(cx + 4, cy, KEY_TEXT[k], size=8.5, ha="left")

    def save(self, name: str, png: Path | None):
        inv = self.ax.transData.inverted()
        for t, (x, y, w, h) in self.fits:
            (x0, y1), (x1, y0) = inv.transform(t.get_window_extent().get_points())
            if x0 < x + 0.4 or x1 > x + w - 0.4 or y0 < y + 0.2 or y1 > y + h - 0.2:
                print(f"{name}: {ascii(t.get_text())} does not fit its box")
        self.fig.savefig(OUT / f"{name}.svg", facecolor="white", metadata={"Date": None})
        if png:
            self.fig.savefig(png / f"{name}.png", dpi=100, facecolor="white")
        plt.close(self.fig)


# ---------------------------------------------------------------------------------------------
def micro(png):
    """The whole machine in one figure: the board on the left, the core zoomed on the right."""
    d = Diagram(152, 116, "MGPU v6 microarchitecture")
    # Board and FPGA (context; docs/images/system.svg has every connection).
    d.box(3, 9, 26, 7, "Host PC", "host", sub="mgpu.py", size=8)
    d.group(2.5, 22, 27.5, 78, "DE10-Lite", "host", size=8, band=3.5)
    d.group(4, 28, 24.5, 57.5, "MAX 10 FPGA", "plain", size=8.5, band=3.5)
    d.wire([(25, 16), (25, 33.5)], "JTAG UART", at=(25, 19), head="both", size=8)
    d.box(5.5, 33.5, 21.5, 6, "host_if, bus decode", "control", size=8)
    d.box(5.5, 42, 21.5, 9, "mgpu_ctrl", "control", mono=True, sub="dispatcher,\nlaunch queue", size=8.5)
    d.box(5.5, 54, 21.5, 10, "mgpu_core", "compute", mono=True, sub="16 warps × 8 lanes", size=8.5, lw=2.4)
    d.box(5.5, 67, 21.5, 7, "mem_arb, sdram_ctrl", "access", size=8)
    d.box(10, 77, 17, 6, "vga_scan → VGA", "access", mono=True, size=8)
    d.box(5.5, 89, 21.5, 8, "SDRAM 64 MB", "global", size=8.5)
    d.wire([(16.25, 39.5), (16.25, 42)])
    d.wire([(16.25, 51), (16.25, 54)])
    d.wire([(16.25, 64), (16.25, 67)], head="both")
    d.wire([(18.5, 74), (18.5, 77)])
    d.wire([(7.5, 74), (7.5, 89)], head="both")
    for y0, y1 in ((54, 7), (64, 103.5)):      # zoom lines to the core
        d.ax.plot([27, 32], [y0, y1], color="#999999", lw=0.9, zorder=2)

    # The core, one dashed region per pipeline stage.
    d.group(32, 7, 118, 96.5, "mgpu_core: one 7-stage pipeline, 16 warps × 8 lanes, 75 MHz", "compute",
            size=8, band=3.5)
    cols = [("S", "select", 20), ("F", "fetch", 11), ("D", "read", 18), ("R", "decode", 17),
            ("X", "execute", 23), ("M", "multiply", 12), ("W", "commit", 11)]
    x, cx = 34.0, {}
    for s, n, w in cols:
        d.region(x, 13.5, w, 49.5, f"{s} {n}", size=7.8)
        cx[s] = (x, w)
        x += w + 0.35
    ym = 40   # the main instruction path

    # S: warp table, scheduler and the per-warp wait bits.
    d.text(36, 18.3, "warp table", size=7.3, ha="left")
    for c, (x0, w, t) in enumerate([(35.5, 4, "w"), (39.5, 6, "PC"), (45.5, 7, "mask")]):
        d.cell(x0, 19.3, w, 2.8, "local", t, size=6.5)
        for r, lab in enumerate(["w0", "w1", "⋮", "w15"]):
            d.cell(x0, 22.1 + r * 2.7, w, 2.7, "plain", lab if c == 0 else None, size=6.5)
    d.wire([(51.5, 10.5), (51.5, 19.3)])
    d.text(50.5, 12.2, "block start (mgpu_ctrl)", size=7.3, ha="right")
    d.box(35.5, 34.5, 17, 10.5, "warp scheduler", "control", sub="round robin over\nready warps", size=8)
    d.wire([(44, 32.9), (44, 34.5)])
    for i, t in enumerate(["live lanes", "barrier wait", "scoreboard wait", "busy-unit wait"]):
        d.cell(35.5, 48.5 + i * 3.45, 17, 2.9, "local", t, size=6.8)
    d.wire([(44, 48.5), (44, 45)])
    # F: instruction memory (in mgpu_top; the host writes it).
    d.box(55.35, 30, 9, 16, "IMEM", "local", sub="8 KB\n(mgpu_top)", size=7.5)
    d.wire([(52.5, ym), (55.35, ym)])
    # D: the fetched instruction gives the register-file read addresses.
    d.box(66.7, 19, 16, 12, "register file", "local", sub="3 copies × 8 lanes\n× 512 × 32 bit", size=8)
    d.box(66.7, 34.5, 16, 10.5, "instruction", "control", sub="rs1, rs2, rs3\n→ RF addresses", size=8)
    d.wire([(64.35, ym), (66.7, ym)])
    d.wire([(74.7, 34.5), (74.7, 31)])
    # R: operand select and decode; the scoreboard check.
    d.box(85.05, 19, 15, 12, "operands", "control", sub="rs1 / PC / 0;\nrs2 / imm", size=8)
    d.box(85.05, 34.5, 15, 10.5, "decoder", "control", sub="mgpu_decode;\nhazard check", size=8)
    d.box(85.05, 48.5, 15, 12, "scoreboard", "local",
          sub="32 pending bits\nper warp: set\nin M, cleared at\nwriteback", size=8)
    d.wire([(82.7, 25), (85.05, 25)])
    d.wire([(82.7, ym), (85.05, ym)])
    d.wire([(92.55, 34.5), (92.55, 31)])
    d.wire([(92.55, 48.5), (92.55, 45)])
    # X: eight lanes of the same datapath.
    for k in (2, 1):
        d.ax.add_patch(FancyBboxPatch((102.4 + 0.6 * k, 19 + 0.6 * k), 20, 41,
                                      boxstyle="round,pad=0,rounding_size=0.8",
                                      fc=KIND["compute"][0], ec=KIND["compute"][1], lw=1.2, zorder=1.5))
    d.group(102.4, 19, 20, 41, "lane × 8", "compute", size=8.5, band=3.4)
    for i, t in enumerate(["ALU, branch", "MUL start", "FP simple", "address map", "CSR",
                           "next PC, depth"]):
        d.box(103.4, 23.2 + i * 5.9, 18, 4.8, t, "compute", size=8)
    d.wire([(100.05, 25), (102.4, 25)])
    d.wire([(100.05, ym), (102.4, ym)])
    # M: the multiply ends; the fault with the highest priority.
    d.box(125.75, 24, 10, 10, "MUL end", "compute", size=8)
    d.box(125.75, 36.5, 10, 10.5, "faults", "control", sub="cause,\nlowest lane", size=8)
    d.wire([(122.4, 31.5), (125.75, 31.5)])
    d.wire([(122.4, ym), (125.75, ym)])
    # W: every instruction commits (or is replayed).
    d.box(138.1, 26, 9, 26, "commit", "control", sub="writes rd;\nnext PCs;\nretire or\nreplay", size=8)
    d.wire([(135.75, 29), (138.1, 29)])
    d.wire([(135.75, ym), (138.1, ym)])
    d.wire([(142.6, 26), (142.6, 12.2), (80, 12.2), (80, 19)], "rd write (W or writeback buffer)",
           at=(111, 12.2), size=7.3)

    # Long instructions, the writeback buffer and the return paths.
    d.group(82, 66, 44, 32.5, "long instructions (from X)", "plain", size=8.5, band=3.5)
    d.box(84, 72, 11, 8.5, "skid", "access", sub="1 entry", size=8)
    d.box(97, 72, 27, 8.5, "mgpu_lsu", "access", mono=True,
          sub="shared 2 × 16 KB, L1 8 KB;\nlines to mem_arb", size=8)
    d.box(84, 82.5, 40, 7, "mgpu_divsq", "compute", mono=True,
          sub="div, rem, fdiv, fsqrt: one lane at a time", size=8)
    d.box(84, 91.5, 40, 6, "mgpu_fpu", "compute", mono=True,
          sub="64-entry queue → 4 FMA (6 stages) → 16-entry queue", size=8)
    d.wire([(112, 61.2), (112, 66)])
    d.wire([(95, 76.25), (97, 76.25)])
    d.box(129, 70, 19, 28, "writeback buffer", "control",
          sub="priority:\ndivider, LSU,\nFPU; one result\nper free W slot", size=8.5)
    for y in (76.25, 86, 94.5):
        d.wire([(124, y), (129, y)])
    d.wire([(138.5, 70), (138.5, 52)])
    d.box(35, 67, 21, 11, "mgpu_minkey", "control", mono=True,
          sub="next issue PC, mask:\nmin {15 − depth, PC}", size=8)
    d.box(35, 82, 21, 13, "lane state (M9K)", "local", sub="PC and call depth\nof each lane", size=8)
    d.wire([(45.5, 82), (45.5, 78)])
    d.wire([(35, 72.5), (33.2, 72.5), (33.2, 26.8), (35.5, 26.8)])
    d.wire([(147.1, 45), (149.2, 45), (149.2, 100.8), (45.5, 100.8), (45.5, 95)],
           "commit: lane PCs, depths, live and bar bits", at=(100, 100.8), size=7.3)
    d.box(59, 67, 20, 13, "barrier", "control",
          sub="a lane waits at bar;\nthe half goes on when\nall live warps wait", size=8)
    d.wire([(57.5, 100.8), (57.5, 73.5), (59, 73.5)])
    d.dot(57.5, 100.8)
    d.wire([(61, 67), (61, 53.4), (52.5, 53.4)])
    d.box(59, 83, 20, 14.5, "replay", "control",
          sub="hazard, full skid,\nbusy divider or\nfull FPU queue: the\nwarp waits and\nissues again", size=8)
    d.key(4, 108, cols=3, dx=40)
    d.save("micro", png)


def system(png):
    """The board, the FPGA top level (mgpu_top) and the host."""
    d = Diagram(115, 165, "MGPU v6: system on the DE10-Lite board")
    d.group(2.5, 8, 76, 17, "Host PC", "host")
    d.box(4.5, 13.5, 33, 9.5, "mgpu.py", "host", mono=True, sub="load, launch, read;\ndemo, live, snap")
    d.box(42.5, 13.5, 34, 9.5, "JTAG UART driver", "host", sub="intel-jtag-uart")
    d.wire([(37.5, 18.2), (42.5, 18.2)], head="both")
    d.box(83, 10.5, 29.5, 13, "USB Blaster", "host", sub="on the board,\nUSB to JTAG")
    d.wire([(76.5, 18.2), (83, 18.2)], head="both")

    d.group(2.5, 30, 110, 98, "MAX 10 FPGA (10M50) · mgpu_top · one 75 MHz clock", "plain")
    d.box(7, 37, 30, 10, "bus decode", "control", sub="address bits 31:28")
    d.box(42, 37, 30, 10, "host_if", "control", mono=True, sub="WRITE / READ commands")
    d.box(77, 37, 32, 10, "JTAG UART", "access", sub="alt_jtag_atlantic")
    d.wire([(97.75, 23.5), (97.75, 37)], head="both")
    d.wire([(37, 42), (42, 42)], head="both")
    d.wire([(72, 42), (77, 42)], head="both")

    d.box(7, 53, 39, 9, "IMEM 8 KB", "local", sub="kernel code (M9K)")
    d.wire([(13, 47), (13, 53)], "write", at=(18.5, 50))

    d.group(7, 67, 39, 39, "mgpu_core · 16 warps × 8 lanes", "compute", size=8.5)
    d.box(8.5, 73, 18, 15, "scheduler", "control", sub="7 stages,\nscoreboard,\nMinSP-PC", size=9)
    d.box(27.5, 73, 17, 15, "registers", "local", sub="512 × 32 bit\nper lane,\n3 read ports", size=9)
    d.box(8.5, 89.5, 18, 15, "lanes × 8", "compute", sub="ALU, MUL, FP;\nFPU (4 FMA),\ndivider", size=9)
    d.box(27.5, 89.5, 17, 15, "mgpu_lsu", "access", mono=True, sub="coalescer,\nL1 8 KB, shared\n2 × 16 KB", size=9)
    d.wire([(26.5, 62), (26.5, 67)], "fetch", at=(32, 64.5))

    d.group(58, 53, 51, 37, "mgpu_ctrl · 0xF000_0000", "control", size=9)
    d.box(59.5, 58.5, 24, 15, "launch regs", "control", sub="entry, argp,\nbdim, gdim,\nstatus, VGA", size=9)
    d.box(84.5, 58.5, 23, 15, "dispatcher", "control", sub="blocks to the core,\n2 in flight", size=9)
    d.box(59.5, 74.5, 24, 14, "launch queue", "control", sub="LAUNCH, SHOW,\nJUMP, END", size=9)
    d.box(84.5, 74.5, 23, 14, "counters", "control", sub="18 events,\n40 bit", size=9)
    d.wire([(30, 47), (30, 50), (72, 50), (72, 53)])
    d.wire([(58, 77), (46, 77)], "blocks", at=(52, 75))
    d.wire([(46, 83), (58, 83)], "events", at=(52, 85))

    d.box(80, 95, 29, 13, "vga_scan", "access", mono=True, sub="320 × 240 × 16 bit,\npixels doubled,\nline buffer")
    d.box(7, 111, 64, 7, "mem_arb · 4 clients, round robin", "access", size=9)
    d.box(80, 112, 29, 13, "PLL", "control", sub="50 → 75 MHz;\nSDRAM clock\n(phase shift)")
    d.wire([(7, 42), (4.5, 42), (4.5, 114.5), (7, 114.5)], "0 host", at=(4.5, 85), rot=90)
    d.wire([(26.5, 106), (26.5, 111)], "1 core", at=(32, 108.5))
    d.wire([(80, 101.5), (76, 101.5), (76, 114.5), (71, 114.5)], "2 scan-out", at=(76, 108.5), rot=90)
    d.wire([(65, 88.5), (65, 111)], "3 queue", at=(65, 100))
    d.box(15, 120.5, 48, 6, "sdram_ctrl · 16-byte lines, CL2", "access", size=8.5)
    d.wire([(39, 118), (39, 120.5)], head="both")

    d.box(15, 133, 48, 11, "SDRAM 64 MB", "global", sub="16-bit bus, off the FPGA")
    d.wire([(39, 126.5), (39, 133)], head="both")
    d.group(68, 133, 44.5, 18, "VGA port", "host", size=9)
    d.box(70, 139.5, 19, 9.5, "DAC", "host", sub="4 bit R, G, B")
    d.box(91.5, 139.5, 19, 9.5, "monitor", "host", sub="640 × 480")
    d.wire([(109, 101.5), (111, 101.5), (111, 130), (79.5, 130), (79.5, 139.5)])
    d.wire([(89, 144.2), (91.5, 144.2)])
    d.key(4, 157)
    d.save("system", png)


def core(png):
    """The core pipeline (mgpu_core) with its long-latency units."""
    d = Diagram(115, 132, "mgpu_core: one 7-stage pipeline shared by 16 warps")
    names = [("S", "select"), ("F", "fetch"), ("D", "read"), ("R", "decode"), ("X", "execute"),
             ("M", "multiply"), ("W", "commit")]
    cw, x0 = 15.6, 3
    for i, (s, n) in enumerate(names):
        d.cell(x0 + i * cw, 8.5, cw - 1, 5, "plain")
        d.text(x0 + i * cw + (cw - 1) / 2, 11, f"{s}  {n}", size=9, weight="bold", va="center_baseline")
    stages = [("warp select", "control", "ready warp,\nround robin;\nissue PC, mask"),
              ("fetch", "local", "IMEM\n8 KB"),
              ("RF read", "local", "rs1, rs2,\nscoreboard\ncopy"),
              ("decode", "control", "operands,\nhazard check\n(rs1-3, rd)"),
              ("execute × 8", "compute", "ALU, branch,\naddress, CSR,\nFP simple, MUL"),
              ("MUL, faults", "compute", "MUL end;\nfault priority;\nscoreboard set"),
              ("commit", "control", "next PC;\nrd (short\ninstructions)")]
    for i, (lab, kind, sub) in enumerate(stages):
        d.box(x0 + i * cw, 16, cw - 1, 17, lab, kind, sub=sub, size=8.5)
        if i:
            d.wire([(x0 + i * cw - 1, 24.5), (x0 + i * cw, 24.5)])

    d.box(3, 41, 30.2, 16, "warp state × 16", "control",
          sub="issue PC, issue mask, live,\nbarrier wait; scoreboard:\n32 pending bits per warp", size=9)
    d.wire([(10.8, 41), (10.8, 33)], "ready", at=(15, 37))
    d.box(34.2, 41, 30.2, 16, "register file", "local",
          sub="3 copies (rs1, rs2, rs3) ×\n8 lanes × 512 × 32 bit\n(2 M9K per lane each)", size=9)
    d.wire([(41.6, 33), (41.6, 41)], "addresses", at=(41.6, 37))
    d.wire([(57.4, 41), (57.4, 33)], "operands", at=(57.4, 37))

    d.group(65.4, 39, 47, 43, "long instructions", "plain", size=9)
    d.box(67, 45, 14, 10, "skid", "access", sub="buffer,\n1 entry", size=8.5)
    d.box(84, 45, 27, 10, "mgpu_lsu", "access", mono=True, sub="memory, 4 load slots")
    d.wire([(81, 50), (84, 50)])
    d.box(67, 57.5, 44, 10, "mgpu_divsq", "compute", mono=True,
          sub="one divider: div, rem, fdiv, fsqrt;\nlanes in turn, about 35 cycles each")
    d.box(67, 70, 44, 10, "mgpu_fpu", "compute", mono=True,
          sub="64-entry queue → 4 FMA units\n(6 stages) → 16-entry queue")
    d.wire([(72.4, 33), (72.4, 39)], None)
    d.text(87, 36, "loads, stores, AMOs,\ndivides, long FP", size=8)

    d.box(65.4, 88, 47, 11, "writeback buffer", "control",
          sub="priority: divider, LSU, FPU; writes rd\nin a free W slot; clears the scoreboard bit")
    d.wire([(89, 82), (89, 88)])
    d.wire([(65.4, 93.5), (49.3, 93.5), (49.3, 57)], "late results", at=(57, 93.5))

    d.box(3, 104, 30.2, 13, "mgpu_minkey", "control", mono=True,
          sub="key = {15 − call depth, PC} over\nthe live lanes; the min key issues")
    d.box(34.2, 104, 30.2, 13, "lane state (M9K)", "local",
          sub="PC and call depth of\neach lane, per warp")
    d.wire([(111.2, 24.5), (113, 24.5), (113, 110.5), (64.4, 110.5)], "next PC of each lane", at=(89, 110.5))
    d.wire([(34.2, 110.5), (33.2, 110.5)])
    d.wire([(18.1, 104), (18.1, 57)], "next issue\nPC, mask", at=(18.1, 80))
    d.key(4, 123)
    d.save("core", png)


def simt(png):
    """Threads, warps and blocks: how a launch maps to the two halves of the core."""
    d = Diagram(115, 136, "Threads, warps and blocks (v6)")
    d.group(2.5, 8, 33, 72, "launch", "control", size=9.5)
    d.text(19, 17.8, "gdim blocks of\nbdim threads\n(bdim ≤ 64)", size=8.5)
    for i, t in enumerate(["block 0 → half 0", "block 1 → half 1", "block 2 → half 0",
                           "block 3 → half 1", "…", "block gdim − 1"]):
        d.box(5, 23 + i * 7, 28, 5.6, t, "plain" if t == "…" else "compute", size=8.5)
    d.text(19, 71.5, "dispatcher: 2 blocks\nin flight; when a block\nends, the next block\nstarts in its half", size=8.5)

    d.group(40, 8, 72.5, 90, "mgpu_core", "compute", size=9.5)
    for h in (0, 1):
        x = 42 + h * 35.5
        d.group(x, 14, 33.5, 82, f"half {h}: warps {8 * h}–{8 * h + 7}", "compute", size=8.5)
        d.text(x + 18.5, 21.5, "lane 0 … lane 7", size=7.5)
        for w in range(8):
            d.text(x + 3.2, 25.5 + w * 3.4, f"w{8 * h + w}", size=7.5)
            for ln in range(8):
                hl = (h == 0 and w == 1 and ln == 5)
                d.cell(x + 6.5 + ln * 3.2, 24 + w * 3.4, 3.2, 3.0, "control" if hl else "plain")
        d.text(x + 16.8, 55, "one block of up to\n64 threads", size=8)
        d.box(x + 1.5, 61, 30.5, 9, "shared memory", "local", sub="16 KB, 8 banks", size=8.5)
        d.box(x + 1.5, 72, 30.5, 9, "barrier", "control", sub="all live warps of the half", size=8.5)
        d.box(x + 1.5, 83, 30.5, 10, "block number", "control", sub="faults stop only\nthis half", size=8.5)
    d.wire([(35.5, 53), (40, 53)])
    d.text(57.5, 104, "Thread tid of a block runs in warp tid / 8 of its half, lane tid % 8; the orange\n"
           "lane is tid 13 in half 0: warp 1, lane 5. Thread slot = warp × 8 + lane (0–127).", size=8.5)

    d.group(2.5, 111, 110, 22, "register file: the RAM of one lane (8 lanes × 3 copies, 2 M9K each)", "local", size=9)
    for w in range(16):
        d.cell(5 + w * 6.6, 118, 6.6, 6, "local" if w % 2 else "plain", f"w{w}", size=7.5)
    d.text(57.5, 128.5, "512 entries = 16 warps × 32 registers (x0–x31); the core never writes x0, so it reads 0",
           size=8.5)
    d.save("simt", png)


def divergence(png):
    """MinSP-PC: an if/else in one warp, cycle by cycle."""
    d = Diagram(115, 92, "Branch divergence: MinSP-PC (v6)")
    d.group(2.5, 8, 48, 60, "kernel code (RV32)", "plain", size=9)
    code = [("0x40", "bge  t0,t1,0x50", "if (tid < 4)"), ("0x44", "addi a0,a0,1", "  a = a + 1"),
            ("0x48", "slli a0,a0,2", "  a = a << 2"), ("0x4c", "jal  x0,0x58", "else"),
            ("0x50", "addi a0,a0,-1", "  a = a - 1"), ("0x54", "sub  a0,x0,a0", "  a = -a"),
            ("0x58", "sw   a0,0(a1)", "out[tid] = a")]
    for i, (pc, ins, src) in enumerate(code):
        y = 17 + i * 6.2
        d.text(4.5, y, pc, size=8.5, mono=True, ha="left", color="#666666")
        d.text(12, y, ins, size=8.5, mono=True, ha="left")
        d.text(37, y, src, size=8.5, ha="left", color="#2E6B30")
    d.text(26.5, 61.5, "t0 = tid, t1 = 4. GCC keeps the blocks\nin source order (-fno-reorder-blocks).", size=8)

    d.group(54, 8, 58.5, 60, "one warp of 8 lanes, instruction by instruction", "plain", size=9)
    d.text(60.5, 15.5, "PC", size=8.5, weight="bold")
    for ln in range(8):
        d.text(69 + ln * 3.4, 15.5, f"L{ln}", size=8, weight="bold")
    rows = [("0x40", range(8), "4–7 branch"), ("0x44", range(4), ""), ("0x48", range(4), ""),
            ("0x4c", range(4), "0–3 → 0x58"), ("0x50", range(4, 8), "0x50 < 0x58"),
            ("0x54", range(4, 8), ""), ("0x58", range(8), "all again")]
    for i, (pc, lanes, note) in enumerate(rows):
        y = 18.5 + i * 6.2
        d.text(60.5, y + 2.3, pc, size=8.5, mono=True)
        for ln in range(8):
            d.cell(67.5 + ln * 3.4, y, 3.0, 4.6, "compute" if ln in lanes else "plain")
        if note:
            d.text(96.5, y + 2.3, note, size=8, ha="left")
    d.cell(60, 63.5, 3, 2.6, "compute")
    d.text(64, 64.8, "issues", size=8, ha="left")
    d.cell(76, 63.5, 3, 2.6, "plain")
    d.text(80, 64.8, "waits (its PC is higher)", size=8, ha="left")
    d.box(2.5, 73, 110, 15, "rule: mgpu_minkey, in the 2 cycles after each commit", "control",
          sub="Each lane keeps its own PC and call depth. Over the live lanes the key is {15 − call depth, PC};\n"
              "the lanes with the smallest key issue together. A deeper call runs first, otherwise the lowest\n"
              "PC, so the lanes meet again at the join (0x58) without a reconvergence stack.", size=9.5)
    d.save("divergence", png)


def lsu(png):
    """The load-store unit: shared memory, coalescer, L1 and the SDRAM path."""
    d = Diagram(115, 122, "mgpu_lsu: load-store unit (v6)")
    d.box(3, 9, 30, 10, "skid buffer", "access", sub="1 entry, from X")
    d.box(40, 9, 72.5, 10, "front end", "control",
          sub="one warp instruction at a time: shared lanes first, then SDRAM lanes; 4 load slots")
    d.wire([(33, 14), (40, 14)])

    d.group(3, 25, 50, 58, "shared lanes (0x1000_0000)", "local", size=9)
    d.box(5, 31, 46, 12, "bank select", "control",
          sub="bank = address bits 4:2; leader = the lowest\npending lane; a load serves every lane\nthat reads the leader's word")
    for hrow in (0, 1):
        y = 47 + hrow * 8
        d.text(10, y + 2.8, f"half {hrow}", size=7.5)
        for b in range(8):
            d.cell(15.5 + b * 4.3, y, 4.0, 5.6, "local", f"B{b}", size=6.8)
    d.text(28, 64.5, "8 banks × 512 words per half (16 KB);\naddress bit 14 selects the half", size=7.5)
    d.box(5, 69, 46, 11, "AMO", "compute", sub="read the words, write the new words\nin the next cycle (2 cycles per pass)")
    d.wire([(48, 19), (48, 22), (28, 22), (28, 25)])

    d.group(58, 25, 54.5, 58, "global and LOCAL lanes (SDRAM)", "access", size=9)
    d.box(60, 31, 50.5, 12, "G0: coalescer", "control",
          sub="group = the lowest pending lane and all lanes\nin its 16-byte line; read the L1 tag and data")
    d.box(60, 47, 23, 15, "L1 8 KB", "local", sub="512 × 16 B,\ndirect mapped,\nwrite through")
    d.box(86, 47, 24.5, 15, "G1: tag", "control", sub="hit: data;\nmiss: read;\nstore: line write")
    d.wire([(71.5, 43), (71.5, 47)])
    d.wire([(83, 54.5), (86, 54.5)])
    d.box(60, 66, 50.5, 14, "in-order queue (4 lines)", "access",
          sub="each response to its lanes; the fill goes to L1\n(fill buffer); stores are posted")
    d.wire([(98, 62), (98, 66)])
    d.wire([(85, 19), (85, 25)])

    d.box(58, 89, 54.5, 9, "mem_arb client 1 → sdram_ctrl", "access", size=9)
    d.wire([(85, 80), (85, 89)], head="both")
    d.box(3, 89, 50, 9, "extractor", "control", sub="bank data, L1 hits and fills → lane values")
    d.wire([(28, 83), (28, 89)])
    d.wire([(60, 73), (55, 73), (55, 95.5), (53, 95.5)])
    d.wire([(60, 58), (57, 58), (57, 91.5), (53, 91.5)])
    d.wire([(28, 98), (28, 104)], "to the writeback buffer", at=(28, 106))
    d.key(4, 113)
    d.save("lsu", png)


def demo(png):
    """The 3D demo on the launch queue: command ring, stages, triple buffering."""
    d = Diagram(115, 150, "3D demo from the launch queue (v6)")
    d.box(3, 9, 50, 11, "mgpu.py demo (once)", "host", mono=True,
          sub="writes the kernel, the mesh and the\ncommand ring, then starts the queue")
    d.box(62, 9, 50.5, 11, "mgpu_ctrl launch queue", "control",
          sub="reads one 16-byte command at a time\n(arbiter client 3); no host in the loop")
    d.group(3, 26, 109.5, 44, "command ring in SDRAM: one turn of the torus, 120 frames", "global", size=9)
    cmds = [("LAUNCH", "vertex"), ("LAUNCH", "setup"), ("LAUNCH", "bin"), ("LAUNCH", "raster"), ("SHOW", "")]
    for r, (frame, fb) in enumerate([("frame 0", "fb 0"), ("frame 1", "fb 1"), ("frame 2", "fb 2")]):
        y = 33 + r * 8.5
        d.text(10, y + 3, frame, size=8.5)
        for c, (op, st) in enumerate(cmds):
            lab = f"{op} {st}" if st else f"SHOW {fb}"
            d.cell(18 + c * 18.5, y, 17.5, 6, "control" if op == "LAUNCH" else "access", lab, size=7.5)
    d.text(57, 59.5, "…  frame 119 (fb 2)", size=8.5)
    d.cell(18, 63, 17.5, 5, "control", "JUMP frame 0", size=7.5)
    d.wire([(53, 14.5), (62, 14.5)], dash=True)
    d.wire([(28, 20), (28, 26)])
    d.wire([(87, 26), (87, 20)])

    d.group(3, 76, 109.5, 32, "one frame: four launches of gfx.c (64 threads per block)", "compute", size=9)
    stages = [("vertex", "8 blocks, 1 thread\nper vertex (504):\nrotate, project, light", "36,050"),
              ("setup", "16 blocks, 1 thread\nper triangle (1,008):\ncull, edges, planes", "133,687"),
              ("bin", "1 block: triangles\nper 16 × 16 tile\n(shared atomics)", "59,925"),
              ("raster", "300 blocks, one\nper tile: edge and\ndepth tests", "763,976")]
    for i, (n, sub, cyc) in enumerate(stages):
        x = 5 + i * 26.8
        d.box(x, 82, 25, 18, n, "compute", sub=sub, size=9)
        d.text(x + 12.5, 103.5, f"{cyc} cycles", size=8)
        if i:
            d.wire([(x - 1.8, 91), (x, 91)])
    d.group(3, 114, 109.5, 31, "triple buffering and scan-out (an example moment)", "access", size=9)
    for i, t in enumerate(["on the screen", "drawn, waiting", "being drawn"]):
        d.box(5 + i * 22, 120, 20, 10, f"fb {i}", "global", sub=t, size=9)
    d.box(72, 120, 38, 10, "vga_scan", "access", mono=True, sub="640 × 480 at 60.10 Hz")
    d.wire([(15, 130), (15, 132.5), (91, 132.5), (91, 130)], "line reads", at=(53, 132.5))
    d.text(57.5, 139.5, "SHOW waits until the framebuffer of the previous SHOW is on the screen.\n"
           "Board: 60.10 frames/s shown, 80.6 frames/s rendered (cycles: simulation, one frame)", size=8.5)
    d.save("demo", png)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    ap.add_argument("--png", type=Path, help="also write PNG previews to this directory")
    a = ap.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    for f in (micro, system, core, simt, divergence, lsu, demo):
        f(a.png)
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
