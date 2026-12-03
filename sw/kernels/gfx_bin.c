/* gfx_bin.c - 3D demo, stage 3: one block of 64 threads (gfx.h).
 * Pass 1 (all warps): count the triangles of each 16 x 16 tile with amoadd.w on shared
 * counters (the sum does not depend on the order). Thread 0: exclusive prefix sum. Pass 2
 * (warp 0 only): append each triangle number to the list of each tile of its box with
 * amoadd.w on shared cursors. One warp makes the list order the lane order, so it does not
 * depend on timing: the rasterizer takes the triangles in list order, and the order decides
 * a depth tie. */
#include "mgpu.h"
#include "gfx.h"

static __shared__ uint32_t cnt[GFX_TILES];
static __shared__ uint32_t cur[GFX_TILES];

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
        for (uint32_t ty = (box >> 8) & 255; ty <= box >> 24; ty++)
            for (uint32_t tx = box & 255; tx <= ((box >> 16) & 255); tx++)
                __atomic_fetch_add(&cnt[ty * GFX_TX + tx], 1, __ATOMIC_RELAXED);
    }
    barrier();
    if (t == 0) {
        uint32_t off = 0;
        for (uint32_t i = 0; i < GFX_TILES; i++) {
            uint32_t c = cnt[i];
            if (off + c > GFX_LIST_MAX)        /* full list: drop the rest (never in the demo) */
                c = GFX_LIST_MAX - off;
            p->tile_cnt[i] = c;
            p->tile_off[i] = off;
            cur[i] = off;
            off += c;
        }
    }
    barrier();
    if (t < 8) {
        for (uint32_t i = t; i < nt; i += 8) {
            uint32_t box = p->tri[i].box;
            if (box == 0xFFFFFFFFu)
                continue;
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
