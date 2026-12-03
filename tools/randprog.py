"""Constrained-random RV32I(M) test programs for trace comparison (riscv-dv style, small).

A program is an assembly `mgpu_kernel`. Each thread works in its own 256-byte scratch area:
s0 = argp + (bid * 64 + tid) * 256. The generator tracks which registers hold values that
are equal in all threads ("uniform"). Without divergence (v0, v1) every branch compares two
uniform registers, so warps never split. Loop bodies have no branches in that mode, because
a body could make a branch operand non-uniform on its second iteration.
v3 onwards, memory instructions also use three more per-thread areas, so the coalescer, the
shared-memory banks and the stack interleave see many patterns, without races:
  x9  (s1) = SHARED + tid * 4: interleaved shared words (offset w * 256, w < 8): no conflicts;
  x18 (s2) = SHARED + 8 KB + tid * 64: contiguous shared words: 8-way bank conflicts;
  sp  = the thread's stack top: offsets -64 .. -1 (LOCAL, interleaved by the core).
Without divergence, v3 programs also contain `bar` and `fence`. Their branches never depend
on the warp number, so all warps reach the same barriers.
v5 onwards, a quarter of the instructions are Zfinx FP instructions on random bit patterns and
special values (NaN, infinity, subnormal, zero), with random static or dynamic rounding, and FP
CSR accesses. frm is written only with valid modes (0-4), so dynamic rounding never faults;
test_random checks the invalid-frm fault separately. v5 programs also contain Zaamo AMOs on
shared memory: on the thread's own words (s1, s2 areas) and on one word per warp
(x19 = SHARED + 0x3F00 + 16 * warp), where the 8 lanes serialize in lane order. (A word of
several warps would make the old values depend on the warp order, which is timing.)
"""
from __future__ import annotations

import random

R_OPS = ["add", "sub", "sll", "slt", "sltu", "xor", "srl", "sra", "or", "and"]
M_OPS = ["mul", "mulh", "mulhsu", "mulhu", "div", "divu", "rem", "remu"]
I_OPS = ["addi", "slti", "sltiu", "xori", "ori", "andi"]
SH_OPS = ["slli", "srli", "srai"]
LOADS = [("lb", 1), ("lh", 2), ("lw", 4), ("lbu", 1), ("lhu", 2)]
STORES = [("sb", 1), ("sh", 2), ("sw", 4)]
BRANCHES = ["beq", "bne", "blt", "bge", "bltu", "bgeu"]
CSRS = [0xCC0, 0xCC1, 0xCC2, 0xCC3, 0xCC4, 0xCC5, 0xCC6, 0xCC7, 0xCC8]
FP_RR = ["fadd.s", "fsub.s", "fmul.s"]
FP_R4 = ["fmadd.s", "fmsub.s", "fnmsub.s", "fnmadd.s"]
FP_SIMPLE = ["fsgnj.s", "fsgnjn.s", "fsgnjx.s", "fmin.s", "fmax.s", "feq.s", "flt.s", "fle.s"]
FP_CVT = ["fcvt.w.s", "fcvt.wu.s", "fcvt.s.w", "fcvt.s.wu"]
RMS = ["rne", "rtz", "rdn", "rup", "rmm", "dyn"]
AMOS = ["amoswap.w", "amoadd.w", "amoxor.w", "amoand.w", "amoor.w", "amomin.w", "amomax.w",
        "amominu.w", "amomaxu.w"]
COMMON = 0x1000_3F00          # base of the per-warp AMO words (v5)
FP_CONST = [0x3F80_0000, 0xBFC0_0000, 0x0000_0001, 0x8040_0000, 0x7F80_0000, 0xFF80_0000,
            0x7FC0_0000, 0x7F80_0001, 0x7F7F_FFFF, 0x0080_0000, 0x0000_0000, 0x8000_0000,
            0x4B80_0000, 0xCF00_0000, 0x4F80_0000, 0x3EAA_AAAB, 0x007F_FFFF]
