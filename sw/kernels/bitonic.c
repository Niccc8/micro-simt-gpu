/* bitonic.c - One compare-exchange stage (k, j) of a bitonic sort; the host launches all
 * stages in order (block barriers arrive in v3). Half the threads do nothing, and the swap
 * depends on the data: both branches diverge. */
#include "mgpu.h"

typedef struct {
    int32_t *keys;
    uint32_t j, k;
} args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t i = gid();
    uint32_t l = i ^ p->j;
    if (l > i) {
        int32_t a = p->keys[i], b = p->keys[l];
        int up = (i & p->k) == 0;
        if ((a > b) == up) {
            p->keys[i] = b;
            p->keys[l] = a;
        }
    }
}
