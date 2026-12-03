"""MGPU ISA simulator: the golden model for RTL trace comparison.

The simulator executes the MGPU ISA (docs/SPEC.md section 4) warp by warp, with no timing.
It follows the same rules as the RTL where the rules are visible in a trace:
  - Warp order: round-robin, one warp instruction per pick.
  - v0, v1: one PC per warp; a branch that splits the active lanes is a DIVERGENCE fault.
  - v2+: one PC and one call depth per thread. Reconvergence scheme (Config.reconv):
      "minsp": issue the lanes with the smallest key (15 - depth, pc)       (D-08)
      "ipdom": stack of {mask, reconvergence pc}; inside the top entry, the lanes with the
               smallest pc issue; a divergent branch pushes {active lanes, ipdom(pc)}  (D-22)
  - Fault priority: illegal, ecall/ebreak, memory (lowest lane; misaligned first),
    divergence, fetch fault on the next PC.
  - Address translation for GLOBAL and LOCAL (docs/DECISIONS.md D-13).
  - v3+: SHARED window (16 KB per core, kept from block to block), interleaved LOCAL stacks
    (D-23), and `bar`: a warp at a barrier waits until every warp with live threads is at one.
  - v5+: Zfinx single precision (SoftFloat 3e through fpref.py), per-thread fflags and frm
    (0 at block start), writable FP CSRs. An invalid frm with dynamic rounding is an illegal
    instruction of the lowest such lane, checked right after the decode check.
  - v5+: Zaamo word AMOs on SHARED addresses only (D-15; other regions: store/AMO access
    fault, misaligned: store/AMO misaligned). The lanes of a warp apply in lane order; rd gets
    the old value. The trace shows an AMO like a load (rd and the old value).
  - Trace line per active lane: "bid tid pc rd wdata saddr ssize sdata".
"""
from __future__ import annotations

from dataclasses import dataclass, field

import fpref

MASK = 0xFFFF_FFFF
IMEM_WORDS = 2048
SDRAM_BYTES = 64 << 20
LOCAL_BASE = 0x2000_0000
LOCAL_PHYS = 0x03F0_0000
GLOBAL_BASE = 0x8000_0000
SHARED_BASE = 0x1000_0000
SHARED_BYTES = 16 << 10     # stored after the SDRAM bytes in Machine.mem

CSR_TID, CSR_BID, CSR_BDIM, CSR_GDIM, CSR_ARGP = 0xCC0, 0xCC1, 0xCC2, 0xCC3, 0xCC4
CSR_LANE, CSR_WARP, CSR_CORE, CSR_SP0 = 0xCC5, 0xCC6, 0xCC7, 0xCC8
CSR_FFLAGS, CSR_FRM, CSR_FCSR = 0x001, 0x002, 0x003

FETCH_MISALIGNED, FETCH_ACCESS, ILLEGAL, BREAKPOINT = 0, 1, 2, 3
LOAD_MISALIGNED, LOAD_ACCESS, STORE_MISALIGNED, STORE_ACCESS = 4, 5, 6, 7
ECALL, DIVERGENCE, STACK_OVERFLOW, CONFIG = 8, 24, 25, 31
LINK_REGS = (1, 5)          # RISC-V return-address-stack hint registers
# Zaamo funct5 -> function of (old, rs2) (v5).
AMO_OPS = {
    0b00001: lambda o, v: v,                                            # amoswap
    0b00000: lambda o, v: (o + v) & MASK,                               # amoadd
    0b00100: lambda o, v: o ^ v,                                        # amoxor
    0b01100: lambda o, v: o & v,                                        # amoand
    0b01000: lambda o, v: o | v,                                        # amoor
    0b10000: lambda o, v: o if s32(o) <= s32(v) else v,                 # amomin
    0b10100: lambda o, v: o if s32(o) >= s32(v) else v,                 # amomax
    0b11000: lambda o, v: min(o, v),                                    # amominu
    0b11100: lambda o, v: max(o, v),                                    # amomaxu
}
IPDOM_DEPTH = 8             # stack entries per warp, base entry included (= RTL IpdomDepth)


