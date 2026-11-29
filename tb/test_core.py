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
