# MGPU design decisions

One entry per decision. Each entry gives the context, the options, the choice, and the reason.
"User" means the project owner decided it (board, ISA or scope change).
Sources are listed at the end with the date they were read.

---

### D-01 Project name
- **Context:** The original spec says "MGPU-1".
- **Choice:** The project name is **MGPU**. Versions are v0–v6.
- **Reason:** Owner instruction.

### D-02 HDL conventions
- **Context:** The spec requires Verilog-2005. The lowRISC guide [S7] is written for SystemVerilog.
- **Options:** (a) plain spec rules only; (b) lowRISC naming adapted to Verilog-2005.
- **Choice:** (b).
  - `default_nettype none` in every file; `default_nettype wire` at the end, so vendor IP still compiles.
  - lower_snake_case names. Suffixes: `_i`/`_o` ports, `_q`/`_d` flop output/next state, `_n` active low (`rst_ni`).
  - Clock `clk_i`; other clocks start with `clk_` (for example `clk_pix_i`).
  - Tunable `parameter`s are UpperCamelCase. Constants in `rtl/common/mgpu_defs.vh` are ALL_CAPS `localparam`s.
  - `always @(posedge clk_i or negedge rst_ni)` with `<=` only. `always @(*)` with `=` only. Every `case` has a `default`.
  - Named generate blocks inside `generate`/`endgenerate` (revised in v0: Quartus's Verilog-2001 mode and other 2001-level tools need the keywords; Verilog-2005 allows them). Named port connections only.
  - Explicit literal widths. No `X` literals in RTL. 2-space indent, 100 columns.
- **Reason:** Consistent names make flattened buses readable and match industry practice.

### D-03 Host link (user)
- **Context:** The DE10-Lite has no USB-serial bridge. The USB port is an FT245 + MAX II USB Blaster [S11, S12].
- **Options:** (a) JTAG UART over the USB Blaster; (b) external USB-UART adapter on GPIO; (c) both.
- **Choice:** (a). The RTL host interface is a byte-stream protocol (`rtl/soc/host_if.v`). The board top level connects it to `alt_jtag_atlantic`. Simulation connects it to a cocotb driver. The Python host uses `intel-jtag-uart` [S13].
- **Reason:** No extra hardware. A GPIO UART can be added behind the same byte stream.

### D-04 Toolchain and versions
- **Choice:**
  - Verilator 5.055, Yosys 0.71, SymbiYosys, cocotb 2.1 (OSS CAD Suite 2026-11-29), in WSL Ubuntu 24.04.
  - RISC-V GCC 15.2.0 (xPack). Quartus Prime Lite 25.1std on Windows. Sail RISC-V 0.16 for arch-test references.
  - Every results row records the tool versions.
- **Reason:** The spec asks for Verilator 5.036+ and cocotb 2.x. These are the current releases.

### D-05 SDRAM clocking, timing and peak
- **Context:** The schematic shows a 32M×16 SDRAM with no speed suffix [S12]. The spec does not define "SDRAM peak".
- **Options:** (a) SDRAM on the core clock; (b) SDRAM at 2× the core clock with a clock-domain crossing.
- **Choice:** (a) for v0–v5. v6 may revisit.
  - `DRAM_CLK` is a PLL output, phase-shifted against the core clock.
  - Timing parameters use the IS42S16320D -7 grade [S10] in nanoseconds and are rounded up to whole cycles.
  - Burst length 8 (16 bytes = one L1 line). Open-row policy. The controller accepts the next request while a burst runs.
  - **Peak = 2 bytes × f_core** (100 MB/s at 50 MHz). Bandwidth runs disable VGA scan-out unless stated.
- **Reason:** One clock domain removes a CDC from the core memory path. CL=2 is legal up to 133 MHz for the -7 grade.

### D-06 Reset
- **Choice:** Active-low asynchronous `rst_ni`, as lowRISC requires [S7]. A 2-flop synchronizer releases reset synchronously. Only control state has a reset; datapath registers and RAMs do not.
- **Reason:** Fewer reset nets help routing and Fmax on MAX 10.

### D-07 Register file
- **Context:** Per lane: 8 warps × 32 registers × 32 bits = 8 Kbit, which fits one M9K configured as 256×32.
- **Choice:** One M9K per lane per copy. Two copies give two read ports (16 M9K total). Writes go to both copies.
- **Reason:** As in the spec. The cost is confirmed by the M9K geometry [S9].

### D-08 Divergence priority: MinSP-PC (user)
- **Context:** Pure min-PC is inefficient when a function sits above its call site. MinSP-PC gives priority to the deepest call level, then the minimum PC [S3, S4]. MinSP-PC reaches 91 % SIMT efficiency against 92 % for an IPDOM stack [S5]. MinSP-PC can livelock on intra-warp spin locks [S6].
- **Options:** (a) min PC; (b) min SP then min PC (32-bit SP compare); (c) call-depth counter then min PC.
- **Choice:** (c). Each thread has a 4-bit depth counter. `jal`/`jalr` with `rd` ∈ {x1, x5} increments it. `jalr` with `rs1` ∈ {x1, x5} and `rd` = x0 decrements it (the RISC-V return-address hints). Key = {15 − depth, pc}; the smallest key issues.
- **Reason:** Same ordering as MinSP-PC for normal code, with a 15-bit compare instead of a 32-bit one. Spin locks inside a warp are out of scope, as with IPDOM.

### D-09 Scheduling one cycle ahead
- **Context:** Picking a warp, muxing its PC and driving the M9K address in one cycle is a long path.
- **Choice:** The scheduler registers its pick one cycle before fetch. Each warp stores its next PC and mask in registers. Writeback computes the next min-key PC and mask (v2 onwards).
- **Reason:** Takes the 8-way arbiter and the min tree off the fetch path [spec risk register: "keep the min-PC tree shallow"].

### D-10 Hazards
- **Choice:** v0: one warp instruction at a time. v1–v3: one instruction in flight per warp (barrel rule); a warp is not ready until its last instruction writes back. v4: a per-warp register scoreboard allows several instructions in flight.
- **Reason:** The barrel rule removes forwarding and branch prediction. It is correct for any number of ready warps, unlike the spec's claim.

### D-11 One register-file write port
- **Context:** M9K has one write port (audit E1).
- **Choice:** One write per lane per cycle. Fixed-latency results own their writeback slot (reserved at issue). Variable-latency results (loads, divide, AMO) wait in a small queue and use free slots.
- **Reason:** Smallest correct design. The stall cost is measured as a stall cause.

### D-12 Third source operand for R4 FP instructions (replaced by D-46)
- **Options:** (a) third RF copy (+8 M9K); (b) read rs3 in a second cycle.
- **Choice:** (b). FP is half rate, so the second issue cycle is free.
- **Reason:** No extra M9K. No loss of peak FP throughput.

### D-13 Address map
- **Choice:**

| Region | Base | Size | Notes |
|---|---|---|---|
| IMEM | 0x0000_0000 | 8 KB | Fetch only. Host writes it. Data access faults. |
| SHARED | 0x1000_0000 | 16 KB | Per core, per resident block. v3 onwards. |
| LOCAL | 0x2000_0000 | 256 B × threads | Per-thread stacks, interleaved from v3 (D-23). Backed by SDRAM. |
| GLOBAL | 0x8000_0000 | 64 MB | SDRAM. Kernel data, arguments, framebuffers. |

  Any other address faults. Accesses are little-endian.
- **Reason:** Distinct top nibbles make region decode a 4-bit compare.

### D-14 CSRs and custom instructions
- **Choice:** Read-only CSRs in the custom user range 0xCC0–0xCFF [RISC-V privileged spec]:
  0xCC0 `tid`, 0xCC1 `bid`, 0xCC2 `bdim`, 0xCC3 `gdim`, 0xCC4 `argp`, 0xCC5 `lane`, 0xCC6 `warp`, 0xCC7 `core`.
  Custom-0 (opcode 0x0B), R-type, funct7 = 0: funct3 = 0 `exit`, funct3 = 1 `bar`. Other encodings are illegal.
  `fcsr`/`frm`/`fflags` (0x001–0x003) exist from v5. Writes to read-only CSRs are illegal. Zicntr is not implemented.
- **Reason:** Vortex adds six instructions because RISC-V has too few free registers for its divergence stack [S2]. MGPU needs only two because divergence is implicit (min-PC).

### D-15 Atomics: Zaamo on shared memory (user)
- **Choice:** `-march=rv32im_zicsr_zaamo_zfinx -mabi=ilp32`. All Zaamo `.w` AMOs are supported on SHARED only. An AMO elsewhere faults. LR/SC are illegal. The `aq`/`rl` bits are accepted and have no extra effect (the core is in order per warp). Histogram uses two passes (per-block bins, then a merge kernel).
- **Reason:** Matches the hardware exactly. GCC 15.2 emits `amoadd.w` and turns CAS into a library call that does not link.

### D-16 Exceptions (user)
- **Choice:** Illegal instruction, misaligned fetch/load/store, access fault, `ecall`, `ebreak`, and (v0 only) divergence abort the kernel. The core latches the first cause, PC and thread slot. The host reads them. The ISA simulator has the same rule.
- **Reason:** There is no OS or trap handler. A hard stop with a precise report is the fastest way to debug.

### D-17 FP conformance (v5)
- **Choice:** Full Zfinx single precision: all five static rounding modes plus dynamic. Per-thread `fflags` (5 bits × 64 threads). Subnormal inputs and outputs. Tininess after rounding. Canonical NaN 0x7FC00000. Reference: SoftFloat 3e RISCV specialization; vectors from TestFloat 3e [S8].
- **Reason:** riscv-arch-test checks all modes and flags. Per-thread flags are the conformant choice and cost about 320 flip-flops.

### D-18 Launch state (revised in v0 planning)
- **First choice:** hardware writes zero to all registers at launch.
- **Problem:** Registers persist between blocks. A per-block clear costs 256 cycles per block, which is about 35 % of a v0 SAXPY block.
- **Choice:** crt0 sets the state. It reads `sp0` into `sp` and `argp` into `a0`, writes zero to s0–s11, calls `mgpu_kernel`, then runs `exit`. The RAMs start at zero after FPGA configuration, so x0 reads as zero without a mux.
- **Reason:** Compiled code reads a register before it writes it only when it saves a callee-saved register or `ra`. crt0 defines all of those, so traces are deterministic. The ISA simulator starts every block with zero registers; a trace mismatch then points to a real read of an undefined register.

### D-18a `sp0` CSR
- **Choice:** CSR 0xCC8 `sp0` = `LOCAL + (slot + 1) × StackBytes`.
- **Reason:** One `csrr` replaces 8 instructions of address arithmetic per thread per block.

### D-19 Barrier and exit semantics
- **Choice:** `bar` blocks the issuing warp until every warp of the block with live threads has reached a `bar`. Exited threads do not count. A warp whose live threads are not all at the same `bar` is a program error; behavior is undefined (as in CUDA). A warp ends when all its threads run `exit`. A block ends when all its warps end.
- **Reason:** Standard GPU semantics; simple counter hardware.

### D-20 Memory consistency
- **Choice:** L1 is write-through, no-write-allocate, with update on a write hit. L1 is invalidated at launch and by `fence`. `fence` also waits until all stores of the warp are accepted by SDRAM. There is no coherence between cores inside a kernel.
- **Reason:** Matches CUDA's weak model and Vortex's flush-based model [S2].

### D-21 Shared memory banks
- **Choice:** 8 banks of 4 bytes, `bank = addr[4:2]`. Lanes that read the same word in one access get a broadcast (no conflict). Different words in one bank serialize, one cycle each, counted as conflicts. AMOs to the same address serialize.
- **Reason:** Matches the CUDA model the benchmarks assume.

### D-22 IPDOM reconvergence table (v2)
- **Options:** (a) add split/join instructions (Vortex [S2]); (b) side RAM indexed by branch PC.
- **Choice:** (b). The ELF post-pass computes the immediate post-dominator of each conditional branch. The host loads an 11-bit reconvergence PC per instruction slot (2048 × 11 bits, 3 M9K).
- **Reason:** No ISA change, so the same binary runs on both schemes. That makes the min-PC vs IPDOM comparison fair.

### D-22a IPDOM stack entries hold masks only (v2, revised during v2)
- **Context:** The classic IPDOM stack stores {pc, mask, reconvergence pc} and splits a branch into a taken and a not-taken entry. MGPU already keeps one PC per thread (for MinSP-PC), and an indirect `jalr` can split a warp into up to 8 groups.
- **Choice:** An entry is {mask, reconvergence pc} (19 bits). The lanes of the top entry that are not yet at its reconvergence pc are eligible; the lowest-pc eligible lanes issue. A divergent instruction pushes {its active lanes, its reconvergence pc} unless the top already has that reconvergence pc. When no lane of the top entry is eligible, the entry pops. 8 entries per warp (base included); a ninth is the fault STACK_OVERFLOW (25).
- **Reason:** The per-thread PCs make a stored pc redundant. Multi-way `jalr` divergence needs no special case. The stack is 7 stored entries × 19 bits per warp, in registers.
- **Implementation:** One pop is evaluated in the commit cycle. If the next entry has no eligible lane either, the warp waits for a fix-up pass in a free commit cycle. The ISA simulator pops in a loop at selection; the final selection is the same.

### D-23 Interleaved per-thread stacks (v3)
- **Context:** Contiguous stacks never coalesce (audit R1). CUDA local memory places consecutive 32-bit words at consecutive thread IDs [S14].
- **Choice:** In the LOCAL window, virtual address `t × S + o` maps to physical `LOCAL_PHYS + ((o >> 2) × T + t) × 4 + (o & 3)`, with S = stack bytes and T = resident threads. The ISA simulator applies the same map.
- **Reason:** Same-offset stack accesses across a warp then fall in one or two lines. The map is a bijection, so software is unaffected.

### D-24 Verification flow
- **Context:** Ibex cross-checks retired instructions from its RVFI port against Spike [S15]. ACT 4.0 replaced RISCOF with self-checking tests whose expected values come from Sail [S16].
- **Choice:**
  1. Unit tests: cocotb + Verilator. The seed comes from `MGPU_SEED` or the clock; it is printed and written to `results/`.
  2. Trace comparison: the RTL has a `` `ifdef MGPU_TRACE `` retire port (warp, mask, PC, rd, per-lane write data, store address/data). Python compares per thread, in program order, against the ISA simulator. AMO return values are checked through the final memory image.
  3. riscv-arch-test (ACT 4) self-checking tests run on every resident thread.
  4. SymbiYosys immediate assertions (D-29).
  5. `verilator --lint-only -Wall` with zero warnings.
- **Reason:** Each level catches a different class of bug. The order goes from cheap to expensive.

### D-25 Performance counters
- **Choice:** 40-bit counters: cycles, warp-instructions issued, active-lane sum, stall cycles by cause (scoreboard, memory, barrier, fetch, no ready warp, writeback port), L1 hits/misses, coalesced transactions, bank conflicts, DRAM bytes read/written. Each idle cycle has exactly one cause; the priority order is fixed in SPEC §8.
- **Reason:** 32 bits overflow in seconds (audit G13). One cause per cycle makes the stall breakdown sum to 100 %.

### D-26 v0 scope
- **Choice:** RV32I + Zicsr reads of the MGPU CSRs + `exit`. No M. Kernels multiply with the branch-free helpers in mgpu.h, because libgcc `__mulsi3` branches on operand bits (divergence) and its call forces stack spills. Divergent branches abort (`DIVERGENCE`). Loads and stores go lane by lane to SDRAM, uncached. Integer SAXPY and integer matmul are the gate kernels.
- **Reason:** The spec's v0 row, made consistent (audit E7, G9).

### D-27 FP throughput plan (v5)
- **Choice:** 4 FMA units shared by lane pairs. The tiled SGEMM uses a 4-output register micro-tile. v5 measures whether the FMA mantissa product can reuse the RV32M DSP blocks.
- **Reason:** Audit E9 and W3.

### D-28 Benchmark sizes and result labels
- **Choice:** Each kernel has a sim size (RTL simulation in minutes) and a board size (spec table). Every number has a source label: `sim`, `synth`, `board`, or `estimate`.
- **Reason:** Owner rule: never invent a number.

### D-29 Formal method
- **Choice:** SymbiYosys `prove` (k-induction) where the property is inductive. Otherwise `bmc` with a recorded depth.
- **Reason:** An inductive proof covers all depths.

### D-30 References and baselines
- **Choice:** NumPy is the numeric reference (user). CUDA is optional. Vortex numbers come from its Table 3 without a family claim [S2]. tiny-gpu facts are dated 2026-11-29 [S1]. Tang Primer 20K: Yosys `synth_gowin` area only (user).

### D-31 Continuous integration
- **Choice:** GitHub Actions on every push: install OSS CAD Suite and xPack GCC at pinned versions; run lint, unit tests, ISA-simulator tests, core trace tests, arch tests, formal, and Yosys synthesis. Quartus runs locally; its reports are committed under `results/`.
- **Reason:** Quartus is too large for a CI runner (audit G15).

### D-32 Versioning of the RTL
- **Choice:** Each version is a git tag. Feature parameters (`NumWarps`, `NumLanes`, and later feature switches) stay in `rtl/soc/mgpu_cfg.vh`, so experiments such as IPC vs warps run from one tag.
- **Reason:** The spec asks for "a Git tag plus a config flag".

### D-33 v1 pipeline: uniform 7-stage latency (v1)
- **Context:** The spec lists 6 stages. An RV32M multiply on MAX 10 needs a second cycle, and the register file has one write port (D-11).
- **Options:** (a) 6 stages, ALU in 1 cycle, multiply in 2, with a writeback-slot reservation at decode; (b) 7 stages (S F D R X M W) where every fixed-latency result is written in W.
- **Choice:** (b).
- **Reason:** No writeback conflicts between fixed-latency results, so no reservation logic. The extra stage costs no throughput: with the barrel rule a warp waits for W anyway, and 7 ready warps fill the pipeline (8 are resident).

### D-34 Long-latency unit, replay and bubble-slot writeback (v1)
- **Context:** Loads, stores and divides have variable latency but need the single write port.
- **Choice:** One long-latency unit (LLU). A long instruction that finds the LLU busy is replayed (the warp keeps its PC and waits until the LLU is free). When the LLU has a result, the scheduler inserts one bubble; the LLU writes in W when the bubble arrives.
- **Reason:** Deterministic, small, and needs no second write port. The cost (one issue slot per long instruction) is counted as the `wb` stall cause.

### D-35 ALU-bound gate kernel (v1)
- **Context:** The v1 gate asks for IPC >= 0.9 "on an ALU-bound kernel". alu_loop with 64 iterations spends 22 % of its cycles in the fixed start and end loads and stores (uncached until v3).
- **Choice:** The gate kernel is `alu_long`: alu_loop with 1,024 iterations. v0 is measured on the same kernel from its tag (`tools/baseline_run.py`).
- **Reason:** The kernel is then ALU-bound, as the gate requires. Both numbers are reported.

### D-36 v2 selection timing: two cycles, parallel compares, warp-indexed arrays (v2)
- **Context:** The first v2 build put the commit (lane PC update) and the selection (min-key tree, IPDOM push/pop) in one cycle: MinSP-PC 40.36 MHz, IPDOM 31.63 MHz. Quartus also ran out of memory (40 GB) on the IPDOM stack loops with computed indices.
- **Choice:**
  1. Commit in one cycle, select in the next. The warp is not ready while its selection is pending, so a warp issues at most every 8 cycles (8 resident warps still fill the pipeline).
  2. The min-key selector compares all lane pairs in parallel (one compare level) instead of a 3-level tree.
  3. Per-warp state whose row width is not a power of two (thread PCs, issue PC, IPDOM stack) is an array indexed by warp, so a read is a mux, not an index multiply. The IPDOM stack is a shift register per warp (push and pop are row concatenations).
- **Result:** MinSP-PC 60.94 MHz, IPDOM 53.69 MHz (Quartus, slow 85 °C). The extra cycle costs about 6 % on mandelbrot_i [sim].
- **Reason:** Never trade correctness for Fmax: the change is functionally equal (all traces and counts unchanged except cycles), and the gate needs >= 50 MHz.

### D-37 LLU skid buffer (v3)
- **Context:** In the first v3 build a memory instruction that found the LLU busy was replayed (D-34). The warp came back to X at least 5 cycles later, but a shared-memory load or an L1 hit takes 2–3 LSU cycles. SAXPY reached 36 % of SDRAM peak; the LSU was idle between operations.
- **Options:** (a) keep the replay; (b) a one-entry buffer at the LLU input; (c) let the LSU work on two instructions at once.
- **Choice:** (b). A memory instruction that finds the LLU busy waits in the skid buffer and starts in the cycle when the LLU finishes. A divide, or an instruction that finds the skid buffer full, is still replayed.
- **Reason:** The LSU stays blocking (one instruction, its misses only), so v4 keeps its own step (several instructions with misses in flight). Cost: one set of LSU operands (about 500 registers). Correct by construction: the skid buffer holds one warp, and that warp is in flight (formal: at most one instruction per warp, skid included).

### D-38 SDRAM bank hash (v3)
- **Context:** A SAXPY trace showed a row miss on almost every switch between `x` and `y`. The arrays are 64 KB apart, so both map to bank 0 (bank = address bits [12:11]).
- **Choice:** bank = address bits [12:11] XOR the row bits folded to 2 bits (permutation-based interleaving [S18]). The row and column bits are unchanged, so the map is one to one. The SDRAM model undoes the hash, so image files stay linear.
- **Reason:** Arrays whose distance is a multiple of 8 KB go to different banks and keep their rows open. Cost: a 7-input XOR per bank bit. SAXPY: 152,496 → 142,483 cycles [sim].

### D-39 Writeback in the first free W slot (v3)
- **Context:** With D-37, the LLU spent most of matmul_t in L_HOLD: each result waited about 5 cycles for its bubble to travel from S to W (D-34).
- **Choice:** A result in the writeback buffer writes in the first cycle when W has no retiring instruction (an empty slot, a replay, or an instruction that went to the LLU). S inserts a bubble only if the result has already waited one cycle.
- **Reason:** In memory-bound phases W is often free, so most results write at once. The single register-file write port and the one-commit-per-cycle rule stay as they are. matmul_t: 501,779 → 423,732 cycles; saxpy_gs: 139,750 → 136,449 [sim].

### D-40 LSU and controller latency cuts (v3)
- **Choice:**
  1. The LSU ends an operation in the cycle of its last data (shared pass or last fill). The core takes that data through a bypass (`rdata_o` = stored data plus this cycle's data).
  2. The SDRAM controller issues the READ of a row hit in the cycle after it accepts the request, if it was idle (no extra ST_ACCESS cycle). Writes keep the ST_ACCESS cycle: they are posted, and the first build showed that the write data and mask on this path set the critical path (15.6 ns, host request → beat-0 DQM).
- **Reason:** Each removes one cycle from every blocking memory operation. SAXPY: 142,483 → 139,750 cycles; the gate needs 70 % of peak [sim].

### D-41 v3 gate kernels (v3)
- **Context:** The gates are "SAXPY ≥ 70 % of SDRAM peak" and "tiled SGEMM ≥ 3× naive". saxpy_i starts one thread per element, so every element pays a block start and 4 argument loads. GCC -O2 spills when it fully unrolls the tiled inner loop.
- **Choice:**
  1. Bandwidth kernel: `saxpy_gs`, a grid-stride loop (2 blocks × 64 threads, 16,384 elements). saxpy_i stays for comparison with v0–v2.
  2. Peak = 16 bits × 50 MHz = 100 MB/s. Bandwidth = DRAM bytes (counters 4 and 5) ÷ (cycles × 2 bytes).
  3. Tiled kernel: 16 × 32 C tile per block, 2 × 4 outputs per thread, pointer-walking inner loop (no unroll). Naive kernel: matmul_i at the same size (64 × 64).
- **Reason:** These are the common CUDA forms of both kernels. Both versions of each kernel are reported.

### D-42 Commit in W, register write later (v4)
- **Context:** v1–v3 committed a long instruction (next PC, selection) at its writeback, so the warp waited for every load. A scoreboard needs the warp to go on.
- **Options:** (a) keep the commit at writeback and let a second commit port retire later instructions; (b) commit every instruction in W and let the writeback only write the register file.
- **Choice:** (b). A load or divide has next PC = pc + 4, and X checks all its faults, so W can commit it. Its writeback writes the register and clears the scoreboard bit.
- **Reason:** One commit source keeps the selection logic of v2 unchanged. The barrel rule (one instruction per warp between S and W) also stays, so ALU results need no forwarding.

### D-43 Scoreboard check and wait (v4)
- **Choice:** One pending bit per warp and register. D takes a copy of the warp's bits in the cycle of the register read; R checks rs1, rs2 (as the decoder marks them used) and rd; X replays the instruction on a hazard. The replayed warp waits until exactly the registers of that instruction are no longer pending.
- **Reason:** The copy in D makes a writeback in the same cycle as the register read count as pending, so stale data cannot pass (formal checks that an instruction never proceeds with a pending register). The first build woke the warp at any writeback of its own; `lw a; lw b; mul a, b` then replayed twice. The exact wait removed those replays.

### D-44 LSU slots and "no fill" (v4)
- **Choice:** 4 slots (load instructions waiting for data). A store marks the reads of its line that are still in flight "no fill". One data extractor: a fill that meets shared-pass data waits one cycle in a fill buffer (the first build instead repeated the shared pass, which halved the pass rate: shstride_8 took 2,612 cycles against 1,645 in v3; with the buffer, 1,741); an L1 hit waits for a fill.
- **Measurements [sim], round-robin:** matmul_n 1,060,507 cycles with 1 slot, 634,398 with 2, 599,766 with 4 (v3: 987,253). See RESULTS.md for the full ablation.
- **Reason:** With 2 slots, two loads that wait for misses block all further loads. The "no fill" mark keeps L1 equal to memory when a store passes an older fill of the same line.

### D-45 Scheduler: round-robin stays the default (v4)
- **Context:** The plan named greedy-then-oldest (GTO).
- **Measurement [sim], 4 slots:** round-robin is as fast or faster on every kernel of the ablation, for example matmul_n 599,766 (RR) against 663,655 cycles (GTO), matmul_t 257,055 against 295,875. In the IPC-against-warps sweep, GTO is slightly faster only for matmul_g with 5 to 7 warps (for example 71,630 against 75,430 cycles with 7 warps).
- **Choice:** `Sched = 0` (round-robin) is the default; GTO stays as `Sched = 1` for the ablation.
- **Reason:** The barrel rule already stops a warp from issuing twice in a row, so "greedy" cannot keep one warp running. Oldest-first then lets warp 0 take most LSU starts, while round-robin spreads the misses of all warps evenly over time.

### D-46 Third register-file read port for rs3 (v5, replaces D-12)
- **Context:** D-12 planned a second issue cycle to read rs3 of fmadd and the other R4 instructions. v5 sends FP instructions to an FPU with a queue (D-47), so the issue slot is not free: a second issue is a lost slot for another warp, and it needs extra control.
- **Choice:** A third RAM copy per lane (8 M9K) gives rs3 in the same cycle as rs1 and rs2.
- **Reason:** M9K blocks are plentiful (v4 used 64 of 182); logic elements are not.

### D-47 FPU queues in block RAM (v5)
- **Choice:** X writes one whole warp instruction (3 operands × 8 lanes and 8 rounding modes, 792 bits, and its control fields) into an input queue in M9K. 4 FMA units read it one half warp per cycle. Results go to an output queue in M9K. A full input queue replays the instruction.
- **Measurement [sim]:** tiled SGEMM 125,495 cycles with 8 entries, 123,517 with 16, 121,146 with 32, 120,301 with 64. The control fields live in the queue RAM, so 64 entries cost no logic.
- **Reason:** All warps run the same code, so FMAs come in bursts from many warps. Without a queue, most of them would replay.

### D-48 Divide and square root units (v5)
- **First build:** one unit per lane for RV32M divides, fdiv.s and fsqrt.s, sharing the subtractor and registers: 1,022 LEs per lane, 8,190 in all [synth]; the whole design reached 48,905 LEs (98 %).
- **Choice:** an integer divider per lane as in v1 (`mgpu_divsq`, HasFp = 0) and one FP-only unit (HasInt = 0) for the warp. For fdiv.s and fsqrt.s the lane dividers hold the raw operands; a sequencer runs the active lanes one after another through the FP unit and writes each result back.
- **Cost:** a warp fdiv.s takes about 8 × 37 cycles. Kernels use few divides (graphics: one per vertex).
- **Reason:** area; the FP datapath is the one that TestFloat checked.

### D-49 Kernel ABI: s1–s11 are caller-saved (v5)
- **Context:** A kernel prologue saved up to 12 callee-saved registers on the stack. A stack store writes through to SDRAM, and its reload misses the L1 (no write allocate). crt0 uses no register after the kernel returns.
- **Choice:** v5 kernels are built with `-fcall-used-s1` … `-fcall-used-s11`. (s0 is the frame pointer; GCC does not allow the flag for it.) v0–v4 builds keep the standard flags, so their numbers stay reproducible.
- **Measurement [sim]:** first tiled SGEMM: 166,068 → 153,418 cycles.

### D-50 LSU front end free in the shared data cycle (v5)
- **Choice:** The front end takes the next instruction in the cycle in which the last shared pass gives its data, not one cycle later. The data cycle uses only slot fields; the slot completes one cycle later through `s_fd`.
- **Measurement [sim]:** a shared load takes 2 front-end cycles instead of 3. Tiled SGEMM: compute phase 2 % faster, whole kernel 0.3 %. The LSU proof (depth 40) passes.

### D-51 AMO datapath in the LSU (v5)
- **Choice:** An AMO pass serves one lane per bank (the lowest pending lane), reads the 8 bank words, and writes the new words in the next cycle (no pass in that cycle). One 33-bit adder per bank serves amoadd and the four compares (sign- or zero-extended operands).
- **Cost [synth]:** LSU 7,974 LEs before AMOs, 11,377 with them. The shared adder did not change the total (11,440 in the final build), so most of the cost is in the bank write-port multiplexers (store or AMO write back, 32 byte RAMs) and the AMO operand registers. v6 area work (docs/v6.md).
- **Test rule:** random programs use AMO words that only one warp touches. The lane order inside a warp is defined; the order between warps depends on timing, so a word of several warps would give old values that differ between the RTL and the ISA simulator.

### D-52 VGA scan-out in the core clock domain (v5)
- **Choice:** A pixel enable every 2 cycles of the 50 MHz clock: 25.0 MHz, 640 × 480 at 59.5 Hz (VGA nominal: 25.175 MHz, 59.94 Hz; monitors accept both). No second clock and no clock-domain crossing.
- **Arbiter:** the scan-out is a third client of mem_arb. rr_arb needs a power-of-two client count, so mem_arb has 4 clients, one unused. (With 3, the round-robin search skipped client 2 after its first grant; the scan-out test found it.)
- **Reason:** One clock domain keeps the design simple. v6 may change the core clock (docs/v6.md); the scan-out then needs its own pixel clock.

### D-53 3D demo: fixed-point rasterizer (v5)
- **First build:** floating-point planes stepped per pixel. Each step is an FP add that waits for the previous one through the FPU (about 12 cycles); the raster ran at IPC 0.6; frame 1,958,126 cycles (25.5 frames/s) [sim].
- **Choice:** gfx_setup snaps the vertices to 1/16 pixel and makes integer edge functions and fixed-point planes (depth 2^24, intensity 2^20); the raster loop is integer only. Integer edges on snapped vertices are exact: no gaps between triangles.
- **Measurement [sim]:** 1,513,918 cycles per frame (33.0 frames/s).
- **Binning order:** pass 2 runs in one warp, so the list order (which decides depth ties) does not depend on timing.

### D-54 One reconvergence scheme and one scheduler (v6)
- **Choice:** v6 removes the IPDOM stack (`Reconv = 1`, the reconvergence table at host address 0x0100_0000, tools/ipdom.py, the second Quartus revision) and the greedy-then-oldest scheduler (`Sched = 1`). MinSP-PC and round-robin stay.
- **Reason:** v2–v5 measured both schemes within 1 % SIMT efficiency (Mandelbrot equal, bitonic sort 0.9 %); IPDOM cost 1,144 LEs and 1–2 MHz [synth, v5]. GTO was slower on every ablation kernel (D-45). Each option doubled a part of the test matrix.
- **History:** the tags v2–v5 keep both options and their results.

### D-55 One divider for all lanes and all divide instructions (v6)
- **v5:** 8 integer lane dividers (3,384 LEs) and one shared FP divide unit (992 LEs) [synth, v5]. The lane dividers also held the FP operands for the shared unit.
- **Choice:** one mgpu_divsq (integer and FP). A start copies the operands of all lanes into two rotating registers; each step runs the bottom lane through the unit, shifts its result in at the top and rotates the rest. An inactive lane takes one cycle. No lane multiplexer, no lane decoder.
- **Cost:** a warp divide takes about 35 cycles per active lane (v5: 34 cycles for an integer divide on all lanes). Of the measured kernels only transpose used an integer divide (`blk / tiles`, a power of two); it now uses a shift and a mask. fdiv.s and fsqrt.s were already lane after lane.

### D-56 Launch queue in the controller (v6)
- **Choice:** the controller reads 16-byte commands from SDRAM through the free arbiter client (3) and runs them without the host: LAUNCH {entry, argp, bdim, gdim}, SHOW {framebuffer}, JUMP {address}, END. A launch fault stops the queue. The counters clear when the queue starts, not at each queued launch.
- **SHOW:** waits until the framebuffer of the previous SHOW is on the screen (taken at a vertical sync), then sets the next one. With three framebuffers a frame renders while the previous one waits for its vertical sync (triple buffering, no tearing).
- **Reason:** v5 showed 0.28 frames/s because every launch went over the JTAG link (about 3.6 s per frame). The 3D demo writes one turn of the torus as commands once and loops with JUMP; the host only starts and stops it.
- **Alternative rejected:** a frame counter that kernels read (a new CSR changes the ISA); per-frame argument blocks need no ISA change.

### D-57 Timing: registered control (v6)
- **Decode once:** X uses the control bits that R decoded, from registers; the second decoder goes.
- **Counters:** each counter adds a registered increment (one cycle late; the totals are exact).
- **Arbiter:** one request register between the client multiplexer and the SDRAM controller (one cycle more per request).
- **Long-instruction starts:** see docs/v6.md section 4.3.

### D-58 Kernels keep their blocks in source order (v6)
- **Problem:** MinSP-PC issues the lanes with the lowest PC first. GCC (-O2) moves some branch bodies after the join or after the loop end; the lanes that skip such a body then run ahead (in the 3D raster loop SIMT efficiency fell to 0.48).
- **Choice:** v6 kernels build with `-fno-reorder-blocks`; the raster pixel update is branch free. Cycles of the other kernels change by less than 1 % [sim].

### D-59 `bar` waits for all live lanes of a warp (v6)
- **Bug (v3–v5):** a `bar` issued by the lowest-PC lanes alone put the warp at the barrier; lanes still in code at a higher PC then passed later barriers out of step (found with the parallel tile binning of the 3D demo: wrong lists in the ISA simulator and the RTL alike). SPEC section 5.4 says a barrier waits for every live thread.
- **Choice:** a lane that retires `bar` waits (it leaves the issue selection, `park_q`); when all live lanes of the warp wait, the warp is at the barrier and its lanes are free again; the block releases as before. ISA simulator and RTL implement the same rule; tb/test_core.py test_bar_divergent covers it.

### D-60 Scan-out at 60.1 Hz (v6)
- **Problem:** 640 × 480 VGA timing (800 × 525) at the 25.0 MHz pixel clock is 59.52 Hz, so the display can show at most 59.5 frames/s.
- **Choice:** the vertical back porch is 28 lines (VGA: 33): 800 × 520 at 25.0 MHz = 60.10 Hz. The pixel clock stays an integer divider of the core clock (75 MHz / 3). Monitors accept the shorter blanking.

### D-61 Two resident blocks: 16 warps in two halves (v6)
- **Choice:** the core has 16 warps; block b runs in half b % 2 with its own run bit, block number, barrier, completion, stack slots and 16 KB of shared memory. The controller keeps two blocks in flight. The half follows from the block number, so the ISA simulator still runs blocks in order and the per-thread traces compare.
- **Faults:** a fault halts its half; the other half runs on; the core reports the fault of the lower block number when nothing else runs, which is the fault the ISA simulator reports. No new block starts after a fault.
- **Area and timing:** the lane PCs and depths moved to block RAM (a block start marks warps fresh); the scheduler uses registered ready bits computed from next-cycle values, so no cycle is lost.
- **Measured [sim, 75 MHz timing]:** 3D frame −20 % against one resident block; mandelbrot −36 %, bitonic −19 % against v5; SGEMM 60 % of FP peak. Cost: 46,482 LEs (93 %) [synth].
- **Earlier estimate:** an experiment with one 128-thread raster block showed only −6.8 % on the frame; the real design overlaps all stages and block tails.

### D-62 Simulation at the board clock; kernels measured without scan-out (v6)
- **Choice:** sim_top runs the SDRAM controller and model with 75 MHz timing (ClkKhz 75000: row activate and precharge 2 cycles, refresh every 585 cycles) and the scan-out at 3 clocks per pixel. `mgpu.py run` switches the scan-out off.
- **Reason:** with two blocks the SDRAM sees more row switches, and 50 MHz timing in simulation underestimated memory-bound kernels by up to 20 %; the scan-out's reads (about 6 % of the SDRAM bandwidth) also slowed kernels on the board.

### D-63 Live view: the GPU packs the frame; one batched read per frame (v6)
- **Choice:** `mgpu.py live` adds a gfx_pack launch after the raster of each frame. The pack kernel has its own entry (gfx_pack_start) after the demo code in gfx.c: as a fifth case of the stage switch it changed the compiled code of the four demo stages, and the frame took 2.6 % more cycles on the board. It writes the frame as 4-bit palette levels, 8 pixels per word, to a ring of 60 buffers. The host sends 2 read commands together: the SHOWN register (1 word) first and the newest packed frame last.
- **Reason:** the JTAG UART takes about 100 ms per round trip and reads about 145 KB/s. The packed frame is 1/4 of the 16-bit frame (1/16 with `--half`). Measured on the board: writes of more than 256 words get no ack, more than 2 commands in flight stall the link, and a command that waits behind a reply of more than about 4,096 words stalls the link. At connect the host reads the ID register until the reply is in step, because a stopped host can leave reply bytes in the FIFO.

---

## Sources (read 2026-11-29)

- [S1] tiny-gpu README — https://github.com/adam-maj/tiny-gpu
- [S2] Tine et al., "Vortex: Extending the RISC-V ISA for GPGPU and 3D-Graphics", MICRO 2021, Tables 3–4, §3.2, §4.1 — https://arxiv.org/abs/2110.10857
- [S3] Collange, "Stack-less SIMT reconvergence at low cost", 2011 — https://hal.science/hal-00622654
- [S4] Collange, "Simty: generalized SIMT execution on RISC-V", CARRV 2017 — https://carrv.github.io/2017/papers/collange-simty-carrv2017.pdf
- [S5] Khairy et al., "SIMR: Single Instruction Multiple Request Processing" — https://mkhairy.github.io/Docs/SIMR.pdf
- [S6] Kalathingal et al., "SIMT-X", TACO 2020 — https://inria.hal.science/hal-02542333v1/file/Tino_SIMT-X_TACO20.pdf
- [S7] lowRISC Verilog Coding Style Guide — https://github.com/lowRISC/style-guides/blob/master/VerilogCodingStyle.md
- [S8] Berkeley HardFloat Release 1 (Verilog) and TestFloat — https://jhauser.us/arithmetic/HardFloat-1/doc/HardFloat-Verilog.html
- [S9] Intel MAX 10 Device Overview (10M50: 1,638 Kb M9K, 144 multipliers, 4 PLLs) — https://www.intel.com/content/www/us/en/docs/programmable/683658/current/device-maximum-resources.html
- [S10] ISSI IS42S16320D datasheet — https://faculty-web.msoe.edu/johnsontimoj/Common/FILES/IS42S16320D.pdf
- [S11] Intel community: "DE10 lite programmer hardware ... has only JTAG functionality" — https://community.altera.com/discussions/fpga-device/de10-communication-with-windows-pc/310955
- [S12] Terasic DE10-Lite schematic rev B1, sheets 2, 7, 12 — https://mil.ufl.edu/3701/docs/DE10/DE10-Lite_Schematic.pdf
- [S13] T. Verbeure, "Write Your Own C and Python Clients for Intel JTAG UART" — https://tomverbeure.github.io/2021/05/08/Write-Your-Own-C-and-Python-Clients-for-Intel-JTAG-UART-with-libjtag_atlantic.html
- [S14] NVIDIA Nsight: local memory statistics — https://docs.nvidia.com/gameworks/content/developertools/desktop/analysis/report/cudaexperiments/kernellevel/memorystatisticslocal.htm
- [S15] Ibex verification and co-simulation — https://ibex-core.readthedocs.io/en/latest/03_reference/verification.html
- [S16] riscv-arch-test CHANGELOG (ACT 4.0, 4.1) — https://github.com/riscv/riscv-arch-test/blob/main/CHANGELOG.md
- [S17] Sail RISC-V release 0.16 — https://github.com/riscv/sail-riscv/releases/tag/0.16
- [S18] Zhang, Zhu, Zhang, "A Permutation-based Page Interleaving Scheme to Reduce Row-Buffer Conflicts and Exploit Data Locality", MICRO-33, 2000, pp. 32–41 (read 2026-11-30) — https://doi.org/10.1145/360128.360134

NyuziProcessor was searched for its co-simulation method; no primary page was readable from this environment, so it changed no decision.
