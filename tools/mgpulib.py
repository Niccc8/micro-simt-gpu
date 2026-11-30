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
    cmd = [GCC, f"-march={MARCH[version]}", "-mabi=ilp32", "-O2", "-mno-relax",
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
    ipdom: dict | None = None  # reconvergence table, filled by run_* for the IPDOM scheme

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


# ---- ISA simulator runner --------------------------------------------------------------
def run_isa(launch: Launch, version: int, trace: list | None = None, reconv: str = "minsp"):
    """Run a Launch on the ISA simulator. Returns (outputs, stats summed over launches)."""
    if reconv == "ipdom" and launch.ipdom is None:
        import ipdom
        launch.ipdom = ipdom.build(launch.elf, version)
    cfg = mgpu_isa.Config(version=version, imem_words=1 << launch.imem_aw, reconv=reconv,
                          ipdom=launch.ipdom)
    m = mgpu_isa.Machine(cfg)
    img = load_elf(launch.elf, 1 << launch.imem_aw)
    m.load_imem(img.imem)
    for addr, data in img.segments + launch.inputs:
        m.write_global(addr, data)
    total = mgpu_isa.Stats()
    for args, bdim, gdim in launch.launches():
        if args is not None:
            m.write_global(launch.argp, args)
        st = m.launch(launch.entry, launch.argp, bdim, gdim, trace)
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
