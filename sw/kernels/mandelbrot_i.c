/* mandelbrot_i.c - Mandelbrot iteration counts in 20.12 fixed point (no FP until v5).
 * Each thread computes one pixel. The loop exit depends on the pixel: heavy divergence.
 * The image width is a power of two (log2w), so the row and column come from shifts. */
#include "mgpu.h"

typedef struct {
    int32_t x0, y0, dx, dy;   /* 20.12 fixed point */
    uint32_t log2w, npix, max_iter;
    uint8_t *out;
} args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t i = gid();
    if (i >= p->npix)
        return;
    int32_t cx = p->x0 + (int32_t)(i & ((1u << p->log2w) - 1)) * p->dx;
    int32_t cy = p->y0 + (int32_t)(i >> p->log2w) * p->dy;
    int32_t x = 0, y = 0;
    uint32_t it = 0;
    while (it < p->max_iter) {
        int32_t x2 = (x * x) >> 12, y2 = (y * y) >> 12;
        if (x2 + y2 > (4 << 12))
            break;
        y = ((x * y) >> 11) + cy;
        x = x2 - y2 + cx;
        it++;
    }
    p->out[i] = (uint8_t)it;
}