class Fault(Exception):
    """A kernel abort, with the same fields as the RTL fault registers."""

    def __init__(self, cause: int, pc: int = 0, bid: int = 0, warp: int = 0, lane: int = 0):
        super().__init__(f"fault cause={cause} pc={pc:#x} bid={bid} warp={warp} lane={lane}")
        self.cause, self.pc, self.bid, self.warp, self.lane = cause, pc, bid, warp, lane


@dataclass
class Config:
    version: int = 0
    num_warps: int = 8
    num_lanes: int = 8
    stack_bytes: int = 256
    core_id: int = 0
    imem_words: int = IMEM_WORDS     # 2048 on the board; compliance builds use more
    reconv: str = "minsp"            # v2+: "minsp" or "ipdom"
    ipdom: dict | None = None        # ipdom scheme: branch pc -> reconvergence pc (None: exit)

    @property
    def diverge(self) -> bool:
        return self.version >= 2

    @property
    def has_m(self) -> bool:
        return self.version >= 1

    @property
    def has_mem3(self) -> bool:
        """v3 memory system: SHARED, interleaved stacks, bar."""
        return self.version >= 3

    @property
    def has_f(self) -> bool:
        """v5: Zfinx FP32."""
        return self.version >= 5

    @property
    def has_a(self) -> bool:
        """v5: Zaamo atomics on shared memory."""
        return self.version >= 5

    @property
    def local_bytes(self) -> int:
        return self.num_warps * self.num_lanes * self.stack_bytes


@dataclass
class Stats:
    issued: int = 0      # warp instructions
    lanes: int = 0       # sum of active lanes
    blocks: int = 0
    by_class: dict = field(default_factory=dict)


def sext(value: int, bits: int) -> int:
    value &= (1 << bits) - 1
    return value - (1 << bits) if value >> (bits - 1) else value


def s32(value: int) -> int:
    return sext(value, 32)


def translate(cfg: Config, addr: int) -> int | None:
    """Virtual address to an index of Machine.mem, or None for an access fault.
    Indexes below SDRAM_BYTES are SDRAM byte addresses; shared memory follows them."""
    if addr >> 26 == 0b100000 and (addr & 0x3FF_FFFF) < LOCAL_PHYS:
        return addr & 0x3FF_FFFF
    if addr >> 28 == 0x2 and (addr & 0x0FFF_FFFF) < cfg.local_bytes:
        v = addr & 0x0FFF_FFFF
        if not cfg.has_mem3:
            return LOCAL_PHYS + v
        # Interleaved stacks (D-23): word w of thread slot t at (w * T + t) * 4.
        threads = cfg.num_warps * cfg.num_lanes
        t, o = divmod(v, cfg.stack_bytes)
        return LOCAL_PHYS + ((o >> 2) * threads + t) * 4 + (o & 3)
    if cfg.has_mem3 and addr >> 28 == 0x1 and (addr & 0x0FFF_FFFF) < SHARED_BYTES:
        return SDRAM_BYTES + (addr & 0x0FFF_FFFF)
    return None


