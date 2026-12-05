# MGPU architecture

This document describes the MGPU hardware at the final version, v6.
Each version adds one feature. docs/vN.md gives the plan and the results of version N; the tags v0–v5 keep the earlier designs.
docs/SPEC.md is the specification of record.

Current version: **v6** (pipelined, multithreaded, RV32IM, Zfinx FP32, shared-memory atomics, branch divergence, memory system, latency hiding, two resident blocks, launch queue, VGA scan-out; 75 MHz).

The diagrams show the v6 RTL. They use one colour key, after the block diagrams of tiny-gpu, Vortex and eGPU: control (orange), compute (yellow), on-chip memory (green), global-memory access (blue), off-chip memory (red), host and board (grey). Arrows show the direction of the data; the numbers on the arbiter wires are client numbers. `py -3 tools/diagrams.py` draws them again (matplotlib).

![MGPU v6 microarchitecture](images/micro.svg)

The whole machine: the board on the left; on the right the core, one dashed region per pipeline stage (sections 3 and 3.0–3.7), the long instructions (3.2, 4), the writeback buffer, and the commit path through the lane state and `mgpu_minkey` back to the warp table (3.1). The sections below show each part in more detail.

## 1. System

![MGPU v6 system on the DE10-Lite](images/system.svg)

| Block | File | Function |
|---|---|---|
| Host interface | rtl/soc/host_if.v | Decodes the WRITE and READ byte commands. Makes one 32-bit bus access per word. |
| Control | rtl/soc/mgpu_ctrl.v | Holds the launch registers. Gives blocks to the core, two at a time. Counts events. Runs the launch queue. |
| Core | rtl/core/mgpu_core.v | Runs the threads of two resident blocks. |
| Load-store unit | rtl/core/mgpu_lsu.v | Coalescer, L1 data cache, shared memory, shared-memory atomics. |
| FPU | rtl/core/mgpu_fpu.v, mgpu_fma.v, mgpu_fpsimple.v | FP32 operations (Zfinx). |
| Divider | rtl/core/mgpu_divsq.v | Integer divide and remainder, FP divide and square root, one lane after the other. |
| IMEM | rtl/common/ram_sdp.v | Holds the kernel code. The host writes it; the core reads it. |
| Memory arbiter | rtl/mem/mem_arb.v | Shares the SDRAM controller between 4 clients: host, core, scan-out, launch queue. Routes the responses in order. |
| SDRAM controller | rtl/mem/sdram_ctrl.v | Reads and writes 16-byte lines in the SDRAM. |
| Scan-out | rtl/soc/vga_scan.v | Shows a 320 × 240 framebuffer on the VGA port. |

All blocks use one clock (`clk_i`, 75 MHz on the board). The SDRAM clock pin gets the same frequency from the PLL, with a phase shift.

## 2. Threads, warps and blocks

A block has 1 to 64 threads. Thread `tid` of a block runs in warp `tid / 8` of its half, lane `tid % 8`.
A lane that has no thread (the last warp of a small block) is not active.

The core has 16 warps in two halves of 8 (D-61). Block b runs in half b % 2. Each half has its own block number, barrier, completion, stack slots and 16 KB of shared memory.
The controller keeps two blocks in flight: when the block of one half ends, the next block starts in that half while the other half runs on.
The thread slot is `warp × 8 + lane` (0–127); the `warp` CSR gives the warp number in the core (0–15).

![Threads, warps and blocks](images/simt.svg)

## 3. Core

The warps share one 7-stage pipeline. One warp instruction can start in every cycle.

![mgpu_core pipeline](images/core.svg)

| Stage | Work |
|---|---|
| S | Select a ready warp in round-robin order from registered ready bits. Register the warp, its issue PC and its issue mask. |
| F | Read the instruction from IMEM. |
| D | Send the rs1 and rs2 addresses to the register file. |
| R | Select the operands and decode the instruction. Register both; X uses only registered control bits (D-57). |
| X | ALU, branch compare, address adder, CSR read, fault checks. Start the multiply. Send loads, stores, fences and AMOs to the skid buffer, divides to the divider, long FP instructions to the FPU. |
| M | Finish the multiply. Select the fault with the highest priority. |
| W | Commit every instruction: write the next PC and (except loads, AMOs, divides and long FP instructions) rd. Make the warp ready again. |

A warp is ready when it has live threads, no instruction between S and W, no barrier wait, and no scoreboard wait.
One instruction between S and W per warp removes the hazards between ALU instructions and all control hazards. No forwarding and no branch prediction are necessary.
The scheduler computes the ready bits of the next cycle and registers them, so S does not wait for the logic of the current cycle (75 MHz timing, D-57, D-61).

### 3.0 Scoreboard (v4)

A load, AMO, divide or long FP instruction commits in W, but writes its register later. Each warp has one pending bit per register.
- Such an instruction with rd ≠ x0 sets the bit when it starts (in M, one cycle after X).
- Its writeback writes the register and clears the bit.
- D copies the warp's bits in the cycle of the register read. R checks the registers that the instruction uses (rs1, rs2, rs3, rd). On a hazard, X replays the instruction, and the warp waits until exactly those registers are written.

