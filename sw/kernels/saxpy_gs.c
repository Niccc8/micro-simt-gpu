/* saxpy_gs.c - Integer SAXPY with a grid-stride loop: y[i] = a * x[i] + y[i].
 * Each thread handles elements gid, gid + stride, ... so the argument loads and the block
 * start happen once per thread, not once per element. The v3 bandwidth kernel. */
#include "mgpu.h"

typedef struct {
    int32_t a;
    const int32_t *x;
    int32_t *y;
    uint32_t n;
} args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t n = p->n, a = (uint32_t)p->a;
    const int32_t *x = p->x;
    int32_t *y = p->y;
    uint32_t stride = mgpu_mul_uniform(gdim(), bdim());
    for (uint32_t i = gid(); i < n; i += stride)
        y[i] = (int32_t)mgpu_mul_uniform(a, (uint32_t)x[i]) + y[i];
}
