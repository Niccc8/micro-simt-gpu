`default_nettype none
// mgpu_mul - RV32M multiply for one lane (mul, mulh, mulhsu, mulhu).
//
// Purpose:     33 x 33 signed product. The extra bit makes one multiplier serve the signed,
//              unsigned and mixed forms: an operand is sign-extended only when the operation
//              treats it as signed.
// Ports:       a_i/b_i: rs1/rs2. op_i: funct3[1:0] (0 mul, 1 mulh, 2 mulhsu, 3 mulhu).
//              y_o: result, one cycle after the inputs (registered product).
// Latency:     1 cycle (inputs in pipeline stage X, product registered at the X/M boundary).
//              Quartus maps the product to embedded multipliers (four 18 x 18 per lane).
// Assumptions: The caller registers a_i, b_i and op_i (the X-stage input registers), so
//              the multiplier has registered inputs and a registered output.
module mgpu_mul (
  input  wire        clk_i,
  input  wire [31:0] a_i,
  input  wire [31:0] b_i,
  input  wire [1:0]  op_i,
  output wire [31:0] y_o
);
  wire a_signed = (op_i == 2'b01) || (op_i == 2'b10);   // mulh, mulhsu
  wire b_signed = (op_i == 2'b01);                      // mulh

  wire signed [32:0] a_ext = {a_signed & a_i[31], a_i};
  wire signed [32:0] b_ext = {b_signed & b_i[31], b_i};

  reg [63:0] prod_q;
  reg        high_q;
  always @(posedge clk_i) begin
    prod_q <= a_ext * b_ext;   // the low 64 bits of the 66-bit product hold every result
    high_q <= op_i != 2'b00;
  end

  assign y_o = high_q ? prod_q[63:32] : prod_q[31:0];
endmodule
`default_nettype wire
