/* sgemm_t.c - Tiled single-precision matrix multiply C = A * B, N x N (N a multiple of 32), v5.
 * A block of 64 threads computes a 32 x 32 tile of C. Each thread computes 16 outputs: rows
 * 4 ty .. 4 ty + 3 and columns tx + 8j, j = 0..3 (tx = tid % 8, ty = tid / 8). The k loop goes
 * in steps of 16 through a 32 x 16 tile of A and a 16 x 32 tile of B in shared memory.
 * Shared-memory access per warp (one ty, tx = 0..7): As[4 ty + i][k] is one word (broadcast)
 * and Bs[k][tx + 8j] is 8 consecutive words (8 banks): no bank conflicts.
 * A k step is 8 shared loads and 16 fused multiply-adds (fmadd.s), in k order for every output.
 *
 * Register use: the 16 accumulators leave GCC few free registers, and a stack spill is a
 * write-through store and a reload that misses the L1. So only k0 and the accumulators stay
 * live across the inner loop: each tile step reads its pointers again from the CSRs (volatile
 * csrr) and the argument block (L1 hits), and a compiler barrier keeps each tile-copy load
 * next to its store. (Measured alternatives, docs/v5.md: an unrolled k loop, an unrolled
 * copy, copies in groups of 4, and a software-pipelined copy into double buffers all spill
 * or run slower.) */
#include "mgpu.h"

#define TM 32   /* rows of the C tile */
#define TN 32   /* columns of the C tile */
#define TK 16   /* k step */

typedef struct {
    const float *a;
    const float *b;
    float *c;
    uint32_t log2n;
} args_t;

/* Both tiles are 512 words, so thread t copies word t + 64q of each (q = 0..7):
 * As[r][c] with r = t / 16 + 4q, c = t % 16; Bs[r][c] with r = t / 32 + 2q, c = t % 32. */
static __shared__ float As[TM * TK];
static __shared__ float Bs[TK * TN];

/* CSR read that GCC executes where it stands (mgpu.h's reads may be reused). */
#define CSRV(num) ({ uint32_t v_; __asm__ volatile("csrr %0, " #num : "=r"(v_)); v_; })
#define COMPILER_BARRIER() __asm__ volatile("" ::: "memory")

#define FMA4(ai, cr0, cr1, cr2, cr3)          \
    cr0 = __builtin_fmaf(ai, b0, cr0);        \
    cr1 = __builtin_fmaf(ai, b1, cr1);        \
    cr2 = __builtin_fmaf(ai, b2, cr2);        \
    cr3 = __builtin_fmaf(ai, b3, cr3)

/* Tile origin of this block: row0 and col0 of C. */
#define TILE_ORIGIN(log2n, row0, col0)                                       \
    uint32_t blk_ = CSRV(0xCC1), lc_ = (log2n) - 5;                          \
    uint32_t row0 = (blk_ >> lc_) * TM, col0 = (blk_ & ((1u << lc_) - 1)) * TN

MGPU_KERNEL(const args_t *p0)
{
    (void)p0;
    float c00 = 0, c01 = 0, c02 = 0, c03 = 0, c10 = 0, c11 = 0, c12 = 0, c13 = 0;
    float c20 = 0, c21 = 0, c22 = 0, c23 = 0, c30 = 0, c31 = 0, c32 = 0, c33 = 0;
    uint32_t k0 = 0, log2n;

    do {
        const args_t *p = (const args_t *)CSRV(0xCC4);
        uint32_t t = CSRV(0xCC0);
        log2n = p->log2n;
        TILE_ORIGIN(log2n, row0, col0);
        const float *ga = p->a + ((row0 + (t >> 4)) << log2n) + (t & 15) + k0;
        const float *gb = p->b + ((k0 + (t >> 5)) << log2n) + col0 + (t & 31);
        float *sa = &As[t], *sb = &Bs[t];
        uint32_t sta = 4u << log2n, stb = 2u << log2n;
#pragma GCC unroll 8
        for (uint32_t q = 0; q < 8; q++) {
            sa[64 * q] = *ga;
            ga += sta;
            COMPILER_BARRIER();
        }
#pragma GCC unroll 8
        for (uint32_t q = 0; q < 8; q++) {
            sb[64 * q] = *gb;
            gb += stb;
            COMPILER_BARRIER();
        }
        barrier();
        t = CSRV(0xCC0);
        const float *pa = &As[(t >> 3) * 4 * TK], *pb = &Bs[t & 7];
#pragma GCC unroll 1
        for (const float *end = pa + TK; pa != end; pa++, pb += TN) {
            float a0 = pa[0], a1 = pa[TK], a2 = pa[2 * TK], a3 = pa[3 * TK];
            float b0 = pb[0], b1 = pb[8], b2 = pb[16], b3 = pb[24];
            FMA4(a0, c00, c01, c02, c03);
            FMA4(a1, c10, c11, c12, c13);
            FMA4(a2, c20, c21, c22, c23);
            FMA4(a3, c30, c31, c32, c33);
        }
        barrier();
        k0 += TK;
        log2n = ((const args_t *)CSRV(0xCC4))->log2n;
    } while (k0 != (1u << log2n));

    const args_t *p = (const args_t *)CSRV(0xCC4);
    uint32_t t = CSRV(0xCC0), n = 1u << log2n;
    TILE_ORIGIN(log2n, row0, col0);
    float *c = p->c + ((row0 + 4 * (t >> 3)) << log2n) + col0 + (t & 7);
    c[0] = c00; c[8] = c01; c[16] = c02; c[24] = c03;
    c += n;
    c[0] = c10; c[8] = c11; c[16] = c12; c[24] = c13;
    c += n;
    c[0] = c20; c[8] = c21; c[16] = c22; c[24] = c23;
    c += n;
    c[0] = c30; c[8] = c31; c[16] = c32; c[24] = c33;
}
