// mgpu_defs.vh - Shared MGPU constants.
//
// Purpose:     One place for opcodes, ALU codes, CSR numbers, fault causes and the address map.
// Use:         `include this file inside a module body. It has no include guard, because a
//              `define guard would stop the second module in a compilation unit from seeing it.
// Assumptions: RV32, little-endian, IMEM 8 KB, SDRAM 64 MB (docs/SPEC.md section 4).

// Each module uses only some constants, so unused-parameter warnings are waived here only.
/* verilator lint_off UNUSEDPARAM */

// RISC-V major opcodes, instruction bits [6:2].
localparam [4:0] OPC_LOAD     = 5'b00000;
localparam [4:0] OPC_CUSTOM0  = 5'b00010;
localparam [4:0] OPC_MISC_MEM = 5'b00011;
localparam [4:0] OPC_OP_IMM   = 5'b00100;
localparam [4:0] OPC_AUIPC    = 5'b00101;
localparam [4:0] OPC_STORE    = 5'b01000;
localparam [4:0] OPC_AMO      = 5'b01011;
localparam [4:0] OPC_OP       = 5'b01100;
localparam [4:0] OPC_LUI      = 5'b01101;
localparam [4:0] OPC_BRANCH   = 5'b11000;
localparam [4:0] OPC_JALR     = 5'b11001;
localparam [4:0] OPC_JAL      = 5'b11011;
localparam [4:0] OPC_SYSTEM   = 5'b11100;
localparam [4:0] OPC_MADD     = 5'b10000;   // R4: fmadd, fmsub, fnmsub, fnmadd (10000-10011)
localparam [4:0] OPC_OP_FP    = 5'b10100;

// ALU operations. Bit 3 selects SUB/SRA, as funct7[5] does in the encoding.
localparam [3:0] ALU_ADD  = 4'b0000;
localparam [3:0] ALU_SLL  = 4'b0001;
localparam [3:0] ALU_SLT  = 4'b0010;
localparam [3:0] ALU_SLTU = 4'b0011;
localparam [3:0] ALU_XOR  = 4'b0100;
localparam [3:0] ALU_SRL  = 4'b0101;
localparam [3:0] ALU_OR   = 4'b0110;
localparam [3:0] ALU_AND  = 4'b0111;
localparam [3:0] ALU_SUB  = 4'b1000;
localparam [3:0] ALU_SRA  = 4'b1101;

// Result source of a lane.
localparam [1:0] RES_ALU  = 2'd0;
localparam [1:0] RES_LINK = 2'd1;  // pc + 4 for jal/jalr
localparam [1:0] RES_CSR  = 2'd2;
localparam [1:0] RES_MEM  = 2'd3;

// FP CSRs (v5, Zfinx): per thread, read and write.
localparam [11:0] CSR_FFLAGS = 12'h001;
localparam [11:0] CSR_FRM    = 12'h002;
localparam [11:0] CSR_FCSR   = 12'h003;

// MGPU CSRs (custom user read-only range 0xCC0-0xCFF).
localparam [11:0] CSR_TID  = 12'hCC0;
localparam [11:0] CSR_BID  = 12'hCC1;
localparam [11:0] CSR_BDIM = 12'hCC2;
localparam [11:0] CSR_GDIM = 12'hCC3;
localparam [11:0] CSR_ARGP = 12'hCC4;
localparam [11:0] CSR_LANE = 12'hCC5;
localparam [11:0] CSR_WARP = 12'hCC6;
localparam [11:0] CSR_CORE = 12'hCC7;
localparam [11:0] CSR_SP0  = 12'hCC8;

// Fault causes. 0-8 are the RISC-V mcause numbers.
localparam [4:0] CAUSE_FETCH_MISALIGNED = 5'd0;
localparam [4:0] CAUSE_FETCH_ACCESS     = 5'd1;
localparam [4:0] CAUSE_ILLEGAL          = 5'd2;
localparam [4:0] CAUSE_BREAKPOINT       = 5'd3;
localparam [4:0] CAUSE_LOAD_MISALIGNED  = 5'd4;
localparam [4:0] CAUSE_LOAD_ACCESS      = 5'd5;
localparam [4:0] CAUSE_STORE_MISALIGNED = 5'd6;
localparam [4:0] CAUSE_STORE_ACCESS     = 5'd7;
localparam [4:0] CAUSE_ECALL            = 5'd8;
localparam [4:0] CAUSE_DIVERGENCE       = 5'd24;   // v0, v1 only
localparam [4:0] CAUSE_STACK_OVERFLOW   = 5'd25;   // IPDOM stack full (v2-v5; unused from v6)

// Address map (virtual, as seen by threads).
localparam [3:0]  REGION_IMEM   = 4'h0;
localparam [3:0]  REGION_SHARED = 4'h1;
localparam [3:0]  REGION_LOCAL  = 4'h2;
localparam [3:0]  REGION_GLOBAL = 4'h8;
localparam [3:0]  REGION_CTRL   = 4'hF;   // host only
localparam [31:0] LOCAL_BASE    = 32'h2000_0000;
// SDRAM byte address that backs the LOCAL window (the top 1 MB of the 64 MB part).
localparam [25:0] LOCAL_PHYS    = 26'h3F0_0000;
localparam integer IMEM_WORDS   = 2048;

/* verilator lint_on UNUSEDPARAM */