### 3.1 Divergence (v2, MinSP-PC)

Each thread has its own PC and call depth, in block RAM (v6). A warp has a registered issue PC and issue mask, which S reads.
In X, each lane computes its own next PC. When an instruction commits (W, or a later writeback), the core:
1. writes the next PC, the call depth and the live bit of each active lane;
2. in the 2 cycles after W, selects the warp's next issue PC and mask with a parallel min-key selector (`mgpu_minkey`): over all live lanes, the key is {15 − call depth, PC}, and the lanes with the smallest key issue.

`jal`/`jalr` with rd ∈ {x1, x5} increment the depth; `jalr` with rs1 ∈ {x1, x5} and rd = x0 decrements it.
v2–v5 also had an IPDOM stack variant (parameter `Reconv`). v6 removes it: both schemes measured within 1 % (D-54).
Kernels build with `-fno-reorder-blocks`, so GCC keeps branch bodies in source order and the lowest-PC rule keeps the lanes together (D-58).

![Branch divergence with MinSP-PC](images/divergence.svg)

### 3.2 Long instructions (v3–v6)

- A load, store, fence or AMO goes through a one-entry skid buffer to the LSU (section 4) (D-37; v6: every memory instruction passes the skid buffer).
- One divider (`mgpu_divsq`) serves all lanes and all divide instructions: `div`, `divu`, `rem`, `remu`, `fdiv.s`, `fsqrt.s` (D-55). A start copies the operands of all lanes into two rotating registers. The unit then runs the lanes one after the other: about 35 cycles per active lane; an inactive lane takes one cycle.
- An FP instruction with rounding (fadd, fsub, fmul, the fmadd family, fcvt) goes to the FPU (section 3.7).
- A divide that finds the divider busy, a memory instruction that finds the skid buffer full, or an FP instruction that finds the FPU queue full is replayed: the warp keeps its PC and tries again later.

A finished load, divide or FP result moves to the writeback buffer. The buffer writes the register file in the first cycle when W does not write it. The order of priority is: divider, then LSU, then FPU.
If the buffer waits one cycle, S inserts a bubble, which gives it a W slot 6 cycles later (D-39). So the register file needs only one write port.

### 3.3 Barrier (v3, v6)

A lane that retires `bar` waits: it leaves the issue selection (D-59).
When all live lanes of a warp wait, the warp is at the barrier.
When every warp of a half with live threads is at the barrier, the barrier of that half releases all its warps in the same cycle.

### 3.4 Register file

Each lane has 512 registers of 32 bits: 32 registers for each of 16 warps.
Three copies of this RAM give three read ports (rs1, rs2 and rs3 of the R4 FP instructions; D-07, D-46). Each copy is 2 M9K blocks per lane (v5 with 8 warps: one).
The RAMs start at zero, and the core never writes x0, so x0 always reads zero.

### 3.5 Lane datapath

Each lane has:
- an ALU with one adder (ADD, SUB, SLT, SLTU and the branch compare) and one shifter (SLL, SRL, SRA);
- a 33 × 33 signed multiplier on embedded multipliers (`mul`, `mulh`, `mulhsu`, `mulhu`); v6 adds its partial products in M;
- an address adder (`rs1 + imm`) for loads, stores and `jalr` targets;
- the address map check and the translation to an SDRAM or shared-memory address;
- the FP operations without rounding (fsgnj, fmin/fmax, compares, fclass), combinational in X (v5).

### 3.6 Faults

A fault stops its half; the other half runs on, and no new block starts.
When the core is empty, it reports the fault of the lower block number: the cause, the PC, the thread slot and the block. This is the fault that the ISA simulator reports (D-61).
The priority is: illegal instruction (also an invalid `frm` with dynamic rounding, lowest such lane), `ecall`/`ebreak`, memory faults (lowest lane first; an AMO outside shared memory is a store access fault), fetch faults.
Long instructions start from short fault checks that formal verification proves equal to the full checks (v6 timing).

### 3.7 FPU (v5)

- X writes a whole warp FP instruction (3 operands × 8 lanes, the 8 resolved rounding modes and the control fields) through an input register into a 64-entry input queue in M9K (D-47).
- 4 FMA units (`mgpu_fma`, 6 stages) read the queue half a warp per cycle: lanes 0–3, then 4–7. They do the fused multiply-add family, fadd, fsub, fmul and the 4 converts.
- The results go to a 16-entry output queue in M9K and then, in order, to the writeback buffer.
- `fflags` and `frm` are per thread (flip-flops). A result ORs its flags into `fflags` at writeback; simple FP operations do so in W. A CSR instruction on fflags, frm or fcsr waits until its warp has no FP instruction in flight (a counter per warp).

## 4. Load-store unit (v3–v6)

The LSU front end runs one warp instruction at a time. It serves the shared-memory lanes first, then the SDRAM lanes.
A load holds one of 4 slots (v4). When the front end has sent all groups of a load, it takes the next instruction while the slot waits for its fills. A slot completes when all its reads are answered.

