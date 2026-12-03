# MGPU architecture

This document describes the MGPU hardware at the most recent tagged version.
Each version adds one feature. docs/vN.md gives the plan and the results of version N.
docs/SPEC.md is the specification of record.

Current version: **v4** (pipelined, multithreaded, RV32M, branch divergence, memory system, latency hiding).

## 1. System

```
 host PC ──USB Blaster (JTAG UART)──> host_if ──> bus decode ──┬──> IMEM (8 KB, write)
                                                               ├──> mgpu_ctrl
                                                               └──> mem_arb ──> sdram_ctrl ──> SDRAM 64 MB
                                                                       ^
 mgpu_ctrl ──block start──> mgpu_core ──> mgpu_lsu ──line requests────┘
                            mgpu_core <──instruction fetch── IMEM
```

| Block | File | Function |
|---|---|---|
| Host interface | rtl/soc/host_if.v | Decodes the WRITE and READ byte commands. Makes one 32-bit bus access per word. |
| Control | rtl/soc/mgpu_ctrl.v | Holds the launch registers. Gives blocks to the core. Counts events. |
| Core | rtl/core/mgpu_core.v | Runs the threads of one block. |
| Load-store unit | rtl/core/mgpu_lsu.v | Coalescer, L1 data cache, shared memory. |
| IMEM | rtl/common/ram_sdp.v | Holds the kernel code. The host writes it; the core reads it. |
| Memory arbiter | rtl/mem/mem_arb.v | Shares the SDRAM controller between the host and the core. Routes the responses in order. |
| SDRAM controller | rtl/mem/sdram_ctrl.v | Reads and writes 16-byte lines in the SDRAM. |

All blocks use one clock (`clk_i`). The SDRAM clock pin gets the same frequency from the PLL, with a phase shift.

## 2. Threads, warps and blocks

A block has 1 to 64 threads. Thread `tid` of a block runs in warp `tid / 8`, lane `tid % 8`.
A lane that has no thread (the last warp of a small block) is not active.

The core runs one block at a time. When all threads of the block run `exit`, the control block starts the next block.

## 3. Core

The warps share one 7-stage pipeline. One warp instruction can start in every cycle.

| Stage | Work |
|---|---|
| S | Select a ready warp in round-robin order (greedy-then-oldest as an option). Register the warp, its issue PC and its issue mask. |
| F | Read the instruction from IMEM. |
| D | Send the rs1 and rs2 addresses to the register file. |
| R | Select the operands. Register them. |
| X | ALU, branch compare, address adder, CSR read, faults. Start the multiply. Send loads, stores, fences and divides to the long-latency unit (LLU). |
| M | Finish the multiply. Other results wait here for one cycle. |
| W | Commit every instruction: write the next PC and (except loads and divides) rd. Make the warp ready again. |

A warp is ready when it has live threads, no instruction between S and W, no barrier wait, and no scoreboard wait.
One instruction between S and W per warp removes the hazards between ALU instructions and all control hazards. No forwarding and no branch prediction are necessary.

### 3.0 Scoreboard (v4)

A load or divide commits in W, but writes its register later. Each warp has one pending bit per register.
- A load or divide with rd ≠ x0 sets the bit when it leaves X.
- Its writeback writes the register and clears the bit.
- D copies the warp's bits in the cycle of the register read. R checks the registers that the instruction uses (rs1, rs2, rd). On a hazard, X replays the instruction, and the warp waits until exactly those registers are written.

### 3.1 Divergence (v2)

Each thread has its own PC and call depth. A warp has a registered issue PC and issue mask, which S reads.
In X, each lane computes its own next PC. When an instruction commits (W, or the LLU writeback), the core:
1. writes the next PC, the call depth and the live bit of each active lane;
2. in the next cycle, selects the warp's next issue PC and mask with a parallel min-key selector (`mgpu_minkey`).

Two selection schemes exist (parameter `Reconv`):

| Scheme | Eligible lanes | Key |
|---|---|---|
| MinSP-PC (`Reconv = 0`, default) | all live lanes | {15 − call depth, PC} |
| IPDOM (`Reconv = 1`) | live lanes of the top stack entry that are not at its reconvergence PC | PC |

The IPDOM reconvergence PCs come from a table that `tools/ipdom.py` computes from the ELF; the host writes it at 0x0100_0000.

### 3.2 Long instructions (v3, v4)

