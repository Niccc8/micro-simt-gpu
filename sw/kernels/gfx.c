/* gfx.c - 3D demo kernels in one program (gfx.h): args->stage selects the stage, so the four
 * launches of a frame use one IMEM image. The stages are in gfx_vertex.c, gfx_setup.c,
 * gfx_bin.c and gfx_raster.c. The live view's pack kernel (gfx_pack.c, v6) has its own entry,
 * gfx_pack_start, after all of the demo code. */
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

void mgpu_kernel(const gfx_args_t *p)
{
    switch (p->stage) {
    case 0:  gfx_vertex_k(p); break;
    case 1:  gfx_setup_k(p); break;
    case 2:  gfx_bin_k(p); break;
    default: gfx_raster_k(p); break;
    }
}

/* Pack kernel: a separate entry, so the code above compiles and lies in IMEM as without it.
 * As a fifth case of the switch it changed the compiled stages, and the demo frame took 2.6 %
 * more cycles on the board (5.3 % with the pack kernel not inlined). */
#define MGPU_KERNEL void gfx_pack_main
#include "gfx_pack.c"
#undef MGPU_KERNEL

__attribute__((naked)) void gfx_pack_start(void)
{
    __asm__ volatile("csrr sp, 0xCC8\n\t"             /* as crt0.S: sp, a0 = argp */
                     "csrr a0, 0xCC4\n\t"
                     "call gfx_pack_main\n\t"
                     ".insn r 0x0b, 0, 0, x0, x0, x0");   /* exit */
}
