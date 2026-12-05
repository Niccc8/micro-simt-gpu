"""Collect the metrics of one MGPU version into results/v<N>/*.csv.

  sim.csv    one row per kernel run on the RTL (Verilator): cycles, IPC, SIMT efficiency ...
  synth.csv  one row per synthesis run: Quartus LEs, registers, M9K, multipliers, Fmax;
             Yosys LUT and DFF estimate.

Every row has the date, git hash, tool versions, seed and configuration, and a source label
("sim" or "synth"). Numbers are never typed in by hand.
Usage: python3 tools/collect_results.py <version> [--no-sim] [--no-synth]
"""
from __future__ import annotations

import csv
import datetime
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "tb"), str(ROOT / "tools"), str(ROOT / "isa-sim")]
os.environ["PYTHONPATH"] = os.pathsep.join(sys.path[:3])

VERSION = int(sys.argv[1]) if len(sys.argv) > 1 else int((ROOT / "VERSION").read_text())
os.environ["MGPU_VERSION"] = str(VERSION)
OUT = ROOT / "results" / f"v{VERSION}"
QDIR = ROOT / "fpga" / "de10lite" / "output_files"
CLK_MHZ = 75.0 if VERSION >= 6 else 50.0   # board clock (fpga/de10lite PLL setting)


def sh(cmd: list[str]) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True).stdout.strip()
    except OSError:
        return "n/a"


def tool_versions() -> dict:
    import cocotb
    return {
        "verilator": sh(["verilator", "--version"]).split(" rev")[0].replace("Verilator ", ""),
        "cocotb": cocotb.__version__,
        "gcc": sh(["riscv-none-elf-gcc", "-dumpversion"]),
        "yosys": sh(["yosys", "-V"]).split(" (")[0].replace("Yosys ", ""),
    }


def base_row(tools: dict) -> dict:
    git = sh(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"])
    # results/ changes during a run (seed log), so it does not count as a dirty tree.
    dirty = sh(["git", "-C", str(ROOT), "status", "--porcelain", "--untracked-files=no",
                "--", ".", ":!results"])
    return {"date": datetime.datetime.now().isoformat(timespec="seconds"),
            "git": git + ("-dirty" if dirty else ""), "version": f"v{VERSION}", **tools}


def append(path: Path, rows: list[dict]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    new = not path.exists()
    with open(path, "a", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]), lineterminator="\n")
        if new:
            w.writeheader()
        w.writerows(rows)


