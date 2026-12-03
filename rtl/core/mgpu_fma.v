`default_nettype none
// mgpu_fma - Single-precision fused multiply-add and conversion unit for one lane (v5).
//
// Purpose:     Computes, with one rounding:
//                kind 0 (FMA): (-1)^negp * A * B + (-1)^negc * C, where
//                  addsub = 1: A = rs1, B = 1.0, C = rs2   (fadd, fsub)
//                  mul    = 1: A = rs1, B = rs2, C = 0 with the sign of the product (fmul)
//                  else:       A = rs1, B = rs2, C = rs3   (fmadd family)
//                kind 1 (I2F): fcvt.s.w (uns = 0) or fcvt.s.wu (uns = 1) of rs1
//                kind 2 (F2I): fcvt.w.s (uns = 0) or fcvt.wu.s (uns = 1) of rs1
//              The design follows the single-path FMA: the addend is aligned in a
//              3p+4 = 76-bit window above the 2p-bit product, the sum is normalized with a
//              leading-zero count, and the result is rounded once. Converts reuse the
//              alignment shifter (F2I) or the normalize and round stages (I2F).
// Ports:       a_i, b_i, c_i: rs1, rs2, rs3. rm_i: resolved rounding mode (0-4).
//              ctrl_i = {kind[1:0], uns, negp, negc, addsub, mul}.
//              y_o, fl_o = {NV, DZ, OF, UF, NX}: result of the inputs from 6 cycles earlier.
// Latency:     6 cycles, one operation per cycle. No stall.
// Assumptions: RISC-V rules: canonical NaN 0x7FC00000, tininess after rounding, invalid for
//              inf * 0 also when the addend is a quiet NaN. F2I saturates (NaN: largest).
module mgpu_fma (
  input  wire        clk_i,
  input  wire [31:0] a_i,
  input  wire [31:0] b_i,
  input  wire [31:0] c_i,
  input  wire [2:0]  rm_i,
  input  wire [6:0]  ctrl_i,
  output reg  [31:0] y_o,
  output reg  [4:0]  fl_o
);
  `include "mgpu_fpround.vh"

  localparam [1:0] K_FMA = 2'd0, K_I2F = 2'd1, K_F2I = 2'd2;
  localparam [31:0] QNAN = 32'h7FC0_0000;

  // ---------------------------------------------------------------------------------------
  // Stage 1: operand select, unpack, special cases, exponents, alignment amount.
  // ---------------------------------------------------------------------------------------
  wire [1:0] kind   = ctrl_i[6:5];
  wire       uns    = ctrl_i[4];
  wire       negp   = ctrl_i[3];
  wire       negc   = ctrl_i[2];
  wire       addsub = ctrl_i[1];
  wire       mul    = ctrl_i[0];

  wire [31:0] fa = a_i;
  wire [31:0] fb = addsub ? 32'h3F80_0000 : b_i;
  wire [31:0] fc = addsub ? b_i : mul ? {a_i[31] ^ b_i[31], 31'd0} : c_i;

  // Classes. A subnormal has exponent 1 and hidden bit 0.
  wire a_e0 = fa[30:23] == 8'd0, b_e0 = fb[30:23] == 8'd0, c_e0 = fc[30:23] == 8'd0;
  wire a_e1 = &fa[30:23],        b_e1 = &fb[30:23],        c_e1 = &fc[30:23];
  wire a_zero = a_e0 && fa[22:0] == 23'd0, b_zero = b_e0 && fb[22:0] == 23'd0;
  wire a_inf = a_e1 && fa[22:0] == 23'd0, b_inf = b_e1 && fb[22:0] == 23'd0;
  wire c_inf = c_e1 && fc[22:0] == 23'd0;
  wire a_nan = a_e1 && fa[22:0] != 23'd0, b_nan = b_e1 && fb[22:0] != 23'd0;
  wire c_nan = c_e1 && fc[22:0] != 23'd0;
  wire a_snan = a_nan && !fa[22], b_snan = b_nan && !fb[22], c_snan = c_nan && !fc[22];

  wire [23:0] ma = {!a_e0, fa[22:0]};
  wire [23:0] mb = {!b_e0, fb[22:0]};
  wire [23:0] mc = {!c_e0, fc[22:0]};
  wire signed [10:0] ea = {3'd0, a_e0 ? 8'd1 : fa[30:23]};
  wire signed [10:0] eb = {3'd0, b_e0 ? 8'd1 : fb[30:23]};
  wire signed [10:0] ec = {3'd0, c_e0 ? 8'd1 : fc[30:23]};

  wire sp = fa[31] ^ fb[31] ^ negp;    // product sign
  wire sc = fc[31] ^ negc;             // addend sign

  // FMA special cases: NaN operands, inf * 0, inf - inf, infinite operands.
  wire ixz      = (a_inf && b_zero) || (a_zero && b_inf);
  wire any_nan  = a_nan || b_nan || c_nan;
  wire any_snan = a_snan || b_snan || c_snan;
  wire pinf     = a_inf || b_inf;
  wire isub     = pinf && !a_nan && !b_nan && c_inf && (sp != sc);   // inf - inf
  reg         spec;
  reg  [31:0] spec_y;
  reg  [4:0]  spec_fl;
  always @(*) begin
    spec    = 1'b1;
    spec_y  = QNAN;
    spec_fl = 5'd0;
    if (any_nan || ixz || isub) spec_fl = {any_snan || ixz || isub, 4'd0};
    else if (pinf)              spec_y  = {sp, 8'hFF, 23'd0};
    else if (c_inf)             spec_y  = {sc, 8'hFF, 23'd0};
    else                        spec    = 1'b0;
  end

  // Alignment (FMA): the addend is at window bits [75:52] for shift 0; the product sits at
  // [49:2]. t75 is the biased exponent that bit 75 of the sum would have.
  wire               prod_zero = a_zero || b_zero;
  wire signed [10:0] exp_prod  = ea + eb - 11'sd127;
  wire signed [10:0] exp_diff  = ec - exp_prod;
  reg         [6:0]  shamt;
  reg  signed [10:0] t75;
  // F2I: the integer LSB goes to window bit 44, so shift = 158 - exp (rs1).
  wire signed [10:0] f2i_sh = 11'sd158 - ea;
  always @(*) begin
    if (kind == K_F2I) begin
      shamt = (f2i_sh < 11'sd0) ? 7'd0 : (f2i_sh > 11'sd76) ? 7'd76 : f2i_sh[6:0];
      t75   = 11'sd0;
    end else if (kind == K_I2F) begin
      shamt = 7'd0;
      t75   = 11'sd157;     // integer bit k at window bit k + 45
    end else if (prod_zero || exp_diff > 11'sd26) begin
      shamt = 7'd0;         // addend-anchored: the product only adds a sticky bit
      t75   = ec;
    end else if (exp_diff <= -11'sd49) begin
      shamt = 7'd76;        // the addend is entirely below the window: sticky only
      t75   = exp_prod + 11'sd27;
    end else begin
      shamt = 7'd27 - exp_diff[6:0];
      t75   = exp_prod + 11'sd27;
    end
  end

  // I2F magnitude.
  wire        i_neg = !uns && a_i[31];
  wire [31:0] i_mag = i_neg ? 32'd0 - a_i : a_i;

  reg  [23:0]        s1_ma, s1_mb, s1_shm;
  reg  [6:0]         s1_shamt;
  reg  signed [10:0] s1_t75;
  reg                s1_sp, s1_sc, s1_sub, s1_uns, s1_spec, s1_nan, s1_big;
  reg  [1:0]         s1_kind;
  reg  [2:0]         s1_rm;
  reg  [31:0]        s1_specy, s1_imag;
  reg  [4:0]         s1_specfl;
  always @(posedge clk_i) begin
    // A zero product (also for I2F and F2I) needs no multiply.
    s1_ma    <= (kind == K_FMA) ? ma : 24'd0;
    s1_mb    <= (kind == K_FMA) ? mb : 24'd0;
    s1_shm   <= (kind == K_F2I) ? ma : (kind == K_FMA) ? mc : 24'd0;
    s1_shamt <= shamt;
    s1_t75   <= t75;
    s1_kind  <= kind;
    s1_uns   <= uns;
    s1_rm    <= rm_i;
    s1_sp    <= (kind == K_I2F) ? i_neg : (kind == K_F2I) ? fa[31] : sp;
    s1_sc    <= sc;
    s1_sub   <= (kind == K_FMA) && (sp != sc);
    s1_spec  <= (kind == K_FMA) && spec;
    s1_specy <= spec_y;
    s1_specfl <= spec_fl;
    s1_imag  <= i_mag;
    s1_nan   <= a_nan;
    s1_big   <= f2i_sh < 11'sd0;    // |rs1| >= 2^32 (also infinity and NaN)
  end

  // ---------------------------------------------------------------------------------------
  // Stage 2: multiply; align the addend.
  // ---------------------------------------------------------------------------------------
  wire [99:0] ash_full = {s1_shm, 76'd0} >> s1_shamt;

  reg  [47:0]        s2_prod;
  reg  [75:0]        s2_ash;
  reg                s2_stk;
  reg  signed [10:0] s2_t75;
  reg                s2_sp, s2_sc, s2_sub, s2_uns, s2_spec, s2_nan, s2_big;
  reg  [1:0]         s2_kind;
  reg  [2:0]         s2_rm;
  reg  [31:0]        s2_specy, s2_imag;
  reg  [4:0]         s2_specfl;
  always @(posedge clk_i) begin
    s2_prod  <= s1_ma * s1_mb;
    s2_ash   <= ash_full[99:24];
    s2_stk   <= ash_full[23:0] != 24'd0;
    s2_t75   <= s1_t75;
    s2_sp    <= s1_sp;
    s2_sc    <= s1_sc;
    s2_sub   <= s1_sub;
    s2_uns   <= s1_uns;
    s2_spec  <= s1_spec;
    s2_nan   <= s1_nan;
    s2_big   <= s1_big;
    s2_kind  <= s1_kind;
    s2_rm    <= s1_rm;
    s2_specy <= s1_specy;
    s2_specfl <= s1_specfl;
    s2_imag  <= s1_imag;
  end

  // ---------------------------------------------------------------------------------------
  // Stage 3: add. For an effective subtraction both P - A and A - P are computed; a sticky
  // addend (bits below the window) takes one unit from P - A. A - P needs no correction:
  // its fraction part is the sticky bit.
  // ---------------------------------------------------------------------------------------
  wire [75:0] p_sh = {26'd0, s2_prod, 2'b00};
  wire [76:0] d_pa = {1'b0, p_sh} - {1'b0, s2_ash} - {76'd0, s2_stk};
  wire [75:0] d_ap = s2_ash - p_sh;
  wire [76:0] s_pa = {1'b0, p_sh} + {1'b0, s2_ash};
  reg  [76:0] mag;
  reg         msign;
  always @(*) begin
    if (s2_kind == K_I2F) begin
      mag   = {s2_imag, 45'd0};
      msign = s2_sp;
    end else if (s2_sub) begin
      mag   = d_pa[76] ? {1'b0, d_ap} : {1'b0, d_pa[75:0]};
      msign = d_pa[76] ? s2_sc : s2_sp;
    end else begin
      mag   = s_pa;
      msign = s2_sp;
    end
  end

  reg  [76:0]        s3_mag;
  reg                s3_stk;
  reg  signed [10:0] s3_t75;
  reg                s3_sign, s3_sub, s3_uns, s3_spec, s3_nan, s3_big;
  reg  [1:0]         s3_kind;
  reg  [2:0]         s3_rm;
  reg  [31:0]        s3_specy;
  reg  [4:0]         s3_specfl;
  always @(posedge clk_i) begin
    s3_mag   <= mag;
    s3_stk   <= (s2_kind != K_I2F) && s2_stk;
    s3_sign  <= msign;
    s3_t75   <= s2_t75;
    s3_sub   <= s2_sub;
    s3_uns   <= s2_uns;
    s3_spec  <= s2_spec;
    s3_nan   <= s2_nan;
    s3_big   <= s2_big;
    s3_kind  <= s2_kind;
    s3_rm    <= s2_rm;
    s3_specy <= s2_specy;
    s3_specfl <= s2_specfl;
  end

  // ---------------------------------------------------------------------------------------
  // Stage 4: leading-zero count, exponent, normalize shift amount.
  //   Normal result:    shift so that the leading 1 is at bit 102 of {26'd0, mag} << amt.
  //   Subnormal result: shift so that bit 102 has weight 2^-126 (amt = t75 + 26, at least 0:
  //                     a smaller value has all its bits below the guard bit).
  //   F2I:              amt = 26 (integer LSB at bit 70).
  // ---------------------------------------------------------------------------------------
  function [6:0] lzc77(input [76:0] x);
    reg [79:0] p;
    reg        found;
    reg [2:0]  zl;
    integer g, b;
    begin
      p     = {x, 3'b000};
      found = 1'b0;
      lzc77 = 7'd77;
      for (g = 0; g < 10; g = g + 1) begin
        if (!found && p[79 - 8*g -: 8] != 8'd0) begin
          found = 1'b1;
          zl    = 3'd7;
          for (b = 0; b < 8; b = b + 1)
            if (p[72 - 8*g + b]) zl = 3'd7 - b[2:0];
          lzc77 = 7'd8 * g[6:0] + {4'd0, zl};
        end
      end
    end
  endfunction

  wire [6:0]         lz   = lzc77(s3_mag);
  wire signed [10:0] e_n  = s3_t75 + 11'sd1 - {4'd0, lz};
  wire               mz   = s3_mag == 77'd0;
  wire               subn = e_n < 11'sd1 || mz;     // a zero magnitude packs exponent 0
  wire signed [10:0] t26  = s3_t75 + 11'sd26;
  wire [6:0]         amt  = (s3_kind == K_F2I) ? 7'd26 :
                            !subn ? lz + 7'd26 :
                            (t26 < 11'sd0) ? 7'd0 : t26[6:0];
  wire               zero = mz && !s3_stk;

  reg  [76:0]        s4_mag;
  reg  [6:0]         s4_amt;
  reg                s4_stk;
  reg  signed [10:0] s4_e;
  reg                s4_subn, s4_sign, s4_uns, s4_spec, s4_nan, s4_big;
  reg  [1:0]         s4_kind;
  reg  [2:0]         s4_rm;
  reg  [31:0]        s4_specy;
  reg  [4:0]         s4_specfl;
  always @(posedge clk_i) begin
    s4_mag   <= s3_mag;
    s4_amt   <= amt;
    s4_stk   <= s3_stk;
    s4_e     <= e_n;
    s4_subn  <= subn;
    // An exact zero sum of an effective subtraction is +0, or -0 when rounding down.
    s4_sign  <= (zero && s3_sub) ? (s3_rm == 3'd2) : s3_sign;
    s4_uns   <= s3_uns;
    s4_spec  <= s3_spec;
    s4_nan   <= s3_nan;
    s4_big   <= s3_big;
    s4_kind  <= s3_kind;
    s4_rm    <= s3_rm;
    s4_specy <= s3_specy;
    s4_specfl <= s3_specfl;
  end

  // ---------------------------------------------------------------------------------------
  // Stage 5: normalize shift. Bit 102 (the hidden bit of a normal result) is not needed:
  // only bits [101:69] are kept, the rest becomes a sticky bit.
  // ---------------------------------------------------------------------------------------
  wire [101:0] full = {25'd0, s4_mag} << s4_amt;

  reg  [32:0]        s5_top;      // full[101:69]
  reg                s5_lo;       // |full[68:0]
  reg                s5_stk;
  reg  signed [10:0] s5_e;
  reg                s5_subn, s5_sign, s5_uns, s5_spec, s5_nan, s5_big;
  reg  [1:0]         s5_kind;
  reg  [2:0]         s5_rm;
  reg  [31:0]        s5_specy;
  reg  [4:0]         s5_specfl;
  always @(posedge clk_i) begin
    s5_top   <= full[101:69];
    s5_lo    <= full[68:0] != 69'd0;
    s5_stk   <= s4_stk;
    s5_e     <= s4_e;
    s5_subn  <= s4_subn;
    s5_sign  <= s4_sign;
    s5_uns   <= s4_uns;
    s5_spec  <= s4_spec;
    s5_nan   <= s4_nan;
    s5_big   <= s4_big;
    s5_kind  <= s4_kind;
    s5_rm    <= s4_rm;
    s5_specy <= s4_specy;
    s5_specfl <= s4_specfl;
  end

  // ---------------------------------------------------------------------------------------
  // Stage 6: round.
  // ---------------------------------------------------------------------------------------
  // FMA and I2F: mantissa full[102:79] (bit 102 is the hidden bit), guard full[78].
  wire [22:0] r_m  = s5_top[32:10];
  wire        r_g  = s5_top[9];
  wire        r_st = (s5_top[8:0] != 9'd0) || s5_lo || s5_stk;
  // Tininess after rounding: at e = 0 the normalized mantissa is one bit lower.
  wire [23:0] n_m  = s5_top[32:9];
  wire        n_g  = s5_top[8];
  wire        n_st = (s5_top[7:0] != 8'd0) || s5_lo || s5_stk;
  wire        e0_carry = (&n_m) && fp_rinc(s5_rm, s5_sign, n_m[0], n_g, n_st);
  wire        tiny = s5_subn && !(s5_e == 11'sd0 && e0_carry);
  wire [36:0] rnd  = fp_round(s5_sign, s5_subn ? 11'sd0 : s5_e, r_m, r_g, r_st, s5_rm, tiny);

  // F2I: integer full[101:70], guard full[69].
  wire [31:0] f_int = s5_top[32:1];
  wire        f_g   = s5_top[0];
  wire        f_st  = s5_lo || s5_stk;
  wire        f_inc = fp_rinc(s5_rm, s5_sign, f_int[0], f_g, f_st);
  wire [32:0] f_r   = {1'b0, f_int} + {32'd0, f_inc};
  wire        f_nx  = f_g || f_st;
  reg  [31:0] f_y;
  reg  [4:0]  f_fl;
  always @(*) begin
    f_fl = 5'b10000;   // invalid unless a case below fits
    if (s5_nan) begin
      f_y = s5_uns ? 32'hFFFF_FFFF : 32'h7FFF_FFFF;
    end else if (s5_big) begin
      f_y = s5_sign ? (s5_uns ? 32'd0 : 32'h8000_0000) : (s5_uns ? 32'hFFFF_FFFF : 32'h7FFF_FFFF);
    end else if (s5_uns) begin
      if (s5_sign && f_r != 33'd0) f_y = 32'd0;
      else if (f_r[32])            f_y = 32'hFFFF_FFFF;
      else begin
        f_y  = f_r[31:0];
        f_fl = {4'd0, f_nx};
      end
    end else if (s5_sign) begin
      if (f_r > 33'h0_8000_0000) f_y = 32'h8000_0000;
      else begin
        f_y  = 32'd0 - f_r[31:0];
        f_fl = {4'd0, f_nx};
      end
    end else begin
      if (f_r >= 33'h0_8000_0000) f_y = 32'h7FFF_FFFF;
      else begin
        f_y  = f_r[31:0];
        f_fl = {4'd0, f_nx};
      end
    end
  end

  always @(posedge clk_i) begin
    if (s5_kind == K_F2I) begin
      y_o  <= f_y;
      fl_o <= f_fl;
    end else if (s5_spec) begin
      y_o  <= s5_specy;
      fl_o <= s5_specfl;
    end else begin
      y_o  <= rnd[31:0];
      fl_o <= rnd[36:32];
    end
  end
endmodule
`default_nettype wire
