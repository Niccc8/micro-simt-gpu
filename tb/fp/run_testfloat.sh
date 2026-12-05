#!/usr/bin/env bash
# run_testfloat.sh - Check the FP units against TestFloat 3e (SoftFloat 3e, RISC-V
# specialization) for every operation and rounding mode.
#
# Usage: tb/fp/run_testfloat.sh [unit...]     units: fma divsq fpsimple (default: all)
# Env:   TESTFLOAT  testfloat_gen binary (default: ~/tools/berkeley-testfloat-3/build/
#                   Linux-x86_64-GCC/testfloat_gen)
#        MGPU_BUILD build directory (default: ~/mgpu-build)
#        JOBS       parallel runs (default: nproc)
#        VFLAGS     extra Verilator options
# Output: one line per run "unit op rm vectors errors" on stdout, also written to
#         $MGPU_BUILD/fp/testfloat.txt, then the totals. Exit code 1 if any run has errors.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TESTFLOAT=${TESTFLOAT:-$HOME/tools/berkeley-testfloat-3/build/Linux-x86_64-GCC/testfloat_gen}
BUILD=${MGPU_BUILD:-$HOME/mgpu-build}/fp
JOBS=${JOBS:-$(nproc)}
UNITS=${*:-fma divsq fpsimple}
mkdir -p "$BUILD"

RMOPT=(-rnear_even -rminMag -rmin -rmax -rnear_maxMag)

build() {   # build <top>
  local top=$1
  verilator --cc --exe --build -O3 -Wno-fatal -I"$ROOT/rtl/core" -I"$ROOT/rtl/common" \
    --top-module "$top" ${VFLAGS:-} -Mdir "$BUILD/obj_$top" "$ROOT/rtl/core/$top.v" \
    "$ROOT/tb/fp/${top#mgpu_}_tb.cpp" -o "$BUILD/${top#mgpu_}_tb" >"$BUILD/build_$top.log" 2>&1 \
    || { cat "$BUILD/build_$top.log"; exit 1; }
}

# Each job line: unit tb op rm testfloat-arguments...
JOBFILE="$BUILD/jobs.txt"
: > "$JOBFILE"
for unit in $UNITS; do
  case $unit in
    fma)
      build mgpu_fma
      for rm in 0 1 2 3 4; do
        R=${RMOPT[$rm]}
        echo "fma add $rm $R -level 2 f32_add" >> "$JOBFILE"
        echo "fma sub $rm $R -level 2 f32_sub" >> "$JOBFILE"
        echo "fma mul $rm $R -level 2 f32_mul" >> "$JOBFILE"
        echo "fma mulAdd $rm $R f32_mulAdd" >> "$JOBFILE"
        echo "fma msub $rm $R f32_mulAdd" >> "$JOBFILE"
        echo "fma nmsub $rm $R f32_mulAdd" >> "$JOBFILE"
        echo "fma nmadd $rm $R f32_mulAdd" >> "$JOBFILE"
        echo "fma i2f $rm $R -level 2 -n 2000000 i32_to_f32" >> "$JOBFILE"
        echo "fma ui2f $rm $R -level 2 -n 2000000 ui32_to_f32" >> "$JOBFILE"
        echo "fma f2i $rm $R -exact -level 2 -n 2000000 f32_to_i32" >> "$JOBFILE"
        echo "fma f2ui $rm $R -exact -level 2 -n 2000000 f32_to_ui32" >> "$JOBFILE"
      done ;;
    divsq)
      build mgpu_divsq
      for rm in 0 1 2 3 4; do
        R=${RMOPT[$rm]}
        echo "divsq div $rm $R -level 2 f32_div" >> "$JOBFILE"
        echo "divsq sqrt $rm $R -level 2 -n 2000000 f32_sqrt" >> "$JOBFILE"
      done
      echo "divsq idiv 0 -" >> "$JOBFILE" ;;
    fpsimple)
      build mgpu_fpsimple
      echo "fpsimple eq 0 -level 2 f32_eq" >> "$JOBFILE"
      echo "fpsimple lt 0 -level 2 f32_lt" >> "$JOBFILE"
      echo "fpsimple le 0 -level 2 f32_le" >> "$JOBFILE"
      echo "fpsimple minmax 0 -level 2 f32_eq" >> "$JOBFILE" ;;
    *) echo "unknown unit $unit"; exit 2 ;;
  esac
done

run_one() {
  local unit=$1 op=$2 rm=$3; shift 3
  if [ "$1" = "-" ]; then
    "$BUILD/${unit}_tb" "$op" "$rm" < /dev/null | sed "s/^/$unit /"
  else
    "$TESTFLOAT" "$@" | "$BUILD/${unit}_tb" "$op" "$rm" | sed "s/^/$unit /"
  fi
}
export -f run_one
export TESTFLOAT BUILD
xargs -P "$JOBS" -L 1 bash -c 'run_one "$@" 2>>"$BUILD/errors.txt"' _ < "$JOBFILE" \
  | sort | tee "$BUILD/testfloat.txt"
awk '{ n += $4; e += $5; r++ } END { print r, "runs,", n, "vectors,", e, "errors"; exit e != 0 }' "$BUILD/testfloat.txt"
