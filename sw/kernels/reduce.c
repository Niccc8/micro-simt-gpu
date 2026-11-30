/* reduce.c - Sum of n integers. Each block adds its 64-element slice with a tree in shared
 * memory (one barrier per level) and writes one partial sum; the host adds the partial sums.
 * Sequential addressing (s[t] += s[t + half]) has no bank conflicts. */
#include "mgpu.h"

typedef struct {
    const int32_t *in;
    int32_t *partial;
} args_t;

static __shared__ int32_t s[64];

MGPU_KERNEL(const args_t *p)
{
    uint32_t t = tid();
    s[t] = p->in[gid()];
    barrier();
    for (uint32_t half = 32; half > 0; half >>= 1) {
        if (t < half)
            s[t] += s[t + half];
        barrier();
    }
    if (t == 0)
        p->partial[bid()] = s[0];
}