- A load, store or fence goes to the LSU (section 4). If the LSU front end cannot take it, it waits in a one-entry skid buffer (D-37).
- A divide uses 8 lane dividers in parallel (34 cycles).
- v5: an FP instruction with rounding (fadd, fsub, fmul, the fmadd family, fcvt) goes to the FPU (section 3.7). fdiv.s and fsqrt.s use the divider slot: the lane dividers hold the operands, and one shared FP divide unit runs the active lanes one after another (D-48).
- A divide that finds the dividers busy, a memory instruction that finds the skid buffer full, or an FP instruction that finds the FPU queue full is replayed: the warp keeps its PC and tries again later.

A finished load or divide result moves to the writeback buffer. The buffer writes the register file in the first cycle when W does not write it.
If the buffer waits one cycle, S inserts a bubble, which gives it a W slot 6 cycles later (D-39). So the register file needs only one write port.

### 3.3 Barrier (v3)

`bar` retires in W and sets the barrier bit of its warp. The warp is then not ready.
When every warp with live threads has its barrier bit set, all bits clear in the same cycle.

### 3.4 Register file

Each lane has 256 registers of 32 bits: 32 registers for each of 8 warps.
Two copies of this RAM give two read ports. Each copy is one M9K block. v5 adds a third copy for rs3 of the R4 FP instructions (D-46).
The RAMs start at zero, and the core never writes x0, so x0 always reads zero.

### 3.5 Lane datapath

Each lane has:
- an ALU with one adder (ADD, SUB, SLT, SLTU and the branch compare) and one shifter (SLL, SRL, SRA);
- a 33 × 33 signed multiplier on embedded multipliers (`mul`, `mulh`, `mulhsu`, `mulhu`);
- a radix-2 divider in the LLU (`div`, `divu`, `rem`, `remu`);
- an address adder (`rs1 + imm`) for loads, stores and `jalr` targets;
- the address map check and the translation to an SDRAM or shared-memory address;
- v5: the FP operations without rounding (fsgnj, fmin/fmax, compares, fclass), combinational in X.

### 3.6 Faults

The first fault stops the kernel. The core reports the cause, the PC and the thread slot.
The priority is: illegal instruction (v5: also an invalid `frm` with dynamic rounding, lowest such lane), `ecall`/`ebreak`, memory faults (lowest lane first; an AMO outside shared memory is a store access fault), fetch faults.

### 3.7 FPU (v5)

- X writes a whole warp FP instruction (3 operands × 8 lanes, the 8 resolved rounding modes and the control fields) into a 64-entry input queue in M9K (D-47).
- 4 FMA units (`mgpu_fma`, 6 stages) read the queue half a warp per cycle: lanes 0–3, then 4–7. They do the fused multiply-add family, fadd, fsub, fmul and the 4 converts.
- The results go to a 16-entry output queue in M9K and then, in order, to the writeback buffer. The writeback buffer takes a divider result first, then an LSU load, then an FPU result.
- `fflags` and `frm` are per thread (flip-flops). A result ORs its flags into `fflags` at writeback; simple FP operations do so in W. A CSR instruction on fflags, frm or fcsr waits until its warp has no FP instruction in flight (a counter per warp).
After a fault, the scheduler stops. The core waits until the pipeline, the LLU and the stores are done, then reports the fault.

## 4. Load-store unit (v3, v4)

The LSU front end runs one warp instruction at a time. It serves the shared-memory lanes first, then the SDRAM lanes.
v4: a load holds one of 4 slots. When the front end has sent all groups of a load, it takes the next instruction while the slot waits for its fills. A slot completes when all its reads are answered.

**Shared memory.** 16 KB in 8 banks of 4 bytes (bank = address bits [4:2]); each bank is 4 byte-wide M9K RAMs.
One pass per cycle. In each bank, the lowest pending lane is the leader.
A load pass serves every lane that reads its leader's word (broadcast). A store pass serves only the leaders.
Each pass after the first counts as one bank conflict.

**Coalescer and L1.** A group is the lowest pending SDRAM lane and all pending lanes in its 16-byte line. A group takes two cycles:
- G0: find the group; read the L1 tag and data RAMs.
- G1: compare the tag. A load hit gives the data to the group. A load miss sends a read request. A store merges the group into one masked line write, sends it, and updates L1 on a hit.

