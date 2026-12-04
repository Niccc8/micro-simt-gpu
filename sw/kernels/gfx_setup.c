/* gfx_setup.c - 3D demo, stage 2: one thread per triangle (gfx.h).
 * The vertices are snapped to 1/16 pixel (integers X = round(16 sx)). Twice the signed area
 * a2 = (X1 - X0)(Y2 - Y0) - (Y1 - Y0)(X2 - X0); a2 <= 0 is a back face (or degenerate) and is
 * culled. Edge i (opposite vertex i, from vertex a to vertex b) at the sample point
 * P = (16x + 8, 16y + 8) of pixel (x, y) is (Xb - Xa)(Py - Ya) - (Yb - Ya)(Px - Xa); as a plane
 * in (x, y) it has integer coefficients. The weight of vertex i is edge i / a2, so depth and
 * intensity are planes too: they are computed in single precision and stored in fixed point.
 * The box is the pixel box of the vertices, clamped to the screen (x in units of 2 pixels,
 * which is exact for the 8-pixel warp blocks of the rasterizer); a box outside the screen
 * is culled. Magnitudes: |X| < 2^13 for vertices near the screen, so the edge values
 * stay below 2^28. */
#include "mgpu.h"
#include "gfx.h"

static inline int32_t snap(float c)
{
    float f = c * 16.0f;
    return (int32_t)(f + (f < 0.0f ? -0.5f : 0.5f));   /* round half away from zero */
}

static inline uint32_t pix_of(int32_t c, int32_t hi)
{
    c >>= 4;                                            /* 1/16 pixel to pixel (floor) */
    return (uint32_t)(c < 0 ? 0 : c > hi ? hi : c);
}

MGPU_KERNEL(const gfx_args_t *p)
{
    uint32_t t = gid();
    if (t >= p->nt)
        return;
    const uint32_t *ix = &p->idx[3 * t];
    const gfx_vout_t *v[3] = {&p->vout[ix[0]], &p->vout[ix[1]], &p->vout[ix[2]]};
    gfx_tri_t *r = &p->tri[t];
    int32_t X[3], Y[3];
    for (int i = 0; i < 3; i++) {
        X[i] = snap(v[i]->sx);
        Y[i] = snap(v[i]->sy);
    }
    int32_t minx = X[0] < X[1] ? X[0] : X[1], maxx = X[0] > X[1] ? X[0] : X[1];
    int32_t miny = Y[0] < Y[1] ? Y[0] : Y[1], maxy = Y[0] > Y[1] ? Y[0] : Y[1];
    minx = minx < X[2] ? minx : X[2];
    maxx = maxx > X[2] ? maxx : X[2];
    miny = miny < Y[2] ? miny : Y[2];
    maxy = maxy > Y[2] ? maxy : Y[2];
    int32_t a2 = (X[1] - X[0]) * (Y[2] - Y[0]) - (Y[1] - Y[0]) * (X[2] - X[0]);
    if (a2 <= 0 || maxx < 0 || maxy < 0 || minx >= 16 * GFX_W || miny >= 16 * GFX_H) {
        r->box = 0xFFFFFFFFu;
        return;
    }
    float inv = 1.0f / (float)a2;
    float za = 0, zb = 0, zc = 0, la = 0, lb = 0, lc = 0;
    for (int i = 0; i < 3; i++) {
        int a = i == 2 ? 0 : i + 1, b = i == 0 ? 2 : i == 1 ? 0 : 1;
        int32_t dx = X[b] - X[a], dy = Y[b] - Y[a];
        /* edge = dx (16y + 8 - Ya) - dy (16x + 8 - Xa) */
        int32_t A = -16 * dy, B = 16 * dx, C = dx * (8 - Y[a]) - dy * (8 - X[a]);
        r->e[3 * i] = A;
        r->e[3 * i + 1] = B;
        r->e[3 * i + 2] = C;
        float wz = v[i]->z * inv, wl = v[i]->li * inv;
        za += (float)A * wz; zb += (float)B * wz; zc += (float)C * wz;
        la += (float)A * wl; lb += (float)B * wl; lc += (float)C * wl;
    }
    r->z[0] = (int32_t)(za * 16777216.0f);
    r->z[1] = (int32_t)(zb * 16777216.0f);
    r->z[2] = (int32_t)(zc * 16777216.0f);
    r->l[0] = (int32_t)(la * 1048576.0f);
    r->l[1] = (int32_t)(lb * 1048576.0f);
    r->l[2] = (int32_t)(lc * 1048576.0f);
    r->box = (pix_of(minx, GFX_W - 1) >> 1) | (pix_of(maxx, GFX_W - 1) >> 1) << 8 |
             pix_of(miny, GFX_H - 1) << 16 | pix_of(maxy, GFX_H - 1) << 24;
}
