/* saxpy_i.c - Integer SAXPY: y[i] = a * x[i] + y[i]. Stresses DRAM bandwidth. */
#include "mgpu.h"

typedef struct {
    int32_t a;
    const int32_t *x;
    int32_t *y;
    uint32_t n;
} args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t i = gid();
    if (i < p->n)
        p->y[i] = (int32_t)mgpu_mul_uniform((uint32_t)p->a, (uint32_t)p->x[i]) + p->y[i];
}
