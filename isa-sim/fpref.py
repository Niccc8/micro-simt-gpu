"""FP reference of the ISA simulator (v5, Zfinx single precision).

Rounded operations call SoftFloat 3e with the RISC-V specialization (isa-sim/fpref.c, built
by tools/build_fpref.sh into $MGPU_BUILD/fpref/libmgpufp.so, or the path in MGPU_FPREF).
The library loads on the first FP operation, so hosts that never run FP code do not need it.
Operations without rounding (sign injection, min/max, class) are plain Python here.
Flags are the RISC-V fflags bits: NV 16, DZ 8, OF 4, UF 2, NX 1.
"""
from __future__ import annotations

import ctypes
import os
from pathlib import Path

# Operation codes of fpref.c.
ADD, SUB, MUL, DIV, SQRT, MADD, MSUB, NMSUB, NMADD = range(9)
F2I, F2UI, I2F, UI2F, EQ, LT, LE = range(9, 16)

QNAN = 0x7FC0_0000
_lib = None


def _load():
    global _lib
    if _lib is None:
        default = Path(os.environ.get("MGPU_BUILD", Path.home() / "mgpu-build")) / "fpref"
        path = os.environ.get("MGPU_FPREF", str(default / "libmgpufp.so"))
        if not Path(path).exists():
            raise FileNotFoundError(f"{path}: run tools/build_fpref.sh first")
        lib = ctypes.CDLL(path)
        lib.mgpu_fp.restype = ctypes.c_uint32
        lib.mgpu_fp.argtypes = [ctypes.c_int, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
                                ctypes.c_int, ctypes.POINTER(ctypes.c_uint32)]
        _lib = lib
    return _lib


def op(code: int, a: int, b: int = 0, c: int = 0, rm: int = 0) -> tuple[int, int]:
    """One SoftFloat operation. Returns (result, flags)."""
    flags = ctypes.c_uint32()
    r = _load().mgpu_fp(code, a, b, c, rm, ctypes.byref(flags))
    return r, flags.value


def _is_nan(x: int) -> bool:
    return (x & 0x7F80_0000) == 0x7F80_0000 and (x & 0x7F_FFFF) != 0


def _is_snan(x: int) -> bool:
    return _is_nan(x) and not x & 0x40_0000


def _lt_total(a: int, b: int) -> bool:
    """a < b for non-NaN values, with -0 < +0 (fmin/fmax)."""
    sa, sb = a >> 31, b >> 31
    if sa != sb:
        return bool(sa)
    ma, mb = a & 0x7FFF_FFFF, b & 0x7FFF_FFFF
    return ma > mb if sa else ma < mb


def fclass(a: int) -> int:
    s, e, f = a >> 31, (a >> 23) & 0xFF, a & 0x7F_FFFF
    if e == 0xFF:
        if f:
            return 1 << 9 if f & 0x40_0000 else 1 << 8
        return 1 if s else 1 << 7
    if e == 0:
        if f:
            return 1 << 2 if s else 1 << 5
        return 1 << 3 if s else 1 << 4
    return 1 << 1 if s else 1 << 6


def simple(f5: int, f3: int, a: int, b: int) -> tuple[int, int]:
    """fsgnj*, fmin/fmax, feq/flt/fle, fclass. Returns (result, flags)."""
    if f5 == 0b00100:
        sign = (b >> 31, 1 - (b >> 31), (a ^ b) >> 31)[f3]
        return (sign << 31) | (a & 0x7FFF_FFFF), 0
    if f5 == 0b00101:
        nv = 16 if _is_snan(a) or _is_snan(b) else 0
        if _is_nan(a) and _is_nan(b):
            return QNAN, nv
        if _is_nan(a):
            return b, nv
        if _is_nan(b):
            return a, nv
        return (a if _lt_total(a, b) != bool(f3) else b), nv
    if f5 == 0b10100:
        return op((LE, LT, EQ)[f3], a, b)
    return fclass(a), 0