class Decoded:
    """Fields of one instruction. Built once per IMEM word and cached."""

    __slots__ = ("word", "opc", "rd", "rs1", "rs2", "rs3", "f3", "f7", "imm", "kind", "illegal",
                 "csr", "fop")

    def __init__(self, word: int, cfg: Config):
        self.word = word
        self.opc = (word >> 2) & 0x1F
        self.rd = (word >> 7) & 31
        self.f3 = (word >> 12) & 7
        self.rs1 = (word >> 15) & 31
        self.rs2 = (word >> 20) & 31
        self.rs3 = word >> 27
        self.f7 = word >> 25
        self.fop = 0
        self.csr = word >> 20
        self.imm = 0
        self.kind = "illegal"
        self.illegal = True
        self._decode(cfg)

    def _decode(self, cfg: Config) -> None:
        w, f3, f7 = self.word, self.f3, self.f7
        imm_i = sext(w >> 20, 12)
        if w & 3 != 3:
            return
        ok = False
        opc = self.opc
        if opc == 0b01101:                                   # LUI
            self.kind, self.imm, ok = "lui", w & 0xFFFF_F000, True
        elif opc == 0b00101:                                 # AUIPC
            self.kind, self.imm, ok = "auipc", w & 0xFFFF_F000, True
        elif opc == 0b11011:                                 # JAL
            imm = ((w >> 31) << 20) | (((w >> 12) & 0xFF) << 12) | (((w >> 20) & 1) << 11) \
                | (((w >> 21) & 0x3FF) << 1)
            self.kind, self.imm, ok = "jal", sext(imm, 21), True
        elif opc == 0b11001:                                 # JALR
            self.kind, self.imm, ok = "jalr", imm_i, f3 == 0
        elif opc == 0b11000:                                 # BRANCH
            imm = ((w >> 31) << 12) | (((w >> 7) & 1) << 11) | (((w >> 25) & 0x3F) << 5) \
                | (((w >> 8) & 0xF) << 1)
            self.kind, self.imm, ok = "branch", sext(imm, 13), f3 not in (2, 3)
        elif opc == 0b00000:                                 # LOAD
            self.kind, self.imm, ok = "load", imm_i, f3 in (0, 1, 2, 4, 5)
        elif opc == 0b01000:                                 # STORE
            imm = ((w >> 25) << 5) | ((w >> 7) & 31)
            self.kind, self.imm, ok = "store", sext(imm, 12), f3 in (0, 1, 2)
        elif opc == 0b00100:                                 # OP-IMM
            self.kind, self.imm = "opimm", imm_i
            ok = (f7 == 0) if f3 == 1 else (f7 in (0, 0x20)) if f3 == 5 else True
        elif opc == 0b01100:                                 # OP
            self.kind = "op"
            ok = f7 == 0 or (f7 == 0x20 and f3 in (0, 5)) or (f7 == 1 and cfg.has_m)
        elif cfg.has_a and opc == 0b01011:                  # AMO (Zaamo, word)
            self.kind, self.fop = "amo", f7 >> 2
            ok = f3 == 2 and self.fop in AMO_OPS
        elif opc == 0b00011:                                 # MISC-MEM
            self.kind, ok = "fence", f3 in (0, 1)
        elif opc == 0b11100:                                 # SYSTEM
            if f3 == 0:
                if w == 0x0000_0073:
                    self.kind, ok = "ecall", True
                elif w == 0x0010_0073:
                    self.kind, ok = "ebreak", True
            else:
                self.kind = "csr"
                ro = bool(f3 & 2) and self.rs1 == 0 and CSR_TID <= self.csr <= CSR_SP0
                fpc = cfg.has_f and self.csr in (CSR_FFLAGS, CSR_FRM, CSR_FCSR) and f3 != 4
                ok = ro or fpc
        elif cfg.has_f and opc >> 2 == 0b100:               # R4: fmadd fmsub fnmsub fnmadd
            self.kind, self.fop = "fpl", fpref.MADD + (opc & 3)
            ok = f7 & 3 == 0 and f3 not in (5, 6)
        elif cfg.has_f and opc == 0b10100:                  # OP-FP (Zfinx, single)
            f5, rs2, rm_ok = f7 >> 2, self.rs2, f3 not in (5, 6)
            if f7 & 3:
                pass
            elif f5 in (0, 1, 2):
                self.kind, self.fop, ok = "fpl", (fpref.ADD, fpref.SUB, fpref.MUL)[f5], rm_ok
            elif f5 == 0b00011:
                self.kind, self.fop, ok = "fpd", fpref.DIV, rm_ok
            elif f5 == 0b01011 and rs2 == 0:
                self.kind, self.fop, ok = "fpd", fpref.SQRT, rm_ok
            elif f5 == 0b11000 and rs2 in (0, 1):
                self.kind, self.fop, ok = "fpl", (fpref.F2I, fpref.F2UI)[rs2], rm_ok
            elif f5 == 0b11010 and rs2 in (0, 1):
                self.kind, self.fop, ok = "fpl", (fpref.I2F, fpref.UI2F)[rs2], rm_ok
            elif (f5 == 0b00100 and f3 in (0, 1, 2)) or (f5 == 0b00101 and f3 in (0, 1)) or \
                    (f5 == 0b10100 and f3 in (0, 1, 2)) or (f5 == 0b11100 and f3 == 1 and rs2 == 0):
                self.kind, ok = "fps", True
        elif opc == 0b00010:                                 # custom-0
            fields_zero = f7 == 0 and self.rd == 0 and self.rs1 == 0 and self.rs2 == 0
            if f3 == 0 and fields_zero:
                self.kind, ok = "exit", True
            elif f3 == 1 and fields_zero and cfg.has_mem3:
                self.kind, ok = "bar", True
        self.illegal = not ok
        if not ok:
            self.kind = "illegal"


