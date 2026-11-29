"""ELF post-pass: reconvergence table for the IPDOM scheme (docs/DECISIONS.md D-22).

For each instruction that can send the lanes of a warp to different PCs (conditional branch,
indirect jalr), the table gives its immediate post-dominator: the first instruction that every
path from it must reach. The lanes reconverge there.

Control-flow graph rules (per kernel, intraprocedural):
  - branch: falls through and jumps to the target.
  - jal with rd = x0: jumps. jal with a link register (call): falls through (the call returns).
  - jalr with rd = x0 and rs1 = ra/t0 (return): exit. Other jalr with a link (call): falls
    through. Other jalr (indirect jump): exit (the targets are unknown).
  - exit, ecall, ebreak, illegal: exit.
A branch whose paths meet only at the exit gets no reconvergence pc (None): its lanes run
until they exit. Usage: python3 tools/ipdom.py <elf>  (prints the table)
"""
from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "isa-sim"))
import mgpu_isa as isa  # noqa: E402
from elftools.elf.elffile import ELFFile  # noqa: E402


def text_words(path) -> dict[int, int]:
    """All executable sections ({pc: word}); compliance ELFs split code into several."""
    words = {}
    with open(path, "rb") as f:
        for sec in ELFFile(f).iter_sections():
            if sec["sh_flags"] & 0x4 and sec["sh_type"] == "SHT_PROGBITS":   # SHF_EXECINSTR
                data, base = sec.data(), sec["sh_addr"]
                for i in range(0, len(data) - 3, 4):
                    words[base + i] = int.from_bytes(data[i:i + 4], "little")
    return words


def successors(pc: int, d: "isa.Decoded", end: int) -> list[int | None]:
    """None stands for the exit node. Targets outside the code also map to the exit."""
    nxt = pc + 4 if pc + 4 < end else None
    if d.illegal or d.kind in ("exit", "ecall", "ebreak"):
        return [None]
    if d.kind == "branch":
        return [nxt, (pc + d.imm) & isa.MASK]
    if d.kind == "jal":
        return [nxt] if d.rd != 0 else [(pc + d.imm) & isa.MASK]
    if d.kind == "jalr":
        if d.rd == 0:
            return [None]          # return or indirect jump
        return [nxt]               # call through a register
    return [nxt]


def build(path, version: int = 2) -> dict[int, int | None]:
    """Return {pc: reconvergence pc or None} for every instruction that can diverge."""
    cfg = isa.Config(version=version)
    words = text_words(path)
    pcs = sorted(words)
    end = pcs[-1] + 4
    dec = {pc: isa.Decoded(w, cfg) for pc, w in words.items()}
    succ = {pc: [s if s is None or s in words else None
                 for s in successors(pc, dec[pc], end)] for pc in pcs}

    # Post-dominator sets as bit masks over node indices; the exit node is index n.
    n = len(pcs)
    idx = {pc: i for i, pc in enumerate(pcs)}
    exit_bit = 1 << n
    full = (1 << (n + 1)) - 1
    pdom = [full] * n
    changed = True
    while changed:
        changed = False
        for i in range(n - 1, -1, -1):
            acc = full
            for s in succ[pcs[i]]:
                acc &= exit_bit if s is None else pdom[idx[s]]
            new = acc | (1 << i)
            if new != pdom[i]:
                pdom[i] = new
                changed = True

    def ipdom(i: int) -> int | None:
        strict = pdom[i] & ~(1 << i)
        want = bin(strict).count("1")      # the ipdom's own set is the strict set
        for j in range(n):
            if strict >> j & 1 and bin(pdom[j]).count("1") == want:
                return pcs[j]
        return None                         # only the exit post-dominates

    table = {}
    for pc in pcs:
        d = dec[pc]
        if d.kind == "branch" or (d.kind == "jalr" and not d.illegal):
            table[pc] = ipdom(idx[pc])
    return table


if __name__ == "__main__":
    for pc, r in sorted(build(sys.argv[1]).items()):
        print(f"{pc:08x} -> {'exit' if r is None else f'{r:08x}'}")
