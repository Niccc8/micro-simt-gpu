/* shstride.c - Shared-memory bank-conflict test. Thread t writes sm[t * stride], then reads
 * it reps times. With 8 banks of 4 bytes, the 8 lanes of a warp touch gcd(stride, 8) words
 * in one bank, so each access takes gcd(stride, 8) passes. */
#include "mgpu.h"

typedef struct {
    uint32_t stride;
    uint32_t reps;
    uint32_t *out;
} args_t;

static __shared__ volatile uint32_t sm[4096];

MGPU_KERNEL(const args_t *p)
{
    uint32_t t = tid(), s = p->stride, reps = p->reps;
    uint32_t idx = (t * s) & 4095;
    sm[idx] = t;
    uint32_t acc = 0;
    for (uint32_t r = 0; r < reps; r++)
        acc += sm[idx];
    p->out[gid()] = acc;
}