def alu(op_f3: int, alt: bool, a: int, b: int) -> int:
    """RV32I ALU. alt = funct7[5] for SUB/SRA."""
    if op_f3 == 0:
        return (a - b) & MASK if alt else (a + b) & MASK
    if op_f3 == 1:
        return (a << (b & 31)) & MASK
    if op_f3 == 2:
        return int(s32(a) < s32(b))
    if op_f3 == 3:
        return int(a < b)
    if op_f3 == 4:
        return a ^ b
    if op_f3 == 5:
        return (s32(a) >> (b & 31)) & MASK if alt else a >> (b & 31)
    if op_f3 == 6:
        return a | b
    return a & b


def mul_div(f3: int, a: int, b: int) -> int:
    """RV32M. Division by zero and overflow follow the RISC-V rules."""
    sa, sb = s32(a), s32(b)
    if f3 == 0:
        return (a * b) & MASK
    if f3 == 1:
        return ((sa * sb) >> 32) & MASK
    if f3 == 2:
        return ((sa * b) >> 32) & MASK
    if f3 == 3:
        return ((a * b) >> 32) & MASK
    if f3 == 4:   # div
        if b == 0:
            return MASK
        if sa == -(1 << 31) and sb == -1:
            return a
        q = abs(sa) // abs(sb)
        return (-q if (sa < 0) != (sb < 0) else q) & MASK
    if f3 == 5:   # divu
        return MASK if b == 0 else a // b
    if f3 == 6:   # rem
        if b == 0:
            return a
        if sa == -(1 << 31) and sb == -1:
            return 0
        r = abs(sa) % abs(sb)
        return (-r if sa < 0 else r) & MASK
    return a if b == 0 else a % b   # remu


def branch_taken(f3: int, a: int, b: int) -> bool:
    if f3 >> 1 == 0:
        res = a == b
    elif f3 >> 1 == 2:
        res = s32(a) < s32(b)
    else:
        res = a < b
    return res != bool(f3 & 1)


class BlockState:
    """Thread state of one block: registers, PCs, call depths, live bits, IPDOM stacks."""

    def __init__(self, nt: int, entry: int, bdim: int):
        self.regs = [[0] * 32 for _ in range(nt)]
        self.pcs = [entry] * nt
        self.depth = [0] * nt
        self.live = [t < bdim for t in range(nt)]
        self.fflags = [0] * nt
        self.frm = [0] * nt
        self.stack: list = []
        self.at_bar: list = []


def depth_change(d: "Decoded") -> int:
    """Call-depth change from the RISC-V return-address-stack hints (D-08)."""
    rd_link, rs1_link = d.rd in LINK_REGS, d.rs1 in LINK_REGS
    if d.kind == "jal":
        return 1 if rd_link else 0
    if d.kind == "jalr":
        if rd_link and rs1_link:
            return 1 if d.rd == d.rs1 else 0
        if rd_link:
            return 1
        if rs1_link:
            return -1
    return 0


