/* start.S - PicoRV32 baseline start: stack at the top of the 256 KB memory, then main. */
    .section .text.start
    .globl _start
_start:
    li sp, 0x40000
    call main
1:  j 1b
