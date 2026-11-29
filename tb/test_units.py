"""pytest entry points for the v0 unit tests."""
import sim


def test_alu():
    sim.run("mgpu_alu", "cocotb_alu")


def test_regfile():
    sim.run("mgpu_regfile", "cocotb_regfile")


def test_sdram():
    sim.run("sdram_tb", "cocotb_sdram")


def test_host():
    sim.run("sim_top", "cocotb_host")
