#!/usr/bin/env bash
# build_fpref.sh - Build the ISA simulator's FP reference library (libmgpufp.so): SoftFloat 3e
# with the RISC-V specialization, compiled position-independent, and isa-sim/fpref.c.
#
# Env: SOFTFLOAT  SoftFloat 3e source tree (default ~/tools/berkeley-softfloat-3)
#      MGPU_BUILD build directory (default ~/mgpu-build); output: $MGPU_BUILD/fpref/libmgpufp.so
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SOFTFLOAT=${SOFTFLOAT:-$HOME/tools/berkeley-softfloat-3}
OUT=${MGPU_BUILD:-$HOME/mgpu-build}/fpref
mkdir -p "$OUT/obj"
cp "$SOFTFLOAT/build/Linux-x86_64-GCC/Makefile" "$SOFTFLOAT/build/Linux-x86_64-GCC/platform.h" "$OUT/obj/"
make -s -C "$OUT/obj" SOURCE_DIR="$SOFTFLOAT/source" SPECIALIZE_TYPE=RISCV \
  COMPILE_C='gcc -c -fPIC -Werror-implicit-function-declaration -DSOFTFLOAT_FAST_INT64 $(SOFTFLOAT_OPTS) $(C_INCLUDES) -O2 -o $@' \
  softfloat.a
gcc -shared -fPIC -O2 -I"$OUT/obj" -I"$SOFTFLOAT/source/include" -o "$OUT/libmgpufp.so" \
  "$ROOT/isa-sim/fpref.c" -Wl,--whole-archive "$OUT/obj/softfloat.a" -Wl,--no-whole-archive
echo "$OUT/libmgpufp.so"
