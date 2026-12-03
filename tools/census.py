"""Group the timing census (synth/path_census.tcl output) by source and destination block.

Usage: python tools/census.py [file] [--period NS] [--top N] [--dst]
A block is the instance path down to the module that holds the register (generate scopes and
RAM internals removed), plus the register name without its bit index. Prints, per group, the
number of paths over the period and the worst data delay.
"""
import argparse
import re
from collections import defaultdict


def block(node: str) -> str:
    parts = node.split("|")
    parts = [p for p in parts if not p.startswith(("altsyncram", "ram_block", "auto_generated"))]
    parts = [re.sub(r"^\w+:", "", p) for p in parts]          # drop "module:" prefixes
    name = re.sub(r"\[\d+\]", "", parts[-1])
    name = re.sub(r"~\w+$", "", name)
    name = re.sub(r"_OTERM\d+", "", name)         # register duplicates made by retiming
    path = "/".join(p for p in parts[:-1] if p not in ("u_mgpu",))
    return f"{path}/{name}" if path else name


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("file", nargs="?", default="fpga/de10lite/path_census_mgpu.txt")
    ap.add_argument("--period", type=float, default=10.0)
    ap.add_argument("--top", type=int, default=30)
    ap.add_argument("--dst", action="store_true", help="group by destination only")
    a = ap.parse_args()
    groups: dict[tuple[str, str], list[float]] = defaultdict(list)
    for line in open(a.file):
        f = line.split()
        if len(f) < 4:
            continue
        delay = float(f[1])
        if delay > a.period:
            groups[("*" if a.dst else block(f[2]), block(f[3]))].append(delay)
    rows = sorted(groups.items(), key=lambda kv: -max(kv[1]))
    print(f"{sum(len(v) for v in groups.values())} paths over {a.period} ns in {len(rows)} groups")
    for (src, dst), d in rows[:a.top]:
        print(f"{max(d):6.2f} ns {len(d):6d}  {src}  ->  {dst}")


if __name__ == "__main__":
    main()
