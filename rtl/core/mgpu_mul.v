`default_nettype none
// mgpu_mul - RV32M multiply for one lane (mul, mulh, mulhsu, mulhu).
//
// Purpose:     33 x 33 signed product. The extra bit makes one multiplier serve the signed,
//              unsigned and mixed forms: an operand is sign-extended only when the operation
//              treats it as signed.
// Ports:       a_i/b_i: rs1/rs2. op_i: funct3[1:0] (0 mul, 1 mulh, 2 mulhsu, 3 mulhu).
//              y_o: result, one cycle after the inputs.
// Latency:     1 cycle: the four partial products of the 17-bit halves are registered at the
//              X/M boundary (embedded 18 x 18 multipliers), their sum is formed in M (v6 timing:
//              the adders left the X stage).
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

  // a = ah 2^16 + al with ah signed (17 bits) and al unsigned (16 bits); the same for b.
  wire signed [16:0] ah = a_ext[32:16], bh = b_ext[32:16];
  wire        [15:0] al = a_ext[15:0],  bl = b_ext[15:0];
  /* verilator lint_off UNUSEDSIGNAL */   // bits of ah bh above 2^64 are not needed
  reg  signed [33:0] hh_q;
  /* verilator lint_on UNUSEDSIGNAL */
  reg  signed [33:0] hl_q, lh_q;
  reg         [31:0] ll_q;
  reg                high_q;
  always @(posedge clk_i) begin
    hh_q   <= ah * bh;
    hl_q   <= ah * $signed({1'b0, bl});
    lh_q   <= $signed({1'b0, al}) * bh;
    ll_q   <= al * bl;
    high_q <= op_i != 2'b00;
  end
  // The low 64 bits of the 66-bit product hold every result.
  wire [63:0] prod = {hh_q[31:0], 32'd0} + {{14{hl_q[33]}}, hl_q, 16'd0} +
                     {{14{lh_q[33]}}, lh_q, 16'd0} + {32'd0, ll_q};
  assign y_o = high_q ? prod[63:32] : prod[31:0];
endmodule
`default_nettype wire
