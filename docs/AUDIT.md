# MGPU specification audit

This audit reviews docs/SPEC_ORIGINAL.md (2026-11-28).
Each finding has an ID, a class, the problem, and a fix.
The fix ID points to an entry in docs/DECISIONS.md.

Classes:
- **E** error: the spec states something that is wrong or that the hardware cannot do.
- **G** gap: the spec does not define something that the RTL or the software must know.
- **R** risk: the plan can fail or a target can miss.
- **W** weak choice: the spec works, but a better option exists.

## 1. Errors

| ID | Problem | Fix |
|---|---|---|
| E1 | "Variable-latency results arbitrate for a second write port." An M9K block has one write port. Duplication gives a second *read* port only. Two write ports need 4 copies or a live-value table. | One write port per lane bank. Results arbitrate for it. Fixed-latency results have priority; load results wait in a queue. **D-11** |
| E2 | The register file has two read ports, but `fmadd.s`/`fmsub.s`/`fnmadd.s`/`fnmsub.s` (R4 format) read three registers. A test compile with GCC 15.2 emits `fmadd.s a0,a0,a1,a2`. | FP instructions already issue over 2 cycles (half rate). Read rs1/rs2 in the first cycle and rs3 in the second cycle. **D-12** |
| E3 | "A warp's next instruction never has to wait on its previous one and no forwarding logic is needed." This is true only when at least *pipeline-depth* warps are ready. With 2 ready warps (a 16-thread block, or warps at a barrier) the same warp issues again before writeback. | v1 allows one instruction in flight per warp (barrel rule). v4 replaces this with a per-register scoreboard. IPC is then bounded by ready warps ÷ issue-to-writeback depth. **D-10** |
| E4 | The host loads kernels "over UART". The DE10-Lite has no USB-serial bridge. Its USB port is an FT245 + MAX II USB Blaster (JTAG only, schematic sheet 2). | Host link is the Intel JTAG UART over the USB Blaster (user decision). The protocol is a byte stream, so a GPIO UART can be added later. **D-03** |
| E5 | `-march=rv32ima_zfinx` lets GCC emit LR/SC, which the hardware does not have. GCC 12 and later also need `_zicsr` to assemble `csrr`. | `-march=rv32im_zicsr_zaamo_zfinx -mabi=ilp32` (user decision). Zaamo is the ratified AMO-only subset. A test compile shows `amoadd.w`; a compare-and-swap becomes a library call, so the link fails loudly. **D-15** |
| E6 | "Vortex ... one core is ~17K–38K LUTs on Stratix 10." The Vortex MICRO'21 paper Table 3 gives 16,981–37,857 LUTs per core but does not name the family for that table; Table 4 (1 core, 13 % ALM) is Arria 10. | Quote Table 3 values without the family claim. State that LUTs/ALMs and MAX 10 LEs are different units. **D-30** |
| E7 | The v0 gate asks for SAXPY and matmul, but v0 is RV32I without FP and without M. | v0 SAXPY is integer (`y = a*x + y` on int32). v0 matmul is integer and links `__mulsi3` from libgcc. FP SAXPY starts in v5. **D-26** |
| E8 | "FMA bit-exact against Berkeley SoftFloat or NumPy float32." NumPy has no fused float32 multiply-add; `a*b+c` rounds twice. Emulation in float64 also double-rounds in rare cases. | The reference is SoftFloat 3e with the RISC-V specialization (TestFloat vectors), tininess detected after rounding, canonical NaN 0x7FC00000. **D-17** |
| E9 | "Peak FP: FP issues over 2 cycles." With one issue slot per cycle, the FMA units reach peak only if a non-FP instruction fills every other slot. SGEMM ≥ 60 % of FP peak then needs FMAs to be ≥ 30 % of dynamic instructions. A naive inner loop has about 17 %. | Keep the target. The tiled SGEMM kernel uses a register-blocked micro-tile (4 outputs per thread) and unrolling. Record the instruction mix as a metric. **D-27** |
| E10 | tiny-gpu facts are out of date: 13.8k stars on 2026-11-29; the README says "11 instruction ISA" but lists 10. | Update the table; state the access date. **D-30** |

## 2. Gaps

