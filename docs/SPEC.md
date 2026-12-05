# MGPU: Micro SIMT GPU — Specification of record

Revision 1, 2026-11-29. Base: docs/SPEC_ORIGINAL.md (2026-11-28, @Nic).

Change marks: **[Δ D-xx]** points to docs/DECISIONS.md. **[Δ Ex/Gx/Rx]** points to docs/AUDIT.md.
Text without a mark is unchanged from the original.
Sections that did not change (motivation, curriculum, career packaging) stay in SPEC_ORIGINAL.md.

---

## 1. Summary

MGPU **[Δ D-01]** is a small SIMT GPU on the Terasic DE10-Lite (MAX 10 10M50DAF484C7G).
It has a pipelined core with 8 warps of 8 threads (v6: 16 warps, two resident blocks), hardware branch divergence, a coalescing L1 cache, banked shared memory and an FP32 unit.
It runs C kernels compiled by stock RISC-V GCC and renders 3D graphics to the VGA port.
It is built as a ladder of seven versions (v0–v6). Each version has a measured before/after number.

## 2. Comparison targets

| Design | What it is | Limits that matter here |
|---|---|---|
| tiny-gpu (13.8k stars on 2026-11-29) **[Δ E10]** | Teaching GPU: custom ISA (README says 11 instructions, lists 10), 16-bit instructions, 8-bit data, 256-entry memories, one block per core | No pipelining, no divergence, cache WIP, no coalescing, no shared memory, no barriers; kernels are a 1×8 add and a 2×2 matmul; no published cycle counts |
| Vortex (MICRO 2021) | RISC-V GPGPU, OpenCL, graphics, texture units | 16,981–37,857 LUTs per core across 4W-4T … 4W-8T configurations (paper Table 3; family not stated for that table). 1 core = 13 % of an Arria 10 (Table 4) **[Δ E6]** |

MGPU must beat: (1) tiny-gpu ported to the DE10-Lite, in cycles at a stated LE cost; (2) a scalar RV32IM core replicated to the same LE budget, in throughput per LE; (3) Vortex per-core area for comparable features, with the unit caveat (LUT/ALM ≠ MAX 10 LE).

## 3. Configuration (final, v6)

| Parameter | Value |
|---|---|
| Cores (SMs) | 1; v6: two cores do not fit (one core 42 k LEs), two resident blocks instead **[Δ D-61]** |
| Warps × threads per warp | 8 × 8 = 64 threads per block; v6: 16 warps, two resident blocks (128 threads) **[Δ D-61]** |
| Registers | 32 × 32-bit per thread (integer and FP share them) |
| Instruction memory | 8 KB on-chip, loaded by the host |
| Shared memory | 16 KB per block, 8 banks of 4 bytes; v6: 2 × 16 KB per core **[Δ D-61]** |
| L1 data cache | 8 KB, 16-byte lines, write-through, no-write-allocate **[Δ D-20]** |
| Global memory | 64 MB SDRAM, 16-bit, on the core clock **[Δ D-05]** |
| Target clock | 75 MHz; v1–v5 50 MHz; v6: 75 MHz met **[Δ D-57]** |
| SDRAM peak | 2 B × f_core = 100 MB/s at 50 MHz, 150 MB/s at 75 MHz **[Δ G11]** |
| Peak FP32 | 4 FMA × 2 FLOP × f_core = 0.6 GFLOPS at 75 MHz (FP issues over 2 cycles) |
| Peak integer | 8 lane-ops per cycle |

## 4. Instruction set

### 4.1 Base **[Δ D-15, E5]**
- Compiler flags: `-march=rv32im_zicsr_zaamo_zfinx -mabi=ilp32` (v5). Earlier versions use the subset they implement (v0: `rv32i_zicsr`; v1–v4: `rv32im_zicsr`).
- RV32I, RV32M (v1), Zfinx (v5), Zaamo `.w` AMOs on SHARED only (v5). LR/SC are not implemented.
- Zicsr: `csrrs rd, csr, x0` reads (`csrr`) of the CSRs in §4.2 and the FP CSRs. Other CSR accesses are illegal.
- `fence` invalidates L1 and drains stores **[Δ D-20]**. `fence.i` is a no-op (IMEM changes only between launches).
- Little-endian. Misaligned accesses fault **[Δ D-16]**.

### 4.2 SIMT extension **[Δ D-14, G2]**

