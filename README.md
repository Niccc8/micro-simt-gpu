# MGPU — a micro SIMT GPU for the DE10-Lite

MGPU is a small GPU for a MAX 10 FPGA. Its threads run standard RISC-V code.
Kernels are C functions. A stock RISC-V GCC compiles them.
The design grows in seven versions (v0 to v6). Each version adds one architectural feature and measures what the feature gives.

![The 3D demo rendered by MGPU on the DE10-Lite](docs/images/demo.gif)

*The 3D demo (section [3D demo](#3d-demo)), rendered by MGPU on the board: 72 frames of one turn of the torus, 320 × 240, each read back over the JTAG UART and checked against the reference model (`tools/demo_gif.py`). The GIF plays at 25 frames/s; the board shows 60.1 frames/s.*

- Specification: [docs/SPEC.md](docs/SPEC.md) (changes against the original: [docs/SPEC_ORIGINAL.md](docs/SPEC_ORIGINAL.md))
- Audit of the original specification: [docs/AUDIT.md](docs/AUDIT.md)
- Design decisions with sources: [docs/DECISIONS.md](docs/DECISIONS.md)
- Hardware description: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- Version plans and results: [docs/v0.md](docs/v0.md), [docs/v1.md](docs/v1.md), [docs/v2.md](docs/v2.md), [docs/v3.md](docs/v3.md), [docs/v4.md](docs/v4.md), [docs/v5.md](docs/v5.md), [docs/v6.md](docs/v6.md)
- Measured numbers across versions: [RESULTS.md](RESULTS.md)
- Task list with the state of each version: [docs/TASKS.md](docs/TASKS.md)

## Status

| Version | Feature | State |
|---|---|---|
| v0 | Multi-cycle core, 8 warps × 8 threads, RV32I, uncached SDRAM | tagged `v0` (docs/v0.md) |
| v1 | 7-stage pipeline, round-robin warps, RV32M | tagged `v1` (docs/v1.md) |
| v2 | Divergence: MinSP-PC and IPDOM stack | tagged `v2` (docs/v2.md) |
| v3 | Coalescer, L1, shared memory, barrier, interleaved stacks | tagged `v3` (docs/v3.md) |
| v4 | Scoreboard, load instructions in flight, greedy-then-oldest (option) | tagged `v4` (docs/v4.md) |
| v5 | FP32 (Zfinx, bit-exact against TestFloat), shared-memory atomics, VGA scan-out and a 3D demo | tagged `v5` (docs/v5.md) |
| v6 | 75 MHz (registered control), two resident blocks (16 warps), launch queue, one shared divider, MinSP-PC only, per-lane barrier wait; 3D demo 60.1 frames/s shown, 80.6 rendered [board] | tagged `v6` (docs/v6.md) |

## Architecture

![MGPU v6 microarchitecture](docs/images/micro.svg)

One core runs 16 warps of 8 lanes in a 7-stage pipeline, with two resident blocks of up to 64 threads (one in each half of the warps). The figure shows the board on the left and the core on the right, one dashed region per pipeline stage; below them are the long-latency units, the writeback buffer and the commit path that selects each warp's next PC. The launch queue runs the kernels from SDRAM without the host, and the scan-out shows a framebuffer on the VGA port. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) describes each block and has diagrams of the system, the pipeline, the thread mapping, divergence, the load-store unit and the 3D demo. `tools/diagrams.py` draws all diagrams.

## Where the cycles go (v6, sim)

Each cycle either issues a warp instruction or has exactly one stall cause (docs/SPEC.md §8).
"Retired" is the share of cycles that issue an instruction that then commits; "replayed" is the share that issue an instruction that is replayed (busy LSU or scoreboard hazard). The values are % of cycles, from `results/v6/sim.csv` (16 warps, 75 MHz SDRAM timing).

| Kernel | Retired | Replayed | mem | dep | wb | bar | idle |
|---|---|---|---|---|---|---|---|
| alu_long | 99.9 | 0.0 | 0.1 | 0.0 | 0.0 | 0.0 | 0.0 |
| mandelbrot_i | 86.6 | 0.5 | 0.5 | 11.4 | 0.7 | 0.0 | 0.2 |
| bitonic | 65.1 | 20.3 | 12.2 | 0.1 | 2.4 | 0.0 | 0.0 |
| saxpy_i | 63.4 | 25.4 | 7.6 | 0.0 | 3.6 | 0.0 | 0.0 |
| saxpy_gs | 14.0 | 57.1 | 28.7 | 0.1 | 0.1 | 0.0 | 0.0 |
| matmul_n | 78.4 | 14.9 | 0.8 | 0.0 | 5.8 | 0.0 | 0.0 |
| matmul_t | 73.4 | 16.0 | 5.1 | 0.0 | 5.5 | 0.0 | 0.0 |
| transpose_p9 | 83.5 | 10.7 | 2.0 | 0.0 | 3.7 | 0.0 | 0.0 |
| reduce | 81.7 | 7.9 | 7.1 | 2.0 | 1.0 | 0.0 | 0.3 |
| sgemm_t | 65.7 | 25.5 | 5.7 | 0.0 | 3.1 | 0.0 | 0.0 |
| gfx3d (one frame) | 67.1 | 12.9 | 12.3 | 3.4 | 4.0 | 0.0 | 0.2 |

- `mem`: a warp waits for a load or divide result, the skid buffer or the divider. saxpy_gs uses 73 % of the SDRAM peak, so its warps mostly wait for memory, and most of its issue slots are replays of loads that find the LSU busy.
- `dep`: every warp that could issue still has its instruction in the pipeline. With 16 warps (two resident blocks) this is small; in mandelbrot_i the warps end at different times.
- RESULTS.md has the breakdown for every kernel and version (v4 with 8 warps: mandelbrot_i retired 55.2 %, dep 42.0 %).

## Repository

| Folder | Contents |
|---|---|
| rtl/ | Verilog-2005 RTL: common, core, mem, soc |
| isa-sim/ | Python ISA simulator (the golden model) |
| tb/ | cocotb tests, trace comparison, riscv-arch-test runner, SDRAM model |
| formal/ | SymbiYosys properties |
| fpga/de10lite/ | Quartus project and board instructions |
| docs/ | Specification, decisions, architecture, version plans; images/ holds the diagrams and the demo GIF |
| sw/ | crt0, linker script, mgpu.h, kernels, host library |
| tools/ | Kernel build, benchmarks, random programs, result collection, timing census, PNG writer, baselines (tiny-gpu, PicoRV32), architecture diagrams, demo GIF capture |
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
make fpref     # v5: build the ISA simulator's SoftFloat library (needs SoftFloat 3e in ~/tools)
make lint      # Verilator -Wall, zero warnings
make fp        # v5: FP units against TestFloat 3e (about 394 million vectors)
make isa       # ISA simulator against NumPy
make units     # cocotb unit tests
make core      # whole-core trace comparison against the ISA simulator
make random    # random programs and fault tests
make arch      # riscv-arch-test (v6: on one warp; up to v5: on all 64 threads)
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
From v5, `float` uses the FP instructions (Zfinx: FP values live in the integer registers), and `__atomic_fetch_add` and the other word atomics work on `__shared__` variables (an atomic on any other address faults).

## 3D demo

The GPU renders a rotating torus (1,008 triangles) and shows it on the VGA port. From v6 the frames run from the launch queue on the chip: the host writes one turn of the torus as commands (4 launches and one SHOW per frame, three framebuffers) and only starts and stops the queue:
```
python sw/host/mgpu.py demo --frames 120 --seconds 20
```
It prints the new frames per display refresh (SHOWN and FRAMES registers), the frames shown per second and the frames rendered per second (cycle counters). On the board v6 shows a new frame at every refresh, 60.1 frames/s, and renders 80.6 frames/s at 75 MHz. v5 rendered 34.7 frames/s at 50 MHz but showed 0.28 frames/s, because the host started every launch over the JTAG UART (docs/v5.md section 10.3).

Without a VGA monitor, two commands show the frames on the computer over the JTAG UART:
```
python sw/host/mgpu.py snap --out frame.png     # the frame on the VGA port, as a PNG
python sw/host/mgpu.py live --half              # a window that shows the running demo
```
`live` adds a fifth kernel (gfx_pack, own entry point; the demo code does not change) to each frame. It packs the frame to 4 bits per pixel (`--half`: every second pixel and row, 160 x 120). The board continues at 60 frames/s; the window shows the newest frame at each read. On the board the window shows 2.7 frames/s at 320 x 240 and 4.3 frames/s with `--half`, because each read over the JTAG UART takes approximately 100 ms or more (D-63).

## Licence

Apache License 2.0 (LICENSE). Third-party tools and the baselines (tiny-gpu, PicoRV32), which tools/baselines/run.sh clones and does not copy into this repository, keep their own licences.
