/* fpmix.c - Coverage kernel for the FP instructions that SGEMM does not use (v5): fsqrt, fdiv,
 * fmin/fmax, fsgnj (fabs), compares, converts, and a read of fflags. One thread per element.
 * The NumPy check compares out with a tolerance; the trace comparison with the ISA simulator
 * (SoftFloat) checks every result and the flags bit for bit. */
#include "mgpu.h"

typedef struct {
    const float *x;
    float *out;
    uint32_t *flags;
} args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t i = gid();
    float x = p->x[i];
    float s = __builtin_sqrtf(__builtin_fabsf(x));
    float q = x / (s + 1.5f);
    float m = __builtin_fminf(__builtin_fmaxf(q, -0.25f), 2.0f);
    int32_t k = (int32_t)(x * 3.0f);
    float r = m + (float)k * 0.5f;
    if (x > 0.5f)
        r += 1.0f;
    p->out[i] = r;
    uint32_t fl;
    __asm__ volatile("csrr %0, fflags" : "=r"(fl));
    p->flags[i] = fl;
}
