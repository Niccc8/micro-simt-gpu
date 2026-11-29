/* crt0.S - Thread start code (docs/DECISIONS.md D-18).
 * Sets sp from the sp0 CSR and a0 from the argp CSR. Clears the callee-saved registers,
 * so a kernel prologue that saves them stores a defined value. Calls mgpu_kernel, then exits. */
    .section .text.start, "ax"
    .globl _start
_start:
    csrr  sp, 0xCC8
    csrr  a0, 0xCC4
    mv    s0, zero
    mv    s1, zero
    mv    s2, zero
    mv    s3, zero
    mv    s4, zero
    mv    s5, zero
    mv    s6, zero
    mv    s7, zero
    mv    s8, zero
    mv    s9, zero
    mv    s10, zero
    mv    s11, zero
    call  mgpu_kernel
    .insn r 0x0b, 0, 0, x0, x0, x0      /* exit */
