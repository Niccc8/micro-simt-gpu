/* link.ld - MGPU kernel memory layout (docs/SPEC.md section 4.4).
 * .text goes to IMEM. Data goes to the kernel data window at the start of GLOBAL.
 * The host loader zero-fills the part of a segment beyond its file size (.bss). */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
  IMEM   (rx) : ORIGIN = 0x00000000, LENGTH = 8K
  SHARED (rw) : ORIGIN = 0x10000000, LENGTH = 16K
  KDATA  (rw) : ORIGIN = 0x80000000, LENGTH = 64K
}

SECTIONS
{
  .text : { KEEP(*(.text.start)) *(.text .text.*) } > IMEM
  .rodata : { *(.rodata .rodata.* .srodata .srodata.*) } > KDATA
  .data : { *(.data .data.* .sdata .sdata.*) } > KDATA
  .bss : { *(.bss .bss.* .sbss .sbss.* COMMON) } > KDATA
  .shared (NOLOAD) : { *(.shared .shared.*) } > SHARED
  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) *(.riscv.attributes) }
}
