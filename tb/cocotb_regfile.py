"""Register file unit test: random per-lane writes and two-port reads against a model."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge

LANES, DEPTH = 8, 256


@cocotb.test()
async def regfile_random(dut):
    cocotb.start_soon(Clock(dut.clk_i, 10, "ns").start())
    model = [[0] * DEPTH for _ in range(LANES)]   # RAMs start at zero
    dut.we_i.value = 0
    await FallingEdge(dut.clk_i)
    pending = None    # (addr_a, addr_b, model snapshot) to check one cycle later
    for _ in range(20000):
        ra, rb = random.randrange(DEPTH), random.randrange(DEPTH)
        we = random.getrandbits(LANES)
        wa = ra if random.random() < 0.1 else random.randrange(DEPTH)   # read-during-write
        wd = [random.getrandbits(32) for _ in range(LANES)]
        dut.raddr_a_i.value, dut.raddr_b_i.value = ra, rb
        dut.we_i.value, dut.waddr_i.value = we, wa
        dut.wdata_i.value = sum(d << (32 * l) for l, d in enumerate(wd))
        expect = ([model[l][ra] for l in range(LANES)], [model[l][rb] for l in range(LANES)])
        for l in range(LANES):
            if we >> l & 1:
                model[l][wa] = wd[l]
        await FallingEdge(dut.clk_i)
        got_a, got_b = int(dut.rdata_a_o.value), int(dut.rdata_b_o.value)
        for l in range(LANES):
            assert (got_a >> (32 * l)) & 0xFFFFFFFF == expect[0][l], f"port a lane {l}"
            assert (got_b >> (32 * l)) & 0xFFFFFFFF == expect[1][l], f"port b lane {l}"
