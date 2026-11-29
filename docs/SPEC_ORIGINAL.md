# MGPU-1: Micro SIMT GPU — Project Specification (original, frozen)

> This file is the spec as received on 2026-11-29. Do not edit it.
> The live spec is docs/SPEC.md. Changes are recorded in docs/DECISIONS.md.
> Tables were flattened in transit; they are restored here as Markdown tables without content changes.

Nov 28, 2026 · @Nic

## Summary

MGPU-1 is a small but real SIMT GPU on the DE10-Lite: a pipelined core with 8 warps of 8 threads, hardware branch divergence, a coalescing L1 cache, banked shared memory and an FP32 unit. It runs kernels written in C and compiled by a stock RISC-V compiler, and it renders 3D graphics to the board's VGA port.

Why a GPU for the fundamentals project. It forces every core idea of computer architecture into one design: pipelining and hazards, multithreading, SIMD execution, branch divergence, register-file banking, caches, coalescing, DRAM, synchronization and a compiler-visible ISA. It is also the most direct match to the NVIDIA, AMD, Apple and Qualcomm GPU teams on your target list. WSPU-1 (separate spec) covers systolic and dataflow accelerators, so the two projects together span both families.

What makes it impressive rather than a toy.
- It is built as an optimization ladder: seven versions (v0–v6), each with a measured before/after number. The story an interviewer hears is not "I built a GPU" but "here is what each architectural feature bought, in cycles and logic elements."
- It runs real C kernels (SGEMM, reduction, scan, histogram, convolution, sort) and a 3D demo, not two hand-written assembly programs.
- It targets the feature set of research GPUs such as Vortex in about half of a 50K-logic-element FPGA (estimate), which forces the area-efficiency decisions real GPU architects make.

Scope boundary. This is a learning and career project. It is not aimed at a top-venue paper; a workshop or blog-series write-up is the right outlet. Its shared infrastructure (SDRAM controller, UART, VGA, cocotb harness, CI) is reused by WSPU-1.

## What exists and what to beat

The open-source GPU landscape has a gap between an educational toy and a research platform too large for small boards; MGPU-1 aims at that gap.

| Design | What it is | Limits that matter here |
|---|---|---|
| tiny-gpu (~13.3k stars) | Teaching GPU: 10-instruction custom ISA, 8-bit data, 256-entry memories, one block per core | No pipelining, no divergence (assumes threads reconverge every instruction), cache marked WIP, no coalescing, no shared memory, no barriers; kernels are a 1×8 add and a 2×2 matmul |
| Vortex (MICRO 2021) | Full RISC-V GPGPU (RV32IMAF/RV64IMAFD), OpenCL, graphics and tensor units | Sized for large FPGAs: one core is ~17K–38K LUTs on Stratix 10 depending on warps × threads; heavy toolchain |
| Course and hobby SIMT cores on GitHub | Varied | Mostly unpipelined or without real memory systems; few report IPC or area |

What MGPU-1 must beat, concretely.
1. tiny-gpu ported to the same board: fewer cycles on the same kernels, at a stated logic-element cost.
2. A scalar RISC-V core (PicoRV32 or VexRiscv) given the same logic-element budget: higher throughput per logic element on data-parallel kernels.
3. Vortex's published per-core numbers: comparable features at a fraction of the area (stated with the FPGA-family caveat; Stratix 10 ALMs and MAX 10 logic elements are not the same unit).

## Architecture

MGPU-1 is one streaming multiprocessor (two in v6) that interleaves 8 warps through a 6-stage pipeline, so a warp's next instruction never has to wait on its previous one and no forwarding logic is needed.

The top two rows are the pipeline; the bottom two are the memory system the load/store unit feeds. *(diagram not received)*

### Configuration (final, v6)

