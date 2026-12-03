`default_nettype none
// mgpu_fpsimple - Single-precision operations without rounding, for one lane (v5).
//
// Purpose:     fsgnj.s, fsgnjn.s, fsgnjx.s, fmin.s, fmax.s, feq.s, flt.s, fle.s, fclass.s.
// Ports:       a_i = rs1, b_i = rs2. f5_i = funct7[6:2], f3_i = funct3[1:0] of the instruction.
//              y_o: result (compares and fclass: integer). nv_o: invalid flag.
// Latency:     Combinational (X stage).
// Assumptions: The decoder has checked the encoding; other f5_i values give y_o = 0.
//              RISC-V rules: fmin/fmax of two NaNs is the canonical NaN, of one NaN is the
//              other operand; -0 is less than +0. feq signals invalid only for a signaling NaN,
//              flt/fle for any NaN.
module mgpu_fpsimple (
  input  wire [31:0] a_i,
  input  wire [31:0] b_i,
  input  wire [4:0]  f5_i,
  input  wire [1:0]  f3_i,
  output reg  [31:0] y_o,
  output reg         nv_o
);
  localparam [4:0] F5_SGNJ = 5'b00100, F5_MINMAX = 5'b00101, F5_CMP = 5'b10100,
                   F5_CLASS = 5'b11100;

  wire a_e0 = a_i[30:23] == 8'd0, a_e1 = &a_i[30:23], a_f0 = a_i[22:0] == 23'd0;
  wire b_e1 = &b_i[30:23], b_f0 = b_i[22:0] == 23'd0;
  wire a_nan = a_e1 && !a_f0, b_nan = b_e1 && !b_f0;
  wire a_snan = a_nan && !a_i[22], b_snan = b_nan && !b_i[22];
  wire both_zero = a_i[30:0] == 31'd0 && b_i[30:0] == 31'd0;

  // Ordered compare of two non-NaN values. With the same sign, the magnitude order is the
  // value order for positive numbers and the reverse for negative numbers.
  wire mag_lt = a_i[30:0] < b_i[30:0];
  wire mag_eq = a_i[30:0] == b_i[30:0];
  wire eq     = (a_i == b_i) || both_zero;
  wire lt     = (a_i[31] != b_i[31]) ? (a_i[31] && !both_zero)
                                     : (a_i[31] ? !mag_lt && !mag_eq : mag_lt);
  // Total order for fmin/fmax: -0 < +0.
  wire lt_mm  = (a_i[31] != b_i[31]) ? a_i[31] : (a_i[31] ? !mag_lt && !mag_eq : mag_lt);

  always @(*) begin
    y_o  = 32'd0;
    nv_o = 1'b0;
    case (f5_i)
      F5_SGNJ: begin
        case (f3_i[1:0])
          2'd0:    y_o = {b_i[31], a_i[30:0]};
          2'd1:    y_o = {!b_i[31], a_i[30:0]};
          default: y_o = {a_i[31] ^ b_i[31], a_i[30:0]};
        endcase
      end
      F5_MINMAX: begin
        nv_o = a_snan || b_snan;
        if (a_nan && b_nan) y_o = 32'h7FC0_0000;
        else if (a_nan)     y_o = b_i;
        else if (b_nan)     y_o = a_i;
        else                y_o = (lt_mm ^ f3_i[0]) ? a_i : b_i;   // f3 0: min, 1: max
      end
      F5_CMP: begin
        if (f3_i[1]) begin                // feq: quiet
          nv_o = a_snan || b_snan;
          y_o  = {31'd0, !a_nan && !b_nan && eq};
        end else begin                    // flt (f3 1), fle (f3 0): signaling
          nv_o = a_nan || b_nan;
          y_o  = {31'd0, !a_nan && !b_nan && (lt || (!f3_i[0] && eq))};
        end
      end
      F5_CLASS: begin
        y_o[0] = a_i[31] && a_e1 && a_f0;                    // -inf
        y_o[1] = a_i[31] && !a_e0 && !a_e1;                  // negative normal
        y_o[2] = a_i[31] && a_e0 && !a_f0;                   // negative subnormal
        y_o[3] = a_i[31] && a_e0 && a_f0;                    // -0
        y_o[4] = !a_i[31] && a_e0 && a_f0;                   // +0
        y_o[5] = !a_i[31] && a_e0 && !a_f0;                  // positive subnormal
        y_o[6] = !a_i[31] && !a_e0 && !a_e1;                 // positive normal
        y_o[7] = !a_i[31] && a_e1 && a_f0;                   // +inf
        y_o[8] = a_snan;
        y_o[9] = a_nan && a_i[22];                           // quiet NaN
      end
      default: ;
    endcase
  end
endmodule
`default_nettype wire