def collect_sim(tools: dict) -> None:
    import coretest
    import mgpulib as M
    import sim
    rows = []
    # Divergent kernels keep the "[minsp]" label of v2-v5 (one scheme from v6 on, D-54).
    runs = [(name, fn, name) for name, fn in M.BENCHMARKS.items()]
    if VERSION >= 2:
        runs += [(name, fn, f"{name}[minsp]") for name, fn in M.DIVERGENT.items()]
    if VERSION >= 3:
        runs += [(name, fn, name) for name, fn in M.MEMSYS.items()]
    if VERSION >= 5:
        runs += [(name, fn, name) for name, fn in M.FPK.items()]
    runs = [(n, f, lab, {}) for n, f, lab in runs]
    if VERSION >= 6:   # the bitonic sort from the launch queue (36 launches, D-56)
        runs.append(("queue_bitonic", lambda v: M.bitonic(v, n=256), "queue_bitonic",
                     {"queue": True}))
    if "--phases" in sys.argv:
        # saxpy_gs at 13 refresh phases: idle cycles before the launch, over one refresh
        # interval (389 cycles at 50 MHz). The board starts at an arbitrary phase.
        runs = [("saxpy_gs", M.saxpy_gs, f"phase:saxpy_gs:{d}", {"launch_delay": d})
                for d in [0] + [30 * i for i in range(1, 13)]]
    if VERSION >= 4 and "--sweeps" in sys.argv:
        # IPC against resident warps (block size 8 x w).
        sweep = {"matmul_g": lambda v, b: M.matmul_g(v, n=32, bdim=b),
                 "saxpy_gs": lambda v, b: M.saxpy_gs(v, n=4096, bdim=b, gdim=1),
                 "alu_loop": lambda v, b: M.alu_loop(v, threads=4 * b, bdim=b)}
        for k, f in sweep.items():
            for w in range(1, 9):
                runs.append((k, (lambda v, f=f, b=8 * w: f(v, b)), f"ipc_warps:{k}:rr:{w}", {}))
        # Ablation: LSU slots (1 = one load instruction in flight).
        for k in ("matmul_n", "saxpy_i", "transpose_p9", "matmul_t"):
            fn = {**M.BENCHMARKS, **M.MEMSYS}[k]
            for slots in (1, 2, 4):
                runs.append((k, fn, f"ablation:{k}:slots{slots}:rr", {"LsuSlots": slots}))
    for name, fn, label, params in runs:
        launch = fn(VERSION)
        seed = sim.pick_seed()
        os.environ["MGPU_SEED"] = str(seed)
        rtl_params = {k: v for k, v in params.items() if k not in ("launch_delay", "queue")}
        res = coretest.run(launch, VERSION, label.replace(":", "_"), params=rtl_params,
                           launch_delay=params.get("launch_delay", 0),
                           queue=params.get("queue", False))
        c = res["counters"]
        cyc, iss = c["cycles"], c["issued"]
        extra = "".join(f" {k}={v}" for k, v in params.items())
        rows.append({**base_row(tools), "seed": seed,
                     "config": f"v{VERSION} warps={16 if VERSION >= 6 else 8} lanes=8 imem=8KB sdram=CL2 "
                               f"clk={CLK_MHZ:g}MHz"
                               + (" reconv=minsp" if 2 <= VERSION <= 5 else "") + extra,
                     "kernel": label,
                     # v6: cycles of each launch step (3D demo: vertex, setup, bin, raster).
                     "size": json.dumps({**launch.meta, **({"step_cycles": [s["cycles"] for s in
                                         res["steps"]]} if len(res.get("steps", [])) == 4
                                         else {})}), "bdim": launch.bdim,
                     "gdim": launch.gdim, "cycles": cyc, "warp_instr": iss,
                     "lane_instr": c["lanes"], "mem_wait_cycles": c["mem_wait"],
                     "dram_rd_bytes": c["dram_rd_bytes"], "dram_wr_bytes": c["dram_wr_bytes"],
                     "cycles_per_instr": round(cyc / iss, 3), "ipc": round(iss / cyc, 4),
                     "simt_eff": round(c["lanes"] / (8 * iss), 4),
                     "time_us_at_clk": round(cyc / CLK_MHZ, 1),
                     # No-issue cycles by cause (SPEC section 8), from v1 on.
                     **{k: c.get(k, "") for k in ("stall_mem", "stall_dep", "stall_wb", "idle",
                                                  "replays")},
                     # v3 memory system: L1 load line groups, SDRAM requests of the core,
                     # extra shared passes, barrier stalls, SDRAM bandwidth in % of 100 MB/s.
                     **{k: c.get(k, "") for k in ("l1_hit", "l1_miss", "txn", "bank_conf",
                                                  "stall_bar")},
                     "dram_pct_peak": round(100 * (c["dram_rd_bytes"] + c["dram_wr_bytes"])
                                            / (2 * cyc), 2),
                     # v5: FPU busy cycles; FP peak = 4 FMA units x 2 FLOP per cycle; histogram
                     # elements per cycle; frames/s of the 3D demo at the clock.
                     "fpu_busy": c.get("fpu_busy", ""),
                     "fp_peak_pct": round(100 * launch.meta["flop"] / (8 * cyc), 2)
                     if "flop" in launch.meta else "",
                     "elem_per_cycle": round(launch.meta["elements"] / cyc, 4)
                     if "elements" in launch.meta else "",
                     "fps_at_clk": round(CLK_MHZ * 1e6 / cyc, 2) if name == "gfx3d" else "",
                     "source": "sim"})
        print(f"{label}: {cyc} cycles, {cyc / iss:.2f} cycles/instr, "
              f"SIMT efficiency {c['lanes'] / (8 * iss):.3f}")
    append(OUT / "sim.csv", rows)


