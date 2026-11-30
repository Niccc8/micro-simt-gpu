"""LSU unit test: random warp loads, stores and fences against a Python memory model.

Top level: mgpu_lsu with a small L1 (16 lines) and small shared banks (32 words), so line
aliasing, evictions and bank conflicts are frequent. A Python responder grants requests at
random and answers them in order after a random delay. It applies writes when it answers,
as the SDRAM controller does.
Checks per operation: load data of every active lane, the bank-conflict count of shared
accesses. At the end: the SDRAM image equals the model.
"""
import random

import cocotb
from cocotb.triggers import FallingEdge, ReadOnly

from host import start

NL = 8
SH_BYTES = 8 * 4 * 32                 # 8 banks x 32 words x 4 bytes
REGIONS = [0x0000, 0x0100, 0x10000]   # 0x0000 and 0x10000 alias in a 16-line L1


class Responder:
    """Grants requests at random; answers in order after 1 to 12 cycles."""

    def __init__(self, dut, mem: bytearray):
        self.dut, self.mem, self.queue, self.now = dut, mem, [], 0
        self.grants = 0

    async def run(self):
        d = self.dut
        while True:
            await FallingEdge(d.clk_i)
            self.now += 1
            d.mem_gnt_i.value = 0
            d.mem_rvalid_i.value = 0
            if self.queue and self.queue[0][0] <= self.now:
                _, we, line, wdata, wmask = self.queue.pop(0)
                base = line * 16
                if we:
                    for b in range(16):
                        if wmask >> b & 1:
                            self.mem[base + b] = (wdata >> (8 * b)) & 0xFF
                    d.mem_rdata_i.value = 0
                else:
                    d.mem_rdata_i.value = int.from_bytes(self.mem[base:base + 16], "little")
                d.mem_rvalid_i.value = 1
            if int(d.mem_req_o.value) and random.random() < 0.7:
                d.mem_gnt_i.value = 1
                self.grants += 1
                ready = max([self.now + random.randint(1, 12)] + [q[0] + 1 for q in self.queue])
                self.queue.append((ready, int(d.mem_we_o.value), int(d.mem_line_o.value),
                                   int(d.mem_wdata_o.value), int(d.mem_wmask_o.value)))


def lane_addr(size: int, shared: bool, pattern: str, base: int) -> int:
    align = 1 << size
    if shared:
        if pattern == "word":
            return (base % SH_BYTES) & ~(align - 1)
        return random.randrange(0, SH_BYTES, align)
    if pattern == "line":
        return (base & ~15) + random.randrange(0, 16, align)
    return random.choice(REGIONS) + random.randrange(0, 0x100, align)


def conflicts(op: str, lanes: list[tuple[int, int]]) -> int:
    """Extra shared passes: loads broadcast one word per bank, stores take one lane each."""
    if not lanes:
        return 0
    per_bank: dict[int, set | list] = {}
    for lane, a in lanes:
        bank = (a >> 2) & 7
        if op == "load":
            per_bank.setdefault(bank, set()).add(a >> 2)
        else:
            per_bank.setdefault(bank, []).append(lane)
    return max(len(v) for v in per_bank.values()) - 1


