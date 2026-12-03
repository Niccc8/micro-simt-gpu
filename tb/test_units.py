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


def test_mul():
    if sim.VERSION < 1:
        import pytest
        pytest.skip("RV32M starts in v1")
    sim.run("mgpu_mul", "cocotb_muldiv")


def test_div():
    if sim.VERSION < 1:
        import pytest
        pytest.skip("RV32M starts in v1")
    sim.run("mgpu_divsq", "cocotb_muldiv")


def test_lsu():
    if sim.VERSION < 3:
        import pytest
        pytest.skip("the LSU starts in v3")
    sim.run("mgpu_lsu", "cocotb_lsu", parameters={"L1Lines": 16, "ShWords": 32, "Slots": 4})


def test_vga():
    """v5 scan-out: a framebuffer pattern on the VGA pins (cocotb_vga.py)."""
    if sim.VERSION < 5:
        import pytest
        pytest.skip("the scan-out starts in v5")
    import cocotb_vga
    hexf = sim.BUILD / "vga" / "fb.hex"
    hexf.parent.mkdir(parents=True, exist_ok=True)
    with open(hexf, "w") as f:
        f.write(f"@{(cocotb_vga.FB - 0x8000_0000) // 2:x}\n")
        for y in range(cocotb_vga.H):
            for x in range(cocotb_vga.W):
                f.write(f"{cocotb_vga.pattern(x, y):04x}\n")
    sim.run("sim_top", "cocotb_vga", plusargs=[f"+sdram_load={hexf}"])
