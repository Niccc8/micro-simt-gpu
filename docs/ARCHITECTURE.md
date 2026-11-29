# MGPU architecture

This document describes the MGPU hardware at the most recent tagged version.
Each version adds one feature. docs/vN.md gives the plan and the results of version N.
docs/SPEC.md is the specification of record.

Current version: **v0** (functional baseline).

## 1. System

```
 host PC ──USB Blaster (JTAG UART)──> host_if ──> bus decode ──┬──> IMEM (8 KB, write)
                                                               ├──> mgpu_ctrl
                                                               └──> mem_arb ──> sdram_ctrl ──> SDRAM 64 MB
                                                                       ^
 mgpu_ctrl ──block start──> mgpu_core ──line requests─────────────────┘
                            mgpu_core <──instruction fetch── IMEM
```

| Block | File | Function |
|---|---|---|
| Host interface | rtl/soc/host_if.v | Decodes the WRITE and READ byte commands. Makes one 32-bit bus access per word. |
| Control | rtl/soc/mgpu_ctrl.v | Holds the launch registers. Gives blocks to the core. Counts events. |
| Core | rtl/core/mgpu_core.v | Runs the threads of one block. |
| IMEM | rtl/common/ram_sdp.v | Holds the kernel code. The host writes it; the core reads it. |
| Memory arbiter | rtl/mem/mem_arb.v | Shares the SDRAM controller between the host and the core. |
| SDRAM controller | rtl/mem/sdram_ctrl.v | Reads and writes 16-byte lines in the SDRAM. |

All blocks use one clock (`clk_i`). The SDRAM clock pin gets the same frequency from the PLL, with a phase shift.

## 2. Threads, warps and blocks

A block has 1 to 64 threads. Thread `tid` of a block runs in warp `tid / 8`, lane `tid % 8`.
A warp has one program counter in v0. All 8 lanes of a warp execute the same instruction.
A lane that has no thread (the last warp of a small block) is not active.

The core runs one block at a time. When all threads of the block run `exit`, the control block starts the next block.

## 3. Core (v0)

The core runs one warp instruction at a time. It uses five states:

| State | Cycles | Work |
|---|---|---|
| PICK | 1 | Select the next warp that has live threads. Use round-robin order. Send its PC to IMEM. |
| DEC | 1 | Latch the instruction. Send the rs1 and rs2 addresses to the register file. |
| EXE | 1 | Decode. Compute the result of each lane, the next PC, the memory addresses and the faults. |
| MEM | 0 or more | Access the SDRAM once for each active lane, lowest lane first. |
| WB | 1 | Write rd for the active lanes. Update the PC and the live mask. |

An ALU instruction takes 4 cycles.

### 3.1 Register file

Each lane has 256 registers of 32 bits: 32 registers for each of 8 warps.
Two copies of this RAM give two read ports. Each copy is one M9K block.
The RAMs start at zero, and the core never writes x0, so x0 always reads zero.

### 3.2 Lane datapath

Each lane has:
- an ALU with one adder (ADD, SUB, SLT, SLTU and the branch compare) and one shifter (SLL, SRL, SRA);
- an address adder (`rs1 + imm`) for loads, stores and `jalr` targets;
- the address map check and the translation to an SDRAM address.

One adder computes `pc + imm` for the whole warp, because the warp has one PC.

### 3.3 Faults

The first fault stops the kernel. The core reports the cause, the PC and the thread slot.
The priority is: illegal instruction, `ecall`/`ebreak`, memory faults (lowest lane first), divergence, fetch faults.
In v0, a branch or `jalr` that sends the active lanes to different PCs is the fault DIVERGENCE (24).

## 4. Memory

| Region | Address | Size | Backing |
|---|---|---|---|
| IMEM | 0x0000_0000 | 8 KB | M9K blocks |
| LOCAL | 0x2000_0000 | 256 B per thread | SDRAM 0x03F0_0000 and up |
| GLOBAL | 0x8000_0000 | 63 MB | SDRAM |

The SDRAM controller moves 16-byte lines (burst length 8 on the 16-bit bus).
It keeps one row open in each of the 4 banks. It refreshes every 7.8 µs.
In v0 it serves one request at a time.

A load or a store of one lane reads or writes one full line. A store uses the byte mask (DQM) to change only its own bytes.

## 5. Host interface

The host sends bytes through the JTAG UART. Two commands exist:

| Command | Bytes from the host | Reply |
|---|---|---|
| WRITE | `W`, address (4), count (2), count words (4 each) | `0x06` |
| READ | `R`, address (4), count (2) | count words (4 each) |

All values are little-endian. Region 0xF000_0000 holds the control registers (docs/SPEC.md §8).

## 6. Performance counters

The counters are 40 bits wide. They count while a kernel runs.

| Index | Counter |
|---|---|
| 0 | cycles |
| 1 | warp instructions |
| 2 | sum of active lanes |
| 3 | cycles in the MEM state |
| 4 | SDRAM bytes read |
| 5 | SDRAM bytes written |
| 6 | blocks done |
