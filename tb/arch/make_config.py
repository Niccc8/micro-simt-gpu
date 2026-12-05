"""Generate the riscv-arch-test (ACT 4) DUT configuration for one MGPU version.

The configuration starts from the PicoRV32 example in riscv-arch-test (an unprivileged,
CSR-less RV32 core) and changes what differs for MGPU:
  - extensions: I (v0), I + M (v1 onwards);
  - memory: code in IMEM at 0 (a 2 MB IMEM test build), data in GLOBAL at 0x8000_0000;
  - halt: each thread writes 1 (pass) or 2 (fail) to RESULT + 4 * gid, then runs exit.
    The runner launches one block of 8 threads (gid = bid * 8 + tid; v5: 8 blocks one after
    another): the lanes of a warp run in lockstep, so the threads never race on the test's data.
Usage: python3 make_config.py <riscv-arch-test dir> <output dir> <version>
"""
import json
import re
import shutil
import sys
from pathlib import Path

act, out, version = Path(sys.argv[1]), Path(sys.argv[2]), int(sys.argv[3])
src = act / "config/cores/picorv32/picorv32-rv32imc"
name = f"mgpu-v{version}"
out.mkdir(parents=True, exist_ok=True)
IMEM_TEST = 0x200000         # 2 MB IMEM for compliance builds (8 KB on the board)
GLOBAL, GLOBAL_SIZE = 0x8000_0000, 0x03F0_0000
RESULT = 0x83E0_0000

# UDB: extensions and identity.
udb = (src / "picorv32-rv32imc.yaml").read_text()
udb = udb.replace("name: picorv32-rv32imc", f"name: {name}")
udb = udb.replace("description: PicoRV32 (picorv32_axi) as RV32IMC - unprivileged only, no CSRs",
                  f"description: MGPU v{version} SIMT core, one thread's view - unprivileged only")
ext = ['  - { name: I, version: "= 2.1" }']
if version >= 1:
    ext += ['  - { name: M, version: "= 2.0" }', '  - { name: Zmmul, version: "= 1.0.0" }']
ext += ['  - { name: Sm, version: "= 1.11.0" }']
udb = re.sub(r"implemented_extensions:\n(?:  .*\n|\n)*?(?=\nparams:)",
             "implemented_extensions:\n" + "\n".join(ext) + "\n", udb)
udb = udb.replace("NON_STANDARD_EXTENSION_IMPLEMENTED: false",
                  "NON_STANDARD_EXTENSION_IMPLEMENTED: true")
# UDB rejects parameters of extensions that are not implemented (no C; no M in v0).
udb = udb.replace("  MUTABLE_MISA_C: false\n", "")
if version < 1:
    udb = udb.replace("  MUTABLE_MISA_M: false\n", "")
(out / f"{name}.yaml").write_text(udb)

# Sail: one region for IMEM, one for GLOBAL.
text = (src / "sail.json").read_text()
cfg = json.loads(re.sub(r"^\s*//.*$", "", text, flags=re.M))
regions = cfg["memory"]["regions"]
main = regions[0]
imem = json.loads(json.dumps(main))
imem["base"]["value"], imem["size"]["value"] = "0x0", hex(IMEM_TEST)
glob = json.loads(json.dumps(main))
glob["base"]["value"], glob["size"]["value"] = hex(GLOBAL), hex(GLOBAL_SIZE)
cfg["memory"]["regions"] = sorted([imem, glob] + regions[1:],
                                  key=lambda r: int(r["base"]["value"], 16))  # Sail needs order
(out / "sail.json").write_text(json.dumps(cfg, indent=1))

(out / "link.ld").write_text(f"""/* MGPU ACT linker script: code in IMEM, data and stack in GLOBAL. */
STACK_SIZE = 0x20000;
NUM_HARTS = 1;
OUTPUT_ARCH( "riscv" )
ENTRY(rvtest_entry_point)
MEMORY
{{
  imem (rx) : ORIGIN = 0x0, LENGTH = {IMEM_TEST:#x}
  ram (rw)  : ORIGIN = {GLOBAL:#x}, LENGTH = {GLOBAL_SIZE:#x}
}}
PROVIDE(__stack_size = STACK_SIZE);
PROVIDE(__num_harts = NUM_HARTS);
SECTIONS
{{
  .text.init 0x0 : {{ *(.text.init) }} > imem
  .text.rvtest . : {{ *(.text.rvtest) *(.text.rvtest.*) }} > imem
  .text.rvmodel . : {{ *(.text.rvmodel) *(.text.rvmodel.*) *(.text) *(.text.*) }} > imem
  .rodata : {{ *(.rodata) *(.rodata.*) *(.srodata) *(.srodata.*) }} > ram
  .data   : {{ *(.data) *(.data.*) *(.sdata) *(.sdata.*) }} > ram
  . = ALIGN(16);
  .bss : {{
    __bss_start = .;
    *(.sbss) *(.sbss.*) *(.bss) *(.bss.*) *(COMMON)
    . = ALIGN(16);
    __bss_end = .;
  }} > ram
  . = ALIGN(16);
  __stack_bottom = .;
  . += __stack_size * __num_harts;
  __stack_top = .;
  _end = .;
}}
""")

macros = (src / "rvmodel_macros.h").read_text()
BS = "\\"   # one backslash: macro line continuation


def halt(code: int) -> str:
    lines = ["  .insn i 0x73, 2, t0, x0, -832 ; /* csrr t0, tid (0xCC0) */",
             "  .insn i 0x73, 2, t1, x0, -831 ; /* csrr t1, bid (0xCC1) */",
             "  slli t1, t1, 3 ;",
             "  add  t0, t0, t1 ;",
             "  slli t0, t0, 2 ;",
             f"  li   t1, {RESULT:#x} ;",
             "  add  t1, t1, t0 ;",
             f"  li   t2, {code} ;",
             "  sw   t2, 0(t1) ;",
             "  .insn r 0x0b, 0, 0, x0, x0, x0 ; /* exit */"]
    return f" {BS}\n".join(lines) + "\n"


# Function replacements: a string replacement would treat the backslashes as escapes.
macros = re.sub(r"#define RVMODEL_HALT_PASS.*?\n\n",
                lambda m: f"#define RVMODEL_HALT_PASS {BS}\n" + halt(1) + "\n", macros, flags=re.S)
macros = re.sub(r"#define RVMODEL_HALT_FAIL.*?\n\n",
                lambda m: f"#define RVMODEL_HALT_FAIL {BS}\n" + halt(2) + "\n", macros, flags=re.S)
macros = re.sub(r"#define RVMODEL_IO_WRITE_STR\(_R1, _R2, _R3, _STR_PTR\).*?3:\n",
                "#define RVMODEL_IO_WRITE_STR(_R1, _R2, _R3, _STR_PTR)\n", macros, flags=re.S)
(out / "rvmodel_macros.h").write_text(macros)

(out / "test_config.yaml").write_text(f"""name: {name}
compiler_exe: riscv-none-elf-gcc
objdump_exe: riscv-none-elf-objdump
ref_model_exe: sail_riscv_sim
udb_config: {name}.yaml
linker_script: link.ld
dut_include_dir: .
include_priv_tests: False
""")
print(f"wrote {out}")