| Parameter | Value |
|---|---|
| Cores (SMs) | 1, then 2 in v6 |
| Warps per core × threads per warp | 8 × 8 = 64 resident threads per core |
| Registers | 32 × 32-bit per thread (integer and FP share them) |
| Instruction memory | 8 KB on-chip, loaded by the host |
| Shared memory | 16 KB per core, 8 banks of 4 bytes |
| L1 data cache | 8 KB, 16-byte lines, write-through |
| Global memory | 64 MB SDRAM (data, per-thread stacks, framebuffer) |
| Target clock | 75 MHz on MAX 10 (estimate; v1 gate is 50 MHz) |
| Peak | FP32: 4 FMA units × 2 FLOP × 75 MHz = 0.6 GFLOPS per core (FP issues over 2 cycles); integer: 8 ops/cycle |

### Instruction set

Threads execute standard RISC-V so kernels are compiled by stock GCC or LLVM.
- Base: RV32IM. FP: Zfinx (single-precision FP in the integer registers), which removes a separate FP register file and halves register-file block RAM. Atomics: RV32A AMOs, implemented only for shared memory (histogram, reductions).
- SIMT extension, in RISC-V's reserved spaces: thread index, block index and block size read through custom CSRs; bar (block-wide barrier) and exit in the custom-0 opcode space. Nothing else: divergence needs no special instructions (below).
- Programming model: a kernel is a C function; each thread starts at the entry point with its argument pointer in a0 and a 256-byte stack in SDRAM. A 40-line header gives tid(), bid(), bdim(), barrier() and a __shared__ section.

### Pipeline

1. Schedule + fetch. Pick a ready warp (round-robin in v1; greedy-then-oldest in v4); read 32 bits from instruction memory.
2. Decode.
3. Issue. Check the warp's scoreboard for pending long-latency writes (loads, multiplies, FP, divides).
4. Register read. One register-file bank per lane, duplicated to give two read ports (2 M9K blocks per lane).
5. Execute. ALU (1 cycle), multiplier (3 stages on DSP blocks), FP FMA (4–5 stages), divide/sqrt (iterative, shared), load/store to the coalescer.
6. Writeback. Fixed-latency units write directly; variable-latency results arbitrate for a second write port.

### Branch divergence: per-thread PCs with min-PC scheduling

Each thread keeps its own PC. Each cycle the warp issues the instruction at the smallest PC among its active threads, with the mask of threads sitting at that PC. For structured code, threads that took the shorter path wait at the join point (a higher address) until the others arrive, so they reconverge without a stack or compiler hints. This is Collange's stack-less SIMT reconvergence (2011). In v2 you also build the classic IPDOM stack, with reconvergence points computed by a small ELF post-pass, and compare the two on SIMT efficiency and logic elements.

### Memory system
- Coalescer. Groups the 8 lane addresses by 16-byte line (one SDRAM burst) and issues one request per distinct line.
- Shared memory. Addresses in the shared window go to 8 banks, bank = (address ÷ 4) mod 8. Conflicts are detected and serialized, and counted.
- L1 data cache. Direct-mapped in v3, 2-way in v6 if it pays; 2–4 outstanding misses in v4 so warps keep issuing during a miss.
- SDRAM controller and arbiter. Shared with WSPU-1. The VGA scan-out engine has top priority; it needs about 9 MB/s, a small fraction of the bus.

### Host interface and dispatch

The host loads the kernel over UART, writes arguments, sets grid and block sizes, and launches. The block dispatcher hands one block of up to 64 threads to each core and the next block when one finishes.

### Performance counters

Cycles, warp-instructions issued, active-lane sum (gives SIMT efficiency), stall cycles by cause (scoreboard, memory, barrier, fetch, no ready warp), L1 hits and misses, coalesced transactions, bank conflicts, DRAM bytes. All readable over UART after every kernel.

## Graphics path