UNIFORM_CSRS = {0xCC1, 0xCC2, 0xCC3, 0xCC4, 0xCC6, 0xCC7}
# x1 (ra), x2 (sp) and x8 (s0, scratch base) are reserved.
REGS = [r for r in range(32) if r not in (1, 2, 8)]
REGS3 = [r for r in REGS if r not in (9, 18)]   # v3: x9 and x18 are shared-memory bases
REGS5 = [r for r in REGS3 if r != 19]           # v5: x19 (s3) is the warp's AMO word
SCRATCH = 256


class Gen:
    def __init__(self, seed: int, version: int, diverge: bool):
        self.rng = random.Random(seed)
        self.version = version
        self.diverge = diverge
        self.uniform = {0}
        self.reserved: set[int] = set()   # live loop counters
        self.writes: set[int] = set()     # registers written (per loop nesting level)
        self.lines: list[str] = []
        self.label = 0
        self.mem3 = version >= 3
        self.fp = version >= 5
        self.regs = REGS5 if version >= 5 else REGS3 if self.mem3 else REGS
        # A branch on the warp number would send warps to different barriers.
        self.uniform_csrs = UNIFORM_CSRS - ({0xCC6} if self.mem3 else set())

    def src(self) -> int:
        return self.rng.choice(self.regs)

    def dst(self, allow_x0: bool = True) -> int:
        if allow_x0 and self.rng.random() < 0.03:
            return 0
        return self.rng.choice([r for r in self.regs[1:] if r not in self.reserved])

    def written(self, rd: int, uniform: bool) -> None:
        if rd == 0:
            return
        self.writes.add(rd)
        if uniform:
            self.uniform.add(rd)
        else:
            self.uniform.discard(rd)

    def emit(self, s: str) -> None:
        self.lines.append("    " + s)

    def new_label(self) -> str:
        self.label += 1
        return f"9{self.label}"

    def imm12(self) -> int:
        return self.rng.choice([0, 1, -1, 2047, -2048, self.rng.randrange(-2048, 2048)])

    def one(self, depth: int = 0, in_loop: bool = False) -> None:
        rng = self.rng
        k = rng.random()
        rd = self.dst()
        if self.fp and rng.random() < 0.25:
            self.fp_one(rd)
            return
        if self.fp and rng.random() < 0.05:
            self.amo_one(rd)
            return
        if k < 0.30:
            ops = R_OPS + (M_OPS if self.version >= 1 else [])
            a, b = self.src(), self.src()
            self.emit(f"{rng.choice(ops)} x{rd}, x{a}, x{b}")
            self.written(rd, a in self.uniform and b in self.uniform)
        elif k < 0.50:
            a = self.src()
            if rng.random() < 0.3:
                self.emit(f"{rng.choice(SH_OPS)} x{rd}, x{a}, {rng.randrange(32)}")
            else:
                self.emit(f"{rng.choice(I_OPS)} x{rd}, x{a}, {self.imm12()}")
            self.written(rd, a in self.uniform)
        elif k < 0.55:
            self.emit(f"lui x{rd}, {rng.randrange(1 << 20)}")
            self.written(rd, True)
        elif k < 0.58:
            self.emit(f"auipc x{rd}, {rng.randrange(1 << 20)}")
            self.written(rd, True)
        elif k < 0.70:
            op, size = rng.choice(LOADS)
            self.emit(f"{op} x{rd}, {self.mem_operand(size)}")
            self.written(rd, False)
        elif k < 0.80:
            op, size = rng.choice(STORES)
            self.emit(f"{op} x{self.src()}, {self.mem_operand(size)}")
        elif k < 0.84:
            csr = rng.choice(CSRS)
            self.emit(f"csrr x{rd}, {csr:#x}")
            self.written(rd, csr in self.uniform_csrs)
        elif self.mem3 and not self.diverge and k < 0.85:
            self.emit(".insn r 0x0b, 1, 0, x0, x0, x0" if rng.random() < 0.8 else "fence")
        elif k < 0.92 and depth < 2 and (self.diverge or not in_loop):
            self.branch(depth, in_loop)
        elif k < 0.95:
            lab = self.new_label()          # jal forward over one instruction
            self.emit(f"jal x{rd}, {lab}f")
            before = set(self.uniform)
            self.one(depth + 1, in_loop)    # never runs; keep only what was true before
            self.uniform &= before
            self.lines.append(f"{lab}:")
            self.written(rd, True)
        elif k < 0.97:
            t = self.dst(allow_x0=False)    # uniform indirect jump over one instruction
            self.emit(f"auipc x{t}, 0")
            self.emit(f"jalr x{rd}, 12(x{t})")
            self.emit(f"addi x{self.dst(allow_x0=False)}, x0, 1")
            self.written(t, True)
            self.written(rd, True)
        elif depth < 2:
            self.loop(depth)

    def fp_one(self, rd: int) -> None:
        """One Zfinx instruction or FP CSR access (v5)."""
        rng = self.rng
        a, b, c = self.src(), self.src(), self.src()
        rm = rng.choice(RMS)
        uni = all(r in self.uniform for r in (a, b, c))   # frm is uniform (immediate writes)
        k = rng.random()
        if k < 0.30:
            self.emit(f"{rng.choice(FP_RR)} x{rd}, x{a}, x{b}, {rm}")
        elif k < 0.45:
            self.emit(f"{rng.choice(FP_R4)} x{rd}, x{a}, x{b}, x{c}, {rm}")
        elif k < 0.50:
            if rng.random() < 0.5:
                self.emit(f"fdiv.s x{rd}, x{a}, x{b}, {rm}")
            else:
                self.emit(f"fsqrt.s x{rd}, x{a}, {rm}")
        elif k < 0.60:
            self.emit(f"{rng.choice(FP_CVT)} x{rd}, x{a}, {rm}")
        elif k < 0.80:
            if rng.random() < 0.1:
                self.emit(f"fclass.s x{rd}, x{a}")
            else:
                self.emit(f"{rng.choice(FP_SIMPLE)} x{rd}, x{a}, x{b}")
        elif k < 0.88:
            self.emit(f"li x{rd}, {rng.choice(FP_CONST) - (1 << 32) if rng.random() < 0.5 else rng.choice(FP_CONST)}")
            uni = True
        else:
            j = rng.randrange(6)
            if j == 0:
                self.emit(f"csrr x{rd}, fflags")
                uni = False
            elif j == 1:
                self.emit(f"csrrwi x{rd}, frm, {rng.randrange(5)}")
                uni = True
            elif j == 2:
                self.emit(f"csrrw x{rd}, fflags, x{a}")
                uni = False
            elif j == 3:
                self.emit(f"{rng.choice(['csrrs', 'csrrc'])} x{rd}, fflags, x{a}")
                uni = False
            elif j == 4:
                self.emit(f"{rng.choice(['csrrwi', 'csrrsi', 'csrrci'])} x{rd}, fcsr, {rng.randrange(32)}")
                uni = False
            else:
                self.emit(f"csrr x{rd}, fcsr")
                uni = False
        self.written(rd, uni)

    def amo_one(self, rd: int) -> None:
        """One Zaamo AMO on shared memory (v5): rd gets the old value (per thread)."""
        rng = self.rng
        op = rng.choice(AMOS)
        k = rng.random()
        if k < 0.4:
            self.emit(f"{op} x{rd}, x{self.src()}, (s1)")       # own word: no conflict
        elif k < 0.7:
            self.emit(f"{op} x{rd}, x{self.src()}, (s2)")       # own word: bank conflicts
        else:
            self.emit(f"{op} x{rd}, x{self.src()}, (s3)")       # the warp's word: lane order
        self.written(rd, False)

    def mem_operand(self, size: int) -> str:
        """offset(base) of a random per-thread location (section in the module docstring)."""
        rng = self.rng
        area = rng.choice(["s0", "s1", "s2", "sp"]) if self.mem3 else "s0"
        if area == "s0":
            return f"{rng.randrange(0, SCRATCH, size)}(s0)"
        if area == "s1":
            return f"{rng.randrange(8) * 256 + rng.randrange(0, 4, size)}(s1)"
        if area == "s2":
            return f"{rng.randrange(0, 64, size)}(s2)"
        return f"{rng.randrange(-64, 0, size)}(sp)"

    def branch(self, depth: int, in_loop: bool) -> None:
        rng = self.rng
        if self.diverge:
            a, b = self.src(), self.src()
        else:
            uni = sorted(self.uniform)
            a, b = rng.choice(uni), rng.choice(uni)
        lab = self.new_label()
        self.emit(f"{rng.choice(BRANCHES)} x{a}, x{b}, {lab}f")
        before = set(self.uniform)
        for _ in range(rng.randrange(1, 5)):
            self.one(depth + 1, in_loop)
        self.lines.append(f"{lab}:")
        # After the join a register is uniform only if it is uniform on both paths.
        self.uniform &= before

    def loop(self, depth: int) -> None:
        """Counted loop. The counter is reserved, so the body cannot overwrite it."""
        cnt = self.dst(allow_x0=False)
        lab = self.new_label()
        self.emit(f"addi x{cnt}, x0, {self.rng.randrange(1, 6)}")
        self.lines.append(f"{lab}:")
        self.reserved.add(cnt)
        self.uniform.add(cnt)
        outer_writes, self.writes = self.writes, set()
        for _ in range(self.rng.randrange(1, 6)):
            self.one(depth + 1, in_loop=True)
        self.emit(f"addi x{cnt}, x{cnt}, -1")
        self.emit(f"bnez x{cnt}, {lab}b")
        self.reserved.discard(cnt)
        # A later iteration can read a value that an earlier iteration made per-thread, so one
        # pass over the body is not enough. Every register the body writes is non-uniform
        # after the loop (conservative and simple). The counter ends at zero in all threads.
        self.uniform -= self.writes
        self.uniform.add(cnt)
        self.writes = outer_writes | self.writes | {cnt}


