/* matmul_g.c - matmul_i with a bounds check, for block sizes that do not divide N * N (the
 * IPC-against-warps sweep). Integer matrix multiply C = A * B, N x N, one thread per element.
 * N is a power of two (log2n), so row and column come from shifts: v0 has no divider. */
#include "mgpu.h"

typedef struct {
    const int32_t *a;
    const int32_t *b;
    int32_t *c;
    uint32_t log2n;
} args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t n = 1u << p->log2n;
    uint32_t i = gid();
    if (i >= n * n)
        return;
    uint32_t row = i >> p->log2n, col = i & (n - 1);
    int32_t acc = 0;
    for (uint32_t k = 0; k < n; k++)
        acc += (int32_t)mgpu_mul((uint32_t)p->a[row * n + k], (uint32_t)p->b[k * n + col]);
    p->c[i] = acc;
}
