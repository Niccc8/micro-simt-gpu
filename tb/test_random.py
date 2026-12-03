"""Random-program and directed fault tests: RTL against the ISA simulator.

Random programs: MGPU_RANDOM_N programs (default 20), seeds derived from MGPU_SEED.
Fault tests: one small program per fault cause; RTL and ISA simulator must report the same
cause, PC, thread slot and block.
"""
import os
import random

import numpy as np
import pytest

import coretest
import mgpu_isa as isa
import mgpulib as M
import randprog
import sim

V = sim.VERSION
N_RANDOM = int(os.environ.get("MGPU_RANDOM_N", "20"))
BASE_SEED = int(os.environ.get("MGPU_SEED", random.randrange(1, 2**31)))


def asm_launch(name: str, body: str, seed: int, bdim: int = 64, gdim: int = 2) -> M.Launch:
    src = M.BUILD / "asm" / f"v{V}" / f"{name}.S"
    src.parent.mkdir(parents=True, exist_ok=True)
    src.write_text(body)
    rng = np.random.default_rng(seed)
    nbytes = 256 * 64 * gdim
    heap = M.Heap()
    scratch = heap.put(rng.integers(0, 256, nbytes, dtype=np.uint8))
    return M.Launch(name, M.build_kernel(src, V), bdim, gdim,
                    heap.items, {"scratch": (scratch, nbytes)}, lambda outs: None,
                    argp=scratch)


@pytest.mark.parametrize("i", range(N_RANDOM))
def test_random_program(i):
    seed = BASE_SEED + i
    prog = randprog.generate(seed, V, n=150, diverge=False)
    ok = False
    try:
        coretest.run(asm_launch(f"rand_{i}", prog, seed), V, f"rand_{i}")
        ok = True
    finally:
        sim.record_seed("random_program", seed, ok)   # rerun: MGPU_SEED=<seed> MGPU_RANDOM_N=1


PRE = """    .text
    .globl mgpu_kernel
mgpu_kernel:
    csrr t0, 0xcc5          # lane
    addi t1, t0, -3
    seqz t1, t1             # t1 = 1 in lane 3 only
    add  t2, a0, t1         # misaligned in lane 3 only
"""

FAULTS = {
    "illegal_zero": (isa.ILLEGAL, ".word 0x00000000"),
    "illegal_csr_write": (isa.ILLEGAL, "csrw 0xcc0, t0"),
    "illegal_bar_v0": (isa.ILLEGAL, ".insn r 0x0b, 1, 0, x0, x0, x0"),
    "illegal_mul_v0": (isa.ILLEGAL, ".insn r 0x33, 0, 1, t3, t0, t0"),   # mul
    "ecall": (isa.ECALL, "ecall"),
    "ebreak": (isa.BREAKPOINT, "ebreak"),
    "load_misaligned_lane3": (isa.LOAD_MISALIGNED, "lh t3, 0(t2)"),
    "load_access": (isa.LOAD_ACCESS, "lui t3, 0x40000\n    lw t4, 0(t3)"),
    "store_misaligned_lane3": (isa.STORE_MISALIGNED, "sw t0, 0(t2)"),
    "store_imem": (isa.STORE_ACCESS, "sw t0, 0(x0)"),
    "divergence": (isa.DIVERGENCE, "beqz t1, 1f\n    nop\n1:  nop"),
    "fetch_misaligned": (isa.FETCH_MISALIGNED, "auipc t3, 0\n    jalr x0, 10(t3)"),
    "fetch_access": (isa.FETCH_ACCESS, "li t3, 0x2000\n    jr t3"),
    "shared_access": (isa.LOAD_ACCESS, "lui t3, 0x10004\n    lw t4, 0(t3)"),   # past 16 KB
    # v5 (Zfinx): frm = 5 in lane 3 only; a dynamic-rounding fadd.s faults in lane 3.
    "illegal_frm_lane3": (isa.ILLEGAL, "slli t3, t1, 2\n    add t3, t3, t1\n    csrw frm, t3\n"
                                       "    fadd.s t4, t0, t0, dyn"),
    "illegal_rm5": (isa.ILLEGAL, ".insn r 0x53, 5, 0, t3, t0, t0"),          # fadd.s, rm 5
    "illegal_fmv": (isa.ILLEGAL, ".insn r 0x53, 0, 0x70, t3, t0, x0"),       # fmv.x.w
    "illegal_fp_v4": (isa.ILLEGAL, ".insn r 0x53, 0, 0, t3, t0, t0"),        # fadd.s
    "illegal_fcsr_v4": (isa.ILLEGAL, "csrr t3, 0x001"),                      # fflags
    # v5 (Zaamo on shared memory only, D-15): store/AMO causes.
    "amo_global": (isa.STORE_ACCESS, "amoadd.w t3, t0, (a0)"),
    "amo_misaligned_lane3": (isa.STORE_MISALIGNED,
                             "lui t3, 0x10000\n    add t3, t3, t1\n    amoadd.w t4, t0, (t3)"),
}


@pytest.mark.parametrize("name", list(FAULTS))
def test_fault(name):
    cause, code = FAULTS[name]
    if V >= 1 and name == "illegal_mul_v0":
        pytest.skip("RV32M is legal from v1")
    if V >= 2 and name == "divergence":
        pytest.skip("divergence is legal from v2")
    if V >= 3 and name == "illegal_bar_v0":
        pytest.skip("bar is legal from v3")
    if V >= 5 and name in ("illegal_fp_v4", "illegal_fcsr_v4"):
        pytest.skip("Zfinx is legal from v5")
    if V < 5 and name in ("illegal_frm_lane3", "amo_global", "amo_misaligned_lane3"):
        pytest.skip("Zfinx starts in v5")
    body = PRE + "    " + code + "\n    ret\n"
    coretest.run(asm_launch(name, body, 7), V, f"fault_{name}", expect_fault=cause)


@pytest.mark.parametrize("reconv", ["minsp", "ipdom"])
@pytest.mark.parametrize("i", range(N_RANDOM if V >= 2 else 0))
def test_random_divergent(i, reconv):
    """Branches on per-thread values: warps split and reconverge (v2 onwards)."""
    seed = BASE_SEED + 100_000 + i
    prog = randprog.generate(seed, V, n=150, diverge=True)
    ok = False
    try:
        coretest.run(asm_launch(f"drand_{i}", prog, seed), V, f"drand_{i}_{reconv}",
                     reconv=reconv)
        ok = True
    finally:
        sim.record_seed(f"random_divergent_{reconv}", seed, ok)
