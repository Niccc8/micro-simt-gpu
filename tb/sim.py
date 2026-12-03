"""pytest-side helpers: build an RTL top with Verilator and run a cocotb test module.

Every run records its seed in results/<version>/seeds.csv, so a failing random test can be
run again with MGPU_SEED=<seed>.
"""
from __future__ import annotations

import csv
import datetime
import hashlib
import os
import random
import subprocess
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parents[1]
BUILD = Path(os.environ.get("MGPU_BUILD", ROOT / "build"))
VERSION = int(os.environ.get("MGPU_VERSION", (ROOT / "VERSION").read_text().strip()))
_PY = [str(ROOT / "tb"), str(ROOT / "tools"), str(ROOT / "isa-sim")]
sys.path[:0] = _PY
# The cocotb process inherits this environment; it imports the helpers from these folders.
os.environ["PYTHONPATH"] = os.pathsep.join(_PY + [os.environ.get("PYTHONPATH", "")])

RTL = sorted(str(p) for d in ("common", "core", "mem", "soc")
             for p in (ROOT / "rtl" / d).glob("*.v"))
MODELS = [str(ROOT / "tb/models/sdram_model.v"), str(ROOT / "tb/sim_top.v"),
          str(ROOT / "tb/sdram_tb.v")]


def git_hash() -> str:
    try:
        return subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"],
                              capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return "unknown"


def pick_seed() -> int:
    env = os.environ.get("MGPU_SEED")
    return int(env) if env else random.randrange(1, 2**31)


def record_seed(test: str, seed: int, passed: bool) -> None:
    out = ROOT / "results" / f"v{VERSION}" / "seeds.csv"
    out.parent.mkdir(parents=True, exist_ok=True)
    new = not out.exists()
    with open(out, "a", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        if new:
            w.writerow(["date", "git", "test", "seed", "result"])
        w.writerow([datetime.datetime.now().isoformat(timespec="seconds"), git_hash(), test,
                    seed, "pass" if passed else "FAIL"])


def run(top: str, module: str, parameters: dict | None = None, defines: dict | None = None,
        plusargs: list[str] | None = None, env: dict | None = None, seed: int | None = None,
        waves: bool = False) -> None:
    """Build `top` (cached per parameter set) and run cocotb test module `module`."""
    parameters = parameters or {}
    defines = defines or {}
    key = hashlib.sha1(repr((top, sorted(parameters.items()), sorted(defines.items()),
                             waves)).encode()).hexdigest()[:10]
    build_dir = BUILD / "sim" / f"{top}-{key}"
    runner = get_runner("verilator")
    runner.build(sources=RTL + MODELS, includes=[str(ROOT / "rtl/common"), str(ROOT / "rtl/core")], hdl_toplevel=top,
                 parameters=parameters, defines=defines, build_dir=build_dir,
                 build_args=["-Wno-fatal", "-O3", "--x-assign", "fast", "--x-initial", "fast"],
                 waves=waves, always=False)
    seed = pick_seed() if seed is None else seed
    passed = False
    try:
        results = runner.test(hdl_toplevel=top, test_module=module, build_dir=build_dir,
                              test_dir=build_dir, seed=seed, plusargs=plusargs or [],
                              extra_env=env or {},
                              waves=waves)
        from cocotb_tools.check_results import get_results
        _, failed = get_results(results)
        passed = failed == 0
        assert passed, f"{module}: {failed} cocotb test(s) failed (seed {seed})"
    finally:
        record_seed(f"{top}:{module}", seed, passed)
