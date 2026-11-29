/* mgpu.h - MGPU kernel programming interface (docs/SPEC.md section 4).
 *
 * A kernel is a C function:  MGPU_KERNEL(const my_args_t *args) { ... }
 * Each thread starts at crt0, which calls mgpu_kernel with the argument pointer.
 * Intra-warp spin locks are not supported (docs/AUDIT.md R3). */
#ifndef MGPU_H
#define MGPU_H
#include <stdint.h>

/* The CSR values are constant for a thread, so the reads are not volatile:
 * the compiler can reuse a value it has already read. */
#define MGPU_CSR(num) ({ uint32_t v_; __asm__("csrr %0, " #num : "=r"(v_)); v_; })

static inline uint32_t tid(void)  { return MGPU_CSR(0xCC0); }
static inline uint32_t bid(void)  { return MGPU_CSR(0xCC1); }
static inline uint32_t bdim(void) { return MGPU_CSR(0xCC2); }
static inline uint32_t gdim(void) { return MGPU_CSR(0xCC3); }
static inline uint32_t lane(void) { return MGPU_CSR(0xCC5); }
static inline uint32_t warp(void) { return MGPU_CSR(0xCC6); }
static inline uint32_t core(void) { return MGPU_CSR(0xCC7); }

static inline void mgpu_exit(void)
{
    __asm__ volatile(".insn r 0x0b, 0, 0, x0, x0, x0");
    __builtin_unreachable();
}

static inline void barrier(void)
{
    __asm__ volatile(".insn r 0x0b, 1, 0, x0, x0, x0" ::: "memory");
}

#define __shared__ __attribute__((section(".shared")))
#define MGPU_KERNEL void mgpu_kernel

/* 32-bit multiply. Without RV32M (v0), libgcc's __mulsi3 branches on operand bits, which
 * diverges. This loop has a fixed trip count, so all lanes stay together. */
static inline uint32_t mgpu_mul(uint32_t a, uint32_t b)
{
#ifdef __riscv_mul
    return a * b;
#else
    uint32_t acc = 0;
    for (int k = 0; k < 32; k++) {
        acc += a & (0u - (b & 1u));
        a <<= 1;
        b >>= 1;
    }
    return acc;
#endif
}

/* Multiply by a value that is the same in all threads (a kernel argument). The loop stops
 * when the uniform operand runs out of bits, so it is faster than mgpu_mul. */
static inline uint32_t mgpu_mul_uniform(uint32_t uniform, uint32_t x)
{
#ifdef __riscv_mul
    return uniform * x;
#else
    uint32_t acc = 0;
    while (uniform) {
        acc += x & (0u - (uniform & 1u));
        x <<= 1;
        uniform >>= 1;
    }
    return acc;
#endif
}

/* Global thread index. bid and bdim are uniform, so the multiply does not diverge. */
static inline uint32_t gid(void) { return mgpu_mul_uniform(bid(), bdim()) + tid(); }
#endif
