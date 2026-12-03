# MGPU task list

Finish a version completely before you start the next one.
Mark a task `[x]` only when its check passes.

## Phase 0
- [x] Read the spec and save it (docs/SPEC_ORIGINAL.md)
- [x] Research reference designs and verification practice
- [x] docs/AUDIT.md, docs/DECISIONS.md, docs/SPEC.md
- [x] Ask the owner about board, ISA and scope changes

## v0 Functional (tag v0)
- [x] Plan, ISA simulator, kernels, RTL, SDRAM model
- [x] Unit tests, trace comparison, riscv-arch-test RV32I, formal, lint
- [x] Quartus and Yosys synthesis, metrics, exit gate (docs/v0.md)

## v1 Pipelined and multithreaded (tag v1)
- [x] 7-stage pipeline, LLU, RV32M; all checks; board run (docs/v1.md)
- [x] Exit gate: IPC 0.98 passes; 5x against v0 fails at 3.95x (cause recorded)

## v2 Divergence (tag v2)
- [x] MinSP-PC and IPDOM; all checks; board run (docs/v2.md)

## v3 Memory system
- [x] docs/v3.md plan
- [x] LSU: coalescer, L1, shared memory; `bar`; `fence`; interleaved stacks
- [x] SDRAM controller: back-to-back bursts, bank hash; owner queue in mem_arb
- [x] Skid buffer, free-slot writeback (D-37 to D-40)
- [x] ISA simulator v3 rules; kernels saxpy_gs, matmul_t, shstride, transpose, reduce
- [x] Unit tests: LSU (new), SDRAM stream (new)
- [x] Core trace tests: all kernels
- [x] Random programs with shared memory, stacks, bar, fence (50 + 50 + 50)
- [x] riscv-arch-test RV32IM
- [x] Formal: SDRAM controller, LSU (new), core (both schemes), arbiter, min-key
- [x] Verilator lint, Quartus (both schemes), Yosys; critical path
- [x] Metrics to results/v3, plots, RESULTS.md
- [x] Board run
- [x] Exit gate, commit, tag v3

## v4 Latency hiding
- [x] docs/v4.md plan
- [x] Commit in W, scoreboard, LSU slots, fill buffer, scheduler option
- [x] Unit, core, random, arch tests; LSU formal
- [x] Core formal: depth 34 (MinSP-PC) and 33 (IPDOM) pass; depth 45 runs as the `*_deep` tasks
- [x] Quartus, Yosys, critical path; metrics, sweeps, ablation, plots
- [x] Board run
- [x] Exit gate recorded (1 of 6 memory-bound kernels at 1.5x), commit, tag v4

## v5 FP32, atomics, graphics
- [x] docs/v5.md plan; SoftFloat and TestFloat 3e built (RISC-V specialization)
- [x] FMA unit, divide/sqrt unit, simple FP ops: TestFloat, 394 million vectors, 0 errors
- [x] FPU with queues, third register port, FP CSRs, shared FP divider (area)
- [x] ISA simulator: SoftFloat binding, Zfinx, Zaamo; random programs with FP and AMOs
- [x] Shared-memory AMOs in the LSU; histogram kernels
- [x] VGA scan-out; 3D demo kernels (fixed-point rasterizer)
- [x] Unit, core, random, scan-out tests; LSU formal with AMOs; core formal with FP (depth 16; depth 30 in docs/v5.md)
- [x] Quartus (both schemes), Yosys, critical path; metrics; board run and demo
- [x] Exit gate recorded (SGEMM 54.5 % of FP peak: fail, cause recorded), commit, tag v5

## v6
- [x] docs/v6.md draft inputs (timing, memory clock, refresh postponement, two blocks per core)
The full v6 plan is written in docs/v6.md when v5 is tagged.
