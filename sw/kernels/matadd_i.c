/* matadd_i.c - tiny-gpu's matadd, scaled up: C[i] = A[i] + B[i]. */
#include "mgpu.h"

typedef struct {
    const int32_t *a;
    const int32_t *b;
    int32_t *c;
    uint32_t n;
} args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t i = gid();
    if (i < p->n)
        p->c[i] = p->a[i] + p->b[i];
}