def generate(seed: int, version: int = 0, n: int = 150, diverge: bool = False) -> str:
    g = Gen(seed, version, diverge)
    head = [
        "    .text",
        "    .globl mgpu_kernel",
        "mgpu_kernel:",
        "    csrr t0, 0xcc0",
        "    csrr t1, 0xcc1",
        "    slli t1, t1, 6",
        "    add  t0, t0, t1",
        "    slli t0, t0, 8",
        "    add  s0, a0, t0",
    ]
    # Initial values: half uniform constants, half per-thread values from scratch memory.
    if g.mem3:
        head += ["    csrr t0, 0xcc0",
                 "    slli t1, t0, 2",
                 "    lui  s1, 0x10000",
                 "    add  s1, s1, t1",
                 "    slli t1, t0, 6",
                 "    lui  s2, 0x10002",
                 "    add  s2, s2, t1"]
    for r in g.regs[1:]:
        if g.rng.random() < 0.5:
            g.emit(f"li x{r}, {g.rng.getrandbits(32) - (1 << 31)}")
            g.uniform.add(r)
        else:
            g.emit(f"lw x{r}, {g.rng.randrange(0, SCRATCH, 4)}(s0)")
    if g.mem3:
        # Write every word of the new areas first: the RTL and the simulator then agree on
        # their contents (SDRAM and shared memory have no defined start value).
        for w in range(8):
            g.emit(f"sw x{g.src()}, {w * 256}(s1)")
        for off in range(0, 64, 4):
            g.emit(f"sw x{g.src()}, {off}(s2)")
            g.emit(f"sw x{g.src()}, {off - 64}(sp)")
    if g.fp:
        # The warp's AMO word (s3 = x19): all lanes clear it (one value), then use it.
        g.emit("csrr t0, 0xcc6")
        g.emit("slli t0, t0, 4")
        g.emit(f"li s3, {COMMON}")
        g.emit("add s3, s3, t0")
        g.emit("sw x0, 0(s3)")
        g.written(5, False)     # t0 now holds a per-warp value
    for _ in range(n):
        g.one()
    return "\n".join(head + g.lines + ["    ret", ""])
