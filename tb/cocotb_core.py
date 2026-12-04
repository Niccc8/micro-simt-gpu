"""Whole-core test: load a kernel through the host protocol, launch, wait, read results.

The job file (MGPU_JOB) gives IMEM words and launch parameters. Global memory was loaded by
the SDRAM model from a hex file. The test writes a result JSON named in the job file.
With "queue" (v6), the steps run from the launch queue: each step's arguments go to their
own block, then one LAUNCH command per step and END; the host only starts the queue.
"""
import json
import os

import cocotb
from cocotb.triggers import ClockCycles

from host import Host, start
from mgpulib import queue_argp, queue_commands


@cocotb.test()
async def run_kernel(dut):
    job = json.load(open(os.environ["MGPU_JOB"]))
    host = Host(dut)
    dut.dump_i.value = 0
    dut.dump_lo_i.value = job["dump_lo"]
    dut.dump_hi_i.value = job["dump_hi"]
    await start(dut)
    await host.write(0, job["imem"])
    total: dict[str, int] = {}
    per_step: list[dict[str, int]] = []
    if job.get("queue"):
        await run_queue(dut, host, job)
        return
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
        per_step.append(await host.counters())
        for k, v in per_step[-1].items():
            total[k] = total.get(k, 0) + v
        if status & 0b100:
            break
    await finish(dut, host, job, status, total, per_step)


async def run_queue(dut, host: Host, job: dict) -> None:
    steps = job["steps"]
    qcmd = job["argp"] + 0x8000
    cmds = []
    for i, step in enumerate(steps):
        argp = job["argp"]
        if step["args"] is not None:
            assert len(step["args"]) <= 64, "step arguments over 256 bytes"
            argp = queue_argp(job["argp"], i)
            await host.write(argp, step["args"])
        cmds.append(("launch", job["entry"], argp, step["bdim"], step["gdim"]))
    cmds.append(("end",))
    await host.write(qcmd, queue_commands(cmds))
    await host.set_reg("qaddr", qcmd)
    await host.set_reg("qctrl", 1)
    waited = 0
    while int(dut.status_o.value) & 0b1000:
        await ClockCycles(dut.clk_i, 256)
        waited += 256
        assert waited < job.get("max_cycles", 50_000_000), "queue timeout"
    assert await host.reg("qaddr") == qcmd + 16 * len(cmds), "queue stopped early"
    await finish(dut, host, job, await host.reg("status"), await host.counters())


async def finish(dut, host: Host, job: dict, status: int, total: dict,
                 per_step: list | None = None) -> None:
    res = {"status": status, "counters": total, "steps": per_step or []}
    if status & 0b100:
        res["fault"] = {k: await host.reg("fault_" + k) for k in ("cause", "pc", "slot", "bid")}
    dut.dump_i.value = 1
    await ClockCycles(dut.clk_i, 2)
    dut.dump_i.value = 0
    await ClockCycles(dut.clk_i, 2)
    res["sdram_errors"] = int(dut.sdram_errors_o.value)
    json.dump(res, open(job["result"], "w"), indent=1)
