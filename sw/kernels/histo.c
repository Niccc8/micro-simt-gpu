/* histo.c - 256-bin histogram of bytes with shared-memory atomics (v5).
 * Each block counts its part of the input (grid-stride over words, 4 bytes per word) into a
 * histogram in shared memory with amoadd.w, then writes its 256 counts to its row of the
 * output. The host adds the rows. Lanes that hit the same bin, or the same bank, go in
 * separate passes (bank_conf counter). */
#include "mgpu.h"

typedef struct {
    const uint32_t *in;
    uint32_t *out;
    uint32_t nwords;
} args_t;

static __shared__ uint32_t hist[256];

MGPU_KERNEL(const args_t *p)
{
    uint32_t t = tid(), nt = bdim(), b = bid(), nb = gdim();
    for (uint32_t i = t; i < 256; i += nt)
        hist[i] = 0;
    barrier();
    for (uint32_t i = b * nt + t; i < p->nwords; i += nb * nt) {
        uint32_t w = p->in[i];
        __atomic_fetch_add(&hist[w & 255], 1, __ATOMIC_RELAXED);
        __atomic_fetch_add(&hist[(w >> 8) & 255], 1, __ATOMIC_RELAXED);
        __atomic_fetch_add(&hist[(w >> 16) & 255], 1, __ATOMIC_RELAXED);
        __atomic_fetch_add(&hist[w >> 24], 1, __ATOMIC_RELAXED);
    }
    barrier();
    for (uint32_t i = t; i < 256; i += nt)
        p->out[b * 256 + i] = hist[i];
}
