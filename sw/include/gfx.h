/* gfx.h - Data layout of the v5 3D demo (docs/v5.md section 4).
 *
 * Pipeline, one launch each:
 *   gfx_vertex  one thread per vertex: rotate, translate, project to the 320 x 240 screen,
 *               Lambert intensity of the vertex normal.
 *   gfx_setup   one thread per triangle: snap the vertices to 1/16 pixel, back-face and
 *               screen cull, integer edge functions, fixed-point planes of depth (2^24) and
 *               intensity (2^20), tile box.
 *   gfx_bin     one block: triangles per 16 x 16 tile with shared-memory atomics, prefix sum,
 *               lists of triangle numbers per tile.
 *   gfx_raster  one block per tile, 4 pixels per thread, integer arithmetic only: edge test,
 *               depth test, intensity; writes the tile to the framebuffer.
 * All raster planes are integers at pixel (x, y): value = a * x + b * y + c, evaluated at the
 * pixel center. A pixel is inside a triangle when its three edge values are >= 0. Integer
 * edges on snapped vertices are exact, so two triangles with a common edge leave no gap. */
#ifndef MGPU_GFX_H
#define MGPU_GFX_H
#include <stdint.h>

#define GFX_W        320
#define GFX_H        240
#define GFX_TILE     16
#define GFX_TX       (GFX_W / GFX_TILE)      /* 20 tiles across */
#define GFX_TY       (GFX_H / GFX_TILE)      /* 15 tiles down */
#define GFX_TILES    (GFX_TX * GFX_TY)       /* 300 */
#define GFX_LIST_MAX 8192                    /* entries of all tile lists */

typedef struct {            /* object-space vertex */
    float x, y, z, nx, ny, nz;
} gfx_vin_t;

typedef struct {            /* screen-space vertex */
    float sx, sy, z, li;    /* pixel coordinates, depth (larger = nearer: 1/w), intensity */
} gfx_vout_t;

typedef struct {            /* triangle record for the rasterizer: 64 bytes */
    int32_t e[9];           /* edge i at pixel (x, y) = e[3i] x + e[3i+1] y + e[3i+2] */
    int32_t z[3];           /* depth plane, 2^24 = 1.0 (larger = nearer) */
    int32_t l[3];           /* intensity plane, 2^20 = 1.0 */
    uint32_t box;           /* tile box {ty1, tx1, ty0, tx0} (bytes); 0xFFFFFFFF: culled */
} gfx_tri_t;

typedef struct {            /* arguments of all four kernels */
    uint32_t stage;         /* 0 vertex, 1 setup, 2 bin, 3 raster (gfx.c) */
    const gfx_vin_t *vin;
    gfx_vout_t *vout;
    const uint32_t *idx;    /* 3 vertex numbers per triangle */
    gfx_tri_t *tri;
    uint32_t *tile_cnt;     /* triangles per tile */
    uint32_t *tile_off;     /* first list entry per tile */
    uint32_t *list;         /* triangle numbers, tile after tile */
    uint16_t *fb;           /* framebuffer: {4'b0, R, G, B} */
    uint32_t nv, nt;
    float m[9];             /* rotation, row major */
    float tz;               /* distance of the object center from the eye */
    float focal;            /* projection scale in pixels */
    float light[3];         /* unit vector to the light */
    uint32_t palette[16];   /* intensity level -> pixel color */
    uint32_t bg;            /* background color */
} gfx_args_t;
#endif
