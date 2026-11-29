"""Run one benchmark on the RTL of an earlier tag and add the row to that version's results.

Later versions add benchmarks. To compare like with like, this script measures a new
benchmark on the old RTL: it clones the tag, builds the Launch with the tag's own library,
runs it, and appends a row (source "sim", git = the tag's hash) to results/<tag>/sim.csv.

Usage: python3 tools/baseline_run.py <tag> <kernel-name> "<expression>"
  example: python3 tools/baseline_run.py v0 alu_long "M.alu_loop(0, iters=1024)"
"""
import csv
import datetime
import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
tag, name, expr = sys.argv[1], sys.argv[2], sys.argv[3]
clone = Path.home() / f"mgpu-tag-{tag}"
if not clone.exists():
    subprocess.run(["git", "clone", "-q", "--branch", tag, str(ROOT), str(clone)], check=True)
git = subprocess.run(["git", "-C", str(clone), "rev-parse", "--short", "HEAD"],
                     capture_output=True, text=True).stdout.strip()

code = f"""
import json, os, sys
sys.path[:0] = ["{clone}/tb", "{clone}/tools", "{clone}/isa-sim"]
os.environ["MGPU_VERSION"] = "{tag[1:]}"
os.environ["MGPU_BUILD"] = os.path.expanduser("~/mgpu-build-{tag}")
import coretest, mgpulib as M
launch = {expr}
res = coretest.run(launch, {tag[1:]}, "{name}")
print("RESULT " + json.dumps({{"c": res["counters"], "meta": launch.meta, "bdim": launch.bdim,
                              "gdim": launch.gdim}}))
"""
env = dict(os.environ, PYTHONPATH=f"{clone}/tb:{clone}/tools:{clone}/isa-sim")
out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, env=env,
                     cwd=str(clone / "tb"))
line = [ln for ln in out.stdout.splitlines() if ln.startswith("RESULT ")]
if not line:
    sys.exit(out.stdout[-2000:] + out.stderr[-2000:])
r = json.loads(line[-1][7:])
c = r["c"]
row = {"date": datetime.datetime.now().isoformat(timespec="seconds"), "git": git,
       "version": tag, "seed": "", "config": "baseline run from tag", "kernel": name,
       "size": json.dumps(r["meta"]), "bdim": r["bdim"], "gdim": r["gdim"],
       "cycles": c["cycles"], "warp_instr": c["issued"], "lane_instr": c["lanes"],
       "mem_wait_cycles": c["mem_wait"], "dram_rd_bytes": c["dram_rd_bytes"],
       "dram_wr_bytes": c["dram_wr_bytes"],
       "cycles_per_instr": round(c["cycles"] / c["issued"], 3),
       "ipc": round(c["issued"] / c["cycles"], 4),
       "simt_eff": round(c["lanes"] / (8 * c["issued"]), 4),
       "time_us_at_clk": round(c["cycles"] / 50.0, 1), "source": "sim"}
path = ROOT / "results" / tag / "sim.csv"
with open(path) as f:
    fields = next(csv.reader(f))
with open(path, "a", newline="") as f:
    csv.DictWriter(f, fieldnames=fields, extrasaction="ignore",
                   lineterminator="\n").writerow({k: row.get(k, "") for k in fields})
print(f"{tag} {name}: {c['cycles']} cycles, {c['issued']} warp instructions")
