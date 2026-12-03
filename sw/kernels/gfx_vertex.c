/* gfx_vertex.c - 3D demo, stage 1: one thread per vertex (gfx.h). Rotate by m, move by tz
 * along z, project (one fdiv.s), and compute the Lambert intensity 0.15 + 0.85 max(0, n.l). */
#include "mgpu.h"
#include "gfx.h"

MGPU_KERNEL(const gfx_args_t *p)
{
    uint32_t i = gid();
    if (i >= p->nv)
        return;
    const gfx_vin_t *v = &p->vin[i];
    const float *m = p->m;
    float x = m[0] * v->x + m[1] * v->y + m[2] * v->z;
    float y = m[3] * v->x + m[4] * v->y + m[5] * v->z;
    float z = m[6] * v->x + m[7] * v->y + m[8] * v->z + p->tz;
    float nx = m[0] * v->nx + m[1] * v->ny + m[2] * v->nz;
    float ny = m[3] * v->nx + m[4] * v->ny + m[5] * v->nz;
    float nz = m[6] * v->nx + m[7] * v->ny + m[8] * v->nz;
    float w = 1.0f / z;
    float d = nx * p->light[0] + ny * p->light[1] + nz * p->light[2];
    gfx_vout_t *o = &p->vout[i];
    o->sx = 0.5f * GFX_W + p->focal * x * w;
    o->sy = 0.5f * GFX_H - p->focal * y * w;
    o->z = w;
    o->li = 0.15f + 0.85f * __builtin_fmaxf(d, 0.0f);
}