| CSR | Name | Value |
|---|---|---|
| 0xCC0 | `tid` | thread index in the block |
| 0xCC1 | `bid` | block index in the grid |
| 0xCC2 | `bdim` | threads per block (1–64) |
| 0xCC3 | `gdim` | blocks per grid |
| 0xCC4 | `argp` | kernel argument pointer |
| 0xCC5 | `lane` | lane number (0–7) |
| 0xCC6 | `warp` | warp number in the core (0–7; v6: 0–15) |
| 0xCC7 | `core` | core number |
| 0xCC8 | `sp0` | initial stack pointer of this thread **[Δ D-18a]** |

Indices are 1-D (user decision). mgpu.h gives 2-D helpers for power-of-two shapes.

| Instruction | Encoding (custom-0, opcode 0x0B, R-type, funct7 = 0) | Semantics |
|---|---|---|
| `exit` | funct3 = 0, rd = rs1 = rs2 = 0 | The active threads end. |
| `bar` | funct3 = 1, rd = rs1 = rs2 = 0 | Block-wide barrier (§5.4). v3 onwards. |

### 4.3 Exceptions **[Δ D-16, G3]**
Illegal instruction, misaligned fetch/load/store, access fault, `ecall`, `ebreak` and, in v0 only, a divergent branch end the kernel.
The core latches the first cause, PC and thread slot. The host reads them from the status registers.

### 4.4 Address map **[Δ D-13, G1]**

| Region | Base | Size | Access |
|---|---|---|---|
| IMEM | 0x0000_0000 | 8 KB | fetch only (host writes) |
| SHARED | 0x1000_0000 | 16 KB | per block, v3 onwards (v6: 2 × 16 KB per core) **[Δ D-61]** |
| LOCAL | 0x2000_0000 | 256 B per resident thread | per-thread stacks; interleaved from v3 **[Δ D-23]** |
| GLOBAL | 0x8000_0000 | 64 MB | SDRAM |

### 4.5 Programming model **[Δ D-18, G4]**
- crt0 sets `sp = sp0`, `a0 = argp`, clears s0–s11, calls the kernel, then runs `exit` **[Δ D-18 revised]**.
- GLOBAL bytes 0x83F0_0000–0x83FF_FFFF back the LOCAL window. Kernels use GLOBAL below 0x83F0_0000.
- `slot = core × 64 + warp × 8 + lane` (v6: one core, warp 0–15, so slot 0–127).
- mgpu.h gives `tid()`, `bid()`, `bdim()`, `gdim()`, `barrier()`, `__shared__` and `MGPU_KERNEL`.

### 4.6 FP (v5) **[Δ D-17, G6]**
Full Zfinx single precision. Five rounding modes plus dynamic. Per-thread `fflags`. Subnormals supported. Tininess after rounding. Canonical NaN 0x7FC00000.
An invalid `frm` with dynamic rounding is an illegal instruction of the lowest such lane. `fflags`, `frm` and `fcsr` are the only writable CSRs; they start at 0 for each block. rs3 comes from a third register-file port **[Δ D-46]**. v5 kernels treat s1–s11 as caller-saved **[Δ D-49]**.

## 5. Microarchitecture

### 5.1 Pipeline (v1 onwards)
1. **Schedule.** Pick a ready warp one cycle ahead and register the pick **[Δ D-09, R4]**. Round-robin in v1. v4 builds greedy-then-oldest as an option; round-robin stays the default because it measured faster with the barrel rule **[Δ D-45]**. v6 removes the option **[Δ D-54]**.
2. **Fetch.** Read the instruction at the warp's stored PC from IMEM.
3. **Decode.**
4. **Register read.** Two M9K copies per lane (two read ports) **[Δ D-07]**. R4 FP reads rs3 in a second cycle **[Δ D-12, E2]**.
5. **Execute.** ALU (1 cycle), multiplier (3 stages on DSP blocks), FMA (4–5 stages), divide/sqrt (iterative), load/store to the coalescer.
6. **Writeback.** One write port per lane **[Δ D-11, E1]**. Fixed-latency results reserve their slot at issue. Variable-latency results queue and take free slots.

**Hazards [Δ D-10, E3].** v1–v3: one instruction in flight per warp. v4: per-warp register scoreboard; every instruction commits in W, and a load or divide writes its register later **[Δ D-42, D-43]**. The LSU holds up to 4 load instructions waiting for data **[Δ D-44]**.