![mgpu_lsu](images/lsu.svg)

**Shared memory.** 2 × 16 KB: address bit 14 selects the half of the warp's block (v6). 8 banks of 4 bytes (bank = address bits [4:2]); each bank is 4 byte-wide M9K RAMs.
One pass per cycle; the data of a load pass comes one cycle later. In each bank, the lowest pending lane is the leader.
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
| SHARED | 0x1000_0000 | 16 KB per block (2 × 16 KB per core) | M9K blocks |
| LOCAL | 0x2000_0000 | 256 B per thread slot (128 slots) | SDRAM 0x03F0_0000 and up, interleaved (D-23) |
| GLOBAL | 0x8000_0000 | 63 MB | SDRAM |

LOCAL interleave: word *w* of thread slot *t* is at `LOCAL_PHYS + (w × 128 + t) × 4`. So the same stack word of the 8 lanes of a warp is in two lines.

The SDRAM controller moves 16-byte lines (burst length 8 on the 16-bit bus), with CL2 and the -7-grade timing at 75 MHz.
It keeps one row open in each of the 4 banks and refreshes every 7.8 µs.
Bank = address bits [12:11] XOR the folded row bits (D-38), so arrays 8 KB × k apart fall into different banks.
The controller accepts the next request in the last beat of a burst. A row hit then follows 8 cycles after the previous command, so the data bursts are back to back.
The arbiter registers the requests and the responses (one cycle each, v6 timing).

## 5a. VGA scan-out (v5, v6)

`vga_scan` shows a 320 × 240 framebuffer of 16-bit pixels {4'b0, R, G, B} in SDRAM at 640 × 480, each pixel doubled in both directions. The pixel rate is 25.0 MHz: a pixel enable every 3 cycles of the 75 MHz clock (v5: 2 cycles of 50 MHz; D-52). A frame has 520 lines, so the display refreshes at 60.10 Hz (D-60).
A line buffer (M9K) holds two source rows; each row is read in the 2 display lines before it, as a client of the SDRAM arbiter.
Control registers: 0x030 enable, 0x034 framebuffer address (taken at the start of each frame, so a change shows at the next frame), 0x038 frame count.

## 5b. Launch queue (v6)

The controller reads 16-byte commands from SDRAM (arbiter client 3) and runs them without the host (D-56):

| Op | Command | Operands |
|---|---|---|
| 0 | END | — |
| 1 | LAUNCH | entry, argp; bdim and gdim in word 0 |
| 2 | SHOW | framebuffer: waits until the framebuffer of the previous SHOW is on the screen, then sets the next one |
| 3 | JUMP | address of the next command |

Registers: 0x040 QADDR (first command), 0x044 QCTRL (write 1: start, 0: stop), 0x048 SHOWN (framebuffers shown).
A launch fault stops the queue. The counters clear when the queue starts.
The 3D demo writes one turn of the torus as commands (4 launches and one SHOW per frame, three framebuffers) and loops with JUMP, so it shows a new frame at each display refresh.

![3D demo from the launch queue](images/demo.svg)

## 6. Host interface

The host sends bytes through the JTAG UART. Two commands exist:

| Command | Bytes from the host | Reply |
|---|---|---|
| WRITE | `W`, address (4), count (2), count words (4 each) | `0x06` |
| READ | `R`, address (4), count (2) | count words (4 each) |

All values are little-endian. Region 0xF000_0000 holds the control registers (docs/SPEC.md §8, the header of rtl/soc/mgpu_ctrl.v).
On the board the host program keeps writes at 256 words or fewer and sends at most 2 read commands together (D-63).

## 7. Performance counters

The counters are 40 bits wide. They count while a kernel runs. Each counter adds a registered increment, one cycle late; the totals are exact (v6, D-57).

| Index | Counter |
|---|---|
| 0 | cycles |
| 1 | warp instructions |
| 2 | sum of active lanes |
| 3 | cycles with memory or divide work in progress (LSU, skid buffer or divider busy) |
| 4 | SDRAM bytes read |
| 5 | SDRAM bytes written |
| 6 | blocks done |
| 7 | no-issue cycles: a warp waits for a memory or divide result, the skid buffer or the divider (`mem`; v4: also scoreboard waits) |
| 8 | no-issue cycles: warps wait for their own instruction (`dep`) |
| 9 | no-issue cycles: bubble for a writeback-buffer write (`wb`) |
| 10 | no-issue cycles: no live warp (`idle`) |
| 11 | replayed instructions |
| 12 | L1 load hits (line groups) |
| 13 | L1 load misses (line groups) |
| 14 | SDRAM requests from the core |
| 15 | shared-memory bank conflicts (extra passes) |
| 16 | no-issue cycles: warps wait at a barrier (`bar`) |
| 17 | cycles with the FPU busy (v5) |

While a kernel runs, each cycle either issues a warp instruction or adds 1 to exactly one of counters 7 to 10 and 16. The dispatch cycles between blocks count only as cycles.
