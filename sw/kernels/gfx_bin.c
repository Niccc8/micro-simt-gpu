/* gfx_bin.c - 3D demo, stage 3: one block of 64 threads (gfx.h).
 * Pass 1 (all warps): count the triangles of each 16 x 16 tile with amoadd.w on shared
 * counters (the sum does not depend on the order). Exclusive prefix sum on all threads (v6):
 * each thread sums 5 tiles, a scan of the 64 partial sums in shared memory, then each thread
 * writes the offsets of its tiles; a full list drops the rest, as a serial sum would. Pass 2
 * (warp 0 only): append each triangle number to the list of each tile of its box with
 * amoadd.w on shared cursors. One warp makes the list order the lane order, so it does not
 * depend on timing: the rasterizer takes the triangles in list order, and the order decides
 * a depth tie. */
#include "mgpu.h"
#include "gfx.h"

/* Tile box of a triangle from its pixel box (gfx.h): {ty1, tx1, ty0, tx0} in bytes. */
static inline uint32_t tile_box(uint32_t b)
{
    return ((b & 255) >> 3) | (((b >> 8) & 255) >> 3) << 16 | (((b >> 16) & 255) >> 4) << 8 |
           (b >> 28) << 24;
}

static __shared__ uint32_t cnt[GFX_TILES];
static __shared__ uint32_t cur[GFX_TILES];
static __shared__ uint32_t part[64];
#define PER ((GFX_TILES + 63) / 64)           /* tiles per thread in the prefix sum */

MGPU_KERNEL(const gfx_args_t *p)
{
    uint32_t t = tid(), nt = p->nt;
    for (uint32_t i = t; i < GFX_TILES; i += 64)
        cnt[i] = 0;
    barrier();
    for (uint32_t i = t; i < nt; i += 64) {
        uint32_t box = p->tri[i].box;
        if (box == 0xFFFFFFFFu)
            continue;
        box = tile_box(box);
        for (uint32_t ty = (box >> 8) & 255; ty <= box >> 24; ty++)
            for (uint32_t tx = box & 255; tx <= ((box >> 16) & 255); tx++)
                __atomic_fetch_add(&cnt[ty * GFX_TX + tx], 1, __ATOMIC_RELAXED);
    }
    barrier();
    uint32_t sum = 0;
    for (uint32_t i = t * PER; i < t * PER + PER && i < GFX_TILES; i++)
        sum += cnt[i];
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
        uint32_t c = cnt[i];
        if (off >= GFX_LIST_MAX)                /* full list: drop the rest (never in the demo) */
            c = 0;
        else if (off + c > GFX_LIST_MAX)
            c = GFX_LIST_MAX - off;
        p->tile_cnt[i] = c;
        p->tile_off[i] = off < GFX_LIST_MAX ? off : GFX_LIST_MAX;
        cur[i] = off < GFX_LIST_MAX ? off : GFX_LIST_MAX;
        off += cnt[i];
    }
    barrier();
    if (t < 8) {
        for (uint32_t i = t; i < nt; i += 8) {
            uint32_t box = p->tri[i].box;
            if (box == 0xFFFFFFFFu)
                continue;
            box = tile_box(box);
            for (uint32_t ty = (box >> 8) & 255; ty <= box >> 24; ty++)
                for (uint32_t tx = box & 255; tx <= ((box >> 16) & 255); tx++) {
                    uint32_t tile = ty * GFX_TX + tx;
                    uint32_t slot = __atomic_fetch_add(&cur[tile], 1, __ATOMIC_RELAXED);
                    if (slot < p->tile_off[tile] + p->tile_cnt[tile])
                        p->list[slot] = i;
                }
        }
    }
}