**v6 timing [Δ D-57].** R decodes once and X uses registered control bits; the ready bits of the scheduler are registered (from next-cycle values); long instructions start from registered fault terms; every memory instruction passes the skid buffer; the fault priority is in M; the FPU has an input register; the multiplier adds its partial products in M; the SDRAM arbiter registers requests and responses. The core runs at 75 MHz.
IPC can reach 1 only when enough warps are ready to cover the issue-to-writeback depth.

### 5.2 Divergence **[Δ D-08, R2]**
Each thread has a PC and a 4-bit call-depth counter.
Each cycle the warp issues the instruction of the threads with the smallest key {15 − depth, PC}. This is MinSP-PC (Collange).
`jal`/`jalr` with rd ∈ {x1, x5} increment the depth. `jalr` with rs1 ∈ {x1, x5} and rd = x0 decrement it.
Writeback computes the next key and mask per warp, off the fetch path.
v2 also builds an IPDOM stack variant (parameter `Reconv = 1`). Its reconvergence PCs come from a side table that the ELF post-pass makes **[Δ D-22, G8]**. A stack entry holds {mask, reconvergence pc}; the lowest-PC lanes of the top entry issue **[Δ D-22a]**. The host writes the table at 0x0100_0000. v6 removes the IPDOM variant and its table; MinSP-PC is the only scheme **[Δ D-54]**.
Intra-warp spin locks are not supported by either scheme **[Δ R3]**.

### 5.3 Memory system
- **Coalescer.** Groups the active lanes' addresses by 16-byte line. Issues one request per distinct line.
- **Shared memory.** 8 banks, bank = addr[4:2]. Same word: broadcast. Different words in one bank: serialized and counted. Same-address AMOs: serialized **[Δ D-21, G10]**.
- **L1.** Direct-mapped in v3. 2–4 outstanding misses in v4. 2-way in v6 if it pays; it does not pay, so v6 keeps the direct-mapped L1 (docs/v6.md section 8). Write-through, no-write-allocate, update on hit. Invalidated at launch and by `fence` **[Δ D-20, G5]**.
- **LOCAL window.** Interleaved per-thread stacks from v3 **[Δ D-23, R1]**.
- **SDRAM controller.** BL = 8, open-row policy, overlapped requests, -7-grade timing rounded up to cycles **[Δ D-05, G16]**. Refresh first; the host, the core and the VGA scan-out share the controller round-robin **[Δ D-52]**. From v3 the next request is accepted in the last beat of a burst, so row hits stream at one line per 8 cycles; bank = address bits [12:11] XOR the folded row bits **[Δ D-38, D-40]**.
- **Load-store unit (v3).** One warp instruction at a time (blocking). Shared lanes first, then one 16-byte line group per 2 cycles. Stores are posted. A one-entry skid buffer holds the next memory instruction **[Δ D-37]**. Results write back in the first free W slot **[Δ D-39]**.

### 5.4 Barrier and exit **[Δ D-19, G7]**
`bar` blocks a warp until every warp with live threads in the block reaches a `bar`. Exited threads do not count.
A warp whose live threads are not all at the same `bar` is a program error. v6: a thread that executes `bar` waits until every live thread of its warp has executed a `bar`; then the warp is at the barrier **[Δ D-59]**.

## 6. Host interface and dispatch **[Δ D-03, E4]**

Transport: Intel JTAG UART (`alt_jtag_atlantic`) over the USB Blaster. Simulation: a cocotb byte driver.

Protocol (all values little-endian):

| Command | Bytes sent | Reply |
|---|---|---|
| WRITE | `0x57`, addr[4], count[2], count × data[4] | `0x06` |
| READ | `0x52`, addr[4], count[2] | count × data[4] |

Host addresses: 0x0000_0000 IMEM, 0x8000_0000 SDRAM, 0xF000_0000 control and status registers (§8).
The host writes `entry`, `argp`, `bdim`, `gdim`, then writes 1 to `launch`. It polls `status` until done or error.
The dispatcher gives one block of up to 64 threads to each core and the next block when one finishes. v6: two blocks are resident in the core, block b in half b % 2 of the warps; a fault reports the lowest faulting block **[Δ D-61]**.
v6 launch queue: the controller can also run a list of 16-byte commands from SDRAM (LAUNCH, SHOW, JUMP, END) without the host; registers QADDR 0x040, QCTRL 0x044, SHOWN 0x048 **[Δ D-56]**.

