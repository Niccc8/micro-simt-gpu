"""SDRAM controller unit test: random masked line writes and reads against a byte model.

Addresses fall in a few rows of every bank, so the test hits open rows, row conflicts and
closed banks. The run lasts long enough for many refreshes. The chip model counts timing
violations; the test requires zero.
"""
import random

import cocotb
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

from host import start

N_OPS = 3000


def rand_line() -> int:
    row = random.choice([0, 1, 0x1FFF, random.randrange(0x2000)])
    bank = random.randrange(4)
    col8 = random.randrange(128)
    return (row << 9) | (bank << 7) | col8


@cocotb.test()
async def sdram_random(dut):
    dut.req_valid_i.value = 0
    await start(dut)
    model: dict[int, bytearray] = {}
    lines = [rand_line() for _ in range(64)]
    busy = 0
    for _ in range(N_OPS):
        line = random.choice(lines)
        we = random.random() < 0.5 or line not in model
        data = random.getrandbits(128)
        mask = 0xFFFF if line not in model else random.getrandbits(16)
        # Handshake: the request transfers at the rising edge after a falling edge that shows
        # ready (ready does not depend on valid). Drive valid at a falling edge, then sample.
        await FallingEdge(dut.clk_i)
        dut.req_valid_i.value, dut.req_we_i.value = 1, int(we)
        dut.req_line_i.value, dut.req_wdata_i.value, dut.req_wmask_i.value = line, data, mask
        while True:
            taken = int(dut.req_ready_o.value)
            await RisingEdge(dut.clk_i)
            if taken:
                break
            await FallingEdge(dut.clk_i)
        dut.req_valid_i.value = 0
        while True:
            await FallingEdge(dut.clk_i)
            busy += 1
            if dut.rsp_valid_o.value:
                break
        if we:
            cur = model.setdefault(line, bytearray(16))
            for i in range(16):
                if mask >> i & 1:
                    cur[i] = (data >> (8 * i)) & 0xFF
        else:
            got = int(dut.rsp_rdata_o.value).to_bytes(16, "little")
            assert got == bytes(model[line]), f"line {line:#x}: {got.hex()} != {model[line].hex()}"
        if random.random() < 0.02:
            await ClockCycles(dut.clk_i, random.randrange(1, 600))   # idle: refresh happens
    await ClockCycles(dut.clk_i, 1000)
    assert int(dut.errors_o.value) == 0, "SDRAM model reported timing violations"
    dut._log.info("sdram: %d ops, %d busy cycles", N_OPS, busy)


@cocotb.test()
async def sdram_stream(dut):
    """Back-to-back requests (valid stays high), mostly row hits, both directions mixed.
    Responses come in request order; reads must see every earlier write."""
    dut.req_valid_i.value = 0
    await start(dut)
    model: dict[int, bytearray] = {}
    base = [rand_line() & ~0x7F for _ in range(4)]          # four rows, column 0
    expect: list[bytes | None] = []                         # per request: read data or None
    done = 0

    async def collect():
        nonlocal done
        while True:
            await FallingEdge(dut.clk_i)
            if dut.rsp_valid_o.value:
                exp = expect[done]
                if exp is not None:
                    got = int(dut.rsp_rdata_o.value).to_bytes(16, "little")
                    assert got == exp, f"stream read {done}: {got.hex()} != {exp.hex()}"
                done += 1
    cocotb.start_soon(collect())

    await FallingEdge(dut.clk_i)
    for n in range(N_OPS):
        line = random.choice(base) + random.randrange(16 if random.random() < 0.9 else 128)
        we = random.random() < 0.5 or line not in model
        data = random.getrandbits(128)
        mask = 0xFFFF if line not in model else random.getrandbits(16)
        dut.req_valid_i.value, dut.req_we_i.value = 1, int(we)
        dut.req_line_i.value, dut.req_wdata_i.value, dut.req_wmask_i.value = line, data, mask
        while True:
            taken = int(dut.req_ready_o.value)
            await RisingEdge(dut.clk_i)
            if taken:
                break
            await FallingEdge(dut.clk_i)
        if we:
            cur = model.setdefault(line, bytearray(16))
            for i in range(16):
                if mask >> i & 1:
                    cur[i] = (data >> (8 * i)) & 0xFF
            expect.append(None)
        else:
            expect.append(bytes(model[line]))
        await FallingEdge(dut.clk_i)
        if random.random() < 0.01:
            dut.req_valid_i.value = 0
            await ClockCycles(dut.clk_i, random.randrange(1, 300))
            await FallingEdge(dut.clk_i)
    dut.req_valid_i.value = 0
    await ClockCycles(dut.clk_i, 200)
    assert done == N_OPS, f"{done} responses for {N_OPS} requests"
    assert int(dut.errors_o.value) == 0, "SDRAM model reported timing violations"
