"""ISA simulator tests: kernels against NumPy, instruction semantics, and fault rules."""
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import mgpu_isa as isa  # noqa: E402
import mgpulib as M  # noqa: E402

import os  # noqa: E402

V = int(os.environ.get("MGPU_VERSION", (ROOT / "VERSION").read_text().strip()))


@pytest.mark.parametrize("name", list(M.BENCHMARKS))
def test_kernel_matches_numpy(name):
    launch = M.BENCHMARKS[name](V)
    outs, stats = M.run_isa(launch, V)
    launch.check(outs)
    assert stats.blocks == launch.gdim


@pytest.mark.parametrize("name", list(M.FPK) if V >= 5 else [])
def test_fp_kernel_matches_numpy(name):
    launch = M.FPK[name](V)
    outs, stats = M.run_isa(launch, V)
    launch.check(outs)


def test_alu_corners():
    assert isa.alu(0, True, 0, 1) == 0xFFFFFFFF                 # sub wraps
    assert isa.alu(5, True, 0x80000000, 31) == 0xFFFFFFFF       # sra fills sign
    assert isa.alu(5, False, 0x80000000, 31) == 1               # srl fills zero
    assert isa.alu(2, False, 0xFFFFFFFF, 0) == 1                # slt: -1 < 0
    assert isa.alu(3, False, 0xFFFFFFFF, 0) == 0                # sltu
    assert isa.alu(1, False, 1, 33) == 2                        # shift amount uses 5 bits


def test_mul_div_rules():
    assert isa.mul_div(4, 7, 0) == 0xFFFFFFFF                   # div by zero
    assert isa.mul_div(6, 7, 0) == 7                            # rem by zero
    assert isa.mul_div(4, 0x80000000, 0xFFFFFFFF) == 0x80000000  # overflow
    assert isa.mul_div(6, 0x80000000, 0xFFFFFFFF) == 0
    assert isa.mul_div(1, 0xFFFFFFFF, 0xFFFFFFFF) == 0          # mulh(-1,-1)
    assert isa.mul_div(4, (-7) & 0xFFFFFFFF, 2) == (-3) & 0xFFFFFFFF  # rounds to zero


def test_translate():
    cfg = isa.Config()
    assert isa.translate(cfg, 0x8000_0010) == 0x10
    assert isa.translate(cfg, 0x83F0_0000) is None              # backs LOCAL
    assert isa.translate(cfg, 0x2000_0004) == isa.LOCAL_PHYS + 4
    assert isa.translate(cfg, 0x2000_0000 + cfg.local_bytes) is None
    assert isa.translate(cfg, 0x0000_0000) is None              # IMEM is fetch only


def test_config_fault():
    m = isa.Machine()
    with pytest.raises(isa.Fault) as e:
        m.launch(0, 0, 0, 1)
    assert e.value.cause == isa.CONFIG