Graphics are done in software on the SIMT core (the approach Intel's Larrabee took), with only VGA scan-out in fixed-function hardware. A spinning shaded 3D mesh on a monitor is the demo that makes people stop at your desk.

Display hardware. 640×480 at 60 Hz (25.175 MHz pixel clock) showing a 320×240 RGB444 framebuffer doubled in both directions. Two framebuffers in SDRAM (153.6 KB each) swap on vertical sync. A 2-line buffer in M9K hides SDRAM latency. Scan-out reads about 9 MB/s.

Rendering kernels.
1. Vertex kernel, one thread per vertex: model-view-projection transform and perspective divide (FP32 FMA).
2. Binning kernel: assigns each triangle to the 16×16-pixel screen tiles its bounding box touches, building per-tile lists with shared-memory atomics.
3. Raster kernel, one block per tile: 64 threads cover 256 pixels (4 each); incremental edge functions, depth test, Gouraud shading, optional texture lookup through L1. The tile's color and depth live in shared memory (1 KB) and are written out once, fully coalesced.
4. Present: bar, then swap buffers at vertical sync.

Demos. A rotating shaded mesh of about 1,000 triangles (target ≥30 fps; estimate to be checked against the v5 model) and a Mandelbrot zoom, which is the clearest visual of branch divergence: per-tile SIMT efficiency can be shown as an overlay.

Stretch. A fixed-function edge-function rasterizer and a bilinear texture unit, each measured as a speedup over the software version at its logic-element cost.

## FPGA resource budget

One full core plus the shared uncore uses about 45% of the DE10-Lite's logic (my estimates, ±50% until synthesized), which leaves room to decide in v6 whether a second core or wider features pay off more.

| Block (one core, DE10-Lite) | Logic elements | M9K blocks | 18×18 multipliers |
|---|---|---|---|
| Warp scheduler, fetch, decode, 64 per-thread PCs + min-PC trees | 3,000 | 0 | 0 |
| Issue and scoreboards | 500 | 0 | 0 |
| Register file (8 lanes × 2 copies) | 300 | 16 | 0 |
| 8 integer ALUs + branch units | 3,200 | 0 | 0 |
| 8 multipliers (RV32M, pipelined) | 400 | 0 | 32 |
| 4 FP32 FMA units (half-rate FP) | 6,000 | 0 | 8–16 |
| Iterative divide / sqrt (shared) | 600 | 0 | 0 |
| Load/store unit + coalescer | 1,500 | 0 | 0 |
| Shared memory 16 KB, 8 banks + crossbar | 1,500 | 16 | 0 |
| L1 data cache 8 KB + tags + miss handling | 1,000 | 9 | 0 |
| Instruction memory 8 KB | 100 | 8 | 0 |
| Core subtotal | ~18,100 | 49 | 40–48 |
| Uncore: SDRAM controller and arbiter, UART host, dispatcher, VGA scan-out, counters | 4,800 | 10 | 0 |
| Total, one core | ~22,900 (46%) | 59 (32%) | 40–48 (~31%) |
| Total, two cores | ~41,000 (82%) — too full | 108 (59%) | 80–96 (61%) |

Decisions this table forces. FP runs at half rate (4 FMA units for 8 lanes) because 8 full FMA units would cost about 12,000 logic elements; consumer GPUs make the same trade for FP64. Two full cores exceed the ~70% utilization that closes timing, so v6 either trims each core (2 FMA units, 8 KB shared memory; about 72% for two cores) or keeps one core and spends the space on the stretch units. Measure v5 first, then decide.

Tang Primer 20K build. One core with 4 lanes, 2 FMA units and 8 KB shared memory (~12–14K LUT4, estimate), output over HDMI on the Dock board. Its purpose is portability: the same RTL through a fully open-source flow (Yosys + nextpnr).

## Optimization ladder

MGPU-1 is built as seven versions, each adding one architectural idea and measuring what it bought. Keep every version buildable (a Git tag plus a config flag), so the final write-up can show a speedup-per-feature chart from real runs. Targets are my estimates; the measured values replace them.

| Version | Adds | Key measurement | Target |
|---|---|---|---|
| v0 Functional | Multi-cycle core, one warp in flight, RV32I, no divergence, SDRAM without cache | Cycles per warp-instruction; logic elements | ~6 cycles/instr; correct on all ALU tests |
| v1 Pipelined + multithreaded | 6-stage pipeline, round-robin over 8 warps, RV32M | Warp-instructions per cycle (IPC) on ALU-bound kernels | ≥0.9 IPC; ≥5× v0 |
| v2 Divergence | Per-thread PCs with min-PC scheduling; then an IPDOM-stack variant | SIMT efficiency (active lanes ÷ 8) on Mandelbrot and bitonic sort; logic elements of each scheme | Both correct; the cheaper one within 5% efficiency of the other |
| v3 Memory system | Coalescer, L1, banked shared memory, bar | % of SDRAM peak on SAXPY; tiled vs naive SGEMM; bank-conflict rate with and without padding | ≥70% of peak; ≥3× tiled speedup |
| v4 Latency hiding | Scoreboards, 2–4 outstanding misses, greedy-then-oldest scheduling | Stall breakdown; IPC on memory-bound kernels; IPC vs number of warps (1–8) | ≥1.5× v3 on memory-bound kernels |
| v5 FP32 + atomics + graphics | Zfinx FMA units, shared-memory AMOs, rendering kernels | SGEMM % of FP peak; histogram throughput; frames/s | ≥60% of FP peak; 3D demo ≥30 fps |
| v6 Scale and close timing | Second core or trimmed dual core, 2-way L1 if it pays, 75 MHz | Final area, Fmax, performance per logic element vs baselines | Beats the iso-area scalar core ≥4× on data-parallel kernels |

Experiments that come almost free once parameters are compile-time.
- IPC vs warps per core (1, 2, 4, 8): the latency-hiding curve every GPU architecture course draws, measured on your own hardware.
- Threads per warp (4 vs 8) at fixed total threads: SIMD width vs divergence cost.
- L1 size and associativity vs hit rate on each benchmark.
- Min-PC vs IPDOM-stack reconvergence: SIMT efficiency and area, side by side.

## Verification and fidelity ladder

The golden model is an instruction-set simulator you write first; every RTL version must match it instruction for instruction, thread for thread.

| Level | What | Done when |
|---|---|---|
| ISA simulator (Python, then C++ if slow) | Executes the SIMT ISA thread by thread, with the same min-PC rule; produces a trace of register writes and memory stores (no timing) | Runs every benchmark kernel and matches results computed on the RTX 5060 |
| Unit tests (cocotb + Verilator) | ALU, multiplier, FMA (against Berkeley SoftFloat or NumPy float32), coalescer, shared-memory banks, cache, SDRAM controller against a memory model | Randomized tests per unit; FMA bit-exact on 10⁶ random operand triples including denormals and NaNs |
| ISA compliance | The official RISC-V architectural tests for RV32IM (and Zfinx, A) run per thread | All pass |
| Core tests | Whole-core simulation of each kernel, trace compared to the ISA simulator | Zero mismatches across all kernels, all versions |
| Formal (SymbiYosys) | FIFOs, arbiter fairness, scoreboard never issues a dependent instruction early, min-PC selector always picks a minimum | Properties proven to bounded depth |
| FPGA | DE10-Lite build; kernels launched over UART; results and counters read back | Bit-identical results to simulation; counters match simulation within 1% |

Habits that save weeks. Every bug found on the board becomes a simulation test before it is fixed. CI runs all unit and core tests on every push. Waveform dumps are kept for any failing seed.

## Software

Because threads run standard RISC-V, there is no custom compiler to write; the software work is a linker script, a header, a host library and the kernels themselves.
1. Compiler. Stock RISC-V GCC or LLVM with -march=rv32ima_zfinx -mabi=ilp32 (confirm Zfinx support in your release with a test compile). Custom instructions are emitted with the assembler's .insn directive inside two-line inline functions.
2. mgpu.h + linker script. Thread and block index functions, barrier(), a __shared__ attribute mapping to the shared-memory window, per-thread stacks, the kernel argument block.
3. ELF post-pass (Python). Disassembles kernels, finds immediate post-dominators of divergent branches (for the IPDOM variant), reports static instruction mix.
4. Host library mgpu (Python, over UART). load(elf), alloc, copy_to, copy_from, launch(kernel, grid, block, args), counters(); every launch appends a CSV row with the git hash and all counters.
5. Kernel library. One C file per benchmark, each with a NumPy (or CUDA, on the RTX 5060) reference and a checker.
6. Profiler. Turns counters into IPC, SIMT efficiency, stall breakdown and a roofline point per kernel.

## Benchmarks, metrics and baselines

Each benchmark is chosen to stress one architectural feature, so a number moving between versions points to a specific cause.

| Kernel | Stresses | Size on the board |
|---|---|---|
| SAXPY | Coalescing, DRAM bandwidth | 1M elements |
| Reduction (tree, shared memory) | Barriers, bank conflicts | 1M elements |
| Prefix scan | Barriers, shared memory | 256K elements |
| SGEMM naive and tiled | FMA throughput, shared-memory reuse | 256×256 |
| Histogram (256 bins) | Shared-memory atomics | 1M values |
| 3×3 convolution / blur | Cache locality | 320×240 image |
| Bitonic sort | Divergence + barriers | 64K keys |
| Mandelbrot | Heavy divergence | 320×240, 256 iterations |
| 3D render (vertex, bin, raster) | Everything at once | ~1,000 triangles |
| tiny-gpu's matadd and matmul | Like-for-like with tiny-gpu | Scaled up to 1×256 and 16×16 |

Metrics. Cycles and wall time per kernel; IPC (warp-instructions per cycle); SIMT efficiency; stall breakdown; L1 hit rate; bank-conflict rate; achieved GB/s and % of SDRAM peak; GFLOPS and % of FP peak; frames/s; logic elements, M9K, multipliers, Fmax; and performance per logic element. Board power from a USB meter, labeled as board power.

Baselines (same board, same kernels where possible).

| Baseline | What it shows |
|---|---|
| MGPU-1 v0 | What every later feature bought |
| tiny-gpu, ported to the DE10-Lite | Improvement over the best-known teaching GPU, cycles and area |
| A scalar RV32IM core (PicoRV32 or VexRiscv) replicated to the same logic-element budget | Whether SIMT beats "many small CPUs" at equal area |
| Vortex published per-core numbers | Feature parity at what area; FPGA family caveat stated |
| RTX 5060 | Correctness reference and a sense of scale, not an efficiency comparison |

## Roadmap

The core GPU (v0–v4) is the main project from December 2026 to early April 2027; FP, graphics and scaling (v5–v6) continue at a few hours a week alongside WSPU-1. If time runs short, cut v6 first, then the 3D demo, never the measurements.

## Exit gates
- [ ] Week 3 (v0): ISA simulator runs SAXPY and matmul; v0 RTL matches it; first logic-element count.
- [ ] Week 8 (v1): RV32IM compliance tests pass per thread; IPC ≥0.9 on an ALU-bound kernel; runs on the DE10-Lite at ≥50 MHz.
- [ ] Week 11 (v2): Mandelbrot and bitonic sort correct; SIMT efficiency reported for min-PC and IPDOM.
- [ ] Week 16 (v3): SAXPY at ≥70% of SDRAM peak; tiled SGEMM ≥3× naive; bank-conflict experiment plotted.
- [ ] Week 19 (v4): IPC-vs-warps curve measured; stall breakdown published in the README.
- [ ] End of June 2027 (v5): FMA bit-exact; SGEMM % of peak; 3D demo running on VGA.
- [ ] October 2027 (v6): Final PPA table and per-feature speedup chart; write-up and video published.

## Learning curriculum, Repo and toolchain, HDL, Risk register, Career packaging, Stretch goals, Sources

(Received verbatim; retained in docs/SPEC.md sections of the same names.)

### Repo layout (original)
```
mgpu/
  isa-sim/      Python (later C++) SIMT instruction-set simulator
  rtl/
    common/     FIFOs, arbiters, counters (shared with WSPU-1)
    mem/        SDRAM controller, arbiter (shared with WSPU-1)
    core/       scheduler, fetch, decode, issue, regfile, alu, mul, fpu, lsu
    mem-sys/    coalescer, L1, shared memory
    gfx/        VGA scan-out
    soc/        top level, UART host interface, dispatcher
  tb/           cocotb unit tests + whole-core trace comparison
  formal/       SymbiYosys properties
  fpga/de10lite/  fpga/tp20k/
  sw/include/mgpu.h   sw/link.ld   sw/kernels/*.c   sw/host/mgpu.py
  tools/        ELF post-pass, profiler, plotting
  results/      CSV per run, tagged with version and git hash
  docs/         one write-up per version (v0..v6)
```

### Toolchain (original)
| Tool | Purpose |
|---|---|
| Verilator 5.036+ and cocotb 2.x | Simulation and testbenches |
| OSS CAD Suite (Yosys, nextpnr-himbaechel, Apicula, SymbiYosys, openFPGALoader) | Tang Primer 20K build, formal |
| Quartus Prime Lite (a release listing MAX 10) | DE10-Lite build, SignalTap logic analyzer |
| RISC-V GCC or LLVM with Zfinx | Kernel compilation |
| riscv-arch-test | ISA compliance |
| Berkeley SoftFloat | FP reference |
| Python 3.11+, NumPy, pyserial, matplotlib; CUDA on the RTX 5060 | Host library, references, plots |

### HDL: Verilog-2005 (original)
- `default_nettype none at the top of every file; always @(posedge clk) with non-blocking assignments for registers and always @(*) for combinational logic; localparam constants in one `include header in place of enums and packages; generate loops for the 8 lanes and 8 banks.
- No structs, interfaces, enums or always_ff/always_comb checks, so bundles of signals are passed as flattened buses with named bit-slice localparams, and Verilator lint (-Wall) does the checking SystemVerilog keywords would have done.
- Formal properties as immediate assert/assume statements inside `ifdef FORMAL blocks; avoid concurrent SVA (needs Verific).
- Shared blocks (SDRAM controller, FIFOs, arbiters, UART, VGA) stay in Verilog.

### Risk register (original)
| Risk | Likelihood | Mitigation | Fallback |
|---|---|---|---|
| SDRAM controller bugs or low bandwidth | High | Build it in v0 against a memory model; test bursts, refresh and bank switching in simulation first; SignalTap on the board | Use Terasic's reference controller to unblock, replace later |
| Timing does not close at 50 MHz after pipelining | Medium | Register every M9K output; keep the min-PC tree shallow (8 inputs); pipeline the coalescer | Run v1–v4 at 40 MHz; IPC results are clock-independent |
| Divergence bugs that appear only with rare thread interleavings | Medium | Randomized kernels with data-dependent branches compared to the ISA simulator; formal check of the min-PC selector | Ship min-PC only; drop the IPDOM comparison |
| FMA unit too large or too slow | Medium | Half-rate FP (already planned); multi-cycle FMA | Separate FADD/FMUL, or FP16 |
| Compiler emits code the hardware does not support | Low | Fixed -march string; disassembly check in CI rejects unknown opcodes | Hand-written assembly for the offending kernel |
| Scope creep into graphics features | High | The ladder: no graphics work before v4's gate passes | Mandelbrot demo instead of the 3D mesh |
| Time conflict with WSPU-1 | High | MGPU-1 v0–v4 finish before WSPU-1 hardware starts; v5–v6 are optional | Stop at v5 |

### Stretch goals (original)
Tensor-core-lite (warp-level 4×4×4 INT8/FP16 MMA); fixed-function rasterizer and texture unit; operand collector; independent thread scheduling; silicon (Tiny Tapeout lane or LibreLane SKY130).

### Sources (original)
tiny-gpu repository; Vortex repository and MICRO 2021 paper; Collange 2011; DE10-Lite features (Mouser); Tang Primer 20K wiki; cocotb simulator support; WSPU-1 companion spec.
