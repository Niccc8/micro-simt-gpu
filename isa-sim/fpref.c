/* fpref.c - FP reference for the ISA simulator: SoftFloat 3e (RISC-V specialization).
 *
 * The ISA simulator loads this library with ctypes (isa-sim/fpref.py). One call computes one
 * operation with one rounding mode and returns the RISC-V fflags bits in *flags
 * (NV 16, DZ 8, OF 4, UF 2, NX 1: the same bits as softfloat_exceptionFlags).
 * Build: tools/build_fpref.sh. */
#include <stdbool.h>
#include <stdint.h>
#include "softfloat.h"

enum {
  OP_ADD, OP_SUB, OP_MUL, OP_DIV, OP_SQRT, OP_MADD, OP_MSUB, OP_NMSUB, OP_NMADD,
  OP_F2I, OP_F2UI, OP_I2F, OP_UI2F, OP_EQ, OP_LT, OP_LE
};

static float32_t f(uint32_t v) { float32_t x; x.v = v; return x; }

uint32_t mgpu_fp(int op, uint32_t a, uint32_t b, uint32_t c, int rm, uint32_t *flags)
{
  uint32_t r = 0;
  const uint32_t sign = 0x80000000u;
  softfloat_roundingMode = (uint_fast8_t)rm;
  softfloat_exceptionFlags = 0;
  switch (op) {
    case OP_ADD:   r = f32_add(f(a), f(b)).v; break;
    case OP_SUB:   r = f32_sub(f(a), f(b)).v; break;
    case OP_MUL:   r = f32_mul(f(a), f(b)).v; break;
    case OP_DIV:   r = f32_div(f(a), f(b)).v; break;
    case OP_SQRT:  r = f32_sqrt(f(a)).v; break;
    /* RISC-V: fmsub = a*b - c, fnmsub = -(a*b) + c, fnmadd = -(a*b) - c. */
    case OP_MADD:  r = f32_mulAdd(f(a), f(b), f(c)).v; break;
    case OP_MSUB:  r = f32_mulAdd(f(a), f(b), f(c ^ sign)).v; break;
    case OP_NMSUB: r = f32_mulAdd(f(a ^ sign), f(b), f(c)).v; break;
    case OP_NMADD: r = f32_mulAdd(f(a ^ sign), f(b), f(c ^ sign)).v; break;
    case OP_F2I:   r = (uint32_t)f32_to_i32(f(a), (uint_fast8_t)rm, true); break;
    case OP_F2UI:  r = f32_to_ui32(f(a), (uint_fast8_t)rm, true); break;
    case OP_I2F:   r = i32_to_f32((int32_t)a).v; break;
    case OP_UI2F:  r = ui32_to_f32(a).v; break;
    case OP_EQ:    r = f32_eq(f(a), f(b)); break;     /* quiet */
    case OP_LT:    r = f32_lt(f(a), f(b)); break;     /* signaling */
    case OP_LE:    r = f32_le(f(a), f(b)); break;     /* signaling */
    default:       break;
  }
  *flags = softfloat_exceptionFlags;
  return r;
}
