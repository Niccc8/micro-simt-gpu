"""RV32M unit tests against the ISA simulator's reference (mgpu_isa.mul_div).

mul_random runs on top level mgpu_mul; div_random runs on top level mgpu_divsq (integer mode;
the FP modes are checked against TestFloat: tb/fp/run_testfloat.sh).
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge

import mgpu_isa as isa
from host import start

CORNERS = [0, 1, 2, 3, 0x7FFFFFFF, 0x80000000, 0x80000001, 0xFFFFFFFF, 0xFFFFFFFE, 0x10000]


def operand() -> int:
    return random.choice(CORNERS) if random.random() < 0.25 else random.getrandbits(32)


async def mul_random(dut, n: int = 100_000):
    """The product registers on the rising edge; the check runs on the next falling edge."""
    cocotb.start_soon(Clock(dut.clk_i, 10, "ns").start())
    await FallingEdge(dut.clk_i)
    for _ in range(n):
        a, b, f3 = operand(), operand(), random.randrange(4)
        dut.a_i.value, dut.b_i.value, dut.op_i.value = a, b, f3
        await FallingEdge(dut.clk_i)
        exp = isa.mul_div(f3, a, b)
        got = int(dut.y_o.value)
        assert got == exp, f"mul f3={f3} a={a:#x} b={b:#x}: got {got:#x} exp {exp:#x}"


async def div_random(dut, n: int = 20_000):
    """34-cycle latency; all four operations; division by zero and signed overflow."""
    dut.start_i.value = 0
    dut.fp_i.value = 0
    dut.rm_i.value = 0
    await start(dut, 10)
    for _ in range(n):
        a, b, f3 = operand(), operand(), random.randrange(4, 8)
        if random.random() < 0.05:
            b = 0
        if random.random() < 0.03:
            a, b = 0x80000000, 0xFFFFFFFF
        await FallingEdge(dut.clk_i)
        dut.a_i.value, dut.b_i.value, dut.op_i.value, dut.start_i.value = a, b, f3 & 3, 1
        await FallingEdge(dut.clk_i)
        dut.start_i.value = 0
        cycles = 1
        while not dut.done_o.value:
            await FallingEdge(dut.clk_i)
            cycles += 1
            assert cycles < 40, "divider did not finish"
        assert not dut.busy_o.value, "busy_o must fall with done_o"
        exp = isa.mul_div(f3, a, b)
        got = int(dut.y_o.value)
        assert got == exp, f"div f3={f3} a={a:#x} b={b:#x}: got {got:#x} exp {exp:#x}"


@cocotb.test()
async def muldiv(dut):
    if hasattr(dut, "start_i"):
        await div_random(dut)
    else:
        await mul_random(dut)
