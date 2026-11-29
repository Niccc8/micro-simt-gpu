"""Host interface test: register, SDRAM and zero-count accesses through the byte protocol."""
import random

import cocotb

from host import Host, start


@cocotb.test()
async def host_protocol(dut):
    host = Host(dut)
    dut.dump_i.value = 0
    await start(dut)
    assert await host.reg("id") == 0x4D475055
    for name in ("argp", "bdim", "gdim", "entry"):
        v = random.getrandbits(32)
        await host.set_reg(name, v)
        assert await host.reg(name) == v, name
    # SDRAM words: write a block, read it back, also partial overwrite inside one line.
    base = 0x8000_0000 + 16 * random.randrange(1 << 16)
    words = [random.getrandbits(32) for _ in range(37)]
    await host.write(base, words)
    assert await host.read(base, len(words)) == words
    await host.write(base + 8, [0x12345678])
    words[2] = 0x12345678
    assert await host.read(base, 8) == words[:8]
    # Zero-count write is acknowledged; zero-count read returns nothing.
    await host.write(base, [])
    assert await host.read(base, 0) == []
    # Unmapped region reads zero.
    assert await host.read(0x4000_0000, 2) == [0, 0]
    assert int(dut.sdram_errors_o.value) == 0
