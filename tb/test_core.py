"""Whole-core trace tests: every benchmark kernel, RTL against the ISA simulator."""
import numpy as np
import pytest

import coretest
import mgpulib as M
import sim

V = sim.VERSION


@pytest.mark.parametrize("name", list(M.BENCHMARKS))
def test_kernel(name):
    res = coretest.run(M.BENCHMARKS[name](V), V, name)
    c = res["counters"]
    print(f"{name}: cycles/instr={c['cycles'] / c['issued']:.2f} {c}")


DIV = list(M.DIVERGENT) if V >= 2 else []


@pytest.mark.parametrize("name", DIV)
def test_divergent(name):
    res = coretest.run(M.DIVERGENT[name](V), V, name)
    c = res["counters"]
    print(f"{name}: cycles={c['cycles']} simt_eff={c['lanes'] / (8 * c['issued']):.3f}")


MEM = list(M.MEMSYS) if V >= 3 else []


@pytest.mark.parametrize("name", MEM)
def test_memsys(name):
    launch = M.MEMSYS[name](V)
    res = coretest.run(launch, V, name)
    c = res["counters"]
    print(f"{name}: cycles={c['cycles']} {c}")


def test_queue():
    """v6 launch queue: the 36 launches of a bitonic sort run from SDRAM commands."""
    if V < 6:
        pytest.skip("the launch queue starts in v6")
    coretest.run(M.bitonic(V, n=256), V, "queue_bitonic", queue=True)


BAR_DIVERGENT = """    .text
    .globl mgpu_kernel
mgpu_kernel:                      # a0 = out (64 words)
    csrr t0, 0xcc0                # tid
    slli t2, t0, 2
    lui  t3, 0x10000              # SHARED
    add  t4, t3, t2               # &s[tid]
    addi t5, t0, 100
    andi t1, t0, 1
    bnez t1, 2f                   # odd lanes: their store is after the barrier in the code
    sw   t5, 0(t4)
1:  .insn r 0x0b, 1, 0, x0, x0, x0   # bar
    xori t6, t0, 1
    slli t6, t6, 2
    add  t6, t3, t6
    lw   a1, 0(t6)                # s[tid ^ 1]
    add  a2, a0, t2
    sw   a1, 0(a2)
    ret
2:  sw   t5, 0(t4)
    j    1b
"""


def test_bar_divergent():
    """v6 (D-59): a lane that reaches `bar` waits for the other live lanes of its warp, also
    when they reach the barrier from code at a higher PC (MinSP-PC runs the lowest PC first)."""
    if V < 6:
        pytest.skip("the per-lane barrier wait starts in v6")
    src = M.BUILD / "asm" / f"v{V}" / "bar_divergent.S"
    src.parent.mkdir(parents=True, exist_ok=True)
    src.write_text(BAR_DIVERGENT)
    heap = M.Heap()
    out = heap.zeros(4 * 64)

    def check(outs):
        got = np.frombuffer(outs["out"], np.uint32)
        M._expect("bar_divergent.out", got, (np.arange(64, dtype=np.uint32) ^ 1) + 100)

    launch = M.Launch("bar_divergent", M.build_kernel(src, V), 64, 1, heap.items,
                      {"out": (out, 4 * 64)}, check, argp=out)
    coretest.run(launch, V, "bar_divergent")


FP = list(M.FPK) if V >= 5 else []


@pytest.mark.parametrize("name", FP)
def test_fp(name):
    launch = M.FPK[name](V)
    res = coretest.run(launch, V, name)
    c = res["counters"]
    flop = launch.meta.get("flop")
    peak = f" fp_peak={flop / (8 * c['cycles']):.3f}" if flop else ""
    print(f"{name}: cycles={c['cycles']}{peak} {c}")
