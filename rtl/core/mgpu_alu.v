`default_nettype none
// mgpu_alu - RV32I integer ALU and branch comparator for one lane.
//
// Purpose:     Computes the ALU result for op_i and the branch condition for funct3_i.
// Ports:       op_i uses the ALU_* codes in mgpu_defs.vh. a_i/b_i are the operands.
//              cmp_a_i/cmp_b_i are rs1/rs2 for the branch compare (separate from a_i/b_i,
//              because a branch also adds pc + imm on the shared target adder).
// Latency:     Combinational.
// Assumptions: funct3_i is a valid branch funct3 when the caller uses taken_o.
module mgpu_alu (
  input  wire [3:0]  op_i,
  input  wire [31:0] a_i,
  input  wire [31:0] b_i,
  output reg  [31:0] y_o,
  input  wire [2:0]  funct3_i,
  input  wire [31:0] cmp_a_i,
  input  wire [31:0] cmp_b_i,
  output reg         taken_o
);
  `include "mgpu_defs.vh"

  wire [4:0] shamt = b_i[4:0];

  always @(*) begin
    case (op_i)
      ALU_ADD:  y_o = a_i + b_i;
      ALU_SUB:  y_o = a_i - b_i;
      ALU_SLL:  y_o = a_i << shamt;
      ALU_SLT:  y_o = {31'd0, $signed(a_i) < $signed(b_i)};
      ALU_SLTU: y_o = {31'd0, a_i < b_i};
      ALU_XOR:  y_o = a_i ^ b_i;
      ALU_SRL:  y_o = a_i >> shamt;
      ALU_SRA:  y_o = $unsigned($signed(a_i) >>> shamt);
      ALU_OR:   y_o = a_i | b_i;
      ALU_AND:  y_o = a_i & b_i;
      default:  y_o = 32'd0;
    endcase
  end

  // Branch funct3: 000 beq, 001 bne, 100 blt, 101 bge, 110 bltu, 111 bgeu.
  wire eq  = cmp_a_i == cmp_b_i;
  wire lt  = $signed(cmp_a_i) < $signed(cmp_b_i);
  wire ltu = cmp_a_i < cmp_b_i;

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
