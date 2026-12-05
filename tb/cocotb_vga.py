"""VGA scan-out tests on sim_top.

vga_frame (v5): a framebuffer pattern in the SDRAM model (loaded by +sdram_load) must appear on
the VGA pins, every source pixel as 2 x 2 display pixels. The host enables the scan-out and
sets the framebuffer address. The test then waits for a vertical sync, counts the 28 (v6)
back-porch lines (hs rising edges), and samples the 640 x 480 visible pixels in the middle of
each pixel (CPP clock cycles per pixel: 3 at the 75 MHz of sim_top, v6). It also checks
that the frame counter counts frames.
queue_show (v6): SHOW commands of the launch queue change the scan-out address.
"""
import os

import cocotb
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

from host import CTRL, Host, start
from mgpulib import queue_commands

W, H = 320, 240
CPP = 3                     # clock cycles per pixel (sim_top ClkKhz 75000 / 25 MHz)
FB = 0x8010_0000


def pattern(x: int, y: int) -> int:
    """Framebuffer pixel {R, G, B} of the test (also written by test_units.vga_hex)."""
    return (x * 7 + y * 13 + (x ^ y) * 256) & 0xFFF


@cocotb.test()
async def vga_frame(dut):
    host = Host(dut)
    dut.dump_i.value = 0
    await start(dut)
    await host.write(CTRL + 0x034, [FB])
    await host.write(CTRL + 0x030, [1])
    f0 = (await host.read(CTRL + 0x038, 1))[0]

    async def wait_level(sig, level, limit):
        for n in range(limit):
            await FallingEdge(dut.clk_i)
            if int(sig.value) == level:
                return n
        raise TimeoutError(f"{sig._name} did not become {level}")

    # One full frame passes first, so the line buffer has rows from the new address.
    await wait_level(dut.vga_vs_o, 0, 2_000_000)
    await wait_level(dut.vga_vs_o, 1, 10_000)
    await wait_level(dut.vga_vs_o, 0, 2_000_000)
    await wait_level(dut.vga_vs_o, 1, 10_000)
    # 28 back-porch lines (v6, D-60): their hs pulses end before line 0.
    for _ in range(28):
        await wait_level(dut.vga_hs_o, 0, 4000)
        await wait_level(dut.vga_hs_o, 1, 400)
    bad = 0
    first = None
    for y in range(480):
        # hs rose at the end of the sync; this falling edge is in the first cycle of that
        # pixel. 48 back-porch pixels follow; pixel x then starts at cycle CPP (48 + x).
        for _ in range(CPP * 48 - 1):
            await FallingEdge(dut.clk_i)
        for x in range(640):
            await FallingEdge(dut.clk_i)          # first cycle of the pixel
            await FallingEdge(dut.clk_i)          # sample in the second cycle
            got = (int(dut.vga_r_o.value) << 8) | (int(dut.vga_g_o.value) << 4) | \
                int(dut.vga_b_o.value)
            exp = pattern(x // 2, y // 2)
            for _ in range(CPP - 2):
                await FallingEdge(dut.clk_i)      # rest of the pixel
            if got != exp:
                bad += 1
                if first is None:
                    first = (x, y, got, exp)
        if y < 479:
            await wait_level(dut.vga_hs_o, 0, 4000)
            await wait_level(dut.vga_hs_o, 1, 400)
    assert bad == 0, f"{bad} pixels differ; first (x, y, got, expected) = {first}"
    # Host requests start after a rising edge (host.py); the loop above ends at a falling edge.
    await RisingEdge(dut.clk_i)
    frames = (await host.read(CTRL + 0x038, 1))[0] - f0
    assert frames >= 2, f"frame counter advanced by {frames}"
    assert int(dut.sdram_errors_o.value) == 0
    dut._log.info(f"VGA frame matches; frame counter +{frames}; seed {os.environ.get('MGPU_SEED')}")


@cocotb.test()
async def queue_show(dut):
    """v6 launch queue: SHOW sets the scan-out address at the next vertical sync, a second SHOW
    waits until the first is on the screen, SHOWN counts them, and END stops the queue."""
    host = Host(dut)
    dut.dump_i.value = 0
    await start(dut)
    fb_a, fb_b, q = FB, FB + 0x2_0000, 0x8001_8000
    await host.write(q, queue_commands([("show", fb_a), ("show", fb_b), ("end",)]))
    await host.set_reg("vga_ctrl", 1)
    await host.set_reg("qaddr", q)
    await host.set_reg("qctrl", 1)
    n = 0
    while int(dut.status_o.value) & 0b1000:   # END: SHOW fb_b was accepted, fb_a is shown
        await ClockCycles(dut.clk_i, 1000)
        n += 1
        assert n < 4000, "the queue did not reach END in two frames"
    assert await host.reg("fb") == fb_a
    assert await host.reg("qaddr") == q + 48
    await FallingEdge(dut.vga_vs_o)           # start of the next vertical sync (frame pulse)
    await ClockCycles(dut.clk_i, 8)
    assert await host.reg("fb") == fb_b
    assert await host.reg("shown") == 2
