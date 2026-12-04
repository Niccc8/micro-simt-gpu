"""Shared MGPU host-side helpers: kernel build, ELF load, benchmark setup and checks.

The same benchmark description drives the ISA simulator, the RTL simulation and (later) the
board. Each benchmark returns a Launch: memory images to load, launch parameters, and a
check function that compares outputs with a NumPy reference.
"""
from __future__ import annotations

import os
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

import numpy as np
from elftools.elf.elffile import ELFFile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "isa-sim"))
import mgpu_isa  # noqa: E402

BUILD = Path(os.environ.get("MGPU_BUILD", ROOT / "build"))
GCC = "riscv-none-elf-gcc"

# -march per version (docs/SPEC.md section 4.1).
MARCH = {0: "rv32i_zicsr", 1: "rv32im_zicsr", 2: "rv32im_zicsr", 3: "rv32im_zicsr",
         4: "rv32im_zicsr", 5: "rv32im_zicsr_zaamo_zfinx", 6: "rv32im_zicsr_zaamo_zfinx"}

ARGS_ADDR = 0x8001_0000      # kernel argument block
HEAP_ADDR = 0x8002_0000      # first data array


def build_kernel(src: str | Path, version: int, extra: list[str] | None = None) -> Path:
    """Compile one kernel (C or assembly) with crt0 into an ELF. Returns the ELF path."""
    src = Path(src)
    if not src.is_absolute():
        src = ROOT / src
    out = BUILD / "sw" / f"v{version}" / (src.stem + ".elf")
    if os.environ.get("MGPU_NO_BUILD"):
        # Board host on Windows: use the ELF that WSL built (MGPU_BUILD points at it).
        if not out.exists():
            raise FileNotFoundError(f"{out}: build the kernels in WSL first")
        return out
    out.parent.mkdir(parents=True, exist_ok=True)
    # v5 (D-49): crt0 needs no register after the kernel returns, so s1-s11 are caller-saved
    # and the kernel prologue saves none of them (each save is a stack store and a reload).
    abi = [f"-fcall-used-s{i}" for i in range(1, 12)] if version >= 5 else []
    # v6: keep blocks in source order (D-58): MinSP-PC issues the lowest PC first, so a branch
    # body that the compiler moves after the join or the loop end lets the other lanes run
    # ahead, and lanes meet again only later (lost SIMT efficiency, and a warp's lanes are
    # not together where they exchange data through shared memory).
    if version >= 6:
        abi += ["-fno-reorder-blocks"]
    cmd = [GCC, f"-march={MARCH[version]}", "-mabi=ilp32", "-O2", "-mno-relax", *abi,
           "-nostdlib", "-ffreestanding", "-fno-tree-loop-distribute-patterns",
           "-I", str(ROOT / "sw/include"), "-T", str(ROOT / "sw/link.ld"),
           str(ROOT / "sw/crt0.S"), str(src), "-lgcc", "-o", str(out)] + (extra or [])
    subprocess.run(cmd, check=True)
    return out


@dataclass
class Image:
    imem: list[int]
    segments: list[tuple[int, bytes]]    # (GLOBAL address, bytes), .bss zero-filled
    symbols: dict[str, int]
    text_bytes: int


def load_elf(path: str | Path, imem_words: int = mgpu_isa.IMEM_WORDS) -> Image:
    limit = 4 * imem_words
    with open(path, "rb") as f:
        elf = ELFFile(f)
        imem = [0] * imem_words
        segs = []
        text = 0
        for seg in elf.iter_segments():
            if seg["p_type"] != "PT_LOAD" or seg["p_memsz"] == 0:
                continue
            data = seg.data() + bytes(seg["p_memsz"] - seg["p_filesz"])
            addr = seg["p_vaddr"]
            if addr < limit:
                if addr + len(data) > limit:
                    raise ValueError(f"kernel text does not fit in {limit} bytes of IMEM")
                for i in range(0, len(data), 4):
                    imem[(addr + i) // 4] = int.from_bytes(data[i:i + 4].ljust(4, b"\0"),
                                                           "little")
                text = max(text, addr + len(data))
            elif addr >> 28 == 0x8:
                segs.append((addr, data))
            elif addr >> 28 == 0x1:
                pass  # .shared is NOLOAD; nothing to copy
            else:
                raise ValueError(f"segment at {addr:#x} is outside IMEM and GLOBAL")
        symtab = elf.get_section_by_name(".symtab")
        syms = {s.name: s["st_value"] for s in symtab.iter_symbols()} if symtab else {}
    return Image(imem, segs, syms, text)


