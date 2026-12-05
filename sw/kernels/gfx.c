/* gfx.c - 3D demo kernels in one program (gfx.h): args->stage selects the stage, so the four
 * launches of a frame use one IMEM image. The stages are in gfx_vertex.c, gfx_setup.c,
 * gfx_bin.c and gfx_raster.c; stage 4 (gfx_pack.c, v6) packs the frame for the live view. */
#include "mgpu.h"
#include "gfx.h"

#undef MGPU_KERNEL
#define MGPU_KERNEL static void gfx_vertex_k
#include "gfx_vertex.c"
#undef MGPU_KERNEL
#define MGPU_KERNEL static void gfx_setup_k
#include "gfx_setup.c"
#undef MGPU_KERNEL
#define MGPU_KERNEL static void gfx_bin_k
#include "gfx_bin.c"
#undef MGPU_KERNEL
#define MGPU_KERNEL static void gfx_raster_k
#include "gfx_raster.c"
#undef MGPU_KERNEL
#define MGPU_KERNEL static void gfx_pack_k
#include "gfx_pack.c"
#undef MGPU_KERNEL

void mgpu_kernel(const gfx_args_t *p)
{
    switch (p->stage) {
    case 0:  gfx_vertex_k(p); break;
    case 1:  gfx_setup_k(p); break;
    case 2:  gfx_bin_k(p); break;
    case 3:  gfx_raster_k(p); break;
    default: gfx_pack_k(p); break;
    }
}
