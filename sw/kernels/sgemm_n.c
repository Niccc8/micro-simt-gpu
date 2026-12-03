/* sgemm_n.c - Naive single-precision matrix multiply C = A * B, N x N, one thread per element
 * (v5). The k loop uses one fused multiply-add per step (fmadd.s), in k order. */
#include "mgpu.h"

typedef struct {
    const float *a;
    const float *b;
    float *c;
    uint32_t log2n;
} args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t log2n = p->log2n, n = 1u << log2n;
    uint32_t i = gid();
    uint32_t row = i >> log2n, col = i & (n - 1);
    const float *a = p->a + (row << log2n), *b = p->b + col;
    float acc = 0.0f;
    for (uint32_t k = 0; k < n; k++, b += n)
        acc = __builtin_fmaf(a[k], b[0], acc);
    p->c[i] = acc;
}
