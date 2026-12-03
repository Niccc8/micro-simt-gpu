"""Whole-core trace tests: every benchmark kernel, RTL against the ISA simulator."""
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


FP = list(M.FPK) if V >= 5 else []


@pytest.mark.parametrize("name", FP)
def test_fp(name):
    launch = M.FPK[name](V)
    res = coretest.run(launch, V, name)
    c = res["counters"]
    flop = launch.meta.get("flop")
    peak = f" fp_peak={flop / (8 * c['cycles']):.3f}" if flop else ""
    print(f"{name}: cycles={c['cycles']}{peak} {c}")
