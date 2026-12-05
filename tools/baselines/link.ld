/* link.ld - PicoRV32 baseline: one 256 KB memory from address 0 (picorv32_tb.v). */
MEMORY { RAM (rwx) : ORIGIN = 0, LENGTH = 256K }
SECTIONS {
  .text : { *(.text.start) *(.text*) *(.rodata*) } > RAM
  .data : { *(.data*) *(.sdata*) } > RAM
  .bss  : { *(.bss*) *(.sbss*) *(COMMON) } > RAM
}
