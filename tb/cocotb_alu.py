"""ALU unit test: random and corner operands against the ISA simulator's ALU."""
import random

import cocotb
from cocotb.triggers import Timer

import mgpu_isa as isa

OPS = {0b0000: (0, False), 0b0001: (1, False), 0b0010: (2, False), 0b0011: (3, False),
       0b0100: (4, False), 0b0101: (5, False), 0b0110: (6, False), 0b0111: (7, False),
       0b1000: (0, True), 0b1101: (5, True)}
CORNERS = [0, 1, 2, 31, 32, 0x7FFFFFFF, 0x80000000, 0x80000001, 0xFFFFFFFF, 0xFFFFFFFE]
N = 20000


def operand() -> int:
    return random.choice(CORNERS) if random.random() < 0.2 else random.getrandbits(32)


@cocotb.test()
async def alu_random(dut):
    for op, (f3, alt) in OPS.items():
        for _ in range(N):
            a, b = operand(), operand()
            dut.op_i.value, dut.a_i.value, dut.b_i.value = op, a, b
            await Timer(1, "ns")
            exp = isa.alu(f3, alt, a, b)
            got = int(dut.y_o.value)
            assert got == exp, f"op {op:04b} a={a:#x} b={b:#x}: got {got:#x} expected {exp:#x}"


@cocotb.test()
async def branch_random(dut):
    for f3 in (0, 1, 4, 5, 6, 7):
        for _ in range(N):
            a = operand()
            b = a if random.random() < 0.2 else operand()
            dut.funct3_i.value, dut.op_i.value, dut.a_i.value, dut.b_i.value = f3, 0b1000, a, b
            await Timer(1, "ns")
            exp = isa.branch_taken(f3, a, b)
            assert bool(dut.taken_o.value) == exp, f"f3 {f3} a={a:#x} b={b:#x}"
