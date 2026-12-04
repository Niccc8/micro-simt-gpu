/* gfx_bin.c - 3D demo, stage 3: one block of 64 threads (gfx.h).
 * Warp k takes the triangles of range k (nt / 8 rounded up) and has its own counter for each
 * 16 x 16 tile: cnt[tile * 8 + k].
 * Pass 1: count the tiles of each triangle box with amoadd.w on the warp's counters.
 * Scan: exclusive prefix sum of cnt in that order (tile, then warp) on all threads: each
 * thread sums the counters of PER tiles, a scan of the 64 partial sums, then each thread
 * writes the list offsets of its tiles and the warps' cursors. A full list drops the rest, as
 * a serial sum would.
 * Pass 2: append each triangle to the lists of its tiles with amoadd.w on the warp's cursors.
 * Bits 16-23 of an entry mark the 8 x 4 warp blocks of the tile (bit c + 2 r: column c, row
 * r) that the triangle box overlaps (gfx_raster).
 * Each warp writes only its own part of each list, so the lists do not depend on how the warps
 * interleave (v6; v5 used warp 0 alone): the rasterizer takes the triangles in list order, and
 * the order decides a depth tie. */
#include "mgpu.h"
#include "gfx.h"

#define CNTS (GFX_TILES * 8)                  /* counters: tile x warp */
#define PER  ((GFX_TILES + 63) / 64)          /* tiles per thread in the scan */

static __shared__ uint32_t cnt[CNTS];
static __shared__ uint32_t part[64];

/* Warp blocks of tile (tx, ty) that pixel box b overlaps: bit c + 2 r (gfx_raster). */
static inline uint32_t block_mask(uint32_t b, uint32_t tx, uint32_t ty)
{
    int32_t ox = (int32_t)tx * 16, oy = (int32_t)ty * 16;   /* tile origin */
    int32_t x0 = (int32_t)(b & 255) * 2 - ox, x1 = (int32_t)((b >> 8) & 255) * 2 + 1 - ox;
    int32_t y0 = (int32_t)((b >> 16) & 255) - oy, y1 = (int32_t)(b >> 24) - oy;
    int32_t c0 = x0 < 0 ? 0 : x0 >> 3, c1 = x1 > 15 ? 1 : x1 >> 3;
    int32_t r0 = y0 < 0 ? 0 : y0 >> 2, r1 = y1 > 15 ? 3 : y1 >> 2;
    uint32_t cm = (2u << c1) - (1u << c0);                  /* columns c0 .. c1 */
    uint32_t rm = (2u << r1) - (1u << r0);                  /* rows r0 .. r1 */
    uint32_t sp = (rm & 1) | (rm & 2) << 1 | (rm & 4) << 2 | (rm & 8) << 3;   /* bit 2 r */
    return sp * cm;                                         /* bits c + 2 r */
}

MGPU_KERNEL(const gfx_args_t *p)
{
    uint32_t t = tid(), k = t >> 3, nt = p->nt;
    uint32_t per = (nt + 7) / 8, i0 = k * per, i1 = i0 + per < nt ? i0 + per : nt;
    for (uint32_t i = t; i < CNTS; i += 64)
        cnt[i] = 0;
    barrier();
    for (uint32_t i = i0 + (t & 7); i < i1; i += 8) {
        uint32_t b = p->tri[i].box;
        if (b == 0xFFFFFFFFu)
            continue;
        for (uint32_t ty = (b >> 16 & 255) >> 4; ty <= b >> 28; ty++)
            for (uint32_t tx = (b & 255) >> 3; tx <= (b >> 8 & 255) >> 3; tx++)
                __atomic_fetch_add(&cnt[(ty * GFX_TX + tx) * 8 + k], 1, __ATOMIC_RELAXED);
    }
    barrier();
    uint32_t sum = 0;
    for (uint32_t i = t * PER; i < t * PER + PER && i < GFX_TILES; i++)
        for (uint32_t j = 0; j < 8; j++)
            sum += cnt[i * 8 + j];
    part[t] = sum;
    barrier();
    for (uint32_t d = 1; d < 64; d <<= 1) {     /* inclusive scan, no divergent branch */
        uint32_t v = part[(t - d) & -(uint32_t)(t >= d)] & -(uint32_t)(t >= d);
        barrier();
        part[t] += v;
        barrier();
    }
    uint32_t off = part[t] - sum;
    for (uint32_t i = t * PER; i < t * PER + PER && i < GFX_TILES; i++) {
        uint32_t first = off < GFX_LIST_MAX ? off : GFX_LIST_MAX;
        for (uint32_t j = 0; j < 8; j++) {
            uint32_t c = cnt[i * 8 + j];
            cnt[i * 8 + j] = off < GFX_LIST_MAX ? off : GFX_LIST_MAX;   /* now the cursor */
            off += c;
        }
        p->tile_off[i] = first;
        p->tile_cnt[i] = (off < GFX_LIST_MAX ? off : GFX_LIST_MAX) - first;
    }
    barrier();
    for (uint32_t i = i0 + (t & 7); i < i1; i += 8) {
        uint32_t b = p->tri[i].box;
        if (b == 0xFFFFFFFFu)
            continue;
        for (uint32_t ty = (b >> 16 & 255) >> 4; ty <= b >> 28; ty++)
            for (uint32_t tx = (b & 255) >> 3; tx <= (b >> 8 & 255) >> 3; tx++) {
                uint32_t tile = ty * GFX_TX + tx;
                uint32_t slot = __atomic_fetch_add(&cnt[tile * 8 + k], 1, __ATOMIC_RELAXED);
                if (slot < GFX_LIST_MAX)
                    p->list[slot] = i | block_mask(b, tx, ty) << 16;
            }
    }
}