@dataclass
class Launch:
    """Everything needed to run a kernel once and check it."""
    name: str
    elf: Path
    bdim: int
    gdim: int
    inputs: list[tuple[int, bytes]]                    # (address, bytes) to load
    outputs: dict[str, tuple[int, int]]                # name -> (address, nbytes)
    check: Callable[[dict[str, bytes]], None]
    argp: int = ARGS_ADDR
    entry: int = 0
    meta: dict = field(default_factory=dict)
    imem_aw: int = 11          # IMEM words = 2^imem_aw (compliance builds use more)
    # Several launches in order (for example the stages of a sort). Each step writes its own
    # argument block at argp, then launches with its bdim and gdim. Empty: one launch.
    steps: list[tuple[bytes, int, int]] = field(default_factory=list)

    def launches(self) -> list[tuple[bytes | None, int, int]]:
        return self.steps or [(None, self.bdim, self.gdim)]


class Heap:
    """Bump allocator for GLOBAL data, 16-byte aligned (one SDRAM line)."""

    def __init__(self, base: int = HEAP_ADDR):
        self.next = base
        self.items: list[tuple[int, bytes]] = []

    def put(self, arr: np.ndarray) -> int:
        addr = self.next
        data = np.ascontiguousarray(arr).tobytes()
        self.items.append((addr, data))
        self.next = (addr + len(data) + 15) & ~15
        return addr

    def zeros(self, nbytes: int) -> int:
        return self.put(np.zeros(nbytes, np.uint8))


def args_bytes(*words: int) -> bytes:
    return b"".join((w & 0xFFFF_FFFF).to_bytes(4, "little") for w in words)


def _expect(name: str, got: np.ndarray, ref: np.ndarray) -> None:
    if not np.array_equal(got, ref):
        bad = np.flatnonzero(got.ravel() != ref.ravel())
        i = int(bad[0])
        raise AssertionError(f"{name}: {len(bad)} mismatches; first at {i}: "
                             f"got {got.ravel()[i]} expected {ref.ravel()[i]}")


def _expect_close(name: str, got: np.ndarray, ref: np.ndarray, rtol: float, atol: float) -> None:
    """FP outputs against a float64 NumPy reference. Bit exactness is the job of the trace
    comparison with the ISA simulator (SoftFloat); this check catches wrong kernels."""
    bad = np.flatnonzero(~np.isclose(got.ravel().astype(np.float64), ref.ravel(), rtol=rtol,
                                     atol=atol))
    if len(bad):
        i = int(bad[0])
        raise AssertionError(f"{name}: {len(bad)} values outside the tolerance; first at {i}: "
                             f"got {got.ravel()[i]} expected {ref.ravel()[i]}")


# ---- benchmarks ------------------------------------------------------------------------
def saxpy_i(version: int, n: int = 4096, seed: int = 1, bdim: int = 64) -> Launch:
    rng = np.random.default_rng(seed)
    a = int(rng.integers(-1000, 1000))
    x = rng.integers(-2**20, 2**20, n, dtype=np.int32)
    y = rng.integers(-2**20, 2**20, n, dtype=np.int32)
    heap = Heap()
    xa, ya = heap.put(x), heap.put(y)
    ref = (np.int64(a) * x.astype(np.int64) + y).astype(np.int32)

    def check(out):
        _expect("saxpy_i.y", np.frombuffer(out["y"], np.int32), ref)

    return Launch("saxpy_i", build_kernel("sw/kernels/saxpy_i.c", version), bdim,
                  (n + bdim - 1) // bdim, heap.items + [(ARGS_ADDR, args_bytes(a, xa, ya, n))],
                  {"y": (ya, 4 * n)}, check, meta={"n": n})


