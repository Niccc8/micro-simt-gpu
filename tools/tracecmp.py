"""Compare two retire traces per thread, in program order (docs/DECISIONS.md D-24).

A trace line is "bid tid pc rd wdata saddr ssize sdata". Lines from different threads may
interleave in any order; lines of one thread must match one for one.
From v4 the RTL adds a ninth field, a per-warp sequence number in commit order, because a
load's line (with its data) can come after the lines of later instructions. Lines with a
sequence number are sorted by it per thread, and the number is removed before the compare.
"""
from __future__ import annotations

import sys
from collections import defaultdict


def by_thread(lines):
    out = defaultdict(list)
    for ln in lines:
        ln = ln.strip()
        if ln:
            f = ln.split()
            seq = int(f[8]) if len(f) > 8 else 0
            out[(int(f[0]), int(f[1]))].append((seq, " ".join(f[:8])))
    # sorted() is stable: lines without a sequence number keep their file order.
    return {k: [ln for _, ln in sorted(v, key=lambda t: t[0])] for k, v in out.items()}


def compare(ref_lines, dut_lines, max_report: int = 5, prefix: bool = False) -> list[str]:
    """Return mismatch descriptions (empty when the traces agree).

    prefix=True (fault runs): the shorter trace of a thread must be a prefix of the longer one,
    because the two models can stop the other warps at different points after a fault.
    """
    ref, dut = by_thread(ref_lines), by_thread(dut_lines)
    errors = []
    for key in sorted(set(ref) | set(dut)):
        r, d = ref.get(key, []), dut.get(key, [])
        n = min(len(r), len(d)) if prefix else max(len(r), len(d))
        for i in range(n):
            rl = r[i] if i < len(r) else "<missing>"
            dl = d[i] if i < len(d) else "<missing>"
            if rl != dl:
                errors.append(f"bid {key[0]} tid {key[1]} instr #{i}:\n  ref {rl}\n  dut {dl}")
                break
        if len(errors) >= max_report:
            break
    return errors


if __name__ == "__main__":
    with open(sys.argv[1]) as a, open(sys.argv[2]) as b:
        errs = compare(a, b)
    print("\n".join(errs) if errs else "traces match")
    sys.exit(1 if errs else 0)
