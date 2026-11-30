"""Whole-core test: load a kernel through the host protocol, launch, wait, read results.

The job file (MGPU_JOB) gives IMEM words and launch parameters. Global memory was loaded by
the SDRAM model from a hex file. The test writes a result JSON named in the job file.
"""
import json
import os

import cocotb
from cocotb.triggers import ClockCycles

from host import Host, start


@cocotb.test()
async def run_kernel(dut):
    job = json.load(open(os.environ["MGPU_JOB"]))
    host = Host(dut)
    dut.dump_i.value = 0
    dut.dump_lo_i.value = job["dump_lo"]
    dut.dump_hi_i.value = job["dump_hi"]
    await start(dut)
    await host.write(0, job["imem"])
    if job.get("tab"):
        await host.write(0x0100_0000, job["tab"])     # IPDOM reconvergence table
    total: dict[str, int] = {}
    for step in job.get("steps") or [{"args": None, "bdim": job["bdim"], "gdim": job["gdim"]}]:
        if step["args"] is not None:
            await host.write(job["argp"], step["args"])
        for name, value in (("entry", job["entry"]), ("argp", job["argp"]),
                            ("bdim", step["bdim"]), ("gdim", step["gdim"])):
            await host.set_reg(name, value)
        if job.get("launch_delay"):   # idle cycles before the launch set the refresh phase
            await ClockCycles(dut.clk_i, job["launch_delay"])
        await host.set_reg("ctrl", 1)
        waited = 0
        while not (int(dut.status_o.value) & 0b110):
            await ClockCycles(dut.clk_i, 256)
            waited += 256
            assert waited < job.get("max_cycles", 50_000_000), "kernel timeout"
        status = await host.reg("status")
        for k, v in (await host.counters()).items():
            total[k] = total.get(k, 0) + v
        if status & 0b100:
            break
    res = {"status": status, "counters": total}
    if status & 0b100:
        res["fault"] = {k: await host.reg("fault_" + k) for k in ("cause", "pc", "slot", "bid")}
    dut.dump_i.value = 1
    await ClockCycles(dut.clk_i, 2)
    dut.dump_i.value = 0
    await ClockCycles(dut.clk_i, 2)
    res["sdram_errors"] = int(dut.sdram_errors_o.value)
    json.dump(res, open(job["result"], "w"), indent=1)
