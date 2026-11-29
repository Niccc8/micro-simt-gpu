# Source this file in WSL/Linux to put the MGPU tools on PATH.
# CI sets the same variables in .github/workflows/ci.yml.
export MGPU_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MGPU_TOOLS="${MGPU_TOOLS:-$HOME/tools}"
export PATH="$HOME/mgpu-venv/bin:$MGPU_TOOLS/xpack-riscv-none-elf-gcc-15.2.0-1/bin:$MGPU_TOOLS/oss-cad-suite/bin:$PATH"
# Keep Verilator build products off the Windows file system; it is much faster.
export MGPU_BUILD="${MGPU_BUILD:-$HOME/mgpu-build}"
mkdir -p "$MGPU_BUILD"
