`default_nettype none
// mgpu_div - RV32M divide and remainder for one lane (div, divu, rem, remu).
//
// Purpose:     Radix-2 restoring division of the operand magnitudes, one quotient bit per
//              cycle, then the sign correction. The RISC-V special cases (division by zero,
//              signed overflow) need no extra code path except division by zero for signed
//              operands, which is selected at the end.
// Ports:       start_i loads a_i (rs1), b_i (rs2) and op_i = funct3[1:0] (0 div, 1 divu,
//              2 rem, 3 remu).
//              done_o pulses for one cycle with y_o valid. y_o holds until the next start.
// Latency:     34 cycles from start_i to done_o.
// Assumptions: start_i is not asserted while the divider is busy.
module mgpu_div (
  input  wire        clk_i,
  input  wire        rst_ni,
  input  wire        start_i,
  input  wire [31:0] a_i,
  input  wire [31:0] b_i,
  input  wire [1:0]  op_i,
  output reg         done_o,
  output reg  [31:0] y_o
);
  reg [5:0]  count_q;      // 0 = idle
  reg [31:0] quot_q;       // dividend shifts out, quotient shifts in
  reg [31:0] rem_q;        // partial remainder, always below the divisor
  reg [31:0] div_q;        // divisor magnitude
  reg        neg_q_q, neg_r_q, want_rem_q, by_zero_q;
  reg [31:0] a_q;          // original dividend (division by zero result)

  wire        is_signed = !op_i[0];
  wire [31:0] a_mag = (is_signed && a_i[31]) ? 32'd0 - a_i : a_i;
  wire [31:0] b_mag = (is_signed && b_i[31]) ? 32'd0 - b_i : b_i;

  wire [32:0] shifted = {rem_q[31:0], quot_q[31]};
  wire [32:0] trial   = shifted - {1'b0, div_q};
  wire        fits    = !trial[32];

  wire [31:0] q_fix = neg_q_q ? 32'd0 - quot_q : quot_q;
  wire [31:0] r_fix = neg_r_q ? 32'd0 - rem_q : rem_q;

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      count_q <= 6'd0;
      done_o  <= 1'b0;
    end else begin
      done_o <= 1'b0;
      if (start_i) begin
        count_q    <= 6'd33;
        quot_q     <= a_mag;
        rem_q      <= 32'd0;
        div_q      <= b_mag;
        a_q        <= a_i;
        want_rem_q <= op_i[1];
        by_zero_q  <= b_i == 32'd0;
        // Quotient sign: operands differ. Remainder sign: the dividend's sign.
        neg_q_q    <= is_signed && (a_i[31] ^ b_i[31]);
        neg_r_q    <= is_signed && a_i[31];
      end else if (count_q > 6'd1) begin
        rem_q   <= fits ? trial[31:0] : shifted[31:0];
        quot_q  <= {quot_q[30:0], fits};
        count_q <= count_q - 6'd1;
      end else if (count_q == 6'd1) begin
        count_q <= 6'd0;
        done_o  <= 1'b1;
        // Division by zero: quotient all ones, remainder = dividend (RISC-V).
        y_o     <= want_rem_q ? (by_zero_q ? a_q : r_fix)
                              : (by_zero_q ? 32'hFFFF_FFFF : q_fix);
      end
    end
  end
endmodule
`default_nettype wire
