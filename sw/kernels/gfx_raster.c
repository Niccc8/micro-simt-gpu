/* gfx_raster.c - 3D demo, stage 4: one block per 16 x 16 tile (gfx.h).
 * v6: warp w covers the 8 x 4 block at column 8 (w & 1), row 4 (w >> 1) of the tile; thread
 * (lane) l has column x = block column + l and rows y0 .. y0 + 3. A warp skips a triangle
 * whose pixel box misses its block (the test is the same in all lanes: no divergence).
 * Integer arithmetic only (fixed-point planes from gfx_setup): each plane is evaluated at
 * row y0 and stepped by b per row. A pixel is inside when the three edge values are >= 0; it
 * takes the triangle when the depth is larger (nearer) than its best so far, so the first
 * triangle in list order wins a tie. Depth and intensity stay in registers; the block is
 * written once at the end through the palette. */
#include "mgpu.h"
#include "gfx.h"

static inline uint32_t shade(const gfx_args_t *p, int32_t l)
{
    if (l < 0)
        return p->bg;
    int32_t q = l >> 16;                 /* 2^20 = 1.0, so q = 16 l */
    return p->palette[q > 15 ? 15 : q];
}

MGPU_KERNEL(const gfx_args_t *p)
{
    uint32_t t = tid(), b = bid(), w = t >> 3;
    uint32_t bx = (b % GFX_TX) * GFX_TILE + 8 * (w & 1);      /* block column (warp) */
    uint32_t by = (b / GFX_TX) * GFX_TILE + 4 * (w >> 1);     /* block row (warp) */
    uint32_t hx = bx >> 1;                                    /* in units of the box */
    int32_t x = (int32_t)(bx + (t & 7)), y = (int32_t)by;
    int32_t z0 = 0, z1 = 0, z2 = 0, z3 = 0;
    int32_t l0 = -1, l1 = -1, l2 = -1, l3 = -1;
    const uint32_t *e = &p->list[p->tile_off[b]], *end = e + p->tile_cnt[b];
    for (; e != end; e++) {
        const gfx_tri_t *r = &p->tri[*e];
        uint32_t box = r->box;
        if ((box & 255) > hx + 3 || ((box >> 8) & 255) < hx ||
            ((box >> 16) & 255) > by + 3 || (box >> 24) < by)
            continue;
        int32_t w0 = r->e[0] * x + r->e[1] * y + r->e[2];
        int32_t w1 = r->e[3] * x + r->e[4] * y + r->e[5];
        int32_t w2 = r->e[6] * x + r->e[7] * y + r->e[8];
        int32_t zz = r->z[0] * x + r->z[1] * y + r->z[2];
        int32_t ll = r->l[0] * x + r->l[1] * y + r->l[2];
        int32_t s0 = r->e[1], s1 = r->e[4], s2 = r->e[7], sz = r->z[1], sl = r->l[1];
        /* Branch free: a branch whose body the compiler moves after the loop end lets the
         * other lanes run ahead (MinSP-PC issues the lowest PC first). */
#define PIXEL(zb, lb)                                                    \
        {                                                                \
            int32_t m = -(int32_t)(((w0 | w1 | w2) >= 0) & (zz > zb));  \
            zb += (zz - zb) & m;                                         \
            lb += (ll - lb) & m;                                         \
        }                                                                \
        w0 += s0; w1 += s1; w2 += s2; zz += sz; ll += sl
        PIXEL(z0, l0);
        PIXEL(z1, l1);
        PIXEL(z2, l2);
        PIXEL(z3, l3);
#undef PIXEL
    }
    uint16_t *fb = &p->fb[y * GFX_W + x];
    fb[0] = (uint16_t)shade(p, l0);
    fb[GFX_W] = (uint16_t)shade(p, l1);
    fb[2 * GFX_W] = (uint16_t)shade(p, l2);
    fb[3 * GFX_W] = (uint16_t)shade(p, l3);
}