L1 is direct-mapped: 512 lines of 16 bytes (8 KB), write-through, no-write-allocate, update on a write hit.
The valid bits are flip-flops, so a launch or a `fence` clears them in one cycle.
The misses of one instruction go to SDRAM back to back. An in-order queue of 4 entries gives each response its lanes.
Stores are posted: a store instruction ends when SDRAM accepts its last line. Loads and stores use one in-order path to SDRAM, so a later load sees the new data.
One extractor turns line or bank data into lane values. A fill that arrives together with shared-pass data waits one cycle in a fill buffer.
A store marks the reads of its line that are still in flight "no fill": their data still goes to the older load, but not into L1.

**AMOs (v5).** Word AMOs on shared memory only. An AMO holds a slot like a load. A pass serves the lowest pending lane of each bank, reads the words, and in the next cycle writes the new words and gives the old ones to the lanes (2 cycles per pass, D-51). Lanes of a warp with one address apply in lane order.
**Front end (v5).** It takes the next instruction in the cycle in which the last shared pass gives its data (D-50).

## 5. Memory map and SDRAM

| Region | Address | Size | Backing |
|---|---|---|---|
| IMEM | 0x0000_0000 | 8 KB | M9K blocks |
| SHARED | 0x1000_0000 | 16 KB per core | M9K blocks (v3) |
| LOCAL | 0x2000_0000 | 256 B per thread | SDRAM 0x03F0_0000 and up, interleaved (D-23) |
| GLOBAL | 0x8000_0000 | 63 MB | SDRAM |

LOCAL interleave: word *w* of thread slot *t* is at `LOCAL_PHYS + (w × 64 + t) × 4`. So the same stack word of the 8 lanes of a warp is in two lines.

The SDRAM controller moves 16-byte lines (burst length 8 on the 16-bit bus).
It keeps one row open in each of the 4 banks and refreshes every 7.8 µs.
Bank = address bits [12:11] XOR the folded row bits (D-38), so arrays 8 KB × k apart fall into different banks.
The controller accepts the next request in the last beat of a burst. A row hit then follows 8 cycles after the previous command, so the data bursts are back to back.

## 5a. VGA scan-out (v5)

`vga_scan` shows a 320 × 240 framebuffer of 16-bit pixels {4'b0, R, G, B} in SDRAM at 640 × 480, each pixel doubled in both directions. The pixel rate is 25.0 MHz (a pixel enable every 2 cycles of the 50 MHz clock; D-52). A line buffer (M9K) holds two source rows; each row is read in the 2 display lines before it, as a client of the SDRAM arbiter. Control registers: 0x030 enable, 0x034 framebuffer address (taken at the start of each frame, so a change shows at the next frame), 0x038 frame count.

## 6. Host interface

The host sends bytes through the JTAG UART. Two commands exist:

| Command | Bytes from the host | Reply |
|---|---|---|
| WRITE | `W`, address (4), count (2), count words (4 each) | `0x06` |
| READ | `R`, address (4), count (2) | count words (4 each) |

All values are little-endian. Region 0xF000_0000 holds the control registers (docs/SPEC.md §8).

## 7. Performance counters

The counters are 40 bits wide. They count while a kernel runs.

| Index | Counter |
|---|---|
| 0 | cycles |
| 1 | warp instructions |
| 2 | sum of active lanes |
| 3 | cycles with memory or divide work in progress (LSU, skid buffer or dividers busy) |
| 4 | SDRAM bytes read |
| 5 | SDRAM bytes written |
| 6 | blocks done |
| 7 | no-issue cycles: a warp waits for a memory or divide result, the skid buffer or the dividers (`mem`; v4: also scoreboard waits) |
| 8 | no-issue cycles: warps wait for their own instruction (`dep`) |
| 9 | no-issue cycles: bubble for an LLU write (`wb`) |
| 10 | no-issue cycles: no live warp (`idle`) |
| 11 | replayed instructions |
| 12 | L1 load hits (line groups) |
| 13 | L1 load misses (line groups) |
| 14 | SDRAM requests from the core |
| 15 | shared-memory bank conflicts (extra passes) |
| 16 | no-issue cycles: warps wait at a barrier (`bar`) |
| 17 | cycles with the FPU busy (v5) |

While a block runs, each cycle either issues a warp instruction or adds 1 to exactly one of counters 7 to 10 and 16. The one or two dispatch cycles between blocks count only as cycles.
