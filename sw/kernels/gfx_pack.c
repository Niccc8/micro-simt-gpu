/* gfx_pack.c - 3D demo, live view (v6; entry gfx_pack_start in gfx.c): the framebuffer as
 * 4-bit pixels, 8 per word, for the host link (a quarter of the bytes; with pack_half every
 * second pixel and row, a sixteenth). A pixel is 0 for the background, else its palette level
 * k: palette[k] has the red component k (mgpulib.GFX_PALETTE). One block per output row, one
 * thread per word: bdim = 40 >> pack_half, gdim = 240 >> pack_half. */
#include "mgpu.h"
#include "gfx.h"

MGPU_KERNEL(const gfx_args_t *p)
{
    uint32_t h = p->pack_half, bg = p->bg;
    const uint16_t *src = &p->fb[(bid() << h) * GFX_W + ((tid() * 8) << h)];
    uint32_t out = 0;
    for (uint32_t k = 0; k < 8; k++) {
        uint32_t c = src[k << h];
        out |= (((c >> 8) & 15) & -(uint32_t)(c != bg)) << (4 * k);   /* no branch */
    }
    p->pack[bid() * bdim() + tid()] = out;
}
