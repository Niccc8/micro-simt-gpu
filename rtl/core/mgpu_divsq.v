`default_nettype none
// mgpu_divsq - Divide and square root for one lane: RV32M div/divu/rem/remu (v1) and
//              single-precision fdiv.s and fsqrt.s (v5, D-48).
//
// Purpose:     All modes share one 33-bit subtractor and the three 32-bit registers.
//              Integer: radix-2 restoring division of the operand magnitudes, then the sign
//              correction (unchanged from mgpu_div).
//              FP: unpack and special cases; normalize subnormal significands, one bit per
//              cycle; radix-2 recurrence (32 quotient bits, or 25 root bits); normalize the
//              result by at most one bit; denormalize one bit per cycle if the result is
//              subnormal; round (mgpu_fpround.vh).
//              Parameters (v5 area, D-48): the core has one integer-only instance per lane
//              (HasFp = 0) and one shared FP-only instance (HasInt = 0). A start with fp_i != 0
//              on an integer-only instance only holds the raw operands (opa_o, opb_o; op_i must
//              be an unsigned code) for the shared FP unit, and wr_i writes its result to y_o.
// Ports:       start_i loads a_i (rs1), b_i (rs2), op_i = funct3[1:0] (integer: 0 div,
//              1 divu, 2 rem, 3 remu), fp_i (0 integer, 1 fdiv, 2 fsqrt), rm_i (resolved
//              rounding mode, 0-4).
//              done_o pulses for one cycle with y_o and fl_o = {NV, DZ, OF, UF, NX} valid.
//              y_o and fl_o hold until the next start. busy_o is 1 from the cycle after
//              start_i until done_o.
// Latency:     Integer: 34 cycles. FP with normal operands and result: 36 (fdiv) or
//              29 (fsqrt) cycles; each subnormal operand or result adds up to 26 cycles.
//              Special operands (NaN, infinity, zero; negative for fsqrt): 2 cycles.
// Assumptions: A start_i while busy_o is 1 restarts the unit (the core starts the lanes
//              before its fault check; a fault cancels the instruction, not the start).
//              wr_i is not asserted together with start_i or while the unit is busy.
module mgpu_divsq #(
  parameter integer HasInt = 1,
  parameter integer HasFp  = 1
) (
  input  wire        clk_i,
  input  wire        rst_ni,
  input  wire        start_i,
  input  wire [31:0] a_i,
  input  wire [31:0] b_i,
  input  wire [1:0]  op_i,
  input  wire [1:0]  fp_i,
  input  wire [2:0]  rm_i,
  output reg         done_o,
  output wire        busy_o,
  output reg  [31:0] y_o,
  output reg  [4:0]  fl_o,
  /* verilator lint_off UNUSEDSIGNAL */   // used by integer-only instances only
  input  wire        wr_i,
  input  wire [31:0] wdata_i,
  /* verilator lint_on UNUSEDSIGNAL */
  output wire [31:0] opa_o,
  output wire [31:0] opb_o
);
  `include "mgpu_fpround.vh"

  localparam [2:0] S_IDLE = 3'd0, S_IDIV = 3'd1, S_NORM = 3'd2, S_ITER = 3'd3,
                   S_POST = 3'd4, S_DEN = 3'd5, S_RND = 3'd6, S_SPEC = 3'd7;
  localparam [31:0] QNAN = 32'h7FC0_0000;

  reg [2:0]  state_q;
  reg [5:0]  count_q;
  reg [31:0] quot_q;       // integer: dividend out, quotient in. FP: quotient or root
  reg [31:0] rem_q;        // partial remainder (FP normalize phase: significand of rs1)
  reg [31:0] div_q;        // divisor (FP: significand of rs2; fsqrt: radicand bits)
  // Integer mode.
  reg        neg_q_q, neg_r_q, want_rem_q, by_zero_q;
  reg [31:0] a_q;
  // FP mode.
  reg               fsq_q, sign_q, tiny_q, subn_q, g_q, st_q;
  reg [2:0]         rm_q;
  reg signed [10:0] e1_q, e2_q, e_q;
  reg [23:0]        mant_q;

  assign busy_o = state_q != S_IDLE;
  assign opa_o  = a_q;
  assign opb_o  = div_q;
  wire   fpm    = (HasFp != 0) && fp_i != 2'd0;   // FP operation in this instance

  // ---------------------------------------------------------------------------------------
  // Shared recurrence step. Division: shift in the next dividend bit, subtract the divisor.
  // Square root: shift in the next two radicand bits, subtract {root, 01}.
  // ---------------------------------------------------------------------------------------
  wire        sq      = state_q == S_ITER && fsq_q;
  wire [32:0] shifted = sq ? {rem_q[30:0], div_q[25:24]} : {rem_q, quot_q[31]};
  wire [31:0] subtr   = sq ? {quot_q[29:0], 2'b01} : div_q;
  wire [32:0] trial   = shifted - {1'b0, subtr};
  wire        fits    = !trial[32];

  // Integer result.
  wire        is_signed = !op_i[0];
  wire [31:0] a_mag = (is_signed && a_i[31]) ? 32'd0 - a_i : a_i;
  wire [31:0] b_mag = (is_signed && b_i[31]) ? 32'd0 - b_i : b_i;
  wire [31:0] q_fix = neg_q_q ? 32'd0 - quot_q : quot_q;
  wire [31:0] r_fix = neg_r_q ? 32'd0 - rem_q : rem_q;

  // ---------------------------------------------------------------------------------------
  // FP unpack and special cases (start cycle).
  // ---------------------------------------------------------------------------------------
  wire a_e0 = a_i[30:23] == 8'd0, b_e0 = b_i[30:23] == 8'd0;
  wire a_e1 = &a_i[30:23],        b_e1 = &b_i[30:23];
  wire a_zero = a_e0 && a_i[22:0] == 23'd0, b_zero = b_e0 && b_i[22:0] == 23'd0;
  wire a_inf  = a_e1 && a_i[22:0] == 23'd0, b_inf  = b_e1 && b_i[22:0] == 23'd0;
  wire a_nan  = a_e1 && a_i[22:0] != 23'd0, b_nan  = b_e1 && b_i[22:0] != 23'd0;
  wire a_snan = a_nan && !a_i[22],          b_snan = b_nan && !b_i[22];
  wire f_sqrt = fp_i == 2'd2;
  wire f_sign = f_sqrt ? a_i[31] : a_i[31] ^ b_i[31];

  reg         spec;
  reg  [31:0] spec_y;
  reg  [4:0]  spec_fl;
  always @(*) begin
    spec    = 1'b1;
    spec_y  = QNAN;
    spec_fl = 5'd0;
    if (f_sqrt) begin
      if (a_nan)             spec_fl = {a_snan, 4'd0};
      else if (a_zero)       spec_y  = a_i;                       // sqrt(-0) = -0
      else if (a_i[31])      spec_fl = 5'b10000;                  // negative: invalid
      else if (a_inf)        spec_y  = a_i;
      else                   spec    = 1'b0;
    end else begin
      if (a_nan || b_nan)    spec_fl = {a_snan || b_snan, 4'd0};
      else if ((a_inf && b_inf) || (a_zero && b_zero)) spec_fl = 5'b10000;
      else if (a_inf)        spec_y  = {f_sign, 8'hFF, 23'd0};
      else if (b_zero) begin spec_y  = {f_sign, 8'hFF, 23'd0}; spec_fl = 5'b01000; end
      else if (b_inf || a_zero) spec_y = {f_sign, 31'd0};
      else                   spec    = 1'b0;
    end
  end

  // ---------------------------------------------------------------------------------------
  // FP normalize phase: shift the significands left until bit 23 is 1.
  // ---------------------------------------------------------------------------------------
  wire [23:0]        m1   = rem_q[23:0];
  wire [23:0]        m2   = div_q[23:0];
  wire               n1   = m1[23];
  wire               n2   = fsq_q || m2[23];
  wire signed [10:0] eu   = e1_q - 11'sd127;
  wire signed [10:0] eu_e = eu[0] ? eu - 11'sd1 : eu;      // even exponent for the root

  // ---------------------------------------------------------------------------------------
  // FP post phase: leading bit, guard and sticky.
  //   fdiv: quotient = floor(m1 * 2^31 / m2), leading 1 at bit 31 or 30.
  //   fsqrt: root = floor(sqrt(radicand)), 25 bits, leading 1 at bit 24.
  // ---------------------------------------------------------------------------------------
  wire               l31   = quot_q[31];
  wire [23:0]        p_m   = fsq_q ? quot_q[24:1] : l31 ? quot_q[31:8] : quot_q[30:7];
  wire               p_g   = fsq_q ? quot_q[0] : l31 ? quot_q[7] : quot_q[6];
  wire               p_st  = (rem_q != 32'd0) ||
                             (!fsq_q && (l31 ? quot_q[6:0] != 7'd0 : quot_q[5:0] != 6'd0));
  wire signed [10:0] p_e   = (fsq_q || l31) ? e_q : e_q - 11'sd1;
  wire               p_e0c = (&p_m) && fp_rinc(rm_q, sign_q, p_m[0], p_g, p_st);
  wire [36:0]        rnd   = fp_round(sign_q, subn_q ? 11'sd0 : e_q, mant_q[22:0], g_q, st_q,
                                      rm_q, tiny_q);

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= S_IDLE;
      count_q <= 6'd0;
      done_o  <= 1'b0;
    end else begin
      done_o <= 1'b0;
      if (start_i) begin
          if (!fpm) begin
            // Integer division, or (FP code on an integer-only instance) hold the operands.
            state_q    <= (fp_i == 2'd0 && HasInt != 0) ? S_IDIV : S_IDLE;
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
          end else begin
            fsq_q  <= f_sqrt;
            sign_q <= f_sign;
            rm_q   <= rm_i;
            rem_q  <= {8'd0, !a_e0, a_i[22:0]};
            div_q  <= {8'd0, !b_e0, b_i[22:0]};
            e1_q   <= {3'd0, a_e0 ? 8'd1 : a_i[30:23]};
            e2_q   <= {3'd0, b_e0 ? 8'd1 : b_i[30:23]};
            y_o    <= spec_y;
            fl_o   <= spec_fl;
            state_q <= spec ? S_SPEC : S_NORM;
          end
      end else begin
      if (wr_i && HasFp == 0) y_o <= wdata_i;
      case (state_q)
        S_IDLE: ;

        S_IDIV: begin
          if (count_q > 6'd1) begin
            rem_q   <= fits ? trial[31:0] : shifted[31:0];
            quot_q  <= {quot_q[30:0], fits};
            count_q <= count_q - 6'd1;
          end else begin
            state_q <= S_IDLE;
            count_q <= 6'd0;
            done_o  <= 1'b1;
            fl_o    <= 5'd0;
            // Division by zero: quotient all ones, remainder = dividend (RISC-V).
            y_o     <= want_rem_q ? (by_zero_q ? a_q : r_fix)
                                  : (by_zero_q ? 32'hFFFF_FFFF : q_fix);
          end
        end

        S_NORM: begin
          if (n1 && n2) begin
            state_q <= S_ITER;
            if (!fsq_q) begin
              rem_q   <= {9'd0, m1[23:1]};     // the first step sees m1 as the remainder
              quot_q  <= {m1[0], 31'd0};
              div_q   <= {8'd0, m2};
              count_q <= 6'd32;
              e_q     <= e1_q - e2_q + 11'sd127;
            end else begin
              rem_q   <= 32'd0;
              quot_q  <= 32'd0;
              div_q   <= eu[0] ? {6'd0, m1, 2'b00} : {7'd0, m1, 1'b0};
              count_q <= 6'd25;
              e_q     <= (eu_e >>> 1) + 11'sd127;
            end
          end else begin
            if (!n1) begin
              rem_q[23:0] <= {m1[22:0], 1'b0};
              e1_q        <= e1_q - 11'sd1;
            end
            if (!n2) begin
              div_q[23:0] <= {m2[22:0], 1'b0};
              e2_q        <= e2_q - 11'sd1;
            end
          end
        end

        S_ITER: begin
          rem_q   <= fits ? trial[31:0] : shifted[31:0];
          quot_q  <= {quot_q[30:0], fits};
          if (fsq_q) div_q <= {div_q[29:0], 2'b00};
          count_q <= count_q - 6'd1;
          if (count_q == 6'd1) state_q <= S_POST;
        end

        S_POST: begin
          tiny_q <= p_e < 11'sd1 && !(p_e == 11'sd0 && p_e0c);
          subn_q <= p_e < 11'sd1;
          if (p_e < -11'sd25) begin
            // All bits are below the guard bit of the smallest subnormal.
            mant_q  <= 24'd0;
            g_q     <= 1'b0;
            st_q    <= 1'b1;
            state_q <= S_RND;
          end else begin
            mant_q  <= p_m;
            g_q     <= p_g;
            st_q    <= p_st;
            e_q     <= p_e;
            state_q <= (p_e < 11'sd1) ? S_DEN : S_RND;
          end
        end

        S_DEN: begin
          mant_q <= {1'b0, mant_q[23:1]};
          g_q    <= mant_q[0];
          st_q   <= st_q || g_q;
          e_q    <= e_q + 11'sd1;
          if (e_q == 11'sd0) state_q <= S_RND;
        end

        S_RND: begin
          y_o     <= rnd[31:0];
          fl_o    <= rnd[36:32];
          done_o  <= 1'b1;
          state_q <= S_IDLE;
        end

        default: begin   // S_SPEC: the result was set at the start
          done_o  <= 1'b1;
          state_q <= S_IDLE;
        end
      endcase
      end
    end
  end
endmodule
`default_nettype wire
