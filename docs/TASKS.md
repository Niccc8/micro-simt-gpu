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

## v4 … v6
Planned in docs/vN.md when the previous version is tagged.
