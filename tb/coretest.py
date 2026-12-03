"""pytest-side whole-core test helper: ISA simulator vs RTL on one Launch."""
from __future__ import annotations

import json
import os
from pathlib import Path

import mgpu_isa
import mgpulib as M
import sim
import tracecmp


def write_hex(path: Path, items) -> None:
    """$readmemh image of 16-bit SDRAM words with @address lines."""
    with open(path, "w") as f:
        for addr, data in items:
            phys = addr - mgpu_isa.GLOBAL_BASE
            assert phys % 2 == 0
            if len(data) % 2:
                data += b"\0"
            f.write(f"@{phys // 2:x}\n")
            for i in range(0, len(data), 2):
                f.write(f"{int.from_bytes(data[i:i + 2], 'little'):04x}\n")


def read_dump(path: Path, count_hw: int) -> bytes:
    vals = []
    for ln in open(path):
        ln = ln.split("//")[0].strip()
        if ln and not ln.startswith("@"):
            vals.append(int(ln, 16))
    assert len(vals) >= count_hw, f"dump too short: {len(vals)} < {count_hw}"
    return b"".join(v.to_bytes(2, "little") for v in vals[:count_hw])


def run(launch: M.Launch, version: int, tag: str, expect_fault: int | None = None,
        reconv: str = "minsp", params: dict | None = None, launch_delay: int = 0) -> dict:
    """Run on the ISA simulator and the RTL and compare everything. Returns the RTL result."""
    ref_trace: list[str] = []
    ref_fault = None
    stats = None
    try:
        ref_outs, stats = M.run_isa(launch, version, ref_trace, reconv=reconv)
        launch.check(ref_outs)
    except mgpu_isa.Fault as f:
        ref_fault = f
    assert (ref_fault.cause if ref_fault else None) == expect_fault, \
        f"ISA simulator fault {ref_fault}, expected cause {expect_fault}"

    jobdir = M.BUILD / "jobs" / f"v{version}" / tag
    jobdir.mkdir(parents=True, exist_ok=True)
    img = M.load_elf(launch.elf, 1 << launch.imem_aw)
    write_hex(jobdir / "sdram.hex", img.segments + launch.inputs)
    # Large programs go into IMEM by $readmemh; small ones through the host protocol.
    backdoor = launch.imem_aw > 11
    if backdoor:
        with open(jobdir / "imem.hex", "w") as f:
            f.writelines(f"{w:08x}\n" for w in img.imem[:(img.text_bytes + 3) // 4])
    lo = min(a for a, _ in launch.outputs.values()) - mgpu_isa.GLOBAL_BASE
    hi = max(a + n for a, n in launch.outputs.values()) - mgpu_isa.GLOBAL_BASE
    job = {"imem": [] if backdoor else img.imem[:(img.text_bytes + 3) // 4],
           "entry": launch.entry,
           "argp": launch.argp, "bdim": launch.bdim, "gdim": launch.gdim,
           "dump_lo": lo // 2, "dump_hi": (hi + 1) // 2 - 1,
           "result": str(jobdir / "result.json"),
           "steps": [{"args": None if a is None else [int.from_bytes(a[i:i + 4], "little")
                                                      for i in range(0, len(a), 4)],
                      "bdim": b, "gdim": g} for a, b, g in launch.launches()],
           "tab": []}
    if reconv == "ipdom":
        if launch.ipdom is None:
            import ipdom
            launch.ipdom = ipdom.build(launch.elf, version)
        aw = launch.imem_aw
        job["tab"] = [0] * ((img.text_bytes + 3) // 4)
        for pc, rpc in launch.ipdom.items():
            if rpc is not None and pc // 4 < len(job["tab"]):
                job["tab"][pc // 4] = (1 << aw) | (rpc // 4)
    job["launch_delay"] = launch_delay   # idle cycles before each launch (refresh phase)
    json.dump(job, open(jobdir / "job.json", "w"))
    for p in ("trace.txt", "result.json", "dump.hex"):
        (jobdir / p).unlink(missing_ok=True)
    plus = [f"+trace={jobdir / 'trace.txt'}", f"+sdram_load={jobdir / 'sdram.hex'}",
            f"+sdram_dump={jobdir / 'dump.hex'}"]
    if backdoor:
        plus.append(f"+imem_load={jobdir / 'imem.hex'}")
    sim.run("sim_top", "cocotb_core",
            parameters={"ImemAw": launch.imem_aw, "Reconv": int(reconv == "ipdom"),
                        **(params or {})},
            defines={"MGPU_TRACE": 1, "MGPU_SIM": 1,
                     **({"MGPU_PROBE": 1} if os.environ.get("MGPU_PROBE") else {})},
            plusargs=plus,
            env={"MGPU_JOB": str(jobdir / "job.json")})
    res = json.load(open(jobdir / "result.json"))
    assert res["sdram_errors"] == 0, "SDRAM model reported timing violations"

    errs = tracecmp.compare(ref_trace, open(jobdir / "trace.txt"),
                            prefix=ref_fault is not None and version >= 1)
    assert not errs, "trace mismatch:\n" + "\n".join(errs)

    if ref_fault:
        f = res.get("fault")
        assert f, f"RTL finished but the ISA simulator faulted: {ref_fault}"
        got = (f["cause"], f["pc"], f["slot"], f["bid"])
        exp = (ref_fault.cause, ref_fault.pc, ref_fault.warp * 8 + ref_fault.lane, ref_fault.bid)
        assert got == exp, f"fault (cause, pc, slot, bid): RTL {got} ISA {exp}"
        return res

    assert res["status"] & 0b110 == 0b010, \
        f"RTL status {res['status']:#x}, fault {res.get('fault')}"
    dump = read_dump(jobdir / "dump.hex", (hi - lo + 1) // 2)
    outs = {k: dump[a - mgpu_isa.GLOBAL_BASE - lo:a - mgpu_isa.GLOBAL_BASE - lo + n]
            for k, (a, n) in launch.outputs.items()}
    launch.check(outs)
    c = res["counters"]
    assert c["issued"] == stats.issued, f"issued: RTL {c['issued']} ISA {stats.issued}"
    assert c["lanes"] == stats.lanes, f"lanes: RTL {c['lanes']} ISA {stats.lanes}"
    assert c["blocks"] == sum(g for _, _, g in launch.launches())
    res["isa_stats"] = {"issued": stats.issued, "lanes": stats.lanes}
    return res