| ID | Gap | Fix |
|---|---|---|
| G1 | No address map: instruction memory, shared memory, SDRAM, per-thread stacks. | Fixed map in SPEC §4.4. **D-13** |
| G2 | Custom CSR numbers and custom instruction encodings are not given. | CSRs 0xCC0–0xCC7 (custom read-only user range). `exit` and `bar` in custom-0 (opcode 0x0B). **D-14** |
| G3 | No exception behavior: illegal instruction, misaligned access, ecall/ebreak, AMO outside shared memory, out-of-map access. | Any exception aborts the kernel. The core records cause, PC and thread slot for the host (user decision). **D-16** |
| G4 | No launch state: register values, how `a0` and `sp` are set. | Hardware clears all registers at launch. A 6-instruction crt0 reads CSRs to set `sp` and `a0`. **D-18** |
| G5 | Memory consistency is not defined (L1 write policy, stale data between cores, `fence`). | Write-through, no-write-allocate, update on hit. L1 is invalidated at launch and by `fence`. No coherence between cores inside a kernel. **D-20** |
| G6 | FP details: rounding modes, `fcsr`, exception flags, subnormals. | All five rounding modes and dynamic mode. Per-thread `fflags`. Full subnormal support (RISC-V requires it). **D-17** |
| G7 | Barrier and `exit` semantics with divergence and partial warps are not defined. | `bar` waits for all non-exited threads of the block. A `bar` that only part of a warp reaches is a program error (same as CUDA). **D-19** |
| G8 | How the IPDOM variant gets reconvergence PCs is not defined. Adding split/join changes the ISA. | The ELF post-pass writes a reconvergence table. The host loads it into a side RAM indexed by branch PC. No ISA change. **D-22** |
| G9 | v0 has "no divergence", but behavior on a divergent branch is not defined. | v0 aborts the kernel with cause `DIVERGENCE`. The ISA simulator does the same in v0 mode. **D-26** |
| G10 | Shared-memory broadcast and same-address AMOs are not defined. | Same word, same cycle: broadcast, not a conflict. Same-address AMOs serialize. **D-21** |
| G11 | SDRAM peak bandwidth is not defined, so "% of peak" has no denominator. | SDRAM runs on the core clock. Peak = 2 bytes × f_core (100 MB/s at 50 MHz). Bandwidth runs have VGA scan-out off. **D-05** |
| G12 | Benchmark sizes are board sizes. RTL simulation of 1M elements is slow, and the ISA simulator is Python. | Each kernel has a *sim size* and a *board size*. Results label which. **D-28** |
| G13 | Counter width is not defined. The active-lane sum overflows 32 bits after 0.5 billion cycles (7 s at 75 MHz). | 40-bit counters. **D-25** |
| G14 | Histogram needs global merging but atomics exist only in shared memory. | Two-pass histogram: per-block bins to global memory, then a reduction kernel. **D-15** |
| G15 | CI cannot run Quartus (10+ GB, Windows/Linux GUI install). | CI runs lint, unit tests, core tests, arch tests, formal, and Yosys. Quartus runs locally; results are committed CSVs. **D-31** |
| G16 | SDRAM speed grade and timing are not stated. The schematic shows "SDRAM 32Mx16" but no suffix. | Use the slowest IS42S16320D timing (-7 grade) as parameters, rounded up to whole cycles. Confirm the marking on the board. **D-05** |
| G17 | The trace format and comparison rule are not defined. AMO return values and racing shared-memory reads depend on thread order. | RVFI-style retire port (Ibex practice). Compare per thread, in program order. AMO return values are checked through final memory state, not trace. **D-24** |

## 3. Risks

| ID | Risk | Fix |
|---|---|---|
| R1 | Per-thread stacks are contiguous (256 B per thread). Lanes that touch the same stack offset hit 8 different lines, so stack traffic never coalesces and fills the write-through path. | Interleave the stack window in hardware: word *w* of thread *t* lives at `(w × threads + t) × 4`, as CUDA local memory does. The remap is a bijection, so software sees normal addresses. **D-23** |
| R2 | Pure min-PC is inefficient when a called function sits at a higher address than code after the call: callers wait until the rest of the warp runs past the function. | MinSP-PC (Collange): priority to the deepest call level, then minimum PC (user decision). Depth comes from a 4-bit counter per thread driven by the RISC-V call/return hints. **D-08** |
| R3 | Min-PC and MinSP-PC can livelock on intra-warp spin locks (SIMT-X, citing ElTantawy & Aamodt). | Intra-warp spin locks are out of scope, as with IPDOM. Document it in mgpu.h. **D-08** |
| R4 | "Schedule + fetch" in one stage puts an 8-way arbiter, a PC mux and the M9K address setup in one cycle. | The scheduler picks the warp one cycle ahead and registers it. Min-PC is computed at writeback and stored per warp, so fetch reads a register. **D-09** |
| R5 | v3 target ≥ 70 % of SDRAM peak with only blocking misses. Each 16-byte burst has row-activate and CAS overhead. | The controller keeps rows open and accepts the next request during the current burst. The coalescer issues all lines of one warp access back to back. Measure first; record the cause if the target fails. **D-05** |
| R6 | One resident block per core: the tail of a block leaves warps idle, and blocks smaller than 64 threads leave warp slots empty. | Keep one block per core (spec). Measure the tail effect as a stall cause ("no ready warp"). **D-25** |
| R7 | The environment is Windows with WSL. Tool versions drift. | Pin tool versions in docs and CI. Record versions in every results row. **D-31** |
| R8 | 8 KB of instruction memory must hold crt0, kernels and libgcc helpers. | CI checks the `.text` size of every kernel. |
| R9 | Async reset on many flip-flops costs routing on MAX 10. | Reset control state only. Datapath registers and RAMs have no reset. **D-06** |

## 4. Weak choices

| ID | Choice | Better option |
|---|---|---|
| W1 | Formal properties "proven to bounded depth". | Use k-induction (`mode prove`) where the property is inductive. Use BMC only where induction fails, and record the depth. **D-29** |
| W2 | ISA simulator matches results from the RTX 5060. | NumPy is the reference (user decision); CUDA is optional. The ISA simulator is the golden model for RTL. **D-30** |
| W3 | 8 separate FP multipliers would cost 16 DSPs. | v5 evaluates sharing the lane's RV32M multiplier array for the FMA mantissa product. FP is half rate, so a lane pair can share. **D-27** |
| W4 | Riscv-arch-test via RISCOF. ACT 4.0 (2026-04) replaced RISCOF with self-checking tests and a Python framework. | Use ACT 4 self-checking tests, with Sail 0.16 for expected values, run on all threads. **D-24** |
| W5 | Tang Primer 20K full board build. | Yosys `synth_gowin` area check only (user decision). |
| W6 | The VGA pixel clock is 25.175 MHz. | 25.2 MHz from the PLL (0.1 % error) is inside the VESA tolerance. |
