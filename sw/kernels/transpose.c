/* transpose.c - out = in^T for an N x N matrix (N a multiple of 8), through 8 x 8 tiles in
 * shared memory. The tile row pitch is an argument: pitch 8 puts a tile column in one bank
 * (8 passes per read), pitch 9 spreads it over 8 banks (padding, no conflicts). */
#include "mgpu.h"

typedef struct {
    const int32_t *in;
    int32_t *out;
    uint32_t log2n;
    uint32_t pitch;
} args_t;

static __shared__ int32_t tile[8 * 9];

MGPU_KERNEL(const args_t *p)
{
    uint32_t log2n = p->log2n, log2t = log2n - 3, pitch = p->pitch;   /* 2^log2t tiles per row */
    uint32_t t = tid(), tx = t & 7, ty = t >> 3, blk = bid();
    uint32_t r0 = (blk >> log2t) * 8, c0 = (blk & ((1u << log2t) - 1)) * 8;
    tile[ty * pitch + tx] = p->in[((r0 + ty) << log2n) + c0 + tx];
    barrier();
    p->out[((c0 + ty) << log2n) + r0 + tx] = tile[tx * pitch + ty];
}
