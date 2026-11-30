`default_nettype none
// mgpu_decode - Instruction decoder.
//
// Purpose:     Turns a 32-bit instruction into control signals and flags illegal encodings.
// Ports:       See the port list. a_sel_o: 0 = rs1, 1 = pc, 2 = zero.
//              res_sel_o: RES_* codes. rd_we_o is 1 if the instruction writes rd (also for x0;
//              the core masks x0).
// Latency:     Combinational.
// Assumptions: Feature parameters follow the version ladder: v0 has HasM = 0 and HasBar = 0.
//              Every encoding not listed as legal for the enabled features sets illegal_o.
module mgpu_decode #(
  parameter integer HasM   = 0,
  parameter integer HasBar = 0
) (
  input  wire [31:0] instr_i,
  output reg         illegal_o,
  output reg  [3:0]  alu_op_o,
  output reg  [1:0]  a_sel_o,
  output reg         b_imm_o,
  output reg  [31:0] imm_o,
  output reg  [1:0]  res_sel_o,
  output reg         rd_we_o,
  output reg         is_load_o,
  output reg         is_store_o,
  output wire [1:0]  mem_size_o,      // 0 byte, 1 half, 2 word
  output wire        mem_unsigned_o,
  output reg         is_branch_o,
  output reg         is_jal_o,
  output reg         is_jalr_o,
  output reg         is_exit_o,
  output reg         is_bar_o,
  output reg         is_ecall_o,
  output reg         is_ebreak_o,
  output wire        is_mul_o,       // RV32M mul, mulh, mulhsu, mulhu
  output wire        is_div_o,       // RV32M div, divu, rem, remu
  output wire        is_fence_o,     // fence or fence.i (v3: goes to the LSU)
  output wire        uses_rs1_o,     // the instruction reads rs1 (v4 scoreboard)
  output wire        uses_rs2_o,     // the instruction reads rs2
  output wire [11:0] csr_o
);
  `include "mgpu_defs.vh"

  wire [4:0] opc    = instr_i[6:2];
  wire [2:0] funct3 = instr_i[14:12];
  wire [6:0] funct7 = instr_i[31:25];
  wire [4:0] rs1    = instr_i[19:15];
  wire [4:0] rs2    = instr_i[24:20];
  wire [4:0] rd     = instr_i[11:7];

  wire [31:0] imm_i = {{20{instr_i[31]}}, instr_i[31:20]};
  wire [31:0] imm_s = {{20{instr_i[31]}}, instr_i[31:25], instr_i[11:7]};
  wire [31:0] imm_b = {{19{instr_i[31]}}, instr_i[31], instr_i[7], instr_i[30:25],
                       instr_i[11:8], 1'b0};
  wire [31:0] imm_u = {instr_i[31:12], 12'd0};
  wire [31:0] imm_j = {{11{instr_i[31]}}, instr_i[31], instr_i[19:12], instr_i[20],
                       instr_i[30:21], 1'b0};

  assign mem_size_o     = funct3[1:0];
  assign mem_unsigned_o = funct3[2];
  assign csr_o          = instr_i[31:20];

  wire csr_known = (csr_o >= CSR_TID) && (csr_o <= CSR_SP0);
  // Only pure reads are legal: CSRRS/CSRRC/CSRRSI/CSRRCI with rs1/uimm = 0 never write.
  wire csr_read  = funct3[1] && (rs1 == 5'd0) && csr_known;

  // funct7 legal for OP: 0 for all, 0x20 for SUB/SRA, 0x01 for RV32M (when HasM).
  wire is_m     = (opc == OPC_OP) && (funct7 == 7'h01) && (HasM != 0);
  wire op_f7_ok = (funct7 == 7'h00) || is_m ||
                  (funct7 == 7'h20 && (funct3 == 3'b000 || funct3 == 3'b101));
  assign is_mul_o = is_m && !funct3[2];
  assign is_div_o = is_m && funct3[2];
  assign is_fence_o = instr_i[1:0] == 2'b11 && opc == OPC_MISC_MEM && funct3[2:1] == 2'b00;
  assign uses_rs1_o = opc == OPC_JALR || opc == OPC_BRANCH || opc == OPC_LOAD || opc == OPC_STORE ||
                      opc == OPC_OP_IMM || opc == OPC_OP;
  assign uses_rs2_o = opc == OPC_BRANCH || opc == OPC_STORE || opc == OPC_OP;
  // funct7 legal for shift immediates.
  wire shi_f7_ok = (funct3 == 3'b001) ? (funct7 == 7'h00) :
                   (funct3 == 3'b101) ? (funct7 == 7'h00 || funct7 == 7'h20) : 1'b1;

  always @(*) begin
    illegal_o   = 1'b0;
    alu_op_o    = ALU_ADD;
    a_sel_o     = 2'd0;
    b_imm_o     = 1'b1;
    imm_o       = imm_i;
    res_sel_o   = RES_ALU;
    rd_we_o     = 1'b0;
    is_load_o   = 1'b0;
    is_store_o  = 1'b0;
    is_branch_o = 1'b0;
    is_jal_o    = 1'b0;
    is_jalr_o   = 1'b0;
    is_exit_o   = 1'b0;
    is_bar_o    = 1'b0;
    is_ecall_o  = 1'b0;
    is_ebreak_o = 1'b0;

    if (instr_i[1:0] != 2'b11) begin
      illegal_o = 1'b1;
    end else begin
      case (opc)
        OPC_LUI: begin
          a_sel_o = 2'd2; imm_o = imm_u; rd_we_o = 1'b1;
        end
        OPC_AUIPC: begin
          a_sel_o = 2'd1; imm_o = imm_u; rd_we_o = 1'b1;
        end
        OPC_JAL: begin
          is_jal_o = 1'b1; imm_o = imm_j; res_sel_o = RES_LINK; rd_we_o = 1'b1;
        end
        OPC_JALR: begin
          is_jalr_o = 1'b1; res_sel_o = RES_LINK; rd_we_o = 1'b1;
          illegal_o = (funct3 != 3'b000);
        end
        OPC_BRANCH: begin
          // The ALU subtracts rs2 from rs1 for the compare; imm_b goes to the target adder.
          is_branch_o = 1'b1; imm_o = imm_b; alu_op_o = ALU_SUB; b_imm_o = 1'b0;
          illegal_o   = (funct3[2:1] == 2'b01);
        end
        OPC_LOAD: begin
          is_load_o = 1'b1; res_sel_o = RES_MEM; rd_we_o = 1'b1;
          illegal_o = (funct3 == 3'b011) || (funct3[2:1] == 2'b11);
        end
        OPC_STORE: begin
          // b = rs2: the store data travels as operand B (the ALU result is not used).
          is_store_o = 1'b1; imm_o = imm_s; b_imm_o = 1'b0;
          illegal_o  = (funct3[2] || funct3 == 3'b011);
        end
        OPC_OP_IMM: begin
          alu_op_o  = {funct3 == 3'b101 && funct7[5], funct3};
          rd_we_o   = 1'b1;
          illegal_o = !shi_f7_ok;
        end
        OPC_OP: begin
          alu_op_o  = {funct7[5], funct3};
          b_imm_o   = 1'b0;
          rd_we_o   = 1'b1;
          illegal_o = !op_f7_ok;
        end
        OPC_MISC_MEM: begin
          // fence and fence.i: the core sends them to the LSU (v3).
          illegal_o = funct3[2:1] != 2'b00;
        end
        OPC_SYSTEM: begin
          if (funct3 == 3'b000) begin
            is_ecall_o  = (instr_i == 32'h0000_0073);
            is_ebreak_o = (instr_i == 32'h0010_0073);
            illegal_o   = !(is_ecall_o || is_ebreak_o);
          end else begin
            res_sel_o = RES_CSR; rd_we_o = 1'b1;
            illegal_o = !csr_read;
          end
        end
        OPC_CUSTOM0: begin
          is_exit_o = (funct3 == 3'b000);
          is_bar_o  = (funct3 == 3'b001) && (HasBar != 0);
          illegal_o = !(is_exit_o || is_bar_o) || funct7 != 7'd0 ||
                      rd != 5'd0 || rs1 != 5'd0 || rs2 != 5'd0;
        end
        default: illegal_o = 1'b1;
      endcase
    end
  end
endmodule
`default_nettype wire