@cocotb.test()
async def lsu_random(dut, n_ops: int = 3000):
    for s in ("lat_i", "go_i", "load_i", "store_i", "inval_i", "mem_gnt_i", "mem_rvalid_i"):
        getattr(dut, s).value = 0
    await start(dut, 10)
    sdram = bytearray(0x20000)        # what the responder holds (the "chip")
    model = bytearray(0x20000)        # architectural SDRAM: stores apply at once
    shared = bytearray(SH_BYTES)
    resp = Responder(dut, sdram)
    cocotb.start_soon(resp.run())
    conf_seen = 0

    async def count_conf():
        nonlocal conf_seen
        while True:
            await FallingEdge(dut.clk_i)
            conf_seen += int(dut.ev_conf_o.value)
    cocotb.start_soon(count_conf())

    conf_exp = 0
    for i in range(n_ops):
        kind = random.choices(["load", "store", "fence"], [10, 8, 1])[0]
        size = random.choice([0, 1, 2, 2])
        uns = random.random() < 0.5
        act = random.getrandbits(NL) or 1
        mix = random.choice(["global", "shared", "mixed"])
        pattern = random.choice(["line", "word", "random"])
        base = random.randrange(0, 0x200)
        addrs, shm, data = [], [], []
        for lane in range(NL):
            sh = mix == "shared" or (mix == "mixed" and random.random() < 0.5)
            addrs.append(lane_addr(size, sh, pattern, base))
            shm.append(sh)
            data.append(random.getrandbits(32))

        await FallingEdge(dut.clk_i)
        dut.lat_i.value = 1
        dut.go_i.value = 1
        dut.load_i.value = int(kind == "load")
        dut.store_i.value = int(kind == "store")
        dut.size_i.value = size
        dut.uns_i.value = int(uns)
        dut.act_i.value = act
        dut.addr_i.value = sum(a << (26 * l) for l, a in enumerate(addrs))
        dut.shm_i.value = sum(int(s) << l for l, s in enumerate(shm))
        dut.sdata_i.value = sum(d << (32 * l) for l, d in enumerate(data))
        dut.inval_i.value = 0
        await FallingEdge(dut.clk_i)
        dut.lat_i.value = 0
        dut.go_i.value = 0

        # Reference: lanes in order (the highest lane wins a byte that two lanes store).
        expect = {}
        nb = 1 << size
        for lane in range(NL):
            if not act >> lane & 1 or kind == "fence":
                continue
            mem, a = (shared, addrs[lane]) if shm[lane] else (model, addrs[lane])
            if kind == "store":
                mem[a:a + nb] = (data[lane] & ((1 << 8 * nb) - 1)).to_bytes(nb, "little")
            else:
                raw = int.from_bytes(mem[a:a + nb], "little")
                if not uns and raw >> (8 * nb - 1):
                    raw -= 1 << (8 * nb)
                expect[lane] = raw & 0xFFFF_FFFF
        if kind != "fence":
            conf_exp += conflicts(kind, [(l, addrs[l]) for l in range(NL)
                                         if act >> l & 1 and shm[l]])

        # done_o and rdata_o follow the responder inputs in the same cycle: sample them after
        # all signals settle.
        cycles = 0
        await ReadOnly()
        while not int(dut.done_o.value):
            await FallingEdge(dut.clk_i)
            await ReadOnly()
            cycles += 1
            assert cycles < 400, f"op {i} ({kind}) did not finish"
        if kind == "fence":
            assert int(dut.drained_o.value), "fence ended with writes in flight"
        rdata = int(dut.rdata_o.value) if kind == "load" else 0
        # done_o is high in this cycle; rdata_o already holds every lane.
        for lane, exp in expect.items():
            got = (rdata >> (32 * lane)) & 0xFFFF_FFFF
            assert got == exp, (f"op {i}: lane {lane} {'shared' if shm[lane] else 'sdram'} "
                                f"addr {addrs[lane]:#x} size {size}: got {got:#x} exp {exp:#x}")
        await FallingEdge(dut.clk_i)   # leave the read-only phase
        if random.random() < 0.02:
            dut.inval_i.value = 1
            await FallingEdge(dut.clk_i)
            dut.inval_i.value = 0

    for _ in range(100):
        await FallingEdge(dut.clk_i)
        if int(dut.drained_o.value):
            break
    assert int(dut.drained_o.value), "writes still in flight at the end"
    for _ in range(3):
        await FallingEdge(dut.clk_i)
    assert sdram == model, "SDRAM image differs from the model"
    assert conf_seen == conf_exp, f"bank conflicts: counted {conf_seen}, expected {conf_exp}"
    dut._log.info(f"{n_ops} operations, {resp.grants} SDRAM requests, {conf_seen} conflicts")
