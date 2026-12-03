"""cocotb-side host driver: speaks the MGPU byte protocol (docs/SPEC.md section 6).

Inputs change after a rising edge and outputs are sampled on the falling edge, so the RTL
always sees stable inputs at its rising edge.
"""
from __future__ import annotations

import cocotb

from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, Timer

CTRL = 0xF000_0000
REG = {"id": 0x000, "version": 0x004, "ctrl": 0x008, "status": 0x00C, "entry": 0x010,
       "argp": 0x014, "bdim": 0x018, "gdim": 0x01C, "fault_cause": 0x020, "fault_pc": 0x024,
       "fault_slot": 0x028, "fault_bid": 0x02C, "vga_ctrl": 0x030, "fb": 0x034,
       "frames": 0x038, "qaddr": 0x040, "qctrl": 0x044, "shown": 0x048}
COUNTERS = ["cycles", "issued", "lanes", "mem_wait", "dram_rd_bytes", "dram_wr_bytes",
            "blocks", "stall_mem", "stall_dep", "stall_wb", "idle", "replays",
            "l1_hit", "l1_miss", "txn", "bank_conf", "stall_bar", "fpu_busy"]


async def start(dut, period_ns: int = 20) -> None:
    """Start the clock and apply reset. Reset falls before the first clock edge, so the
    asynchronous reset acts at once (as the board reset synchronizer does)."""
    dut.rst_ni.value = 1
    await Timer(1, "ns")
    dut.rst_ni.value = 0
    await Timer(5, "ns")
    cocotb.start_soon(Clock(dut.clk_i, period_ns, "ns").start(start_high=False))
    await ClockCycles(dut.clk_i, 5)
    dut.rst_ni.value = 1


class Host:
    def __init__(self, dut):
        self.dut = dut
        self.clk = dut.clk_i
        dut.rx_valid_i.value = 0
        dut.rx_data_i.value = 0
        dut.tx_ready_i.value = 1

    async def send(self, data: bytes) -> None:
        dut = self.dut
        for b in data:
            dut.rx_data_i.value = b
            dut.rx_valid_i.value = 1
            while True:
                await FallingEdge(self.clk)
                if dut.rx_ready_o.value:
                    break
            await RisingEdge(self.clk)
        dut.rx_valid_i.value = 0

    async def recv(self, n: int, timeout: int = 1_000_000) -> bytes:
        out = bytearray()
        if n == 0:
            return b""
        for _ in range(timeout):
            await FallingEdge(self.clk)
            if self.dut.tx_valid_o.value:
                out.append(int(self.dut.tx_data_o.value))
                if len(out) == n:
                    await RisingEdge(self.clk)
                    return bytes(out)
        raise TimeoutError(f"host recv: got {len(out)} of {n} bytes")

    async def write(self, addr: int, words: list[int]) -> None:
        hdr = b"W" + addr.to_bytes(4, "little") + len(words).to_bytes(2, "little")
        await self.send(hdr + b"".join((w & 0xFFFFFFFF).to_bytes(4, "little") for w in words))
        ack = await self.recv(1)
        assert ack == b"\x06", f"bad write ack {ack!r}"

    async def read(self, addr: int, count: int) -> list[int]:
        await self.send(b"R" + addr.to_bytes(4, "little") + count.to_bytes(2, "little"))
        data = await self.recv(4 * count)
        return [int.from_bytes(data[i:i + 4], "little") for i in range(0, len(data), 4)]

    async def reg(self, name: str) -> int:
        return (await self.read(CTRL + REG[name], 1))[0]

    async def set_reg(self, name: str, value: int) -> None:
        await self.write(CTRL + REG[name], [value])

    async def counters(self) -> dict[str, int]:
        words = await self.read(CTRL + 0x100, 2 * len(COUNTERS))
        return {n: words[2 * i] | (words[2 * i + 1] << 32) for i, n in enumerate(COUNTERS)}