class Machine:
    """One MGPU core with its global memory."""

    def __init__(self, cfg: Config | None = None):
        self.cfg = cfg or Config()
        self.mem = bytearray(SDRAM_BYTES + SHARED_BYTES)
        self.imem = [0] * self.cfg.imem_words
        self._dec: dict[int, Decoded] = {}

    # ---- memory helpers (host view) ------------------------------------------------------
    def write_global(self, addr: int, data: bytes) -> None:
        off = addr - GLOBAL_BASE
        self.mem[off:off + len(data)] = data

    def read_global(self, addr: int, size: int) -> bytes:
        off = addr - GLOBAL_BASE
        return bytes(self.mem[off:off + size])

    def load_imem(self, words: list[int], base: int = 0) -> None:
        for i, w in enumerate(words):
            self.imem[base // 4 + i] = w & MASK
        self._dec.clear()

    def decode(self, pc: int) -> Decoded:
        d = self._dec.get(pc)
        if d is None:
            d = Decoded(self.imem[pc >> 2], self.cfg)
            self._dec[pc] = d
        return d

    # ---- launch --------------------------------------------------------------------------
    def launch(self, entry: int, argp: int, bdim: int, gdim: int, trace=None) -> Stats:
        cfg = self.cfg
        bad_entry = entry >= 4 * cfg.imem_words or entry & 3
        if bdim == 0 or bdim > cfg.num_warps * cfg.num_lanes or bad_entry:
            raise Fault(CONFIG)
        stats = Stats()
        for bid in range(gdim):
            self._run_block(entry, argp, bid, bdim, gdim, stats, trace)
            stats.blocks += 1
        return stats

    def _run_block(self, entry, argp, bid, bdim, gdim, stats, trace) -> None:
        cfg = self.cfg
        nw, nl = cfg.num_warps, cfg.num_lanes
        nt = nw * nl
        st = BlockState(nt, entry, bdim)
        # IPDOM base entry: all live lanes, no reconvergence pc.
        st.stack = [[(sum(1 << l for l in range(nl) if st.live[w * nl + l]), None)]
                    for w in range(nw)]
        st.at_bar = [False] * nw
        rr = nw - 1
        while True:
            pick = None
            for k in range(1, nw + 1):
                w = (rr + k) % nw
                if any(st.live[w * nl:(w + 1) * nl]) and not st.at_bar[w]:
                    pick = w
                    break
            if pick is None:
                if any(st.at_bar):              # every live warp is at a barrier: release
                    st.at_bar = [False] * nw
                    continue
                return
            rr = pick
            act = self._select(pick, st)
            if self._step(pick, act, st, bid, bdim, gdim, argp, stats, trace) == "bar":
                st.at_bar[pick] = True

    def _select(self, warp: int, st: "BlockState") -> list[int]:
        """Lanes that issue next in this warp (D-08, D-22)."""
        cfg = self.cfg
        nl = cfg.num_lanes
        base = warp * nl
        live = [l for l in range(nl) if st.live[base + l]]
        if not cfg.diverge:
            return live
        if cfg.reconv == "minsp":
            key = {l: (15 - st.depth[base + l], st.pcs[base + l]) for l in live}
            kmin = min(key.values())
            return [l for l in live if key[l] == kmin]
        stack = st.stack[warp]
        while True:
            mask, rpc = stack[-1]
            elig = [l for l in live if mask >> l & 1 and st.pcs[base + l] != rpc]
            if elig or len(stack) == 1:
                break
            stack.pop()   # every thread of the top entry reached its reconvergence pc
        pmin = min(st.pcs[base + l] for l in elig)
        return [l for l in elig if st.pcs[base + l] == pmin]

    def _csr(self, csr: int, warp: int, lane: int, bid, bdim, gdim, argp) -> int:
        cfg = self.cfg
        tid = warp * cfg.num_lanes + lane
        slot = cfg.core_id * cfg.num_warps * cfg.num_lanes + tid
        return {
            CSR_TID: tid, CSR_BID: bid, CSR_BDIM: bdim, CSR_GDIM: gdim, CSR_ARGP: argp,
            CSR_LANE: lane, CSR_WARP: warp, CSR_CORE: cfg.core_id,
            CSR_SP0: (LOCAL_BASE + (slot + 1) * cfg.stack_bytes) & MASK,
        }[csr]

    def _step(self, warp, act, st, bid, bdim, gdim, argp, stats, trace) -> str:
        cfg = self.cfg
        nl = cfg.num_lanes
        base = warp * nl
        pc = st.pcs[base + act[0]]   # all issuing lanes share this pc
        d = self.decode(pc)

        def fault(cause, lane=act[0]):
            raise Fault(cause, pc, bid, warp, lane)

        if d.illegal:
            fault(ILLEGAL)
        if d.kind in ("fpl", "fpd") and d.f3 == 7:
            for lane in act:                      # lowest lane with an invalid dynamic mode
                if st.frm[base + lane] > 4:
                    fault(ILLEGAL, lane)
        if d.kind == "ecall":
            fault(ECALL)
        if d.kind == "ebreak":
            fault(BREAKPOINT)

        results: dict[int, int] = {}
        stores: dict[int, tuple[int, int, int]] = {}
        npc: dict[int, int] = {}
        taken: dict[int, bool] = {}
        fpfl: dict[int, int] = {}                 # FP flags of each lane (v5)
        csrw: dict[int, tuple[int, int]] = {}     # new (frm, fflags) of each lane (v5)
        mem_fault = None
        for lane in act:
            r = st.regs[base + lane]
            a, b = r[d.rs1], r[d.rs2]
            k = d.kind
            npc[lane] = pc + 4
            if k == "lui":
                results[lane] = d.imm
            elif k == "auipc":
                results[lane] = (pc + d.imm) & MASK
            elif k == "jal":
                results[lane] = pc + 4
                npc[lane] = (pc + d.imm) & MASK
            elif k == "jalr":
                results[lane] = pc + 4
                npc[lane] = (a + d.imm) & MASK & ~1
            elif k == "branch":
                taken[lane] = branch_taken(d.f3, a, b)
                if taken[lane]:
                    npc[lane] = (pc + d.imm) & MASK
            elif k == "opimm":
                results[lane] = alu(d.f3, d.f3 == 5 and bool(d.f7 & 0x20), a, d.imm & MASK)
            elif k == "op":
                if d.f7 == 1:
                    results[lane] = mul_div(d.f3, a, b)
                else:
                    results[lane] = alu(d.f3, bool(d.f7 & 0x20), a, b)
            elif k == "csr" and d.csr in (CSR_FFLAGS, CSR_FRM, CSR_FCSR):
                t = base + lane
                ffl, frm = st.fflags[t], st.frm[t]
                old = {CSR_FFLAGS: ffl, CSR_FRM: frm, CSR_FCSR: (frm << 5) | ffl}[d.csr]
                src = d.rs1 if d.f3 & 4 else a
                new = (src, old | src, old & ~src)[(d.f3 & 3) - 1] & 0xFF
                if d.csr == CSR_FFLAGS:
                    csrw[lane] = (frm, new & 31)
                elif d.csr == CSR_FRM:
                    csrw[lane] = (new & 7, ffl)
                else:
                    csrw[lane] = (new >> 5, new & 31)
                results[lane] = old
            elif k == "csr":
                results[lane] = self._csr(d.csr, warp, lane, bid, bdim, gdim, argp)
            elif k in ("fpl", "fpd"):
                rm = st.frm[base + lane] if d.f3 == 7 else d.f3
                results[lane], fpfl[lane] = fpref.op(d.fop, a, b, r[d.rs3], rm)
            elif k == "fps":
                results[lane], fpfl[lane] = fpref.simple(d.f7 >> 2, d.f3 & 3, a, b)
            elif k == "amo":
                phys = translate(cfg, a)
                mis = bool(a & 3)
                if mem_fault is None and (mis or phys is None or phys < SDRAM_BYTES):
                    mem_fault = (STORE_MISALIGNED if mis else STORE_ACCESS, lane)
                results[lane] = (a, phys)
                stores[lane] = (a, phys, b)
            elif k in ("load", "store"):
                addr = (a + d.imm) & MASK
                size = d.f3 & 3
                phys = translate(cfg, addr)
                mis = (size == 1 and addr & 1) or (size == 2 and addr & 3)
                if mem_fault is None and (mis or phys is None):
                    if k == "load":
                        mem_fault = (LOAD_MISALIGNED if mis else LOAD_ACCESS, lane)
                    else:
                        mem_fault = (STORE_MISALIGNED if mis else STORE_ACCESS, lane)
                if k == "load":
                    results[lane] = (addr, phys)
                else:
                    stores[lane] = (addr, phys, b)
        if mem_fault:
            fault(*mem_fault)

        targets = sorted(set(npc.values()))
        if not cfg.diverge:
            # v0, v1: one PC per warp. A branch diverges when some, not all, lanes take it
            # (also if both paths lead to pc + 4); a jalr diverges when the targets differ.
            if d.kind == "branch" and 0 < sum(taken.values()) < len(act):
                fault(DIVERGENCE)
            if d.kind == "jalr" and len(targets) > 1:
                fault(DIVERGENCE)
        if d.kind != "exit":
            for lane in act:                      # lowest lane first
                if npc[lane] & 3:
                    fault(FETCH_MISALIGNED, lane)
                if npc[lane] >= 4 * cfg.imem_words:
                    fault(FETCH_ACCESS, lane)

        # IPDOM: a divergent instruction pushes {active lanes, its reconvergence pc}.
        if cfg.diverge and cfg.reconv == "ipdom" and len(targets) > 1:
            rpc = (cfg.ipdom or {}).get(pc)
            stack = st.stack[warp]
            if rpc != stack[-1][1]:
                if len(stack) >= IPDOM_DEPTH:
                    fault(STACK_OVERFLOW)
                stack.append((sum(1 << l for l in act), rpc))

        # Commit.
        size = d.f3 & 3
        dd = depth_change(d)
        for lane in act:
            t = base + lane
            rd_print, wval, saddr, ssize, sdata = 0, 0, 0, 0, 0
            if d.kind == "load":
                addr, phys = results[lane]
                raw = int.from_bytes(self.mem[phys:phys + (1 << size)], "little")
                val = raw if d.f3 & 4 else sext(raw, 8 << size) & MASK
                results[lane] = val
            if d.kind == "amo":                    # lane order: later lanes see the update
                addr, phys, data = stores[lane]
                old = int.from_bytes(self.mem[phys:phys + 4], "little")
                self.mem[phys:phys + 4] = AMO_OPS[d.fop](old, data).to_bytes(4, "little")
                results[lane] = old
            if d.kind == "store":
                addr, phys, data = stores[lane]
                nbytes = 1 << size
                sdata = data & ((1 << (8 * nbytes)) - 1)
                self.mem[phys:phys + nbytes] = sdata.to_bytes(nbytes, "little")
                saddr, ssize = addr, nbytes
            if lane in results and d.rd != 0:
                st.regs[t][d.rd] = results[lane] & MASK
                rd_print, wval = d.rd, results[lane] & MASK
            if lane in fpfl:
                st.fflags[t] |= fpfl[lane]
            if lane in csrw:
                st.frm[t], st.fflags[t] = csrw[lane]
            st.pcs[t] = npc[lane]
            st.depth[t] = min(15, max(0, st.depth[t] + dd))
            if d.kind == "exit":
                st.live[t] = False
            if trace is not None:
                trace.append(f"{bid} {t} {pc:08x} {rd_print} {wval:08x} {saddr:08x} {ssize} "
                             f"{sdata:08x}")
        stats.issued += 1
        stats.lanes += len(act)
        stats.by_class[d.kind] = stats.by_class.get(d.kind, 0) + 1
        return d.kind