## 7. Graphics
As in the original spec, with these additions:
- Pixel clock 25.0 MHz: a pixel enable every 2 cycles of the 50 MHz core clock, so the scan-out needs no second clock domain (59.5 Hz; monitors accept it) **[Δ D-52]**. v6: every 3 cycles of 75 MHz, 520 lines per frame: 60.1 Hz **[Δ D-60]**.
- Binning counts triangles per 16 × 16 tile with shared-memory atomics, then builds the tile lists with a prefix scan **[Δ G14]**. One warp writes the lists, so their order (which decides depth ties) does not depend on timing **[Δ D-53]**.
- The rasterizer uses integer edge functions on vertices snapped to 1/16 pixel, and fixed-point depth and intensity **[Δ D-53]**.

## 8. Performance counters and status **[Δ D-25, G13]**

All counters are 40 bits, readable at 0xF000_0100 onwards.
Counters: cycles, warp-instructions issued, active-lane sum, L1 hits, L1 misses, coalesced transactions, bank conflicts, DRAM bytes read, DRAM bytes written, and stall cycles by cause. L1 hits and misses count load line groups; transactions count the core's SDRAM requests; a bank conflict is one shared pass after the first **[Δ v3]**.

A cycle with no issue has exactly one stall cause. The first true cause in this list wins:
1. `mem` — a live warp waits for a memory response.
2. `dep` — a live warp waits for its own earlier instruction (barrel rule or scoreboard).
3. `wb` — an instruction is ready but its writeback slot is taken.
4. `bar` — a live warp waits at a barrier.
5. `fetch` — a ready warp exists but fetch is busy.
6. `idle` — no live warp (block tail or dispatch gap).

## 9. FPGA resource budget
Unchanged estimates (SPEC_ORIGINAL.md). Each version replaces estimates with Quartus numbers labeled `synth`.
10M50 totals: 49,760 LEs (Quartus device data), 182 M9K, 144 18×18 multipliers, 4 PLLs.

## 10. Optimization ladder

| Version | Adds | Key measurement | Target |
|---|---|---|---|
| v0 Functional | Multi-cycle core, one warp instruction at a time, RV32I, divergence aborts, uncached SDRAM **[Δ D-26]** | Cycles per warp-instruction; LEs | ~6 cycles/instr on ALU code; correct on all ALU tests |
| v1 Pipelined + multithreaded | 6-stage pipeline, round-robin over 8 warps, RV32M | IPC on ALU-bound kernels | ≥ 0.9 IPC; ≥ 5× v0 |
| v2 Divergence | MinSP-PC; then IPDOM-stack variant | SIMT efficiency on Mandelbrot and bitonic sort; LEs of each scheme | Both correct; cheaper one within 5 % efficiency |
| v3 Memory system | Coalescer, L1, banked shared memory, `bar`, interleaved stacks | % of SDRAM peak on SAXPY; tiled vs naive SGEMM (integer); bank-conflict rate with/without padding | ≥ 70 % of peak; ≥ 3× tiled speedup |
| v4 Latency hiding | Scoreboards, 2–4 outstanding misses, greedy-then-oldest | Stall breakdown; IPC on memory-bound kernels; IPC vs warps (1–8) | ≥ 1.5× v3 on memory-bound kernels |
| v5 FP32 + atomics + graphics | Zfinx FMA, shared-memory AMOs, rendering kernels | SGEMM % of FP peak; histogram throughput; frames/s | ≥ 60 % of FP peak; 3D demo ≥ 30 fps |
| v6 Scale and close timing | Second core or trimmed dual core, 2-way L1 if it pays, 75 MHz | Area, Fmax, performance per LE vs baselines | ≥ 4× the iso-area scalar core on data-parallel kernels |

Integer SGEMM is used in v3–v4; FP SGEMM from v5 **[Δ E7]**.
Results against these targets: docs/vN.md, exit-gate sections. v6 replaced its row with the targets of docs/v6.md section 1 (owner direction, 2026-12-03); the iso-area target of this row is measured in docs/v6.md section 9.6 (missed).

## 11. Verification **[Δ D-24, D-29]**

| Level | What | Done when |
|---|---|---|
| ISA simulator (Python) | Executes the MGPU ISA warp by warp with the same MinSP-PC rule; emits a per-thread trace of register writes and stores | Runs every kernel; matches NumPy |
| Unit tests | cocotb + Verilator, randomized, seed recorded | All pass for every recorded seed |
| Core trace tests | RTL retire port vs ISA simulator, per thread in program order; AMO results via final memory **[Δ G17]** | Zero mismatches on all kernels |
| ISA compliance | riscv-arch-test ACT 4 self-checking tests, all resident threads **[Δ W4]** | All pass for the implemented extensions |
| Formal | SymbiYosys immediate assertions; `prove` where inductive **[Δ W1]** | All properties pass |
| Lint | `verilator --lint-only -Wall` | Zero warnings |
| FMA | TestFloat vectors from SoftFloat 3e RISCV **[Δ E8]** | Bit-exact on 10⁶ triples incl. subnormals and NaNs |
| FPGA | Board run over JTAG UART | Bit-identical to sim; counters within 1 % |

