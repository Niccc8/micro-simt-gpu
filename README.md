# MGPU — a micro SIMT GPU for the DE10-Lite

MGPU is a small GPU for a MAX 10 FPGA. Its threads run standard RISC-V code.
Kernels are C functions. A stock RISC-V GCC compiles them.
The design grows in seven versions (v0 to v6). Each version adds one architectural feature and measures what the feature gives.

- Specification: [docs/SPEC.md](docs/SPEC.md) (changes against the original: [docs/SPEC_ORIGINAL.md](docs/SPEC_ORIGINAL.md))
- Audit of the original specification: [docs/AUDIT.md](docs/AUDIT.md)
- Design decisions with sources: [docs/DECISIONS.md](docs/DECISIONS.md)
- Hardware description: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- Version plans and results: [docs/v0.md](docs/v0.md), [docs/v1.md](docs/v1.md), [docs/v2.md](docs/v2.md), [docs/v3.md](docs/v3.md)
- Measured numbers across versions: [RESULTS.md](RESULTS.md)

## Status

| Version | Feature | State |
|---|---|---|
| v0 | Multi-cycle core, 8 warps × 8 threads, RV32I, uncached SDRAM | tagged `v0` (docs/v0.md) |
| v1 | 7-stage pipeline, round-robin warps, RV32M | tagged `v1` (docs/v1.md) |
| v2 | Divergence: MinSP-PC and IPDOM stack | tagged `v2` (docs/v2.md) |
| v3 | Coalescer, L1, shared memory, barrier, interleaved stacks | tagged `v3` (docs/v3.md) |
| v4 | Scoreboard, outstanding misses, greedy-then-oldest | planned |
| v5 | FP32 (Zfinx), shared-memory atomics, graphics | planned |
| v6 | Scale and close timing | planned |

## Repository

| Folder | Contents |
|---|---|
| rtl/ | Verilog-2005 RTL: common, core, mem, soc |
| isa-sim/ | Python ISA simulator (the golden model) |
| tb/ | cocotb tests, trace comparison, riscv-arch-test runner, SDRAM model |
| formal/ | SymbiYosys properties |
| fpga/de10lite/ | Quartus project and board instructions |
| sw/ | crt0, linker script, mgpu.h, kernels, host library |
| tools/ | Kernel build, benchmarks, random programs, result collection |
| synth/ | Yosys area script, Quartus timing script |
| results/ | One CSV row per run, with git hash, tool versions and seed |

## Set up the tools

The flow runs on Linux or WSL. Quartus runs on Windows or Linux.

1. Install the OSS CAD Suite (2026-11-29) and xPack RISC-V GCC 15.2.0 into `~/tools`.
2. Create the Python environment:
   ```
   python3 -m venv ~/mgpu-venv
   ~/mgpu-venv/bin/pip install "cocotb>=2.0,<3" numpy pytest pyelftools matplotlib
   ```
3. Load the environment in each new shell:
   ```
   source env.sh
   ```

For riscv-arch-test, also install Sail 0.16, Ruby 3.3 and the ACT 4 framework (see `.github/workflows/ci.yml`).

## Run the checks

```
make lint      # Verilator -Wall, zero warnings
make isa       # ISA simulator against NumPy
make units     # cocotb unit tests
make core      # whole-core trace comparison against the ISA simulator
make random    # random programs and fault tests
make arch      # riscv-arch-test on all 64 threads
make formal    # SymbiYosys proofs
make results   # write results/vN/*.csv
```

A random test prints its seed. To run it again, set `MGPU_SEED=<seed>`.

## Write a kernel

```c
#include "mgpu.h"

typedef struct { const int32_t *a, *b; int32_t *c; uint32_t n; } args_t;

MGPU_KERNEL(const args_t *p)
{
    uint32_t i = gid();
    if (i < p->n)
        p->c[i] = p->a[i] + p->b[i];
}
```

Each thread starts in `sw/crt0.S`, which calls `mgpu_kernel` with the argument pointer.
`tid()`, `bid()`, `bdim()` and `gdim()` give the thread index, block index, block size and grid size.
From v3, `__shared__` puts a variable in shared memory, and `barrier()` waits for all warps of the block.

## Licence

The MGPU sources are for the owner's learning and career project. Third-party tools keep their own licences.
