`default_nettype none
// mgpu_alu - RV32I integer ALU and branch comparator for one lane.
//
// Purpose:     Computes the ALU result for op_i and the branch condition for funct3_i.
// Ports:       op_i uses the ALU_* codes in mgpu_defs.vh. a_i/b_i are the operands.
//              taken_o is the branch condition for funct3_i. It is valid when the decoder
//              sets op_i = ALU_SUB, a_i = rs1 and b_i = rs2 (all branches do); the branch
//              target uses a separate pc + imm adder in the core.
// Latency:     Combinational.
// Assumptions: funct3_i is a valid branch funct3 when the caller uses taken_o.
//              Area: one 33-bit adder serves ADD, SUB, SLT, SLTU and the branch compare, and
//              one right shifter serves SRL, SRA and SLL (SLL shifts the bit-reversed operand).
module mgpu_alu (
  input  wire [3:0]  op_i,
  input  wire [31:0] a_i,
  input  wire [31:0] b_i,
  output reg  [31:0] y_o,
  input  wire [2:0]  funct3_i,
  output reg         taken_o
);
  `include "mgpu_defs.vh"

  function [31:0] rev32(input [31:0] x);
    integer i;
    begin
      for (i = 0; i < 32; i = i + 1) rev32[i] = x[31 - i];
    end
  endfunction

  // Subtract for SUB, SLT, SLTU; add otherwise. sum[32] is the inverted borrow for SUB.
  wire        sub = (op_i == ALU_SUB) || (op_i == ALU_SLT) || (op_i == ALU_SLTU);
  wire [32:0] sum = {1'b0, a_i} + {1'b0, sub ? ~b_i : b_i} + {32'd0, sub};
  wire        ltu = !sum[32];
  wire        lt  = (a_i[31] != b_i[31]) ? a_i[31] : sum[31];

  // One shifter. A left shift is a right shift of the bit-reversed operand.
  wire        left    = (op_i == ALU_SLL);
  wire [31:0] sh_in   = left ? rev32(a_i) : a_i;
  wire [32:0] sh_ext  = {(op_i == ALU_SRA) && a_i[31], sh_in};
  /* verilator lint_off UNUSEDSIGNAL */
  wire [32:0] sh_full = $signed(sh_ext) >>> b_i[4:0];   // bit 32 is only the sign fill
  /* verilator lint_on UNUSEDSIGNAL */
  wire [31:0] sh_out  = left ? rev32(sh_full[31:0]) : sh_full[31:0];

  always @(*) begin
    case (op_i)
      ALU_ADD, ALU_SUB:          y_o = sum[31:0];
      ALU_SLT:                   y_o = {31'd0, lt};
      ALU_SLTU:                  y_o = {31'd0, ltu};
      ALU_SLL, ALU_SRL, ALU_SRA: y_o = sh_out;
      ALU_XOR:                   y_o = a_i ^ b_i;
      ALU_OR:                    y_o = a_i | b_i;
      ALU_AND:                   y_o = a_i & b_i;
      default:                   y_o = 32'd0;
    endcase
  end

  // Branch funct3: 000 beq, 001 bne, 100 blt, 101 bge, 110 bltu, 111 bgeu.
  wire eq = sum[31:0] == 32'd0;

  always @(*) begin
    case (funct3_i[2:1])
      2'b00:   taken_o = eq  ^ funct3_i[0];
      2'b10:   taken_o = lt  ^ funct3_i[0];
      2'b11:   taken_o = ltu ^ funct3_i[0];
      default: taken_o = 1'b0;
    endcase
  end
endmodule
`default_nettype wire