def quartus_row(tools: dict, rev: str = "mgpu", qdir: Path = QDIR,
                reconv: str = "") -> dict | None:
    fit = qdir / f"{rev}.fit.summary"
    sta = qdir / f"{rev}.sta.rpt"
    fitrpt = qdir / f"{rev}.fit.rpt"
    if not (fit.exists() and sta.exists()):
        return None
    s = fit.read_text(errors="replace")
    num = lambda pat, txt: int(re.search(pat, txt).group(1).replace(",", ""))
    st = sta.read_text(errors="replace")
    fmax = re.search(r"Slow 1200mV 85C Model Fmax Summary.*?;\s*([\d.]+) MHz\s*;\s*([\d.]+) MHz"
                     r"\s*;\s*u_pll\|auto_generated\|pll1\|clk\[0\]", st, re.S)
    m9k = re.search(r";\s*M9Ks\s*;\s*(\d+)\s*/", fitrpt.read_text(errors="replace")) if fitrpt.exists() else None
    qver = re.search(r"Quartus Prime Version\s*:\s*(.*)", s)
    return {**base_row(tools), "quartus": qver.group(1).strip() if qver else "n/a",
            "tool": "quartus", "top": f"de10lite_top/{rev}", "device": "10M50DAF484C7G",
            "config": f"warps={16 if VERSION >= 6 else 8} lanes=8 imem=8KB" +
                      (f" reconv={reconv}" if reconv else ""),
            "le": num(r"Total logic elements\s*:\s*([\d,]+)", s),
            "registers": num(r"Total registers\s*:\s*([\d,]+)", s),
            "memory_bits": num(r"Total memory bits\s*:\s*([\d,]+)", s),
            "m9k": int(m9k.group(1)) if m9k else "",
            "mult9": num(r"Embedded Multiplier 9-bit elements\s*:\s*([\d,]+)", s),
            "fmax_mhz": float(fmax.group(2)) if fmax else "",
            "lut_yosys": "", "dff_yosys": "", "source": "synth"}


def collect_synth(tools: dict) -> None:
    rows = []
    q = quartus_row(tools, reconv="minsp" if VERSION >= 2 else "")   # one scheme from v6 (D-54)
    if q:
        rows.append(q)
    for top in ("mgpu_top", "mgpu_core"):
        y = json.loads(sh(["python3", str(ROOT / "synth/yosys_area.py"), top]).splitlines()[-1])
        r = {k: "" for k in (q or {})} if q else {}
        r.update({**base_row(tools), "quartus": "", "tool": "yosys", "top": top,
                  "device": "generic LUT4", "config": f"warps={16 if VERSION >= 6 else 8} lanes=8",
                  "le": "", "registers": "", "memory_bits": "", "m9k": "", "mult9": "",
                  "fmax_mhz": "", "lut_yosys": y["lut"], "dff_yosys": y["dff"],
                  "source": "synth"})
        rows.append(r)
    append(OUT / "synth.csv", rows)
    for r in rows:
        print({k: r[k] for k in ("tool", "top", "le", "m9k", "fmax_mhz", "lut_yosys")})


def collect_testfloat(tools: dict) -> None:
    """results/v<N>/testfloat.csv from the last tb/fp/run_testfloat.sh run (all units)."""
    txt = Path(os.environ.get("MGPU_BUILD", Path.home() / "mgpu-build")) / "fp" / "testfloat.txt"
    tf = sh([str(Path.home() / "tools/berkeley-testfloat-3/build/Linux-x86_64-GCC/testfloat_gen"),
             "-help"])
    rows = []
    base = base_row(tools)        # one time stamp for the whole run (report.py groups by it)
    for line in txt.read_text().splitlines():
        unit, op, rm, n, err = line.split()[:5]
        rows.append({**base, "testfloat": "3e (RISC-V specialization)" if tf else "n/a",
                     "unit": unit, "op": op, "rm": rm, "vectors": n, "errors": err,
                     "source": "sim"})
    append(OUT / "testfloat.csv", rows)
    print(f"testfloat: {len(rows)} runs, {sum(int(r['vectors']) for r in rows)} vectors, "
          f"{sum(int(r['errors']) for r in rows)} errors")


if __name__ == "__main__":
    tools = tool_versions()
    if "--testfloat" in sys.argv:
        collect_testfloat(tools)
        sys.exit(0)
    if "--no-sim" not in sys.argv:
        collect_sim(tools)
    if "--no-synth" not in sys.argv:
        collect_synth(tools)