## 12. Benchmarks **[Δ D-28, G12]**

| Kernel | Stresses | Board size | Sim size |
|---|---|---|---|
| SAXPY | Coalescing, DRAM bandwidth | 1M | 4K |
| Reduction | Barriers, bank conflicts | 1M | 4K |
| Prefix scan | Barriers, shared memory | 256K | 2K |
| SGEMM naive / tiled | FMA, shared-memory reuse | 256×256 | 32×32 |
| Histogram (256 bins) | Shared-memory atomics | 1M | 4K |
| 3×3 convolution | Cache locality | 320×240 | 64×48 |
| Bitonic sort | Divergence + barriers | 64K | 1K |
| Mandelbrot | Divergence | 320×240, 256 it. | 64×48, 64 it. |
| 3D render | Everything | ~1,000 triangles | ~50 triangles |
| tiny-gpu matadd / matmul | Like-for-like | 1×256, 16×16 | same |

Every number carries a source label: `sim`, `synth`, `board` or `estimate`.

## 13. Exit gates

Each version records every gate with its result and the cause of a miss (docs/vN.md).
- [x] **v0:** ISA simulator runs integer SAXPY and matmul; v0 RTL trace matches it; RV32I arch tests pass; first LE count (`synth`). Met.
- [x] **v1:** RV32IM arch tests pass on every thread; IPC ≥ 0.9 on an ALU-bound kernel; Quartus Fmax ≥ 50 MHz; board run at ≥ 50 MHz (owner). Met (IPC 0.980; the 5× ladder target missed at 3.95×, cause in docs/v1.md).
- [x] **v2:** Mandelbrot and bitonic sort correct; SIMT efficiency and LEs for MinSP-PC and IPDOM. Met.
- [x] **v3:** SAXPY ≥ 70 % of SDRAM peak; tiled SGEMM ≥ 3× naive; bank-conflict plot. Met (73.1 %, 3.22×).
- [x] **v4:** IPC-vs-warps curve; stall breakdown in README. Met (the 1.5× ladder target missed for 5 of 6 kernels, cause in docs/v4.md).
- [x] **v5:** FMA bit-exact; SGEMM % of FP peak; 3D demo on VGA (owner). FMA bit-exact; SGEMM 54.5 % (60 % missed, cause in docs/v5.md); the scan-out runs on the board (frame counter; `mgpu.py snap` reads the shown frame), not yet seen on a monitor.
- [x] **v6:** PPA table; per-feature speedup chart. Met (docs/v6.md section 9.4, docs/plots/speedup.png); the v6 targets and gates: docs/v6.md section 9.5.

## 14. Toolchain **[Δ D-04, D-31]**

| Tool | Version | Use |
|---|---|---|
| Verilator | 5.055 | Simulation, lint |
| cocotb | 2.1 | Testbenches |
| Yosys / SymbiYosys | 0.71 | Fast synthesis, formal |
| Quartus Prime Lite | 25.1std | DE10-Lite build, timing |
| RISC-V GCC (xPack) | 15.2.0 | Kernels |
| Sail RISC-V | 0.16 | Arch-test expected values |
| Python | 3.12 + NumPy | ISA simulator, host, plots |

CI (GitHub Actions) runs everything except Quartus on every push.

## 15. HDL rules **[Δ D-02, D-06]**
Verilog-2005 only, `.v` files, one module per file.
lowRISC naming adapted: `_i/_o/_q/_d/_n`, `clk_i`, `rst_ni` (asynchronous, active low, synchronized release).
Constants in `rtl/common/mgpu_defs.vh`. Formal properties as immediate assertions inside `` `ifdef FORMAL ``.
Every module starts with a header: purpose, ports, latency, assumptions.

## 16. Risk register
Original risks stay (SPEC_ORIGINAL.md). Added: R1 stack coalescing, R2 function layout, R3 spin-lock livelock, R4 fetch timing, R5 v3 bandwidth, R6 block tail, R7 tool drift, R8 IMEM size, R9 reset fan-out (docs/AUDIT.md §3).
