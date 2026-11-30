/* matmul_t.c - Tiled integer matrix multiply C = A * B, N x N (N a multiple of 32).
 * A block of 64 threads computes a 16 x 32 tile of C. Each thread computes 8 outputs: rows
 * ty and ty + 8, columns tx + 8j for j = 0..3 (tx = tid % 8, ty = tid / 8). The k loop goes in
 * steps of 16 through a 16 x 16 tile of A and a 16 x 32 tile of B in shared memory.
 * Shared-memory access per warp (one ty, tx = 0..7): As[ty][k] is one word (broadcast) and
 * Bs[k][tx + 8j] is 8 consecutive words (8 banks), so there are no bank conflicts.
 * A k step is 6 loads, 8 multiplies and 8 adds: 0.75 loads per multiply-add. */
#include "mgpu.h"

#define TK 16   /* k step, and the rows of the C tile */
#define TN 32   /* columns of the C tile */

typedef struct {
    const int32_t *a;
    const int32_t *b;
    int32_t *c;
    uint32_t log2n;
} args_t;

static __shared__ int32_t As[TK][TK];
static __shared__ int32_t Bs[TK][TN];

MGPU_KERNEL(const args_t *p)
{
    uint32_t log2n = p->log2n, n = 1u << log2n, log2cols = log2n - 5;
    const int32_t *a = p->a, *b = p->b;
    uint32_t t = tid(), tx = t & 7, ty = t >> 3;
    uint32_t blk = bid();
    uint32_t row0 = (blk >> log2cols) * TK, col0 = (blk & ((1u << log2cols) - 1)) * TN;
    int32_t c0 = 0, c1 = 0, c2 = 0, c3 = 0, c4 = 0, c5 = 0, c6 = 0, c7 = 0;

    for (uint32_t k0 = 0; k0 < n; k0 += TK) {
        /* A tile: 256 elements, 4 per thread. B tile: 512 elements, 8 per thread.
         * A warp loads 8 consecutive words (two 16-byte lines). */
        for (uint32_t q = 0; q < 4; q++) {
            uint32_t idx = t + 64 * q, r = idx >> 4, c = idx & 15;
            As[r][c] = a[((row0 + r) << log2n) + k0 + c];
        }
        for (uint32_t q = 0; q < 8; q++) {
            uint32_t idx = t + 64 * q, r = idx >> 5, c = idx & 31;
            Bs[r][c] = b[((k0 + r) << log2n) + col0 + c];
        }
        barrier();
        /* Walk pointers through the tiles: the loads have constant offsets. */
        const int32_t *pa = &As[ty][0], *pb = &Bs[0][tx];
        for (const int32_t *end = pa + TK; pa != end; pa++, pb += TN) {
            int32_t a0 = pa[0], a1 = pa[8 * TK];
            int32_t b0 = pb[0], b1 = pb[8], b2 = pb[16], b3 = pb[24];
            c0 += a0 * b0;
            c1 += a0 * b1;
            c2 += a0 * b2;
            c3 += a0 * b3;
            c4 += a1 * b0;
            c5 += a1 * b1;
            c6 += a1 * b2;
            c7 += a1 * b3;
        }
        barrier();
    }
    int32_t *c = p->c + ((row0 + ty) << log2n) + col0 + tx;
    int32_t *d = c + (8u << log2n);
    c[0] = c0;
    c[8] = c1;
    c[16] = c2;
    c[24] = c3;
    d[0] = c4;
    d[8] = c5;
    d[16] = c6;
    d[24] = c7;
}
