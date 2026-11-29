"""Constrained-random RV32I(M) test programs for trace comparison (riscv-dv style, small).

A program is an assembly `mgpu_kernel`. Each thread works in its own 256-byte scratch area:
s0 = argp + (bid * 64 + tid) * 256. The generator tracks which registers hold values that
are equal in all threads ("uniform"). Without divergence (v0, v1) every branch compares two
uniform registers, so warps never split. Loop bodies have no branches in that mode, because
a body could make a branch operand non-uniform on its second iteration.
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
UNIFORM_CSRS = {0xCC1, 0xCC2, 0xCC3, 0xCC4, 0xCC6, 0xCC7}
# x1 (ra), x2 (sp) and x8 (s0, scratch base) are reserved.
REGS = [r for r in range(32) if r not in (1, 2, 8)]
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

    def src(self) -> int:
        return self.rng.choice(REGS)

    def dst(self, allow_x0: bool = True) -> int:
        if allow_x0 and self.rng.random() < 0.03:
            return 0
        return self.rng.choice([r for r in REGS[1:] if r not in self.reserved])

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
            self.emit(f"{op} x{rd}, {rng.randrange(0, SCRATCH, size)}(s0)")
            self.written(rd, False)
        elif k < 0.80:
            op, size = rng.choice(STORES)
            self.emit(f"{op} x{self.src()}, {rng.randrange(0, SCRATCH, size)}(s0)")
        elif k < 0.84:
            csr = rng.choice(CSRS)
            self.emit(f"csrr x{rd}, {csr:#x}")
            self.written(rd, csr in UNIFORM_CSRS)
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
    for r in REGS[1:]:
        if g.rng.random() < 0.5:
            g.emit(f"li x{r}, {g.rng.getrandbits(32) - (1 << 31)}")
            g.uniform.add(r)
        else:
            g.emit(f"lw x{r}, {g.rng.randrange(0, SCRATCH, 4)}(s0)")
    for _ in range(n):
        g.one()
    return "\n".join(head + g.lines + ["    ret", ""])
