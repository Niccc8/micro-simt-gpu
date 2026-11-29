"""Fast area check with Yosys: generic synthesis to LUT4 + DFF, memories kept as RAM cells.

Usage: python3 synth/yosys_area.py [top] [-Gname=value ...]
Prints one JSON line: lut (all LUT1-LUT4), dff, mem_cells, mul_cells (DSP multipliers). The LUT count estimates MAX 10
logic elements (an LE is one LUT4 plus one register); Quartus gives the real number.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
args = [a for a in sys.argv[1:] if not a.startswith("-G")]
top = args[0] if args else "mgpu_top"
params = [a[2:].split("=") for a in sys.argv[1:] if a.startswith("-G")]
files = sorted(str(p) for d in ("common", "core", "mem", "soc")
               for p in (ROOT / "rtl" / d).glob("*.v"))
chparam = "".join(f"chparam -set {k} {v} {top}; " for k, v in params)
script = (f"read_verilog -I{ROOT}/rtl/common {' '.join(files)}; {chparam}"
          f"synth -top {top} -flatten -run begin:fine; memory -nomap; opt -full; "
          # Multipliers go to DSP blocks on the FPGA: keep them as one opaque cell type.
          "chtype -set $__MUL_DSP t:$mul t:$macc t:$macc_v2; techmap; "
          "opt -fast; abc -lut 4; opt_clean; tee -o /dev/stdout stat -width")
out = subprocess.run(["yosys", "-q", "-p", script], capture_output=True, text=True)
if out.returncode:
    sys.exit(out.stderr[-3000:])
cells = {name: int(n) for n, name in re.findall(r"^\s+(\d+)\s+(\$\S+)\s*$", out.stdout, re.M)}
print(json.dumps({
    "top": top, "params": dict(params),
    "lut": sum(n for c, n in cells.items() if c.startswith("$lut")),
    "dff": sum(n for c, n in cells.items() if "DFF" in c),
    "mem_cells": cells.get("$mem_v2", 0),
    "mul_cells": cells.get("$__MUL_DSP", 0),
}))
