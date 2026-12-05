#!/usr/bin/env bash
# summary.sh - Totals of the last run_testfloat.sh run.
awk '{n+=$4; e+=$5; r++} END {print r, "runs,", n, "vectors,", e, "errors"}' "${MGPU_BUILD:-$HOME/mgpu-build}/fp/testfloat.txt"