def matmul_i(version: int, n: int = 16, seed: int = 2, bdim: int = 64) -> Launch:
    log2n = n.bit_length() - 1
    assert 1 << log2n == n
    rng = np.random.default_rng(seed)
    a = rng.integers(-100, 100, (n, n), dtype=np.int32)
    b = rng.integers(-100, 100, (n, n), dtype=np.int32)
    heap = Heap()
    aa, ba, ca = heap.put(a), heap.put(b), heap.zeros(4 * n * n)
    ref = (a.astype(np.int64) @ b.astype(np.int64)).astype(np.int32)

    def check(out):
        _expect("matmul_i.c", np.frombuffer(out["c"], np.int32).reshape(n, n), ref)

    return Launch("matmul_i", build_kernel("sw/kernels/matmul_i.c", version), min(bdim, n * n),
                  max(1, n * n // bdim), heap.items + [(ARGS_ADDR, args_bytes(aa, ba, ca, log2n))],
                  {"c": (ca, 4 * n * n)}, check, meta={"n": n})


def matadd_i(version: int, n: int = 256, seed: int = 3, bdim: int = 64) -> Launch:
    rng = np.random.default_rng(seed)
    a = rng.integers(-2**30, 2**30, n, dtype=np.int32)
    b = rng.integers(-2**30, 2**30, n, dtype=np.int32)
    heap = Heap()
    aa, ba, ca = heap.put(a), heap.put(b), heap.zeros(4 * n)
    ref = (a.astype(np.int64) + b).astype(np.int32)

    def check(out):
        _expect("matadd_i.c", np.frombuffer(out["c"], np.int32), ref)

    return Launch("matadd_i", build_kernel("sw/kernels/matadd_i.c", version), bdim,
                  (n + bdim - 1) // bdim, heap.items + [(ARGS_ADDR, args_bytes(aa, ba, ca, n))],
                  {"c": (ca, 4 * n)}, check, meta={"n": n})


def alu_loop(version: int, iters: int = 64, threads: int = 64, bdim: int = 64) -> Launch:
    heap = Heap()
    oa = heap.zeros(4 * threads)
    g = np.arange(threads, dtype=np.uint64)
    t = g % bdim
    x, y, z = g, np.full(threads, 0x9E3779B9, np.uint64), t ^ 0x5bd1e995
    m = np.uint64(0xFFFFFFFF)
    for _ in range(iters):
        x = ((x << np.uint64(3)) ^ (x >> np.uint64(5)) ^ y) & m
        y = (y + (z | np.uint64(0x11))) & m
        z = ((z ^ x) - (y >> np.uint64(7))) & m
    ref = (x ^ y ^ z).astype(np.uint32)

    def check(out):
        _expect("alu_loop.out", np.frombuffer(out["out"], np.uint32), ref)

    return Launch("alu_loop", build_kernel("sw/kernels/alu_loop.c", version), bdim,
                  threads // bdim, heap.items + [(ARGS_ADDR, args_bytes(iters, oa))],
                  {"out": (oa, 4 * threads)}, check, meta={"iters": iters})


def alu_long(version: int) -> Launch:
    """ALU-bound kernel for the IPC gate: the loop dominates the fixed memory cost."""
    launch = alu_loop(version, iters=1024)
    launch.name = "alu_long"
    return launch


def mandel_ref(x0, y0, dx, dy, w, h, max_iter) -> np.ndarray:
    """Exact model of mandelbrot_i.c (20.12 fixed point, arithmetic shifts)."""
    px = np.arange(w * h, dtype=np.int64)
    cx = x0 + (px % w) * dx
    cy = y0 + (px // w) * dy
    x = np.zeros_like(cx)
    y = np.zeros_like(cx)
    it = np.zeros_like(cx)
    alive = np.ones(len(cx), bool)
    for _ in range(max_iter):
        x2, y2 = (x * x) >> 12, (y * y) >> 12
        alive &= (x2 + y2) <= (4 << 12)
        y = np.where(alive, ((x * y) >> 11) + cy, y)
        x = np.where(alive, x2 - y2 + cx, x)
        it += alive
    return it.astype(np.uint8)


def mandelbrot_i(version: int, w: int = 64, h: int = 48, max_iter: int = 64,
                 bdim: int = 64) -> Launch:
    log2w = w.bit_length() - 1
    assert 1 << log2w == w
    x0, y0 = int(-2.0 * 4096), int(-1.25 * 4096)
    dx, dy = int(2.5 * 4096) // w, int(2.5 * 4096) // h
    heap = Heap()
    out = heap.zeros(w * h)
    ref = mandel_ref(x0, y0, dx, dy, w, h, max_iter)

    def check(outs):
        _expect("mandelbrot_i.out", np.frombuffer(outs["out"], np.uint8), ref)

    return Launch("mandelbrot_i", build_kernel("sw/kernels/mandelbrot_i.c", version), bdim,
                  (w * h + bdim - 1) // bdim,
                  heap.items + [(ARGS_ADDR, args_bytes(x0, y0, dx, dy, log2w, w * h,
                                                       max_iter, out))],
                  {"out": (out, w * h)}, check, meta={"w": w, "h": h, "max_iter": max_iter})


def bitonic(version: int, n: int = 1024, seed: int = 5, bdim: int = 64) -> Launch:
    assert n & (n - 1) == 0
    rng = np.random.default_rng(seed)
    keys = rng.integers(-2**31, 2**31, n, dtype=np.int64).astype(np.int32)
    heap = Heap()
    ka = heap.put(keys)
    steps = []
    k = 2
    while k <= n:
        j = k // 2
        while j >= 1:
            steps.append((args_bytes(ka, j, k), bdim, n // bdim))
            j //= 2
        k *= 2

    def check(outs):
        _expect("bitonic.keys", np.frombuffer(outs["keys"], np.int32), np.sort(keys))

    return Launch("bitonic", build_kernel("sw/kernels/bitonic.c", version), bdim, n // bdim,
                  heap.items, {"keys": (ka, 4 * n)}, check, steps=steps,
                  meta={"n": n, "launches": len(steps)})


def saxpy_gs(version: int, n: int = 16384, seed: int = 1, bdim: int = 64,
             gdim: int = 2) -> Launch:
    """Grid-stride SAXPY: the v3 bandwidth kernel (each thread does n / (gdim * bdim))."""
    rng = np.random.default_rng(seed)
    a = int(rng.integers(-1000, 1000))
    x = rng.integers(-2**20, 2**20, n, dtype=np.int32)
    y = rng.integers(-2**20, 2**20, n, dtype=np.int32)
    heap = Heap()
    xa, ya = heap.put(x), heap.put(y)
    ref = (np.int64(a) * x.astype(np.int64) + y).astype(np.int32)

    def check(out):
        _expect("saxpy_gs.y", np.frombuffer(out["y"], np.int32), ref)

    return Launch("saxpy_gs", build_kernel("sw/kernels/saxpy_gs.c", version), bdim, gdim,
                  heap.items + [(ARGS_ADDR, args_bytes(a, xa, ya, n))],
                  {"y": (ya, 4 * n)}, check, meta={"n": n, "useful_bytes": 12 * n})


def matmul_n(version: int, n: int = 64, seed: int = 2) -> Launch:
    """Naive matmul at the size of the tiled kernel (v3 gate)."""
    launch = matmul_i(version, n=n, seed=seed)
    launch.name = "matmul_n"
    return launch


def matmul_t(version: int, n: int = 64, seed: int = 2) -> Launch:
    """Tiled matmul: 16 x 32 C tiles, 16-wide k steps in shared memory, 8 outputs per thread."""
    log2n = n.bit_length() - 1
    assert 1 << log2n == n and n % 32 == 0
    rng = np.random.default_rng(seed)
    a = rng.integers(-100, 100, (n, n), dtype=np.int32)
    b = rng.integers(-100, 100, (n, n), dtype=np.int32)
    heap = Heap()
    aa, ba, ca = heap.put(a), heap.put(b), heap.zeros(4 * n * n)
    ref = (a.astype(np.int64) @ b.astype(np.int64)).astype(np.int32)

    def check(out):
        _expect("matmul_t.c", np.frombuffer(out["c"], np.int32).reshape(n, n), ref)

    return Launch("matmul_t", build_kernel("sw/kernels/matmul_t.c", version), 64,
                  (n // 16) * (n // 32), heap.items + [(ARGS_ADDR, args_bytes(aa, ba, ca, log2n))],
                  {"c": (ca, 4 * n * n)}, check, meta={"n": n})


def shstride(version: int, stride: int = 1, reps: int = 16) -> Launch:
    """Bank-conflict test: thread t reads shared word t * stride, reps times."""
    heap = Heap()
    oa = heap.zeros(4 * 64)
    t = np.arange(64, dtype=np.uint32)
    ref = t * np.uint32(reps)

    def check(out):
        _expect("shstride.out", np.frombuffer(out["out"], np.uint32), ref)

    return Launch(f"shstride_{stride}", build_kernel("sw/kernels/shstride.c", version), 64, 1,
                  heap.items + [(ARGS_ADDR, args_bytes(stride, reps, oa))],
                  {"out": (oa, 4 * 64)}, check,
                  meta={"stride": stride, "reps": reps, "shared_accesses": 8 * (reps + 1)})


def transpose(version: int, pitch: int = 9, n: int = 64, seed: int = 6) -> Launch:
    log2n = n.bit_length() - 1
    rng = np.random.default_rng(seed)
    a = rng.integers(-2**31, 2**31, (n, n), dtype=np.int64).astype(np.int32)
    heap = Heap()
    ia, oa = heap.put(a), heap.zeros(4 * n * n)

    def check(out):
        _expect("transpose.out", np.frombuffer(out["out"], np.int32).reshape(n, n), a.T)

    return Launch(f"transpose_p{pitch}", build_kernel("sw/kernels/transpose.c", version), 64,
                  (n // 8) ** 2, heap.items + [(ARGS_ADDR, args_bytes(ia, oa, log2n, pitch))],
                  {"out": (oa, 4 * n * n)}, check,
                  meta={"n": n, "pitch": pitch, "shared_accesses": 2 * 8 * (n // 8) ** 2})


def reduce_sum(version: int, n: int = 4096, seed: int = 7) -> Launch:
    rng = np.random.default_rng(seed)
    x = rng.integers(-2**20, 2**20, n, dtype=np.int32)
    heap = Heap()
    ia, pa = heap.put(x), heap.zeros(4 * (n // 64))
    ref = x.reshape(-1, 64).astype(np.int64).sum(axis=1).astype(np.int32)

    def check(out):
        _expect("reduce.partial", np.frombuffer(out["partial"], np.int32), ref)

    return Launch("reduce", build_kernel("sw/kernels/reduce.c", version), 64, n // 64,
                  heap.items + [(ARGS_ADDR, args_bytes(ia, pa))],
                  {"partial": (pa, 4 * (n // 64))}, check, meta={"n": n})


BENCHMARKS = {"saxpy_i": saxpy_i, "matmul_i": matmul_i, "matadd_i": matadd_i,
              "alu_loop": alu_loop, "alu_long": alu_long}
DIVERGENT = {"mandelbrot_i": mandelbrot_i, "bitonic": bitonic}   # v2 onwards
# v3 onwards: memory-system kernels (shared memory and bar need v3).
MEMSYS = {"saxpy_gs": saxpy_gs, "matmul_n": matmul_n, "matmul_t": matmul_t,
          "transpose_p8": lambda v: transpose(v, pitch=8),
          "transpose_p9": lambda v: transpose(v, pitch=9),
          "reduce": reduce_sum,
          **{f"shstride_{s}": (lambda v, s=s: shstride(v, stride=s))
             for s in (1, 2, 3, 4, 5, 6, 7, 8, 9, 16)}}


def _sgemm(version: int, kernel: str, n: int, seed: int) -> Launch:
    log2n = n.bit_length() - 1
    assert 1 << log2n == n
    rng = np.random.default_rng(seed)
    a = rng.uniform(-1, 1, (n, n)).astype(np.float32)
    b = rng.uniform(-1, 1, (n, n)).astype(np.float32)
    heap = Heap()
    aa, ba, ca = heap.put(a), heap.put(b), heap.zeros(4 * n * n)
    ref = a.astype(np.float64) @ b.astype(np.float64)

    def check(out):
        _expect_close(f"{kernel}.c", np.frombuffer(out["c"], np.float32).reshape(n, n), ref,
                      rtol=1e-4, atol=1e-4)

    tiled = kernel == "sgemm_t"
    return Launch(kernel, build_kernel(f"sw/kernels/{kernel}.c", version), 64,
                  (n // 32) ** 2 if tiled else n * n // 64,
                  heap.items + [(ARGS_ADDR, args_bytes(aa, ba, ca, log2n))],
                  {"c": (ca, 4 * n * n)}, check, meta={"n": n, "flop": 2 * n ** 3})


def sgemm_n(version: int, n: int = 64, seed: int = 8) -> Launch:
    """Naive SGEMM: one thread per element, one fmadd.s per k step (v5)."""
    return _sgemm(version, "sgemm_n", n, seed)


def sgemm_t(version: int, n: int = 64, seed: int = 8) -> Launch:
    """Tiled SGEMM: 32 x 32 C tiles, 4 x 4 outputs per thread, 16-wide k steps (v5)."""
    assert n % 32 == 0
    return _sgemm(version, "sgemm_t", n, seed)


def fpmix(version: int, n: int = 1024, seed: int = 9) -> Launch:
    """FP coverage: fsqrt, fdiv, fmin/fmax, fabs, compares, converts, fflags (v5)."""
    rng = np.random.default_rng(seed)
    x = rng.uniform(-8, 8, n).astype(np.float32)
    x[:8] = [0.0, -0.0, 0.5, 1e-40, -1e-40, 3.0, -2.0, 1e30]
    heap = Heap()
    xa, oa, fa = heap.put(x), heap.zeros(4 * n), heap.zeros(4 * n)
    xd = x.astype(np.float64)
    s = np.sqrt(np.abs(xd))
    m = np.clip(xd / (s + 1.5), -0.25, 2.0)
    k = np.trunc((x * np.float32(3.0)).astype(np.float64))
    k = np.clip(k, -2.0**31, 2.0**31 - 1)
    ref = m + k * 0.5 + (xd > 0.5)

    def check(out):
        _expect_close("fpmix.out", np.frombuffer(out["out"], np.float32), ref, rtol=1e-5,
                      atol=1e-6)

    return Launch("fpmix", build_kernel("sw/kernels/fpmix.c", version), 64, n // 64,
                  heap.items + [(ARGS_ADDR, args_bytes(xa, oa, fa))],
                  {"out": (oa, 4 * n), "flags": (fa, 4 * n)}, check, meta={"n": n})


def histo(version: int, nwords: int = 4096, seed: int = 10, skew: float = 0.0,
          gdim: int = 4) -> Launch:
    """256-bin byte histogram with shared-memory atomics (v5). skew: share of the bytes that
    are 7 (one hot bin: lanes collide)."""
    rng = np.random.default_rng(seed)
    data = rng.integers(0, 256, 4 * nwords, dtype=np.uint8)
    data[rng.random(4 * nwords) < skew] = 7
    heap = Heap()
    ia, oa = heap.put(data), heap.zeros(4 * 256 * gdim)
    ref = np.bincount(data, minlength=256).astype(np.uint32)

    def check(out):
        rows = np.frombuffer(out["out"], np.uint32).reshape(gdim, 256)
        _expect("histo.out", rows.sum(axis=0, dtype=np.uint32), ref)

    name = "histo" if skew == 0 else f"histo_skew{int(skew * 100)}"
    return Launch(name, build_kernel("sw/kernels/histo.c", version), 64, gdim,
                  heap.items + [(ARGS_ADDR, args_bytes(ia, oa, nwords))],
                  {"out": (oa, 4 * 256 * gdim)}, check, meta={"elements": 4 * nwords})


# ---- 3D demo (v5, sw/include/gfx.h) -----------------------------------------------------
GFX_W, GFX_H, GFX_TILE = 320, 240, 16
GFX_PALETTE = [((15 * k // 15) << 8) | ((9 * k // 15) << 4) | (3 * k // 15) for k in range(16)]
GFX_BG = 0x013


def torus(nu: int = 24, nv: int = 21, big: float = 1.0, small: float = 0.42):
    """Torus mesh: vertices (x, y, z, nx, ny, nz) and triangles (2 per quad), float32."""
    u = 2 * np.pi * np.arange(nu) / nu
    v = 2 * np.pi * np.arange(nv) / nv
    uu, vv = np.meshgrid(u, v, indexing="ij")
    cx, cy = np.cos(uu), np.sin(uu)
    nrm = np.stack([np.cos(vv) * cx, np.cos(vv) * cy, np.sin(vv)], -1)
    pos = np.stack([(big + small * np.cos(vv)) * cx, (big + small * np.cos(vv)) * cy,
                    small * np.sin(vv)], -1)
    verts = np.concatenate([pos, nrm], -1).reshape(-1, 6).astype(np.float32)
    tris = []
    for i in range(nu):
        for j in range(nv):
            a, b = i * nv + j, ((i + 1) % nu) * nv + j
            c, d = ((i + 1) % nu) * nv + (j + 1) % nv, i * nv + (j + 1) % nv
            tris += [(a, b, c), (a, c, d)]
    return verts, np.array(tris, np.uint32)


def gfx_frame_params(angle: float):
    ax, ay = 0.6 + 0.3 * angle, angle
    rx = np.array([[1, 0, 0], [0, np.cos(ax), -np.sin(ax)], [0, np.sin(ax), np.cos(ax)]])
    ry = np.array([[np.cos(ay), 0, np.sin(ay)], [0, 1, 0], [-np.sin(ay), 0, np.cos(ay)]])
    light = np.array([0.35, 0.45, -0.82])
    return (ry @ rx).astype(np.float32), np.float32(3.4), np.float32(190.0),         (light / np.linalg.norm(light)).astype(np.float32)


def gfx_reference(verts, tris, m, tz, focal, light) -> np.ndarray:
    """float64 model of the four stages (same rules and vertex snapping, but no fixed-point
    planes and no FMA rounding): 320 x 240 uint16."""
    m, v = m.astype(np.float64), verts.astype(np.float64)
    p = v[:, :3] @ m.T
    p[:, 2] += tz
    n = v[:, 3:] @ m.T
    w = 1.0 / p[:, 2]
    sx = 0.5 * GFX_W + focal * p[:, 0] * w
    sy = 0.5 * GFX_H - focal * p[:, 1] * w
    # Vertices snapped to 1/16 pixel, as gfx_setup does (round half away from zero).
    sx = np.trunc(16 * sx + np.where(sx < 0, -0.5, 0.5)) / 16
    sy = np.trunc(16 * sy + np.where(sy < 0, -0.5, 0.5)) / 16
    li = 0.15 + 0.85 * np.maximum(n @ light.astype(np.float64), 0)
    zb = np.zeros((GFX_H, GFX_W))
    lb = np.full((GFX_H, GFX_W), -1.0)
    ys, xs = np.mgrid[0:GFX_H, 0:GFX_W] + 0.5
    for t in tris:
        x0, x1, x2 = sx[t]
        y0, y1, y2 = sy[t]
        a2 = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0)
        if not a2 > 0.25:
            continue
        bx0, bx1 = int(max(min(x0, x1, x2), 0)), int(min(max(x0, x1, x2), GFX_W - 1)) + 1
        by0, by1 = int(max(min(y0, y1, y2), 0)), int(min(max(y0, y1, y2), GFX_H - 1)) + 1
        if bx1 <= bx0 or by1 <= by0:
            continue
        X, Y = xs[by0:by1, bx0:bx1], ys[by0:by1, bx0:bx1]
        ws = []
        for (ax_, ay_), (bx_, by_) in (((x1, y1), (x2, y2)), ((x2, y2), (x0, y0)),
                                       ((x0, y0), (x1, y1))):
            ws.append(((bx_ - ax_) * (Y - ay_) - (by_ - ay_) * (X - ax_)) / a2)
        inside = (ws[0] >= 0) & (ws[1] >= 0) & (ws[2] >= 0)
        z = ws[0] * w[t[0]] + ws[1] * w[t[1]] + ws[2] * w[t[2]]
        lv = ws[0] * li[t[0]] + ws[1] * li[t[1]] + ws[2] * li[t[2]]
        take = inside & (z > zb[by0:by1, bx0:bx1])
        zb[by0:by1, bx0:bx1][take] = z[take]
        lb[by0:by1, bx0:bx1][take] = lv[take]
    q = np.clip((lb * 15.99).astype(np.int64), 0, 15)
    pal = np.array(GFX_PALETTE, np.uint16)
    return np.where(lb >= 0, pal[q], np.uint16(GFX_BG)).astype(np.uint16)


def gfx3d(version: int, angle: float = 0.7) -> Launch:
    """One frame of the 3D demo: torus, 1,008 triangles, 4 launches (gfx.c stages)."""
    verts, tris = torus()
    m, tz, focal, light = gfx_frame_params(angle)
    heap = Heap()
    va = heap.put(verts)
    vo = heap.zeros(16 * len(verts))
    ia = heap.put(tris)
    ta = heap.zeros(64 * len(tris))
    tiles = (GFX_W // GFX_TILE) * (GFX_H // GFX_TILE)
    ca, oa, la = heap.zeros(4 * tiles), heap.zeros(4 * tiles), heap.zeros(4 * 8192)
    fa = heap.zeros(2 * GFX_W * GFX_H)
    f2u = lambda f: int(np.float32(f).view(np.uint32))   # noqa: E731

    def args(stage):
        return args_bytes(stage, va, vo, ia, ta, ca, oa, la, fa, len(verts), len(tris),
                          *[f2u(x) for x in m.ravel()], f2u(tz), f2u(focal),
                          *[f2u(x) for x in light], *GFX_PALETTE, GFX_BG)

    nv, nt = len(verts), len(tris)
    steps = [(args(0), 64, (nv + 63) // 64), (args(1), 64, (nt + 63) // 64), (args(2), 64, 1),
             (args(3), 64, tiles)]
    def check(out):
        ref = gfx_reference(verts, tris, m, tz, focal, light)
        img = np.frombuffer(out["fb"], np.uint16).reshape(GFX_H, GFX_W)
        bad = int(np.count_nonzero(img != ref))
        covered = int(np.count_nonzero(ref != GFX_BG))
        assert covered > 5000, f"gfx3d: the reference covers only {covered} pixels"
        assert bad <= 0.01 * GFX_W * GFX_H, f"gfx3d: {bad} pixels differ from the reference"

    return Launch("gfx3d", build_kernel("sw/kernels/gfx.c", version), 64, 1,
                  heap.items, {"fb": (fa, 2 * GFX_W * GFX_H)}, check, steps=steps,
                  meta={"triangles": nt, "vertices": nv, "fb": fa})


# v5 onwards: FP kernels and shared-memory atomics.
FPK = {"sgemm_n": sgemm_n, "sgemm_t": sgemm_t, "fpmix": fpmix, "histo": histo,
       "histo_skew50": lambda v: histo(v, skew=0.5), "gfx3d": gfx3d}


def queue_argp(argp: int, step: int) -> int:
    """Argument block of launch step `step` when the steps run from the launch queue (v6):
    each step keeps its own block (256 bytes) after the normal one."""
    return argp + 0x1000 + 256 * step


def queue_commands(cmds: list[tuple]) -> list[int]:
    """Launch-queue commands (v6) as words: ("launch", entry, argp, bdim, gdim),
    ("show", fb), ("jump", addr), ("end",). Each command is 4 words (one SDRAM line)."""
    op = {"end": 0, "launch": 1, "show": 2, "jump": 3}
    words = []
    for c in cmds:
        if c[0] == "launch":
            _, entry, argp, bdim, gdim = c
            assert bdim < 256 and gdim < 65536
            words += [1 | bdim << 8 | gdim << 16, entry, argp, 0]
        else:
            words += [op[c[0]], c[1] if len(c) > 1 else 0, 0, 0]
    return words


# ---- ISA simulator runner --------------------------------------------------------------
def run_isa(launch: Launch, version: int, trace: list | None = None, queue: bool = False):
    """Run a Launch on the ISA simulator. Returns (outputs, stats summed over launches).
    queue: the steps use the argument blocks of the launch queue (queue_argp)."""
    cfg = mgpu_isa.Config(version=version, imem_words=1 << launch.imem_aw)
    m = mgpu_isa.Machine(cfg)
    img = load_elf(launch.elf, 1 << launch.imem_aw)
    m.load_imem(img.imem)
    for addr, data in img.segments + launch.inputs:
        m.write_global(addr, data)
    total = mgpu_isa.Stats()
    for i, (args, bdim, gdim) in enumerate(launch.launches()):
        argp = queue_argp(launch.argp, i) if queue and args is not None else launch.argp
        if args is not None:
            m.write_global(argp, args)
        st = m.launch(launch.entry, argp, bdim, gdim, trace)
        total.issued += st.issued
        total.lanes += st.lanes
        total.blocks += st.blocks
        for k, v in st.by_class.items():
            total.by_class[k] = total.by_class.get(k, 0) + v
    outs = {k: m.read_global(a, n) for k, (a, n) in launch.outputs.items()}
    return outs, total


def matmul_g(version: int, n: int = 32, seed: int = 2, bdim: int = 64) -> Launch:
    """matmul_i with a bounds check: any block size (IPC-against-warps sweep, v4)."""
    log2n = n.bit_length() - 1
    rng = np.random.default_rng(seed)
    a = rng.integers(-100, 100, (n, n), dtype=np.int32)
    b = rng.integers(-100, 100, (n, n), dtype=np.int32)
    heap = Heap()
    aa, ba, ca = heap.put(a), heap.put(b), heap.zeros(4 * n * n)
    ref = (a.astype(np.int64) @ b.astype(np.int64)).astype(np.int32)

    def check(out):
        _expect("matmul_g.c", np.frombuffer(out["c"], np.int32).reshape(n, n), ref)

    return Launch("matmul_g", build_kernel("sw/kernels/matmul_g.c", version), bdim,
                  (n * n + bdim - 1) // bdim,
                  heap.items + [(ARGS_ADDR, args_bytes(aa, ba, ca, log2n))],
                  {"c": (ca, 4 * n * n)}, check, meta={"n": n})
