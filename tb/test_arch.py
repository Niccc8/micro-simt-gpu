"""riscv-arch-test (ACT 4) self-checking tests on every resident thread.

Each ELF runs on one warp (one block of 8 threads, all 8 lanes) on the RTL (2 MB IMEM test
build) and on the ISA simulator. Both traces must match, and every thread must write 1 (pass)
to its result word. The tests' data is shared by all threads, so only the lanes of one warp,
which run in lockstep, may run it at once. (v5 ran 8 blocks of one warp one after another,
all on warp 0; v6 keeps two blocks resident, which would race, D-61.)
Build the ELFs first: make arch-elfs (see the Makefile).
"""
import os
from pathlib import Path

import numpy as np
import pytest

import coretest
import mgpulib as M
import sim

V = sim.VERSION
ELF_DIR = M.BUILD / "act" / "work" / f"mgpu-v{V}" / "elfs"
ELFS = sorted(ELF_DIR.rglob("*.elf")) if ELF_DIR.exists() else []
RESULT, THREADS, IMEM_AW = 0x83E0_0000, 8, 19


def check(outs):
    words = np.frombuffer(outs["result"], np.uint32)
    bad = np.flatnonzero(words != 1)
    assert len(bad) == 0, f"threads {bad.tolist()[:8]} did not pass (values {words[bad][:8]})"


@pytest.mark.skipif(not ELFS, reason=f"no ACT ELFs in {ELF_DIR}")
@pytest.mark.parametrize("elf", ELFS, ids=[p.stem for p in ELFS])
def test_arch(elf: Path):
    img = M.load_elf(elf, 1 << IMEM_AW)
    entry = img.symbols.get("rvtest_entry_point", 0)
    launch = M.Launch(elf.stem, elf, 8, THREADS // 8, [], {"result": (RESULT, 4 * THREADS)}, check,
                      argp=0, entry=entry, imem_aw=IMEM_AW)
    coretest.run(launch, V, f"arch_{elf.stem}")
