/* alu_loop.c - ALU-bound kernel for cycles-per-instruction and IPC: no memory in the loop.
 * The trip count is uniform, so the warp does not diverge. */
#include "mgpu.h"

typedef struct {
    uint32_t iters;
    uint32_t *out;
} args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t x = gid(), y = 0x9E3779B9u, z = tid() ^ 0x5bd1e995u;
    for (uint32_t k = p->iters; k != 0; k--) {
        x = (x << 3) ^ (x >> 5) ^ y;
        y = y + (z | 0x11u);
        z = (z ^ x) - (y >> 7);
    }
    p->out[gid()] = x ^ y ^ z;
}
