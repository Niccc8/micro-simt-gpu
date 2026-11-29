# MGPU task list

Finish a version completely before you start the next one.
Mark a task `[x]` only when its check passes.

## Phase 0
- [x] Read the spec and save it (docs/SPEC_ORIGINAL.md)
- [x] Research reference designs and verification practice
- [x] docs/AUDIT.md
- [x] docs/DECISIONS.md
- [x] docs/SPEC.md
- [x] Ask the owner about board, ISA and scope changes

## v0 Functional
- [ ] docs/v0.md plan
- [ ] Python environment, build scripts, CI skeleton
- [ ] ISA simulator (RV32I + MGPU extension) and its self-tests
- [ ] sw: crt0, link.ld, mgpu.h, kernels (int SAXPY, int matmul, ALU tests)
- [ ] RTL: defs, regfile, ALU, core FSM, IMEM, SDRAM controller, arbiter, host interface, control/counters, top
- [ ] SDRAM chip model with timing checks
- [ ] Unit tests (cocotb): ALU, regfile, SDRAM controller, host interface
- [ ] Core trace comparison vs ISA simulator
- [ ] riscv-arch-test RV32I (ACT 4)
- [ ] SymbiYosys properties
- [ ] Verilator -Wall lint clean
- [ ] Yosys and Quartus synthesis; critical path review
- [ ] Metrics to results/v0/*.csv
- [ ] Exit gate, commit, tag v0

## v1 … v6
Planned in docs/vN.md when the previous version is tagged.
